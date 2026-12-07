package ui

import (
	"fmt"
	"path/filepath"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/tern"
	"kephal/internal/ui/kubai"
)

type cliSettingsUIState struct {
	showAppearance bool

	caps    domain.CLITerminalCapabilities
	draft   domain.CLITerminalConfig
	loaded  bool
	loading bool
	saving  bool
	saved   bool
	saveSeq int
	err     string
	info    string

	// Pure-memory render cache so settingsCLITerminalPage performs ZERO filesystem/LookPath
	// syscalls on the UI thread during scroll, hover, or animations.
	cacheValid       bool
	cachedFor        domain.CLITerminalConfig
	cachedHostCount  int
	cachedShellCount int
	cachedShellLabel string
	cachedShellPath  string
	cachedLaunchPrev string
}

func cliHostSelectable(h domain.CLITerminalHostOption) bool {
	return h.Available || h.ID == domain.CLITermHostBuiltin || h.ID == domain.CLITermHostCustom
}

func cliShellSelectable(sh domain.CLIShellOption) bool {
	return sh.Available || sh.ID == domain.CLIShellAuto || sh.ID == domain.CLIShellCustom
}

func (s *desktop) ensureCLICapsDefaults() {
	if len(s.cliTerm.caps.Hosts) > 0 && len(s.cliTerm.caps.Shells) > 0 {
		return
	}
	cfg := domain.NormalizeCLITerminalConfig(s.runtimeSettings.CLITerminal)
	if s.cliTerm.draft.Host != "" || s.cliTerm.draft.Shell != "" {
		cfg = domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
	}
	s.cliTerm.draft = cfg
	// When connected to the daemon, never run synchronous PATH/disk scans on the UI thread;
	// populate instant zero-I/O placeholders while loadCLITerminalConfig fetches asynchronously.
	if s.connected && s.writes != nil {
		s.cliTerm.caps = domain.CLITerminalCapabilities{
			Config: cfg,
			Hosts: []domain.CLITerminalHostOption{
				{
					ID:        domain.CLITermHostBuiltin,
					Name:      "Built-in terminal",
					NameZH:    "内置终端",
					Desc:      "Native GPU-accelerated multi-tab PTY embedded inside Kephal (zero external setup).",
					DescZH:    "Kephal 原生内嵌 GPU 多标签终端，免外部配置、全平台开箱即用。",
					Kind:      "builtin",
					Available: true,
					Path:      "embedded",
				},
				{
					ID:        domain.CLITermHostTern,
					Name:      "Tern Daemon",
					NameZH:    "Tern 持久化终端",
					Desc:      "Persistent background Tern session daemon embedded via WebView portal.",
					DescZH:    "托管到宿主机 Tern 持久化会话守护进程，并通过内嵌视口实时同步。",
					Kind:      "tern",
					Available: false,
				},
				{
					ID:        domain.CLITermHostCustom,
					Name:      "Custom Terminal Program",
					NameZH:    "自定义托管终端程序",
					Desc:      "Specify any local terminal executable and launch argument template.",
					DescZH:    "自定义任意本机终端可执行文件路径与启动参数模板。",
					Kind:      "external",
					Available: true,
					Path:      cfg.CustomHostPath,
				},
			},
			Shells: []domain.CLIShellOption{
				{ID: domain.CLIShellAuto, Name: "System Default", NameZH: "系统默认", Available: true},
				{ID: domain.CLIShellCustom, Name: "Custom Shell", NameZH: "自定义 Shell", Available: true, Path: cfg.CustomShellPath},
			},
		}
		s.invalidateCLIPreviewCache()
		return
	}
	// Offline/demo unit test mode: probe once and cache.
	s.cliTerm.caps = domain.CLITerminalCapabilities{
		Config:        cfg,
		Hosts:         tern.DetectTerminalHostOptions(cfg),
		Shells:        tern.DetectShellOptions(cfg),
		LaunchPreview: tern.BuildLaunchPreview(cfg),
	}
	s.invalidateCLIPreviewCache()
}

func (s *desktop) invalidateCLIPreviewCache() {
	s.cliTerm.cacheValid = false
}

// ensureCLIPreviewCache computes the active shell path and launch preview purely in memory
// from already-probed s.cliTerm.caps without ever invoking exec.LookPath or os.Stat on the UI thread.
func (s *desktop) ensureCLIPreviewCache(draft domain.CLITerminalConfig) {
	if s.cliTerm.cacheValid &&
		s.cliTerm.cachedFor == draft &&
		s.cliTerm.cachedHostCount == len(s.cliTerm.caps.Hosts) &&
		s.cliTerm.cachedShellCount == len(s.cliTerm.caps.Shells) {
		return
	}

	var shellLabel, shellPath string
	if draft.Shell == domain.CLIShellCustom && strings.TrimSpace(draft.CustomShellPath) != "" {
		shellPath = strings.TrimSpace(draft.CustomShellPath)
		shellLabel = filepath.Base(shellPath)
	} else {
		for _, sh := range s.cliTerm.caps.Shells {
			if sh.ID == draft.Shell {
				shellLabel = sh.Name
				shellPath = sh.Path
				break
			}
		}
		if shellPath == "" {
			for _, sh := range s.cliTerm.caps.Shells {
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
	if shellLabel == "" {
		shellLabel = "System Default"
	}
	if shellPath == "" {
		shellPath = shellLabel
	}

	preview := ""
	if s.cliTerm.caps.LaunchPreview != "" && s.cliTerm.caps.Config == draft {
		preview = s.cliTerm.caps.LaunchPreview
	} else {
		preview = formatCLIPreviewInMemory(draft, s.cliTerm.caps.Hosts, shellLabel, shellPath)
	}

	s.cliTerm.cachedFor = draft
	s.cliTerm.cachedHostCount = len(s.cliTerm.caps.Hosts)
	s.cliTerm.cachedShellCount = len(s.cliTerm.caps.Shells)
	s.cliTerm.cachedShellLabel = shellLabel
	s.cliTerm.cachedShellPath = shellPath
	s.cliTerm.cachedLaunchPrev = preview
	s.cliTerm.cacheValid = true
}

func formatCLIPreviewInMemory(cfg domain.CLITerminalConfig, hosts []domain.CLITerminalHostOption, shellLabel, shellPath string) string {
	switch cfg.Host {
	case "", domain.CLITermHostBuiltin:
		return fmt.Sprintf("[Built-in terminal] %s (%s)", shellLabel, shellPath)
	case domain.CLITermHostTern:
		bin := strings.TrimSpace(cfg.TernPath)
		if bin == "" {
			for _, h := range hosts {
				if h.ID == domain.CLITermHostTern && h.Path != "" {
					bin = h.Path
					break
				}
			}
		}
		if bin == "" {
			bin = "tern"
		}
		return fmt.Sprintf("TERN_CONFIG_DIR(shell=%s) %s new tab kephal-agents --cwd <cwd>", shellPath, filepath.Base(bin))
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
		exe := strings.TrimSpace(cfg.CustomHostPath)
		if exe == "" {
			exe = "<custom-terminal>"
		}
		if strings.TrimSpace(cfg.CustomHostArgs) != "" {
			return fmt.Sprintf("%s %s", exe, strings.TrimSpace(cfg.CustomHostArgs))
		}
		return fmt.Sprintf("%s %s", exe, shellPath)
	default:
		return fmt.Sprintf("[%s] %s (%s)", cfg.Host, shellLabel, shellPath)
	}
}

func (s *desktop) loadCLITerminalConfig(force bool) {
	s.ensureCLICapsDefaults()
	if s.writes == nil || !s.connected {
		s.cliTerm.loaded = true
		s.bumpCLITerm()
		return
	}
	if s.cliTerm.loading || (s.cliTerm.loaded && !force) {
		return
	}
	s.cliTerm.loading = true
	s.cliTerm.err = ""
	s.bumpCLITerm()
	var out domain.CLITerminalCapabilities
	s.callQuiet("tern.config.get", app.TernConfigGetParams{Force: force}, &out, func(err error) {
		s.cliTerm.loading = false
		s.cliTerm.loaded = true
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpCLITerm()
			return
		}
		out.Config = domain.NormalizeCLITerminalConfig(out.Config)
		s.cliTerm.caps = out
		s.cliTerm.draft = out.Config
		s.runtimeSettings.CLITerminal = out.Config
		s.settingsDraft.CLITerminal = out.Config
		s.invalidateCLIPreviewCache()
		s.bumpCLITerm()
		s.bumpSettings()
		if force {
			msg := "Rescanned terminal & shell environments"
			if s.isZH() {
				msg = "已重新检测本地终端与 Shell 环境"
			}
			s.pushSaveToast(msg)
		}
	})
}

func (s *desktop) syncCLIModeToTerminalConfig(prev, next domain.CLITerminalConfig) {
	if prev.Host == next.Host {
		return
	}
	// Mark CLI workbench status stale so entering CLI Mode pulls fresh tabs for the newly selected host.
	s.workbench.ternLoaded = false

	// Immediately prune stale Tern daemon tabs when switching away from Tern so clicking CLI
	// never drops the user back into an old Tern WebView portal block.
	if next.Host != domain.CLITermHostTern && len(s.workbench.ternStatus.Tabs) > 0 {
		kept := make([]app.TernTab, 0, len(s.workbench.ternStatus.Tabs))
		activeKept := false
		for _, tb := range s.workbench.ternStatus.Tabs {
			isLocal := tb.HostKind == domain.CLITermHostBuiltin ||
				tb.HostKind == "external" ||
				strings.HasPrefix(tb.BlockID, "vpty-") ||
				strings.HasPrefix(tb.BlockID, "ext-") ||
				strings.HasPrefix(tb.BlockID, "mock-")
			if !isLocal {
				continue
			}
			kept = append(kept, tb)
			if tb.BlockID == s.workbench.activeBlockID {
				activeKept = true
			}
		}
		s.workbench.ternStatus.Tabs = kept
		if !activeKept {
			s.workbench.activeBlockID = ""
		}
	}

	// If the currently focused tab doesn't match the newly chosen host, land on the CLI Launchpad
	// so the user immediately sees and launches with their newly selected terminal program & shell.
	activeMatchesHost := false
	for _, tb := range s.workbench.ternStatus.Tabs {
		if tb.BlockID == s.workbench.activeBlockID && tb.HostID == next.Host {
			activeMatchesHost = true
			break
		}
	}
	if !activeMatchesHost {
		s.workbench.composingCLI = true
	}
	s.bumpWorkbench()
}

func (s *desktop) saveCLITerminalConfig(next domain.CLITerminalConfig) {
	prev := domain.NormalizeCLITerminalConfig(s.runtimeSettings.CLITerminal)
	clean := domain.NormalizeCLITerminalConfig(next)
	s.cliTerm.saveSeq++
	seq := s.cliTerm.saveSeq

	// Optimistic instant update across all UI settings copies (0ms latency, zero snap-back,
	// and keeps settingsDraft synced so saving Agent Providers never reverts CLITerminal).
	s.cliTerm.draft = clean
	s.cliTerm.err = ""
	s.cliTerm.info = ""
	s.cliTerm.saved = false
	s.runtimeSettings.CLITerminal = clean
	s.settingsDraft.CLITerminal = clean
	s.cliTerm.caps.Config = clean
	s.cliTerm.caps.LaunchPreview = ""
	s.invalidateCLIPreviewCache()
	s.syncCLIModeToTerminalConfig(prev, clean)

	toastMsg := "Saved CLI terminal & shell preferences"
	if s.isZH() {
		toastMsg = "已保存托管终端与 Shell 设置"
	}

	if s.writes == nil || !s.connected {
		s.cliTerm.saving = false
		s.cliTerm.saved = true
		s.bumpCLITerm()
		s.bumpSettings()
		s.pushSaveToast(toastMsg)
		return
	}

	s.cliTerm.saving = true
	s.bumpCLITerm()
	s.bumpSettings()
	var out domain.CLITerminalCapabilities
	s.callQuiet("tern.config.save", clean, &out, func(err error) {
		if seq != s.cliTerm.saveSeq {
			return
		}
		s.cliTerm.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpCLITerm()
			return
		}
		out.Config = domain.NormalizeCLITerminalConfig(out.Config)
		s.cliTerm.caps = out
		s.cliTerm.draft = out.Config
		s.runtimeSettings.CLITerminal = out.Config
		s.settingsDraft.CLITerminal = out.Config
		s.cliTerm.saved = true
		s.invalidateCLIPreviewCache()
		s.pushSaveToast(toastMsg)
		if clean.Host == domain.CLITermHostTern {
			// Defer live Tern daemon probe until entering CLI Mode so clicking cards in Settings never spawns subprocesses.
			s.workbench.ternLoaded = false
		} else {
			s.workbench.ternStatus.Available = true
		}
		s.bumpCLITerm()
		s.bumpSettings()
		s.bumpWorkbench()
	})
}

func (s *desktop) activeCLIShellLabel() string {
	s.ensureCLICapsDefaults()
	cfg := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
	zh := s.isZH()
	for _, sh := range s.cliTerm.caps.Shells {
		if sh.ID == cfg.Shell {
			if zh && sh.NameZH != "" {
				return sh.NameZH
			}
			return sh.Name
		}
	}
	s.ensureCLIPreviewCache(cfg)
	return s.cliTerm.cachedShellLabel
}

func (s *desktop) activeCLIHostLabel() string {
	s.ensureCLICapsDefaults()
	cfg := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
	zh := s.isZH()
	for _, h := range s.cliTerm.caps.Hosts {
		if h.ID == cfg.Host {
			if zh && h.NameZH != "" {
				return h.NameZH
			}
			return h.Name
		}
	}
	return tern.HostDisplayLabel(cfg.Host, zh)
}

// Tab 9: CLI Terminal — customize managed terminal emulator program & shell for CLI Mode.
func (s *desktop) settingsCLITerminalPage(narrow func() bool, width func() float32) {
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }
	hostColumns := func() int {
		w := width()
		switch {
		case isNarrow():
			return 1
		case w >= 940:
			return 4
		case w >= 720:
			return 3
		default:
			return 2
		}
	}
	s.ensureCLICapsDefaults()

	ternPathSig := ui.NewSignal(s.cliTerm.draft.TernPath)
	customHostPathSig := ui.NewSignal(s.cliTerm.draft.CustomHostPath)
	customHostArgsSig := ui.NewSignal(s.cliTerm.draft.CustomHostArgs)
	customShellPathSig := ui.NewSignal(s.cliTerm.draft.CustomShellPath)
	customShellArgsSig := ui.NewSignal(s.cliTerm.draft.CustomShellArgs)

	ui.Watch(func() bool {
		_ = rx.cliTermRev.Get()
		return rx.connected.Get() && !s.cliTerm.loaded && !s.cliTerm.loading
	}, func(need, _ bool) {
		if need {
			s.loadCLITerminalConfig(false)
		}
	})

	ui.Watch(rx.cliTermRev.Get, func(_, _ uint64) {
		if ternPathSig.Peek() != s.cliTerm.draft.TernPath {
			ternPathSig.Set(s.cliTerm.draft.TernPath)
		}
		if customHostPathSig.Peek() != s.cliTerm.draft.CustomHostPath {
			customHostPathSig.Set(s.cliTerm.draft.CustomHostPath)
		}
		if customHostArgsSig.Peek() != s.cliTerm.draft.CustomHostArgs {
			customHostArgsSig.Set(s.cliTerm.draft.CustomHostArgs)
		}
		if customShellPathSig.Peek() != s.cliTerm.draft.CustomShellPath {
			customShellPathSig.Set(s.cliTerm.draft.CustomShellPath)
		}
		if customShellArgsSig.Peek() != s.cliTerm.draft.CustomShellArgs {
			customShellArgsSig.Set(s.cliTerm.draft.CustomShellArgs)
		}
		if msg := strings.TrimSpace(s.cliTerm.err); msg != "" {
			s.cliTerm.err = ""
			s.pushErrorToast(msg)
		}
	})

	draftFn := func() domain.CLITerminalConfig {
		_ = rx.cliTermRev.Get()
		d := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
		s.ensureCLIPreviewCache(d)
		return d
	}

	s.settingsPageHeaderReactive(
		s.trPairSig("CLI Terminal", "CLI 终端与 Shell"),
		s.trPairSig(
			"Choose the terminal and shell used for CLI agents and customize the built-in terminal.",
			"选择 CLI 使用的终端程序和默认 Shell，调整内置终端的外观。",
		),
		func() {
			ui.Show(func() bool {
				_ = rx.cliTermRev.Get()
				return s.cliTerm.showAppearance
			}, func() {
				settingsGlassButton(s.pal, "cli-term-programs", s.trPairSig("Terminal & shell", "终端与 Shell"), kubai.Terminal(), false, false, false, func() {
					s.cliTerm.showAppearance = false
					s.bumpCLITerm()
				})
			}, func() {
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					settingsGlassButton(s.pal, "cli-term-appearance", s.trPairSig("Terminal appearance", "终端外观"), kubai.SlidersHorizontal(), false, false, false, func() {
						s.cliTerm.showAppearance = true
						s.bumpCLITerm()
					})
					settingsGlassButton(
						s.pal,
						"cli-term-refresh-btn",
						s.trPairSig("Rescan", "重新检测"),
						kubai.RefreshCw(),
						false,
						func() bool {
							_ = rx.cliTermRev.Get()
							return s.cliTerm.loading
						},
						false,
						func() { s.loadCLITerminalConfig(true) },
					)
				})
			})
		},
	)

	ui.Show(func() bool {
		_ = rx.cliTermRev.Get()
		return s.cliTerm.showAppearance
	}, func() {
		// Discard the controls' retained drafts when the appearance is reset.
		// Other preference changes keep the controls mounted and preserve focus.
		appearanceReset := ui.NewSignal[uint64](0)
		ui.Watch(func() bool {
			_ = rx.prefsRev.Get()
			return s.prefs.TerminalAppearance != (terminalAppearancePrefs{})
		}, func(customized, wasCustomized bool) {
			if wasCustomized && !customized {
				bumpU64(appearanceReset)
			}
		})
		ui.DynamicOn(appearanceReset.Get, func(_ uint64) {
			s.settingsTerminalAppearance(s.palPeek())
		})
	}, func() {
		// ── Group 1: Managed Terminal Host Program (uniform fixed-size grid, zero checkmark, instant 1-frame switch) ──
		const hostCardH float32 = 94
		s.settingsFlatGroupReactive(s.trPairSig("Managed terminal program", "托管启动终端程序"), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16, 14, 16), style.Gap(10)).Children(func() {
				hostsKeyMemo := ui.NewMemo(func() string {
					_ = rx.cliTermRev.Get()
					var b strings.Builder
					fmt.Fprintf(&b, "%d:", hostColumns())
					for _, h := range s.cliTerm.caps.Hosts {
						fmt.Fprintf(&b, "%s=%v:%s|", h.ID, h.Available, h.Path)
					}
					return b.String()
				})

				ui.Dynamic(func() {
					_ = hostsKeyMemo.Get()
					hosts := s.cliTerm.caps.Hosts
					cols := ui.Untrack(hostColumns)
					ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
						for i := 0; i < len(hosts); i += cols {
							end := min(i+cols, len(hosts))
							rowHosts := hosts[i:end]
							ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
								for _, hOpt := range rowHosts {
									h := hOpt
									unavailable := !cliHostSelectable(h)
									selectedFn := func() bool { return draftFn().Host == h.ID }
									dimmedFn := func() bool { return unavailable && !selectedFn() }
									nameFn := func() string {
										_ = rx.language.Get()
										if s.isZH() && h.NameZH != "" {
											return h.NameZH
										}
										return h.Name
									}
									descFn := func() string {
										_ = rx.language.Get()
										if s.isZH() && h.DescZH != "" {
											return h.DescZH
										}
										return h.Desc
									}

									card := ui.ButtonBase().Key("cli-host-opt-"+h.ID).Label(nameFn).Disabled(dimmedFn).Style(
										style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(hostCardH),
										style.Overflow(style.Clip), style.Padding(11, 13), style.Gap(5),
										style.Radius(radiusCard), style.Direction(style.Vertical),
										style.Align(style.Start), style.Justify(style.Start),
										style.BorderWidth(1.5),
										style.Dynamic(func() style.Attr {
											p := s.pal()
											sel := selectedFn()
											dim := dimmedFn()
											if dim {
												return style.Of(
													style.Opacity(0.56),
													style.Cursor(style.CursorNotAllowed),
													style.Background(settingsGlassTint(p, 0.34, 0.28)),
													style.BorderColor(p.BorderSubtle),
												)
											}
											if sel {
												return style.Of(
													style.Cursor(style.CursorPointer),
													style.Background(settingsGlassActivePillBg(p)),
													style.BorderColor(p.Accent),
												)
											}
											return style.Of(
												style.Cursor(style.CursorPointer),
												style.Background(settingsGlassTint(p, 0.34, 0.28)),
												style.BorderColor(p.BorderSubtle),
												style.Hover(
													style.Background(settingsGlassHoverBg(p)),
													style.BorderColor(p.BorderStrong),
												),
											)
										}),
									)

									card.Children(func() {
										ui.Row().Style(style.Width(style.Fill), style.Height(20), style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
											hostIcon := kubai.AppWindow()
											switch h.Kind {
											case "builtin":
												hostIcon = kubai.Sparkles()
											case "tern":
												hostIcon = kubai.Layers()
											}
											ui.Icon(hostIcon).Style(
												style.FontSize(14),
												style.TextColor(func() style.Color {
													p := s.pal()
													if selectedFn() {
														return p.Accent
													}
													if dimmedFn() {
														return p.TextSubtle
													}
													return p.IconMuted
												}),
												style.NoShrink(true),
											)
											ui.Text(nameFn).Style(
												style.FontSize(13), style.FontWeight(620),
												style.TextColor(func() style.Color {
													p := s.pal()
													if dimmedFn() {
														return p.TextMuted
													}
													return p.Text
												}),
												style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
											)

											badgeInfo := func() (string, style.Color, style.Color) {
												_ = rx.language.Get()
												p := s.pal()
												zh := s.isZH()
												switch {
												case h.ID == domain.CLITermHostBuiltin:
													if zh {
														return "内置", p.Accent, p.AccentSurface
													}
													return "Built-in", p.Accent, p.AccentSurface
												case h.ID == domain.CLITermHostCustom:
													if zh {
														return "自定义", p.TextMuted, p.Surface
													}
													return "Custom", p.TextMuted, p.Surface
												case h.Available:
													if zh {
														return "已检测", p.Success, p.SuccessSurface
													}
													return "Detected", p.Success, p.SuccessSurface
												default:
													if zh {
														return "未安装", p.TextSubtle, p.Surface
													}
													return "Not found", p.TextSubtle, p.Surface
												}
											}
											ui.Box().Style(
												style.Height(19), style.Padding(0, 7), style.Radius(999),
												style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
												style.BorderWidth(1),
												style.Dynamic(func() style.Attr {
													_, col, bg := badgeInfo()
													return style.Of(
														style.Background(bg),
														style.BorderColor(col.Alpha(0.28)),
													)
												}),
											).Children(func() {
												ui.Text(func() string {
													txt, _, _ := badgeInfo()
													return txt
												}).Style(
													style.FontSize(10), style.FontWeight(580),
													style.TextColor(func() style.Color {
														_, col, _ := badgeInfo()
														return col
													}),
													style.SingleLine(true),
												)
											})
										})
										ui.Show(func() bool { return descFn() != "" }, func() {
											ui.Text(descFn).Style(
												style.FontSize(11.5), style.LineHeight(1.38),
												style.TextColor(func() style.Color {
													p := s.pal()
													if dimmedFn() {
														return p.TextSubtle
													}
													return p.TextMuted
												}),
												style.Grow(1), style.MinHeight(0),
											)
										})
										if h.Path != "" && h.Path != "embedded" {
											ui.Text(h.Path).Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontSize(10.5),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true), style.Ellipsis("…"), style.Width(style.Fill), style.NoShrink(true),
											)
										}
									}).OnClick(func() {
										if unavailable || s.cliTerm.draft.Host == h.ID {
											return
										}
										next := s.cliTerm.draft
										next.Host = h.ID
										if h.ID == domain.CLITermHostCustom || h.ID == domain.CLITermHostTern {
											s.cliTerm.draft = domain.NormalizeCLITerminalConfig(next)
											s.cliTerm.caps.Config = s.cliTerm.draft
											s.cliTerm.caps.LaunchPreview = ""
											s.invalidateCLIPreviewCache()
											s.bumpCLITerm()
											if h.ID == domain.CLITermHostTern && h.Available {
												s.saveCLITerminalConfig(s.cliTerm.draft)
											}
										} else {
											s.saveCLITerminalConfig(next)
										}
									})
								}
								for k := len(rowHosts); k < cols; k++ {
									ui.Box().Style(
										style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(hostCardH),
										style.Padding(11, 13), style.BorderWidth(1.5), style.BorderColor(style.Transparent),
									)
								}
							})
						}
					})
				})

				// Smooth animated disclosure for Tern custom path or Custom terminal executable & args template.
				showHostConfigFn := func() bool {
					host := draftFn().Host
					return host == domain.CLITermHostCustom || host == domain.CLITermHostTern
				}
				s.cliAnimatedDisclosure("cli-host-extra-fold", showHostConfigFn, func() {
					ui.Column().Style(
						style.Width(style.Fill), style.Padding(12, 14), style.Gap(10), style.Radius(radiusCard),
						style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.36, 0.30) })),
						style.BorderWidth(1),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					).Children(func() {
						ui.Show(func() bool { return draftFn().Host == domain.CLITermHostTern }, func() {
							ui.Text(s.trPairSig("Custom tern executable path (optional)", "自定义 tern 可执行文件路径（可选）")).Style(
								style.FontSize(12), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
							s.cliStyledTextField(
								"cli-tern-path-in",
								ternPathSig,
								s.trPairSig(
									"Leave empty to auto-detect from PATH or %LOCALAPPDATA%\\Programs\\Tern",
									"留空自动从 PATH 或本机默认安装目录检测",
								),
								func(v string) {
									s.cliTerm.draft.TernPath = v
									s.invalidateCLIPreviewCache()
									s.bumpCLITerm()
								},
							)
						}, func() {
							ui.Text(s.trPairSig("Custom terminal executable path", "自定义托管终端可执行文件路径")).Style(
								style.FontSize(12), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
							s.cliStyledTextField(
								"cli-custom-host-path",
								customHostPathSig,
								s.trPairSig(
									`e.g. C:\Program Files\WezTerm\wezterm.exe or /Applications/Ghostty.app/Contents/MacOS/ghostty`,
									`例如 C:\Program Files\WezTerm\wezterm.exe 或 wt.exe`,
								),
								func(v string) {
									s.cliTerm.draft.CustomHostPath = v
									s.invalidateCLIPreviewCache()
									s.bumpCLITerm()
								},
							)
							ui.Text(s.trPairSig(
								"Launch arguments template (supports {cwd}, {shell}, {command}, {title})",
								"启动参数模板（支持占位符：{cwd}、{shell}、{command}、{title}）",
							)).Style(
								style.FontSize(12), style.FontWeight(600),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
							s.cliStyledTextField(
								"cli-custom-host-args",
								customHostArgsSig,
								s.trPairSig(
									`e.g. start --cwd {cwd} -- {command}`,
									`例如 -w 0 new-tab --title {title} -d {cwd} -- {command}`,
								),
								func(v string) {
									s.cliTerm.draft.CustomHostArgs = v
									s.invalidateCLIPreviewCache()
									s.bumpCLITerm()
								},
							)
						})
						ui.Row().Style(style.Width(style.Fill), style.Justify(style.End), style.Gap(8)).Children(func() {
							lobeBtn(s.pal, "cli-host-extra-save", s.trPairSig("Save & Apply", "保存并应用"), btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.Check(),
								LoadingFn: func() bool {
									_ = rx.cliTermRev.Get()
									return s.cliTerm.saving
								},
							}).OnClick(func() {
								s.saveCLITerminalConfig(s.cliTerm.draft)
							})
						})
					})
				})
			})
		})

		// ── Group 2: Terminal Shell Selector (uniform fixed-size grid, zero checkmark, instant 1-frame switch) ──
		const shellCardH float32 = 38
		s.settingsFlatGroupReactive(s.trPairSig("Terminal launch shell", "终端启动 Shell"), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16, 14, 16), style.Gap(10)).Children(func() {
				ui.Text(s.trPairSig(
					"Applies to newly created CLI Agent tabs, Local Shell tabs, and the bottom session terminal drawer.",
					"适用于终端模式下新建的 Agent 标签页、本地 Shell 标签页，以及会话底部的终端。",
				)).Style(
					style.FontSize(12), style.LineHeight(1.45),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)

				shellsKeyMemo := ui.NewMemo(func() string {
					_ = rx.cliTermRev.Get()
					shCols := 3
					if isNarrow() {
						shCols = 2
					}
					var b strings.Builder
					fmt.Fprintf(&b, "%d:", shCols)
					for _, sh := range s.cliTerm.caps.Shells {
						fmt.Fprintf(&b, "%s=%v|", sh.ID, sh.Available)
					}
					return b.String()
				})

				ui.Dynamic(func() {
					_ = shellsKeyMemo.Get()
					shells := s.cliTerm.caps.Shells
					shCols := 3
					if ui.Untrack(isNarrow) {
						shCols = 2
					}
					ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
						for i := 0; i < len(shells); i += shCols {
							end := min(i+shCols, len(shells))
							rowShells := shells[i:end]
							ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Stretch)).Children(func() {
								for _, shOpt := range rowShells {
									sh := shOpt
									unavailable := !cliShellSelectable(sh)
									selectedFn := func() bool { return draftFn().Shell == sh.ID }
									dimmedFn := func() bool { return unavailable && !selectedFn() }
									nameFn := func() string {
										_ = rx.language.Get()
										if s.isZH() && sh.NameZH != "" {
											return sh.NameZH
										}
										return sh.Name
									}

									pill := ui.ButtonBase().Key("cli-shell-opt-"+sh.ID).Label(nameFn).Disabled(dimmedFn).Style(
										style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(shellCardH),
										style.Overflow(style.Clip), style.Padding(0, 11), style.Gap(7),
										style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start),
										style.BorderWidth(1.5),
										style.Dynamic(func() style.Attr {
											p := s.pal()
											sel := selectedFn()
											dim := dimmedFn()
											if dim {
												return style.Of(
													style.Opacity(0.56),
													style.Cursor(style.CursorNotAllowed),
													style.Background(settingsGlassTint(p, 0.34, 0.28)),
													style.BorderColor(p.BorderSubtle),
												)
											}
											if sel {
												return style.Of(
													style.Cursor(style.CursorPointer),
													style.Background(settingsGlassActivePillBg(p)),
													style.BorderColor(p.Accent),
												)
											}
											return style.Of(
												style.Cursor(style.CursorPointer),
												style.Background(settingsGlassTint(p, 0.34, 0.28)),
												style.BorderColor(p.BorderSubtle),
												style.Hover(
													style.Background(settingsGlassHoverBg(p)),
													style.BorderColor(p.BorderStrong),
												),
											)
										}),
									)

									pill.Children(func() {
										ui.Box().Style(
											style.Width(6), style.Height(6), style.Radius(3),
											style.Background(func() style.Color {
												p := s.pal()
												if dimmedFn() {
													return p.TextSubtle
												}
												if selectedFn() {
													return p.Accent
												}
												return p.Success
											}),
											style.NoShrink(true),
										)
										ui.Text(nameFn).Style(
											style.FontSize(12.5), style.FontWeight(540),
											style.TextColor(func() style.Color {
												p := s.pal()
												if dimmedFn() {
													return p.TextSubtle
												}
												return p.Text
											}),
											style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
										)
										if unavailable {
											ui.Text(s.trPairSig("Not found", "未安装")).Style(
												style.FontSize(10),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true), style.NoShrink(true),
											)
										}
									}).OnClick(func() {
										if unavailable || s.cliTerm.draft.Shell == sh.ID {
											return
										}
										next := s.cliTerm.draft
										next.Shell = sh.ID
										if sh.ID == domain.CLIShellCustom {
											s.cliTerm.draft = domain.NormalizeCLITerminalConfig(next)
											s.cliTerm.caps.Config = s.cliTerm.draft
											s.cliTerm.caps.LaunchPreview = ""
											s.invalidateCLIPreviewCache()
											s.bumpCLITerm()
										} else {
											s.saveCLITerminalConfig(next)
										}
									})
								}
								for k := len(rowShells); k < shCols; k++ {
									ui.Box().Style(
										style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(shellCardH),
										style.Padding(0, 11), style.BorderWidth(1.5), style.BorderColor(style.Transparent),
									)
								}
							})
						}
					})
				})

				// Cached active shell binary path strip (zero syscalls per frame, instant 1-frame update)
				ui.Row().Style(
					style.Width(style.Fill), style.Padding(8, 12), style.Gap(8), style.Radius(8),
					style.Align(style.Center),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.30, 0.24) })),
					style.BorderWidth(1),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				).Children(func() {
					ui.Text(s.trPairSig("Resolved shell:", "当前解析路径：")).Style(
						style.FontSize(11.5), style.FontWeight(560),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true), style.NoShrink(true),
					)
					ui.Text(func() string {
						_ = draftFn()
						if s.cliTerm.cachedShellPath != "" && s.cliTerm.cachedShellPath != s.cliTerm.cachedShellLabel {
							return fmt.Sprintf("%s  (%s)", s.cliTerm.cachedShellLabel, s.cliTerm.cachedShellPath)
						}
						return s.cliTerm.cachedShellLabel
					}).Key("cli-shell-resolved-path").Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
					)
				})

				// Smooth animated disclosure for Custom Shell path + args.
				s.cliAnimatedDisclosure("cli-shell-extra-fold", func() bool { return draftFn().Shell == domain.CLIShellCustom }, func() {
					ui.Column().Style(
						style.Width(style.Fill), style.Padding(12, 14), style.Gap(10), style.Radius(radiusCard),
						style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.36, 0.30) })),
						style.BorderWidth(1),
						style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					).Children(func() {
						ui.Text(s.trPairSig("Custom shell executable path", "自定义 Shell 可执行文件路径")).Style(
							style.FontSize(12), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						s.cliStyledTextField(
							"cli-custom-shell-path",
							customShellPathSig,
							s.trPairSig(
								`e.g. C:\Program Files\PowerShell\7\pwsh.exe or /opt/homebrew/bin/nu`,
								`例如 C:\Program Files\PowerShell\7\pwsh.exe 或 C:\Program Files\Git\bin\bash.exe`,
							),
							func(v string) {
								s.cliTerm.draft.CustomShellPath = v
								s.invalidateCLIPreviewCache()
								s.bumpCLITerm()
							},
						)
						ui.Text(s.trPairSig("Extra startup arguments (optional)", "额外启动参数（可选）")).Style(
							style.FontSize(12), style.FontWeight(600),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
						s.cliStyledTextField(
							"cli-custom-shell-args",
							customShellArgsSig,
							s.trPairSig(`e.g. -NoLogo or -l`, `例如 -NoLogo 或 -l`),
							func(v string) {
								s.cliTerm.draft.CustomShellArgs = v
								s.invalidateCLIPreviewCache()
								s.bumpCLITerm()
							},
						)
						ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
							lobeBtn(s.pal, "cli-shell-extra-save", s.trPairSig("Save Shell", "保存 Shell 设置"), btnOpts{
								Variant: action.Primary,
								Size:    ltheme.Small,
								Icon:    kubai.Check(),
								LoadingFn: func() bool {
									_ = rx.cliTermRev.Get()
									return s.cliTerm.saving
								},
							}).OnClick(func() {
								s.saveCLITerminalConfig(s.cliTerm.draft)
							})
						})
					})
				})
			})
		})

		// ── Group 3: Live Launch Preview & Reset (pure-memory cached, zero syscalls) ──
		s.settingsFlatGroupReactive(s.trPairSig("Launch command preview", "启动命令预览"), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
				ui.Box().Style(
					style.Width(style.Fill), style.Padding(10, 12), style.Radius(radiusControl),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.34, 0.28) })),
					style.BorderWidth(1),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				).Children(func() {
					ui.Text(func() string {
						_ = draftFn()
						return s.cliTerm.cachedLaunchPrev
					}).Key("cli-launch-preview").Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11.5), style.LineHeight(1.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					).Selectable()
				})
				ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
					settingsGlassButton(
						s.pal,
						"cli-term-reset-btn",
						s.trPairSig("Reset to defaults", "恢复默认（内置终端 + 系统默认 Shell）"),
						kubai.RotateCcw(),
						false,
						false,
						false,
						func() { s.saveCLITerminalConfig(domain.DefaultCLITerminalConfig()) },
					)
					ui.Spacer()
					ui.Show(func() bool {
						d := draftFn()
						return strings.TrimSpace(d.CustomHostPath) != "" ||
							strings.TrimSpace(d.CustomShellPath) != "" ||
							strings.TrimSpace(d.TernPath) != ""
					}, func() {
						lobeBtn(s.pal, "cli-term-save-all", s.trPairSig("Save changes", "保存改动"), btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Check(),
							LoadingFn: func() bool {
								_ = rx.cliTermRev.Get()
								return s.cliTerm.saving
							},
						}).OnClick(func() {
							s.saveCLITerminalConfig(s.cliTerm.draft)
						})
					})
				})
			})
		})
	})
}

func (s *desktop) cliStyledTextField(key string, val *ui.Signal[string], placeholder func() string, onChange func(string)) {
	box := ui.Row().Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 10), style.Align(style.Center))
	styleGlassField(box, s.pal, nil)
	box.Children(func() {
		in := glassTextInput(s.pal, val)
		in.Placeholder(placeholder)
		if onChange != nil {
			in.OnChange(func() { onChange(val.Peek()) })
		}
		in.Key(key).Label(placeholder).FocusRing(false).Style(
			style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			style.Grow(1), style.MinWidth(0),
			style.Font(func() string { return s.pal().CodeFont }),
			style.FontSize(12),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
		)
	})
}

func (s *desktop) cliAnimatedDisclosure(key string, open func() bool, content func()) {
	s.animatedDisclosure(key, open, func() bool {
		return s.reduceMotion() || s.pal().InstantTransition
	}, func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(4, 0, 0, 0)).Children(content)
	})
}
