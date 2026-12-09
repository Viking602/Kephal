package domain

import (
	"path/filepath"
	"slices"
	"sort"
	"strings"
)

// Sandbox backend identifiers. "none" keeps today's behaviour: agents run on the
// host with the user's full rights (configuration isolation only).
const (
	SandboxNone           = "none"
	SandboxBwrap          = "bwrap"
	SandboxFirejail       = "firejail"
	SandboxSystemdRun     = "systemd-run"
	SandboxNsjail         = "nsjail"
	SandboxLandlock       = "landlock"
	SandboxPodman         = "podman"
	SandboxDocker         = "docker"
	SandboxSandboxExec    = "sandbox-exec"
	SandboxWindowsSandbox = "windows-sandbox"
	SandboxWSL            = "wsl"

	// SandboxInherit is only valid for per-project overrides: use the global backend.
	SandboxInherit = ""
)

// Sandbox mount access levels.
const (
	SandboxAccessRO   = "ro"
	SandboxAccessRW   = "rw"
	SandboxAccessDeny = "deny"
)

// DefaultSandboxImage is used by container backends when neither the DAG node nor
// the settings name an image.
const DefaultSandboxImage = "docker.io/library/debian:stable-slim"

// SandboxBind is one user-configured extra bind exposed inside the sandbox.
type SandboxBind struct {
	Path   string `json:"path"`
	Access string `json:"access"` // ro | rw | deny
}

// SandboxProjectOverride overrides the global sandbox choice for one project path.
type SandboxProjectOverride struct {
	Backend     string `json:"backend,omitempty"`      // "" inherit | none | <backend id>
	ProjectRead bool   `json:"project_read,omitempty"` // mount the project read-only for every agent
}

// SandboxConfig persists the global process-isolation preferences.
type SandboxConfig struct {
	Backend        string                            `json:"backend,omitempty"`
	Network        *bool                             `json:"network,omitempty"`   // default true
	SSHAgent       bool                              `json:"ssh_agent,omitempty"` // expose $SSH_AUTH_SOCK
	GPU            bool                              `json:"gpu,omitempty"`       // pass GPU devices for every launch (nodes may also ask)
	ExtraBinds     []SandboxBind                     `json:"extra_binds,omitempty"`
	ContainerImage string                            `json:"container_image,omitempty"`
	Paths          map[string]string                 `json:"paths,omitempty"` // optional explicit binary per backend
	Projects       map[string]SandboxProjectOverride `json:"projects,omitempty"`
}

// NetworkEnabled reports whether sandboxed processes keep network access (default true).
func (c SandboxConfig) NetworkEnabled() bool { return c.Network == nil || *c.Network }

// IsKnownSandboxBackend reports whether id names a backend Kephal knows about.
func IsKnownSandboxBackend(id string) bool {
	switch id {
	case SandboxNone, SandboxBwrap, SandboxFirejail, SandboxSystemdRun, SandboxNsjail, SandboxLandlock,
		SandboxPodman, SandboxDocker, SandboxSandboxExec, SandboxWindowsSandbox, SandboxWSL:
		return true
	}
	return false
}

// NormalizeSandboxBackend canonicalizes common aliases.
func NormalizeSandboxBackend(id string) string {
	id = strings.ToLower(strings.TrimSpace(id))
	switch id {
	case "", "host", "off", "disabled":
		return SandboxNone
	case "bubblewrap":
		return SandboxBwrap
	case "systemd", "systemd_run":
		return SandboxSystemdRun
	case "seatbelt", "sandbox_exec":
		return SandboxSandboxExec
	}
	if IsKnownSandboxBackend(id) {
		return id
	}
	return SandboxNone
}

// NormalizeSandboxAccess canonicalizes a mount access string ("" -> ro).
func NormalizeSandboxAccess(a string) string {
	switch strings.ToLower(strings.TrimSpace(a)) {
	case "rw", "write", "readwrite", "read-write":
		return SandboxAccessRW
	case "deny", "hide", "none", "masked":
		return SandboxAccessDeny
	default:
		return SandboxAccessRO
	}
}

// NormalizeSandboxConfig trims, de-duplicates and canonicalizes c.
func NormalizeSandboxConfig(c SandboxConfig) SandboxConfig {
	out := SandboxConfig{
		Backend:        NormalizeSandboxBackend(c.Backend),
		SSHAgent:       c.SSHAgent,
		GPU:            c.GPU,
		ContainerImage: strings.TrimSpace(c.ContainerImage),
	}
	if c.Network != nil {
		v := *c.Network
		out.Network = &v
	}
	seen := map[string]bool{}
	for _, b := range c.ExtraBinds {
		p := strings.TrimSpace(b.Path)
		if p == "" {
			continue
		}
		p = filepath.Clean(p)
		if seen[p] {
			continue
		}
		seen[p] = true
		out.ExtraBinds = append(out.ExtraBinds, SandboxBind{Path: p, Access: NormalizeSandboxAccess(b.Access)})
	}
	for k, v := range c.Paths {
		k = NormalizeSandboxBackend(k)
		v = strings.TrimSpace(v)
		if k == SandboxNone || v == "" {
			continue
		}
		if out.Paths == nil {
			out.Paths = map[string]string{}
		}
		out.Paths[k] = v
	}
	for k, v := range c.Projects {
		k = strings.TrimSpace(k)
		if k == "" {
			continue
		}
		k = filepath.Clean(k)
		ov := SandboxProjectOverride{ProjectRead: v.ProjectRead}
		if b := strings.TrimSpace(v.Backend); b != "" {
			ov.Backend = NormalizeSandboxBackend(b)
		}
		if ov.Backend == SandboxInherit && !ov.ProjectRead {
			continue
		}
		if out.Projects == nil {
			out.Projects = map[string]SandboxProjectOverride{}
		}
		out.Projects[k] = ov
	}
	return out
}

// Clone deep-copies c.
func (c SandboxConfig) Clone() SandboxConfig { return NormalizeSandboxConfig(c) }

// ProjectOverride returns the override whose project path contains dir (longest match).
func (c SandboxConfig) ProjectOverride(dir string) (SandboxProjectOverride, string, bool) {
	dir = strings.TrimSpace(dir)
	if dir == "" || len(c.Projects) == 0 {
		return SandboxProjectOverride{}, "", false
	}
	dir = filepath.Clean(dir)
	keys := make([]string, 0, len(c.Projects))
	for k := range c.Projects {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool { return len(keys[i]) > len(keys[j]) })
	for _, k := range keys {
		if dir == k || strings.HasPrefix(dir, k+string(filepath.Separator)) {
			return c.Projects[k], k, true
		}
	}
	return SandboxProjectOverride{}, "", false
}

// EffectiveBackend resolves the backend for a launch in dir (project override wins).
func (c SandboxConfig) EffectiveBackend(dir string) string {
	if ov, _, ok := c.ProjectOverride(dir); ok && ov.Backend != SandboxInherit {
		return ov.Backend
	}
	return NormalizeSandboxBackend(c.Backend)
}

// SandboxBackendOption is one row of the backend picker.
type SandboxBackendOption struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	NameZH      string `json:"name_zh,omitempty"`
	Desc        string `json:"desc,omitempty"`
	DescZH      string `json:"desc_zh,omitempty"`
	Kind        string `json:"kind,omitempty"` // none | namespace | lsm | container | vm
	Available   bool   `json:"available"`      // binary/kernel feature present and usable
	Implemented bool   `json:"implemented"`    // Kephal can launch agents through it
	Path        string `json:"path,omitempty"`
	Version     string `json:"version,omitempty"`
	Reason      string `json:"reason,omitempty"` // why unavailable / caveat
	ReasonZH    string `json:"reason_zh,omitempty"`
}

// Selectable reports whether the picker may switch to this backend.
func (o SandboxBackendOption) Selectable() bool {
	return o.ID == SandboxNone || (o.Available && o.Implemented)
}

// SandboxCapabilities is the settings payload for the Sandbox page.
type SandboxCapabilities struct {
	Config        SandboxConfig          `json:"config"`
	Backends      []SandboxBackendOption `json:"backends"`
	PolicyPreview string                 `json:"policy_preview,omitempty"`
}

// SandboxTestResult reports a "Test sandbox" probe.
type SandboxTestResult struct {
	Backend    string   `json:"backend"`
	OK         bool     `json:"ok"`
	Command    string   `json:"command,omitempty"`
	Output     string   `json:"output,omitempty"`
	Checks     []string `json:"checks,omitempty"`
	Error      string   `json:"error,omitempty"`
	DurationMs int64    `json:"duration_ms,omitempty"`
}

// SandboxBackendLabel returns a short display label for id.
func SandboxBackendLabel(id string) string {
	switch NormalizeSandboxBackend(id) {
	case SandboxBwrap:
		return "bubblewrap"
	case SandboxFirejail:
		return "Firejail"
	case SandboxSystemdRun:
		return "systemd-run"
	case SandboxNsjail:
		return "nsjail"
	case SandboxLandlock:
		return "Landlock"
	case SandboxPodman:
		return "Podman"
	case SandboxDocker:
		return "Docker"
	case SandboxSandboxExec:
		return "Seatbelt"
	case SandboxWindowsSandbox:
		return "Windows Sandbox"
	case SandboxWSL:
		return "WSL"
	default:
		return "Host"
	}
}

// SandboxIsContainer reports whether id is an OCI container backend.
func SandboxIsContainer(id string) bool {
	return slices.Contains([]string{SandboxPodman, SandboxDocker}, id)
}
