package ui

import (
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"vortex/internal/app"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func cliLogoID(agentKind string) string {
	switch strings.ToLower(strings.TrimSpace(agentKind)) {
	case "agy", "antigravity":
		return "antigravity"
	default:
		return strings.ToLower(strings.TrimSpace(agentKind))
	}
}

func cliAgentDisplayName(agentKind string, zh bool) string {
	switch strings.ToLower(strings.TrimSpace(agentKind)) {
	case "claude":
		return "Claude Code"
	case "codex":
		return "OpenAI Codex"
	case "agy", "antigravity":
		return "Antigravity (AGY)"
	default:
		if zh {
			return "本地终端 (Shell)"
		}
		return "Local Shell"
	}
}

// anyOverlayOverWebView reports whether a native GPU-rendered popover, modal, or drawer is open.
// On Linux GTK/Wayland, native WebKitWebView child widgets render above GPU overlays; stepping aside
// while a menu/drawer is open ensures dropdowns and drawers are never occluded or unclickable.
func (s *desktop) anyOverlayOverWebView() bool {
	return s.settings || s.paletteOpen || s.picker.open || s.narrowSidebarDrawerOpen ||
		s.workbench.topProjMenuOpen || s.workbench.dagTplMenuOpen || s.workbench.dagAgentMenuOpen
}

// workbenchBackButton renders an unmistakable `← 返回对话 / 返回终端` exit button on Board & DAG views.
func (s *desktop) workbenchBackButton(c *ui.Context, p palette, key string) {
	lbl := "Back"
	if s.isZH() {
		if s.workbench.cliMode {
			lbl = "返回终端"
		} else {
			lbl = "返回对话"
		}
	}
	btn := ui.ButtonBase(c.Key(key)).Label(lbl).
		Height(28).Padding(0, 9).Gap(4).Radius(7.5).AlignItems(ui.Center).Shrink(0).
		Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer)
	if btn.Hovered() {
		btn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.55))
	}
	btn.Children(func() {
		ui.Icon(c, lucide.ArrowLeft()).FontSize(12.5).TextColor(p.Text).Shrink(0)
		ui.Text(c, lbl).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
	}).OnClick(func() {
		s.setWorkbenchMode(s.activeBaseMode())
	})
}

func (s *desktop) renderWorkbenchModeStage(c *ui.Context, p palette) {
	switch s.workbench.mode {
	case workbenchBoard:
		s.taskBoardStage(c, p)
	case workbenchCLI:
		s.ternCLIStage(c, p)
	case workbenchDAG:
		s.dagWorkflowStage(c, p)
	}
}

func (s *desktop) refreshTernStatus() {
	if s.writes == nil || !s.connected || s.workbench.ternLoading {
		return
	}
	s.workbench.ternLoading = true
	var out app.TernStatus
	s.callQuiet("tern.status", struct{}{}, &out, func(err error) {
		s.workbench.ternLoading = false
		s.workbench.ternLoaded = true
		if err != nil {
			s.workbench.ternStatus.Diagnostic = err.Error()
			return
		}
		s.workbench.ternStatus = out
		if out.LastSpawnedBlockID != "" && out.LastSpawnedBlockID != s.workbench.lastSeenSpawnBlk {
			s.workbench.lastSeenSpawnBlk = out.LastSpawnedBlockID
			s.workbench.activeBlockID = out.LastSpawnedBlockID
		}
		if len(out.Tabs) > 0 {
			hasActive := false
			for _, tb := range out.Tabs {
				if tb.BlockID == s.workbench.activeBlockID {
					hasActive = true
					break
				}
			}
			if !hasActive {
				s.workbench.activeBlockID = out.Tabs[0].BlockID
				for _, tb := range out.Tabs {
					if tb.Shown {
						s.workbench.activeBlockID = tb.BlockID
						break
					}
				}
			}
			s.refreshActiveTernPreview()
		}
	})
}

func (s *desktop) refreshActiveTernPreview() {
	if s.writes == nil || !s.connected || s.workbench.activeBlockID == "" {
		return
	}
	var capRes app.TernCaptureResult
	s.callQuiet("tern.capture", app.TernBlockParams{
		BlockID:    s.workbench.activeBlockID,
		Scrollback: false,
	}, &capRes, func(err error) {
		if err == nil {
			s.workbench.activeCaptText = capRes.Text
		}
	})
}

func (s *desktop) selectTernTab(tb app.TernTab) {
	s.workbench.composingCLI = false
	s.workbench.activeBlockID = tb.BlockID
	if s.writes != nil && s.connected {
		s.callQuiet("tern.focus", app.TernBlockParams{BlockID: tb.BlockID}, nil, func(error) {
			s.refreshActiveTernPreview()
		})
	}
}

func (s *desktop) spawnTernAgentTab(agentKind, name, initialPrompt string) {
	prompt := strings.TrimSpace(initialPrompt)
	if strings.TrimSpace(name) == "" {
		if prompt != "" {
			short := prompt
			if utf8.RuneCountInString(short) > 14 {
				r := []rune(short)
				short = string(r[:14]) + "…"
			}
			name = fmt.Sprintf("%s · %s", strings.ToUpper(agentKind), short)
		} else {
			name = fmt.Sprintf("%s CLI", strings.ToUpper(agentKind))
		}
	}
	s.workbench.composingCLI = false
	if s.writes == nil {
		id := fmt.Sprintf("mock-%d", len(s.workbench.ternStatus.Tabs)+1)
		tb := app.TernTab{
			BlockID:   id,
			Title:     name,
			AgentKind: agentKind,
			Live:      true,
		}
		s.workbench.ternStatus.Tabs = append(s.workbench.ternStatus.Tabs, tb)
		s.workbench.activeBlockID = id
		if prompt != "" {
			s.workbench.activeCaptText = fmt.Sprintf("[%s] %s\n> %s", strings.ToUpper(agentKind), name, prompt)
		}
		return
	}
	var created app.TernTab
	s.call("tern.spawn", app.TernSpawnParams{
		ProjectID:     s.activeBoardProjectID(),
		Name:          name,
		AgentKind:     agentKind,
		InitialPrompt: prompt,
	}, &created, func(err error) {
		if err == nil && created.BlockID != "" {
			s.workbench.composingCLI = false
			s.workbench.lastSeenSpawnBlk = created.BlockID
			s.workbench.activeBlockID = created.BlockID
			s.refreshTernStatus()
		}
	})
}

func (s *desktop) submitCLICompose() {
	if !s.connected {
		return
	}
	ag := s.workbench.cliAgent
	if ag == "" {
		ag = "claude"
	}
	prompt := strings.TrimSpace(s.workbench.cliPromptDraft)
	s.workbench.cliPromptDraft = ""
	s.spawnTernAgentTab(ag, "", prompt)
}

func (s *desktop) sendTernInputTo(blockID, kind, value string) {
	if blockID == "" {
		return
	}
	if s.writes == nil {
		s.workbench.activeCaptText += "\n> " + value
		return
	}
	s.callQuiet("tern.send", app.TernSendParams{
		BlockID: blockID,
		Kind:    kind,
		Value:   value,
	}, nil, func(err error) {
		if err == nil && blockID == s.workbench.activeBlockID {
			s.refreshActiveTernPreview()
		}
	})
}

func (s *desktop) ternTabContextMenu(c *ui.Context, p palette, target ui.Element, tb app.TernTab) {
	openLbl, approveLbl, ctrlcLbl, closeLbl := "Open in Browser", "Approve (y + Enter)", "Interrupt (Ctrl+C)", "Close Tab"
	if s.isZH() {
		openLbl = "在浏览器中打开"
		approveLbl = "同意放行 (y + Enter)"
		ctrlcLbl = "发送中断 (Ctrl+C)"
		closeLbl = "关闭标签"
	}
	extURL := s.workbench.ternStatus.WebGPUURL
	if extURL == "" {
		extURL = tb.PortalURL
	}
	items := []overlay.MenuItem{
		{Key: "open-browser", Label: openLbl, Icon: lucide.ExternalLink(), Disabled: extURL == ""},
		{Divider: true},
		{Key: "approve-y", Label: approveLbl, Icon: lucide.Check()},
		{Key: "ctrl-c", Label: ctrlcLbl, Icon: lucide.Square()},
		{Divider: true},
		{Key: "close-tab", Label: closeLbl, Icon: lucide.Trash2()},
	}
	switch liquidContextMenu(c, target, items, p, s.themeWave.active) {
	case "open-browser":
		openExternalURL(extURL)
	case "approve-y":
		s.sendTernInputTo(tb.BlockID, "text", "y\n")
	case "ctrl-c":
		s.sendTernInputTo(tb.BlockID, "keys", "ctrl+c")
	case "close-tab":
		s.closeTernTab(tb.BlockID)
	}
}

func (s *desktop) closeTernTab(blockID string) {
	if s.writes == nil {
		var kept []app.TernTab
		for _, tb := range s.workbench.ternStatus.Tabs {
			if tb.BlockID != blockID {
				kept = append(kept, tb)
			}
		}
		s.workbench.ternStatus.Tabs = kept
		if s.workbench.activeBlockID == blockID {
			s.workbench.activeBlockID = ""
			if len(kept) > 0 {
				s.workbench.activeBlockID = kept[0].BlockID
			}
		}
		return
	}
	s.call("tern.close", app.TernBlockParams{BlockID: blockID}, nil, func(err error) {
		if err == nil {
			if s.workbench.activeBlockID == blockID {
				s.workbench.activeBlockID = ""
			}
			s.refreshTernStatus()
		}
	})
}

func (s *desktop) syncTernWebView(targetURL string) *mygo.WebView {
	if s.win == nil || targetURL == "" {
		return nil
	}
	if s.workbench.ternWebView == nil || s.workbench.ternWebView.IsDestroyed() {
		wv, err := s.win.NewWebView(mygo.WebViewOptions{
			URL:             targetURL,
			BackgroundColor: "light-dark(#161925, #0f111a)",
			Page: mygo.PageOptions{
				Untrusted: true,
			},
		})
		if err != nil {
			return nil
		}
		s.workbench.ternWebView = wv
		s.workbench.ternWebViewURL = targetURL
		return wv
	}
	if s.workbench.ternWebViewURL != targetURL {
		s.workbench.ternWebViewURL = targetURL
		_ = s.workbench.ternWebView.Page().LoadURL(targetURL)
	}
	return s.workbench.ternWebView
}

// ternCLIStage replaces the main UI conversation island with the Multi-Tab Agent CLI Workbench.
// Each persistent Tern Agent has its own tab for live inspection and human confirmation.
func (s *desktop) ternCLIStage(c *ui.Context, p palette) {
	if !s.workbench.ternLoaded && !s.workbench.ternLoading {
		s.refreshTernStatus()
	}
	st := s.workbench.ternStatus
	var activeTab *app.TernTab
	for i := range st.Tabs {
		if st.Tabs[i].BlockID == s.workbench.activeBlockID {
			activeTab = &st.Tabs[i]
			break
		}
	}
	if activeTab == nil && len(st.Tabs) > 0 {
		activeTab = &st.Tabs[0]
		s.workbench.activeBlockID = activeTab.BlockID
	}

	ui.Column(c.Key("wb-tern-cli-stage")).Fill().MinWidth(0).MinHeight(0).Children(func() {
		if activeTab == nil || s.workbench.composingCLI {
			s.cliComposeStage(c, p, activeTab)
			return
		}

		// ── Slim Active-Agent Sub-Header (mirrors GUI conversation island header; zero duplicate tab/spawn controls) ──
		hdrRow := ui.Row(c.Key("tern-active-hdr")).FillWidth().Height(38).Padding(0, 16).Gap(8).
			AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
		hdrRow.Children(func() {
			dot := p.TextSubtle
			if activeTab.Live {
				dot = p.Success
			}
			ui.Box(c).Size(7, 7).Radius(3.5).Background(dot).Shrink(0)
			if activeTab.AgentKind != "shell" {
				runtimeLogo(c, cliLogoID(activeTab.AgentKind), 13)
			} else {
				ui.Icon(c, lucide.Terminal()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
			}
			ui.Text(c, activeTab.Title).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
			ui.Spacer(c)
			hintTxt := "Click terminal to type directly · Right-click tab for actions"
			if s.isZH() {
				hintTxt = "点击下方终端直接输入对话 · 右键标签可放行/中断/关闭"
			}
			ui.Text(c, hintTxt).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
			if activeTab.Cwd != "" {
				ui.Box(c).Width(1).Height(11).Background(p.BorderSubtle).Shrink(0)
				ui.Text(c, activeTab.Cwd).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(240)
			}
		})
		s.ternTabContextMenu(c, p, hdrRow, *activeTab)

		themeMode := "light"
		if p.Dark {
			themeMode = "dark"
		}
		targetURL := activeTab.PortalURL
		if targetURL != "" {
			targetURL += "&theme=" + themeMode
		}

		if !s.anyOverlayOverWebView() {
			if wv := s.syncTernWebView(targetURL); wv != nil {
				ui.WebView(c.Key("tern-agent-webview"), wv).Grow(1).FillWidth().MinHeight(0)
				return
			}
		}
		// Native preview fallback (used in headless unit tests, before portal URL resolves, or while native menu is open)
		ui.Scroll(c.Key("tern-headless-preview")).Grow(1).FillWidth().MinHeight(0).
			Background(ui.Hex("#0F111A")).Padding(14, 16).Children(func() {
			preview := s.workbench.activeCaptText
			if strings.TrimSpace(preview) == "" {
				preview = fmt.Sprintf("[%s] %s (%s)\nWaiting for live Tern frame…", strings.ToUpper(activeTab.AgentKind), activeTab.Title, activeTab.BlockID)
			}
			ui.Text(c, preview).Font(p.CodeFont).FontSize(12.5).LineHeight(1.48).TextColor(ui.Hex("#E4E7F2")).Selectable()
		})
	})
}

// cliComposeStage mirrors GUI mode's `newSessionCanvas`: a centered, unmistakable Agent CLI
// Launchpad where users pick Claude Code / Codex / AGY and type their first prompt (or click
// once to jump straight into the interactive CLI terminal).
func (s *desktop) cliComposeStage(c *ui.Context, p palette, existingTab *app.TernTab) {
	if len(s.snapshot.Projects) == 0 {
		s.empty(c, p, s.tr("Open a local project"),
			s.tr("Choose a local folder or Git repository to start working."),
			s.tr("Open project"), s.pickProject)
		return
	}
	if s.workbench.cliAgent == "" {
		s.workbench.cliAgent = "claude"
	}
	projID := s.activeBoardProjectID()
	proj := s.projectFor(projID)
	zh := s.isZH()
	chosenAgentName := cliAgentDisplayName(s.workbench.cliAgent, zh)

	ui.Scroll(c.Key("cli-compose-scroll")).Grow(1).FillWidth().MinHeight(0).Children(func() {
		ui.Column(c).FillWidth().MinHeight(520).Center().Padding(28, 24, 48, 24).Children(func() {
			ui.Column(c).MaxWidth(680).FillWidth().Gap(16).AlignItems(ui.Center).Children(func() {
				if existingTab != nil {
					ui.Row(c).FillWidth().Children(func() {
						backLbl := fmt.Sprintf("← Back to %s", existingTab.Title)
						if zh {
							backLbl = fmt.Sprintf("← 返回正在运行的终端：%s", existingTab.Title)
						}
						backBtn := ui.ButtonBase(c.Key("cli-compose-back")).Label(backLbl).
							Height(26).Padding(0, 10).Radius(7).AlignItems(ui.Center).
							Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
						if backBtn.Hovered() {
							backBtn.Background(p.SurfaceHover).BorderColor(p.Border)
						}
						backBtn.Children(func() {
							ui.Text(c, backLbl).FontSize(11.5).FontWeight(550).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
						}).OnClick(func() {
							s.workbench.composingCLI = false
						})
					})
				}

				// 1. Hero Headline + Project Switcher (1:1 mental model with UI Mode)
				ui.Column(c).Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
						if proj.Name != "" {
							projectBadge(c, proj, p.Dark, 34)
						} else {
							vortexBrandMark(c, p, 34)
						}
						if s.workbench.cliAgent != "shell" {
							agentTileBadge(c, cliLogoID(s.workbench.cliAgent), p.Dark, 38, true)
						} else {
							ui.Box(c).Size(38, 38).Radius(11).Center().Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
								ui.Icon(c, lucide.Terminal()).FontSize(18).TextColor(p.Accent)
							})
						}
					})

					headline := fmt.Sprintf("Start a CLI Agent in %s", proj.Name)
					subline := "Pick an Agent below, type your first task and press Enter — or click Start to enter the interactive CLI directly."
					if zh {
						if proj.Name != "" {
							headline = fmt.Sprintf("在 %s 启动哪个 CLI Agent？", proj.Name)
						} else {
							headline = "选择 CLI Agent 开始终端对话"
						}
						subline = "和 UI 模式一样：选好 Agent 后直接输入第一句话回车开聊，或留空一键进入原生交互式终端。"
					}
					ui.Text(c, headline).FontSize(23).FontWeight(650).TextColor(p.Text).TextAlign(ui.Center)
					ui.Text(c, subline).FontSize(12.5).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)

					// Always render the project switcher + Add Project button (even when only 1 project exists),
					// matching GUI mode's `newSessionCanvas` 1:1.
					swBtn := ui.ButtonBase(c.Key("cli-proj-switch")).Label(s.tr("Switch project")).
						Height(26).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).
						Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer).Transition(p.Transition)
					if swBtn.Hovered() || s.workbench.cliProjMenuOpen {
						swBtn.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					swBtn.Children(func() {
						ui.Text(c, s.tr("Switch project")).FontSize(12).FontWeight(500).TextColor(p.TextMuted).SingleLine()
						ui.Icon(c, lucide.ChevronDown()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
					})
					liquidPopover(c, "cli-proj-switch-pop", swBtn, &s.workbench.cliProjMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
						ui.Column(c).Width(312).Gap(3).Children(func() {
							ui.Row(c).FillWidth().Padding(2, 6, 4, 8).AlignItems(ui.Center).Children(func() {
								ui.Text(c, s.tr("Projects")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).Grow(1)
								addRow := ui.ButtonBase(c.Key("cli-proj-pop-add")).Label(s.tr("Add project")).
									Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								if addRow.Hovered() {
									addRow.Background(p.SurfaceHover)
								}
								addRow.Children(func() {
									ui.Icon(c, lucide.FolderPlus()).FontSize(12).TextColor(p.Accent).Shrink(0)
									ui.Text(c, s.tr("Add project")).FontSize(11.5).FontWeight(550).TextColor(p.Accent).SingleLine()
								}).OnClick(func() {
									s.workbench.cliProjMenuOpen = false
									s.pickProject()
								})
							})
							ui.Scroll(c.Key("cli-proj-pop-scroll")).MaxHeight(240).FillWidth().Children(func() {
								ui.Column(c).FillWidth().Gap(2).Children(func() {
									for _, pr := range s.sortedVisibleProjects() {
										item := pr
										sel := item.ID == projID
										row := ui.ButtonBase(c.Key("cli-proj-opt-" + item.ID)).Label(item.Name).
											FillWidth().Padding(7, 8).Gap(9).Radius(8).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
										if sel {
											row.Background(p.SidebarRowSelected)
										} else if row.Hovered() {
											row.Background(p.SurfaceHover)
										}
										row.Children(func() {
											projectBadge(c, item, p.Dark, 18)
											ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
												fw := 500
												if sel {
													fw = 620
												}
												ui.Text(c, item.Name).FontSize(12.5).FontWeight(fw).TextColor(p.Text).SingleLine().Ellipsis("…")
												if item.Path != "" {
													ui.Text(c, item.Path).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
												}
											})
											if sel {
												ui.Icon(c, lucide.Check()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
											}
										}).OnClick(func() {
											s.selectWorkbenchProject(item.ID)
											s.workbench.cliProjMenuOpen = false
										})
									}
								})
							})
						})
					})
				})

				// 2. Visual Agent Cards (1-click choose Claude Code / Codex / AGY / Shell)
				type cliAgentSpec struct {
					key  string
					name string
					desc string
				}
				specs := []cliAgentSpec{
					{"claude", "Claude Code", "主力架构与深度编码"},
					{"codex", "OpenAI Codex", "沙盒验证与测试实现"},
					{"agy", "Antigravity (AGY)", "多模态与全局任务规划"},
					{"shell", "本地终端 (Shell)", "原生交互式命令行"},
				}
				if !zh {
					specs = []cliAgentSpec{
						{"claude", "Claude Code", "Architecture & deep coding"},
						{"codex", "OpenAI Codex", "Sandboxed execution & tests"},
						{"agy", "Antigravity (AGY)", "Multimodal & planning"},
						{"shell", "Local Shell", "Interactive login shell"},
					}
				}
				ui.Row(c.Key("cli-agent-cards-row")).FillWidth().Gap(8).Children(func() {
					for _, sp := range specs {
						spec := sp
						selected := s.workbench.cliAgent == spec.key
						card := ui.ButtonBase(c.Key("cli-pick-agent-" + spec.key)).Label(spec.name).
							Grow(1).Basis(0).Padding(11, 10).Gap(6).Radius(11).Column().AlignItems(ui.Start).
							Cursor(ui.CursorPointer).Transition(p.Transition)
						switch {
						case selected:
							card.Background(p.SurfaceRaised).Border(1.5, p.Accent)
						case card.Hovered():
							card.Background(p.SurfaceHover).Border(1, p.BorderStrong)
						default:
							card.Background(p.Surface).Border(1, p.BorderSubtle)
						}
						card.Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
								if spec.key != "shell" {
									agentTileBadge(c, cliLogoID(spec.key), p.Dark, 26, selected)
								} else {
									ui.Box(c).Size(26, 26).Radius(8).Center().Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
										ui.Icon(c, lucide.Terminal()).FontSize(13).TextColor(p.TextMuted)
									})
								}
								ui.Spacer(c)
								if selected {
									ui.Icon(c, lucide.Check()).FontSize(13).TextColor(p.Accent)
								}
							})
							ui.Text(c, spec.name).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…")
							ui.Text(c, spec.desc).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
						}).OnClick(func() {
							s.workbench.cliAgent = spec.key
							s.workbench.cliPromptFocus = true
						})
					}
				})

				// 3. Direct Prompt Composer Card (works BOTH with a first prompt OR empty 1-click TUI launch)
				cardRad := float32(13)
				compCard := ui.Column(c.Key("cli-compose-card")).FillWidth().Gap(10).Padding(13, 15, 11, 15).Radius(cardRad)
				paintComposerChrome(compCard, p, compCard.FocusWithin(), false, cardRad, false)
				compCard.Children(func() {
					ph := fmt.Sprintf("Ask %s anything (Enter to launch & send, or leave empty to open interactive CLI)…", chosenAgentName)
					if zh {
						ph = fmt.Sprintf("直接给 %s 输入任务或问题（按 Enter 启动终端并立即发送；留空点右下角可直接进入交互终端）…", chosenAgentName)
					}
					in := ui.TextAreaBase(c.Key("cli-compose-input"), &s.workbench.cliPromptDraft).
						Placeholder(ph).PlaceholderColor(p.TextSubtle).
						Label("CLI Initial Prompt").FillWidth().Lines(2, 6).Padding(2, 0).
						FontSize(p.ChatFontSize).LineHeight(1.52).TextColor(p.Text).FocusRing(false).
						OnTextKey(func(key ui.TextKey) bool {
							if key.Key == ui.KeyEnter && (key.Mods == 0 || key.Mods == ui.Cmd) && s.connected {
								s.workbench.cliPromptDraft = key.Text()
								s.submitCLICompose()
								return true
							}
							return false
						})
					if s.workbench.cliPromptFocus {
						s.workbench.cliPromptFocus = false
						in.Focus()
					}

					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
						dagQuick := "Multi-Agent DAG Flow →"
						boardQuick := "Pick from Task Board →"
						if zh {
							dagQuick = "用 DAG 编排多 Agent 协作 →"
							boardQuick = "从任务看板选任务 →"
						}
						lobeBtn(c, p, "cli-jump-dag", dagQuick, btnOpts{
							Variant: action.Text,
							Size:    ltheme.Small,
							Icon:    lucide.GitFork(),
						}).OnClick(func() { s.setWorkbenchMode(workbenchDAG) })

						lobeBtn(c, p, "cli-jump-board", boardQuick, btnOpts{
							Variant: action.Text,
							Size:    ltheme.Small,
							Icon:    lucide.Layers(),
						}).OnClick(func() { s.setWorkbenchMode(workbenchBoard) })

						ui.Spacer(c)

						hasDraft := strings.TrimSpace(s.workbench.cliPromptDraft) != ""
						startLbl := fmt.Sprintf("Open %s CLI ↵", chosenAgentName)
						if hasDraft {
							startLbl = fmt.Sprintf("Send & Launch %s ↵", chosenAgentName)
						}
						if zh {
							if hasDraft {
								startLbl = fmt.Sprintf("发送并启动 %s ↵", chosenAgentName)
							} else {
								startLbl = fmt.Sprintf("直接打开 %s 终端 ↵", chosenAgentName)
							}
						}
						lobeBtn(c, p, "cli-compose-launch", startLbl, btnOpts{
							Variant:  action.Primary,
							Size:     ltheme.Small,
							Icon:     lucide.Play(),
							Disabled: !s.connected,
						}).OnClick(s.submitCLICompose)
					})
				})
			})
		})
	})
}

func (s *desktop) ensureDAGLoaded() {
	if s.workbench.ternStatus.DAGURL == "" && s.workbench.boardState.DAGURL == "" {
		s.refreshTernStatus()
	}
}

func (s *desktop) syncDAGWebView(targetURL string) *mygo.WebView {
	if s.win == nil || targetURL == "" {
		return nil
	}
	if s.workbench.dagWebView == nil || s.workbench.dagWebView.IsDestroyed() {
		wv, err := s.win.NewWebView(mygo.WebViewOptions{
			URL:             targetURL,
			BackgroundColor: "light-dark(#f6f5fb, #0e1018)",
			Page: mygo.PageOptions{
				Untrusted: true,
			},
		})
		if err != nil {
			return nil
		}
		s.workbench.dagWebView = wv
		s.workbench.dagWebViewURL = targetURL
		return wv
	}
	if s.workbench.dagWebViewURL != targetURL {
		s.workbench.dagWebViewURL = targetURL
		_ = s.workbench.dagWebView.Page().LoadURL(targetURL)
	}
	return s.workbench.dagWebView
}

func (s *desktop) launchDAGWithLeadAgent() {
	if !s.connected || s.workbench.dagLaunching {
		return
	}
	tpl := s.workbench.dagTemplate
	if tpl == "" {
		tpl = "pr_merge"
	}
	rt := s.workbench.dagLeadAgent
	if rt == "" {
		rt = "claude"
	}
	goal := strings.TrimSpace(s.workbench.dagGoalDraft)
	projID := s.activeBoardProjectID()

	if s.writes == nil {
		s.workbench.dagGoalDraft = ""
		tabTitle := fmt.Sprintf("DAG主管 · %s", strings.ToUpper(rt))
		s.spawnTernAgentTab(rt, tabTitle, goal)
		s.workbench.boardState.Items = append([]app.BoardItem{{
			ID:            fmt.Sprintf("dag-local-%d", time.Now().UnixNano()),
			ProjectID:     projID,
			Title:         fmt.Sprintf("[%s] %s", tpl, goal),
			Column:        "in_progress",
			AssignedAgent: rt,
			Workflow:      tpl,
			TernBlockID:   s.workbench.activeBlockID,
		}}, s.workbench.boardState.Items...)
		s.setWorkbenchMode(workbenchCLI)
		return
	}

	s.workbench.dagLaunching = true
	var res app.BoardLaunchResult
	s.call("board.launch_dag", app.BoardLaunchDAGParams{
		ProjectID: projID,
		Template:  tpl,
		Runtime:   rt,
		Goal:      goal,
	}, &res, func(err error) {
		s.workbench.dagLaunching = false
		if err == nil {
			s.workbench.dagGoalDraft = ""
			s.workbench.boardState.Items = append([]app.BoardItem{res.Item}, s.workbench.boardState.Items...)
			s.workbench.composingCLI = false
			s.workbench.lastSeenSpawnBlk = res.Tab.BlockID
			s.workbench.activeBlockID = res.Tab.BlockID
			s.setWorkbenchMode(workbenchCLI)
		}
	})
}

func dagTemplateDisplayLabel(key string, zh bool) string {
	switch key {
	case "bug_fix":
		if zh {
			return "Bug 复现与修复流"
		}
		return "Bug Repro & Fix"
	case "feature":
		if zh {
			return "新功能双轨契约流"
		}
		return "Dual-Track Feature"
	default:
		if zh {
			return "PR Merge 双盲验收流"
		}
		return "PR Merge Gate"
	}
}

func dagLeadShortName(key string) string {
	switch key {
	case "codex":
		return "Codex"
	case "agy":
		return "AGY"
	default:
		return "Claude"
	}
}

// dagWorkflowStage renders the independent full-stage DAG Workflow Orchestrator view
// with a single consolidated Top Bar (dropdowns for Template & Lead Agent + inline Goal input).
func (s *desktop) dagWorkflowStage(c *ui.Context, p palette) {
	s.ensureDAGLoaded()
	if s.workbench.dagTemplate == "" {
		s.workbench.dagTemplate = "pr_merge"
	}
	if s.workbench.dagLeadAgent == "" {
		s.workbench.dagLeadAgent = "claude"
	}
	dagURL := s.workbench.ternStatus.DAGURL
	if dagURL == "" {
		dagURL = s.workbench.boardState.DAGURL
	}
	themeMode := "light"
	if p.Dark {
		themeMode = "dark"
	}
	fullURL := dagURL
	studioView := "template"
	if s.workbench.dagSubTab == 1 {
		studioView = "nodes"
	}
	if fullURL != "" {
		fullURL += "&theme=" + themeMode + "&view=" + studioView + "&tpl=" + s.workbench.dagTemplate
	}
	zh := s.isZH()

	ui.Column(c.Key("wb-dag-workflow-stage")).Fill().MinWidth(0).MinHeight(0).Children(func() {
		ui.Row(c.Key("dag-single-topbar")).FillWidth().Height(48).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			s.workbenchBackButton(c, p, "dag-exit-back")
			ui.Icon(c, lucide.GitFork()).FontSize(15).TextColor(p.Accent).Shrink(0)

			// Studio Mode Segmented Switch: [模板编辑器 | 节点编辑器]
			segLabels := []string{"Template Editor", "Node Editor"}
			if zh {
				segLabels = []string{"模板编辑器", "节点编辑器"}
			}
			action.Segmented(c.Key("dag-studio-tabs"), &s.workbench.dagSubTab, segLabels, action.SegmentedProps{
				Size: ltheme.Small,
			})

			if s.workbench.dagSubTab == 1 {
				subHint := "Declarative Node Plugin Studio (nodes/<id>/node.json · Ports · Properties · Script/Prompt)"
				backTpl := "Back to Template Canvas"
				if zh {
					subHint = "声明式节点插件工作台（定义多分支输出桩、配置表单与脚本/Prompt，保存后即可在模板编辑器中拖拽组装）"
					backTpl = "去模板编辑器组装 →"
				}
				ui.Text(c, subHint).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				lobeBtn(c, p, "dag-node-to-tpl", backTpl, btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    lucide.GitFork(),
				}).OnClick(func() { s.workbench.dagSubTab = 0 })
				return
			}

			// 1. Workflow Template / Custom Workflow Dropdown Button
			curTplLbl := dagTemplateDisplayLabel(s.workbench.dagTemplate, zh)
			for _, wf := range s.workbench.ternStatus.Workflows {
				if wf.ID == s.workbench.dagTemplate && strings.TrimSpace(wf.Name) != "" {
					curTplLbl = wf.Name
					break
				}
			}
			tplBtn := ui.ButtonBase(c.Key("dag-tpl-dropdown")).Label(curTplLbl).
				Height(28).Padding(0, 9).Gap(5).Radius(7.5).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer)
			if tplBtn.Hovered() || s.workbench.dagTplMenuOpen {
				tplBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.55))
			}
			tplBtn.Children(func() {
				ui.Icon(c, lucide.Layers()).FontSize(12).TextColor(p.Accent).Shrink(0)
				ui.Text(c, curTplLbl).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
				ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
			}).OnClick(func() {
				s.workbench.dagTplMenuOpen = !s.workbench.dagTplMenuOpen
				if s.workbench.dagTplMenuOpen {
					s.refreshTernStatus()
				}
			})
			ui.PopoverBase(c.Key("dag-tpl-dropdown-pop"), tplBtn, &s.workbench.dagTplMenuOpen, func(panel ui.Element) {
				panel.AttachTo(tplBtn, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
				styleLiquidMenuPanel(panel, p, s.themeWave.active)
				panel.Children(func() {
					ui.Column(c).MinWidth(240).Gap(2).Children(func() {
						wfList := s.workbench.ternStatus.Workflows
						if len(wfList) == 0 {
							for _, key := range []string{"pr_merge", "bug_fix", "feature"} {
								k := key
								lbl := dagTemplateDisplayLabel(k, zh)
								it := overlay.MenuItem{Key: k, Label: lbl, Icon: lucide.GitFork()}
								if s.workbench.dagTemplate == k {
									it.Icon = lucide.Check()
								}
								row := ui.ButtonBase(c.Key("dag-tpl-opt-" + k))
								renderLiquidMenuItem(c, row, it, p)
								row.OnClick(func() {
									s.workbench.dagTemplate = k
									s.workbench.dagTplMenuOpen = false
								})
							}
						} else {
							for _, wf := range wfList {
								w := wf
								it := overlay.MenuItem{Key: w.ID, Label: w.Name, Icon: lucide.GitFork()}
								if s.workbench.dagTemplate == w.ID {
									it.Icon = lucide.Check()
								}
								row := ui.ButtonBase(c.Key("dag-tpl-opt-" + w.ID))
								renderLiquidMenuItem(c, row, it, p)
								row.OnClick(func() {
									s.workbench.dagTemplate = w.ID
									s.workbench.dagTplMenuOpen = false
								})
							}
						}
						ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						newCustomLbl := "+ New Blank Workflow"
						if zh {
							newCustomLbl = "+ 新建空白自定义工作流"
						}
						newRow := ui.ButtonBase(c.Key("dag-tpl-new-custom"))
						renderLiquidMenuItem(c, newRow, overlay.MenuItem{Key: "new", Label: newCustomLbl, Icon: lucide.Plus()}, p)
						newRow.OnClick(func() {
							s.workbench.dagTemplate = fmt.Sprintf("custom_%d", time.Now().Unix()%100000)
							s.workbench.dagTplMenuOpen = false
						})
					})
				})
			})

			// 2. Lead Agent Dropdown Button
			leadName := dagLeadShortName(s.workbench.dagLeadAgent)
			agBtn := ui.ButtonBase(c.Key("dag-agent-dropdown")).Label(leadName).
				Height(28).Padding(0, 9).Gap(5).Radius(7.5).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer)
			if agBtn.Hovered() || s.workbench.dagAgentMenuOpen {
				agBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.55))
			}
			agBtn.Children(func() {
				runtimeLogo(c, cliLogoID(s.workbench.dagLeadAgent), 12.5)
				ui.Text(c, leadName).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
				ui.Icon(c, lucide.ChevronDown()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
			}).OnClick(func() {
				s.workbench.dagAgentMenuOpen = !s.workbench.dagAgentMenuOpen
			})
			ui.PopoverBase(c.Key("dag-agent-dropdown-pop"), agBtn, &s.workbench.dagAgentMenuOpen, func(panel ui.Element) {
				panel.AttachTo(agBtn, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
				styleLiquidMenuPanel(panel, p, s.themeWave.active)
				panel.Children(func() {
					ui.Column(c).MinWidth(196).Gap(2).Children(func() {
						for _, opt := range []struct{ key, name string }{
							{"claude", "Claude Code"},
							{"codex", "OpenAI Codex"},
							{"agy", "Antigravity (AGY)"},
						} {
							o := opt
							ic := lucide.Bot()
							if s.workbench.dagLeadAgent == o.key {
								ic = lucide.Check()
							}
							row := ui.ButtonBase(c.Key("dag-agent-opt-" + o.key))
							renderLiquidMenuItem(c, row, overlay.MenuItem{Key: o.key, Label: o.name, Icon: ic}, p)
							row.OnClick(func() {
								s.workbench.dagLeadAgent = o.key
								s.workbench.dagAgentMenuOpen = false
							})
						}
					})
				})
			})

			// 3. Inline Workflow Goal Input (fills remaining middle width cleanly)
			goalPH := "Enter goal to run workflow (leave empty for template default)…"
			startLbl := "Run Flow"
			runJudgeLbl := "Test Gate"
			if zh {
				goalPH = "输入任务目标回车启动主管执行（留空使用模板默认目标）…"
				startLbl = "启动编排"
				runJudgeLbl = "试跑门禁"
			}
			inBox := ui.Row(c).Grow(1).MinWidth(120).Height(29).Padding(0, 10).Gap(6).Radius(7.5).
				AlignItems(ui.Center).Background(p.Surface).Border(1, p.Border)
			if inBox.FocusWithin() {
				inBox.BorderColor(p.Accent)
			}
			inBox.Children(func() {
				ui.Icon(c, lucide.Terminal()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
				ui.TextInputBase(c.Key("dag-goal-input"), &s.workbench.dagGoalDraft).
					Placeholder(goalPH).PlaceholderColor(p.TextSubtle).
					Label("DAG Workflow Goal").Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false).
					OnSubmit(s.launchDAGWithLeadAgent)
			})

			// 4. Primary Run CTA (single clean Play icon, no duplicate triangle) + mude-1.0 Gate Test
			lobeBtn(c, p, "dag-launch-lead-btn", startLbl, btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     lucide.Play(),
				Loading:  s.workbench.dagLaunching,
				Disabled: !s.connected || s.workbench.dagLaunching,
			}).OnClick(s.launchDAGWithLeadAgent)

			lobeBtn(c, p, "dag-run-judge", runJudgeLbl, btnOpts{
				Variant:  action.Default,
				Size:     ltheme.Small,
				Icon:     lucide.Sparkles(),
				Loading:  s.workbench.judgeRunning,
				Disabled: !s.connected || s.workbench.judgeRunning,
			}).OnClick(func() {
				if s.writes == nil {
					return
				}
				s.workbench.judgeRunning = true
				s.workbench.judgeErr = ""
				var out app.JudgeWorkflowResult
				s.call("judge.run_demo", struct{}{}, &out, func(err error) {
					s.workbench.judgeRunning = false
					if err != nil {
						s.workbench.judgeErr = err.Error()
						return
					}
					s.workbench.judgeResult = &out
				})
			})
		})

		if s.workbench.judgeErr != "" {
			ui.Row(c).FillWidth().Padding(8, 16).Background(p.WarningSurface).BorderWidth(0, 0, 1, 0).BorderColor(p.Warning.Alpha(0.3)).Shrink(0).Children(func() {
				ui.Text(c, s.workbench.judgeErr).FontSize(12).TextColor(p.Warning).Selectable()
			})
		}
		if res := s.workbench.judgeResult; res != nil {
			ui.Column(c.Key("dag-judge-trace-banner")).FillWidth().Padding(10, 16).Gap(6).Shrink(0).
				Background(p.SurfaceRaised).BorderWidth(0, 0, 1, 0).BorderColor(p.Border).Children(func() {
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					display.Tag(c, fmt.Sprintf("%s · %dms", res.Model, res.TotalMs), display.TagProps{Color: display.TagSuccess, Size: ltheme.Small})
					ui.Text(c, fmt.Sprintf("最终路由结论: %s", res.FinalOutcome)).FontSize(12).FontWeight(620).TextColor(p.Text)
					ui.Spacer(c)
					cls := ui.ButtonBase(c.Key("dag-judge-close")).Label("Dismiss").Size(20, 20).Radius(5).Center().Cursor(ui.CursorPointer)
					cls.Children(func() { ui.Icon(c, lucide.X()).FontSize(11).TextColor(p.TextSubtle) }).
						OnClick(func() { s.workbench.judgeResult = nil })
				})
				for _, st := range res.Steps {
					step := st
					ui.Row(c.Key("judge-step-" + step.StepID)).FillWidth().Padding(5, 10).Gap(10).Radius(7).
						AlignItems(ui.Center).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, step.Title).FontSize(12).FontWeight(600).TextColor(p.Text).Shrink(0)
						ui.Text(c, step.Scenario).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						ui.Text(c, fmt.Sprintf("→ %s · %dms", step.RouteReason, step.LatencyMs)).
							Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.Accent).SingleLine().Shrink(0)
					})
				}
			})
		}

		if !s.anyOverlayOverWebView() {
			if wv := s.syncDAGWebView(fullURL); wv != nil {
				ui.WebView(c.Key("dag-canvas-webview"), wv).Grow(1).FillWidth().MinHeight(0)
				return
			}
		}

		// Headless / pre-connection native overview card
		ui.Scroll(c.Key("dag-native-fallback")).Grow(1).FillWidth().MinHeight(0).Padding(20, 24).Children(func() {
			ui.Column(c).FillWidth().Gap(12).Children(func() {
				hdr := "Preset Bounded Workflow Templates (PR Merge · Bug Fix · Dual-Track Feature)"
				if s.isZH() {
					hdr = "内置有界状态图编排模板（拖拽连线画布已就绪）"
				}
				ui.Text(c, hdr).FontSize(13.5).FontWeight(620).TextColor(p.Text)
				for _, tpl := range []struct {
					key, title, chain string
				}{
					{"pr", "PR Merge 双盲验收流", "主管发起 → [黑盒测试容器 (deny src / rw tests) ∥ 强模型只读代码审查] → Mu (mude 1.0) 判断路由 → 主管验收合入"},
					{"bug", "Bug 复现与修复闭环流", "GitHub Issue 触发 → 黑盒容器编写复现测试 → Mu 校验报错吻合度 → 白盒修复 (rw src / ro tests) → 进入 PR Merge 流"},
					{"feat", "新功能契约双轨流", "主管立项冻结契约 → [白盒源码实现 ∥ 无源码黑盒测试编写] → Mu / OpenJev 合流门禁"},
				} {
					tp := tpl
					ui.Column(c.Key("dag-tpl-" + tp.key)).FillWidth().Padding(12, 14).Gap(5).Radius(11).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, tp.title).FontSize(13).FontWeight(620).TextColor(p.Text)
						ui.Text(c, tp.chain).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
					})
				}
			})
		})
	})
}
