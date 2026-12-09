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

	"kephal/internal/browser"
	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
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
	InteractiveCLI     bool                         // True when launching an interactive CLI mode terminal tab (isolated from GUI profile files & ACP-only flags).
	SubagentRole       string                       // Non-empty for delegated subagent invocations ("subagent" or "subagent-readonly").
	ReadOnlyPlan       bool                         // True for Claude approval-required plan mode (no MCP tools).
	EnableWorkspaceMCP bool                         // Inject the workspace MCP across all runtimes.
	ComputerUseEnabled bool                         // Inject the computer MCP and suppress duplicate raw cua-driver skill/MCP.
	BrowserMCPEnabled  bool                         // Inject the browser MCP backed by Kephal's CEF browser manager.
	EnableDesktopGuard bool                         // Inject cross-runtime PreToolUse desktop-input shell guard & Codex prefix_rule.
	KephalExe          string                       // Absolute path to kephal binary for `kephal hook-shim`, `computer-mcp`, and `guard-desktop-input`.
	CodexExe           string                       // Optional custom codex executable for auto-signing Codex hook trusted_hash.
	ConfigEnv          []domain.EnvVar              // Optional Kephal per-runtime custom env vars (used to detect explicit API-key/token auth).
	SkipTrustRPC       bool                         // Set in offline unit tests to skip spawning codex app-server for trusted_hash lookup.
	ModelProviders     []domain.CustomModelProvider // User-configured model providers (currently eligible for "pi" and "codex").
	BridgeCodexToPi    *bool                        // When nil or true, bridge ~/.codex/auth.json & native Codex models into isolated Pi.
	CodexModels        []domain.ModelInfo           // Cached/probed native Codex models to bridge into Pi's models.json.
	ProxyBaseURL       string                       // Optional local loopback proxy base URL (Codex Responses<->Chat bridge & dynamic Pi Codex auth).
	ProxyToken         string                       // Per-daemon bearer token authenticating requests to ProxyBaseURL.
}

func (o MaterializeOptions) isCodexPiBridgeEnabled() bool {
	return o.BridgeCodexToPi == nil || *o.BridgeCodexToPi
}

func (o MaterializeOptions) isSubagent() bool {
	return o.SubagentRole == "subagent" || o.SubagentRole == "subagent-readonly"
}

func (o MaterializeOptions) isReadOnlySubagent() bool {
	return o.SubagentRole == "subagent-readonly" || o.SubagentRole == domain.RoleDAGNodeReadOnly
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
	materializerMapMu  sync.Mutex
	materializerByRTMu = make(map[string]*sync.Mutex)
	materializers      = map[string]RuntimeMaterializer{
		"claude": claudeMaterializer{},
		"codex":  codexMaterializer{},
		"agy":    agyMaterializer{},
		"pi":     piMaterializer{},
		"dim":    dimMaterializer{},
	}
)

func lockMaterializer(rt string) func() {
	key := strings.ToLower(strings.TrimSpace(rt))
	if key == "" {
		key = "_default"
	}
	materializerMapMu.Lock()
	mu := materializerByRTMu[key]
	if mu == nil {
		mu = &sync.Mutex{}
		materializerByRTMu[key] = mu
	}
	materializerMapMu.Unlock()
	mu.Lock()
	return mu.Unlock
}

// ProjectOverrideKey returns the canonical project key used in ExtensionSettings.ProjectOverrides.
func ProjectOverrideKey(projectPath string) string {
	return canonicalDirKey(projectPath)
}

// Materialize compiles an isolated RuntimeProfile for opts.Runtime so the agent
// process loads ONLY:
//  1. Its own built-in system capabilities,
//  2. Enabled universal .agents / .agent items (Skills, MCP, Plugins, Hooks), and
//  3. Enabled Kephal-managed / imported extensions, honoring per-project overrides.
func Materialize(opts MaterializeOptions) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	rt := strings.ToLower(strings.TrimSpace(opts.Runtime))
	home := strings.TrimSpace(opts.HomeDir)
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	opts.Runtime = rt
	opts.HomeDir = home
	if strings.TrimSpace(opts.KephalExe) == "" {
		if envExe := strings.TrimSpace(os.Getenv("KEPHAL_EXE")); envExe != "" {
			opts.KephalExe = envExe
		} else if exe, err := os.Executable(); err == nil {
			opts.KephalExe = exe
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
		ActiveHooks:        ActiveHooksSummary(plan.EnabledHooks),
		ActiveMCPs:         ActiveMCPsSummary(plan.EnabledMCPs),
	}

	if !opts.Settings.IsCleanStartupEnabled() {
		unlock := lockMaterializer(rt)
		defer unlock()
		return materializeUnmanagedIsolated(opts, plan, summary)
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

	unlock := lockMaterializer(rt)
	defer unlock()
	prof, sum, err := m.Materialize(opts, plan)
	sum.ActiveHooks = summary.ActiveHooks
	sum.ActiveMCPs = summary.ActiveMCPs
	return prof, sum, err
}

// MaterializeEphemeral builds a strictly 0-intrusion isolated profile under
// <dataDir>/runtime-profiles/<rt>/ephemeral for auxiliary runs (title generation,
// read-only reviews) so they reuse ONLY original agent login and NEVER write
// sessions, caches, or config files into the user's standalone agent directories.
func MaterializeEphemeral(dataDir, homeDir, rt string, cfgEnv []domain.EnvVar, noSessionPersistence bool) (*agent.RuntimeProfile, error) {
	return MaterializeEphemeralWithProviders(dataDir, homeDir, rt, cfgEnv, noSessionPersistence, nil, nil, nil, "", "")
}

// MaterializeEphemeralWithProviders extends MaterializeEphemeral with user-configured
// model providers (for Pi & Codex), Codex-to-Pi bridging, and optional loopback proxy routing.
func MaterializeEphemeralWithProviders(dataDir, homeDir, rt string, cfgEnv []domain.EnvVar, noSessionPersistence bool, providers []domain.CustomModelProvider, bridgeCodex *bool, codexModels []domain.ModelInfo, proxyBaseURL, proxyToken string) (*agent.RuntimeProfile, error) {
	rt = strings.ToLower(strings.TrimSpace(rt))
	dataDir = strings.TrimSpace(dataDir)
	if dataDir == "" {
		return nil, nil
	}
	home := strings.TrimSpace(homeDir)
	if home == "" {
		home, _ = os.UserHomeDir()
	}

	unlock := lockMaterializer(rt)
	defer unlock()

	switch rt {
	case "codex":
		stagedHome := filepath.Join(dataDir, "runtime-profiles", "codex", "ephemeral")
		if err := prepareIsolatedCodexHome(stagedHome, home); err != nil {
			return nil, err
		}
		tomlBytes := buildCodexConfigTOMLWithProvidersProxy(nil, nil, false, nil, providers, proxyBaseURL)
		if err := writeFileAtomic(filepath.Join(stagedHome, "config.toml"), tomlBytes, 0o600); err != nil {
			return nil, err
		}
		env := append(codexIsolatedEnv(stagedHome), codexCustomProviderEnvVarsWithProxy(providers, cfgEnv, proxyBaseURL, proxyToken)...)
		return &agent.RuntimeProfile{
			Hash:         "ephemeral-codex",
			CleanStartup: true,
			Env:          env,
			WorkDir:      stagedHome,
		}, nil

	case "agy":
		stagedGemini := filepath.Join(dataDir, "runtime-profiles", "agy", "ephemeral")
		configDir := filepath.Join(stagedGemini, "config")
		appDataDir := filepath.Join(stagedGemini, "antigravity-cli")
		if err := os.MkdirAll(configDir, 0o700); err != nil {
			return nil, err
		}
		if err := os.MkdirAll(appDataDir, 0o700); err != nil {
			return nil, err
		}
		linkAGYLoginAndRuntimeAssets(home, appDataDir)
		// Ensure no legacy symlink inside ephemeral points outside dataDir.
		for _, sub := range []string{"brain", "annotations", "conversations", "implicit", "persistent_terminals", "cache", "jetski_state.pbtxt"} {
			unlinkIfPointsOutside(filepath.Join(appDataDir, sub), dataDir)
		}
		if err := writeFileAtomic(filepath.Join(configDir, "mcp_config.json"), []byte("{\n  \"mcpServers\": {}\n}\n"), 0o600); err != nil {
			return nil, err
		}
		if err := writeFileAtomic(filepath.Join(configDir, "hooks.json"), []byte("{}\n"), 0o600); err != nil {
			return nil, err
		}
		return &agent.RuntimeProfile{
			Hash:         "ephemeral-agy",
			CleanStartup: true,
			ExtraArgs: []string{
				"--gemini-dir", stagedGemini,
				"--include-default-customizations=false",
			},
			Env: []domain.EnvVar{
				{Key: "KEPHAL_AGY_BRAIN_DIR", Value: filepath.Join(appDataDir, "brain")},
			},
			WorkDir: stagedGemini,
		}, nil

	case "claude":
		hostAuthEnv := readClaudeHostAuthEnv(home)
		env := prepareClaudeIsolatedConfigDir(filepath.Join(dataDir, "runtime-profiles", "claude", "ephemeral"), home, cfgEnv, hostAuthEnv)
		for k, v := range hostAuthEnv {
			if !hasEnvVarKey(cfgEnv, k) && strings.TrimSpace(os.Getenv(k)) == "" {
				env = append(env, domain.EnvVar{Key: k, Value: v})
			}
		}
		var extraArgs []string
		if noSessionPersistence {
			extraArgs = append(extraArgs, "--no-session-persistence")
		}
		return &agent.RuntimeProfile{
			Hash:         "ephemeral-claude",
			CleanStartup: true,
			ExtraArgs:    extraArgs,
			Env:          env,
			WorkDir:      filepath.Join(dataDir, "runtime-profiles", "claude", "ephemeral"),
		}, nil

	case "pi":
		stagedAgent := filepath.Join(dataDir, "runtime-profiles", "pi", "ephemeral")
		if err := os.MkdirAll(stagedAgent, 0o700); err != nil {
			return nil, err
		}
		unlinkIfPointsOutside(filepath.Join(stagedAgent, "sessions"), dataDir)
		bridgeEnabled := bridgeCodex == nil || *bridgeCodex
		stagePiCredentialsAndModels(home, stagedAgent, cfgEnv, bridgeEnabled, codexModels, providers, proxyBaseURL, proxyToken)
		if err := writeFileAtomic(filepath.Join(stagedAgent, "mcp.json"), []byte("{\n  \"mcpServers\": {}\n}\n"), 0o600); err != nil {
			return nil, err
		}
		if err := writeFileAtomic(filepath.Join(stagedAgent, "settings.json"), buildPiCleanSettingsJSON(home), 0o600); err != nil {
			return nil, err
		}
		extraArgs := []string{
			"--agent-dir", stagedAgent,
			"--no-mcp",
			"--no-extensions",
			"--no-skills",
			"--no-prompt-templates",
			"--no-themes",
			"--no-context-files",
		}
		if noSessionPersistence {
			extraArgs = append(extraArgs, "--no-session")
		}
		return &agent.RuntimeProfile{
			Hash:         "ephemeral-pi",
			CleanStartup: true,
			ExtraArgs:    extraArgs,
			Env: []domain.EnvVar{
				{Key: "PI_CODING_AGENT_DIR", Value: stagedAgent},
			},
			WorkDir: stagedAgent,
		}, nil
	case "dim":
		dimHome, err := ensureDimHome(dataDir, homeDir)
		if err != nil {
			return nil, err
		}
		return &agent.RuntimeProfile{
			CleanStartup: true,
			Env: []domain.EnvVar{
				{Key: "DIMCODE_HOME", Value: dimHome},
			},
			WorkDir: dimHome,
		}, nil
	default:
		return nil, nil
	}
}

// materializeUnmanagedIsolated keeps Kephal's own runtime state and configs strictly
// inside opts.DataDir even when CleanStartup is toggled off, so Kephal NEVER mutates
// host ~/.codex, ~/.gemini/antigravity-cli, or ~/.claude directories.
func materializeUnmanagedIsolated(opts MaterializeOptions, plan resolvedPlan, summary domain.RuntimeIsolationSummary) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	prof := &agent.RuntimeProfile{
		Hash:          "unmanaged-" + plan.ProfileHash,
		CleanStartup:  false,
		EnabledSkills: toAgentSkillCommands(opts.Runtime, plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
	}
	if strings.TrimSpace(opts.DataDir) == "" {
		return prof, summary, nil
	}
	switch opts.Runtime {
	case "codex":
		homeDirName := "unmanaged"
		if opts.InteractiveCLI {
			homeDirName = "cli-unmanaged"
		} else if opts.isSubagent() {
			if opts.isReadOnlySubagent() || opts.ReadOnlyPlan {
				homeDirName = "unmanaged-sub-ro"
			} else {
				homeDirName = "unmanaged-sub"
			}
		}
		stagedHome := filepath.Join(opts.DataDir, "runtime-profiles", "codex", homeDirName)
		if err := prepareIsolatedCodexHome(stagedHome, opts.HomeDir); err == nil {
			// Copy host config.toml read-only when present so unmanaged mode honors user prefs
			// without ever letting Kephal write back into ~/.codex/, then append Kephal custom providers.
			realCfg := filepath.Join(opts.HomeDir, ".codex", "config.toml")
			var cfgBytes []byte
			if raw, rerr := os.ReadFile(realCfg); rerr == nil {
				cfgBytes = raw
			}
			if extraProviders := buildCodexCustomProvidersTOMLWithProxy(opts.ModelProviders, opts.ProxyBaseURL); extraProviders != "" {
				if len(cfgBytes) > 0 && cfgBytes[len(cfgBytes)-1] != '\n' {
					cfgBytes = append(cfgBytes, '\n')
				}
				cfgBytes = append(cfgBytes, []byte(extraProviders)...)
			}
			if len(cfgBytes) > 0 {
				_ = writeFileAtomic(filepath.Join(stagedHome, "config.toml"), cfgBytes, 0o600)
			}
			prof.Env = append(codexIsolatedEnv(stagedHome), codexCustomProviderEnvVarsWithProxy(opts.ModelProviders, opts.ConfigEnv, opts.ProxyBaseURL, opts.ProxyToken)...)
			prof.WorkDir = stagedHome
		}
	case "agy":
		agyDirName := "unmanaged"
		agyGemFlag := "--gemini-dir"
		if opts.InteractiveCLI {
			agyDirName = "cli-unmanaged"
			// Top-level interactive `agy` accepts `--gemini_dir` (underscore), whereas `agy acp` accepts `--gemini-dir`.
			agyGemFlag = "--gemini_dir"
		} else if opts.isSubagent() {
			if opts.isReadOnlySubagent() || opts.ReadOnlyPlan {
				agyDirName = "unmanaged-sub-ro"
			} else {
				agyDirName = "unmanaged-sub"
			}
		}
		stagedGemini := filepath.Join(opts.DataDir, "runtime-profiles", "agy", agyDirName)
		configDir := filepath.Join(stagedGemini, "config")
		appDataDir := filepath.Join(stagedGemini, "antigravity-cli")
		stateRoot := filepath.Join(opts.DataDir, "runtime-profiles", "agy", "state")
		if os.MkdirAll(configDir, 0o700) == nil && os.MkdirAll(appDataDir, 0o700) == nil {
			if err := linkAGYKephalState(opts.DataDir, stateRoot, appDataDir, opts.HomeDir); err != nil {
				return nil, summary, err
			}
			linkAGYLoginAndRuntimeAssets(opts.HomeDir, appDataDir)
			// Copy read-only host config files (never symlink!) so Kephal never mutates ~/.gemini/config.
			realCfgDir := filepath.Join(opts.HomeDir, ".gemini", "config")
			for _, f := range []string{"mcp_config.json", "hooks.json"} {
				if raw, rerr := os.ReadFile(filepath.Join(realCfgDir, f)); rerr == nil {
					_ = writeFileAtomic(filepath.Join(configDir, f), raw, 0o600)
				}
			}
			prof.ExtraArgs = []string{agyGemFlag, stagedGemini}
			prof.Env = []domain.EnvVar{{Key: "KEPHAL_AGY_BRAIN_DIR", Value: filepath.Join(stateRoot, "brain")}}
			prof.WorkDir = stagedGemini
		}
	case "claude":
		hostAuthEnv := readClaudeHostAuthEnv(opts.HomeDir)
		homeDirName := "home"
		if opts.InteractiveCLI {
			homeDirName = "cli"
		} else if opts.isSubagent() {
			if opts.isReadOnlySubagent() || opts.ReadOnlyPlan {
				homeDirName = "unmanaged-sub-ro"
			} else {
				homeDirName = "unmanaged-sub"
			}
		}
		claudeHome := filepath.Join(opts.DataDir, "runtime-profiles", "claude", homeDirName)
		if env := prepareClaudeIsolatedConfigDir(claudeHome, opts.HomeDir, opts.ConfigEnv, hostAuthEnv); len(env) > 0 {
			prof.Env = env
			prof.WorkDir = claudeHome
		}
	case "pi":
		dirName := "unmanaged"
		if opts.InteractiveCLI {
			dirName = "cli-unmanaged"
		} else if opts.isSubagent() {
			if opts.isReadOnlySubagent() || opts.ReadOnlyPlan {
				dirName = "unmanaged-sub-ro"
			} else {
				dirName = "unmanaged-sub"
			}
		}
		baseRoot := filepath.Join(opts.DataDir, "runtime-profiles", "pi")
		stagedAgent := filepath.Join(baseRoot, dirName)
		sessionsDir := filepath.Join(baseRoot, "state", "sessions")
		if os.MkdirAll(stagedAgent, 0o700) == nil && os.MkdirAll(sessionsDir, 0o700) == nil {
			unlinkIfPointsOutside(filepath.Join(stagedAgent, "sessions"), opts.DataDir)
			_ = ensureLinkedPersistentDir(sessionsDir, filepath.Join(stagedAgent, "sessions"))
			stagePiCredentialsAndModels(opts.HomeDir, stagedAgent, opts.ConfigEnv, opts.isCodexPiBridgeEnabled(), opts.CodexModels, opts.ModelProviders, opts.ProxyBaseURL, opts.ProxyToken)
			// Copy read-only host settings/mcp files (never symlink!) so Kephal never mutates ~/.pi/agent.
			realAgent := filepath.Join(opts.HomeDir, ".pi", "agent")
			for _, f := range []string{"settings.json", "mcp.json"} {
				if raw, rerr := os.ReadFile(filepath.Join(realAgent, f)); rerr == nil {
					_ = writeFileAtomic(filepath.Join(stagedAgent, f), raw, 0o600)
				}
			}
			prof.ExtraArgs = []string{"--agent-dir", stagedAgent, "--session-dir", sessionsDir}
			prof.Env = []domain.EnvVar{
				{Key: "PI_CODING_AGENT_DIR", Value: stagedAgent},
				{Key: "PI_CODING_AGENT_SESSION_DIR", Value: sessionsDir},
			}
			prof.WorkDir = stagedAgent
		}
	case "dim":
		if dimHome, err := ensureDimHome(opts.DataDir, opts.HomeDir); err == nil {
			prof.Env = []domain.EnvVar{{Key: "DIMCODE_HOME", Value: dimHome}}
			prof.WorkDir = dimHome
		}
	}
	return prof, summary, nil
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
			ActiveHooks:        ActiveHooksSummary(plan.EnabledHooks),
			ActiveMCPs:         ActiveMCPsSummary(plan.EnabledMCPs),
		}
	}
	return out
}

// DiscoverManagedCommands returns the exact slash-command and skill catalog that
// should appear in Kephal's composer (`/` and `$` menus) when clean startup is ON,
// including embedded moejs script plugin slash commands.
func DiscoverManagedCommands(settings domain.ExtensionSettings, rt, home, worktree, projectPath string, probed []domain.AgentCommand) []domain.AgentCommand {
	rt = strings.ToLower(strings.TrimSpace(rt))
	plan := buildResolvedPlan(MaterializeOptions{
		HomeDir:     home,
		Worktree:    worktree,
		ProjectPath: projectPath,
		Runtime:     rt,
		Settings:    settings,
	})
	pluginCmds := toPluginSlashCommands(rt, plan.EnabledPlugins)
	if !settings.IsCleanStartupEnabled() {
		return domain.MergeAgentCommands(pluginCmds, agent.DiscoverRuntimeCommands(rt, worktree, probed))
	}

	var lists [][]domain.AgentCommand
	if len(pluginCmds) > 0 {
		lists = append(lists, pluginCmds)
	}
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

func toPluginSlashCommands(rt string, plugins []UnpackedPlugin) []domain.AgentCommand {
	var out []domain.AgentCommand
	for _, up := range plugins {
		for _, cmd := range up.Item.ScriptCommands {
			out = append(out, domain.AgentCommand{
				Name:        cmd.Name,
				DisplayName: cmd.Title,
				Description: cmd.Description,
				Kind:        domain.CommandKindSlash,
				Scope:       "plugin",
				Source:      rt,
				HostAction:  fmt.Sprintf("plugin:%s:%s", up.Item.ID, cmd.Name),
			})
		}
	}
	return out
}

func isolatedSourcesForRuntime(rt string) []string {
	switch rt {
	case "claude":
		return []string{"~/.claude/skills", "~/.claude/plugins", "~/.claude/settings.json", "~/.claude.json", ".claude/", ".mcp.json"}
	case "codex":
		return []string{"~/.codex/config.toml", "~/.codex/skills", "~/.codex/plugins", "~/.codex/hooks.json", "codex_apps"}
	case "agy":
		return []string{"~/.gemini/config", "~/.gemini/antigravity-cli/skills"}
	case "pi":
		return []string{"~/.pi/agent/skills", "~/.pi/agent/extensions", "~/.pi/agent/mcp.json", "~/.pi/agent/settings.json", ".pi/"}
	case "dim":
		return []string{"~/.dimcode/skills", "~/.dimcode/hooks.json", "~/.dimcode/mcp.json", "~/.agents/skills", ".dimcode/"}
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
	// Host config followed live (see host_live.go); never loaded twice.
	if live := resolveHostLive(opts.Settings, opts.HomeDir, visibleHooks, visibleMCPs, visiblePlugins); len(live.Hooks)+len(live.MCPs)+len(live.Plugins) > 0 {
		visibleHooks = append(visibleHooks, live.Hooks...)
		visibleMCPs = append(visibleMCPs, live.MCPs...)
		visiblePlugins = append(visiblePlugins, live.Plugins...)
	}
	sysMap := DiscoverSystemSkills(opts.HomeDir)

	// 1. Standalone Skills (global .agents + project .agents + managed) with project override
	var enabledSkills, disabledSkills []domain.SkillItem
	seenSkillName := make(map[string]struct{})
	for _, sk := range visibleSkills {
		effEnabled := applyBoolOverride(sk.Enabled, projOv.Skills, sk.Key)
		// Capability routing: when Kephal Computer Automation is enabled, suppress raw cua-driver CLI skills
		// so agents use the built-in computer MCP.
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
	seenHookSig := make(map[string]struct{})
	for _, hk := range visibleHooks {
		effEnabled := applyBoolOverride(hk.Config.Enabled, projOv.Hooks, hk.Key)
		if !effEnabled || !HookScopeAllows(hk.Config, opts.ProjectPath, opts.Worktree) ||
			!domain.RuntimeFilterAllows(hk.Config.Runtimes, opts.Runtime) || !domain.HookEventSupportsRuntime(hk.Config.Event, opts.Runtime) {
			continue
		}
		// The same hook (event, matcher, command) from two sources runs once.
		sig := hookSignature(hk.Config)
		if _, dup := seenHookSig[sig]; dup {
			continue
		}
		seenHookSig[sig] = struct{}{}
		enabledHooks = append(enabledHooks, hk)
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
				sig := hookSignature(hk.Config)
				if _, dup := seenHookSig[sig]; dup {
					continue
				}
				seenHookSig[sig] = struct{}{}
				enabledHooks = append(enabledHooks, hk)
			}
		}
		if opts.Runtime == "claude" && len(up.Item.ClaudeNativeExtra) > 0 && up.Item.Path != "" {
			claudeNativeDirs = append(claudeNativeDirs, up.Item.Path)
		}
	}

	// 4b. Built-in workspace and session collaboration MCP.
	if opts.EnableWorkspaceMCP && !opts.ReadOnlyPlan && strings.TrimSpace(opts.KephalExe) != "" {
		mcpArgs := []string{"mcp"}
		if strings.TrimSpace(opts.DataDir) != "" {
			mcpArgs = append(mcpArgs, "--data-dir", opts.DataDir)
		}
		enabledMCPs = append(enabledMCPs, domain.MCPItem{
			Key: "builtin-mcp:" + domain.BuiltinWorkspaceMCPID,
			Config: domain.MCPServerConfig{
				ID:                domain.BuiltinWorkspaceMCPID,
				Name:              "Kephal Workspace Collaboration",
				Transport:         domain.MCPTransportStdio,
				Command:           opts.KephalExe,
				Args:              mcpArgs,
				StartupTimeoutSec: 20,
				ToolTimeoutSec:    660,
				Enabled:           true,
				Origin:            domain.OriginKephal,
			},
		})
	}

	// 5. Built-in computer automation MCP.
	if opts.ComputerUseEnabled && !opts.ReadOnlyPlan && strings.TrimSpace(opts.KephalExe) != "" {
		cuaArgs := []string{"computer-mcp"}
		if strings.TrimSpace(opts.DataDir) != "" {
			cuaArgs = append(cuaArgs, "--data-dir", opts.DataDir)
		}
		enabledMCPs = append(enabledMCPs, domain.MCPItem{
			Key: "builtin-mcp:" + domain.BuiltinComputerMCPID,
			Config: domain.MCPServerConfig{
				ID:                domain.BuiltinComputerMCPID,
				Name:              "Kephal Computer Automation",
				Transport:         domain.MCPTransportStdio,
				Command:           opts.KephalExe,
				Args:              cuaArgs,
				StartupTimeoutSec: 30,
				ToolTimeoutSec:    120,
				Enabled:           true,
				Origin:            domain.OriginKephal,
			},
		})
	}

	// 5b. Built-in browser MCP.
	browserReady := opts.BrowserMCPEnabled
	if !browserReady && opts.EnableWorkspaceMCP && strings.TrimSpace(opts.DataDir) != "" {
		if _, err := browser.ResolveInstalledEngine(opts.DataDir); err == nil {
			browserReady = true
		}
	}
	if browserReady && !opts.ReadOnlyPlan && strings.TrimSpace(opts.KephalExe) != "" {
		brArgs := []string{"browser-mcp"}
		if strings.TrimSpace(opts.DataDir) != "" {
			brArgs = append(brArgs, "--data-dir", opts.DataDir)
		}
		enabledMCPs = append(enabledMCPs, domain.MCPItem{
			Key: "builtin-mcp:" + domain.BuiltinBrowserMCPID,
			Config: domain.MCPServerConfig{
				ID:                domain.BuiltinBrowserMCPID,
				Name:              "Kephal Built-in Browser",
				Transport:         domain.MCPTransportStdio,
				Command:           opts.KephalExe,
				Args:              brArgs,
				StartupTimeoutSec: 30,
				ToolTimeoutSec:    120,
				Enabled:           true,
				Origin:            domain.OriginKephal,
			},
		})
	}

	// 6. Built-in cross-runtime Shell Desktop Input Guard hook (anti-bypass)
	if opts.EnableDesktopGuard && strings.TrimSpace(opts.KephalExe) != "" {
		matcher := "Bash"
		if opts.Runtime == "agy" {
			matcher = "run_command|Bash|shell"
		} else if opts.Runtime == "pi" {
			matcher = "bash|powershell"
		} else if opts.Runtime == "dim" {
			matcher = "exec|execute"
		}
		guardArgs := fmt.Sprintf("guard-desktop-input --runtime %s --enabled=%t", opts.Runtime, opts.ComputerUseEnabled)
		guardCmd := shellQuoteForPlatform(opts.KephalExe) + " " + guardArgs
		if goruntime.GOOS == "windows" && opts.Runtime == "codex" {
			// Codex runs Windows hooks in PowerShell. The pipeline waits for the GUI
			// executable, and the explicit exit preserves its blocking exit code.
			exe := strings.NewReplacer("'", "''", "\u2018", "\u2018\u2018", "\u2019", "\u2019\u2019").Replace(opts.KephalExe)
			guardCmd = fmt.Sprintf("$ErrorActionPreference = 'Stop'; & '%s' %s | Write-Output; exit $LASTEXITCODE", exe, guardArgs)
		}
		enabledHooks = append(enabledHooks, domain.HookItem{
			Key: "builtin-hook:kephal-desktop-input-guard",
			Config: domain.HookConfig{
				ID:         "kephal-desktop-input-guard",
				Name:       "Kephal Desktop Input Guard",
				Event:      domain.HookPreToolUse,
				Matcher:    matcher,
				Command:    guardCmd,
				TimeoutSec: 5,
				Mode:       domain.HookModeNative,
				Enabled:    true,
				Origin:     domain.OriginKephal,
			},
		})
	}

	pluginKeys := make([]string, 0, len(enabledPlugins))
	for _, up := range enabledPlugins {
		pluginKeys = append(pluginKeys, up.Item.Key+":"+up.Item.Version)
	}

	var rtProviders []domain.CustomModelProvider
	if domain.IsCustomProviderEligibleRuntime(opts.Runtime) {
		for _, p := range opts.ModelProviders {
			if p.SupportsRuntime(opts.Runtime) && len(p.EnabledModelsForRuntime(opts.Runtime)) > 0 {
				rtProviders = append(rtProviders, p.Clone())
			}
		}
	}
	var bridgedCodexIDs []string
	bridgeCodex := opts.Runtime == "pi" && opts.isCodexPiBridgeEnabled()
	if bridgeCodex {
		for _, m := range agent.FilterNativeCodexModels(opts.CodexModels) {
			bridgedCodexIDs = append(bridgedCodexIDs, m.ID)
		}
	}

	hashPayload, _ := json.Marshal(struct {
		RT          string                       `json:"rt"`
		Clean       bool                         `json:"clean"`
		CLI         bool                         `json:"cli,omitempty"`
		SubRole     string                       `json:"sr,omitempty"`
		RO          bool                         `json:"ro"`
		WorkspaceMC bool                         `json:"wmcp"`
		CUA         bool                         `json:"cua"`
		Guard       bool                         `json:"guard"`
		Worktree    string                       `json:"wt"`
		Project     string                       `json:"pr"`
		EnSkills    []domain.SkillItem           `json:"es"`
		DisPaths    []string                     `json:"ds"`
		EnMCPs      []domain.MCPItem             `json:"em"`
		EnPlugins   []string                     `json:"ep"`
		EnHooks     []domain.HookItem            `json:"eh"`
		NativePlugs []string                     `json:"np"`
		Providers   []domain.CustomModelProvider `json:"mp,omitempty"`
		BridgeCodex bool                         `json:"bc,omitempty"`
		CodexIDs    []string                     `json:"ci,omitempty"`
		ProxyBase   string                       `json:"px,omitempty"`
	}{
		RT:          opts.Runtime,
		Clean:       opts.Settings.IsCleanStartupEnabled(),
		CLI:         opts.InteractiveCLI,
		SubRole:     opts.SubagentRole,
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
		Providers:   rtProviders,
		BridgeCodex: bridgeCodex,
		CodexIDs:    bridgedCodexIDs,
		ProxyBase:   strings.TrimSpace(opts.ProxyBaseURL),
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
	justification := "Direct cua-driver CLI automation is blocked; use the host-managed " + domain.BuiltinComputerMCPID + " MCP tools instead."
	if !computerUseEnabled {
		justification = "Direct cua-driver CLI automation is blocked; ask the user to enable Computer Automation in Kephal Settings > Automation."
	}
	return fmt.Sprintf(`# Managed by Kephal desktop input guard.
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

func buildHookCommand(hk domain.HookConfig, rt, kephalExe, dataDir string) string {
	if hk.IsScriptHook() && strings.TrimSpace(kephalExe) != "" {
		parts := []string{
			shellQuoteForPlatform(kephalExe),
			"hook-shim",
			"--runtime", rt,
			"--event", string(hk.Event),
			"--id", shellQuoteForPlatform(hk.ID),
			"--plugin-dir", shellQuoteForPlatform(hk.ScriptDir),
			"--handler", shellQuoteForPlatform(hk.ScriptHandler),
		}
		if strings.TrimSpace(dataDir) != "" {
			parts = append(parts, "--data-dir", shellQuoteForPlatform(dataDir))
		}
		if strings.TrimSpace(hk.Cwd) != "" {
			parts = append(parts, "--cwd", shellQuoteForPlatform(hk.Cwd))
		}
		if hk.TimeoutSec > 0 {
			parts = append(parts, "--timeout", strconv.Itoa(hk.TimeoutSec))
		}
		joined := strings.Join(parts, " ")
		if goruntime.GOOS == "windows" && strings.HasPrefix(joined, `"`) && strings.HasSuffix(joined, `"`) {
			return `"` + joined + `"`
		}
		return joined
	}
	cmd := strings.TrimSpace(hk.Command)
	if hk.Mode == domain.HookModeNative || strings.TrimSpace(kephalExe) == "" {
		return cmd
	}
	parts := []string{
		shellQuoteForPlatform(kephalExe),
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

func buildClaudeCodexHooksMap(items []domain.HookItem, rt, kephalExe, dataDir string) map[string][]map[string]any {
	byEvent := make(map[string][]map[string]any)
	for _, it := range items {
		hk := it.Config
		if !domain.HookEventSupportsRuntime(hk.Event, rt) {
			continue
		}
		handler := map[string]any{
			"type":    "command",
			"command": buildHookCommand(hk, rt, kephalExe, dataDir),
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

func buildAGYHooksJSON(items []domain.HookItem, kephalExe, dataDir string) ([]byte, error) {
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
			"command": buildHookCommand(hk, "agy", kephalExe, dataDir),
		}
		if hk.TimeoutSec > 0 {
			handler["timeout"] = hk.TimeoutSec
		}

		name := fmt.Sprintf("kephal-%s-%d", Slugify(hk.ID), i)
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

	// 2. Write clean settings.json carrying the resolved hook set (Kephal-managed,
	// project-native, shared/project .agents, plugin, built-in guards), forwarding
	// ONLY standalone login/auth env keys from ~/.claude/settings.json when not
	// explicitly overridden in Kephal Runtime Settings.
	//
	// The file is passed via --settings ("command line" settings). Because Claude is
	// launched with --setting-sources= (no user/project/local files), nothing the
	// agent or the repository can write overrides these hooks; only an administrator
	// managed-settings policy ranks higher. Managed settings themselves cannot be used
	// here: Claude Code reads them only from fixed, root-owned system paths.
	//
	// Never write disableAllHooks when the set is empty: that flag also blocks
	// built-in hook-based features such as /goal ("can't run while hooks are
	// restricted"). An empty set simply means no "hooks" key.
	settingsPath := filepath.Join(stageDir, "settings.json")
	hooksMap := buildClaudeCodexHooksMap(plan.EnabledHooks, "claude", opts.KephalExe, opts.DataDir)
	settingsDoc := map[string]any{}
	if len(hooksMap) > 0 {
		settingsDoc["hooks"] = hooksMap
	}
	hostAuthEnv := readClaudeHostAuthEnv(opts.HomeDir)
	forwardedAuthEnv := make(map[string]string)
	for k, v := range hostAuthEnv {
		if !hasEnvVarKey(opts.ConfigEnv, k) && strings.TrimSpace(os.Getenv(k)) == "" {
			forwardedAuthEnv[k] = v
		}
	}
	if len(forwardedAuthEnv) > 0 {
		settingsDoc["env"] = forwardedAuthEnv
	}
	settingsBytes, err := json.MarshalIndent(settingsDoc, "", "  ")
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(settingsPath, settingsBytes, 0o600); err != nil {
		return nil, summary, err
	}

	claudeHomeName := "home"
	if opts.InteractiveCLI {
		claudeHomeName = "cli"
	}
	claudeHome := filepath.Join(baseRoot, claudeHomeName)
	claudeEnv := prepareClaudeIsolatedConfigDir(claudeHome, opts.HomeDir, opts.ConfigEnv, hostAuthEnv)

	var extraArgs []string
	if opts.InteractiveCLI {
		// Single-token `--setting-sources=` avoids Windows PowerShell 5.1 stripping empty '' arguments.
		extraArgs = []string{
			"--setting-sources=",
			"--strict-mcp-config",
			"--mcp-config", mcpPath,
			"--settings", settingsPath,
		}
	} else {
		extraArgs = []string{
			"--setting-sources", "",
			"--strict-mcp-config",
			"--mcp-config", mcpPath,
			"--settings", settingsPath,
		}
	}

	// 3. Stage enabled skills into a clean plugin bundle mounted via --plugin-dir.
	if len(plan.EnabledSkills) > 0 {
		pluginDir := filepath.Join(stageDir, "skills-plugin")
		if err := os.MkdirAll(filepath.Join(pluginDir, ".claude-plugin"), 0o700); err != nil {
			return nil, summary, err
		}
		manifest := []byte("{\n  \"name\": \"kephal\",\n  \"version\": \"1.0.0\",\n  \"description\": \"Kephal managed & shared .agents skills\"\n}\n")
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

	pruneStaleDirs(baseRoot, plan.ProfileHash, 8, "home", "cli", "ephemeral", "probe")

	return &agent.RuntimeProfile{
		Hash:          plan.ProfileHash,
		CleanStartup:  true,
		ExtraArgs:     extraArgs,
		Env:           claudeEnv,
		WorkDir:       stageDir,
		EnabledSkills: toAgentSkillCommands("claude", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

var claudeAuthEnvKeys = []string{
	"ANTHROPIC_API_KEY",
	"ANTHROPIC_AUTH_TOKEN",
	"ANTHROPIC_BASE_URL",
	"ANTHROPIC_CUSTOM_HEADERS",
}

func hasEnvVarKey(vars []domain.EnvVar, key string) bool {
	for _, kv := range vars {
		if strings.EqualFold(strings.TrimSpace(kv.Key), key) && strings.TrimSpace(kv.Value) != "" {
			return true
		}
	}
	return false
}

// readClaudeHostAuthEnv extracts ONLY standalone auth/endpoint env vars from
// ~/.claude/settings.json (strictly read-only) so Kephal's `--setting-sources ""`
// isolation reuses the user's original login without loading host hooks/MCP/skills.
func readClaudeHostAuthEnv(homeDir string) map[string]string {
	if strings.TrimSpace(homeDir) == "" {
		return nil
	}
	b, err := os.ReadFile(filepath.Join(homeDir, ".claude", "settings.json"))
	if err != nil {
		return nil
	}
	var cfg struct {
		Env map[string]string `json:"env"`
	}
	if json.Unmarshal(b, &cfg) != nil || len(cfg.Env) == 0 {
		return nil
	}
	out := make(map[string]string)
	for _, key := range claudeAuthEnvKeys {
		if val := strings.TrimSpace(cfg.Env[key]); val != "" {
			out[key] = val
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// prepareClaudeIsolatedConfigDir configures CLAUDE_CONFIG_DIR inside Kephal's
// own directory whenever Claude auth does not rely exclusively on a macOS
// Keychain item keyed by default CLAUDE_CONFIG_DIR. Only login credentials
// (.credentials.json symlink and non-symlinked oauthAccount seed) are reused.
func prepareClaudeIsolatedConfigDir(stagedHome, homeDir string, cfgEnv []domain.EnvVar, hostAuthEnv map[string]string) []domain.EnvVar {
	if strings.TrimSpace(stagedHome) == "" || hasEnvVarKey(cfgEnv, "CLAUDE_CONFIG_DIR") || strings.TrimSpace(os.Getenv("CLAUDE_CONFIG_DIR")) != "" {
		return nil
	}
	realClaudeDir := filepath.Join(homeDir, ".claude")
	credSrc := filepath.Join(realClaudeDir, ".credentials.json")
	_, credErr := os.Lstat(credSrc)
	hasCredFile := homeDir != "" && credErr == nil
	hasTokenAuth := hasEnvVarKey(cfgEnv, "ANTHROPIC_API_KEY") ||
		hasEnvVarKey(cfgEnv, "ANTHROPIC_AUTH_TOKEN") ||
		strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY")) != "" ||
		strings.TrimSpace(os.Getenv("ANTHROPIC_AUTH_TOKEN")) != "" ||
		hostAuthEnv["ANTHROPIC_API_KEY"] != "" ||
		hostAuthEnv["ANTHROPIC_AUTH_TOKEN"] != ""

	// On macOS, Claude Code derives its Keychain service name from CLAUDE_CONFIG_DIR;
	// overriding CLAUDE_CONFIG_DIR when only Keychain OAuth exists would sign the user out.
	if goruntime.GOOS == "darwin" && !hasCredFile && !hasTokenAuth {
		return nil
	}
	if err := os.MkdirAll(stagedHome, 0o700); err != nil {
		return nil
	}
	if hasCredFile && canonicalDirKey(realClaudeDir) != canonicalDirKey(stagedHome) {
		_ = ensureSymlink(credSrc, filepath.Join(stagedHome, ".credentials.json"))
	}
	// Seed non-symlinked .claude.json with oauthAccount metadata ONLY (never symlink ~/.claude.json).
	stagedMeta := filepath.Join(stagedHome, ".claude.json")
	if _, err := os.Stat(stagedMeta); os.IsNotExist(err) && homeDir != "" {
		seed := map[string]any{"hasCompletedOnboarding": true}
		if raw, rerr := os.ReadFile(filepath.Join(homeDir, ".claude.json")); rerr == nil {
			var hostRoot map[string]any
			if json.Unmarshal(raw, &hostRoot) == nil {
				if acc, ok := hostRoot["oauthAccount"]; ok && acc != nil {
					seed["oauthAccount"] = acc
				}
			}
		}
		if b, merr := json.MarshalIndent(seed, "", "  "); merr == nil {
			_ = writeFileAtomic(stagedMeta, b, 0o600)
		}
	}
	return []domain.EnvVar{{Key: "CLAUDE_CONFIG_DIR", Value: stagedHome}}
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

	codexHomeName := "home"
	if opts.InteractiveCLI {
		// Isolate CLI mode's CODEX_HOME from GUI app-server's home so concurrent GUI + CLI
		// Codex sessions never contend on config.toml or SQLite WAL state.
		codexHomeName = "cli"
	} else if opts.isSubagent() {
		if opts.isReadOnlySubagent() || opts.ReadOnlyPlan {
			codexHomeName = "subagent-ro"
		} else {
			codexHomeName = "subagent"
		}
	}
	stagedHome := filepath.Join(opts.DataDir, "runtime-profiles", "codex", codexHomeName)
	if err := prepareIsolatedCodexHome(stagedHome, opts.HomeDir); err != nil {
		return nil, summary, err
	}

	// Symlink Kephal-managed, plugin-unpacked, & .agent (singular) skills into stagedHome/skills/.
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
	hooksMap := buildClaudeCodexHooksMap(plan.EnabledHooks, "codex", opts.KephalExe, opts.DataDir)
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
			hookTrust = resolveCodexHookTrustHashes(stagedHome, opts.CodexExe, hooksBytes)
		}
	} else {
		_ = os.Remove(hooksPath)
	}

	tomlBytes := buildCodexConfigTOMLWithProvidersProxy(plan.DisabledSkills, plan.EnabledMCPs, hooksEnabled, hookTrust, opts.ModelProviders, opts.ProxyBaseURL)
	if err := writeFileAtomic(filepath.Join(stagedHome, "config.toml"), tomlBytes, 0o600); err != nil {
		return nil, summary, err
	}

	// Write or remove Codex execution policy rules blocking direct cua-driver CLI bypasses.
	rulesPath := filepath.Join(stagedHome, "rules", "kephal-computer-use.rules")
	if opts.EnableDesktopGuard {
		if err := writeFileAtomic(rulesPath, []byte(codexDesktopGuardRules(opts.ComputerUseEnabled)), 0o600); err != nil {
			return nil, summary, err
		}
	} else {
		_ = os.Remove(rulesPath)
	}

	codexEnv := append(codexIsolatedEnv(stagedHome), codexCustomProviderEnvVarsWithProxy(opts.ModelProviders, opts.ConfigEnv, opts.ProxyBaseURL, opts.ProxyToken)...)
	return &agent.RuntimeProfile{
		Hash:          plan.ProfileHash,
		CleanStartup:  true,
		Env:           codexEnv,
		WorkDir:       stagedHome,
		EnabledSkills: toAgentSkillCommands("codex", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

// prepareIsolatedCodexHome creates a strictly 0-intrusion CODEX_HOME inside Kephal's
// own directory: ONLY login credentials (auth.json) are symlinked from ~/.codex.
// Sessions, SQLite databases, session_index.jsonl, models_cache.json, config.toml,
// hooks.json, rules, and skills all live strictly inside stagedHome. Any legacy
// symlinks pointing out to ~/.codex are safely unlinked without touching ~/.codex.
func prepareIsolatedCodexHome(stagedHome, homeDir string) error {
	if err := os.MkdirAll(stagedHome, 0o700); err != nil {
		return err
	}
	for _, name := range []string{"sessions", "archived_sessions", "session_index.jsonl", "models_cache.json"} {
		dst := filepath.Join(stagedHome, name)
		unlinkIfPointsOutside(dst, stagedHome)
		if homeDir != "" {
			if err := unlinkSharedFile(filepath.Join(homeDir, ".codex", name), dst); err != nil {
				return err
			}
		}
	}
	for _, dirName := range []string{"sessions", "archived_sessions"} {
		if err := os.MkdirAll(filepath.Join(stagedHome, dirName), 0o700); err != nil {
			return err
		}
	}
	// Share a single Codex packages cache across Kephal's isolated Codex profiles
	// (<dataDir>/runtime-profiles/codex/shared-packages) so home/cli/subagent never
	// duplicate gigabytes of downloaded packages while staying strictly inside dataDir.
	sharedPackages := filepath.Join(filepath.Dir(stagedHome), "shared-packages")
	unlinkIfPointsOutside(filepath.Join(stagedHome, "packages"), filepath.Dir(stagedHome))
	_ = ensureLinkedPersistentDir(sharedPackages, filepath.Join(stagedHome, "packages"))
	if strings.TrimSpace(homeDir) != "" {
		realCodexHome := filepath.Join(homeDir, ".codex")
		if canonicalDirKey(realCodexHome) != canonicalDirKey(stagedHome) {
			authSrc := filepath.Join(realCodexHome, "auth.json")
			if _, err := os.Lstat(authSrc); err == nil {
				_ = ensureSymlink(authSrc, filepath.Join(stagedHome, "auth.json"))
			}
		}
	}
	return nil
}

// codexIsolatedEnv returns the 0-intrusion environment override for Codex:
// CODEX_HOME isolates config.toml, hooks, skills, plugins, sessions, and SQLite
// strictly inside Kephal's directory; CODEX_SQLITE_HOME is never pointed at ~/.codex.
func codexIsolatedEnv(stagedHome string) []domain.EnvVar {
	return []domain.EnvVar{
		{Key: "CODEX_HOME", Value: stagedHome},
	}
}

func isNativeCodexAgentsDir(skillDir string) bool {
	slashed := filepath.ToSlash(filepath.Clean(skillDir))
	return strings.Contains(slashed, "/.agents/skills/")
}

func buildCodexConfigTOML(disabledSkills []domain.SkillItem, enabledMCPs []domain.MCPItem, hooksEnabled bool, hookTrust map[string]string) []byte {
	return buildCodexConfigTOMLWithProvidersProxy(disabledSkills, enabledMCPs, hooksEnabled, hookTrust, nil, "")
}

func buildCodexConfigTOMLWithProviders(disabledSkills []domain.SkillItem, enabledMCPs []domain.MCPItem, hooksEnabled bool, hookTrust map[string]string, providers []domain.CustomModelProvider) []byte {
	return buildCodexConfigTOMLWithProvidersProxy(disabledSkills, enabledMCPs, hooksEnabled, hookTrust, providers, "")
}

func buildCodexConfigTOMLWithProvidersProxy(disabledSkills []domain.SkillItem, enabledMCPs []domain.MCPItem, hooksEnabled bool, hookTrust map[string]string, providers []domain.CustomModelProvider, proxyBaseURL string) []byte {
	var b strings.Builder
	b.WriteString("# Managed by Kephal clean-startup runtime isolation.\n\n")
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

	// Auto-trust managed hooks explicitly enabled in Kephal.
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
			if domain.CanonicalBuiltinMCPID(srv.ID) != "" {
				b.WriteString(`env_vars = ["KEPHAL_WORKSPACE_TOKEN", "KEPHAL_THREAD_ID"]` + "\n")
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
	if provTOML := buildCodexCustomProvidersTOMLWithProxy(providers, proxyBaseURL); provTOML != "" {
		b.WriteString(provTOML)
	}
	return []byte(b.String())
}

// buildCodexCustomProvidersTOML renders `[model_providers.kephal_<slug>]` blocks for
// every enabled OpenAI-compatible user-configured model provider targeting Codex.
func buildCodexCustomProvidersTOML(providers []domain.CustomModelProvider) string {
	return buildCodexCustomProvidersTOMLWithProxy(providers, "")
}

// buildCodexCustomProvidersTOMLWithProxy renders `[model_providers.kephal_<slug>]` blocks.
// When proxyBaseURL is provided and a provider uses OpenAI Chat Completions, Codex is routed
// through Kephal's local loopback Responses<->Chat bridge (`wire_api = "responses"`) so all
// Codex CLI versions reliably drive Chat Completions endpoints without deprecated `wire_api = "chat"`.
func buildCodexCustomProvidersTOMLWithProxy(providers []domain.CustomModelProvider, proxyBaseURL string) string {
	proxyBase := strings.TrimRight(strings.TrimSpace(proxyBaseURL), "/")
	var b strings.Builder
	seen := make(map[string]bool)
	for _, raw := range providers {
		if domain.IsUnsupportedProviderAPI(raw.API) {
			continue
		}
		p := raw.Clone()
		if !p.SupportsRuntime("codex") || p.ID == "" {
			continue
		}
		if len(p.EnabledModelsForRuntime("codex")) == 0 {
			continue
		}
		effAPI, targetURL, ok := domain.ResolveProviderEndpointForRuntime(p, "codex")
		if !ok || targetURL == "" {
			continue
		}
		cfgKey, envVar := domain.CodexProviderConfigKey(p.ID)
		if seen[cfgKey] {
			continue
		}
		seen[cfgKey] = true
		useChatBridge := proxyBase != "" && effAPI == domain.ProviderAPIOpenAICompletions
		useResponsesCompat := proxyBase != "" && domain.CodexProviderNeedsResponsesCompatProxy(p)
		useLocalProxy := useChatBridge || useResponsesCompat
		wireAPI := "chat"
		if effAPI == domain.ProviderAPIOpenAIResponses {
			wireAPI = "responses"
		}
		if useChatBridge {
			targetURL = proxyBase + "/_kephal/codex-chat/" + p.ID
			envVar = "KEPHAL_PROXY_TOKEN"
			wireAPI = "responses"
		} else if useResponsesCompat {
			targetURL = proxyBase + "/_kephal/codex-provider/" + p.ID
			envVar = "KEPHAL_PROXY_TOKEN"
			wireAPI = "responses"
		}
		b.WriteString("\n[model_providers." + formatTOMLKey(cfgKey) + "]\n")
		b.WriteString("name = " + strconv.Quote(firstNonEmpty(p.Name, p.ID)) + "\n")
		b.WriteString("base_url = " + strconv.Quote(targetURL) + "\n")
		b.WriteString("env_key = " + strconv.Quote(envVar) + "\n")
		b.WriteString("wire_api = " + strconv.Quote(wireAPI) + "\n")
		if !useLocalProxy && len(p.Headers) > 0 {
			b.WriteString("\n[model_providers." + formatTOMLKey(cfgKey) + ".http_headers]\n")
			for _, hk := range sortedMapKeys(p.Headers) {
				b.WriteString(formatTOMLKey(hk) + " = " + strconv.Quote(p.Headers[hk]) + "\n")
			}
		}
	}
	return b.String()
}

// codexCustomProviderEnvVars returns `KEPHAL_PROVIDER_<SLUG>_API_KEY` environment
// variables matching the `[model_providers.kephal_<slug>]` blocks emitted into config.toml.
func codexCustomProviderEnvVars(providers []domain.CustomModelProvider, cfgEnv []domain.EnvVar) []domain.EnvVar {
	return codexCustomProviderEnvVarsWithProxy(providers, cfgEnv, "", "")
}

func codexCustomProviderEnvVarsWithProxy(providers []domain.CustomModelProvider, cfgEnv []domain.EnvVar, proxyBaseURL, proxyToken string) []domain.EnvVar {
	proxyBase := strings.TrimRight(strings.TrimSpace(proxyBaseURL), "/")
	envStrings := envVarsToStrings(cfgEnv)
	var out []domain.EnvVar
	seen := make(map[string]bool)
	needProxyToken := false
	for _, raw := range providers {
		if domain.IsUnsupportedProviderAPI(raw.API) {
			continue
		}
		p := raw.Clone()
		if !p.SupportsRuntime("codex") || p.ID == "" {
			continue
		}
		if len(p.EnabledModelsForRuntime("codex")) == 0 {
			continue
		}
		effAPI, effURL, ok := domain.ResolveProviderEndpointForRuntime(p, "codex")
		if !ok || effURL == "" {
			continue
		}
		if proxyBase != "" && (effAPI == domain.ProviderAPIOpenAICompletions || domain.CodexProviderNeedsResponsesCompatProxy(p)) {
			needProxyToken = true
			continue
		}
		_, envVar := domain.CodexProviderConfigKey(p.ID)
		if seen[envVar] {
			continue
		}
		seen[envVar] = true
		key := agent.ResolveAPIKeyRef(p.APIKey, envStrings)
		if domain.NormalizeProviderAPI(p.API) == domain.ProviderAPIMagpie {
			key = domain.ResolveMagpieAuthToken(key, "codex")
		} else if key == "" {
			// Local OpenAI-compatible servers (e.g. Ollama) require a non-empty dummy token for Codex env_key.
			key = "local"
		}
		out = append(out, domain.EnvVar{Key: envVar, Value: key})
	}
	if needProxyToken && strings.TrimSpace(proxyToken) != "" {
		out = append(out, domain.EnvVar{Key: "KEPHAL_PROXY_TOKEN", Value: strings.TrimSpace(proxyToken)})
	}
	return out
}

func envVarsToStrings(vars []domain.EnvVar) []string {
	if len(vars) == 0 {
		return os.Environ()
	}
	out := append([]string(nil), os.Environ()...)
	for _, kv := range vars {
		k := strings.TrimSpace(kv.Key)
		if k != "" {
			out = append(out, k+"="+kv.Value)
		}
	}
	return out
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
	if opts.InteractiveCLI {
		scopeKey = "cli-" + scopeKey
	} else if opts.isSubagent() {
		if opts.isReadOnlySubagent() || opts.ReadOnlyPlan {
			scopeKey += "-sub-ro"
		} else {
			scopeKey += "-sub"
		}
	}
	stagedGemini := filepath.Join(opts.DataDir, "runtime-profiles", "agy", scopeKey)
	configDir := filepath.Join(stagedGemini, "config")
	appDataDir := filepath.Join(stagedGemini, "antigravity-cli")
	stateRoot := filepath.Join(opts.DataDir, "runtime-profiles", "agy", "state")
	if err := os.MkdirAll(configDir, 0o700); err != nil {
		return nil, summary, err
	}
	if err := os.MkdirAll(appDataDir, 0o700); err != nil {
		return nil, summary, err
	}

	// Keep ALL AGY session/runtime state (brain, conversations, annotations, implicit,
	// persistent_terminals, cache, jetski_state.pbtxt) strictly inside Kephal's own
	// directory (<dataDir>/runtime-profiles/agy/state) so standalone `agy` in ~/.gemini
	// is 100% untouched. Reuse ONLY login credentials and read-only CLI runtime assets.
	if err := linkAGYKephalState(opts.DataDir, stateRoot, appDataDir, opts.HomeDir); err != nil {
		return nil, summary, err
	}
	linkAGYLoginAndRuntimeAssets(opts.HomeDir, appDataDir)

	// Write pure config/mcp_config.json and AGY-native config/hooks.json.
	mcpBody, err := marshalJSONMCPConfig(plan.EnabledMCPs, "agy")
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(filepath.Join(configDir, "mcp_config.json"), mcpBody, 0o600); err != nil {
		return nil, summary, err
	}
	agyHooksBody, err := buildAGYHooksJSON(plan.EnabledHooks, opts.KephalExe, opts.DataDir)
	if err != nil {
		return nil, summary, err
	}
	if err := writeFileAtomic(filepath.Join(configDir, "hooks.json"), agyHooksBody, 0o600); err != nil {
		return nil, summary, err
	}

	// Stage enabled global .agents, Kephal-managed, and unpacked plugin skills into config/skills/.
	var stagedSkills []domain.SkillItem
	for _, sk := range plan.EnabledSkills {
		if sk.Origin != domain.OriginProjectAgents || sk.PluginID != "" {
			stagedSkills = append(stagedSkills, sk)
		}
	}
	if err := syncSkillSymlinks(filepath.Join(configDir, "skills"), stagedSkills); err != nil {
		return nil, summary, err
	}

	extraArgs := []string{
		"--gemini-dir", stagedGemini,
		"--include-default-customizations=false",
	}
	if opts.InteractiveCLI {
		// Top-level interactive `agy` accepts `--gemini_dir` (underscore) and rejects
		// ACP-only `--gemini-dir` / `--include-default-customizations`.
		extraArgs = []string{"--gemini_dir", stagedGemini}
	}

	return &agent.RuntimeProfile{
		Hash:         plan.ProfileHash,
		CleanStartup: true,
		ExtraArgs:    extraArgs,
		Env: []domain.EnvVar{
			{Key: "KEPHAL_AGY_BRAIN_DIR", Value: filepath.Join(stateRoot, "brain")},
		},
		WorkDir:       stagedGemini,
		EnabledSkills: toAgentSkillCommands("agy", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

// linkAGYKephalState binds AGY's mutable runtime subdirectories strictly into Kephal's
// shared stateRoot inside dataDir. Any legacy symlinks pointing outside dataDir (such as
// into ~/.gemini/antigravity-cli) are safely unlinked without touching the host directory,
// while any legacy Kephal-local real directories are losslessly migrated into stateRoot.
func linkAGYKephalState(dataDir, stateRoot, appDataDir, homeDir string) error {
	if err := os.MkdirAll(stateRoot, 0o700); err != nil {
		return err
	}
	for _, sub := range []string{"brain", "annotations", "conversations", "implicit", "persistent_terminals", "cache"} {
		dst := filepath.Join(appDataDir, sub)
		target := filepath.Join(stateRoot, sub)
		unlinkIfPointsOutside(dst, dataDir)
		if err := ensureLinkedPersistentDir(target, dst); err != nil {
			return err
		}
	}
	dst := filepath.Join(appDataDir, "jetski_state.pbtxt")
	unlinkIfPointsOutside(dst, dataDir)
	if homeDir != "" {
		return unlinkSharedFile(filepath.Join(homeDir, ".gemini", "antigravity-cli", "jetski_state.pbtxt"), dst)
	}
	return nil
}

// unlinkSharedFile detaches a legacy hard link while preserving ordinary staged files.
func unlinkSharedFile(src, dst string) error {
	if filepath.Clean(src) == filepath.Clean(dst) {
		return nil
	}
	srcInfo, err := os.Stat(src)
	if err != nil || !srcInfo.Mode().IsRegular() {
		return nil
	}
	dstInfo, err := os.Lstat(dst)
	if err != nil || !dstInfo.Mode().IsRegular() || !os.SameFile(srcInfo, dstInfo) {
		return nil
	}
	return os.Remove(dst)
}

// linkAGYLoginAndRuntimeAssets symlinks ONLY the user's standalone login credentials
// (antigravity-oauth-token, installation_id) and read-only CLI runtime assets (bin, builtin)
// from ~/.gemini/antigravity-cli into Kephal's isolated appDataDir.
func linkAGYLoginAndRuntimeAssets(homeDir, appDataDir string) {
	if strings.TrimSpace(homeDir) == "" {
		return
	}
	realAppData := filepath.Join(homeDir, ".gemini", "antigravity-cli")
	if canonicalDirKey(realAppData) == canonicalDirKey(appDataDir) {
		return
	}
	for _, sub := range []string{"antigravity-oauth-token", "installation_id", "bin", "builtin"} {
		src := filepath.Join(realAppData, sub)
		if _, err := os.Lstat(src); err == nil {
			_ = ensureSymlink(src, filepath.Join(appDataDir, sub))
		}
	}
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
			if rt == "pi" {
				entry["exposure"] = "direct"
				if srv.ToolTimeoutSec > 0 {
					ms := int64(srv.ToolTimeoutSec) * 1000
					if ms > 3_600_000 {
						ms = 3_600_000
					}
					entry["timeoutMs"] = ms
				}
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
			if rt == "pi" {
				entry["exposure"] = "direct"
				if srv.ToolTimeoutSec > 0 {
					ms := int64(srv.ToolTimeoutSec) * 1000
					if ms > 3_600_000 {
						ms = 3_600_000
					}
					entry["timeoutMs"] = ms
				}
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

// unlinkIfPointsOutside removes linkPath ONLY when it is a symlink/junction whose
// resolved target lies outside allowedRoot. It never deletes real directories or
// touches anything at the symlink target.
func unlinkIfPointsOutside(linkPath, allowedRoot string) {
	isLink, _, err := isReparseOrSymlink(linkPath)
	if err != nil || !isLink {
		return
	}
	target, rerr := os.Readlink(linkPath)
	if rerr != nil {
		_ = removeStagedEntry(linkPath)
		return
	}
	if !filepath.IsAbs(target) {
		target = filepath.Join(filepath.Dir(linkPath), target)
	}
	rootKey := canonicalDirKey(allowedRoot)
	targetKey := canonicalDirKey(target)
	if rootKey == "" || targetKey == "" {
		_ = removeStagedEntry(linkPath)
		return
	}
	rel, err := filepath.Rel(rootKey, targetKey)
	if err != nil || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		_ = removeStagedEntry(linkPath)
	}
}

func pruneStaleDirs(parentDir, keepName string, maxKeep int, protected ...string) {
	entries, err := os.ReadDir(parentDir)
	if err != nil || len(entries) <= maxKeep {
		return
	}
	keepSet := make(map[string]struct{}, 1+len(protected))
	keepSet[keepName] = struct{}{}
	for _, p := range protected {
		keepSet[p] = struct{}{}
	}
	type dirAge struct {
		name string
		mod  int64
	}
	var dirs []dirAge
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		if _, ok := keepSet[e.Name()]; ok {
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
