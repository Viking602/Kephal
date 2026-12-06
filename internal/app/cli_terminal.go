package app

import (
	"context"
	"crypto/rand"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	goruntime "runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/extensions"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/agy"
	"kephal/internal/runtime/claude"
	"kephal/internal/runtime/codex"
	"kephal/internal/runtime/pi"
	"kephal/internal/sandbox"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

const (
	cliBuiltinPrefix  = "vpty-"
	cliExternalPrefix = "ext-"
	maxCLIBuiltinTabs = 12
)

type persistedCLITab struct {
	BlockID         string    `json:"block_id"`
	Seq             int       `json:"seq"`
	Title           string    `json:"title"`
	AgentKind       string    `json:"agent_kind"`
	Model           string    `json:"model,omitempty"`
	ShellOverride   string    `json:"shell_override,omitempty"`
	Cwd             string    `json:"cwd"`
	TaskFile        string    `json:"task_file,omitempty"`
	ClaudeSessionID string    `json:"claude_session_id,omitempty"`
	CreatedAt       time.Time `json:"created_at"`
}

type persistedCLITabsFile struct {
	NextSeq     int               `json:"next_seq"`
	ActiveID    string            `json:"active_id,omitempty"`
	LastSpawnID string            `json:"last_spawn_id,omitempty"`
	Tabs        []persistedCLITab `json:"tabs,omitempty"`
}

type cliPTYTab struct {
	terminalSession
	meta      tern.AgentTab
	launchCmd []string
	extraEnv  []string
	persist   *persistedCLITab
	createdAt time.Time
}

type cliExternalTab struct {
	meta      tern.AgentTab
	launchCmd []string
	extraEnv  []string
	cfg       domain.CLITerminalConfig
	createdAt time.Time
}

type cliTerminals struct {
	mu           sync.Mutex
	path         string
	nextSeq      int
	starting     int
	closed       bool
	lastSpawnID  string
	activeID     string
	builtin      map[string]*cliPTYTab
	external     map[string]*cliExternalTab
	capValid     bool
	capCustomKey string
	capHosts     []domain.CLITerminalHostOption
	capShells    []domain.CLIShellOption
}

func newCLITerminals(paths ...string) *cliTerminals {
	var statePath string
	if len(paths) > 0 {
		statePath = strings.TrimSpace(paths[0])
	}
	return &cliTerminals{
		path:     statePath,
		builtin:  make(map[string]*cliPTYTab),
		external: make(map[string]*cliExternalTab),
	}
}

func newClaudeSessionUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		now := uint64(time.Now().UnixNano())
		for i := range 8 {
			b[i] = byte(now >> (i * 8))
			b[8+i] = byte((now ^ 0x9e3779b97f4a7c15) >> (i * 8))
		}
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func hasClaudeSessionFlag(args []string) bool {
	for _, a := range args {
		switch {
		case a == "--session-id", a == "--resume", a == "-r", a == "--continue", a == "-c":
			return true
		case strings.HasPrefix(a, "--session-id="), strings.HasPrefix(a, "--resume="):
			return true
		}
	}
	return false
}

func applyCLILaunchModel(spec *tern.AgentLaunchSpec, agentKind, model string) {
	model = strings.TrimSpace(model)
	if spec == nil || model == "" {
		return
	}
	switch strings.ToLower(strings.TrimSpace(agentKind)) {
	case "claude", "codex", "pi", "agy", "dim":
	default:
		return
	}
	out := make([]string, 0, len(spec.ExtraArgs)+2)
	for i := 0; i < len(spec.ExtraArgs); i++ {
		if spec.ExtraArgs[i] == "--model" {
			if i+1 < len(spec.ExtraArgs) {
				i++
			}
			continue
		}
		if strings.HasPrefix(spec.ExtraArgs[i], "--model=") {
			continue
		}
		out = append(out, spec.ExtraArgs[i])
	}
	spec.ExtraArgs = append(out, "--model", model)
}

func resolveClaudeConfigDir(spec *tern.AgentLaunchSpec) string {
	if spec != nil {
		for _, kv := range spec.Env {
			if kv.Key == "CLAUDE_CONFIG_DIR" && strings.TrimSpace(kv.Value) != "" {
				return strings.TrimSpace(kv.Value)
			}
		}
	}
	if env := strings.TrimSpace(os.Getenv("CLAUDE_CONFIG_DIR")); env != "" {
		return env
	}
	if home, err := os.UserHomeDir(); err == nil && strings.TrimSpace(home) != "" {
		return filepath.Join(home, ".claude")
	}
	return ""
}

func hasClaudeSessionTranscript(claudeConfigDir, sessionID string) bool {
	claudeConfigDir = strings.TrimSpace(claudeConfigDir)
	sessionID = strings.TrimSpace(sessionID)
	if claudeConfigDir == "" || sessionID == "" {
		return false
	}
	projectsRoot := filepath.Join(claudeConfigDir, "projects")
	info, err := os.Stat(projectsRoot)
	if err != nil || !info.IsDir() {
		return false
	}
	wantName := sessionID + ".jsonl"
	found := false
	_ = filepath.WalkDir(projectsRoot, func(path string, d fs.DirEntry, werr error) error {
		if werr != nil || found {
			return nil
		}
		if d.IsDir() {
			if rel, rerr := filepath.Rel(projectsRoot, path); rerr == nil && rel != "." {
				if strings.Count(filepath.ToSlash(rel), "/") >= 2 {
					return filepath.SkipDir
				}
			}
			return nil
		}
		if d.Name() == wantName {
			found = true
			return fs.SkipAll
		}
		return nil
	})
	return found
}

func mergeResumeProcessEnv(spec *tern.AgentLaunchSpec, extraEnv []string) []string {
	out := append([]string(nil), extraEnv...)
	if spec == nil {
		return out
	}
	for _, kv := range spec.Env {
		k := strings.TrimSpace(kv.Key)
		if k == "" {
			continue
		}
		out = append(out, k+"="+kv.Value)
	}
	return out
}

func (ct *cliTerminals) saveLocked() {
	if ct == nil || strings.TrimSpace(ct.path) == "" {
		return
	}
	tabs := make([]persistedCLITab, 0, len(ct.builtin))
	for _, tab := range ct.builtin {
		if tab == nil || tab.persist == nil {
			continue
		}
		cp := *tab.persist
		tabs = append(tabs, cp)
	}
	sort.Slice(tabs, func(i, j int) bool { return tabs[i].CreatedAt.Before(tabs[j].CreatedAt) })
	doc := persistedCLITabsFile{
		NextSeq:     ct.nextSeq,
		ActiveID:    ct.activeID,
		LastSpawnID: ct.lastSpawnID,
		Tabs:        tabs,
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		slog.Warn("marshal persisted CLI tabs failed", "error", err)
		return
	}
	raw = append(raw, '\n')
	dir := filepath.Dir(ct.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		slog.Warn("mkdir persisted CLI tabs dir failed", "error", err)
		return
	}
	tmp, err := os.CreateTemp(dir, ".cli-tabs-*.tmp")
	if err != nil {
		slog.Warn("create temp persisted CLI tabs file failed", "error", err)
		return
	}
	tmpPath := tmp.Name()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
		return
	}
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
		return
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return
	}
	if err := os.Rename(tmpPath, ct.path); err != nil {
		_ = os.Remove(tmpPath)
		slog.Warn("rename persisted CLI tabs file failed", "error", err)
	}
}

func isBuiltinCLIBlock(id string) bool  { return strings.HasPrefix(id, cliBuiltinPrefix) }
func isExternalCLIBlock(id string) bool { return strings.HasPrefix(id, cliExternalPrefix) }

func cliCustomPathCacheKey(cfg domain.CLITerminalConfig) string {
	return cfg.TernPath + "\x00" + cfg.CustomHostPath + "\x00" + cfg.CustomShellPath
}

func (a *App) cliCapabilities(force bool) domain.CLITerminalCapabilities {
	cfg := domain.NormalizeCLITerminalConfig(a.runtimeSettings().CLITerminal)
	customKey := cliCustomPathCacheKey(cfg)

	var hosts []domain.CLITerminalHostOption
	var shells []domain.CLIShellOption
	cacheHit := false
	if !force && a.cliTerms != nil {
		a.cliTerms.mu.Lock()
		if a.cliTerms.capValid && a.cliTerms.capCustomKey == customKey {
			hosts = append([]domain.CLITerminalHostOption(nil), a.cliTerms.capHosts...)
			shells = append([]domain.CLIShellOption(nil), a.cliTerms.capShells...)
			cacheHit = true
		}
		a.cliTerms.mu.Unlock()
	}

	if !cacheHit {
		hosts = tern.DetectTerminalHostOptions(cfg)
		shells = tern.DetectShellOptions(cfg)
		if a.cliTerms != nil {
			a.cliTerms.mu.Lock()
			a.cliTerms.capValid = true
			a.cliTerms.capCustomKey = customKey
			a.cliTerms.capHosts = append([]domain.CLITerminalHostOption(nil), hosts...)
			a.cliTerms.capShells = append([]domain.CLIShellOption(nil), shells...)
			a.cliTerms.mu.Unlock()
		}
	}

	// Keep Custom option availability synchronized with the currently selected host/shell without rescanning PATH.
	for i := range hosts {
		if hosts[i].ID == domain.CLITermHostCustom {
			hosts[i].Path = cfg.CustomHostPath
			if cfg.Host == domain.CLITermHostCustom {
				hosts[i].Available = true
			}
		}
	}
	for i := range shells {
		if shells[i].ID == domain.CLIShellCustom {
			shells[i].Path = cfg.CustomShellPath
			if cfg.Shell == domain.CLIShellCustom {
				shells[i].Available = true
			}
		}
	}

	return domain.CLITerminalCapabilities{
		Config:        cfg,
		Hosts:         hosts,
		Shells:        shells,
		LaunchPreview: formatCLICachedPreview(cfg, hosts, shells),
	}
}

func formatCLICachedPreview(cfg domain.CLITerminalConfig, hosts []domain.CLITerminalHostOption, shells []domain.CLIShellOption) string {
	var shellLabel, shellPath string
	if cfg.Shell == domain.CLIShellCustom && strings.TrimSpace(cfg.CustomShellPath) != "" {
		shellPath = strings.TrimSpace(cfg.CustomShellPath)
		shellLabel = shellPath
	} else {
		for _, sh := range shells {
			if sh.ID == cfg.Shell {
				shellLabel = sh.Name
				shellPath = sh.Path
				break
			}
		}
		if shellPath == "" {
			for _, sh := range shells {
				if sh.ID == domain.CLIShellAuto {
					if shellLabel == "" {
						shellLabel = sh.Name
					}
					shellPath = sh.Path
					break
				}
			}
		}
	}
	if shellPath == "" {
		return tern.BuildLaunchPreview(cfg)
	}
	switch cfg.Host {
	case domain.CLITermHostBuiltin:
		return fmt.Sprintf("[Built-in terminal] %s (%s)", shellLabel, shellPath)
	case domain.CLITermHostWT:
		return fmt.Sprintf("wt.exe -w 0 new-tab -d <cwd> -- %s", shellPath)
	case domain.CLITermHostWezTerm:
		return fmt.Sprintf("wezterm start --cwd <cwd> -- %s", shellPath)
	case domain.CLITermHostAlacritty:
		return fmt.Sprintf("alacritty --working-directory <cwd> -e %s", shellPath)
	case domain.CLITermHostKitty:
		return fmt.Sprintf("kitty --directory <cwd> %s", shellPath)
	case domain.CLITermHostGhostty:
		return fmt.Sprintf("ghostty --working-directory=<cwd> -e %s", shellPath)
	case domain.CLITermHostITerm2:
		return fmt.Sprintf("iTerm2 → cd <cwd> && %s", shellLabel)
	case domain.CLITermHostAppleTerm:
		return fmt.Sprintf("Terminal.app → cd <cwd> && %s", shellLabel)
	case domain.CLITermHostPowerShell:
		return fmt.Sprintf("start <title> /D <cwd> %s", shellPath)
	case domain.CLITermHostCustom:
		exe := cfg.CustomHostPath
		if exe == "" {
			exe = "<custom-terminal>"
		}
		if cfg.CustomHostArgs != "" {
			return fmt.Sprintf("%s %s", exe, cfg.CustomHostArgs)
		}
		return fmt.Sprintf("%s %s", exe, shellPath)
	default:
		return tern.BuildLaunchPreview(cfg)
	}
}

// buildCLIAgentLaunchSpec materializes a strictly zero-intrusive interactive CLI profile
// for Kephal-managed Agent CLI tabs (`claude`, `codex`, `agy`). All mutable runtime state,
// configs, hooks, skills, and MCP files stay inside `<dataDir>/runtime-profiles/`, reusing
// ONLY existing host login credentials. Plain `"shell"` tabs return (nil, nil).
func (a *App) buildCLIAgentLaunchSpec(agentKind, cwd string) (*tern.AgentLaunchSpec, []string) {
	kind := strings.ToLower(strings.TrimSpace(agentKind))
	switch kind {
	case "claude", "codex", "agy", "pi", "dim":
	default:
		return nil, nil
	}

	rtSettings := a.runtimeSettings()
	rtCfg := rtSettings.ConfigFor(kind)
	extSettings := a.extensionSettings()

	spec := &tern.AgentLaunchSpec{
		UnsetEnv: []string{"CLAUDECODE", "CODEX_THREAD_ID", agent.ToolTokenEnv, agent.ThreadIDEnv},
	}

	exe := strings.TrimSpace(rtCfg.Executable)
	if exe == "" && kind == "dim" {
		exe, _ = platform.FindExecutable("dima")
	}
	if exe == "" && goruntime.GOOS != "windows" {
		lookup := kind
		if kind == "dim" {
			lookup = "dimcode"
		}
		if resolved, err := platform.ResolveExecutable(lookup); err == nil && len(resolved.PrefixArgs) == 0 && strings.TrimSpace(resolved.Path) != "" {
			exe = resolved.Path
		}
	}
	spec.Executable = exe

	var profileEnv []domain.EnvVar
	if strings.TrimSpace(a.dataDir) != "" {
		var codexModels []domain.ModelInfo
		if kind == "pi" {
			codexModels = a.cachedNativeCodexModels()
		}
		proxyBase, proxyToken := a.proxyForRuntime(kind, rtSettings)
		profile, _, err := extensions.Materialize(extensions.MaterializeOptions{
			DataDir:            a.dataDir,
			Worktree:           cwd,
			ProjectPath:        cwd,
			Runtime:            kind,
			Settings:           extSettings,
			InteractiveCLI:     true,
			EnableWorkspaceMCP: false,
			ComputerUseEnabled: false,
			EnableDesktopGuard: false,
			CodexExe:           rtSettings.ConfigFor("codex").Executable,
			ConfigEnv:          rtCfg.Env,
			ModelProviders:     rtSettings.ModelProviders,
			BridgeCodexToPi:    rtSettings.BridgeCodexToPi,
			CodexModels:        codexModels,
			ProxyBaseURL:       proxyBase,
			ProxyToken:         proxyToken,
		})
		if err != nil {
			slog.Warn("materialize interactive CLI isolation profile failed", "runtime", kind, "error", err)
		} else if profile != nil {
			profileEnv = profile.Env
			spec.ExtraArgs = append(spec.ExtraArgs, profile.ExtraArgs...)
			if kind == "pi" && pi.IsRustPiPath(spec.Executable) {
				spec.ExtraArgs = pi.AdaptArgsForRustPi(spec.ExtraArgs)
			}
			spec.Env = append(spec.Env, profile.Env...)
		}
		if kind == "agy" {
			agy.RegisterIsolatedBrainRoot(filepath.Join(a.dataDir, "runtime-profiles", "agy", "state", "brain"))
		}
	}

	switch kind {
	case "agy":
		spec.Env = append(spec.Env,
			domain.EnvVar{Key: "AGY_CLI_DISABLE_AUTO_UPDATE", Value: "true"},
			domain.EnvVar{Key: "DISABLE_AUTOUPDATER", Value: "1"},
		)
	case "claude":
		spec.Env = append(spec.Env, domain.EnvVar{Key: "DISABLE_AUTOUPDATER", Value: "1"})
		if m := strings.TrimSpace(rtCfg.Model); m != "" {
			bound := ""
			if len(rtSettings.ModelProviders) > 0 {
				eff, extraEnv, stripEnv, b := (claude.Codec{}).ResolveCustomModelExecution(
					domain.Thread{Runtime: "claude", Model: m},
					rtCfg,
					rtSettings.ModelProviders,
				)
				bound = b
				if bound != "" {
					spec.UnsetEnv = append(spec.UnsetEnv, stripEnv...)
					spec.Env = append(spec.Env, extraEnv...)
					if strings.TrimSpace(eff.Model) != "" {
						spec.ExtraArgs = append(spec.ExtraArgs, "--model", eff.Model)
					}
				}
			}
			if bound == "" {
				spec.ExtraArgs = append(spec.ExtraArgs, "--model", m)
			}
		}
	case "pi":
		spec.Env = append(spec.Env, domain.EnvVar{Key: "PI_SKIP_VERSION_CHECK", Value: "1"})
	}

	// Same permission mode → flag mapping as the chat adapters (runtime default is
	// full-access, so dangerous-permission skipping is on unless the user opts out),
	// then the runtime's extra_args, parsed like the chat path.
	mode := domain.EffectiveMode("", rtCfg.Mode)
	switch kind {
	case "claude":
		spec.ExtraArgs = append(spec.ExtraArgs, claude.PermissionArgs(mode)...)
	case "codex":
		spec.ExtraArgs = append(spec.ExtraArgs, codex.PermissionConfigArgs(mode)...)
	case "agy":
		spec.ExtraArgs = append(spec.ExtraArgs, agy.PermissionArgs(mode)...)
	case "pi":
		spec.Env = append(spec.Env, domain.EnvVar{Key: "KEPHAL_PI_PERMISSION_MODE", Value: string(mode)})
	}
	if extra, err := agent.SplitArgs(rtCfg.ExtraArgs); err != nil {
		slog.Warn("parse runtime extra_args for CLI tab failed", "runtime", kind, "error", err)
	} else {
		spec.ExtraArgs = append(spec.ExtraArgs, extra...)
	}

	// Keep user-configured per-runtime env vars (which may contain API keys or proxies)
	// in process-level Env rather than shell command arguments.
	var processEnv []string
	for _, kv := range rtCfg.Env {
		k := strings.TrimSpace(kv.Key)
		if k == "" {
			continue
		}
		processEnv = append(processEnv, k+"="+kv.Value)
	}
	a.applySandboxToCLISpec(spec, kind, cwd, profileEnv, processEnv)
	return spec, processEnv
}

// cliSandboxLabel reports the sandbox backend an agent tab in cwd runs under.
func (a *App) cliSandboxLabel(kind, cwd string) string {
	k := strings.ToLower(strings.TrimSpace(kind))
	if k == "" || k == "shell" {
		return ""
	}
	d := a.resolveSandbox(sandboxLaunch{Purpose: "cli", Runtime: k, Cwd: cwd, Interactive: true})
	if d.Policy == nil || d.Policy.Err != "" {
		return ""
	}
	return d.Backend
}

// sandboxOfLaunch returns the sandbox backend a CLI launch spec runs under.
func sandboxOfLaunch(spec *tern.AgentLaunchSpec) string {
	if spec == nil || len(spec.Wrapper) == 0 {
		return ""
	}
	for _, kv := range spec.Env {
		if kv.Key == "KEPHAL_SANDBOX" {
			return kv.Value
		}
	}
	return ""
}

// applySandboxToCLISpec jails the interactive agent CLI (not the user's shell)
// by prefixing its invocation with the sandbox wrapper argv.
func (a *App) applySandboxToCLISpec(spec *tern.AgentLaunchSpec, kind, cwd string, profileEnv []domain.EnvVar, processEnv []string) {
	if spec == nil {
		return
	}
	d := a.resolveSandbox(sandboxLaunch{
		Purpose:     "cli",
		Runtime:     kind,
		Cwd:         cwd,
		Executable:  firstNonEmptyStr(spec.Executable, defaultRuntimeBinary(kind)),
		ProfileEnv:  profileEnv,
		Interactive: true,
	})
	if d.Policy == nil {
		return
	}
	env := append(os.Environ(), processEnv...)
	for _, kv := range spec.Env {
		env = append(env, kv.Key+"="+kv.Value)
	}
	overrides := d.Policy.EnvOverrides(env)
	for _, kv := range overrides {
		env = append(env, kv.Key+"="+kv.Value)
	}
	prefix, err := d.Policy.Prefix(sandbox.EnvNames(env))
	if err != nil {
		// Fail closed and visibly inside the tab instead of running unsandboxed.
		msg := strings.ReplaceAll(err.Error(), "'", "")
		spec.Wrapper = []string{"/bin/sh", "-c", "printf '%s\\n' '" + msg + "' >&2; exit 126", "kephal-sandbox"}
		return
	}
	spec.Env = append(spec.Env, overrides...)
	spec.Wrapper = prefix
}

func (a *App) spawnCLITab(ctx context.Context, p tern.SpawnParams) (tern.AgentTab, error) {
	cfg := domain.NormalizeCLITerminalConfig(a.runtimeSettings().CLITerminal)
	if strings.TrimSpace(p.HostOverride) != "" {
		cfg.Host = p.HostOverride
	}
	if strings.TrimSpace(p.ShellOverride) != "" {
		cfg.Shell = p.ShellOverride
	}
	cfg = domain.NormalizeCLITerminalConfig(cfg)

	cwd := strings.TrimSpace(p.Cwd)
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	p.Cwd = cwd
	if strings.TrimSpace(p.AgentKind) == "" {
		p.AgentKind = "shell"
	}

	extraProcessEnv := append([]string(nil), p.ExtraEnv...)
	if len(p.Command) == 0 && p.Launch == nil {
		var launchEnv []string
		p.Launch, launchEnv = a.buildCLIAgentLaunchSpec(p.AgentKind, p.Cwd)
		applyCLILaunchModel(p.Launch, p.AgentKind, p.Model)
		extraProcessEnv = append(extraProcessEnv, launchEnv...)
	}

	switch cfg.Host {
	case domain.CLITermHostTern:
		if a.tern == nil {
			return tern.AgentTab{}, fmt.Errorf("%w: tern manager unavailable", domain.ErrInvalid)
		}
		p.ExtraEnv = extraProcessEnv
		tab, err := a.tern.SpawnAgentTab(ctx, p)
		tab.Sandbox = sandboxOfLaunch(p.Launch)
		if err == nil && a.cliTerms != nil {
			a.cliTerms.mu.Lock()
			a.cliTerms.lastSpawnID = tab.BlockID
			a.cliTerms.activeID = tab.BlockID
			a.cliTerms.mu.Unlock()
		}
		return tab, err
	case domain.CLITermHostBuiltin:
		return a.spawnBuiltinCLITab(ctx, p, cfg, extraProcessEnv)
	default:
		return a.spawnExternalCLITab(p, cfg, extraProcessEnv)
	}
}

func (a *App) spawnBuiltinCLITab(ctx context.Context, p tern.SpawnParams, cfg domain.CLITerminalConfig, extraEnv []string) (tern.AgentTab, error) {
	ct := a.cliTerms
	if ct == nil {
		return tern.AgentTab{}, fmt.Errorf("%w: CLI terminal manager unavailable", domain.ErrInvalid)
	}
	ct.mu.Lock()
	if ct.closed {
		ct.mu.Unlock()
		return tern.AgentTab{}, domain.ErrConflict
	}
	if len(ct.builtin)+ct.starting >= maxCLIBuiltinTabs {
		ct.mu.Unlock()
		return tern.AgentTab{}, fmt.Errorf("%w: too many open CLI tabs (max %d); close one first", domain.ErrConflict, maxCLIBuiltinTabs)
	}
	ct.nextSeq++
	ct.starting++
	seq := ct.nextSeq
	blockID := fmt.Sprintf("%s%d", cliBuiltinPrefix, seq)
	ct.mu.Unlock()

	agentKind := strings.ToLower(strings.TrimSpace(p.AgentKind))
	var claudeSessionID string
	var persistMeta *persistedCLITab
	cmd := p.Command
	if len(cmd) == 0 {
		if agentKind == "claude" && p.Launch != nil && !hasClaudeSessionFlag(p.Launch.ExtraArgs) {
			claudeSessionID = newClaudeSessionUUID()
			p.Launch.ExtraArgs = append(p.Launch.ExtraArgs, "--session-id", claudeSessionID)
		}
		cmd = tern.BuildAgentCommandWithSpec(p.AgentKind, p.TaskFile, p.InitialPrompt, cfg, p.Launch)
	}
	sh := tern.ResolveShell(cfg)
	sessionKey := "cli:" + blockID
	resumeEnabled := cfg.ProgramResumeEnabled()
	var onResume func(int, *terminal.ResumeRecord)
	if resumeEnabled && a.termResume != nil {
		storeRef := a.termResume
		onResume = func(paneID int, rec *terminal.ResumeRecord) {
			_ = storeRef.Save(fmt.Sprintf("%s:%d", sessionKey, paneID), rec)
		}
	}
	term, err := terminal.Start(
		terminal.Options{
			Command:        cmd,
			Dir:            p.Cwd,
			Env:            extraEnv,
			Colors:         p.Colors,
			SessionID:      sessionKey,
			DisableOSC7577: !resumeEnabled,
			OnResumeChange: onResume,
		},
		terminal.Options{
			Command:        tern.BuildPlainShellCommand(cfg),
			Dir:            p.Cwd,
			Colors:         p.Colors,
			SessionID:      sessionKey,
			DisableOSC7577: !resumeEnabled,
			OnResumeChange: onResume,
		},
	)
	if err != nil {
		ct.mu.Lock()
		ct.starting--
		ct.mu.Unlock()
		return tern.AgentTab{}, fmt.Errorf("start built-in CLI terminal (%s): %w", sh.Label, err)
	}

	title := strings.TrimSpace(p.Name)
	if title == "" {
		title = fmt.Sprintf("%s #%d", strings.ToUpper(p.AgentKind), seq)
	}
	now := time.Now()
	if len(p.Command) == 0 {
		persistMeta = &persistedCLITab{
			BlockID:         blockID,
			Seq:             seq,
			Title:           title,
			AgentKind:       agentKind,
			Model:           strings.TrimSpace(p.Model),
			ShellOverride:   strings.TrimSpace(p.ShellOverride),
			Cwd:             p.Cwd,
			TaskFile:        strings.TrimSpace(p.TaskFile),
			ClaudeSessionID: claudeSessionID,
			CreatedAt:       now,
		}
	}
	meta := tern.AgentTab{
		SessionName: "kephal-builtin",
		TabNumber:   seq,
		TabName:     title,
		BlockID:     blockID,
		Title:       title,
		AgentKind:   agentKind,
		HostKind:    domain.CLITermHostBuiltin,
		HostID:      domain.CLITermHostBuiltin,
		HostLabel:   tern.HostDisplayLabel(domain.CLITermHostBuiltin, false),
		ShellLabel:  sh.Label,
		Sandbox:     sandboxOfLaunch(p.Launch),
		Cwd:         p.Cwd,
		Program:     sh.Label,
		Command:     strings.Join(cmd, " "),
		Live:        true,
		Shown:       true,
		Focused:     true,
	}

	ct.mu.Lock()
	ct.starting--
	if ct.closed || ctx.Err() != nil {
		ct.mu.Unlock()
		_ = term.Close()
		if err := ctx.Err(); err != nil {
			return tern.AgentTab{}, err
		}
		return tern.AgentTab{}, domain.ErrConflict
	}
	ct.builtin[blockID] = &cliPTYTab{
		terminalSession: terminalSession{term: term},
		meta:            meta,
		launchCmd:       cmd,
		extraEnv:        extraEnv,
		persist:         persistMeta,
		createdAt:       now,
	}
	ct.lastSpawnID = blockID
	ct.activeID = blockID
	ct.saveLocked()
	ct.mu.Unlock()
	return meta, nil
}

func (a *App) buildRestoredCLITabCommand(saved persistedCLITab, cfg domain.CLITerminalConfig) (cmd []string, launchDir string, extraEnv []string, sh tern.ResolvedShell) {
	tabCfg := domain.NormalizeCLITerminalConfig(cfg)
	if strings.TrimSpace(saved.ShellOverride) != "" {
		tabCfg.Shell = saved.ShellOverride
		tabCfg = domain.NormalizeCLITerminalConfig(tabCfg)
	}
	sh = tern.ResolveShell(tabCfg)
	plainShell := tern.BuildPlainShellCommand(tabCfg)

	launchDir = strings.TrimSpace(saved.Cwd)
	if launchDir == "" {
		launchDir, _ = os.Getwd()
	} else if info, err := os.Stat(launchDir); err != nil || !info.IsDir() {
		if home, herr := os.UserHomeDir(); herr == nil && strings.TrimSpace(home) != "" {
			launchDir = home
		} else {
			launchDir, _ = os.Getwd()
		}
	}

	launchSpec, launchEnv := a.buildCLIAgentLaunchSpec(saved.AgentKind, launchDir)
	applyCLILaunchModel(launchSpec, saved.AgentKind, saved.Model)
	extraEnv = launchEnv

	sessionKey := "cli:" + saved.BlockID
	// OSC 7577 resume replays the program's own command line, which would bypass
	// the sandbox wrapper; sandboxed agents resume through their launch command.
	if tabCfg.ProgramResumeEnabled() && a.termResume != nil && sandboxOfLaunch(launchSpec) == "" {
		if oscRec, ok := a.termResume.Load(sessionKey + ":1"); ok {
			_ = a.termResume.Delete(sessionKey + ":1")
			if oscRec.Cwd != "" {
				if info, serr := os.Stat(oscRec.Cwd); serr == nil && info.IsDir() {
					launchDir = oscRec.Cwd
				}
			}
			cmd = terminal.BuildResumeShellCommand(plainShell, oscRec)
			extraEnv = mergeResumeProcessEnv(launchSpec, launchEnv)
			return cmd, launchDir, extraEnv, sh
		}
	}

	if strings.EqualFold(saved.AgentKind, "claude") && strings.TrimSpace(saved.ClaudeSessionID) != "" && launchSpec != nil && !hasClaudeSessionFlag(launchSpec.ExtraArgs) {
		claudeDir := resolveClaudeConfigDir(launchSpec)
		if hasClaudeSessionTranscript(claudeDir, saved.ClaudeSessionID) {
			launchSpec.ExtraArgs = append(launchSpec.ExtraArgs, "--resume", saved.ClaudeSessionID)
		} else {
			launchSpec.ExtraArgs = append(launchSpec.ExtraArgs, "--session-id", saved.ClaudeSessionID)
		}
	}

	cmd = tern.BuildAgentCommandWithSpec(saved.AgentKind, saved.TaskFile, "", tabCfg, launchSpec)
	return cmd, launchDir, extraEnv, sh
}

func (a *App) restoreCLITerminals(ctx context.Context) {
	if a == nil || a.cliTerms == nil || strings.TrimSpace(a.cliTerms.path) == "" {
		return
	}
	raw, err := os.ReadFile(a.cliTerms.path)
	if err != nil {
		return
	}
	var doc persistedCLITabsFile
	if err := json.Unmarshal(raw, &doc); err != nil {
		slog.Warn("decode persisted CLI tabs failed", "path", a.cliTerms.path, "error", err)
		return
	}

	ct := a.cliTerms
	ct.mu.Lock()
	if doc.NextSeq > ct.nextSeq {
		ct.nextSeq = doc.NextSeq
	}
	for _, st := range doc.Tabs {
		if st.Seq > ct.nextSeq {
			ct.nextSeq = st.Seq
		}
	}
	ct.mu.Unlock()

	cfg := domain.NormalizeCLITerminalConfig(a.runtimeSettings().CLITerminal)
	if !cfg.ProgramResumeEnabled() || len(doc.Tabs) == 0 {
		return
	}

	restoredCount := 0
	for _, saved := range doc.Tabs {
		if ctx.Err() != nil || restoredCount >= maxCLIBuiltinTabs {
			break
		}
		blockID := strings.TrimSpace(saved.BlockID)
		if !isBuiltinCLIBlock(blockID) {
			continue
		}
		if saved.AgentKind == "" {
			saved.AgentKind = "shell"
		}
		cmd, launchDir, extraEnv, sh := a.buildRestoredCLITabCommand(saved, cfg)
		tabCfg := cfg
		if strings.TrimSpace(saved.ShellOverride) != "" {
			tabCfg.Shell = saved.ShellOverride
			tabCfg = domain.NormalizeCLITerminalConfig(tabCfg)
		}
		sessionKey := "cli:" + blockID
		var onResume func(int, *terminal.ResumeRecord)
		if a.termResume != nil {
			storeRef := a.termResume
			onResume = func(paneID int, rec *terminal.ResumeRecord) {
				_ = storeRef.Save(fmt.Sprintf("%s:%d", sessionKey, paneID), rec)
			}
		}
		term, serr := terminal.Start(
			terminal.Options{
				Command:        cmd,
				Dir:            launchDir,
				Env:            extraEnv,
				SessionID:      sessionKey,
				DisableOSC7577: false,
				OnResumeChange: onResume,
			},
			terminal.Options{
				Command:        tern.BuildPlainShellCommand(tabCfg),
				Dir:            launchDir,
				SessionID:      sessionKey,
				DisableOSC7577: false,
				OnResumeChange: onResume,
			},
		)
		if serr != nil {
			slog.Warn("restore built-in CLI terminal failed", "block_id", blockID, "agent", saved.AgentKind, "error", serr)
			continue
		}

		title := strings.TrimSpace(saved.Title)
		if title == "" {
			title = fmt.Sprintf("%s #%d", strings.ToUpper(saved.AgentKind), saved.Seq)
		}
		createdAt := saved.CreatedAt
		if createdAt.IsZero() {
			createdAt = time.Now()
		}
		persistCopy := saved
		persistCopy.Cwd = launchDir
		persistCopy.CreatedAt = createdAt
		meta := tern.AgentTab{
			SessionName: "kephal-builtin",
			TabNumber:   saved.Seq,
			TabName:     title,
			BlockID:     blockID,
			Title:       title,
			AgentKind:   strings.ToLower(strings.TrimSpace(saved.AgentKind)),
			HostKind:    domain.CLITermHostBuiltin,
			HostID:      domain.CLITermHostBuiltin,
			HostLabel:   tern.HostDisplayLabel(domain.CLITermHostBuiltin, false),
			ShellLabel:  sh.Label,
			Sandbox:     a.cliSandboxLabel(saved.AgentKind, launchDir),
			Cwd:         launchDir,
			Program:     sh.Label,
			Command:     strings.Join(cmd, " "),
			Live:        true,
			Shown:       blockID == doc.ActiveID,
			Focused:     blockID == doc.ActiveID,
		}

		ct.mu.Lock()
		if ct.closed || ctx.Err() != nil {
			ct.mu.Unlock()
			_ = term.Close()
			return
		}
		ct.builtin[blockID] = &cliPTYTab{
			terminalSession: terminalSession{term: term},
			meta:            meta,
			launchCmd:       cmd,
			extraEnv:        extraEnv,
			persist:         &persistCopy,
			createdAt:       createdAt,
		}
		ct.mu.Unlock()
		restoredCount++
	}

	ct.mu.Lock()
	if doc.ActiveID != "" {
		if _, ok := ct.builtin[doc.ActiveID]; ok {
			ct.activeID = doc.ActiveID
		}
	}
	if ct.activeID == "" {
		for id := range ct.builtin {
			ct.activeID = id
			break
		}
	}
	if doc.LastSpawnID != "" {
		if _, ok := ct.builtin[doc.LastSpawnID]; ok {
			ct.lastSpawnID = doc.LastSpawnID
		}
	}
	ct.mu.Unlock()
}

func (a *App) reopenBuiltinCLITab(ctx context.Context, blockID string, colors terminal.DefaultColors) (tern.AgentTab, error) {
	ct := a.cliTerms
	if ct == nil {
		return tern.AgentTab{}, fmt.Errorf("%w: CLI terminal manager unavailable", domain.ErrInvalid)
	}
	ct.mu.Lock()
	oldTab, ok := ct.builtin[blockID]
	if !ok || oldTab == nil {
		ct.mu.Unlock()
		return tern.AgentTab{}, domain.ErrNotFound
	}
	oldMeta := oldTab.meta
	oldCmd := append([]string(nil), oldTab.launchCmd...)
	oldEnv := append([]string(nil), oldTab.extraEnv...)
	oldCreated := oldTab.createdAt
	var saved persistedCLITab
	hasPersist := oldTab.persist != nil
	if hasPersist {
		saved = *oldTab.persist
	}
	ct.mu.Unlock()

	cfg := domain.NormalizeCLITerminalConfig(a.runtimeSettings().CLITerminal)
	resumeEnabled := cfg.ProgramResumeEnabled()
	var cmd []string
	var launchDir string
	var extraEnv []string
	var sh tern.ResolvedShell
	if hasPersist {
		cmd, launchDir, extraEnv, sh = a.buildRestoredCLITabCommand(saved, cfg)
	} else {
		cmd = oldCmd
		launchDir = oldMeta.Cwd
		extraEnv = oldEnv
		sh = tern.ResolveShell(cfg)
	}
	tabCfg := cfg
	if hasPersist && strings.TrimSpace(saved.ShellOverride) != "" {
		tabCfg.Shell = saved.ShellOverride
		tabCfg = domain.NormalizeCLITerminalConfig(tabCfg)
	}

	sessionKey := "cli:" + blockID
	var onResume func(int, *terminal.ResumeRecord)
	if resumeEnabled && a.termResume != nil {
		storeRef := a.termResume
		onResume = func(paneID int, rec *terminal.ResumeRecord) {
			_ = storeRef.Save(fmt.Sprintf("%s:%d", sessionKey, paneID), rec)
		}
	}
	term, err := terminal.Start(
		terminal.Options{
			Command:        cmd,
			Dir:            launchDir,
			Env:            extraEnv,
			Colors:         colors,
			SessionID:      sessionKey,
			DisableOSC7577: !resumeEnabled,
			OnResumeChange: onResume,
		},
		terminal.Options{
			Command:        tern.BuildPlainShellCommand(tabCfg),
			Dir:            launchDir,
			Colors:         colors,
			SessionID:      sessionKey,
			DisableOSC7577: !resumeEnabled,
			OnResumeChange: onResume,
		},
	)
	if err != nil {
		return tern.AgentTab{}, fmt.Errorf("reopen built-in CLI terminal (%s): %w", sh.Label, err)
	}

	meta := oldMeta
	meta.Cwd = launchDir
	meta.ShellLabel = sh.Label
	meta.Program = sh.Label
	meta.Command = strings.Join(cmd, " ")
	meta.Live = true
	meta.Exited = nil
	meta.Shown = true
	meta.Focused = true

	var persistPtr *persistedCLITab
	if hasPersist {
		cp := saved
		cp.Cwd = launchDir
		persistPtr = &cp
	}

	ct.mu.Lock()
	if ct.closed || ctx.Err() != nil {
		ct.mu.Unlock()
		_ = term.Close()
		if err := ctx.Err(); err != nil {
			return tern.AgentTab{}, err
		}
		return tern.AgentTab{}, domain.ErrConflict
	}
	prev := ct.builtin[blockID]
	ct.builtin[blockID] = &cliPTYTab{
		terminalSession: terminalSession{term: term},
		meta:            meta,
		launchCmd:       cmd,
		extraEnv:        extraEnv,
		persist:         persistPtr,
		createdAt:       oldCreated,
	}
	ct.activeID = blockID
	ct.saveLocked()
	ct.mu.Unlock()

	if prev != nil {
		_ = prev.close()
	}
	return meta, nil
}

func (a *App) spawnExternalCLITab(p tern.SpawnParams, cfg domain.CLITerminalConfig, extraEnv []string) (tern.AgentTab, error) {
	ct := a.cliTerms
	if ct == nil {
		return tern.AgentTab{}, fmt.Errorf("%w: CLI terminal manager unavailable", domain.ErrInvalid)
	}
	cmd := p.Command
	if len(cmd) == 0 {
		cmd = tern.BuildAgentCommandWithSpec(p.AgentKind, p.TaskFile, p.InitialPrompt, cfg, p.Launch)
	}
	ct.mu.Lock()
	ct.nextSeq++
	seq := ct.nextSeq
	ct.mu.Unlock()

	title := strings.TrimSpace(p.Name)
	if title == "" {
		title = fmt.Sprintf("%s #%d", strings.ToUpper(p.AgentKind), seq)
	}
	res, err := tern.LaunchExternalTerminalWithEnv(cfg, title, p.Cwd, cmd, extraEnv)
	if err != nil {
		return tern.AgentTab{}, err
	}
	blockID := fmt.Sprintf("%s%d", cliExternalPrefix, seq)
	meta := tern.AgentTab{
		SessionName: "kephal-external",
		TabNumber:   seq,
		TabName:     title,
		BlockID:     blockID,
		Title:       title,
		AgentKind:   strings.ToLower(strings.TrimSpace(p.AgentKind)),
		HostKind:    "external",
		HostID:      res.HostID,
		HostLabel:   res.HostLabel,
		ShellLabel:  res.ShellLabel,
		Sandbox:     sandboxOfLaunch(p.Launch),
		PID:         res.PID,
		Cwd:         p.Cwd,
		Program:     res.HostLabel,
		Command:     res.CommandLine,
		Live:        true,
		Shown:       true,
		Focused:     true,
	}

	ct.mu.Lock()
	ct.external[blockID] = &cliExternalTab{
		meta:      meta,
		launchCmd: cmd,
		extraEnv:  extraEnv,
		cfg:       cfg,
		createdAt: time.Now(),
	}
	ct.lastSpawnID = blockID
	ct.activeID = blockID
	ct.mu.Unlock()
	return meta, nil
}

func (a *App) relaunchCLITabInExternal(blockID, hostOverride string) (tern.AgentTab, error) {
	ct := a.cliTerms
	if ct == nil {
		return tern.AgentTab{}, domain.ErrInvalid
	}
	cfg := domain.NormalizeCLITerminalConfig(a.runtimeSettings().CLITerminal)
	if strings.TrimSpace(hostOverride) != "" {
		cfg.Host = hostOverride
		cfg = domain.NormalizeCLITerminalConfig(cfg)
	}

	ct.mu.Lock()
	if ext, ok := ct.external[blockID]; ok {
		useCfg := ext.cfg
		if strings.TrimSpace(hostOverride) != "" {
			useCfg.Host = cfg.Host
			useCfg = domain.NormalizeCLITerminalConfig(useCfg)
		}
		meta := ext.meta
		cmd := append([]string(nil), ext.launchCmd...)
		extraEnv := append([]string(nil), ext.extraEnv...)
		ct.mu.Unlock()
		res, err := tern.LaunchExternalTerminalWithEnv(useCfg, meta.Title, meta.Cwd, cmd, extraEnv)
		if err != nil {
			return tern.AgentTab{}, err
		}
		ct.mu.Lock()
		if cur, still := ct.external[blockID]; still {
			cur.meta.PID = res.PID
			cur.meta.Command = res.CommandLine
			cur.meta.HostID = res.HostID
			cur.meta.HostLabel = res.HostLabel
			cur.meta.Live = true
			meta = cur.meta
		}
		ct.mu.Unlock()
		return meta, nil
	}
	if pty, ok := ct.builtin[blockID]; ok {
		meta := pty.meta
		cmd := append([]string(nil), pty.launchCmd...)
		extraEnv := append([]string(nil), pty.extraEnv...)
		ct.mu.Unlock()
		if cfg.Host == domain.CLITermHostBuiltin || cfg.Host == domain.CLITermHostTern {
			// Pick first available external host on this OS when user triggers "Open in External Terminal" from built-in tab.
			for _, h := range tern.DetectTerminalHostOptions(cfg) {
				if h.Kind == "external" && h.Available && h.ID != domain.CLITermHostCustom {
					cfg.Host = h.ID
					break
				}
			}
		}
		res, err := tern.LaunchExternalTerminalWithEnv(cfg, meta.Title, meta.Cwd, cmd, extraEnv)
		if err != nil {
			return tern.AgentTab{}, err
		}
		meta.PID = res.PID
		meta.HostLabel = res.HostLabel
		return meta, nil
	}
	ct.mu.Unlock()
	return tern.AgentTab{}, domain.ErrNotFound
}

func (a *App) cliStatus(ctx context.Context) (tern.Status, error) {
	caps := a.cliCapabilities(false)
	cfg := caps.Config

	var st tern.Status
	if a.tern != nil {
		// Strictly honor the configured CLI terminal host: only query & expose persistent
		// Tern daemon blocks when the user actually selected Tern as their managed host.
		if cfg.Host == domain.CLITermHostTern {
			if tst, err := a.tern.Status(ctx); err == nil {
				st = tst
			}
		} else {
			_ = a.tern.EnsurePortal()
			st = tern.Status{
				Available: true,
				PortalURL: a.tern.PortalBlockURL(""),
				DAGURL:    a.tern.DAGURL(),
				Workflows: a.tern.ListSavedWorkflows(),
			}
		}
	}

	if cfg.Host != domain.CLITermHostTern {
		// Built-in terminal & External hosts are available even when Tern isn't installed.
		st.Available = true
		if cfg.Host == domain.CLITermHostBuiltin {
			st.Diagnostic = ""
		}
	}
	st.Capabilities = &caps

	if a.cliTerms != nil {
		localTabs, lastID := a.cliTerms.snapshotTabs()
		if len(localTabs) > 0 {
			merged := make([]tern.AgentTab, 0, len(localTabs)+len(st.Tabs))
			merged = append(merged, localTabs...)
			merged = append(merged, st.Tabs...)
			st.Tabs = merged
		}
		if lastID != "" {
			st.LastSpawnedBlockID = lastID
		}
	}
	return st, nil
}

func (ct *cliTerminals) snapshotTabs() ([]tern.AgentTab, string) {
	ct.mu.Lock()
	defer ct.mu.Unlock()
	type ordered struct {
		tab tern.AgentTab
		at  time.Time
	}
	all := make([]ordered, 0, len(ct.builtin)+len(ct.external))
	for id, s := range ct.builtin {
		m := s.meta
		m.Shown = id == ct.activeID
		m.Focused = id == ct.activeID
		size, live, code := s.term.Status()
		m.Cols, m.Rows, m.Live = size.Cols, size.Rows, live
		m.ProgramStatus = s.term.PrimaryProgramStatus()
		if !live {
			m.Exited = &code
		} else {
			m.Exited = nil
		}
		all = append(all, ordered{tab: m, at: s.createdAt})
	}
	for id, s := range ct.external {
		m := s.meta
		m.Shown = id == ct.activeID
		m.Focused = id == ct.activeID
		all = append(all, ordered{tab: m, at: s.createdAt})
	}
	sort.Slice(all, func(i, j int) bool { return all[i].at.Before(all[j].at) })
	out := make([]tern.AgentTab, len(all))
	for i, it := range all {
		out[i] = it.tab
	}
	return out, ct.lastSpawnID
}

func (ct *cliTerminals) focus(blockID string) bool {
	ct.mu.Lock()
	defer ct.mu.Unlock()
	if _, ok := ct.builtin[blockID]; ok {
		ct.activeID = blockID
		ct.saveLocked()
		return true
	}
	if _, ok := ct.external[blockID]; ok {
		ct.activeID = blockID
		return true
	}
	return false
}

func (ct *cliTerminals) sendInput(p tern.SendParams) (bool, error) {
	ct.mu.Lock()
	s, ok := ct.builtin[p.BlockID]
	ct.mu.Unlock()
	if !ok {
		return false, nil
	}
	switch strings.ToLower(strings.TrimSpace(p.Kind)) {
	case "text":
		return true, s.term.Send(0, terminal.Input{Kind: "text", Text: strings.ReplaceAll(p.Value, "\n", "\r")}, nil)
	case "paste":
		return true, s.term.Send(0, terminal.Input{Kind: "paste", Text: p.Value}, nil)
	case "keys":
		var keys []byte
		for _, k := range strings.Fields(strings.ToLower(p.Value)) {
			switch k {
			case "ctrl+c":
				keys = append(keys, 0x03)
			case "ctrl+d":
				keys = append(keys, 0x04)
			case "ctrl+z":
				keys = append(keys, 0x1a)
			case "enter":
				keys = append(keys, '\r')
			case "escape", "esc":
				keys = append(keys, 0x1b)
			}
		}
		return true, s.term.Send(0, terminal.Input{}, keys)
	default:
		return true, nil
	}
}

func (a *App) closeCLITab(blockID string) bool {
	if a == nil || a.cliTerms == nil {
		return false
	}
	closed := a.cliTerms.closeTab(blockID)
	if a.termResume != nil && isBuiltinCLIBlock(blockID) {
		_ = a.termResume.DeleteSession("cli:" + blockID)
	}
	return closed
}

func (ct *cliTerminals) closeTab(blockID string) bool {
	ct.mu.Lock()
	if s, ok := ct.builtin[blockID]; ok {
		delete(ct.builtin, blockID)
		if ct.activeID == blockID {
			ct.activeID = ""
		}
		if ct.lastSpawnID == blockID {
			ct.lastSpawnID = ""
		}
		ct.saveLocked()
		ct.mu.Unlock()
		_ = s.close()
		return true
	}
	if _, ok := ct.external[blockID]; ok {
		delete(ct.external, blockID)
		if ct.activeID == blockID {
			ct.activeID = ""
		}
		if ct.lastSpawnID == blockID {
			ct.lastSpawnID = ""
		}
		ct.mu.Unlock()
		return true
	}
	ct.mu.Unlock()
	return false
}

// CLITerminalPTYParams identifies a built-in CLI tab and its attachment.
type CLITerminalPTYParams struct {
	BlockID    string `json:"block_id"`
	Attachment string `json:"attachment"`
	TerminalControl
}

func (ct *cliTerminals) controlPTY(p CLITerminalPTYParams, action string) (any, error) {
	ct.mu.Lock()
	tab := ct.builtin[p.BlockID]
	ct.mu.Unlock()
	if tab == nil {
		return nil, domain.ErrNotFound
	}
	if action == "attach" {
		return tab.attach(p.Attachment, p.TerminalControl)
	}
	return tab.control(p.Attachment, action, p.TerminalControl)
}

func (ct *cliTerminals) attachDirectPTY(p CLITerminalPTYParams, onClose ...func(string)) (*DirectTerminal, error) {
	ct.mu.Lock()
	tab := ct.builtin[p.BlockID]
	ct.mu.Unlock()
	if tab == nil {
		return nil, domain.ErrNotFound
	}
	return tab.attachDirect(p.Attachment, p.TerminalControl, func() error {
		ct.closeTab(p.BlockID)
		for _, fn := range onClose {
			if fn != nil {
				fn(p.BlockID)
			}
		}
		return nil
	})
}

func (ct *cliTerminals) closeAll() {
	if ct == nil {
		return
	}
	ct.mu.Lock()
	ct.closed = true
	list := make([]*cliPTYTab, 0, len(ct.builtin))
	for _, s := range ct.builtin {
		list = append(list, s)
	}
	ct.builtin = make(map[string]*cliPTYTab)
	ct.external = make(map[string]*cliExternalTab)
	ct.mu.Unlock()
	var wg sync.WaitGroup
	for _, tab := range list {
		wg.Go(func() {
			_ = tab.close()
			tab.term.Wait()
		})
	}
	wg.Wait()
}
