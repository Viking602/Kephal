package extensions

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	goruntime "runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	"vortex/internal/platform"
	agent "vortex/internal/runtime"
)

// MaterializeOptions provides the context needed to compile an isolated runtime
// profile for a single agent CLI invocation.
type MaterializeOptions struct {
	DataDir            string
	HomeDir            string
	Worktree           string
	ProjectPath        string // Canonical repository root for project-level overrides (even when running in a git worktree).
	Runtime            string
	Settings           domain.ExtensionSettings
	ReadOnlyPlan       bool   // True for Claude approval-required plan mode (no MCP tools).
	EnableWorkspaceMCP bool   // Inject built-in `vortex` workspace & sibling-session collaboration MCP across all runtimes.
	ComputerUseEnabled bool   // Inject host-managed vortex_computer MCP and suppress duplicate raw cua-driver skill/MCP.
	EnableDesktopGuard bool   // Inject cross-runtime PreToolUse desktop-input shell guard & Codex prefix_rule.
	VortexExe          string // Absolute path to vortex binary for `vortex hook-shim`, `computer-mcp`, and `guard-desktop-input`.
	CodexExe           string // Optional custom codex executable for auto-signing Codex hook trusted_hash.
	SkipTrustRPC       bool   // Set in offline unit tests to skip spawning codex app-server for trusted_hash lookup.
}

// RuntimeMaterializer builds an isolated runtime profile for one agent CLI (DIP/OCP).
type RuntimeMaterializer interface {
	RuntimeID() string
	Materialize(opts MaterializeOptions, plan resolvedPlan) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error)
}

type resolvedPlan struct {
	ProfileHash          string
	EnabledSkills        []domain.SkillItem
	DisabledSkills       []domain.SkillItem
	EnabledMCPs          []domain.MCPItem
	EnabledPlugins       []UnpackedPlugin
	EnabledHooks         []domain.HookItem
	ClaudeNativePlugDirs []string
	SystemItems          []domain.AgentCommand
}

var (
	materializerMu sync.Mutex
	materializers  = map[string]RuntimeMaterializer{
		"claude": claudeMaterializer{},
		"codex":  codexMaterializer{},
		"agy":    agyMaterializer{},
	}
)

// ProjectOverrideKey returns the canonical project key used in ExtensionSettings.ProjectOverrides.
func ProjectOverrideKey(projectPath string) string {
	return canonicalDirKey(projectPath)
}

// Materialize compiles an isolated RuntimeProfile for opts.Runtime so the agent
// process loads ONLY:
//  1. Its own built-in system capabilities,
//  2. Enabled universal .agents / .agent items (Skills, MCP, Plugins, Hooks), and
//  3. Enabled Vortex-managed / imported extensions, honoring per-project overrides.
func Materialize(opts MaterializeOptions) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	rt := strings.ToLower(strings.TrimSpace(opts.Runtime))
	home := strings.TrimSpace(opts.HomeDir)
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	opts.Runtime = rt
	opts.HomeDir = home
	if strings.TrimSpace(opts.VortexExe) == "" {
		if exe, err := os.Executable(); err == nil {
			opts.VortexExe = exe
		}
	}

	plan := buildResolvedPlan(opts)
	summary := domain.RuntimeIsolationSummary{
		Runtime:            rt,
		CleanStartup:       opts.Settings.IsCleanStartupEnabled(),
		ProfileHash:        plan.ProfileHash,
		EnabledSkillCount:  len(plan.EnabledSkills),
		DisabledSkillCount: len(plan.DisabledSkills),
		EnabledMCPCount:    len(plan.EnabledMCPs),
		EnabledPluginCount: len(plan.EnabledPlugins),
		EnabledHookCount:   len(plan.EnabledHooks),
		SystemItemCount:    len(plan.SystemItems),
	}

	if !opts.Settings.IsCleanStartupEnabled() {
		return &agent.RuntimeProfile{
			Hash:          "unmanaged-" + plan.ProfileHash,
			CleanStartup:  false,
			EnabledSkills: toAgentSkillCommands(rt, plan.EnabledSkills),
			EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
			MCPServers:    mcpConfigs(plan.EnabledMCPs),
		}, summary, nil
	}

	m, ok := materializers[rt]
	if !ok {
		return &agent.RuntimeProfile{
			Hash:          plan.ProfileHash,
			CleanStartup:  true,
			EnabledSkills: toAgentSkillCommands(rt, plan.EnabledSkills),
			EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
			MCPServers:    mcpConfigs(plan.EnabledMCPs),
		}, summary, nil
	}

	materializerMu.Lock()
	defer materializerMu.Unlock()
	return m.Materialize(opts, plan)
}

// SummarizeAll computes non-destructive isolation summaries for all registered
// runtimes (without needing to start any CLI subprocesses).
func SummarizeAll(settings domain.ExtensionSettings, home, worktree, projectPath string) map[string]domain.RuntimeIsolationSummary {
	h := strings.TrimSpace(home)
	if h == "" {
		h, _ = os.UserHomeDir()
	}
	rts := domain.RegisteredRuntimeIDs()
	out := make(map[string]domain.RuntimeIsolationSummary, len(rts))
	for _, rt := range rts {
		plan := buildResolvedPlan(MaterializeOptions{
			HomeDir:     h,
			Worktree:    worktree,
			ProjectPath: projectPath,
			Runtime:     rt,
			Settings:    settings,
		})
		out[rt] = domain.RuntimeIsolationSummary{
			Runtime:            rt,
			CleanStartup:       settings.IsCleanStartupEnabled(),
			ProfileHash:        plan.ProfileHash,
			EnabledSkillCount:  len(plan.EnabledSkills),
			DisabledSkillCount: len(plan.DisabledSkills),
			EnabledMCPCount:    len(plan.EnabledMCPs),
			EnabledPluginCount: len(plan.EnabledPlugins),
			EnabledHookCount:   len(plan.EnabledHooks),
			SystemItemCount:    len(plan.SystemItems),
			IsolatedSources:    isolatedSourcesForRuntime(rt),
		}
	}
	return out
}

// DiscoverManagedCommands returns the exact slash-command and skill catalog that
// should appear in Vortex's composer (`/` and `$` menus) when clean startup is ON.
func DiscoverManagedCommands(settings domain.ExtensionSettings, rt, home, worktree, projectPath string, probed []domain.AgentCommand) []domain.AgentCommand {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if !settings.IsCleanStartupEnabled() {
		return agent.DiscoverRuntimeCommands(rt, worktree, probed)
	}
	plan := buildResolvedPlan(MaterializeOptions{
		HomeDir:     home,
		Worktree:    worktree,
		ProjectPath: projectPath,
		Runtime:     rt,
		Settings:    settings,
	})

	var lists [][]domain.AgentCommand
	if skills := toAgentSkillCommands(rt, plan.EnabledSkills); len(skills) > 0 {
		lists = append(lists, skills)
	}
	if len(probed) > 0 {
		var cleanProbed []domain.AgentCommand
		for _, c := range probed {
			if c.Scope == "builtin" || c.Scope == "system" || c.Scope == "host" {
				cleanProbed = append(cleanProbed, c)
			}
		}
		if len(cleanProbed) > 0 {
			lists = append(lists, cleanProbed)
		}
	}
	if len(plan.SystemItems) > 0 {
		lists = append(lists, plan.SystemItems)
	}
	lists = append(lists, agent.BuiltinCommandsForRuntime(rt))
	return domain.MergeAgentCommands(lists...)
}

func isolatedSourcesForRuntime(rt string) []string {
	switch rt {
	case "claude":
		return []string{"~/.claude/skills", "~/.claude/plugins", "~/.claude/settings.json", "~/.claude.json", ".claude/", ".mcp.json"}
	case "codex":
		return []string{"~/.codex/config.toml", "~/.codex/skills", "~/.codex/plugins", "~/.codex/hooks.json", "codex_apps"}
	case "agy":
		return []string{"~/.gemini/config", "~/.gemini/antigravity-cli/skills"}
	default:
		return nil
	}
}

func effectiveProjectOverride(settings domain.ExtensionSettings, projectPath, worktree string) domain.ProjectExtensionOverride {
	if len(settings.ProjectOverrides) == 0 {
		return domain.ProjectExtensionOverride{}
	}
	for _, candidate := range []string{projectPath, worktree} {
		if k := ProjectOverrideKey(candidate); k != "" {
			if ov, ok := settings.ProjectOverrides[k]; ok {
				return ov
			}
		}
	}
	return domain.ProjectExtensionOverride{}
}

func applyBoolOverride(globalEnabled bool, m map[string]bool, key string) bool {
	if len(m) == 0 {
		return globalEnabled
	}
	if forced, ok := m[key]; ok {
		return forced
	}
	return globalEnabled
}

func buildResolvedPlan(opts MaterializeOptions) resolvedPlan {
	workRoot := firstNonEmpty(opts.Worktree, opts.ProjectPath)
	projOv := effectiveProjectOverride(opts.Settings, opts.ProjectPath, opts.Worktree)

	visibleSkills := DiscoverVisibleSkills(opts.Settings, opts.HomeDir, workRoot)
	visibleMCPs := DiscoverVisibleMCPs(opts.Settings, opts.HomeDir, workRoot)
	visiblePlugins := DiscoverVisiblePlugins(opts.Settings, opts.HomeDir, workRoot)
	visibleHooks := DiscoverVisibleHooks(opts.Settings, opts.HomeDir, workRoot)
	sysMap := DiscoverSystemSkills(opts.HomeDir)

	// 1. Standalone Skills (global .agents + project .agents + managed) with project override
	var enabledSkills, disabledSkills []domain.SkillItem
	seenSkillName := make(map[string]struct{})
	for _, sk := range visibleSkills {
		effEnabled := applyBoolOverride(sk.Enabled, projOv.Skills, sk.Key)
		// Capability routing: when Vortex Computer Automation is enabled, suppress raw cua-driver CLI skills
		// so agents route exclusively through vortex_computer instead of invoking raw cua-driver commands.
		if opts.ComputerUseEnabled && isSuppressedRawCUASkill(sk.Name) {
			effEnabled = false
		}
		if effEnabled && domain.RuntimeFilterAllows(sk.Runtimes, opts.Runtime) {
			enabledSkills = append(enabledSkills, sk)
			seenSkillName[strings.ToLower(sk.Name)] = struct{}{}
		} else {
			disabledSkills = append(disabledSkills, sk)
		}
	}

	// 2. Standalone MCP servers with project override
	var enabledMCPs []domain.MCPItem
	seenMCPID := make(map[string]struct{})
	if !opts.ReadOnlyPlan {
		for _, m := range visibleMCPs {
			effEnabled := applyBoolOverride(m.Config.Enabled, projOv.MCPs, m.Key)
			if opts.ComputerUseEnabled && isSuppressedRawCUAMCP(m.Config.ID) {
				effEnabled = false
			}
			if effEnabled && domain.RuntimeFilterAllows(m.Config.Runtimes, opts.Runtime) {
				enabledMCPs = append(enabledMCPs, m)
				seenMCPID[strings.ToLower(m.Config.ID)] = struct{}{}
			}
		}
	}

	// 3. Standalone Hooks with project override
	var enabledHooks []domain.HookItem
	for _, hk := range visibleHooks {
		effEnabled := applyBoolOverride(hk.Config.Enabled, projOv.Hooks, hk.Key)
		if effEnabled && domain.RuntimeFilterAllows(hk.Config.Runtimes, opts.Runtime) && domain.HookEventSupportsRuntime(hk.Config.Event, opts.Runtime) {
			enabledHooks = append(enabledHooks, hk)
		}
	}

	// 4. Plugins: unpack enabled plugins' Skills, MCPs, and Hooks into the unified pipeline (DRY!)
	var enabledPlugins []UnpackedPlugin
	var claudeNativeDirs []string
	for _, up := range visiblePlugins {
		effEnabled := applyBoolOverride(up.Item.Enabled, projOv.Plugins, up.Item.Key)
		if !effEnabled || !domain.RuntimeFilterAllows(up.Item.Runtimes, opts.Runtime) {
			continue
		}
		enabledPlugins = append(enabledPlugins, up)

		for _, sk := range up.Skills {
			if opts.ComputerUseEnabled && isSuppressedRawCUASkill(sk.Name) {
				disabledSkills = append(disabledSkills, sk)
				continue
			}
			low := strings.ToLower(sk.Name)
			if _, dup := seenSkillName[low]; dup {
				continue
			}
			seenSkillName[low] = struct{}{}
			enabledSkills = append(enabledSkills, sk)
		}
		if !opts.ReadOnlyPlan {
			for _, m := range up.MCPs {
				if opts.ComputerUseEnabled && isSuppressedRawCUAMCP(m.Config.ID) {
					continue
				}
				low := strings.ToLower(m.Config.ID)
				if _, dup := seenMCPID[low]; dup {
					continue
				}
				seenMCPID[low] = struct{}{}
				enabledMCPs = append(enabledMCPs, m)
			}
		}
		for _, hk := range up.Hooks {
			if hk.Config.Enabled && domain.HookEventSupportsRuntime(hk.Config.Event, opts.Runtime) {
				enabledHooks = append(enabledHooks, hk)
			}
		}
		if opts.Runtime == "claude" && len(up.Item.ClaudeNativeExtra) > 0 && up.Item.Path != "" {
			claudeNativeDirs = append(claudeNativeDirs, up.Item.Path)
		}
	}

	// 4b. Built-in host-managed Vortex Workspace & Session Collaboration MCP (`vortex`)
	if opts.EnableWorkspaceMCP && !opts.ReadOnlyPlan && strings.TrimSpace(opts.VortexExe) != "" {
		mcpArgs := []string{"mcp"}
		if strings.TrimSpace(opts.DataDir) != "" {
			mcpArgs = append(mcpArgs, "--data-dir", opts.DataDir)
		}
		enabledMCPs = append(enabledMCPs, domain.MCPItem{
			Key: "builtin-mcp:vortex",
			Config: domain.MCPServerConfig{
				ID:                "vortex",
				Name:              "Vortex Workspace Collaboration",
				Transport:         domain.MCPTransportStdio,
				Command:           opts.VortexExe,
				Args:              mcpArgs,
				StartupTimeoutSec: 20,
				ToolTimeoutSec:    660,
				Enabled:           true,
				Origin:            domain.OriginVortex,
			},
		})
	}

	// 5. Built-in host-managed Computer Automation MCP (`vortex_computer`)
	if opts.ComputerUseEnabled && !opts.ReadOnlyPlan && strings.TrimSpace(opts.VortexExe) != "" {
		cuaArgs := []string{"computer-mcp"}
		if strings.TrimSpace(opts.DataDir) != "" {
			cuaArgs = append(cuaArgs, "--data-dir", opts.DataDir)
		}
		enabledMCPs = append(enabledMCPs, domain.MCPItem{
			Key: "builtin-mcp:vortex_computer",
			Config: domain.MCPServerConfig{
				ID:                "vortex_computer",
				Name:              "Vortex Computer Automation",
				Transport:         domain.MCPTransportStdio,
				Command:           opts.VortexExe,
				Args:              cuaArgs,
				StartupTimeoutSec: 30,
				ToolTimeoutSec:    120,
				Enabled:           true,
				Origin:            domain.OriginVortex,
			},
		})
	}

	// 6. Built-in cross-runtime Shell Desktop Input Guard hook (anti-bypass)
	if opts.EnableDesktopGuard && strings.TrimSpace(opts.VortexExe) != "" {
		matcher := "Bash"
		if opts.Runtime == "agy" {
			matcher = "run_command|Bash|shell"
		}
		guardCmd := fmt.Sprintf("%s guard-desktop-input --runtime %s --enabled=%t",
			shellQuoteForPlatform(opts.VortexExe), opts.Runtime, opts.ComputerUseEnabled)
		enabledHooks = append(enabledHooks, domain.HookItem{
			Key: "builtin-hook:vortex-desktop-input-guard",
			Config: domain.HookConfig{
				ID:         "vortex-desktop-input-guard",
				Name:       "Vortex Desktop Input Guard",
				Event:      domain.HookPreToolUse,
				Matcher:    matcher,
				Command:    guardCmd,
				TimeoutSec: 5,
				Mode:       domain.HookModeNative,
				Enabled:    true,
				Origin:     domain.OriginVortex,
			},
		})
	}

	pluginKeys := make([]string, 0, len(enabledPlugins))
	for _, up := range enabledPlugins {
		pluginKeys = append(pluginKeys, up.Item.Key+":"+up.Item.Version)
	}

	hashPayload, _ := json.Marshal(struct {
		RT          string             `json:"rt"`
		Clean       bool               `json:"clean"`
		RO          bool               `json:"ro"`
		WorkspaceMC bool               `json:"wmcp"`
		CUA         bool               `json:"cua"`
		Guard       bool               `json:"guard"`
		Worktree    string             `json:"wt"`
		Project     string             `json:"pr"`
		EnSkills    []domain.SkillItem `json:"es"`
		DisPaths    []string           `json:"ds"`
		EnMCPs      []domain.MCPItem   `json:"em"`
		EnPlugins   []string           `json:"ep"`
		EnHooks     []domain.HookItem  `json:"eh"`
		NativePlugs []string           `json:"np"`
	}{
		RT:          opts.Runtime,
		Clean:       opts.Settings.IsCleanStartupEnabled(),
		RO:          opts.ReadOnlyPlan,
		WorkspaceMC: opts.EnableWorkspaceMCP,
		CUA:         opts.ComputerUseEnabled,
		Guard:       opts.EnableDesktopGuard,
		Worktree:    platform.CanonicalPath(opts.Worktree),
		Project:     platform.CanonicalPath(opts.ProjectPath),
		EnSkills:    enabledSkills,
		DisPaths:    skillPaths(disabledSkills),
		EnMCPs:      enabledMCPs,
		EnPlugins:   pluginKeys,
		EnHooks:     enabledHooks,
		NativePlugs: claudeNativeDirs,
	})
	hash := domain.Digest(hashPayload)
	if len(hash) > 16 {
		hash = hash[:16]
	}

	return resolvedPlan{
		ProfileHash:          hash,
		EnabledSkills:        enabledSkills,
		DisabledSkills:       disabledSkills,
		EnabledMCPs:          enabledMCPs,
		EnabledPlugins:       enabledPlugins,
		EnabledHooks:         enabledHooks,
		ClaudeNativePlugDirs: claudeNativeDirs,
		SystemItems:          sysMap[opts.Runtime],
	}
}

func isSuppressedRawCUASkill(name string) bool {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "cua-driver", "cua_driver":
		return true
	default:
		return false
	}
}

func isSuppressedRawCUAMCP(id string) bool {
	switch strings.ToLower(strings.TrimSpace(id)) {
	case "cua-driver", "cua_driver", "cua":
		return true
	default:
		return false
	}
}

func codexDesktopGuardRules(computerUseEnabled bool) string {
	justification := "Direct cua-driver CLI automation is blocked; use the host-managed vortex_computer MCP tools instead."
	if !computerUseEnabled {
		justification = "Direct cua-driver CLI automation is blocked; ask the user to enable Computer Automation in Vortex Settings > Automation."
	}
	return fmt.Sprintf(`# Managed by Vortex desktop input guard.
prefix_rule(
    pattern = [
        "cua-driver",
        [
            "click", "double-click", "double_click", "right-click", "right_click",
            "drag", "type", "type-text", "type_text", "set-value", "set_value",
            "press", "press-key", "press_key", "hotkey", "scroll",
            "launch", "launch-app", "launch_app", "snapshot", "screenshot",
            "window", "windows", "desktop", "mcp", "record", "replay", "permissions",
        ],
    ],
    decision = "forbidden",
    justification = %q,
)
`, justification)
}

func skillPaths(items []domain.SkillItem) []string {
	out := make([]string, 0, len(items))
	for _, it := range items {
		out = append(out, it.Path)
	}
	return out
}

func mcpIDs(items []domain.MCPItem) []string {
	out := make([]string, 0, len(items))
	for _, it := range items {
		out = append(out, it.Config.ID)
	}
	return out
}

func mcpConfigs(items []domain.MCPItem) []domain.MCPServerConfig {
	out := make([]domain.MCPServerConfig, 0, len(items))
	for _, it := range items {
		out = append(out, it.Config)
	}
	return out
}

func toAgentSkillCommands(rt string, skills []domain.SkillItem) []domain.AgentCommand {
	out := make([]domain.AgentCommand, 0, len(skills))
	for _, sk := range skills {
		scope := "user"
		switch {
		case sk.PluginID != "":
			scope = "plugin"
		case sk.Origin == domain.OriginProjectAgents:
			scope = "project"
		}
		out = append(out, domain.AgentCommand{
			Name:        sk.Name,
			Description: sk.Description,
			Kind:        domain.CommandKindSkill,
			Scope:       scope,
			Path:        sk.SkillFile,
			Source:      rt,
		})
	}
	return out
}

func shellQuoteForPlatform(s string) string {
	if goruntime.GOOS == "windows" {
		// cmd.exe /c does not treat single quotes as delimiters; use double quotes.
		return `"` + strings.ReplaceAll(s, `"`, `\"`) + `"`
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func buildHookCommand(hk domain.HookConfig, rt, vortexExe string) string {
	cmd := strings.TrimSpace(hk.Command)
	if hk.Mode == domain.HookModeNative || strings.TrimSpace(vortexExe) == "" {
		return cmd
	}
	parts := []string{
		shellQuoteForPlatform(vortexExe),
		"hook-shim",
		"--runtime", rt,
		"--event", string(hk.Event),
		"--id", shellQuoteForPlatform(hk.ID),
	}
	if strings.TrimSpace(hk.Cwd) != "" {
		parts = append(parts, "--cwd", shellQuoteForPlatform(hk.Cwd))
	}
	if hk.TimeoutSec > 0 {
		parts = append(parts, "--timeout", strconv.Itoa(hk.TimeoutSec))
	}
	parts = append(parts, "--", shellQuoteForPlatform(cmd))
	joined := strings.Join(parts, " ")
	if goruntime.GOOS == "windows" && strings.HasPrefix(joined, `"`) && strings.HasSuffix(joined, `"`) {
		// cmd.exe /c strips the first and last quote when a command line both starts
		// and ends with `"`. Wrapping in an outer pair preserves all inner quotes.
		return `"` + joined + `"`
	}
	return joined
}

func buildClaudeCodexHooksMap(items []domain.HookItem, rt, vortexExe string) map[string][]map[string]any {
	byEvent := make(map[string][]map[string]any)
	for _, it := range items {
		hk := it.Config
		if !domain.HookEventSupportsRuntime(hk.Event, rt) {
			continue
		}
		handler := map[string]any{
			"type":    "command",
			"command": buildHookCommand(hk, rt, vortexExe),
		}
		if hk.TimeoutSec > 0 {
			handler["timeout"] = hk.TimeoutSec
		}
		group := map[string]any{
			"hooks": []map[string]any{handler},
		}
		if hk.Matcher != "" {
			group["matcher"] = hk.Matcher
		}
		evKey := string(hk.Event)
		byEvent[evKey] = append(byEvent[evKey], group)
	}
	return byEvent
}

func buildAGYHooksJSON(items []domain.HookItem, vortexExe string) ([]byte, error) {
	root := make(map[string]any, len(items))
	for i, it := range items {
		hk := it.Config
		if !domain.HookEventSupportsRuntime(hk.Event, "agy") {
			continue
		}
		agyEvent := string(hk.Event)
		if hk.Event == domain.HookUserPromptSubmit {
			agyEvent = "PreInvocation"
		}
		handler := map[string]any{
			"type":    "command",
			"command": buildHookCommand(hk, "agy", vortexExe),
		}
		if hk.TimeoutSec > 0 {
			handler["timeout"] = hk.TimeoutSec
		}

		name := fmt.Sprintf("vortex-%s-%d", Slugify(hk.ID), i)
		entry := map[string]any{"enabled": true}
		if hk.Event == domain.HookPreToolUse || hk.Event == domain.HookPostToolUse {
			matcher := hk.Matcher
			if matcher == "" {
				matcher = "*"
			}
			entry[agyEvent] = []map[string]any{
				{
					"matcher": matcher,
					"hooks":   []map[string]any{handler},
				},
			}
		} else {
			// AGY expects flat handler arrays for SessionStart, PreInvocation, PostInvocation, Stop.
			entry[agyEvent] = []map[string]any{handler}
		}
		root[name] = entry
	}
	return json.MarshalIndent(root, "", "  ")
}

// --- Claude Code Materializer ---

type claudeMaterializer struct{}

func (claudeMaterializer) RuntimeID() string { return "claude" }

func (claudeMaterializer) Materialize(opts MaterializeOptions, plan resolvedPlan) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	summary := domain.RuntimeIsolationSummary{
		Runtime:            "claude",
		CleanStartup:       true,
		ProfileHash:        plan.ProfileHash,
		EnabledSkillCount:  len(plan.EnabledSkills),
		DisabledSkillCount: len(plan.DisabledSkills),
		EnabledMCPCount:    len(plan.EnabledMCPs),
		EnabledPluginCount: len(plan.EnabledPlugins),
		EnabledHookCount:   len(plan.EnabledHooks),
		SystemItemCount:    len(plan.SystemItems),
		IsolatedSources:    isolatedSourcesForRuntime("claude"),
	}
	if strings.TrimSpace(opts.DataDir) == "" {
		return nil, summary, fmt.Errorf("%w: data directory is required for Claude isolation", domain.ErrInvalid)
	}

	baseRoot := filepath.Join(opts.DataDir, "runtime-profiles", "claude")
	stageDir := filepath.Join(baseRoot, plan.ProfileHash)
	if err := os.MkdirAll(stageDir, 0o700); err != nil {
		return nil, summary, err
	}

	// 1. Write strict mcp.json with ONLY enabled standalone + unpacked plugin MCPs.
	mcpPath := filepath.Join(stageDir, "mcp.json")
	mcpBody, err := marshalJSONMCPConfig(plan.EnabledMCPs, "claude")
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(mcpPath, mcpBody, 0o600); err != nil {
		return nil, summary, err
	}

	// 2. Write clean settings.json with managed/plugin hooks or disableAllHooks=true.
	settingsPath := filepath.Join(stageDir, "settings.json")
	hooksMap := buildClaudeCodexHooksMap(plan.EnabledHooks, "claude", opts.VortexExe)
	var settingsDoc map[string]any
	if len(hooksMap) == 0 {
		settingsDoc = map[string]any{"disableAllHooks": true}
	} else {
		settingsDoc = map[string]any{"hooks": hooksMap}
	}
	settingsBytes, err := json.MarshalIndent(settingsDoc, "", "  ")
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(settingsPath, settingsBytes, 0o600); err != nil {
		return nil, summary, err
	}

	extraArgs := []string{
		"--setting-sources", "",
		"--strict-mcp-config",
		"--mcp-config", mcpPath,
		"--settings", settingsPath,
	}

	// 3. Stage enabled skills into a clean plugin bundle mounted via --plugin-dir.
	if len(plan.EnabledSkills) > 0 {
		pluginDir := filepath.Join(stageDir, "skills-plugin")
		if err := os.MkdirAll(filepath.Join(pluginDir, ".claude-plugin"), 0o700); err != nil {
			return nil, summary, err
		}
		manifest := []byte("{\n  \"name\": \"vortex\",\n  \"version\": \"1.0.0\",\n  \"description\": \"Vortex managed & shared .agents skills\"\n}\n")
		if err := writeFileAtomic(filepath.Join(pluginDir, ".claude-plugin", "plugin.json"), manifest, 0o600); err != nil {
			return nil, summary, err
		}
		if err := syncSkillSymlinks(filepath.Join(pluginDir, "skills"), plan.EnabledSkills); err != nil {
			return nil, summary, err
		}
		extraArgs = append(extraArgs, "--plugin-dir", pluginDir)
	}

	// 4. Native passthrough for enabled Claude plugins carrying commands/agents/LSP/outputStyles.
	for _, nativeDir := range plan.ClaudeNativePlugDirs {
		extraArgs = append(extraArgs, "--plugin-dir", nativeDir)
	}

	pruneStaleDirs(baseRoot, plan.ProfileHash, 8)

	return &agent.RuntimeProfile{
		Hash:          plan.ProfileHash,
		CleanStartup:  true,
		ExtraArgs:     extraArgs,
		WorkDir:       stageDir,
		EnabledSkills: toAgentSkillCommands("claude", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

// --- Codex Materializer ---

type codexMaterializer struct{}

func (codexMaterializer) RuntimeID() string { return "codex" }

func (codexMaterializer) Materialize(opts MaterializeOptions, plan resolvedPlan) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	summary := domain.RuntimeIsolationSummary{
		Runtime:            "codex",
		CleanStartup:       true,
		ProfileHash:        plan.ProfileHash,
		EnabledSkillCount:  len(plan.EnabledSkills),
		DisabledSkillCount: len(plan.DisabledSkills),
		EnabledMCPCount:    len(plan.EnabledMCPs),
		EnabledPluginCount: len(plan.EnabledPlugins),
		EnabledHookCount:   len(plan.EnabledHooks),
		SystemItemCount:    len(plan.SystemItems),
		IsolatedSources:    isolatedSourcesForRuntime("codex"),
	}
	if strings.TrimSpace(opts.DataDir) == "" {
		return nil, summary, fmt.Errorf("%w: data directory is required for Codex isolation", domain.ErrInvalid)
	}

	stagedHome := filepath.Join(opts.DataDir, "runtime-profiles", "codex", "home")
	if err := os.MkdirAll(stagedHome, 0o700); err != nil {
		return nil, summary, err
	}

	// Preserve auth & session rollout persistence without touching host config/hooks/plugins/skills.
	// Point CODEX_SQLITE_HOME directly at realCodexHome (without symlinking .sqlite files) so Codex
	// opens state_5.sqlite / thread_history_1.sqlite WAL-safely instead of backfilling thousands of
	// symlinked rollout files into a brand-new database inside stagedHome on startup.
	realCodexHome := filepath.Join(opts.HomeDir, ".codex")
	sqliteHome := ""
	if canonicalDirKey(realCodexHome) != canonicalDirKey(stagedHome) {
		realCodexExists := false
		if info, err := os.Stat(realCodexHome); err == nil && info.IsDir() {
			realCodexExists = true
			sqliteHome = realCodexHome
		}
		for _, dirName := range []string{"sessions", "archived_sessions"} {
			src := filepath.Join(realCodexHome, dirName)
			dst := filepath.Join(stagedHome, dirName)
			if realCodexExists {
				_ = ensureLinkedPersistentDir(src, dst)
			} else if _, err := os.Lstat(src); err == nil {
				_ = ensureLinkedPersistentDir(src, dst)
			}
		}
		for _, name := range []string{"auth.json", "session_index.jsonl", "models_cache.json"} {
			src := filepath.Join(realCodexHome, name)
			if _, err := os.Lstat(src); err == nil {
				_ = ensureSymlink(src, filepath.Join(stagedHome, name))
			}
		}
	}

	// Symlink Vortex-managed, plugin-unpacked, & .agent (singular) skills into stagedHome/skills/.
	var extraCodexSkills []domain.SkillItem
	for _, sk := range plan.EnabledSkills {
		if !isNativeCodexAgentsDir(sk.Path) || sk.PluginID != "" {
			extraCodexSkills = append(extraCodexSkills, sk)
		}
	}
	if err := syncSkillSymlinks(filepath.Join(stagedHome, "skills"), extraCodexSkills); err != nil {
		return nil, summary, err
	}

	// Materialize hooks.json and resolve Codex trusted_hash entries so user-enabled hooks run cleanly!
	hooksPath := filepath.Join(stagedHome, "hooks.json")
	hooksMap := buildClaudeCodexHooksMap(plan.EnabledHooks, "codex", opts.VortexExe)
	hooksEnabled := len(hooksMap) > 0
	var hookTrust map[string]string
	if hooksEnabled {
		hooksBytes, err := json.MarshalIndent(map[string]any{"hooks": hooksMap}, "", "  ")
		if err != nil {
			return nil, summary, err
		}
		if err := writeFileAtomic(hooksPath, hooksBytes, 0o600); err != nil {
			return nil, summary, err
		}
		if !opts.SkipTrustRPC {
			hookTrust = resolveCodexHookTrustHashes(stagedHome, sqliteHome, opts.CodexExe, hooksBytes)
		}
	} else {
		_ = os.Remove(hooksPath)
	}

	tomlBytes := buildCodexConfigTOML(plan.DisabledSkills, plan.EnabledMCPs, hooksEnabled, hookTrust)
	if err := writeFileAtomic(filepath.Join(stagedHome, "config.toml"), tomlBytes, 0o600); err != nil {
		return nil, summary, err
	}

	// Write or remove Codex execution policy rules blocking direct cua-driver CLI bypasses.
	rulesPath := filepath.Join(stagedHome, "rules", "vortex-computer-use.rules")
	if opts.EnableDesktopGuard {
		if err := writeFileAtomic(rulesPath, []byte(codexDesktopGuardRules(opts.ComputerUseEnabled)), 0o600); err != nil {
			return nil, summary, err
		}
	} else {
		_ = os.Remove(rulesPath)
	}

	return &agent.RuntimeProfile{
		Hash:          plan.ProfileHash,
		CleanStartup:  true,
		Env:           codexIsolatedEnv(stagedHome, sqliteHome),
		WorkDir:       stagedHome,
		EnabledSkills: toAgentSkillCommands("codex", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

// codexIsolatedEnv returns the clean-startup environment overrides for Codex:
// CODEX_HOME isolates config.toml, hooks, skills, and plugins, while
// CODEX_SQLITE_HOME reuses the host SQLite directory directly when available.
func codexIsolatedEnv(stagedHome, sqliteHome string) []domain.EnvVar {
	env := []domain.EnvVar{
		{Key: "CODEX_HOME", Value: stagedHome},
	}
	if strings.TrimSpace(sqliteHome) != "" && canonicalDirKey(sqliteHome) != canonicalDirKey(stagedHome) {
		env = append(env, domain.EnvVar{Key: "CODEX_SQLITE_HOME", Value: sqliteHome})
	}
	return env
}

func isNativeCodexAgentsDir(skillDir string) bool {
	slashed := filepath.ToSlash(filepath.Clean(skillDir))
	return strings.Contains(slashed, "/.agents/skills/")
}

func buildCodexConfigTOML(disabledSkills []domain.SkillItem, enabledMCPs []domain.MCPItem, hooksEnabled bool, hookTrust map[string]string) []byte {
	var b strings.Builder
	b.WriteString("# Managed by Vortex clean-startup runtime isolation.\n\n")
	b.WriteString("[features]\n")
	b.WriteString("apps = false\n")
	b.WriteString("plugins = false\n")
	if hooksEnabled {
		b.WriteString("hooks = true\n")
	} else {
		b.WriteString("hooks = false\n")
	}

	// Disable any user-disabled universal .agents skills (never touches built-in .system skills).
	seenDisabled := make(map[string]struct{})
	for _, sk := range disabledSkills {
		candidates := []string{sk.SkillFile}
		if sk.SkillFile == "" && sk.Path != "" {
			candidates[0] = filepath.Join(sk.Path, "SKILL.md")
		}
		if real, err := filepath.EvalSymlinks(candidates[0]); err == nil && real != "" {
			candidates = append(candidates, real)
		}
		for _, p := range candidates {
			p = strings.TrimSpace(p)
			if p == "" {
				continue
			}
			if _, ok := seenDisabled[p]; ok {
				continue
			}
			seenDisabled[p] = struct{}{}
			b.WriteString("\n[[skills.config]]\n")
			b.WriteString("path = " + strconv.Quote(p) + "\n")
			b.WriteString("enabled = false\n")
		}
	}

	// Auto-trust managed hooks explicitly enabled in Vortex.
	if hooksEnabled && len(hookTrust) > 0 {
		keys := sortedMapKeys(hookTrust)
		for _, k := range keys {
			b.WriteString("\n[hooks.state." + strconv.Quote(k) + "]\n")
			b.WriteString("trusted_hash = " + strconv.Quote(hookTrust[k]) + "\n")
		}
	}

	for _, item := range enabledMCPs {
		srv := item.Config
		key := formatTOMLKey(srv.ID)
		b.WriteString("\n[mcp_servers." + key + "]\n")
		switch srv.Transport {
		case domain.MCPTransportHTTP:
			b.WriteString("url = " + strconv.Quote(srv.URL) + "\n")
			if srv.BearerTokenEnv != "" {
				b.WriteString("bearer_token_env_var = " + strconv.Quote(srv.BearerTokenEnv) + "\n")
			}
		default:
			b.WriteString("command = " + strconv.Quote(srv.Command) + "\n")
			if len(srv.Args) > 0 {
				quoted := make([]string, len(srv.Args))
				for i, a := range srv.Args {
					quoted[i] = strconv.Quote(a)
				}
				b.WriteString("args = [" + strings.Join(quoted, ", ") + "]\n")
			}
			if srv.Cwd != "" {
				b.WriteString("cwd = " + strconv.Quote(srv.Cwd) + "\n")
			}
			if srv.ID == "vortex" || srv.ID == "vortex_computer" {
				b.WriteString(`env_vars = ["VORTEX_WORKSPACE_TOKEN", "VORTEX_THREAD_ID"]` + "\n")
			}
		}
		if srv.StartupTimeoutSec > 0 {
			b.WriteString(fmt.Sprintf("startup_timeout_sec = %d\n", srv.StartupTimeoutSec))
		}
		if srv.ToolTimeoutSec > 0 {
			b.WriteString(fmt.Sprintf("tool_timeout_sec = %d\n", srv.ToolTimeoutSec))
		}
		if len(srv.Env) > 0 && srv.Transport == domain.MCPTransportStdio {
			b.WriteString("\n[mcp_servers." + key + ".env]\n")
			keys := sortedMapKeys(srv.Env)
			for _, k := range keys {
				b.WriteString(formatTOMLKey(k) + " = " + strconv.Quote(srv.Env[k]) + "\n")
			}
		}
		if len(srv.Headers) > 0 && srv.Transport == domain.MCPTransportHTTP {
			b.WriteString("\n[mcp_servers." + key + ".http_headers]\n")
			keys := sortedMapKeys(srv.Headers)
			for _, k := range keys {
				b.WriteString(formatTOMLKey(k) + " = " + strconv.Quote(srv.Headers[k]) + "\n")
			}
		}
	}
	return []byte(b.String())
}

func formatTOMLKey(k string) string {
	if k != "" && safeIdentifierRe.MatchString(k) && !strings.Contains(k, ".") {
		return k
	}
	return strconv.Quote(k)
}

func sortedMapKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// --- AGY Materializer ---

type agyMaterializer struct{}

func (agyMaterializer) RuntimeID() string { return "agy" }

func (agyMaterializer) Materialize(opts MaterializeOptions, plan resolvedPlan) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	summary := domain.RuntimeIsolationSummary{
		Runtime:            "agy",
		CleanStartup:       true,
		ProfileHash:        plan.ProfileHash,
		EnabledSkillCount:  len(plan.EnabledSkills),
		DisabledSkillCount: len(plan.DisabledSkills),
		EnabledMCPCount:    len(plan.EnabledMCPs),
		EnabledPluginCount: len(plan.EnabledPlugins),
		EnabledHookCount:   len(plan.EnabledHooks),
		SystemItemCount:    len(plan.SystemItems),
		IsolatedSources:    isolatedSourcesForRuntime("agy"),
	}
	if strings.TrimSpace(opts.DataDir) == "" {
		return nil, summary, fmt.Errorf("%w: data directory is required for AGY isolation", domain.ErrInvalid)
	}

	scopeKey := "global"
	if wt := platform.CanonicalPath(firstNonEmpty(opts.Worktree, opts.ProjectPath)); wt != "" {
		h := domain.Digest([]byte(wt))
		if len(h) > 12 {
			h = h[:12]
		}
		scopeKey = "wt-" + h
	}
	stagedGemini := filepath.Join(opts.DataDir, "runtime-profiles", "agy", scopeKey)
	configDir := filepath.Join(stagedGemini, "config")
	appDataDir := filepath.Join(stagedGemini, "antigravity-cli")
	if err := os.MkdirAll(configDir, 0o700); err != nil {
		return nil, summary, err
	}
	if err := os.MkdirAll(appDataDir, 0o700); err != nil {
		return nil, summary, err
	}

	// Selectively link persistent AGY runtime/session state WITHOUT linking antigravity-cli/skills.
	// Linking `conversations` preserves session/resume across existing AGY threads on `--gemini-dir`,
	// and ensureLinkedPersistentDir losslessly migrates any legacy per-worktree staged files first
	// instead of deleting them before creating the link.
	realAppData := filepath.Join(opts.HomeDir, ".gemini", "antigravity-cli")
	if canonicalDirKey(realAppData) != canonicalDirKey(appDataDir) {
		realAppDataExists := false
		if info, err := os.Stat(realAppData); err == nil && info.IsDir() {
			realAppDataExists = true
		}
		for _, sub := range []string{"brain", "annotations", "conversations", "implicit", "persistent_terminals"} {
			src := filepath.Join(realAppData, sub)
			dst := filepath.Join(appDataDir, sub)
			if realAppDataExists {
				_ = ensureLinkedPersistentDir(src, dst)
			} else if _, err := os.Lstat(src); err == nil {
				_ = ensureLinkedPersistentDir(src, dst)
			}
		}
		for _, sub := range []string{
			"bin", "builtin", "cache",
			"antigravity-oauth-token", "installation_id", "jetski_state.pbtxt",
		} {
			src := filepath.Join(realAppData, sub)
			if _, err := os.Lstat(src); err == nil {
				_ = ensureSymlink(src, filepath.Join(appDataDir, sub))
			}
		}
	}

	// Write pure config/mcp_config.json and AGY-native config/hooks.json.
	mcpBody, err := marshalJSONMCPConfig(plan.EnabledMCPs, "agy")
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(filepath.Join(configDir, "mcp_config.json"), mcpBody, 0o600); err != nil {
		return nil, summary, err
	}
	agyHooksBody, err := buildAGYHooksJSON(plan.EnabledHooks, opts.VortexExe)
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(filepath.Join(configDir, "hooks.json"), agyHooksBody, 0o600); err != nil {
		return nil, summary, err
	}

	// Stage enabled global .agents, Vortex-managed, and unpacked plugin skills into config/skills/.
	var stagedSkills []domain.SkillItem
	for _, sk := range plan.EnabledSkills {
		if sk.Origin != domain.OriginProjectAgents || sk.PluginID != "" {
			stagedSkills = append(stagedSkills, sk)
		}
	}
	if err := syncSkillSymlinks(filepath.Join(configDir, "skills"), stagedSkills); err != nil {
		return nil, summary, err
	}

	return &agent.RuntimeProfile{
		Hash:         plan.ProfileHash,
		CleanStartup: true,
		ExtraArgs: []string{
			"--gemini-dir", stagedGemini,
			"--include-default-customizations=false",
		},
		WorkDir:       stagedGemini,
		EnabledSkills: toAgentSkillCommands("agy", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

// --- Shared File & Symlink Utilities ---

func marshalJSONMCPConfig(items []domain.MCPItem, rt string) ([]byte, error) {
	servers := make(map[string]any, len(items))
	for _, it := range items {
		srv := it.Config
		switch srv.Transport {
		case domain.MCPTransportHTTP:
			entry := map[string]any{}
			if rt == "agy" {
				entry["serverUrl"] = srv.URL
			} else {
				entry["type"] = "http"
				entry["url"] = srv.URL
			}
			headers := map[string]string{}
			for k, v := range srv.Headers {
				headers[k] = v
			}
			if srv.BearerTokenEnv != "" {
				if tok := strings.TrimSpace(os.Getenv(srv.BearerTokenEnv)); tok != "" && headers["Authorization"] == "" {
					headers["Authorization"] = "Bearer " + tok
				}
			}
			if len(headers) > 0 {
				entry["headers"] = headers
			}
			servers[srv.ID] = entry
		default:
			entry := map[string]any{
				"command": srv.Command,
			}
			if len(srv.Args) > 0 {
				entry["args"] = srv.Args
			}
			if srv.Cwd != "" {
				entry["cwd"] = srv.Cwd
			}
			if len(srv.Env) > 0 {
				entry["env"] = srv.Env
			}
			servers[srv.ID] = entry
		}
	}
	return json.MarshalIndent(map[string]any{"mcpServers": servers}, "", "  ")
}

func syncSkillSymlinks(targetSkillsDir string, skills []domain.SkillItem) error {
	if err := os.MkdirAll(targetSkillsDir, 0o700); err != nil {
		return err
	}
	wanted := make(map[string]string, len(skills))
	for _, sk := range skills {
		slug := Slugify(sk.Name)
		if slug == "" {
			slug = Slugify(filepath.Base(sk.Path))
		}
		if _, exists := wanted[slug]; exists {
			slug = Slugify(sk.Key)
		}
		if sk.Path != "" {
			wanted[slug] = sk.Path
		}
	}

	if entries, err := os.ReadDir(targetSkillsDir); err == nil {
		for _, e := range entries {
			if _, keep := wanted[e.Name()]; !keep {
				_ = removeStagedEntry(filepath.Join(targetSkillsDir, e.Name()))
			}
		}
	}

	for slug, srcDir := range wanted {
		if err := ensureSymlink(srcDir, filepath.Join(targetSkillsDir, slug)); err != nil {
			return err
		}
	}
	return nil
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpName := f.Name()
	defer os.Remove(tmpName)
	_, err = f.Write(data)
	err = errors.Join(err, f.Chmod(perm), f.Close())
	if err != nil {
		return err
	}
	return os.Rename(tmpName, path)
}

func copyFileAtomic(src, dst string, mode os.FileMode) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	data, err := io.ReadAll(in)
	if err != nil {
		return err
	}
	if mode == 0 {
		mode = 0o600
	}
	return writeFileAtomic(dst, data, mode)
}

// ensureLinkedPersistentDir links linkPath -> targetDir, first ensuring targetDir exists
// and losslessly migrating any real (non-link) directory contents at linkPath into targetDir.
// If any migration step fails, linkPath is left untouched so user session data is never lost.
func ensureLinkedPersistentDir(targetDir, linkPath string) error {
	absTarget, err := filepath.Abs(targetDir)
	if err != nil {
		absTarget = filepath.Clean(targetDir)
	}
	if isSameLinkedTarget(absTarget, linkPath) {
		return nil
	}
	if err := os.MkdirAll(absTarget, 0o700); err != nil {
		return err
	}
	isLink, info, lerr := isReparseOrSymlink(linkPath)
	if lerr != nil {
		if os.IsNotExist(lerr) {
			return ensureSymlink(absTarget, linkPath)
		}
		return lerr
	}
	if !isLink && info.IsDir() {
		if canonicalDirKey(absTarget) == canonicalDirKey(linkPath) {
			return nil
		}
		if err := mergeDirInto(linkPath, absTarget); err != nil {
			return fmt.Errorf("migrate staged dir %s into %s: %w", linkPath, absTarget, err)
		}
	}
	return ensureSymlink(absTarget, linkPath)
}

// mergeDirInto moves missing or strictly newer entries from srcDir into dstDir without
// deleting srcDir if any entry fails. SQLite databases (.db/.sqlite/.sqlite3) are migrated
// atomically with their -wal/-shm sidecars so database files are never mismatched.
func mergeDirInto(srcDir, dstDir string) error {
	if err := os.MkdirAll(dstDir, 0o700); err != nil {
		return err
	}
	entries, err := os.ReadDir(srcDir)
	if err != nil {
		return err
	}
	names := make(map[string]struct{}, len(entries))
	for _, e := range entries {
		names[e.Name()] = struct{}{}
	}
	for _, e := range entries {
		name := e.Name()
		if base, ok := sqliteSidecarBase(name); ok {
			if _, hasBase := names[base]; hasBase {
				continue
			}
		}
		srcPath := filepath.Join(srcDir, name)
		dstPath := filepath.Join(dstDir, name)

		isLink, info, err := isReparseOrSymlink(srcPath)
		if err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return err
		}
		if isLink {
			if _, dstErr := os.Lstat(dstPath); os.IsNotExist(dstErr) {
				if err := os.Rename(srcPath, dstPath); err != nil {
					if target, rerr := os.Readlink(srcPath); rerr == nil {
						_ = ensureSymlink(target, dstPath)
					}
				}
			}
			continue
		}
		if info.IsDir() {
			dstLink, dstInfo, dstErr := isReparseOrSymlink(dstPath)
			if os.IsNotExist(dstErr) {
				if err := os.Rename(srcPath, dstPath); err == nil {
					continue
				}
				if err := mergeDirInto(srcPath, dstPath); err != nil {
					return err
				}
				continue
			}
			if dstErr != nil {
				return dstErr
			}
			if !dstLink && dstInfo.IsDir() {
				if err := mergeDirInto(srcPath, dstPath); err != nil {
					return err
				}
			}
			continue
		}
		if isSQLiteMainFile(name) {
			if err := migrateSQLiteGroup(srcDir, dstDir, name); err != nil {
				return err
			}
			continue
		}
		if err := migrateRegularFile(srcPath, dstPath, info); err != nil {
			return err
		}
	}
	return nil
}

func isSQLiteMainFile(name string) bool {
	low := strings.ToLower(name)
	return strings.HasSuffix(low, ".db") || strings.HasSuffix(low, ".sqlite") || strings.HasSuffix(low, ".sqlite3")
}

func sqliteSidecarBase(name string) (string, bool) {
	low := strings.ToLower(name)
	for _, sfx := range []string{"-wal", "-shm"} {
		if strings.HasSuffix(low, sfx) {
			base := name[:len(name)-len(sfx)]
			if isSQLiteMainFile(base) {
				return base, true
			}
		}
	}
	return "", false
}

func sqliteGroupModTime(dir, base string) (time.Time, bool) {
	var latest time.Time
	exists := false
	for _, sfx := range []string{"", "-wal", "-shm"} {
		info, err := os.Stat(filepath.Join(dir, base+sfx))
		if err != nil {
			continue
		}
		if sfx == "" {
			exists = true
		}
		if info.ModTime().After(latest) {
			latest = info.ModTime()
		}
	}
	return latest, exists
}

func migrateSQLiteGroup(srcDir, dstDir, base string) error {
	srcMain := filepath.Join(srcDir, base)
	srcInfo, err := os.Stat(srcMain)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	dstMain := filepath.Join(dstDir, base)
	if dstInfo, derr := os.Stat(dstMain); derr == nil && os.SameFile(srcInfo, dstInfo) {
		return nil
	}
	srcMod, _ := sqliteGroupModTime(srcDir, base)
	dstMod, dstExists := sqliteGroupModTime(dstDir, base)
	if dstExists && !srcMod.After(dstMod) {
		return nil
	}
	// Move the main DB file first so destination WAL/SHM is never stripped if the main move fails.
	if err := moveFile(srcMain, dstMain, srcInfo); err != nil {
		return err
	}
	for _, sfx := range []string{"-wal", "-shm"} {
		srcSide := filepath.Join(srcDir, base+sfx)
		dstSide := filepath.Join(dstDir, base+sfx)
		info, err := os.Stat(srcSide)
		if err == nil {
			if err := moveFile(srcSide, dstSide, info); err != nil {
				return err
			}
		} else if os.IsNotExist(err) && dstExists {
			// Drop stale destination WAL/SHM when replacing with a newer checkpointed DB.
			if rerr := os.Remove(dstSide); rerr != nil && !os.IsNotExist(rerr) {
				return rerr
			}
		}
	}
	return nil
}

func migrateRegularFile(srcPath, dstPath string, srcInfo os.FileInfo) error {
	dstInfo, err := os.Stat(dstPath)
	if err == nil {
		if os.SameFile(srcInfo, dstInfo) || !srcInfo.ModTime().After(dstInfo.ModTime()) {
			return nil
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	return moveFile(srcPath, dstPath, srcInfo)
}

func moveFile(srcPath, dstPath string, srcInfo os.FileInfo) error {
	if err := os.Rename(srcPath, dstPath); err == nil {
		return nil
	}
	mode := os.FileMode(0o600)
	if srcInfo != nil {
		mode = srcInfo.Mode().Perm()
	}
	if err := copyFileAtomic(srcPath, dstPath, mode); err != nil {
		return err
	}
	if srcInfo != nil {
		_ = os.Chtimes(dstPath, srcInfo.ModTime(), srcInfo.ModTime())
	}
	return os.Remove(srcPath)
}

func pruneStaleDirs(parentDir, keepName string, maxKeep int) {
	entries, err := os.ReadDir(parentDir)
	if err != nil || len(entries) <= maxKeep {
		return
	}
	type dirAge struct {
		name string
		mod  int64
	}
	var dirs []dirAge
	for _, e := range entries {
		if !e.IsDir() || e.Name() == keepName {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		dirs = append(dirs, dirAge{name: e.Name(), mod: info.ModTime().UnixNano()})
	}
	sort.Slice(dirs, func(i, j int) bool { return dirs[i].mod > dirs[j].mod })
	for i := maxKeep - 1; i < len(dirs); i++ {
		_ = removeStagedEntry(filepath.Join(parentDir, dirs[i].name))
	}
}
