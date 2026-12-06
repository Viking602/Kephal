package extensions

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// User-level import reads the user's own agent config in $HOME and carries it
// into the isolated runtime profile of that runtime only. Natively these files
// load by default (~/.claude/settings.json hooks and enabledPlugins,
// ~/.claude.json mcpServers, ~/.codex/hooks.json, ~/.codex/config.toml
// mcp_servers, ~/.dimcode/hooks.json); Kephal's isolation (--setting-sources=,
// --strict-mcp-config, private CODEX_HOME / DIMCODE_HOME) hides them.
//
// Each imported item keeps a stable key and is toggled through the existing
// Shared*Overrides maps in extensions.json, so per-item choices persist.

// UserHookKey returns the override key for a user-level hook.
func UserHookKey(origin domain.ExtensionOrigin, id string) string {
	return "user-hook:" + string(origin) + ":" + strings.ToLower(strings.TrimSpace(id))
}

// UserMCPKey returns the override key for a user-level MCP server.
func UserMCPKey(origin domain.ExtensionOrigin, id string) string {
	return "user-mcp:" + string(origin) + ":" + strings.ToLower(strings.TrimSpace(id))
}

// UserPluginKey returns the override key for a user-level (enabled) plugin.
func UserPluginKey(origin domain.ExtensionOrigin, id string) string {
	return "user-plugin:" + string(origin) + ":" + strings.ToLower(strings.TrimSpace(id))
}

// userHookFiles lists the user-level hook files per runtime (paths relative to $HOME).
var userHookFiles = []struct {
	Runtime string
	Origin  domain.ExtensionOrigin
	Rel     string
}{
	{"claude", domain.OriginUserClaude, ".claude/settings.json"},
	{"codex", domain.OriginUserCodex, ".codex/hooks.json"},
	{"dim", domain.OriginUserDim, ".dimcode/hooks.json"},
	{"agy", domain.OriginUserAGY, ".gemini/config/hooks.json"},
}

// UserImportRuntimes reports which runtimes have user-level import, per kind.
// Pi has no hook file (its extensions are code) and only Claude has an
// enabled-plugin list Kephal can carry.
func UserImportRuntimes() map[string][]string {
	return map[string][]string{
		"hooks":   {"claude", "codex", "dim", "agy"},
		"mcp":     {"claude", "codex", "agy", "pi"},
		"plugins": {"claude"},
	}
}

func userHome(home string) string {
	if h := strings.TrimSpace(home); h != "" {
		return h
	}
	h, _ := os.UserHomeDir()
	return h
}

// DiscoverUserHooks returns command hooks from the user's own hook files. Each
// is bound to its runtime and runs through the unified shim (so it also gets the
// DAG "extra" payload field) with stdout/stderr/exit codes passed through.
func DiscoverUserHooks(settings domain.ExtensionSettings, home string) []domain.HookItem {
	h := userHome(home)
	if h == "" || !settings.IsUserLevelImportEnabled() {
		return nil
	}
	var out []domain.HookItem
	for _, f := range userHookFiles {
		path := filepath.Join(h, filepath.FromSlash(f.Rel))
		raw, err := os.ReadFile(path)
		if err != nil || fileDisablesAllHooks(raw) {
			continue
		}
		for _, hk := range ParseHooksJSON(raw, f.Origin, path, "") {
			hk.ID = Slugify("user-" + filepath.Base(f.Rel) + "-" + hk.ID)
			hk.Name = fmt.Sprintf("%s · ~/%s", hk.Event, f.Rel)
			hk.Mode = domain.HookModeUnified
			hk.Runtimes = []string{f.Runtime}
			key := UserHookKey(f.Origin, hk.ID)
			if settings.SharedHookOverrides[key].Disabled {
				hk.Enabled = false
			}
			out = append(out, domain.HookItem{Key: key, Config: hk.Clone()})
		}
	}
	return out
}

// readClaudeUserMCPs parses only the top-level "mcpServers" object of
// ~/.claude.json (the file holds much more than MCP config).
func readClaudeUserMCPs(path string) []domain.MCPServerConfig {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var top map[string]json.RawMessage
	if json.Unmarshal(raw, &top) != nil {
		return nil
	}
	servers, ok := top["mcpServers"]
	if !ok {
		return nil
	}
	list, err := ParseMCPJSONSnippet([]byte(`{"mcpServers":`+string(servers)+`}`), domain.OriginUserClaude, path)
	if err != nil {
		return nil
	}
	return list
}

// DiscoverUserMCPs returns MCP servers from the user's own config, bound to
// their runtime. Env values and headers are carried as-is; they are written only
// into the 0600 profile file of that runtime.
func DiscoverUserMCPs(settings domain.ExtensionSettings, home string) []domain.MCPItem {
	h := userHome(home)
	if h == "" || !settings.IsUserLevelImportEnabled() {
		return nil
	}
	var out []domain.MCPItem
	add := func(rt string, list []domain.MCPServerConfig) {
		for _, cfg := range list {
			if strings.TrimSpace(cfg.ID) == "" || isReservedMCPID(cfg.ID) {
				continue
			}
			key := UserMCPKey(cfg.Origin, cfg.ID)
			ov := settings.SharedMCPOverrides[key]
			cfg.Enabled = cfg.Enabled && !ov.Disabled
			// MCP servers are runtime-neutral: by default an item reaches the
			// runtime whose config declared it; the agent scope picker can widen
			// it (e.g. a ~/.claude.json server to AGY) via the override.
			cfg.Runtimes = []string{rt}
			if rts := domain.NormalizeRuntimeFilter(ov.Runtimes); len(rts) > 0 {
				cfg.Runtimes = rts
			}
			out = append(out, domain.MCPItem{Key: key, Config: cfg.Clone()})
		}
	}
	add("claude", readClaudeUserMCPs(filepath.Join(h, ".claude.json")))
	add("codex", parseCodexTOMLMCPs(filepath.Join(h, ".codex", "config.toml"), domain.OriginUserCodex))
	add("agy", parseJSONMCPFile(filepath.Join(h, ".gemini", "config", "mcp_config.json"), domain.OriginUserAGY))
	add("pi", parseJSONMCPFile(filepath.Join(h, ".pi", "agent", "mcp.json"), domain.OriginUserPi))
	return out
}

// DiscoverUserPlugins returns the Claude plugins enabled in
// ~/.claude/settings.json (enabledPlugins) that are installed under
// ~/.claude/plugins, unpacked through the regular plugin pipeline and bound to
// Claude. Enabled plugins that cannot be carried are returned as skipped.
func DiscoverUserPlugins(settings domain.ExtensionSettings, home string) ([]UnpackedPlugin, []domain.SkippedImport) {
	h := userHome(home)
	if h == "" || !settings.IsUserLevelImportEnabled() {
		return nil, nil
	}
	raw, err := os.ReadFile(filepath.Join(h, ".claude", "settings.json"))
	if err != nil {
		return nil, nil
	}
	var cfg struct {
		EnabledPlugins map[string]bool `json:"enabledPlugins"`
	}
	if json.Unmarshal(raw, &cfg) != nil || len(cfg.EnabledPlugins) == 0 {
		return nil, nil
	}
	installed := map[string]string{}
	if regRaw, err := os.ReadFile(filepath.Join(h, ".claude", "plugins", "installed_plugins.json")); err == nil {
		var reg struct {
			Plugins map[string][]struct {
				InstallPath string `json:"installPath"`
			} `json:"plugins"`
		}
		if json.Unmarshal(regRaw, &reg) == nil {
			for name, entries := range reg.Plugins {
				for i := len(entries) - 1; i >= 0; i-- {
					if p := strings.TrimSpace(entries[i].InstallPath); p != "" {
						installed[name] = p
						break
					}
				}
			}
		}
	}

	names := make([]string, 0, len(cfg.EnabledPlugins))
	for name, on := range cfg.EnabledPlugins {
		if on {
			names = append(names, name)
		}
	}
	sort.Strings(names)

	var out []UnpackedPlugin
	var skipped []domain.SkippedImport
	for _, name := range names {
		path := installed[name]
		if path == "" {
			skipped = append(skipped, domain.SkippedImport{Kind: "plugin", Name: name, Reason: "enabled but not installed under ~/.claude/plugins"})
			continue
		}
		up, ok := InspectPluginPath(path, domain.OriginUserClaude)
		if !ok {
			skipped = append(skipped, domain.SkippedImport{Kind: "plugin", Name: name, Reason: "plugin folder missing or not a recognized plugin layout"})
			continue
		}
		key := UserPluginKey(domain.OriginUserClaude, name)
		up.Item.Key = key
		up.Item.Source = name
		up.Item.Origin = domain.OriginUserClaude
		up.Item.Enabled = !settings.SharedPluginOverrides[key].Disabled
		up.Item.Runtimes = []string{"claude"}
		for i := range up.Hooks {
			up.Hooks[i].Config.Runtimes = []string{"claude"}
		}
		for i := range up.MCPs {
			up.MCPs[i].Config.Runtimes = []string{"claude"}
		}
		out = append(out, up)
	}
	return out, skipped
}

// MCPSourceOf classifies where a resolved MCP item came from.
func MCPSourceOf(item domain.MCPItem) domain.HookSource {
	switch {
	case item.PluginID != "" || strings.HasPrefix(item.Key, "plugin:"):
		return domain.HookSourcePlugin
	case strings.HasPrefix(item.Key, "builtin-mcp:"):
		return domain.HookSourceBuiltin
	case domain.RuntimeIDFromUserOrigin(item.Config.Origin) != "":
		return domain.HookSourceUser
	case item.Config.Origin == domain.OriginSharedAgents:
		return domain.HookSourceShared
	case item.Config.Origin == domain.OriginProjectAgents:
		return domain.HookSourceProject
	default:
		return domain.HookSourceKephal
	}
}

// ActiveMCPsSummary converts resolved MCP items into the per-runtime summary
// (IDs and sources only; never env values or headers).
func ActiveMCPsSummary(items []domain.MCPItem) []domain.ActiveMCP {
	if len(items) == 0 {
		return nil
	}
	out := make([]domain.ActiveMCP, 0, len(items))
	for _, it := range items {
		out = append(out, domain.ActiveMCP{
			Key:      it.Key,
			ID:       it.Config.ID,
			Source:   MCPSourceOf(it),
			Origin:   it.Config.Origin,
			PluginID: it.PluginID,
		})
	}
	return out
}
