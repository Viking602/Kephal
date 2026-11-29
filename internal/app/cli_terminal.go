package app

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	goruntime "runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"vortex/internal/domain"
	"vortex/internal/extensions"
	"vortex/internal/platform"
	agent "vortex/internal/runtime"
	"vortex/internal/runtime/agy"
	"vortex/internal/runtime/claude"
	"vortex/internal/tern"
	"github.com/egoist/mygo/plugins/terminal"
)

const (
	cliBuiltinPrefix  = "vpty-"
	cliExternalPrefix = "ext-"
	maxCLIBuiltinTabs = 12
)

type cliPTYTab struct {
	term      *terminal.Terminal
	mirror    *terminal.Mirror
	owner     string
	last      TerminalFrame
	meta      tern.AgentTab
	launchCmd []string
	extraEnv  []string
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
	nextSeq      int
	lastSpawnID  string
	activeID     string
	builtin      map[string]*cliPTYTab
	external     map[string]*cliExternalTab
	capValid     bool
	capCustomKey string
	capHosts     []domain.CLITerminalHostOption
	capShells    []domain.CLIShellOption
}

func newCLITerminals() *cliTerminals {
	return &cliTerminals{
		builtin:  make(map[string]*cliPTYTab),
		external: make(map[string]*cliExternalTab),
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
		return fmt.Sprintf("[Built-in Ghostty VT] %s (%s)", shellLabel, shellPath)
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
// for Vortex-managed Agent CLI tabs (`claude`, `codex`, `agy`). All mutable runtime state,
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
			spec.ExtraArgs = append(spec.ExtraArgs, profile.ExtraArgs...)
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
		if strings.TrimSpace(rtCfg.Model) != "" && len(rtSettings.ModelProviders) > 0 {
			eff, extraEnv, stripEnv, bound := (claude.Codec{}).ResolveCustomModelExecution(
				domain.Thread{Runtime: "claude", Model: rtCfg.Model},
				rtCfg,
				rtSettings.ModelProviders,
			)
			if bound != "" {
				spec.UnsetEnv = append(spec.UnsetEnv, stripEnv...)
				spec.Env = append(spec.Env, extraEnv...)
				if strings.TrimSpace(eff.Model) != "" {
					spec.ExtraArgs = append(spec.ExtraArgs, "--model", eff.Model)
				}
			}
		}
	case "pi":
		spec.Env = append(spec.Env, domain.EnvVar{Key: "PI_SKIP_VERSION_CHECK", Value: "1"})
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
	return spec, processEnv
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

	var extraProcessEnv []string
	if len(p.Command) == 0 && p.Launch == nil {
		p.Launch, extraProcessEnv = a.buildCLIAgentLaunchSpec(p.AgentKind, p.Cwd)
	}

	switch cfg.Host {
	case domain.CLITermHostTern:
		if a.tern == nil {
			return tern.AgentTab{}, fmt.Errorf("%w: tern manager unavailable", domain.ErrInvalid)
		}
		p.ExtraEnv = extraProcessEnv
		tab, err := a.tern.SpawnAgentTab(ctx, p)
		if err == nil && a.cliTerms != nil {
			a.cliTerms.mu.Lock()
			a.cliTerms.lastSpawnID = tab.BlockID
			a.cliTerms.activeID = tab.BlockID
			a.cliTerms.mu.Unlock()
		}
		return tab, err
	case domain.CLITermHostBuiltin:
		return a.spawnBuiltinCLITab(p, cfg, extraProcessEnv)
	default:
		return a.spawnExternalCLITab(p, cfg, extraProcessEnv)
	}
}

func (a *App) spawnBuiltinCLITab(p tern.SpawnParams, cfg domain.CLITerminalConfig, extraEnv []string) (tern.AgentTab, error) {
	ct := a.cliTerms
	if ct == nil {
		return tern.AgentTab{}, fmt.Errorf("%w: CLI terminal manager unavailable", domain.ErrInvalid)
	}
	ct.mu.Lock()
	if len(ct.builtin) >= maxCLIBuiltinTabs {
		ct.mu.Unlock()
		return tern.AgentTab{}, fmt.Errorf("%w: too many open CLI tabs (max %d); close one first", domain.ErrConflict, maxCLIBuiltinTabs)
	}
	ct.nextSeq++
	seq := ct.nextSeq
	ct.mu.Unlock()

	cmd := p.Command
	if len(cmd) == 0 {
		cmd = tern.BuildAgentCommandWithSpec(p.AgentKind, p.TaskFile, p.InitialPrompt, cfg, p.Launch)
	}
	sh := tern.ResolveShell(cfg)
	// terminal.New merges Options.Env onto os.Environ() internally (see mygo/plugins/terminal),
	// so passing only extraEnv overrides preserves PATH, HOME, and parent credentials.
	term, err := terminal.New(terminal.Options{
		Command:          cmd,
		Dir:              p.Cwd,
		Env:              extraEnv,
		Scrollback:       1 << 20,
		NoClipboardWrite: true,
		ImageLimit:       1,
	})
	if err != nil {
		return tern.AgentTab{}, fmt.Errorf("start built-in CLI terminal (%s): %w", sh.Label, err)
	}

	blockID := fmt.Sprintf("%s%d", cliBuiltinPrefix, seq)
	title := strings.TrimSpace(p.Name)
	if title == "" {
		title = fmt.Sprintf("%s #%d", strings.ToUpper(p.AgentKind), seq)
	}
	meta := tern.AgentTab{
		SessionName: "vortex-builtin",
		TabNumber:   seq,
		TabName:     title,
		BlockID:     blockID,
		Title:       title,
		AgentKind:   strings.ToLower(strings.TrimSpace(p.AgentKind)),
		HostKind:    domain.CLITermHostBuiltin,
		HostID:      domain.CLITermHostBuiltin,
		HostLabel:   tern.HostDisplayLabel(domain.CLITermHostBuiltin, false),
		ShellLabel:  sh.Label,
		Cwd:         p.Cwd,
		Program:     sh.Label,
		Command:     strings.Join(cmd, " "),
		Live:        true,
		Shown:       true,
		Focused:     true,
	}

	ct.mu.Lock()
	ct.builtin[blockID] = &cliPTYTab{
		term:      term,
		meta:      meta,
		launchCmd: cmd,
		extraEnv:  extraEnv,
		createdAt: time.Now(),
	}
	ct.lastSpawnID = blockID
	ct.activeID = blockID
	ct.mu.Unlock()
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
		SessionName: "vortex-external",
		TabNumber:   seq,
		TabName:     title,
		BlockID:     blockID,
		Title:       title,
		AgentKind:   strings.ToLower(strings.TrimSpace(p.AgentKind)),
		HostKind:    "external",
		HostID:      res.HostID,
		HostLabel:   res.HostLabel,
		ShellLabel:  res.ShellLabel,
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
				Workflows: a.tern.ListWorkflows(),
			}
		}
	}

	if cfg.Host != domain.CLITermHostTern {
		// Built-in Ghostty VT & External hosts are available even when Tern isn't installed.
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
		cols, rows := s.term.Size()
		m.Cols, m.Rows = cols, rows
		select {
		case <-s.term.Done():
			m.Live = false
			code := s.term.ExitCode()
			m.Exited = &code
		default:
			m.Live = true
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
	case "text", "paste":
		if p.Value != "" {
			s.term.Send([]byte(strings.ReplaceAll(p.Value, "\n", "\r")))
		}
		return true, nil
	case "keys":
		for _, k := range strings.Fields(strings.ToLower(p.Value)) {
			switch k {
			case "ctrl+c":
				s.term.Send([]byte{0x03})
			case "ctrl+d":
				s.term.Send([]byte{0x04})
			case "ctrl+z":
				s.term.Send([]byte{0x1a})
			case "enter":
				s.term.Send([]byte{'\r'})
			case "escape", "esc":
				s.term.Send([]byte{0x1b})
			}
		}
		return true, nil
	default:
		return true, nil
	}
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
		ct.mu.Unlock()
		if s.mirror != nil {
			s.mirror.Close()
		}
		_ = s.term.Close()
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

// CLITerminalPTYParams parameterizes streaming RPCs for built-in Ghostty VT CLI tabs.
type CLITerminalPTYParams struct {
	BlockID    string `json:"block_id"`
	Attachment string `json:"attachment"`
	After      int64  `json:"after,omitempty"`
	Cols       int    `json:"cols,omitempty"`
	Rows       int    `json:"rows,omitempty"`
	Input      []byte `json:"input,omitempty"`
}

func (ct *cliTerminals) attachPTY(p CLITerminalPTYParams) error {
	if p.BlockID == "" || p.Attachment == "" || len(p.Attachment) > 80 {
		return domain.ErrInvalid
	}
	ct.mu.Lock()
	defer ct.mu.Unlock()
	s, ok := ct.builtin[p.BlockID]
	if !ok {
		return domain.ErrNotFound
	}
	if s.owner == p.Attachment {
		return nil
	}
	mirror, err := s.term.NewMirror()
	if err != nil {
		return err
	}
	if s.mirror != nil {
		s.mirror.Close()
	}
	s.mirror, s.owner, s.last = mirror, p.Attachment, TerminalFrame{}
	return nil
}

func (ct *cliTerminals) framePTY(p CLITerminalPTYParams) (TerminalFrame, error) {
	ct.mu.Lock()
	defer ct.mu.Unlock()
	s, ok := ct.builtin[p.BlockID]
	if !ok {
		return TerminalFrame{}, domain.ErrNotFound
	}
	if p.Attachment == "" || s.owner != p.Attachment {
		return TerminalFrame{}, domain.ErrConflict
	}
	if p.After > s.last.Sequence {
		return TerminalFrame{}, domain.ErrConflict
	}
	if p.After < s.last.Sequence {
		return s.last, nil
	}
	data, _ := s.mirror.Frame()
	col, row := s.term.Size()
	f := TerminalFrame{Sequence: s.last.Sequence, Cols: col, Rows: row}
	select {
	case <-s.term.Done():
		f.Ended, f.ExitCode = true, s.term.ExitCode()
	default:
	}
	if len(data) > 0 || f.Cols != s.last.Cols || f.Rows != s.last.Rows || f.Ended != s.last.Ended {
		f.Sequence++
		f.Data = data
		s.last = f
	}
	return f, nil
}

func (ct *cliTerminals) inputPTY(p CLITerminalPTYParams) error {
	if len(p.Input) > 48<<10 {
		return domain.ErrInvalid
	}
	ct.mu.Lock()
	defer ct.mu.Unlock()
	s, ok := ct.builtin[p.BlockID]
	if !ok {
		return domain.ErrNotFound
	}
	if p.Attachment == "" || s.owner != p.Attachment {
		return domain.ErrConflict
	}
	s.term.Send(p.Input)
	return nil
}

func (ct *cliTerminals) resizePTY(p CLITerminalPTYParams) error {
	if p.Cols < 10 || p.Cols > 500 || p.Rows < 3 || p.Rows > 200 {
		return domain.ErrInvalid
	}
	ct.mu.Lock()
	defer ct.mu.Unlock()
	s, ok := ct.builtin[p.BlockID]
	if !ok {
		return domain.ErrNotFound
	}
	if p.Attachment == "" || s.owner != p.Attachment {
		return domain.ErrConflict
	}
	s.term.Resize(p.Cols, p.Rows)
	return nil
}

func (ct *cliTerminals) closeAll() {
	if ct == nil {
		return
	}
	ct.mu.Lock()
	list := make([]*cliPTYTab, 0, len(ct.builtin))
	for _, s := range ct.builtin {
		list = append(list, s)
	}
	ct.builtin = make(map[string]*cliPTYTab)
	ct.external = make(map[string]*cliExternalTab)
	ct.mu.Unlock()
	var wg sync.WaitGroup
	for _, s := range list {
		tab := s
		wg.Go(func() {
			if tab.mirror != nil {
				tab.mirror.Close()
			}
			_ = tab.term.Close()
			select {
			case <-tab.term.Done():
			case <-time.After(time.Second):
			}
		})
	}
	wg.Wait()
}
