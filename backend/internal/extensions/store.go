package extensions

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const extensionsFileName = "extensions.json"

var safeIdentifierRe = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$`)

// Slugify turns an arbitrary name into a safe lowercase slug suitable for
// skill directories and MCP server IDs.
func Slugify(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	lastDash := false
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			lastDash = false
		case r == '-' || r == '_' || r == '.' || r == ' ' || r == '/' || r == ':':
			if b.Len() > 0 && !lastDash {
				b.WriteByte('-')
				lastDash = true
			}
		}
		if b.Len() >= 60 {
			break
		}
	}
	out := strings.Trim(b.String(), "-._")
	if out == "" {
		return "custom"
	}
	return out
}

// LoadSettings reads persisted extension settings from dataDir/extensions.json,
// falling back to clean-startup defaults when the file does not exist yet.
func LoadSettings(dataDir string) (domain.ExtensionSettings, error) {
	base := domain.DefaultExtensionSettings()
	if strings.TrimSpace(dataDir) == "" {
		return base, nil
	}
	b, err := os.ReadFile(filepath.Join(dataDir, extensionsFileName))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return base, nil
		}
		return base, err
	}
	var loaded domain.ExtensionSettings
	if err := json.Unmarshal(b, &loaded); err != nil {
		return base, err
	}
	return loaded.Clone(), nil
}

// SaveSettings atomically persists extension settings to dataDir/extensions.json in UTF-8.
func SaveSettings(dataDir string, settings domain.ExtensionSettings) error {
	if strings.TrimSpace(dataDir) == "" {
		return fmt.Errorf("%w: data directory is required", domain.ErrInvalid)
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dataDir, ".extensions-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	err = enc.Encode(settings.Clone())
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	return os.Rename(f.Name(), filepath.Join(dataDir, extensionsFileName))
}

// ValidateSettings normalizes and validates extension settings prior to persistence.
func ValidateSettings(settings domain.ExtensionSettings) (domain.ExtensionSettings, error) {
	clean := settings.Clone()

	// Validate managed skills.
	seenSkill := make(map[string]struct{}, len(clean.ManagedSkills))
	validSkills := make([]domain.ManagedSkill, 0, len(clean.ManagedSkills))
	for _, sk := range clean.ManagedSkills {
		sk.ID = strings.TrimSpace(sk.ID)
		sk.Name = strings.TrimSpace(sk.Name)
		sk.Description = strings.TrimSpace(sk.Description)
		sk.Path = strings.TrimSpace(sk.Path)
		if sk.Path == "" {
			return clean, fmt.Errorf("%w: managed skill path is required", domain.ErrInvalid)
		}
		if sk.ID == "" {
			sk.ID = Slugify(sk.Name)
		}
		if sk.Name == "" {
			sk.Name = filepath.Base(sk.Path)
		}
		if sk.Origin == "" {
			sk.Origin = domain.OriginKephal
		}
		key := strings.ToLower(sk.ID)
		if _, dup := seenSkill[key]; dup {
			continue
		}
		seenSkill[key] = struct{}{}
		sk.Runtimes = domain.NormalizeRuntimeFilter(sk.Runtimes)
		validSkills = append(validSkills, sk)
	}
	clean.ManagedSkills = validSkills

	// Validate MCP servers.
	seenMCP := make(map[string]struct{}, len(clean.MCPServers))
	validMCPs := make([]domain.MCPServerConfig, 0, len(clean.MCPServers))
	for _, srv := range clean.MCPServers {
		srv = srv.Clone()
		srv.ID = strings.TrimSpace(srv.ID)
		if srv.ID == "" {
			srv.ID = Slugify(srv.Name)
		}
		if !safeIdentifierRe.MatchString(srv.ID) {
			return clean, fmt.Errorf("%w: invalid MCP server ID %q (use letters, digits, ., _, -)", domain.ErrInvalid, srv.ID)
		}
		if isReservedMCPID(srv.ID) {
			return clean, fmt.Errorf("%w: MCP server ID %q is reserved for built-in workbench tools", domain.ErrInvalid, srv.ID)
		}
		if srv.Name == "" {
			srv.Name = srv.ID
		}
		if srv.Origin == "" {
			srv.Origin = domain.OriginKephal
		}
		if srv.StartupTimeoutSec < 0 || srv.StartupTimeoutSec > 600 {
			return clean, fmt.Errorf("%w: MCP %q startup_timeout_sec must be between 0 and 600", domain.ErrInvalid, srv.ID)
		}
		if srv.ToolTimeoutSec < 0 || srv.ToolTimeoutSec > 3600 {
			return clean, fmt.Errorf("%w: MCP %q tool_timeout_sec must be between 0 and 3600", domain.ErrInvalid, srv.ID)
		}
		switch srv.Transport {
		case domain.MCPTransportStdio:
			srv.Command = strings.TrimSpace(srv.Command)
			if srv.Command == "" {
				return clean, fmt.Errorf("%w: stdio MCP %q requires a command", domain.ErrInvalid, srv.ID)
			}
			srv.URL = ""
		case domain.MCPTransportHTTP:
			srv.URL = strings.TrimSpace(srv.URL)
			lowURL := strings.ToLower(srv.URL)
			if !strings.HasPrefix(lowURL, "http://") && !strings.HasPrefix(lowURL, "https://") {
				return clean, fmt.Errorf("%w: HTTP MCP %q requires an http:// or https:// URL", domain.ErrInvalid, srv.ID)
			}
			srv.Command = ""
			srv.Args = nil
		}
		key := strings.ToLower(srv.ID)
		if _, dup := seenMCP[key]; dup {
			return clean, fmt.Errorf("%w: duplicate MCP server ID %q", domain.ErrInvalid, srv.ID)
		}
		seenMCP[key] = struct{}{}
		validMCPs = append(validMCPs, srv)
	}
	clean.MCPServers = validMCPs

	// Validate managed plugins.
	seenPlugin := make(map[string]struct{}, len(clean.ManagedPlugins))
	validPlugins := make([]domain.ManagedPlugin, 0, len(clean.ManagedPlugins))
	for _, pl := range clean.ManagedPlugins {
		pl.ID = strings.TrimSpace(pl.ID)
		pl.Name = strings.TrimSpace(pl.Name)
		pl.Path = strings.TrimSpace(pl.Path)
		pl.Source = strings.TrimSpace(pl.Source)
		if pl.Path == "" {
			return clean, fmt.Errorf("%w: managed plugin path is required", domain.ErrInvalid)
		}
		if pl.ID == "" {
			pl.ID = Slugify(pl.Name)
		}
		if pl.Name == "" {
			pl.Name = filepath.Base(pl.Path)
		}
		if pl.Origin == "" {
			pl.Origin = domain.OriginKephal
		}
		key := strings.ToLower(pl.ID)
		if _, dup := seenPlugin[key]; dup {
			continue
		}
		seenPlugin[key] = struct{}{}
		pl.Runtimes = domain.NormalizeRuntimeFilter(pl.Runtimes)
		validPlugins = append(validPlugins, pl)
	}
	clean.ManagedPlugins = validPlugins

	// Validate hooks.
	seenHook := make(map[string]struct{}, len(clean.Hooks))
	validHooks := make([]domain.HookConfig, 0, len(clean.Hooks))
	for _, hk := range clean.Hooks {
		hk = hk.Clone()
		hk.ID = strings.TrimSpace(hk.ID)
		hk.Name = strings.TrimSpace(hk.Name)
		hk.Command = strings.TrimSpace(hk.Command)
		hk.Matcher = strings.TrimSpace(hk.Matcher)
		if pp := strings.TrimSpace(hk.ProjectPath); pp != "" {
			hk.ProjectPath = filepath.Clean(pp)
		} else {
			hk.ProjectPath = ""
		}
		if hk.Event == "" {
			return clean, fmt.Errorf("%w: hook %q has unsupported event", domain.ErrInvalid, hk.ID)
		}
		if hk.Command == "" {
			return clean, fmt.Errorf("%w: hook %q command is required", domain.ErrInvalid, hk.ID)
		}
		if hk.ID == "" {
			hk.ID = Slugify(hk.Name + "-" + string(hk.Event))
		}
		if hk.Name == "" {
			hk.Name = hk.ID
		}
		if hk.TimeoutSec < 0 || hk.TimeoutSec > 600 {
			return clean, fmt.Errorf("%w: hook %q timeout_sec must be between 0 and 600", domain.ErrInvalid, hk.ID)
		}
		if hk.Origin == "" {
			hk.Origin = domain.OriginKephal
		}
		key := strings.ToLower(hk.ID)
		if _, dup := seenHook[key]; dup {
			continue
		}
		seenHook[key] = struct{}{}
		validHooks = append(validHooks, hk)
	}
	clean.Hooks = validHooks
	return clean, nil
}
