package ui

import (
	"fmt"
	"path/filepath"
	"strings"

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
		return
	}
	if s.cliTerm.loading || (s.cliTerm.loaded && !force) {
		return
	}
	s.cliTerm.loading = true
	s.cliTerm.err = ""
	var out domain.CLITerminalCapabilities
	s.callQuiet("tern.config.get", app.TernConfigGetParams{Force: force}, &out, func(err error) {
		s.cliTerm.loading = false
		s.cliTerm.loaded = true
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		out.Config = domain.NormalizeCLITerminalConfig(out.Config)
		s.cliTerm.caps = out
		s.cliTerm.draft = out.Config
		s.runtimeSettings.CLITerminal = out.Config
		s.settingsDraft.CLITerminal = out.Config
		s.invalidateCLIPreviewCache()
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
		s.pushSaveToast(toastMsg)
		return
	}

	s.cliTerm.saving = true
	var out domain.CLITerminalCapabilities
	s.callQuiet("tern.config.save", clean, &out, func(err error) {
		if seq != s.cliTerm.saveSeq {
			return
		}
		s.cliTerm.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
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
func (s *desktop) settingsCLITerminalPage(c *ui.Context, p palette, narrow bool) {
	s.ensureCLICapsDefaults()
	if !s.cliTerm.loaded && !s.cliTerm.loading && s.connected {
		s.loadCLITerminalConfig(false)
	}
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	draft := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
	s.ensureCLIPreviewCache(draft)

	title := "CLI Terminal"
	subtitle := "Choose the terminal and shell used for CLI agents and customize the built-in terminal."
	refreshLbl := "Rescan"
	if zh {
		title = "CLI 终端与 Shell"
		subtitle = "选择 CLI 使用的终端程序和默认 Shell，调整内置终端的外观。"
		refreshLbl = "重新检测"
	}
	s.settingsPageHeader(c, p, title, subtitle, func() {
		if s.cliTerm.showAppearance {
			settingsGlassButton(c, p, "cli-term-programs", s.trPair("Terminal & shell", "终端与 Shell"), kubai.Terminal(), false, false, false, func() {
				s.cliTerm.showAppearance = false
			})
		} else {
			settingsGlassButton(c, p, "cli-term-appearance", s.trPair("Terminal appearance", "终端外观"), kubai.SlidersHorizontal(), false, false, false, func() {
				s.cliTerm.showAppearance = true
			})
			settingsGlassButton(c, p, "cli-term-refresh-btn", refreshLbl, kubai.RefreshCw(), false, s.cliTerm.loading, false, func() {
				s.loadCLITerminalConfig(true)
			})
		}
	})

	if s.cliTerm.err != "" {
		s.pushErrorToast(s.cliTerm.err)
		s.cliTerm.err = ""
	}

	if s.cliTerm.showAppearance {
		s.settingsTerminalAppearance(c.Key("terminal-appearance"), p)
		return
	}

	// ── Group 1: Managed Terminal Host Program (uniform fixed-size grid, zero checkmark, instant 1-frame switch) ──
	const hostCardH float32 = 94
	hostGroupTitle := "Managed terminal program"
	if zh {
		hostGroupTitle = "托管启动终端程序"
	}
	s.settingsFlatGroup(c, p, hostGroupTitle, func() {
		ui.Column(c).FillWidth().Padding(14, 16, 14, 16).Gap(10).Children(func() {
			hosts := s.cliTerm.caps.Hosts
			cols := 2
			if narrow {
				cols = 1
			}
			for i := 0; i < len(hosts); i += cols {
				end := min(i+cols, len(hosts))
				rowHosts := hosts[i:end]
				ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
					for _, hOpt := range rowHosts {
						h := hOpt
						selected := draft.Host == h.ID
						unavailable := !cliHostSelectable(h)
						dimmed := unavailable && !selected
						name := h.Name
						desc := h.Desc
						if zh {
							if h.NameZH != "" {
								name = h.NameZH
							}
							if h.DescZH != "" {
								desc = h.DescZH
							}
						}

						card := ui.ButtonBase(c.Key("cli-host-opt-"+h.ID)).Label(name).
							Grow(1).Basis(0).MinWidth(0).Height(hostCardH).Clip().
							Padding(11, 13).Gap(5).Radius(radiusCard).
							Column().AlignItems(ui.Start).Justify(ui.Start).
							Disabled(dimmed)
						if dimmed {
							card.Cursor(ui.CursorNotAllowed).Opacity(0.56)
						} else {
							card.Cursor(ui.CursorPointer)
						}
						switch {
						case selected:
							card.Background(settingsGlassActivePillBg(p)).Border(1.5, p.Accent)
						case !dimmed && card.Hovered():
							card.Background(settingsGlassHoverBg(p)).Border(1.5, p.BorderStrong)
						default:
							card.Background(settingsGlassTint(p, 0.34, 0.28)).Border(1.5, p.BorderSubtle)
						}

						titleCol := p.Text
						descCol := p.TextMuted
						if dimmed {
							titleCol = p.TextMuted
							descCol = p.TextSubtle
						}

						card.Children(func() {
							ui.Row(c).FillWidth().Height(20).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
								hostIcon := kubai.Terminal()
								switch h.Kind {
								case "builtin":
									hostIcon = kubai.Sparkles()
								case "tern":
									hostIcon = kubai.Layers()
								default:
									hostIcon = kubai.AppWindow()
								}
								icCol := p.IconMuted
								if selected {
									icCol = p.Accent
								} else if dimmed {
									icCol = p.TextSubtle
								}
								ui.Icon(c, hostIcon).FontSize(14).TextColor(icCol).Shrink(0)
								ui.Text(c, name).FontSize(13).FontWeight(620).TextColor(titleCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)

								badgeTxt, badgeCol, badgeBg := "Detected", p.Success, p.SuccessSurface
								switch {
								case h.ID == domain.CLITermHostBuiltin:
									badgeTxt = "Built-in"
									if zh {
										badgeTxt = "内置"
									}
									badgeCol, badgeBg = p.Accent, p.AccentSurface
								case h.ID == domain.CLITermHostCustom:
									badgeTxt = "Custom"
									if zh {
										badgeTxt = "自定义"
									}
									badgeCol, badgeBg = p.TextMuted, p.Surface
								case h.Available:
									if zh {
										badgeTxt = "已检测"
									}
								default:
									badgeTxt = "Not found"
									if zh {
										badgeTxt = "未安装"
									}
									badgeCol, badgeBg = p.TextSubtle, p.Surface
								}
								ui.Box(c).Height(19).Padding(0, 7).Radius(999).Center().Shrink(0).
									Background(badgeBg).Border(1, badgeCol.Alpha(0.28)).Children(func() {
									ui.Text(c, badgeTxt).FontSize(10).FontWeight(580).TextColor(badgeCol).SingleLine()
								})
							})
							if desc != "" {
								ui.Text(c, desc).FontSize(11.5).LineHeight(1.38).TextColor(descCol).Grow(1).MinHeight(0)
							}
							if h.Path != "" && h.Path != "embedded" {
								ui.Text(c, h.Path).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").FillWidth().Shrink(0)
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
								if h.ID == domain.CLITermHostTern && h.Available {
									s.saveCLITerminalConfig(s.cliTerm.draft)
								}
							} else {
								s.saveCLITerminalConfig(next)
							}
						})
					}
					for k := len(rowHosts); k < cols; k++ {
						ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(hostCardH).
							Padding(11, 13).Border(1.5, ui.Transparent)
					}
				})
			}

			// Smooth animated disclosure for Tern custom path or Custom terminal executable & args template.
			showHostConfig := draft.Host == domain.CLITermHostCustom || draft.Host == domain.CLITermHostTern
			s.cliAnimatedDisclosure(c, p, "cli-host-extra-fold", showHostConfig, reduceMotion, func() {
				ui.Column(c).FillWidth().Padding(12, 14).Gap(10).Radius(radiusCard).
					Background(settingsGlassTint(p, 0.36, 0.30)).Border(1, p.BorderSubtle).Children(func() {
					if draft.Host == domain.CLITermHostTern {
						lbl := "Custom tern executable path (optional)"
						ph := "Leave empty to auto-detect from PATH or %LOCALAPPDATA%\\Programs\\Tern"
						if zh {
							lbl = "自定义 tern 可执行文件路径（可选）"
							ph = "留空自动从 PATH 或本机默认安装目录检测"
						}
						ui.Text(c, lbl).FontSize(12).FontWeight(600).TextColor(p.Text)
						s.cliStyledTextField(c, p, "cli-tern-path-in", &s.cliTerm.draft.TernPath, ph)
					} else {
						exeLbl := "Custom terminal executable path"
						exePH := `e.g. C:\Program Files\WezTerm\wezterm.exe or /Applications/Ghostty.app/Contents/MacOS/ghostty`
						argsLbl := "Launch arguments template (supports {cwd}, {shell}, {command}, {title})"
						argsPH := `e.g. start --cwd {cwd} -- {command}`
						if zh {
							exeLbl = "自定义托管终端可执行文件路径"
							exePH = `例如 C:\Program Files\WezTerm\wezterm.exe 或 wt.exe`
							argsLbl = "启动参数模板（支持占位符：{cwd}、{shell}、{command}、{title}）"
							argsPH = `例如 -w 0 new-tab --title {title} -d {cwd} -- {command}`
						}
						ui.Text(c, exeLbl).FontSize(12).FontWeight(600).TextColor(p.Text)
						s.cliStyledTextField(c, p, "cli-custom-host-path", &s.cliTerm.draft.CustomHostPath, exePH)
						ui.Text(c, argsLbl).FontSize(12).FontWeight(600).TextColor(p.Text)
						s.cliStyledTextField(c, p, "cli-custom-host-args", &s.cliTerm.draft.CustomHostArgs, argsPH)
					}
					ui.Row(c).FillWidth().Justify(ui.End).Gap(8).Children(func() {
						saveLbl := "Save & Apply"
						if zh {
							saveLbl = "保存并应用"
						}
						lobeBtn(c, p, "cli-host-extra-save", saveLbl, btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Check(),
							Loading: s.cliTerm.saving,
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
	shellGroupTitle := "Terminal launch shell"
	if zh {
		shellGroupTitle = "终端启动 Shell"
	}
	s.settingsFlatGroup(c, p, shellGroupTitle, func() {
		ui.Column(c).FillWidth().Padding(14, 16, 14, 16).Gap(10).Children(func() {
			hint := "Applies to newly created CLI Agent tabs, Local Shell tabs, and the bottom session terminal drawer."
			if zh {
				hint = "适用于终端模式下新建的 Agent 标签页、本地 Shell 标签页，以及会话底部的终端。"
			}
			ui.Text(c, hint).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)

			shells := s.cliTerm.caps.Shells
			shCols := 3
			if narrow {
				shCols = 2
			}
			ui.Column(c).FillWidth().Gap(8).Children(func() {
				for i := 0; i < len(shells); i += shCols {
					end := min(i+shCols, len(shells))
					rowShells := shells[i:end]
					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Stretch).Children(func() {
						for _, shOpt := range rowShells {
							sh := shOpt
							selected := draft.Shell == sh.ID
							unavailable := !cliShellSelectable(sh)
							dimmed := unavailable && !selected
							name := sh.Name
							if zh && sh.NameZH != "" {
								name = sh.NameZH
							}
							pill := ui.ButtonBase(c.Key("cli-shell-opt-"+sh.ID)).Label(name).
								Grow(1).Basis(0).MinWidth(0).Height(shellCardH).Clip().
								Padding(0, 11).Gap(7).Radius(radiusControl).AlignItems(ui.Center).Justify(ui.Start).
								Disabled(dimmed)
							if dimmed {
								pill.Cursor(ui.CursorNotAllowed).Opacity(0.56)
							} else {
								pill.Cursor(ui.CursorPointer)
							}
							switch {
							case selected:
								pill.Background(settingsGlassActivePillBg(p)).Border(1.5, p.Accent)
							case !dimmed && pill.Hovered():
								pill.Background(settingsGlassHoverBg(p)).Border(1.5, p.BorderStrong)
							default:
								pill.Background(settingsGlassTint(p, 0.34, 0.28)).Border(1.5, p.BorderSubtle)
							}
							pill.Children(func() {
								dotCol := p.Success
								txtCol := p.Text
								if dimmed {
									dotCol = p.TextSubtle
									txtCol = p.TextSubtle
								} else if selected {
									dotCol = p.Accent
								}
								ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
								ui.Text(c, name).FontSize(12.5).FontWeight(540).TextColor(txtCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if unavailable {
									lbl := "Not found"
									if zh {
										lbl = "未安装"
									}
									ui.Text(c, lbl).FontSize(10).TextColor(p.TextSubtle).SingleLine().Shrink(0)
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
								} else {
									s.saveCLITerminalConfig(next)
								}
							})
						}
						for k := len(rowShells); k < shCols; k++ {
							ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(shellCardH).
								Padding(0, 11).Border(1.5, ui.Transparent)
						}
					})
				}
			})

			// Cached active shell binary path strip (zero syscalls per frame, instant 1-frame update)
			ui.Row(c).FillWidth().Padding(8, 12).Gap(8).Radius(8).AlignItems(ui.Center).
				Background(settingsGlassTint(p, 0.30, 0.24)).Border(1, p.BorderSubtle).Children(func() {
				lbl := "Resolved shell:"
				if zh {
					lbl = "当前解析路径："
				}
				ui.Text(c, lbl).FontSize(11.5).FontWeight(560).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				resolvedText := s.cliTerm.cachedShellLabel
				if s.cliTerm.cachedShellPath != "" && s.cliTerm.cachedShellPath != s.cliTerm.cachedShellLabel {
					resolvedText = fmt.Sprintf("%s  (%s)", s.cliTerm.cachedShellLabel, s.cliTerm.cachedShellPath)
				}
				ui.Text(c.Key("cli-shell-resolved-path"), resolvedText).
					Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			})

			// Smooth animated disclosure for Custom Shell path + args.
			s.cliAnimatedDisclosure(c, p, "cli-shell-extra-fold", draft.Shell == domain.CLIShellCustom, reduceMotion, func() {
				ui.Column(c).FillWidth().Padding(12, 14).Gap(10).Radius(radiusCard).
					Background(settingsGlassTint(p, 0.36, 0.30)).Border(1, p.BorderSubtle).Children(func() {
					pLbl := "Custom shell executable path"
					pPH := `e.g. C:\Program Files\PowerShell\7\pwsh.exe or /opt/homebrew/bin/nu`
					aLbl := "Extra startup arguments (optional)"
					aPH := `e.g. -NoLogo or -l`
					if zh {
						pLbl = "自定义 Shell 可执行文件路径"
						pPH = `例如 C:\Program Files\PowerShell\7\pwsh.exe 或 C:\Program Files\Git\bin\bash.exe`
						aLbl = "额外启动参数（可选）"
						aPH = `例如 -NoLogo 或 -l`
					}
					ui.Text(c, pLbl).FontSize(12).FontWeight(600).TextColor(p.Text)
					s.cliStyledTextField(c, p, "cli-custom-shell-path", &s.cliTerm.draft.CustomShellPath, pPH)
					ui.Text(c, aLbl).FontSize(12).FontWeight(600).TextColor(p.Text)
					s.cliStyledTextField(c, p, "cli-custom-shell-args", &s.cliTerm.draft.CustomShellArgs, aPH)
					ui.Row(c).FillWidth().Justify(ui.End).Children(func() {
						saveLbl := "Save Shell"
						if zh {
							saveLbl = "保存 Shell 设置"
						}
						lobeBtn(c, p, "cli-shell-extra-save", saveLbl, btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Check(),
							Loading: s.cliTerm.saving,
						}).OnClick(func() {
							s.saveCLITerminalConfig(s.cliTerm.draft)
						})
					})
				})
			})
		})
	})

	// ── Group 3: Live Launch Preview & Reset (pure-memory cached, zero syscalls) ──
	prevTitle := "Launch command preview"
	if zh {
		prevTitle = "启动命令预览"
	}
	s.settingsFlatGroup(c, p, prevTitle, func() {
		ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
			ui.Box(c).FillWidth().Padding(10, 12).Radius(radiusControl).
				Background(settingsGlassTint(p, 0.34, 0.28)).Border(1, p.BorderSubtle).Children(func() {
				ui.Text(c.Key("cli-launch-preview"), s.cliTerm.cachedLaunchPrev).
					Font(p.CodeFont).FontSize(11.5).LineHeight(1.5).TextColor(p.Text).Selectable()
			})
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				resetLbl := "Reset to defaults"
				if zh {
					resetLbl = "恢复默认（内置终端 + 系统默认 Shell）"
				}
				settingsGlassButton(c, p, "cli-term-reset-btn", resetLbl, kubai.RotateCcw(), false, false, false, func() {
					s.saveCLITerminalConfig(domain.DefaultCLITerminalConfig())
				})
				ui.Spacer(c)
				if strings.TrimSpace(s.cliTerm.draft.CustomHostPath) != "" ||
					strings.TrimSpace(s.cliTerm.draft.CustomShellPath) != "" ||
					strings.TrimSpace(s.cliTerm.draft.TernPath) != "" {
					saveLbl := "Save changes"
					if zh {
						saveLbl = "保存改动"
					}
					lobeBtn(c, p, "cli-term-save-all", saveLbl, btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    kubai.Check(),
						Loading: s.cliTerm.saving,
					}).OnClick(func() {
						s.saveCLITerminalConfig(s.cliTerm.draft)
					})
				}
			})
		})
	})
}

func (s *desktop) cliStyledTextField(c *ui.Context, p palette, key string, val *string, placeholder string) {
	box := ui.Row(c).FillWidth().Height(32).Padding(0, 10).AlignItems(ui.Center)
	styleGlassField(box, p, false)
	box.Children(func() {
		glassTextInput(c.Key(key), p, val).
			Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
			Label(placeholder).Grow(1).MinWidth(0).Font(p.CodeFont).FontSize(12).TextColor(p.Text).FocusRing(false)
	})
}

func (s *desktop) cliAnimatedDisclosure(c *ui.Context, p palette, key string, open, reduceMotion bool, content func()) {
	s.animatedDisclosure(c, key, open, reduceMotion || p.Transition.Duration < 0, func() {
		ui.Column(c).FillWidth().Padding(4, 0, 0, 0).Children(content)
	})
}
