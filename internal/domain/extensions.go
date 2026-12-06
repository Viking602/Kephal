package domain

import (
	"maps"
	"slices"
	"strings"
)

// ExtensionOrigin identifies where a skill, MCP server, plugin, or hook originates.
type ExtensionOrigin string

const (
	OriginSystem        ExtensionOrigin = "system"
	OriginSharedAgents  ExtensionOrigin = "shared-agents"
	OriginProjectAgents ExtensionOrigin = "project-agents"
	OriginKephal        ExtensionOrigin = "kephal"
	OriginHostClaude    ExtensionOrigin = "host-claude"
	OriginHostCodex     ExtensionOrigin = "host-codex"
	OriginHostAGY       ExtensionOrigin = "host-agy"
	OriginHostPi        ExtensionOrigin = "host-pi"
)

// Project-native hook origins: hooks declared in a repository's own agent config
// files (e.g. <project>/.claude/settings.json) that Kephal imports into the
// isolated runtime profile so project guards keep working under Kephal.
const (
	OriginProjectClaude ExtensionOrigin = "project-claude"
	OriginProjectCodex  ExtensionOrigin = "project-codex"
	OriginProjectDim    ExtensionOrigin = "project-dim"
)

// ProjectOriginForRuntime returns the project-native origin tag for runtime rt.
func ProjectOriginForRuntime(rt string) ExtensionOrigin {
	id := strings.ToLower(strings.TrimSpace(rt))
	if id == "" {
		return OriginProjectAgents
	}
	return ExtensionOrigin("project-" + id)
}

// RuntimeIDFromProjectOrigin extracts the runtime ID from a "project-<rt>" origin
// tag. It returns "" for the runtime-neutral project .agents origin.
func RuntimeIDFromProjectOrigin(o ExtensionOrigin) string {
	if o == OriginProjectAgents {
		return ""
	}
	s := strings.ToLower(strings.TrimSpace(string(o)))
	if strings.HasPrefix(s, "project-") {
		return strings.TrimPrefix(s, "project-")
	}
	return ""
}

// User-level origins: items from the user's own agent config in $HOME
// (~/.claude/settings.json hooks + enabledPlugins, ~/.claude.json mcpServers,
// ~/.codex/hooks.json, ~/.codex/config.toml mcp_servers, ~/.dimcode/hooks.json,
// ~/.gemini/config/hooks.json + mcp_config.json, ~/.pi/agent/mcp.json)
// that Kephal imports into the isolated profile of that runtime only. Unlike the
// "host-<rt>" origins (one-off copies via Host Import), these are read live at
// every launch and toggled through the Shared*Overrides maps.
const (
	OriginUserClaude ExtensionOrigin = "user-claude"
	OriginUserCodex  ExtensionOrigin = "user-codex"
	OriginUserDim    ExtensionOrigin = "user-dim"
	OriginUserAGY    ExtensionOrigin = "user-agy"
	OriginUserPi     ExtensionOrigin = "user-pi"
)

// UserOriginForRuntime returns the user-level origin tag for runtime rt.
func UserOriginForRuntime(rt string) ExtensionOrigin {
	return ExtensionOrigin("user-" + strings.ToLower(strings.TrimSpace(rt)))
}

// RuntimeIDFromUserOrigin extracts the runtime ID from a "user-<rt>" origin tag.
func RuntimeIDFromUserOrigin(o ExtensionOrigin) string {
	s := strings.ToLower(strings.TrimSpace(string(o)))
	if strings.HasPrefix(s, "user-") {
		return strings.TrimPrefix(s, "user-")
	}
	return ""
}

// RuntimeBoundOrigin returns the single runtime an imported project-native or
// user-level item belongs to, or "" for runtime-neutral origins.
func RuntimeBoundOrigin(o ExtensionOrigin) string {
	if rt := RuntimeIDFromProjectOrigin(o); rt != "" {
		return rt
	}
	return RuntimeIDFromUserOrigin(o)
}

// IsAutoDiscoveredOrigin reports whether an item is read from files on every
// launch (shared/project .agents, project-native or user-level agent config)
// rather than stored in Kephal's managed lists. Such items are toggled through
// the Shared*Overrides maps and never edited in place.
func IsAutoDiscoveredOrigin(o ExtensionOrigin) bool {
	return o == OriginSharedAgents || o == OriginProjectAgents || RuntimeBoundOrigin(o) != ""
}

// IsAutoDiscoveredHookOrigin reports whether a hook originates from a file Kephal
// reads (shared/project .agents hooks.json or a project's native agent config)
// rather than from Kephal's own managed list. Such hooks are toggled through
// ExtensionSettings.SharedHookOverrides and never edited in place.
func IsAutoDiscoveredHookOrigin(o ExtensionOrigin) bool {
	return IsAutoDiscoveredOrigin(o)
}

// HostOriginForRuntime returns the canonical private-host origin tag for runtime rt
// (e.g. "claude" -> "host-claude"), scaling automatically to newly registered runtimes.
func HostOriginForRuntime(rt string) ExtensionOrigin {
	id := strings.ToLower(strings.TrimSpace(rt))
	if id == "" {
		return OriginKephal
	}
	return ExtensionOrigin("host-" + id)
}

// RuntimeIDFromHostOrigin extracts the runtime ID from a "host-<rt>" origin tag.
func RuntimeIDFromHostOrigin(o ExtensionOrigin) string {
	s := strings.ToLower(strings.TrimSpace(string(o)))
	if strings.HasPrefix(s, "host-") {
		return strings.TrimPrefix(s, "host-")
	}
	return ""
}

// ExtensionOverride records user-controlled enable/disable state and optional
// runtime targeting for auto-discovered shared/project .agents items without
// modifying source files on disk.
type ExtensionOverride struct {
	Disabled bool     `json:"disabled,omitempty"`
	Runtimes []string `json:"runtimes,omitempty"` // Empty means all registered runtimes.
}

// NormalizeRuntimeFilter canonicalizes a runtime allowlist.
// An empty slice means "all registered runtimes".
func NormalizeRuntimeFilter(runtimes []string) []string {
	if len(runtimes) == 0 {
		return nil
	}
	known := RegisteredRuntimeIDs()
	seen := make(map[string]bool, len(runtimes))
	for _, raw := range runtimes {
		id := strings.ToLower(strings.TrimSpace(raw))
		if id != "" && IsKnownRuntime(id) {
			seen[id] = true
		}
	}
	if len(seen) == 0 || len(seen) >= len(known) {
		return nil
	}
	out := make([]string, 0, len(seen))
	for _, id := range known {
		if seen[id] {
			out = append(out, id)
		}
	}
	return out
}

// RuntimeFilterAllows reports whether a runtime allowlist (empty = all) includes rt.
func RuntimeFilterAllows(runtimes []string, rt string) bool {
	target := strings.ToLower(strings.TrimSpace(rt))
	if target == "" {
		return false
	}
	if len(runtimes) == 0 {
		return true
	}
	for _, id := range runtimes {
		if strings.EqualFold(strings.TrimSpace(id), target) {
			return true
		}
	}
	return false
}

// ManagedSkill represents a skill explicitly created in or imported into Kephal.
type ManagedSkill struct {
	ID          string          `json:"id"`
	Name        string          `json:"name"`
	Description string          `json:"description,omitempty"`
	Path        string          `json:"path"` // Directory containing SKILL.md.
	Origin      ExtensionOrigin `json:"origin,omitempty"`
	Enabled     bool            `json:"enabled"`
	Runtimes    []string        `json:"runtimes,omitempty"`
}

// MCPTransport identifies the MCP server transport protocol.
type MCPTransport string

const (
	MCPTransportStdio MCPTransport = "stdio"
	MCPTransportHTTP  MCPTransport = "http"
)

// NormalizeMCPTransport canonicalizes a transport name.
func NormalizeMCPTransport(t MCPTransport) MCPTransport {
	switch strings.ToLower(strings.TrimSpace(string(t))) {
	case "http", "https", "streamable_http", "streamable-http", "sse":
		return MCPTransportHTTP
	default:
		return MCPTransportStdio
	}
}

const (
	BuiltinWorkspaceMCPID = "kephal"
	BuiltinComputerMCPID  = "kephal_computer"
	BuiltinBrowserMCPID   = "kephal_browser"
)

// CanonicalBuiltinMCPID maps built-in server IDs to their canonical IDs.
// It returns an empty string for other servers.
func CanonicalBuiltinMCPID(id string) string {
	switch strings.ToLower(strings.TrimSpace(id)) {
	case BuiltinWorkspaceMCPID:
		return BuiltinWorkspaceMCPID
	case BuiltinComputerMCPID:
		return BuiltinComputerMCPID
	case BuiltinBrowserMCPID:
		return BuiltinBrowserMCPID
	default:
		return ""
	}
}

// SplitBuiltinMCPToolName recognizes qualified tool names in runtime events,
// including the server IDs used in saved sessions.
func SplitBuiltinMCPToolName(title string) (server, tool string, ok bool) {
	title = strings.ToLower(strings.TrimSpace(title))
	separators := []string{"/", " · ", "."}
	if name, qualified := strings.CutPrefix(title, "mcp__"); qualified {
		title = name
		separators = []string{"__"}
	}
	for _, sep := range separators {
		prefix, suffix, found := strings.Cut(title, sep)
		if found {
			if id, name := CanonicalBuiltinMCPID(prefix), strings.TrimSpace(suffix); id != "" && name != "" {
				return id, name, true
			}
		}
	}
	return "", "", false
}

// MCPServerConfig describes a cross-agent MCP server definition.
type MCPServerConfig struct {
	ID                string            `json:"id"`
	Name              string            `json:"name,omitempty"`
	Description       string            `json:"description,omitempty"`
	Transport         MCPTransport      `json:"transport"`
	Command           string            `json:"command,omitempty"`
	Args              []string          `json:"args,omitempty"`
	Cwd               string            `json:"cwd,omitempty"`
	Env               map[string]string `json:"env,omitempty"`
	URL               string            `json:"url,omitempty"`
	Headers           map[string]string `json:"headers,omitempty"`
	BearerTokenEnv    string            `json:"bearer_token_env,omitempty"`
	StartupTimeoutSec int               `json:"startup_timeout_sec,omitempty"`
	ToolTimeoutSec    int               `json:"tool_timeout_sec,omitempty"`
	Origin            ExtensionOrigin   `json:"origin,omitempty"`
	SourcePath        string            `json:"source_path,omitempty"`
	Enabled           bool              `json:"enabled"`
	Runtimes          []string          `json:"runtimes,omitempty"`
}

// Clone returns a deep copy of MCPServerConfig.
func (c MCPServerConfig) Clone() MCPServerConfig {
	out := c
	out.Transport = NormalizeMCPTransport(c.Transport)
	out.Args = slices.Clone(c.Args)
	out.Env = maps.Clone(c.Env)
	out.Headers = maps.Clone(c.Headers)
	out.Runtimes = NormalizeRuntimeFilter(c.Runtimes)
	return out
}

// HookEvent identifies a normalized agent lifecycle hook event.
type HookEvent string

const (
	HookSessionStart      HookEvent = "SessionStart"
	HookUserPromptSubmit  HookEvent = "UserPromptSubmit"
	HookPreToolUse        HookEvent = "PreToolUse"
	HookPostToolUse       HookEvent = "PostToolUse"
	HookStop              HookEvent = "Stop"
	HookPreCompact        HookEvent = "PreCompact"
	HookPostCompact       HookEvent = "PostCompact"
	HookPermissionRequest HookEvent = "PermissionRequest"
	HookSessionEnd        HookEvent = "SessionEnd"
)

// SupportedHookEvents returns all canonical hook lifecycle events in UI display order.
func SupportedHookEvents() []HookEvent {
	return []HookEvent{
		HookSessionStart,
		HookUserPromptSubmit,
		HookPreToolUse,
		HookPostToolUse,
		HookStop,
		HookPreCompact,
		HookPostCompact,
		HookPermissionRequest,
		HookSessionEnd,
	}
}

// NormalizeHookEvent canonicalizes event names across Claude Code, Codex, and AGY.
func NormalizeHookEvent(raw HookEvent) HookEvent {
	switch strings.ToLower(strings.TrimSpace(string(raw))) {
	case "sessionstart", "session_start":
		return HookSessionStart
	case "userpromptsubmit", "user_prompt_submit", "preinvocation", "pre_invocation", "preprompt":
		return HookUserPromptSubmit
	case "pretooluse", "pre_tool_use":
		return HookPreToolUse
	case "posttooluse", "post_tool_use":
		return HookPostToolUse
	case "stop", "postresponse", "post_response", "postinvocation", "post_invocation":
		return HookStop
	case "precompact", "pre_compact":
		return HookPreCompact
	case "postcompact", "post_compact":
		return HookPostCompact
	case "permissionrequest", "permission_request":
		return HookPermissionRequest
	case "sessionend", "session_end":
		return HookSessionEnd
	default:
		return ""
	}
}

// HookEventSupportsRuntime reports whether runtime rt natively (or via Kephal shim) supports event.
func HookEventSupportsRuntime(ev HookEvent, rt string) bool {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" || !IsKnownRuntime(rt) {
		return false
	}
	switch NormalizeHookEvent(ev) {
	case HookSessionStart, HookUserPromptSubmit, HookPreToolUse, HookPostToolUse, HookStop:
		return true
	case HookPreCompact, HookPostCompact, HookSessionEnd:
		return rt == "claude" || rt == "codex" || rt == "pi"
	case HookPermissionRequest:
		return rt == "claude" || rt == "codex" || rt == "dim"
	default:
		return false
	}
}

// HookMode controls whether a hook runs via Kephal's cross-agent shim or raw native command.
type HookMode string

const (
	HookModeUnified HookMode = "unified" // Wrapped with `kephal hook-shim` for normalized env/exit-code behavior across all CLIs.
	HookModeNative  HookMode = "native"  // Direct raw shell command passed straight to the CLI hook runner.
)

// NormalizeHookMode canonicalizes hook execution mode (defaults to unified).
func NormalizeHookMode(m HookMode) HookMode {
	if strings.EqualFold(strings.TrimSpace(string(m)), string(HookModeNative)) {
		return HookModeNative
	}
	return HookModeUnified
}

// HookConfig describes one managed or imported lifecycle hook rule.
type HookConfig struct {
	ID             string          `json:"id"`
	Name           string          `json:"name,omitempty"`
	Description    string          `json:"description,omitempty"`
	Event          HookEvent       `json:"event"`
	Matcher        string          `json:"matcher,omitempty"` // Optional tool/source regex matcher (e.g. Bash|run_command or *)
	Command        string          `json:"command"`           // Shell command executed when event fires (or display label for script hooks)
	ScriptPluginID string          `json:"script_plugin_id,omitempty"`
	ScriptDir      string          `json:"script_dir,omitempty"`
	ScriptHandler  string          `json:"script_handler,omitempty"`
	Cwd            string          `json:"cwd,omitempty"` // Optional working directory (e.g. plugin root)
	TimeoutSec     int             `json:"timeout_sec,omitempty"`
	Mode           HookMode        `json:"mode,omitempty"` // "unified" (default) or "native"
	Origin         ExtensionOrigin `json:"origin,omitempty"`
	SourcePath     string          `json:"source_path,omitempty"`
	Enabled        bool            `json:"enabled"`
	Runtimes       []string        `json:"runtimes,omitempty"`
	// ProjectPath scopes a Kephal-managed hook to one repository (and all of its
	// worktrees). Empty means the hook is global and applies to every project.
	ProjectPath string `json:"project_path,omitempty"`
}

// IsScriptHook reports whether this hook executes an embedded moejs script plugin handler.
func (h HookConfig) IsScriptHook() bool {
	return strings.TrimSpace(h.ScriptDir) != "" && strings.TrimSpace(h.ScriptHandler) != ""
}

// Clone returns a normalized deep copy of HookConfig.
func (h HookConfig) Clone() HookConfig {
	out := h
	out.Event = NormalizeHookEvent(h.Event)
	out.Mode = NormalizeHookMode(h.Mode)
	out.Runtimes = NormalizeRuntimeFilter(h.Runtimes)
	return out
}

// PluginFormat identifies the manifest format of a plugin bundle.
type PluginFormat string

const (
	PluginFormatClaude  PluginFormat = "claude"
	PluginFormatCodex   PluginFormat = "codex"
	PluginFormatAGY     PluginFormat = "agy"
	PluginFormatPi      PluginFormat = "pi"
	PluginFormatScript  PluginFormat = "script"
	PluginFormatGeneric PluginFormat = "generic"
)

// PluginScriptConfig describes an embedded moejs JavaScript/TypeScript plugin entrypoint
// and its sandbox resource & capability grants.
type PluginScriptConfig struct {
	Entry         string   `json:"entry"`
	TimeoutMs     int      `json:"timeout_ms,omitempty"`
	MemoryLimitMB int      `json:"memory_limit_mb,omitempty"`
	Permissions   []string `json:"permissions,omitempty"`
}

// PluginCommandSpec describes a slash command contributed by a moejs script plugin.
type PluginCommandSpec struct {
	PluginID    string `json:"plugin_id,omitempty"`
	PluginName  string `json:"plugin_name,omitempty"`
	Name        string `json:"name"`
	Title       string `json:"title,omitempty"`
	Description string `json:"description,omitempty"`
	Handler     string `json:"handler,omitempty"`
}

// PluginToolSpec describes an MCP tool contributed by a moejs script plugin.
type PluginToolSpec struct {
	PluginID    string `json:"plugin_id,omitempty"`
	PluginName  string `json:"plugin_name,omitempty"`
	PluginDir   string `json:"plugin_dir,omitempty"`
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	Handler     string `json:"handler,omitempty"`
	ReadOnly    bool   `json:"read_only,omitempty"`
	InputSchema string `json:"input_schema,omitempty"` // Optional JSON schema object string
}

// PluginHookSpec describes a lifecycle hook contributed by a moejs script plugin.
type PluginHookSpec struct {
	Event      HookEvent `json:"event"`
	Matcher    string    `json:"matcher,omitempty"`
	Handler    string    `json:"handler,omitempty"`
	TimeoutSec int       `json:"timeout_sec,omitempty"`
}

// PluginBadge is a lightweight declarative status pill rendered natively by the Kephal UI.
type PluginBadge struct {
	PluginID string `json:"plugin_id,omitempty"`
	ID       string `json:"id"`
	Label    string `json:"label"`
	Value    string `json:"value,omitempty"`
	Tone     string `json:"tone,omitempty"` // neutral, accent, success, warning, danger
	Tooltip  string `json:"tooltip,omitempty"`
	Command  string `json:"command,omitempty"` // Optional plugin command name invoked on click
}

// PluginLogEntry captures one console.log/info/warn/error line emitted by a script plugin.
type PluginLogEntry struct {
	Timestamp string `json:"timestamp"`
	Level     string `json:"level"`
	Message   string `json:"message"`
}

// PluginInvokeResult is the structured result returned by executing a moejs plugin handler.
type PluginInvokeResult struct {
	OK         bool             `json:"ok"`
	PluginID   string           `json:"plugin_id,omitempty"`
	Handler    string           `json:"handler,omitempty"`
	ValueJSON  string           `json:"value_json,omitempty"`
	Text       string           `json:"text,omitempty"`
	InsertText string           `json:"insert_text,omitempty"`
	Prompt     string           `json:"prompt,omitempty"`
	Toast      string           `json:"toast,omitempty"`
	ToastLevel string           `json:"toast_level,omitempty"`
	Badges     []PluginBadge    `json:"badges,omitempty"`
	Logs       []PluginLogEntry `json:"logs,omitempty"`
	LatencyMs  int64            `json:"latency_ms"`
	Error      string           `json:"error,omitempty"`
}

// ManagedPlugin represents a plugin bundle explicitly imported or registered in Kephal.
type ManagedPlugin struct {
	ID          string          `json:"id"`
	Name        string          `json:"name"`
	Version     string          `json:"version,omitempty"`
	Description string          `json:"description,omitempty"`
	Path        string          `json:"path"`             // Plugin root directory
	Source      string          `json:"source,omitempty"` // Original install spec (e.g. npm:@scope/pkg, git:github.com/u/r)
	Format      PluginFormat    `json:"format,omitempty"`
	Origin      ExtensionOrigin `json:"origin,omitempty"`
	Enabled     bool            `json:"enabled"`
	Runtimes    []string        `json:"runtimes,omitempty"`
}

// ProjectExtensionOverride stores per-project enable/disable overrides keyed by item key.
// Map entry presence overrides global enabled state (true = force enable, false = force disable);
// absence inherits the global enabled state.
type ProjectExtensionOverride struct {
	Skills  map[string]bool `json:"skills,omitempty"`
	MCPs    map[string]bool `json:"mcps,omitempty"`
	Plugins map[string]bool `json:"plugins,omitempty"`
	Hooks   map[string]bool `json:"hooks,omitempty"`
}

// IsEmpty reports whether no per-project overrides are defined.
func (p ProjectExtensionOverride) IsEmpty() bool {
	return len(p.Skills) == 0 && len(p.MCPs) == 0 && len(p.Plugins) == 0 && len(p.Hooks) == 0
}

// OverrideCount returns the total number of explicit per-project overrides.
func (p ProjectExtensionOverride) OverrideCount() int {
	return len(p.Skills) + len(p.MCPs) + len(p.Plugins) + len(p.Hooks)
}

// Clone returns a deep copy of ProjectExtensionOverride.
func (p ProjectExtensionOverride) Clone() ProjectExtensionOverride {
	return ProjectExtensionOverride{
		Skills:  maps.Clone(p.Skills),
		MCPs:    maps.Clone(p.MCPs),
		Plugins: maps.Clone(p.Plugins),
		Hooks:   maps.Clone(p.Hooks),
	}
}

// ExtensionSettings persists Kephal's clean-startup policy, .agents overrides,
// managed Skills / MCP / Plugins / Hooks, and per-project overrides in extensions.json.
type ExtensionSettings struct {
	Version               int                                 `json:"version,omitempty"`
	CleanStartup          *bool                               `json:"clean_startup,omitempty"`
	SharedSkillOverrides  map[string]ExtensionOverride        `json:"shared_skill_overrides,omitempty"`
	ManagedSkills         []ManagedSkill                      `json:"managed_skills,omitempty"`
	SharedMCPOverrides    map[string]ExtensionOverride        `json:"shared_mcp_overrides,omitempty"`
	MCPServers            []MCPServerConfig                   `json:"mcp_servers,omitempty"`
	SharedPluginOverrides map[string]ExtensionOverride        `json:"shared_plugin_overrides,omitempty"`
	ManagedPlugins        []ManagedPlugin                     `json:"managed_plugins,omitempty"`
	SharedHookOverrides   map[string]ExtensionOverride        `json:"shared_hook_overrides,omitempty"`
	Hooks                 []HookConfig                        `json:"hooks,omitempty"`
	ProjectOverrides      map[string]ProjectExtensionOverride `json:"project_overrides,omitempty"`
	// ProjectNativeHooks controls whether hooks declared in a project's own agent
	// config files (.claude/settings.json, .claude/settings.local.json,
	// .codex/hooks.json, .dimcode/hooks.json) are imported into the isolated
	// runtime profile. Nil means enabled (the default).
	ProjectNativeHooks *bool `json:"project_native_hooks,omitempty"`
	// UserLevelImport controls whether the user's own agent config in $HOME
	// (hooks, MCP servers, enabled Claude plugins) is imported into the isolated
	// runtime profile of that runtime. Nil means enabled (the default). Single
	// items are switched off through SharedHookOverrides / SharedMCPOverrides /
	// SharedPluginOverrides.
	UserLevelImport *bool `json:"user_level_import,omitempty"`
}

// DefaultExtensionSettings returns clean-startup defaults (strict host isolation ON,
// universal .agents auto-read ON, built-in agent system items preserved).
func DefaultExtensionSettings() ExtensionSettings {
	on := true
	return ExtensionSettings{
		Version:               2,
		CleanStartup:          &on,
		SharedSkillOverrides:  map[string]ExtensionOverride{},
		SharedMCPOverrides:    map[string]ExtensionOverride{},
		SharedPluginOverrides: map[string]ExtensionOverride{},
		SharedHookOverrides:   map[string]ExtensionOverride{},
		ProjectOverrides:      map[string]ProjectExtensionOverride{},
	}
}

// IsCleanStartupEnabled reports whether clean startup isolation is active (defaults to true).
func (s ExtensionSettings) IsCleanStartupEnabled() bool {
	if s.CleanStartup == nil {
		return true
	}
	return *s.CleanStartup
}

// IsUserLevelImportEnabled reports whether user-level agent config is imported
// into isolated runtime profiles (defaults to true).
func (s ExtensionSettings) IsUserLevelImportEnabled() bool {
	if s.UserLevelImport == nil {
		return true
	}
	return *s.UserLevelImport
}

// IsProjectNativeHooksEnabled reports whether project-native hook files are
// imported into isolated runtime profiles (defaults to true).
func (s ExtensionSettings) IsProjectNativeHooksEnabled() bool {
	if s.ProjectNativeHooks == nil {
		return true
	}
	return *s.ProjectNativeHooks
}

func cloneOverrideMap(in map[string]ExtensionOverride) map[string]ExtensionOverride {
	out := make(map[string]ExtensionOverride, len(in))
	for k, v := range in {
		key := strings.TrimSpace(k)
		if key == "" {
			continue
		}
		v.Runtimes = NormalizeRuntimeFilter(v.Runtimes)
		if v.Disabled || len(v.Runtimes) > 0 {
			out[key] = v
		}
	}
	return out
}

// Clone returns a normalized deep copy of ExtensionSettings.
func (s ExtensionSettings) Clone() ExtensionSettings {
	cleanOn := s.IsCleanStartupEnabled()
	out := ExtensionSettings{
		Version:               max(2, s.Version),
		CleanStartup:          &cleanOn,
		SharedSkillOverrides:  cloneOverrideMap(s.SharedSkillOverrides),
		SharedMCPOverrides:    cloneOverrideMap(s.SharedMCPOverrides),
		SharedPluginOverrides: cloneOverrideMap(s.SharedPluginOverrides),
		SharedHookOverrides:   cloneOverrideMap(s.SharedHookOverrides),
		ProjectOverrides:      make(map[string]ProjectExtensionOverride, len(s.ProjectOverrides)),
	}
	if s.ProjectNativeHooks != nil {
		v := *s.ProjectNativeHooks
		out.ProjectNativeHooks = &v
	}
	if s.UserLevelImport != nil {
		v := *s.UserLevelImport
		out.UserLevelImport = &v
	}
	if len(s.ManagedSkills) > 0 {
		out.ManagedSkills = make([]ManagedSkill, 0, len(s.ManagedSkills))
		for _, sk := range s.ManagedSkills {
			c := sk
			c.Runtimes = NormalizeRuntimeFilter(sk.Runtimes)
			out.ManagedSkills = append(out.ManagedSkills, c)
		}
	}
	if len(s.MCPServers) > 0 {
		out.MCPServers = make([]MCPServerConfig, 0, len(s.MCPServers))
		for _, srv := range s.MCPServers {
			out.MCPServers = append(out.MCPServers, srv.Clone())
		}
	}
	if len(s.ManagedPlugins) > 0 {
		out.ManagedPlugins = make([]ManagedPlugin, 0, len(s.ManagedPlugins))
		for _, pl := range s.ManagedPlugins {
			c := pl
			c.Runtimes = NormalizeRuntimeFilter(pl.Runtimes)
			out.ManagedPlugins = append(out.ManagedPlugins, c)
		}
	}
	if len(s.Hooks) > 0 {
		out.Hooks = make([]HookConfig, 0, len(s.Hooks))
		for _, hk := range s.Hooks {
			out.Hooks = append(out.Hooks, hk.Clone())
		}
	}
	for pk, pov := range s.ProjectOverrides {
		key := strings.TrimSpace(pk)
		if key == "" || pov.IsEmpty() {
			continue
		}
		out.ProjectOverrides[key] = pov.Clone()
	}
	return out
}

// SkillItem is one visible skill entry surfaced in Kephal's Extensions UI.
type SkillItem struct {
	Key         string          `json:"key"`
	Name        string          `json:"name"`
	Description string          `json:"description,omitempty"`
	Path        string          `json:"path"` // Directory containing SKILL.md
	SkillFile   string          `json:"skill_file,omitempty"`
	Origin      ExtensionOrigin `json:"origin"`
	PluginID    string          `json:"plugin_id,omitempty"` // Non-empty when unpacked from an enabled plugin
	Enabled     bool            `json:"enabled"`
	ReadOnly    bool            `json:"read_only,omitempty"`
	Runtimes    []string        `json:"runtimes,omitempty"`
	Editable    bool            `json:"editable,omitempty"`
}

// MCPItem is one visible MCP server entry surfaced in Kephal's Extensions UI.
type MCPItem struct {
	Key      string          `json:"key"`
	Config   MCPServerConfig `json:"config"`
	PluginID string          `json:"plugin_id,omitempty"`
	ReadOnly bool            `json:"read_only,omitempty"`
}

// PluginItem is one visible plugin bundle surfaced in Kephal's Extensions UI,
// including unpacked counts of its Skills, MCPs, Hooks, embedded moejs script
// capabilities, and any Claude-native extras.
type PluginItem struct {
	Key               string              `json:"key"`
	ID                string              `json:"id"`
	Name              string              `json:"name"`
	Version           string              `json:"version,omitempty"`
	Description       string              `json:"description,omitempty"`
	Path              string              `json:"path"`
	Source            string              `json:"source,omitempty"`
	Format            PluginFormat        `json:"format"`
	Origin            ExtensionOrigin     `json:"origin"`
	Enabled           bool                `json:"enabled"`
	Runtimes          []string            `json:"runtimes,omitempty"`
	SkillNames        []string            `json:"skill_names,omitempty"`
	MCPIDs            []string            `json:"mcp_ids,omitempty"`
	HookEvents        []HookEvent         `json:"hook_events,omitempty"`
	ClaudeNativeExtra []string            `json:"claude_native_extra,omitempty"` // e.g. ["commands", "agents", "lsp"]
	PiNativeExtra     []string            `json:"pi_native_extra,omitempty"`     // e.g. ["extensions", "prompts", "themes"]
	PiCompat          *PiCompatReport     `json:"pi_compat,omitempty"`           // Static Kephal RPC compatibility report for Pi plugins
	Script            *PluginScriptConfig `json:"script,omitempty"`
	ScriptCommands    []PluginCommandSpec `json:"script_commands,omitempty"`
	ScriptTools       []PluginToolSpec    `json:"script_tools,omitempty"`
	ScriptHooks       []PluginHookSpec    `json:"script_hooks,omitempty"`
	BadgeHandler      string              `json:"badge_handler,omitempty"`
	ScriptError       string              `json:"script_error,omitempty"`
}

// HookItem is one visible lifecycle hook entry surfaced in Kephal's Extensions UI.
type HookItem struct {
	Key      string     `json:"key"`
	Config   HookConfig `json:"config"`
	PluginID string     `json:"plugin_id,omitempty"`
	ReadOnly bool       `json:"read_only,omitempty"`
}

// HostSkillCandidate describes a skill found in a private host CLI folder.
type HostSkillCandidate struct {
	Key         string          `json:"key"`
	Name        string          `json:"name"`
	Description string          `json:"description,omitempty"`
	Path        string          `json:"path"`
	Origin      ExtensionOrigin `json:"origin"`
	Imported    bool            `json:"imported,omitempty"`
}

// HostMCPCandidate describes an MCP server found in a private host CLI config.
type HostMCPCandidate struct {
	Key      string          `json:"key"`
	Config   MCPServerConfig `json:"config"`
	Imported bool            `json:"imported,omitempty"`
}

// HostPluginCandidate describes a plugin bundle found in a private host CLI folder.
type HostPluginCandidate struct {
	Key               string          `json:"key"`
	ID                string          `json:"id"`
	Name              string          `json:"name"`
	Version           string          `json:"version,omitempty"`
	Description       string          `json:"description,omitempty"`
	Path              string          `json:"path"`
	Source            string          `json:"source,omitempty"`
	Format            PluginFormat    `json:"format"`
	Origin            ExtensionOrigin `json:"origin"`
	SkillCount        int             `json:"skill_count"`
	MCPCount          int             `json:"mcp_count"`
	HookCount         int             `json:"hook_count"`
	ClaudeNativeExtra []string        `json:"claude_native_extra,omitempty"`
	PiNativeExtra     []string        `json:"pi_native_extra,omitempty"`
	Imported          bool            `json:"imported,omitempty"`
}

// HostHookCandidate describes a lifecycle hook found in a private host CLI config.
type HostHookCandidate struct {
	Key      string     `json:"key"`
	Config   HookConfig `json:"config"`
	Imported bool       `json:"imported,omitempty"`
}

// MCPProbeResult captures live MCP server connectivity and exposed tool metadata.
type MCPProbeResult struct {
	OK            bool     `json:"ok"`
	ServerName    string   `json:"server_name,omitempty"`
	ServerVersion string   `json:"server_version,omitempty"`
	ToolCount     int      `json:"tool_count"`
	Tools         []string `json:"tools,omitempty"`
	LatencyMs     int64    `json:"latency_ms"`
	Error         string   `json:"error,omitempty"`
}

// HookTestResult captures dry-run execution output when testing a hook in Settings.
type HookTestResult struct {
	OK        bool   `json:"ok"`
	Blocked   bool   `json:"blocked,omitempty"`
	ExitCode  int    `json:"exit_code"`
	Stdout    string `json:"stdout,omitempty"`
	Stderr    string `json:"stderr,omitempty"`
	LatencyMs int64  `json:"latency_ms"`
	Error     string `json:"error,omitempty"`
}

// RuntimeIsolationSummary summarizes what a single agent runtime actually receives
// under the current materialized clean-startup profile.
type RuntimeIsolationSummary struct {
	Runtime            string   `json:"runtime"`
	CleanStartup       bool     `json:"clean_startup"`
	ProfileHash        string   `json:"profile_hash,omitempty"`
	EnabledSkillCount  int      `json:"enabled_skill_count"`
	DisabledSkillCount int      `json:"disabled_skill_count"`
	EnabledMCPCount    int      `json:"enabled_mcp_count"`
	EnabledPluginCount int      `json:"enabled_plugin_count"`
	EnabledHookCount   int      `json:"enabled_hook_count"`
	SystemItemCount    int      `json:"system_item_count"`
	IsolatedSources    []string `json:"isolated_sources,omitempty"`
	// ActiveHooks lists every hook materialized into this runtime's profile for
	// the current project, with where each one came from.
	ActiveHooks []ActiveHook `json:"active_hooks,omitempty"`
	// ActiveMCPs lists every MCP server written into this runtime's profile.
	ActiveMCPs []ActiveMCP `json:"active_mcps,omitempty"`
}

// ActiveMCP is one MCP server a runtime profile actually receives. It never
// carries env values or headers.
type ActiveMCP struct {
	Key      string          `json:"key"`
	ID       string          `json:"id"`
	Source   HookSource      `json:"source"`
	Origin   ExtensionOrigin `json:"origin,omitempty"`
	PluginID string          `json:"plugin_id,omitempty"`
}

// SkippedImport records a user-level item that was found but not imported.
type SkippedImport struct {
	Kind   string `json:"kind"` // "plugin", "hook", "mcp"
	Name   string `json:"name"`
	Reason string `json:"reason"`
}

// HookSource classifies where an active hook came from.
type HookSource string

const (
	HookSourceKephal  HookSource = "kephal"  // Kephal-managed hook list (Settings > Hooks).
	HookSourceShared  HookSource = "shared"  // ~/.agents/hooks.json
	HookSourceProject HookSource = "project" // <project>/.agents/hooks.json or the project's native agent config.
	HookSourceUser    HookSource = "user"    // The user's own agent config in $HOME (e.g. ~/.claude/settings.json).
	HookSourcePlugin  HookSource = "plugin"  // An enabled plugin bundle.
	HookSourceBuiltin HookSource = "builtin" // Kephal built-in guard (e.g. desktop input guard).
)

// ActiveHook is one hook that a runtime profile actually receives.
type ActiveHook struct {
	Key        string          `json:"key"`
	Name       string          `json:"name"`
	Event      HookEvent       `json:"event"`
	Matcher    string          `json:"matcher,omitempty"`
	Source     HookSource      `json:"source"`
	Origin     ExtensionOrigin `json:"origin,omitempty"`
	SourcePath string          `json:"source_path,omitempty"`
	PluginID   string          `json:"plugin_id,omitempty"`
}

// ExtensionsState is the complete snapshot returned by extensions IPC endpoints.
type ExtensionsState struct {
	Settings        ExtensionSettings                  `json:"settings"`
	Skills          []SkillItem                        `json:"skills"`
	MCPs            []MCPItem                          `json:"mcps"`
	Plugins         []PluginItem                       `json:"plugins"`
	Hooks           []HookItem                         `json:"hooks"`
	SystemSkills    map[string][]AgentCommand          `json:"system_skills,omitempty"`
	HostSkills      []HostSkillCandidate               `json:"host_skills,omitempty"`
	HostMCPs        []HostMCPCandidate                 `json:"host_mcps,omitempty"`
	HostPlugins     []HostPluginCandidate              `json:"host_plugins,omitempty"`
	HostHooks       []HostHookCandidate                `json:"host_hooks,omitempty"`
	Summaries       map[string]RuntimeIsolationSummary `json:"summaries,omitempty"`
	SharedAgentsDir string                             `json:"shared_agents_dir,omitempty"`
	DataDir         string                             `json:"data_dir,omitempty"`
	// SkippedUserItems lists user-level items Kephal found but could not import.
	SkippedUserItems []SkippedImport `json:"skipped_user_items,omitempty"`
}

// PiCompatLevel classifies how well a Pi plugin/package works inside Kephal's
// isolated headless RPC runtime (`pi --mode rpc`, 0-intrusion private store).
type PiCompatLevel string

const (
	PiCompatCompatible   PiCompatLevel = "compatible"
	PiCompatPartial      PiCompatLevel = "partial"
	PiCompatIncompatible PiCompatLevel = "incompatible"
	PiCompatUnknown      PiCompatLevel = "unknown"
)

// PiCompatIssue describes one concrete compatibility finding or advisory for a Pi plugin.
type PiCompatIssue struct {
	Code     string `json:"code"`
	Severity string `json:"severity"` // "error" | "warning" | "info"
	Title    string `json:"title"`
	TitleZH  string `json:"title_zh,omitempty"`
	Detail   string `json:"detail"`
	DetailZH string `json:"detail_zh,omitempty"`
}

// PiCompatReport summarizes compatibility of a Pi package/plugin with the current
// Kephal runtime (OS, arch, headless RPC mode, builtin:mcp, no-Anthropic policy).
type PiCompatReport struct {
	Level          PiCompatLevel   `json:"level"`
	HardBlocked    bool            `json:"hard_blocked,omitempty"`
	Summary        string          `json:"summary"`
	SummaryZH      string          `json:"summary_zh,omitempty"`
	Inspected      bool            `json:"inspected,omitempty"`
	Capabilities   []string        `json:"capabilities,omitempty"`
	RequiredOS     []string        `json:"required_os,omitempty"`
	RequiredNode   string          `json:"required_node,omitempty"`
	HasPostinstall bool            `json:"has_postinstall,omitempty"`
	Issues         []PiCompatIssue `json:"issues,omitempty"`
}

// PiMarketplacePackage represents one browsable package in the Pi Plugin Marketplace
// backed by npm registry `keywords:pi-package` discovery + compatibility assessment.
type PiMarketplacePackage struct {
	Name             string         `json:"name"`
	Version          string         `json:"version"`
	Description      string         `json:"description,omitempty"`
	Source           string         `json:"source"`
	Author           string         `json:"author,omitempty"`
	License          string         `json:"license,omitempty"`
	Keywords         []string       `json:"keywords,omitempty"`
	Category         string         `json:"category,omitempty"`
	MonthlyDownloads int64          `json:"monthly_downloads,omitempty"`
	WeeklyDownloads  int64          `json:"weekly_downloads,omitempty"`
	UpdatedAt        string         `json:"updated_at,omitempty"`
	NPMURL           string         `json:"npm_url,omitempty"`
	RepositoryURL    string         `json:"repository_url,omitempty"`
	HomepageURL      string         `json:"homepage_url,omitempty"`
	Installed        bool           `json:"installed,omitempty"`
	InstalledKey     string         `json:"installed_key,omitempty"`
	InstalledVersion string         `json:"installed_version,omitempty"`
	Compat           PiCompatReport `json:"compat"`
}

// PiMarketplaceSearchResult is returned by `extensions.pi_market.search`.
type PiMarketplaceSearchResult struct {
	Query       string                 `json:"query,omitempty"`
	Category    string                 `json:"category,omitempty"`
	Sort        string                 `json:"sort,omitempty"`
	Total       int                    `json:"total"`
	Offset      int                    `json:"offset,omitempty"`
	HasMore     bool                   `json:"has_more,omitempty"`
	Packages    []PiMarketplacePackage `json:"packages"`
	FromCache   bool                   `json:"from_cache,omitempty"`
	RefreshedAt string                 `json:"refreshed_at,omitempty"`
}

// PiCompatCheckResult is returned by `extensions.pi_market.check_compat` for any
// marketplace package, npm specifier, git URL, or local file/directory BEFORE installing.
type PiCompatCheckResult struct {
	Source           string         `json:"source"`
	Name             string         `json:"name,omitempty"`
	Version          string         `json:"version,omitempty"`
	Description      string         `json:"description,omitempty"`
	Author           string         `json:"author,omitempty"`
	License          string         `json:"license,omitempty"`
	RepositoryURL    string         `json:"repository_url,omitempty"`
	HomepageURL      string         `json:"homepage_url,omitempty"`
	NPMURL           string         `json:"npm_url,omitempty"`
	UnpackedBytes    int64          `json:"unpacked_bytes,omitempty"`
	AlreadyInstalled bool           `json:"already_installed,omitempty"`
	InstalledKey     string         `json:"installed_key,omitempty"`
	InstalledVersion string         `json:"installed_version,omitempty"`
	Compat           PiCompatReport `json:"compat"`
}
