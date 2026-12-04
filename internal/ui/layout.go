package ui

import (
	"cmp"
	"fmt"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/layout"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/nav"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/domain"
	"kephal/internal/platform"
	"kephal/internal/ui/kubai"
)

const (
	sidePanelOpenDur  = 220 * time.Millisecond
	sidePanelCloseDur = 175 * time.Millisecond
)

// panelRevealProgress drives smooth 0<->1 slide/reveal transitions for all sidebars
// and drawers. Jumps immediately when ReduceMotion is enabled or resetNow is true
// (e.g. after switching threads, so panels from the previous session never ghost).
func panelRevealProgress(el ui.Element, key string, open, reduceMotion, resetNow bool) float32 {
	target := boolToF32(open)
	if reduceMotion || resetNow {
		return el.Jump(key, target)
	}
	dur := sidePanelOpenDur
	if !open {
		dur = sidePanelCloseDur
	}
	return clampF32(el.AnimateTo(key, target, ui.Animation{
		Duration: dur,
		Ease:     motion.SoftEase,
	}), 0, 1)
}

func (s *desktop) view(c *ui.Context) {
	s.beginViewFrame(c)
	defer s.endViewFrame()
	_, p := s.applyTheme(c)
	c.SetMenuPresentation(ui.PopoverMenus)
	// Handle selection changes made outside selectThreadWithHistory.
	if s.sidePanelThreadID != "" && s.selected != s.sidePanelThreadID {
		s.rememberSessionBrowser(s.sidePanelThreadID)
		s.closeSessionSidePanels()
		s.restoreSessionBrowser(s.selected)
	}
	s.sidePanelThreadID = s.selected
	resetPanels := s.panelResetAnim
	s.panelResetAnim = false

	t, found := s.current()
	width, height := c.Size()
	browserHandlesEscape := s.browserOverlayHandlesEscape(c, t, found)
	if full := s.browserFull; full.tabID != 0 {
		tab, hasTab := full.view.tab(full.tabID)
		switch {
		case !found || t.ID != full.threadID || !hasTab || full.view.activeTabID != full.tabID ||
			s.settings || s.page != wsPageBrowser || !s.prefs.ShowWorkspace:
			s.leaveBrowserFullscreen(true)
		case full.pageRequest && !tab.Snapshot.Fullscreen:
			s.leaveBrowserFullscreen(false)
		case c.Shortcut(0, ui.KeyF11) || (!browserHandlesEscape && c.Shortcut(0, ui.KeyEscape)):
			s.leaveBrowserFullscreen(true)
		default:
			s.browserVisibleTab, s.browserFastInputTab = 0, 0
			s.browser(c, p, t, full.view)
			s.syncBrowserVisibility(s.browserVisibleTab)
			s.syncBrowserFastInput()
			return
		}
	}
	narrow := width < atelierCompactShellThreshold
	settingsNarrow := width < 840

	paletteOpenedByKbd := false
	if c.Shortcut(ui.Cmd, ui.KeyK) {
		if s.paletteOpen {
			s.paletteOpen = false
		} else {
			paletteOpenedByKbd = true
			s.openPalette()
		}
	}
	if c.Shortcut(ui.Cmd, ui.KeyB) && !narrow {
		if _, canDock := atelierSidebarBudget(width); canDock {
			s.prefs.SidebarHidden = !s.prefs.SidebarHidden
			s.narrowSidebarDrawerOpen = false
		} else {
			s.markNarrowSidebarTriggered(true)
			s.narrowSidebarDrawerOpen = !s.narrowSidebarDrawerOpen
		}
	}
	if c.Shortcut(ui.Cmd, ui.KeyJ) && found && !s.workbench.cliMode && s.workbench.mode == workbenchSessions {
		s.markBottomDrawerTriggered(true, false)
		s.toggleBottomDrawer(t)
	}
	if c.Shortcut(ui.Cmd, ui.KeyBackslash) && !narrow {
		if _, wsFound := s.workspaceTarget(t, found); wsFound {
			s.toggleWorkspacePanel()
		}
	}
	if c.Shortcut(ui.Cmd, ui.KeyN) && s.connected {
		if s.workbench.cliMode {
			s.openNewCLISession()
		} else if s.project != "" {
			s.openNew()
		}
	}
	if activeTerm := s.activeCLIBuiltinTerminal(); activeTerm != nil && !s.settings && !s.paletteOpen && !s.picker.open && !s.imageViewer.open {
		if runtime.GOOS == "darwin" {
			if c.Shortcut(ui.Super|ui.Shift, ui.KeyD) {
				activeTerm.splitActive(true)
			} else if c.Shortcut(ui.Super, ui.KeyD) {
				activeTerm.splitActive(false)
			} else if c.Shortcut(ui.Super|ui.Shift, ui.KeyEnter) {
				activeTerm.toggleZoomActive()
			}
		} else {
			if c.Shortcut(ui.Ctrl|ui.Shift, ui.KeyD) {
				activeTerm.splitActive(false)
			} else if c.Shortcut(ui.Ctrl|ui.Shift, ui.KeyE) {
				activeTerm.splitActive(true)
			}
		}
	}
	if !s.settings && c.Shortcut(ui.Cmd, ui.KeyComma) {
		s.openSettings(-1, "")
	}
	if browserHandlesEscape {
		// Escape belongs to the browser controls while an overlay is active.
	} else if s.railProjectFlyoutID != "" && !s.imageViewer.open && !s.settings && !s.paletteOpen && !s.picker.open && c.Shortcut(0, ui.KeyEscape) {
		s.railProjectFlyoutID = ""
	} else if s.narrowSidebarDrawerOpen && !s.imageViewer.open && !s.settings && !s.paletteOpen && !s.picker.open && c.Shortcut(0, ui.KeyEscape) {
		s.markNarrowSidebarTriggered(true)
		s.narrowSidebarDrawerOpen = false
	} else if s.wsExpanded && !s.imageViewer.open && !s.settings && !s.paletteOpen && !s.picker.open && !s.needsConfirm && c.Shortcut(0, ui.KeyEscape) {
		s.wsExpanded = false
	} else if (s.workbench.mode == workbenchBoard || s.workbench.mode == workbenchDAG) && !s.settings && !s.paletteOpen && !s.picker.open && !s.workbench.dagTplMenuOpen && !s.workbench.dagAgentMenuOpen && !s.workbench.topBranchMenuOpen && !s.workbench.boardProjMenuOpen && !s.workbench.boardSourceMenuOpen && c.Shortcut(0, ui.KeyEscape) {
		switch s.workbench.mode {
		case workbenchBoard:
			switch {
			case s.workbench.newTaskOpen:
				s.workbench.newTaskOpen = false
			case s.workbench.aiGenOpen:
				s.workbench.aiGenOpen = false
			case s.workbench.selectedTaskID != "":
				s.workbench.selectedTaskID = ""
			default:
				s.setWorkbenchMode(s.activeBaseMode())
			}
		case workbenchDAG:
			d := &s.workbench.dag
			switch {
			case d.gesture == dagGestureConnect:
				d.gesture = dagGestureNone
				d.connectFromNodeID = ""
				d.connectSnapNodeID = ""
			case d.dslMode:
				d.dslMode = false
				d.dslErr = ""
			case d.addMenuOpen:
				d.addMenuOpen = false
			case d.selectedNodeID != "" || d.selectedEdgeIdx >= 0:
				d.selectedNodeID = ""
				d.selectedEdgeIdx = -1
			default:
				s.setWorkbenchMode(s.activeBaseMode())
			}
		}
	} else if s.workbench.cliMode && s.workbench.composingCLI && len(s.workbench.ternStatus.Tabs) > 0 && !s.workbench.cliProjMenuOpen && !s.workbench.cliAgentMenuOpen && !s.workbench.cliHostMenuOpen && !s.workbench.cliShellMenuOpen && c.Shortcut(0, ui.KeyEscape) {
		s.workbench.composingCLI = false
	} else if s.composingNew && !s.imageViewer.open && !s.settings && !s.paletteOpen && !s.picker.open && !s.needsConfirm && !s.newModelPopOpen && !s.newEffortPopOpen && !s.newSpeedPopOpen && !s.newProjectMenuOpen && !s.newWorkspaceMenuOpen && found && c.Shortcut(0, ui.KeyEscape) {
		s.composingNew = false
		s.triggerSessionSwitch("", t.ID)
		if s.writes == nil || s.session(t.ID).timelineLoaded {
			s.triggerContentReveal(-1)
		}
	} else if found && !s.imageViewer.open && !s.settings && !s.composingNew && !s.paletteOpen && !s.picker.open && s.sessions[t.ID] != nil && s.sessions[t.ID].planCapsuleOpen && c.Shortcut(0, ui.KeyEscape) {
		s.sessions[t.ID].planCapsuleOpen = false
	} else if found && !s.imageViewer.open && !s.settings && !s.composingNew && !s.paletteOpen && !s.picker.open && s.subagentPanelOpen && c.Shortcut(0, ui.KeyEscape) {
		s.subagentPanelOpen = false
	} else if found && !s.imageViewer.open && !s.settings && !s.composingNew && !s.paletteOpen && !s.picker.open && s.sessions[t.ID] != nil && s.sessions[t.ID].editingQueueID != "" && c.Shortcut(0, ui.KeyEscape) {
		s.cancelEditQueued(s.sessions[t.ID])
	} else if found && !s.imageViewer.open && !s.settings && !s.composingNew && !s.paletteOpen && !s.picker.open && !s.needsConfirm && !s.handoff.open && !s.reviewOpen && !s.modelPopOpen && !s.effortPopOpen && !s.speedPopOpen && !s.composerPermMenuOpen && !s.composerSpeedMenuOpen && c.Shortcut(0, ui.KeyEscape) {
		if activeRun, hasActive := s.active(t.ID); hasActive && (activeRun.State == domain.Running || activeRun.State == domain.Dispatching) {
			s.changeRun("run.cancel", activeRun.ID)
		}
	}
	if found && s.subagentPanelOpen && !s.settings && !s.paletteOpen && !s.picker.open && !s.imageViewer.open {
		if c.Shortcut(ui.Cmd, ui.KeyBracketLeft) {
			s.cycleSubagentPanelTab(t, -1)
		} else if c.Shortcut(ui.Cmd, ui.KeyBracketRight) {
			s.cycleSubagentPanelTab(t, 1)
		}
	}
	if c.Shortcut(ui.Cmd, ui.KeyM) && !s.settings && !s.paletteOpen && !s.picker.open && !s.needsConfirm && !s.handoff.open && !s.reviewOpen {
		if s.composingNew {
			if s.connected && len(s.availableRuntimes()) > 0 {
				s.newModelPopOpen = !s.newModelPopOpen
				if s.newModelPopOpen {
					s.prepareFullModelPicker(true, s.newRuntime)
				}
			}
		} else if found && t.Role != "reviewer" {
			_, running := s.active(t.ID)
			if s.connected && !running {
				s.modelPopOpen = !s.modelPopOpen
				if s.modelPopOpen {
					s.prepareFullModelPicker(t.TaskID == "", t.Runtime)
				}
			}
		}
	}
	if c.Shortcut(ui.Cmd, ui.KeyE) && found && !s.settings && !s.composingNew {
		s.setSettled(t.ID, !s.isSettled(t.ID))
	}

	if !s.settings || s.settingsTab != 4 {
		s.quotaCockpitOpen = false
	}

	if !s.starting {
		// workbench-backdrop covers 100% of the window opaquely right behind the shell;
		// clearing c.Root()'s default theme background eliminates a hidden 5.18MP+ full-window
		// solid Fill pass on every frame (idle, scrolling, and themeWave).
		c.Root().Background(ui.Transparent)
	}
	root := ui.Column(c).Fill().TextColor(p.Text)
	root.ObserveInput(func(ev ui.InputEvent) {
		if ev.Button == 0 {
			switch ev.Kind {
			case ui.InputPointerDown:
				s.primaryPointerDown = true
			case ui.InputPointerUp:
				s.primaryPointerDown = false
			}
		}
	})
	s.browserVisibleTab = 0
	s.browserFastInputTab = 0
	root.Children(func() {
		if s.starting {
			s.renderStartup(c, p)
			return
		}
		s.renderWorkbenchBackdrop(c, p, width, height)
		s.settingsOutsidePressed = false
		shellWrap := ui.Column(c.Key("atelier-shell-root")).Fill().MinWidth(0).MinHeight(0)
		if s.themeWave.active && !s.settings && !s.paletteOpen && !s.picker.open &&
			!s.handoff.open && !s.reviewOpen && !s.imageViewer.open {
			// During the 380ms circular theme reveal wave, cache the static foreground shell
			// (clipped to window bounds so nested island caches keep exact coordinates with
			// zero shadow-overhang shift) into a single GPU bitmap so Metal composites every
			// wave frame in 2 draw calls (backdrop wave shader + foreground shell) instead of
			// re-drawing 300+ fills, shadows, glyphs, and sub-islands every frame. MyGo
			// automatically releases the temporary layer via dropGroupLayer() the frame the
			// wave finishes (0 idle VRAM).
			shellWrap.Clip().Cache()
		}
		shellWrap.Children(func() {
			if narrow {
				s.header(c, p, t, found, true)
				s.noticeBar(c, p)
				s.compactLayout(c, p, t, found, resetPanels)
			} else {
				s.atelierShell(c, p, t, found, resetPanels)
			}
		})
		if s.settings {
			s.settingsView(c, p, settingsNarrow)
		}
		s.dialogs(c, p)
		s.commandPaletteWithTrigger(c, p, paletteOpenedByKbd)
		s.handoffDialog(c, p)
		s.reviewDialog(c, p)
		s.imageViewerOverlay(c, p)
		s.renderTopToast(c, p, width)
		if s.settingsOutsidePressed {
			s.settingsOutsidePressed = false
			s.settings = false
		}
		s.renderStartup(c, p)
	})
	s.syncBrowserVisibility(s.browserVisibleTab)
	s.syncBrowserFastInput()
	s.persistLayout()
}

func (s *desktop) mainArea(c *ui.Context, p palette, t domain.Thread, found, withSidebar, resetPanels bool) {
	mainBg := p.Canvas
	if p.Nebula {
		mainBg = ui.Transparent
	}
	winW, winH := c.Size()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	ui.Column(c).Fill().MinWidth(0).MinHeight(0).Background(mainBg).Children(func() {
		s.header(c, p, t, found, !withSidebar)
		s.noticeBar(c, p)

		ui.Column(c).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Children(func() {
			if s.composingNew {
				s.newSessionCanvas(c, p)
				return
			}
			if s.workbench.mode != "" {
				s.renderWorkbenchModeStage(c, p, 1)
				return
			}

			// Right Workspace Inspector (session-scoped, smooth slide open/close + draggable split when settled)
			topWorkArea := func() {
				wsWrap := ui.Row(c.Key("ws-panel-stage")).Grow(1).Fill().MinWidth(0).MinHeight(0)
				wsOpen := s.prefs.ShowWorkspace && found
				wsProg := panelRevealProgress(wsWrap, "ws-panel-open", wsOpen, reduceMotion, resetPanels)
				wsWrap.Children(func() {
					if wsOpen && wsProg >= 0.995 {
						ui.SplitPercent(c.Key("workspace-split"), &s.prefs.Main,
							func() { s.conversation(c, p, t, true) },
							func() { s.workspace(c, p, t, false) },
						).Grow(1).MinHeight(0).Fill()
					} else if wsProg > 0.005 && found {
						availW := winW
						if withSidebar {
							availW = max(availW-s.prefs.Sidebar, 420)
						}
						wsTargetW := clampF32(availW*(1-s.prefs.Main/100), 280, max(320, availW*0.62))
						ui.Column(c.Key("conv-anim-slot")).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(func() {
							s.conversation(c, p, t, true)
						})
						ui.Box(c.Key("ws-anim-slot")).Width(wsTargetW * wsProg).FillHeight().MinHeight(0).Clip().Shrink(0).Children(func() {
							ui.Box(c).Width(wsTargetW).FillHeight().MinHeight(0).
								Translate((1-wsProg)*24, 0).Children(func() {
								s.workspace(c, p, t, true)
							})
						})
					} else {
						s.conversation(c, p, t, found)
					}
				})
			}

			// Bottom Terminal / Verification Drawer (session-scoped, GPU-composited slide + draggable split when settled)
			renderWork := func() {
				chkWrap := ui.Column(c.Key("checks-panel-stage")).Grow(1).Fill().MinWidth(0).MinHeight(0).Clip()
				chkOpen := s.prefs.ShowChecks && found
				chkKbd := s.syncBottomDrawerOpenState(chkOpen)
				chkResized := detectHostBoundsResized(chkWrap, "checks-panel-stage")
				availH := max(winH-56, 360)
				if bH := chkWrap.Bounds().H; bH > 200 {
					availH = bH
				}
				minTopPct, maxTopPct := atelierTerminalSplitBounds(availH)
				minTopH := float32(160)
				maxTopH := max(minTopH, availH-180)
				splitTopH := clampF32(s.prefs.TerminalSplit/100*availH, minTopH, maxTopH)
				chkTargetH := clampF32(availH-splitTopH, 180, max(220, availH*0.65))
				chkSnap := evalDrawerReveal(c, chkWrap, "classic-checks-drawer", chkOpen, chkKbd, reduceMotion, resetPanels, s.themeWave.active || chkResized, 0, chkTargetH)
				chkDocked := chkSnap.SettledOpen || (chkOpen && chkSnap.ReduceMotion)
				s.syncBottomDrawerSettledState(chkDocked)
				if !chkDocked {
					s.bottomDragActive = false
					s.termSplitActive = false
				}
				chkWrap.Children(func() {
					s.bottomDrawerInFlight = chkSnap.InFlight && !chkSnap.ReduceMotion
					ui.Column(c.Key("classic-conv-slot")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Clip().Children(topWorkArea)
					s.bottomDrawerInFlight = false
					if chkSnap.Mounted && found {
						liveH := chkTargetH
						if !chkSnap.ReduceMotion && !chkDocked {
							liveH = chkTargetH * chkSnap.Progress
						}
						if liveH < 0 {
							liveH = 0
						}
						slot := ui.Box(c.Key("classic-gitlog-slot")).FillWidth().MinWidth(0).MinHeight(0).
							Height(liveH).Shrink(0).Clip()
						if !chkSnap.Open {
							slot.IgnoreInput(true)
						}
						if chkSnap.Opacity < 0.999 {
							slot.Opacity(chkSnap.Opacity)
						}
						slot.Children(func() {
							inner := ui.Box(c.Key("classic-gitlog-inner")).Absolute().Top(0).Left(0).Right(0).
								Height(chkTargetH).MinWidth(0).Clip()
							inner.Children(func() {
								s.bottomDrawerAvailW = chkWrap.Bounds().W
								s.bottom(c, p, t, false)
								s.bottomDrawerAvailW = 0
							})
							if chkDocked {
								s.atelierBottomResizeHandle(c, p, availH-chkTargetH, availH, minTopH, maxTopH, minTopPct, maxTopPct)
							}
						})
					}
				})
			}

			// Right / Bottom Floating Subagent Side Panel (session-scoped, smooth non-reflow slide)
			compactSub := winW < 1100
			subOpen := s.subagentPanelOpen && found
			if compactSub {
				stage := ui.Column(c.Key("sub-panel-stage")).Grow(1).Fill().MinWidth(0).MinHeight(0).Clip()
				drawerH := clampF32(winH*0.48, 260, 440)
				subResized := detectHostBoundsResized(stage, "classic-sub-bottom-stage")
				subBotSnap := evalDrawerReveal(c, stage, "classic-sub-bottom-drawer", subOpen, false, reduceMotion, resetPanels, s.themeWave.active || subResized, 0, drawerH)
				subBotDocked := subBotSnap.SettledOpen || (subOpen && subBotSnap.ReduceMotion)
				stage.Children(func() {
					ui.Column(c.Key("work-main-col")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Children(renderWork)
					if subBotDocked && found {
						slot := ui.Box(c.Key("sub-panel-slot")).FillWidth().Height(drawerH).Clip().Shrink(0).
							Background(p.PanelOpaque)
						if subBotSnap.Opacity < 0.999 {
							slot.Opacity(subBotSnap.Opacity)
						}
						slot.Children(func() {
							s.subagentPanel(c, p, t, s.sessions[t.ID], true)
						})
					} else if subBotSnap.Mounted && found {
						sheet := ui.Box(c.Key("sub-panel-sheet")).Absolute().Bottom(0).Left(0).Right(0).
							Height(drawerH).Clip().Background(p.PanelOpaque).ZIndex(2).
							Shadow(0, -8, 20, 0, ui.RGBA(0, 0, 0, 0.14*subBotSnap.Progress))
						if !subBotSnap.Open {
							sheet.IgnoreInput(true)
						}
						if subBotSnap.TranslateY != 0 {
							sheet.Translate(0, subBotSnap.TranslateY)
						}
						if subBotSnap.Opacity < 0.999 {
							sheet.Opacity(subBotSnap.Opacity)
						}
						sheet.Children(func() {
							s.subagentPanel(c, p, t, s.sessions[t.ID], true)
						})
					}
				})
			} else {
				stage := ui.Row(c.Key("sub-panel-stage")).Grow(1).Fill().MinWidth(0).MinHeight(0)
				subProg := panelRevealProgress(stage, "sub-panel-open", subOpen, reduceMotion, resetPanels)
				stage.Children(func() {
					ui.Column(c.Key("work-main-col")).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(renderWork)
					if subProg > 0.005 && found {
						const panelW = float32(438)
						ui.Box(c.Key("sub-panel-slot")).Width(panelW * subProg).FillHeight().MinHeight(0).Clip().Shrink(0).Children(func() {
							ui.Box(c).Width(panelW).FillHeight().MinHeight(0).
								Opacity(clampF32(subProg*1.15, 0, 1)).
								Translate((1-subProg)*26, 0).Children(func() {
								s.subagentPanel(c, p, t, s.sessions[t.ID], false)
							})
						})
					}
				})
			}
		})
	})
}

// noticeBar is kept as a zero-height legacy drain hook: all notices and
// connection alerts now render exclusively via the unified top drop-down
// toast overlay in renderTopToast so layout never shifts.
func (s *desktop) noticeBar(_ *ui.Context, _ palette) {
	s.drainLegacyNotice()
}

func (s *desktop) header(c *ui.Context, p palette, t domain.Thread, found, fullWidth bool) {
	bar := c.TitleBar()
	headerH := max(bar.Height, 48)
	leftPad := float32(18)
	if fullWidth && bar.Left > 0 {
		leftPad = max(leftPad, bar.Left+12)
	}
	showWinControls := s.useCustomWindowsCaption(c)
	rightPad := float32(14)
	if showWinControls {
		rightPad = 8
	} else if bar.Right > 0 {
		rightPad = max(rightPad, bar.Right+10)
	}
	width, _ := c.Size()
	narrow := width < atelierCompactShellThreshold

	topPad := float32(0)
	if p.Spring {
		topPad = 3
		headerH = max(headerH, 50)
	}
	ui.Row(c).Height(headerH).Padding(topPad, rightPad, 0, leftPad).Gap(8).AlignItems(ui.Center).Shrink(0).
		Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).DragWindow().Children(func() {
		if fullWidth && s.prefs.SidebarHidden {
			sidebarIconBtn(c, p, "expand-sidebar", s.tr("Show sidebar"), "mod+b", kubai.PanelLeft(), false, false).
				OnClick(func() { s.prefs.SidebarHidden = false })
		}
		if s.composingNew {
			proj := s.projectFor(s.project)
			if proj.Name != "" {
				projectBadge(c, proj, p.Dark, 21)
				ui.Text(c, proj.Name).FontSize(13).FontWeight(540).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(160)
				ui.Icon(c, kubai.ChevronRight()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
			}
			ui.Text(c, s.tr("New session")).FontSize(13.5).FontWeight(620).TextColor(p.Text).SingleLine()
		} else if found {
			proj := s.projectFor(t.ProjectID)
			projectBadge(c, proj, p.Dark, 21)
			ui.Text(c, proj.Name).FontSize(13).FontWeight(540).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(150)
			ui.Icon(c, kubai.ChevronRight()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
			ui.Text(c, t.Title).FontSize(13.5).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)

			if width >= 1040 {
				ctxLabel := displayThreadBranch(t, proj)
				ctxIcon := kubai.GitBranch()
				if ctxLabel == "" {
					ctxLabel = s.tr("Local folder")
					ctxIcon = kubai.Folder()
				}
				ui.Row(c).Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
					Background(p.Surface).Border(1, p.BorderSubtle).Margin(0, 0, 0, 2).Children(func() {
					ui.Icon(c, ctxIcon).FontSize(10.5).TextColor(p.IconMuted).Shrink(0)
					ui.Text(c, ctxLabel).FontSize(11).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(120)
				})
			}

			if t.TaskID != "" {
				display.Tag(c, s.tr("Worker"), display.TagProps{
					Color: display.TagInfo,
					Size:  ltheme.Small,
					Round: true,
				})
			}
		} else {
			ui.Text(c, s.tr("Local workbench")).FontSize(13.5).FontWeight(620).TextColor(p.Text)
		}

		ui.Spacer(c)

		if found && !s.composingNew {
			if state := s.threadState(t.ID); state == domain.NeedsReconcile {
				statusPill(c, s.state(state), p.Warning, p.WarningSurface, false)
			}
		}

		if !narrow {
			s.headerCLIGUISwitch(c, p)
		}
		if !narrow && width >= 980 {
			s.headerQuotaPill(c, p)
		}
		if !narrow {
			_, wsFound := s.workspaceTarget(t, found)
			showBottomToggle := found && !s.composingNew && s.workbench.mode == workbenchSessions
			showRightToggle := wsFound
			const dockSlotW float32 = 56
			dockSlot := ui.Row(c.Key("hdr-dock-toggles-wrap")).
				Width(dockSlotW).Height(28).Gap(4).AlignItems(ui.Center).Justify(ui.End).Shrink(0)
			if showBottomToggle || showRightToggle {
				headerToggle := func(key, title, hk string, icon *ui.SVG, active bool, onClick func(ui.Element)) ui.Element {
					btn := ui.ButtonBase(c.Key(key)).Label(title).Size(26, 26).Radius(7).Center().Shrink(0).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					icCol := p.TextMuted
					if active || btn.Hovered() {
						btn.Background(p.SurfaceHover)
						icCol = p.Text
					}
					btn.Children(func() {
						ui.Icon(c, icon).FontSize(15).TextColor(icCol)
					}).OnClick(func() { onClick(btn) })
					if !btn.Focused() {
						overlay.Tooltip(c, btn, title, overlay.TooltipProps{Hotkey: hk})
					}
					return btn
				}
				dockSlot.Children(func() {
					if showBottomToggle {
						checksBtn := headerToggle("show-checks", s.tr("Toggle Git log"), "mod+j", kubai.PanelBottom(), s.prefs.ShowChecks, func(btn ui.Element) {
							s.markBottomDrawerTriggered(btn.FocusVisible(), true)
							s.toggleBottomDrawer(t)
						})
						s.consumeBottomDrawerRestoreTrigger(checksBtn)
					}
					if showRightToggle {
						headerToggle("toggle-workspace", s.tr("Toggle workspace panel"), "mod+\\", kubai.PanelRight(), s.prefs.ShowWorkspace, func(_ ui.Element) {
							s.toggleWorkspacePanel()
						})
					}
				})
			}
		}
		if narrow && s.narrowPage != 0 {
			var hdrSettingsBtn ui.Element
			hdrSettingsBtn = sidebarIconBtn(c, p, "settings-button", s.tr("Settings"), "mod+,", kubai.Settings(), false, false)
			hdrSettingsBtn.OnClick(func() {
				armModalTriggerFocus(hdrSettingsBtn, "settings-modal", hdrSettingsBtn.FocusVisible())
				s.openSettings(-1, "")
			})
			syncModalTriggerFocus(hdrSettingsBtn, "settings-modal", s.settings, s.paletteOpen || s.picker.open || s.needsConfirm)
		}
		if showWinControls {
			s.renderWindowsCaptionControls(c, p, "hdr-win-ctrl", !s.hasModalCoveringTopbar())
		}
	})
}

func (s *desktop) compactLayout(c *ui.Context, p palette, t domain.Thread, found, resetPanels bool) {
	ui.Row(c).Padding(8, 14).Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		nav.Tabs(c.Key("compact-tabs"), &s.narrowPage, nav.TabsProps{
			Variant: nav.TabsRounded,
			Size:    ltheme.Small,
			Items: []nav.TabItem{
				{Label: s.tr("Projects"), Icon: kubai.Folder()},
				{Label: s.tr("Conversation"), Icon: kubai.Sparkles()},
				{Label: s.tr("Workspace"), Icon: kubai.PanelRight()},
			},
		}, nil)
	})
	pageKey := fmt.Sprintf("compact-page-%d", s.narrowPage)
	if s.narrowPage == 1 && s.composingNew {
		pageKey = "compact-page-new-session"
	}
	host := ui.Column(c.Key("compact-page-host")).Grow(1).Fill().MinWidth(0).MinHeight(0).Clip()
	prog, dir := s.localRevealAnim(c, host, "compact-page-motion", pageKey, s.narrowPage, sidePanelOpenDur, s.reduceMotion(c))
	host.Children(func() {
		page := ui.Column(c.Key(pageKey)).Fill().MinWidth(0).MinHeight(0)
		applyDirectionalReveal(page, prog, dir, true, 18, 0)
		page.Children(func() { s.renderCompactPage(c, p, t, found, resetPanels) })
	})
}

func (s *desktop) renderCompactPage(c *ui.Context, p palette, t domain.Thread, found, resetPanels bool) {
	reduceMotion := s.reduceMotion(c)
	switch s.narrowPage {
	case 0:
		s.sidebar(c, p, true)
	case 1:
		if s.composingNew {
			s.newSessionCanvas(c, p)
			return
		}
		width, height := c.Size()
		chrome := resolveAtelierChrome(p)
		bypassGlass := s.themeWave.active || s.workbench.stageAnim.active
		subOpen := s.subagentPanelOpen && found
		if width < minConversationPaneWidth+minSubagentPaneWidth {
			stage := ui.Column(c.Key("compact-sub-stage")).Grow(1).FillWidth().MinHeight(0).Clip()
			drawerH := clampF32(height*0.48, 260, 440)
			subResized := detectHostBoundsResized(stage, "compact-sub-stage")
			subBotSnap := evalDrawerReveal(c, stage, "compact-sub-bottom-drawer", subOpen, false, reduceMotion, resetPanels, s.themeWave.active || subResized, 0, drawerH)
			subBotDocked := subBotSnap.SettledOpen || (subOpen && subBotSnap.ReduceMotion)
			stage.Children(func() {
				ui.Column(c).Grow(1).FillWidth().MinHeight(0).Children(func() {
					s.conversation(c, p, t, found)
				})
				if subBotDocked && found {
					slot := ui.Box(c.Key("compact-sub-slot")).FillWidth().Height(drawerH).Clip().Shrink(0).
						Background(p.PanelOpaque).
						BorderWidth(1, 0, 0, 0).BorderColor(liquidGlassBorder(p))
					if subBotSnap.Opacity < 0.999 {
						slot.Opacity(subBotSnap.Opacity)
					}
					slot.Children(func() {
						s.subagentPanel(c, p, t, s.sessions[t.ID], true)
					})
				} else if subBotSnap.Mounted && found {
					sheet := ui.Box(c.Key("compact-sub-sheet")).Absolute().Bottom(0).Left(0).Right(0).
						Height(drawerH).Clip().Background(p.PanelOpaque).ZIndex(2).
						BorderWidth(1, 0, 0, 0).BorderColor(liquidGlassBorder(p)).
						Shadow(0, -8, 20, 0, ui.RGBA(0, 0, 0, 0.14*subBotSnap.Progress))
					if !subBotSnap.Open {
						sheet.IgnoreInput(true)
					}
					if subBotSnap.TranslateY != 0 {
						sheet.Translate(0, subBotSnap.TranslateY)
					}
					if subBotSnap.Opacity < 0.999 {
						sheet.Opacity(subBotSnap.Opacity)
					}
					sheet.Children(func() {
						s.subagentPanel(c, p, t, s.sessions[t.ID], true)
					})
				}
			})
		} else {
			stage := ui.Row(c.Key("compact-sub-stage")).Grow(1).Fill().MinWidth(0).MinHeight(0)
			subProg := panelRevealProgress(stage, "compact-sub-open", subOpen, reduceMotion, resetPanels)
			stage.Children(func() {
				ui.Column(c).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(func() {
					s.conversation(c, p, t, found)
				})
				if subProg > 0.005 && found {
					const panelW = float32(438)
					ui.Box(c.Key("compact-sub-slot")).Width(panelW * subProg).FillHeight().MinHeight(0).Clip().Shrink(0).
						Material(wallpaperRightIslandMaterial(p, chrome.RightIslandBg, 0.56, 0.52, 18, bypassGlass)).
						BorderWidth(0, 0, 0, 1).BorderColor(liquidGlassBorder(p)).Children(func() {
						ui.Box(c).Width(panelW).FillHeight().MinHeight(0).
							Opacity(clampF32(subProg*1.15, 0, 1)).
							Translate((1-subProg)*26, 0).Children(func() {
							s.subagentPanel(c, p, t, s.sessions[t.ID], false)
						})
					})
				}
			})
		}
	default:
		if found && !s.composingNew {
			ui.Column(c).Grow(1).MinHeight(0).Children(func() {
				s.workspace(c, p, t, false)
				s.bottom(c, p, t, true)
			})
		} else {
			s.empty(c, p, s.tr("Choose a session"), s.tr("Files and changes are tied to the active session."), "", nil)
		}
	}
}

func (s *desktop) projectFor(id string) domain.Project {
	for _, pr := range s.snapshot.Projects {
		if pr.ID == id {
			return pr
		}
	}
	return domain.Project{}
}

func (s *desktop) sidebar(c *ui.Context, p palette, compact bool) {
	bar := c.TitleBar()
	headerH := max(bar.Height, 48)
	leftPad := float32(12)
	if !compact && bar.Left > 0 {
		leftPad = max(leftPad, bar.Left+10)
	}

	openNewSession := func() {
		if len(s.snapshot.Projects) == 0 {
			s.pickProject()
			return
		}
		targetProj := ""
		if ids := s.activeFilterProjectIDs(); len(ids) > 0 {
			targetProj = ids[0]
		}
		if targetProj == "" {
			if cur := s.projectFor(s.project); cur.ID != "" && !cur.Archived {
				targetProj = cur.ID
			}
		}
		if targetProj == "" {
			if vis := s.sortedVisibleProjects(); len(vis) > 0 {
				targetProj = vis[0].ID
			} else {
				targetProj = s.snapshot.Projects[0].ID
			}
		}
		if s.workbench.cliMode {
			s.openNewCLISession()
			return
		}
		s.openNewFor(targetProj)
	}

	brandMarkBadge := func() {
		ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
			vortexBrandMark(c, p, 15)
			ui.Text(c, buildinfo.ProductName).FontSize(14).FontWeight(700).LetterSpacing(-0.2).TextColor(p.Text).SingleLine().Shrink(0)
		})
	}

	if p.Nebula {
		s.nebulaSidebar(c, p, openNewSession)
		return
	}

	ui.Column(c).Fill().MinHeight(0).Background(p.Sidebar).BorderWidth(0, 1, 0, 0).BorderColor(p.SidebarBorder).Children(func() {
		if !compact {
			hdr := ui.Row(c).Height(headerH).Padding(0, 8, 0, leftPad).Gap(6).AlignItems(ui.Center).Shrink(0).DragWindow()
			if bar.Left == 0 {
				hdr.BorderWidth(0, 0, 1, 0).BorderColor(p.SidebarBorder)
			}
			hdr.Children(func() {
				if bar.Left > 0 {
					// macOS titlebar: [traffic lights] [|] [A] Vortex   ← →
					sidebarIconBtn(c, p, "collapse-sidebar", s.tr("Hide sidebar"), "mod+b", kubai.PanelLeft(), false, false).
						OnClick(func() { s.prefs.SidebarHidden = true })
					brandMarkBadge()
					ui.Spacer(c)
					ui.Row(c).Gap(1).AlignItems(ui.Center).Shrink(0).Children(func() {
						sidebarIconBtn(c, p, "nav-back", s.tr("Back"), "", kubai.ArrowLeft(), false, !s.canNavBack()).
							OnClick(s.navBack)
						sidebarIconBtn(c, p, "nav-forward", s.tr("Forward"), "", kubai.ArrowRight(), false, !s.canNavForward()).
							OnClick(s.navForward)
					})
				} else {
					brandMarkBadge()
					ui.Spacer(c)
					ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
						sidebarIconBtn(c, p, "nav-back", s.tr("Back"), "", kubai.ArrowLeft(), false, !s.canNavBack()).
							OnClick(s.navBack)
						sidebarIconBtn(c, p, "nav-forward", s.tr("Forward"), "", kubai.ArrowRight(), false, !s.canNavForward()).
							OnClick(s.navForward)
						sidebarIconBtn(c, p, "collapse-sidebar", s.tr("Hide sidebar"), "mod+b", kubai.PanelLeft(), false, false).
							OnClick(func() { s.prefs.SidebarHidden = true })
					})
				}
			})
		}

		// Recessed elevated Search capsule + compact Filter / Add Project / New Session row
		searchPadTop := float32(10)
		if !compact && bar.Left > 0 {
			searchPadTop = 4
		}
		ui.Column(c).Padding(searchPadTop, 10, 6, 10).Gap(6).Shrink(0).Children(func() {
			ui.Row(c).Height(32).Gap(5).AlignItems(ui.Center).Children(func() {
				searchBg := p.SurfaceRaised
				searchBorder := p.Border
				if p.Dark {
					searchBg = p.Surface
					searchBorder = p.BorderSubtle
				}
				searchRow := ui.Row(c).Grow(1).MinWidth(0).Height(30).Padding(0, 6, 0, 8).Gap(6).Radius(8).
					AlignItems(ui.Center).Background(searchBg).Border(1, searchBorder).Transition(p.Transition)
				if searchRow.FocusWithin() {
					searchRow.Background(p.SurfaceRaised).BorderColor(p.BorderStrong)
				} else if searchRow.Hovered() {
					searchRow.BorderColor(p.BorderStrong)
				}
				searchRow.Children(func() {
					ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
					in := glassTextInput(c.Key("search-sessions"), p, &s.search).
						Placeholder(s.tr("Search")).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Search sessions")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					if s.searchFocus {
						s.searchFocus = false
						in.Focus()
					}
					sbSearchRM := s.reduceMotion(c)
					ctrlSwapTr := searchControlSwapTransition(p, sbSearchRM, s.themeWave.active)
					if s.search != "" {
						clr := ui.ButtonBase(c.Key("clear-search")).Label(s.tr("Clear search")).
							Size(18, 18).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).
							Transition(ctrlSwapTr)
						if clr.Hovered() {
							clr.Background(p.SurfaceHover)
						}
						clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextMuted) }).
							OnClick(func() { s.search = ""; s.searchFocus = true })
					} else {
						ui.Row(c.Key("search-kbd-hint")).Height(18).Padding(0, 5).Radius(5).AlignItems(ui.Center).Shrink(0).
							Background(p.Surface).Border(1, p.BorderSubtle).Transition(ctrlSwapTr).Children(func() {
							ui.Text(c, shortcut("K")).Font(p.CodeFont).FontSize(9.5).TextColor(p.TextSubtle).SingleLine()
						})
					}
				})

				ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
					var addProjBtn ui.Element
					if len(s.snapshot.Projects) > 0 {
						s.sidebarProjectFilterPopover(c, p)
						addProjBtn = sidebarIconBtn(c, p, "add-project", s.tr("Add project"), "", kubai.FolderPlus(), false, !s.connected)
					} else {
						addProjBtn = sidebarIconBtn(c, p, "add-project", s.tr("Open project"), "", kubai.FolderPlus(), false, !s.connected)
					}
					addProjBtn.OnClick(func() {
						armModalTriggerFocus(addProjBtn, "project-picker", addProjBtn.FocusVisible())
						s.pickProject()
					})
					syncModalTriggerFocus(addProjBtn, "project-picker", s.picker.open, s.settings || s.paletteOpen)
					sidebarIconBtn(c, p, "new-session", s.tr("New session"), "mod+n", kubai.SquarePen(), s.composingNew, !s.connected || len(s.snapshot.Projects) == 0).
						OnClick(openNewSession)
				})
			})
		})

		s.sidebarModeNav(c, p)
		if s.workbench.cliMode {
			s.sidebarCLIWorkspaceBody(c, p)
		} else {
		// Flat inbox thread cards
		query := strings.ToLower(strings.TrimSpace(s.search))
		now := c.Now()
		var activeThreads, settledThreads []domain.Thread
		if len(s.snapshot.Projects) > 0 {
			activeThreads, settledThreads = s.splitInboxThreads(query)
		}

		ui.Scroll(c).Grow(1).MinHeight(0).FillWidth().ScrollbarInsets(4, 0, 6, 0).Children(func() {
			ui.Column(c).FillWidth().Padding(4, scrollbarGutter, 12, 10).Gap(6).Children(func() {
				if len(s.snapshot.Projects) == 0 {
					ui.Column(c).Padding(20, 14).Gap(10).Radius(12).AlignItems(ui.Center).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						ui.Box(c).Size(36, 36).Radius(10).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
							ui.Icon(c, kubai.FolderPlus()).FontSize(18).TextColor(p.Accent)
						})
						ui.Text(c, s.tr("No projects yet.")).FontSize(13).FontWeight(580).TextColor(p.Text)
						ui.Text(c, s.tr("Import a local folder or Git repository to start creating sessions.")).
							FontSize(12).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)
						lobeBtn(c, p, "empty-add-project", s.tr("Open project"), btnOpts{
							Variant:  action.Primary,
							Size:     ltheme.Small,
							Icon:     kubai.FolderPlus(),
							Disabled: !s.connected,
						}).OnClick(s.pickProject)
					})
					return
				}

				if len(activeThreads) == 0 && len(settledThreads) == 0 {
					if query != "" || len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly {
						display.Empty(c, display.EmptyProps{
							Icon:  kubai.Search(),
							Title: s.tr("No matching sessions."),
							Action: func() {
								if len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly || s.search != "" {
									lobeBtn(c, p, "reset-filters", s.tr("Clear filters"), btnOpts{
										Variant: action.Default,
										Size:    ltheme.Small,
									}).OnClick(func() {
										s.search, s.filterActiveOnly = "", false
										s.clearProjectFilter()
									})
								}
							},
						})
					} else {
						display.Empty(c, display.EmptyProps{
							Icon:        kubai.SquarePen(),
							Title:       s.tr("No sessions yet"),
							Description: s.tr("Create a session in the selected project to start working."),
							Action: func() {
								lobeBtn(c, p, "empty-new-session", s.tr("New session"), btnOpts{
									Variant:  action.Primary,
									Size:     ltheme.Small,
									Icon:     kubai.SquarePen(),
									Disabled: !s.connected,
								}).OnClick(func() { s.openNewFor(s.snapshot.Projects[0].ID) })
							},
						})
					}
					return
				}

				var runningThreads, idleThreads []domain.Thread
				for _, thread := range activeThreads {
					st := s.threadState(thread.ID)
					if st == domain.Running || st == domain.Dispatching {
						runningThreads = append(runningThreads, thread)
					} else {
						idleThreads = append(idleThreads, thread)
					}
				}
				reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
				hdrTr := sidebarGroupHeaderTransition(p, reduceMotion)
				if len(runningThreads) > 0 {
					ui.Row(c.Key("sb-hdr-running")).FillWidth().Padding(2, 4, 0, 4).AlignItems(ui.Center).Transition(hdrTr).Children(func() {
						ui.Text(c, s.tr("Running")).FontSize(11).FontWeight(580).TextColor(p.TextMuted).Grow(1)
						cntEl := ui.Text(c.Key("sb-run-cnt"), fmt.Sprint(len(runningThreads))).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
						if !reduceMotion && p.Transition.Duration >= 0 {
							cntEl.ContentTransition(ui.ContentTransition{Animation: &ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut}})
						}
					})
					for _, thread := range runningThreads {
						s.sidebarRunningCard(c, p, thread, now)
					}
					if len(idleThreads) > 0 {
						ui.Row(c.Key("sb-hdr-sessions")).FillWidth().Padding(6, 4, 0, 4).AlignItems(ui.Center).Transition(hdrTr).Children(func() {
							ui.Text(c, s.tr("Sessions")).FontSize(11).FontWeight(580).TextColor(p.TextSubtle).Grow(1)
						})
					}
				}
				for _, thread := range idleThreads {
					s.sessionCard(c, p, thread, now)
				}
			})
		})

		// Docked Settled section pinned at the bottom of the sidebar, right above Settings
		if len(settledThreads) > 0 {
			s.settledSection(c, p, settledThreads, query, now)
		}
		}

		// Balanced sidebar utility dock: Settings on left, quick tools + appearance toggle on right
		ui.Row(c).Shrink(0).Height(44).BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder).
			Padding(0, 10).Gap(4).AlignItems(ui.Center).Children(func() {
			settingsBtn := ui.ButtonBase(c.Key("settings-button")).Label(s.tr("Settings")).
				Height(28).Padding(0, 9, 0, 8).Gap(6).Radius(8).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			setFg := p.TextMuted
			if settingsBtn.Hovered() {
				settingsBtn.Background(p.SidebarRowHover)
				setFg = p.Text
			}
			settingsBtn.Children(func() {
				ui.Icon(c, kubai.Settings()).FontSize(14).TextColor(setFg).Shrink(0)
				ui.Text(c, s.tr("Settings")).FontSize(12).FontWeight(520).TextColor(setFg).SingleLine()
			}).OnClick(func() {
				armModalTriggerFocus(settingsBtn, "settings-modal", settingsBtn.FocusVisible())
				s.openSettings(-1, "")
			})
			if !settingsBtn.Focused() {
				overlay.Tooltip(c, settingsBtn, s.tr("Settings"), overlay.TooltipProps{Hotkey: "mod+comma"})
			}
			syncModalTriggerFocus(settingsBtn, "settings-modal", s.settings, s.paletteOpen || s.picker.open || s.needsConfirm)

			ui.Spacer(c)

			ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				sidebarIconBtn(c, p, "open-usage-stats", s.tr("Usage & stats"), "", kubai.BarChart(), false, false).
					OnClick(func() { s.openSettings(4, "") })
				sidebarIconBtn(c, p, "open-palette", s.tr("Command palette"), "mod+k", kubai.Command(), false, false).
					OnClick(s.openPalette)
				themeIcon := kubai.Moon()
				themeTip := s.tr("Switch to dark mode")
				if p.Dark {
					themeIcon = kubai.Sun()
					themeTip = s.tr("Switch to light mode")
				}
				sidebarIconBtn(c, p, "toggle-appearance", themeTip, "", themeIcon, false, false).
					OnClick(func() {
						if p.Dark {
							s.prefs.Appearance = "light"
						} else {
							s.prefs.Appearance = "dark"
						}
					})
			})
		})
	})
}

func filterCheckIcon(checked bool) *ui.SVG {
	if checked {
		return kubai.Check()
	}
	return nil
}

// sidebarProjectFilterPopover renders the searchable project scope filter:
// the trigger icon transforms into the selected project's icon (or stacked icons for multi-select),
// and each row exposes hover Project Settings (⚙) and Pin (📌) controls.
func (s *desktop) sidebarProjectFilterPopover(c *ui.Context, p palette, wide ...bool) {
	isWide := len(wide) > 0 && wide[0]
	selectedIDs := s.activeFilterProjectIDs()
	selectedProjects := make([]domain.Project, 0, len(selectedIDs))
	selectedNames := make([]string, 0, len(selectedIDs))
	for _, id := range selectedIDs {
		if pr := s.projectFor(id); pr.ID != "" {
			selectedProjects = append(selectedProjects, pr)
			selectedNames = append(selectedNames, pr.Name)
		}
	}

	tip := s.tr("Filter threads by project")
	if len(selectedNames) > 0 {
		tip += ": " + strings.Join(selectedNames, ", ")
	}
	if s.filterActiveOnly {
		tip += " · " + s.tr("Active only")
	}

	hasFilter := len(selectedProjects) > 0 || s.filterActiveOnly
	trigger := ui.ButtonBase(c.Key("sidebar-filter-menu")).Label(s.tr("Filter threads by project")).
		Cursor(ui.CursorPointer).Transition(p.Transition)
	if isWide {
		// Spacious, borderless project-filter trigger (30px height, 13px legible label, zero stacked white box).
		trigger.FillWidth().Height(30).Padding(0, 7, 0, 7).Gap(7).Radius(8).AlignItems(ui.Center).
			Background(ui.Transparent).Border(1, ui.Transparent)
		switch {
		case s.filterMenuOpen:
			trigger.Background(p.SidebarRowHover)
		case len(selectedProjects) > 0:
			trigger.Background(p.AccentSurface).BorderColor(p.AccentFill.Alpha(0.28))
		case trigger.Hovered():
			trigger.Background(p.SidebarRowHover)
		}
		label := s.tr("All projects")
		switch {
		case len(selectedProjects) == 1:
			label = selectedProjects[0].Name
		case len(selectedProjects) > 1:
			label = fmt.Sprintf(s.tr("%s and %d total"), selectedProjects[0].Name, len(selectedProjects))
		}
		trigger.Children(func() {
			switch {
			case len(selectedProjects) >= 2:
				ui.Row(c).AlignItems(ui.Center).Shrink(0).Children(func() {
					projectBadge(c, selectedProjects[0], p.Dark, 16)
					ui.Box(c).Margin(0, 0, 0, -5).Radius(4.5).Border(1.5, p.Sidebar).Children(func() {
						projectBadge(c, selectedProjects[1], p.Dark, 16)
					})
				})
			case len(selectedProjects) == 1:
				projectBadge(c, selectedProjects[0], p.Dark, 16)
			default:
				ui.Icon(c, kubai.Folder()).FontSize(14.5).TextColor(p.TextSubtle).Shrink(0)
			}
			lblCol := p.TextMuted
			if len(selectedProjects) > 0 || trigger.Hovered() || s.filterMenuOpen {
				lblCol = p.Text
			}
			ui.Text(c, label).FontSize(13).FontWeight(580).TextColor(lblCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			ui.Text(c, fmt.Sprintf("%d", len(s.sortedVisibleProjects()))).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle.Alpha(0.78)).SingleLine().Shrink(0)
			ui.Icon(c, kubai.ChevronsUpDown()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
		})
	} else {
		trigger.Size(26, 26).Radius(6).Center().Shrink(0)
	}
	switch {
	case isWide:
	case s.filterMenuOpen:
		trigger.Background(p.SidebarRowSelected)
	case hasFilter:
		trigger.Background(p.AccentSurface)
	case trigger.Hovered():
		trigger.Background(p.SidebarRowHover)
	}
	if !isWide {
		trigger.Children(func() {
			if len(selectedProjects) >= 2 {
				ui.Row(c).AlignItems(ui.Center).Children(func() {
					projectBadge(c, selectedProjects[0], p.Dark, 14)
					ui.Box(c).Margin(0, 0, 0, -5).Radius(4).Border(1.5, p.Sidebar).Children(func() {
						projectBadge(c, selectedProjects[1], p.Dark, 14)
					})
				})
			} else if len(selectedProjects) == 1 {
				projectBadge(c, selectedProjects[0], p.Dark, 17)
			} else {
				icCol := p.IconMuted
				if hasFilter || s.filterMenuOpen || trigger.Hovered() {
					icCol = p.Text
				}
				if s.filterActiveOnly {
					icCol = p.Accent
				}
				ui.Icon(c, kubai.ListFilter()).FontSize(14.5).TextColor(icCol)
			}
			if s.filterActiveOnly {
				ui.Box(c).Absolute().Top(2).Right(2).Size(5.5, 5.5).Radius(3).Background(p.Accent).Border(1, p.Sidebar)
			}
		})
	}
	overlay.Tooltip(c, trigger, tip, overlay.TooltipProps{})

	if trigger.Clicked() {
		s.filterMenuOpen = !s.filterMenuOpen
		if s.filterMenuOpen {
			s.projectFilterQuery = ""
			s.projectFilterFocus = true
		}
	}

	filterRM := s.reduceMotion(c)
	filterInstant := s.themeWave.active || p.Transition.Duration < 0
	filterPanelFocusWithin := false
	filterPressedOutside := false
	ui.PopoverBase(c.Key("sidebar-filter-pop"), trigger, &s.filterMenuOpen, func(panel ui.Element) {
		panel.AttachTo(trigger, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
		filterPanelFocusWithin = panel.FocusWithin()
		filterPressedOutside = panel.PressedOutside()
		panel.Width(284).Radius(14).Material(liquidDropdownMaterial(p, s.themeWave.active)).
			Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(panelCornerOpenTransition(motion.Bottom, filterRM, filterInstant))

		panel.Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				// Top search input (ComboboxSearchInput)
				ui.Row(c).FillWidth().Height(38).Padding(0, 10).Gap(7).AlignItems(ui.Center).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Icon(c, kubai.Search()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
					in := glassTextInput(c.Key("sidebar-filter-search"), p, &s.projectFilterQuery).
						Placeholder(s.tr("Search projects…")).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Search projects…")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					if s.projectFilterFocus {
						s.projectFilterFocus = false
						in.Focus()
					}
					if s.projectFilterQuery != "" {
						clr := ui.ButtonBase(c.Key("sidebar-filter-clear-q")).Label(s.tr("Clear search")).
							Size(18, 18).Radius(9).Center().Shrink(0).Cursor(ui.CursorPointer)
						if clr.Hovered() {
							clr.Background(settingsGlassHoverBg(p))
						}
						clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted) }).
							OnClick(func() { s.projectFilterQuery = ""; s.projectFilterFocus = true })
					} else {
						nebulaKbd(c, "Esc", p.TextMuted, p.BorderStrong)
					}
				})

				// Count threads per project for crisp spec 5.1 right-aligned counts.
				projCounts := make(map[string]int, len(s.snapshot.Projects))
				for _, th := range s.snapshot.Threads {
					projCounts[th.ProjectID]++
				}

				// Scrollable project list (All projects + active projects sorted pinned-first)
				q := strings.ToLower(strings.TrimSpace(s.projectFilterQuery))
				visibleProjects := s.sortedVisibleProjects()
				var matched []domain.Project
				for _, pr := range visibleProjects {
					if q == "" || strings.Contains(strings.ToLower(pr.Name+" "+pr.Path), q) {
						matched = append(matched, pr)
					}
				}
				showAllRow := q == "" || strings.Contains(strings.ToLower(s.tr("All projects")+" "+s.tr("Show all projects")+" all projects"), q)

				ui.Scroll(c.Key("sidebar-filter-list")).MaxHeight(272).FillWidth().ScrollbarInsets(4, 0, 4, 0).Children(func() {
					listCol := ui.Column(c.Key("sidebar-filter-col")).FillWidth().Padding(5, scrollbarGutter, 5, 5).Gap(1)
					totalRows := len(matched)
					if showAllRow {
						totalRows++
					}
					stagger := beginMenuStagger(c, listCol, "sidebar-filter", totalRows, filterRM, filterInstant)
					rowTr := menuRowReflowTransition(p, filterRM, filterInstant)
					var hlItems []menuHighlightItem
					var hlOwned bool
					hoverKey := ""
					listCol.Children(func() {
						if !showAllRow && len(matched) == 0 {
							ui.Row(c).FillWidth().Padding(18, 10).Center().Children(func() {
								ui.Text(c, s.tr("No matching projects.")).FontSize(12.5).TextColor(p.TextMuted)
							})
							return
						}

						visIdx := 0
						if showAllRow {
							allSelected := len(selectedIDs) == 0
							allText := s.tr("All projects")
							if p.Nebula {
								allText = s.tr("Show all projects")
							}
							allRow := ui.ButtonBase(c.Key("sidebar-filter-all")).Label(s.tr("All projects")).
								FillWidth().Height(30).Padding(0, 8).Gap(9).Radius(8).
								AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
							allHov := allRow.Hovered()
							if allSelected {
								styleGlassOptionRow(allRow, p, true, false)
							} else {
								allRow.Border(1, ui.Transparent)
								if allHov {
									paintElasticPillFallback(allRow, &hlOwned, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
										paintGlassHoverHighlight(pt, p, pr, 8, alpha)
									})
								}
							}
							allRow.Transition(rowTr)
							stagger.Apply(allRow, visIdx, 1)
							visIdx++
							hlItems = append(hlItems, menuHighlightItem{Key: "sidebar-filter-all", El: allRow})
							if allHov && !allSelected {
								hoverKey = "sidebar-filter-all"
							}
							allRow.Children(func() {
								ui.Icon(c, kubai.Layers()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
								ui.Text(c, allText).FontSize(12.5).FontWeight(480).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
								ui.Text(c, fmt.Sprintf("%d", len(s.snapshot.Threads))).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
							}).OnClick(func() {
								s.clearProjectFilter()
								s.filterMenuOpen = false
							})
							if len(matched) > 0 {
								div := ui.Box(c).FillWidth().Height(1).Margin(4, 4).Background(p.BorderSubtle)
								stagger.Apply(div, visIdx, 1)
							}
						}

						for _, pr := range matched {
							proj := pr
							isSelected := s.isProjectFiltered(proj.ID)
							actionClicked := false
							rowKey := "sidebar-filter-proj-" + proj.ID

							row := ui.ButtonBase(c.Key(rowKey)).Label(s.tr("Filter by project")+": "+proj.Name).
								FillWidth().Height(30).Padding(0, 6, 0, 8).Gap(8).Radius(8).
								AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
							rowHov := row.Hovered()
							if isSelected {
								styleGlassOptionRow(row, p, true, false)
							} else {
								row.Border(1, ui.Transparent)
								if rowHov {
									paintElasticPillFallback(row, &hlOwned, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
										paintGlassHoverHighlight(pt, p, pr, 8, alpha)
									})
								}
							}
							row.Transition(rowTr)
							stagger.Apply(row, visIdx, 1)
							visIdx++
							hlItems = append(hlItems, menuHighlightItem{Key: rowKey, El: row})
							if rowHov && !isSelected {
								hoverKey = rowKey
							}
							row.Children(func() {
								nebulaCheckbox(c, p, isSelected)
								projectBadge(c, proj, p.Dark, 16)
								ui.Text(c, proj.Name).FontSize(12.5).FontWeight(480).TextColor(p.Text).
									SingleLine().Ellipsis("…").Grow(1).MinWidth(0)

								// Right actions on hover (Settings + Pin) or clean thread count when idle
								if rowHov {
									ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
										cfgBtn := ui.ButtonBase(c.Key("sidebar-filter-cfg-"+proj.ID)).Label(s.tr("Project settings")+": "+proj.Name).
											Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
										if cfgBtn.Hovered() {
											cfgBtn.Background(settingsGlassHoverBg(p))
										}
										cfgBtn.Children(func() {
											ui.Icon(c, kubai.Settings()).FontSize(12.5).TextColor(p.IconMuted)
										})
										overlay.Tooltip(c, cfgBtn, s.tr("Project settings"), overlay.TooltipProps{})
										if cfgBtn.Clicked() {
											actionClicked = true
											filterPressedOutside = true
											s.openProjectSettings(proj.ID)
										}

										pinTip := s.tr("Pin project")
										if proj.Pinned {
											pinTip = s.tr("Unpin project")
										}
										pinBtn := ui.ButtonBase(c.Key("sidebar-filter-pin-"+proj.ID)).Label(pinTip+": "+proj.Name).
											Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
										if pinBtn.Hovered() {
											pinBtn.Background(settingsGlassHoverBg(p))
										}
										pinCol := p.IconMuted
										if proj.Pinned {
											pinCol = p.Accent
										}
										pinBtn.Children(func() {
											ui.Icon(c, kubai.Pin()).FontSize(12.5).TextColor(pinCol)
										})
										overlay.Tooltip(c, pinBtn, pinTip, overlay.TooltipProps{})
										if pinBtn.Clicked() {
											actionClicked = true
											nextPinned := !proj.Pinned
											s.updateProject(app.ProjectUpdateParams{
												ProjectID: proj.ID,
												Pinned:    &nextPinned,
											})
										}
									})
								} else {
									ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
										if proj.Pinned {
											ui.Icon(c, kubai.Pin()).FontSize(11).TextColor(p.Accent).Shrink(0)
										}
										ui.Text(c, fmt.Sprintf("%d", projCounts[proj.ID])).FontSize(11).FontFeatures("tnum").
											TextColor(p.TextSubtle).SingleLine()
									})
								}
							})

							if row.Clicked() && !actionClicked {
								if c.Modifiers()&ui.Shift != 0 {
									s.toggleProjectFilterKey(proj.ID)
								} else {
									s.setSingleProjectFilter(proj.ID)
									s.filterMenuOpen = false
								}
							}
						}
					})
					hlSnap := attachSlidingMenuHighlight(listCol, "sidebar-filter-hl", hoverKey, hlItems, menuHighlightOpts{
						Radius:       8,
						ReduceMotion: filterRM,
						Instant:      filterInstant,
					}, func(pt *ui.Painter, pr ui.Rect, _, _, alpha float32) {
						paintGlassHoverHighlight(pt, p, pr, 8, alpha)
					})
					hlOwned = hlSnap.Active
				})

				// Bottom strip (Spec 5.1, Screen 09): Shift multi-select hint + Project settings + Add project
				ui.Column(c).FillWidth().BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
					if !p.Nebula {
						actRow := ui.ButtonBase(c.Key("sidebar-filter-active")).Label(s.tr("Active only")).
							FillWidth().Height(30).Padding(0, 10).Gap(8).AlignItems(ui.Center).Justify(ui.Start).
							Cursor(ui.CursorPointer).Transition(p.Transition)
						if actRow.Hovered() {
							actRow.Background(p.SurfaceHover)
						}
						actRow.Children(func() {
							nebulaCheckbox(c, p, s.filterActiveOnly)
							ui.Text(c, s.tr("Active only")).FontSize(12).TextColor(p.Text).SingleLine().Grow(1)
						}).OnClick(func() { s.filterActiveOnly = !s.filterActiveOnly })
					}
					ui.Row(c).FillWidth().Padding(5, 10, 2, 10).AlignItems(ui.Center).Children(func() {
						ui.Text(c, s.tr("Hold Shift to multi-select")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
					})
					ui.Row(c).FillWidth().Height(30).Padding(0, 6, 4, 6).Gap(4).AlignItems(ui.Center).Children(func() {
						settingsBtn := ui.ButtonBase(c.Key("sidebar-filter-settings")).Label(s.tr("Project settings")).
							Height(24).Padding(0, 7).Gap(5).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if settingsBtn.Hovered() {
							settingsBtn.Background(p.SurfaceHover)
						}
						settingsBtn.Children(func() {
							ui.Icon(c, kubai.Settings()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
							ui.Text(c, s.tr("Project settings")).FontSize(11.5).FontWeight(500).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							targetProj := ""
							if len(selectedIDs) > 0 {
								targetProj = selectedIDs[0]
							} else if cur, ok := s.current(); ok && cur.ProjectID != "" {
								targetProj = cur.ProjectID
							} else if len(visibleProjects) > 0 {
								targetProj = visibleProjects[0].ID
							}
							filterPressedOutside = true
							s.filterMenuOpen = false
							s.openProjectSettings(targetProj)
						})

						ui.Spacer(c)

						addProjBtn := ui.ButtonBase(c.Key("sidebar-filter-add-proj")).Label(s.tr("Add project")).
							Height(24).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if addProjBtn.Hovered() {
							addProjBtn.Background(p.SurfaceHover)
						}
						addProjBtn.Children(func() {
							ui.Icon(c, kubai.FolderPlus()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
							ui.Text(c, s.tr("Add project")).FontSize(11.5).FontWeight(520).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							filterPressedOutside = true
							s.filterMenuOpen = false
							s.pickProject()
						})
					})
				})
			})
		})
	})
	syncPopoverFocus(trigger, "sidebar-filter-pop", s.filterMenuOpen, filterPanelFocusWithin, filterPressedOutside)
}

func (s *desktop) filteredInboxThreads(query string) []domain.Thread {
	type item struct {
		thread domain.Thread
		at     time.Time
		order  int
	}
	filterIDs := s.activeFilterProjectIDs()
	var list []item
	for i, th := range s.snapshot.Threads {
		if len(filterIDs) > 0 && !slices.Contains(filterIDs, th.ProjectID) {
			continue
		}
		if s.filterActiveOnly {
			st := s.threadState(th.ID)
			if st != domain.Running && st != domain.Dispatching && st != domain.Cancelling && st != domain.NeedsReconcile {
				continue
			}
		}
		proj := s.projectFor(th.ProjectID)
		if query != "" {
			haystack := strings.ToLower(proj.Name + " " + th.Title + " " + th.Branch + " " + proj.Branch + " " + th.Model + " " + th.Runtime)
			if !strings.Contains(haystack, query) {
				continue
			}
		}
		list = append(list, item{thread: th, at: s.threadActivityTime(th.ID), order: i})
	}
	slices.SortStableFunc(list, func(a, b item) int {
		if !a.at.IsZero() && !b.at.IsZero() && !a.at.Equal(b.at) {
			if a.at.After(b.at) {
				return -1
			}
			return 1
		}
		if !a.at.IsZero() && b.at.IsZero() {
			return -1
		}
		if a.at.IsZero() && !b.at.IsZero() {
			return 1
		}
		return cmp.Compare(a.order, b.order)
	})
	out := make([]domain.Thread, len(list))
	for i, it := range list {
		out[i] = it.thread
	}
	return out
}

func (s *desktop) threadActivityTime(id string) time.Time {
	var latest time.Time
	for _, r := range s.snapshot.Runs {
		if r.ThreadID == id && r.CreatedAt.After(latest) {
			latest = r.CreatedAt
		}
	}
	return latest
}

func (s *desktop) formatRelativeTime(now, at time.Time) string {
	if at.IsZero() {
		return ""
	}
	d := now.Sub(at)
	if d < 0 {
		d = 0
	}
	switch {
	case d < time.Minute:
		return s.tr("just now")
	case d < time.Hour:
		mins := int(d / time.Minute)
		if s.prefs.Language == "en" {
			return fmt.Sprintf("%dm", mins)
		}
		return fmt.Sprintf("%d %s", mins, s.tr("min"))
	case d < 24*time.Hour:
		hrs := int(d / time.Hour)
		if s.prefs.Language == "en" {
			return fmt.Sprintf("%dh", hrs)
		}
		return fmt.Sprintf("%d %s", hrs, s.tr("hr"))
	default:
		days := int(d / (24 * time.Hour))
		if s.prefs.Language == "en" {
			return fmt.Sprintf("%dd", days)
		}
		return fmt.Sprintf("%d %s", days, s.tr("d"))
	}
}

func (s *desktop) splitInboxThreads(query string) (active, settled []domain.Thread) {
	all := s.filteredInboxThreads(query)
	for _, th := range all {
		if s.isSettled(th.ID) {
			settled = append(settled, th)
		} else {
			active = append(active, th)
		}
	}
	return active, settled
}

func (s *desktop) settledSection(c *ui.Context, p palette, items []domain.Thread, query string, now time.Time) {
	open := query != "" || !s.prefs.SettledCollapsed
	reduceMotion := s.reduceMotion(c)
	sec := ui.Column(c.Key("settled-section")).Shrink(0).FillWidth().
		BorderWidth(1, 0, 0, 0).BorderColor(sidebarSectionDividerColor(p)).
		Padding(5, 8, 5, 8)
	prog := s.animatedDisclosureProgress(sec, "settled-fold", open, reduceMotion)
	sec.Children(func() {
		hdrLabel := fmt.Sprintf("%s · %d", s.tr("Settled"), len(items))
		hdr := ui.ButtonBase(c.Key("settled-toggle")).Label(s.tr("Settled")).FillWidth().Height(32).
			Padding(0, 8).Gap(7).Radius(8.5).Justify(ui.Start).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
		if hdr.Hovered() {
			hdr.Background(p.SidebarRowHover)
		}
		hdr.Children(func() {
			ui.Icon(c, kubai.Archive()).FontSize(13.5).TextColor(p.TextSubtle.Alpha(0.85)).Shrink(0)
			ui.Text(c, hdrLabel).FontSize(12).FontWeight(580).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
			ui.Spacer(c)
			ui.Icon(c, kubai.ChevronRight()).Size(12.5, 12.5).FontSize(12.5).TextColor(p.TextSubtle.Alpha(0.85)).
				Shrink(0).Rotate(90 * prog)
		}).OnClick(func() { s.prefs.SettledCollapsed = !s.prefs.SettledCollapsed })

		s.animatedDisclosureBody(c, sec, "settled-list", open, prog, func() {
			ui.Box(c).FillWidth().Padding(4, 0, 0, 0).Children(func() {
				ui.Scroll(c.Key("settled-scroll")).MaxHeight(220).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
					ui.Column(c).FillWidth().Gap(1).Opacity(0.86).Children(func() {
						for _, thread := range items {
							s.settledRow(c, p, thread, now)
						}
					})
				})
			})
		})
	})
}

func (s *desktop) settledRow(c *ui.Context, p palette, t domain.Thread, now time.Time) {
	selected := t.ID == s.visibleSessionSelection()
	proj := s.projectFor(t.ProjectID)
	projName := strings.TrimSpace(proj.Name)
	relTime := s.formatRelativeTime(now, s.threadActivityTime(t.ID))
	branch := t.Branch
	if branch == "" {
		branch = proj.Branch
	}

	actionClicked := false
	row := ui.ButtonBase(c.Key("settled-"+t.ID)).Label(t.Title).FillWidth().Height(34).Padding(0, 10, 0, 14).
		Gap(8.5).Radius(8).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
	switch {
	case selected:
		row.Background(ui.Transparent).Border(1, ui.Transparent).Draw(func(pt *ui.Painter, r ui.Rect) {
			paintLiquidActivePill(pt, r, 8, p, 1)
		})
	case row.Hovered():
		row.Background(p.SidebarRowHover).Border(1, ui.Transparent)
	default:
		row.Background(ui.Transparent).Border(1, ui.Transparent)
	}

	reopenOrTime := func() {
		if row.Hovered() {
			reopen := ui.ButtonBase(c.Key("reopen-"+t.ID)).Label(s.tr("Reopen session")).
				Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
			if reopen.Hovered() {
				reopen.Background(p.SurfaceHover)
			}
			reopen.Children(func() { ui.Icon(c, kubai.RotateCcw()).FontSize(13).TextColor(p.TextMuted) })
			overlay.Tooltip(c, reopen, s.tr("Reopen session"), overlay.TooltipProps{})
			if reopen.Clicked() {
				actionClicked = true
				s.setSettled(t.ID, false)
			}
		} else if relTime != "" {
			ui.Text(c, relTime).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
	}

	row.Children(func() {
		spec := agentColors(t.Runtime, p.Dark)
		ui.Box(c).Size(18, 18).Center().Shrink(0).Children(func() {
			if hasBrandLogo(t.Runtime) {
				runtimeLogoTinted(c, t.Runtime, 14, spec.LogoMono)
				return
			}
			name := runtimeName(t.Runtime)
			if name == "" {
				name = t.Runtime
			}
			ui.Text(c, monogramLetters(name)).FontSize(10).FontWeight(750).TextColor(spec.Acc).SingleLine()
		})
		titleColor := p.TextMuted
		if selected || row.Hovered() {
			titleColor = p.Text
		}
		singleProjCtx := s.isSingleProjectSidebarView()
		ui.Row(c).Grow(1).MinWidth(0).Height(20).Gap(6).AlignItems(ui.Center).Children(func() {
			ui.Text(c, t.Title).FontSize(13).FontWeight(480).TextColor(titleColor).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
			if !singleProjCtx && projName != "" && !row.Hovered() {
				sidebarProjectTag(c, p, proj, 72, selected, true)
			}
			reopenOrTime()
		})
	})
	if row.Clicked() && !actionClicked {
		s.selectThread(t)
		s.narrowPage = 1
	}
	s.threadContextMenu(c, p, row, t, branch, true)
}

func (s *desktop) threadContextMenu(c *ui.Context, p palette, target ui.Element, t domain.Thread, branch string, settled bool) {
	items := func() []overlay.MenuItem { return s.threadMenuItems(t, branch, settled) }
	if key := liquidContextMenu(c, target, items, p, s.themeWave.active); key != "" {
		s.handleThreadMenu(c, key, t, branch, settled)
	}
}

// threadMenuItems is shared by the row context menu and the sidebar 更多 button.
func (s *desktop) threadMenuItems(t domain.Thread, branch string, settled bool) []overlay.MenuItem {
	toggleLabel, toggleIcon := s.tr("Settle session"), kubai.CircleCheck()
	if settled {
		toggleLabel, toggleIcon = s.tr("Reopen session"), kubai.RotateCcw()
	}
	generating := s.titleGenInFlight[t.ID]
	regenLabel := s.tr("Regenerate title")
	if generating {
		regenLabel = s.tr("Generating title…")
	}
	proj := s.projectFor(t.ProjectID)
	items := []overlay.MenuItem{
		{Key: "toggle-settle", Label: toggleLabel, Icon: toggleIcon},
		{Key: "regen-title", Label: regenLabel, Icon: kubai.Sparkles(), Disabled: generating},
	}
	if proj.ID != "" {
		items = append(items, overlay.MenuItem{Divider: true})
		if !proj.Archived {
			filterLbl := s.tr("Filter by project")
			if s.isProjectFiltered(proj.ID) && len(s.activeFilterProjectIDs()) == 1 {
				filterLbl = s.tr("Show all projects")
			}
			items = append(items, overlay.MenuItem{Key: "filter-project", Label: filterLbl, Icon: kubai.ListFilter()})
		}
		items = append(items, overlay.MenuItem{Key: "project-settings", Label: s.tr("Project settings"), Icon: kubai.Settings()})
	}
	if branch != "" || t.Worktree != "" {
		items = append(items, overlay.MenuItem{Divider: true})
	}
	if branch != "" {
		items = append(items, overlay.MenuItem{Key: "copy-branch", Label: s.tr("Copy branch name"), Icon: kubai.GitBranch()})
	}
	if t.Worktree != "" {
		copyPathLabel := s.tr("Copy folder path")
		if showsWorktreeContext(t, proj) {
			copyPathLabel = s.tr("Copy worktree path")
		}
		items = append(items, overlay.MenuItem{Key: "copy-wt", Label: copyPathLabel, Icon: kubai.Copy()})
	}
	return items
}

func (s *desktop) handleThreadMenu(c *ui.Context, key string, t domain.Thread, branch string, settled bool) {
	proj := s.projectFor(t.ProjectID)
	switch key {
	case "toggle-settle":
		s.setSettled(t.ID, !settled)
	case "regen-title":
		s.generateThreadTitle(t.ID, "", "", true)
	case "filter-project":
		if s.isProjectFiltered(proj.ID) && len(s.activeFilterProjectIDs()) == 1 {
			s.clearProjectFilter()
		} else {
			s.setSingleProjectFilter(proj.ID)
		}
	case "project-settings":
		s.openProjectSettings(proj.ID)
	case "copy-branch":
		c.WriteClipboard(branch)
	case "copy-wt":
		c.WriteClipboard(t.Worktree)
	}
}

// isIsolatedWorktree reports whether thread t runs in a separate Git worktree
// directory distinct from its project's main checkout path.
func isIsolatedWorktree(t domain.Thread, proj domain.Project) bool {
	wt := strings.TrimSpace(t.Worktree)
	if wt == "" {
		return false
	}
	projPath := strings.TrimSpace(proj.Path)
	if projPath == "" {
		return isAutoWorktreeBranch(t.Branch, t.ID)
	}
	return platform.CanonicalPath(wt) != platform.CanonicalPath(projPath)
}

// showsWorktreeContext reports whether UI chrome should present worktree-specific
// labels and indicators for thread t. Worktree UI is shown only when the project
// explicitly opted into isolated worktrees (or for an isolated handoff task worker)
// AND the thread actually occupies an isolated worktree directory.
func showsWorktreeContext(t domain.Thread, proj domain.Project) bool {
	if !isIsolatedWorktree(t, proj) {
		return false
	}
	return t.WorkspaceMode == domain.WorkspaceWorktree || proj.EffectiveWorkspaceMode() == domain.WorkspaceWorktree || t.TaskID != ""
}

// splitAutoWorktreeBranch detects Vortex's auto-generated worktree branches ("vortex/<id>").
func splitAutoWorktreeBranch(branch string) (prefix, suffix string, ok bool) {
	b := strings.TrimSpace(branch)
	if sfx, matched := strings.CutPrefix(b, "vortex/"); matched && sfx != "" {
		return "vortex/", sfx, true
	}
	return "", "", false
}

// isAutoWorktreeBranch reports whether branch is an auto-generated internal worktree
// branch such as "vortex/<12+ hex>" or "<prefix>/<thread-id>".
func isAutoWorktreeBranch(branch, threadID string) bool {
	b := strings.TrimSpace(branch)
	if b == "" {
		return false
	}
	if threadID != "" {
		if pfx, sfx, ok := strings.Cut(b, "/"); ok && pfx != "" && sfx == threadID {
			return true
		}
	}
	_, suffix, ok := splitAutoWorktreeBranch(b)
	if !ok || len(suffix) < 12 {
		return false
	}
	for i := 0; i < len(suffix); i++ {
		ch := suffix[i]
		if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')) {
			return false
		}
	}
	return true
}

// displayThreadBranch returns a clean Git branch name for UI display.
// Auto-generated internal worktree branches resolve to the project's base
// branch (e.g. "main") so session cards and headers never leak internal IDs.
func displayThreadBranch(t domain.Thread, proj domain.Project) string {
	b := strings.TrimSpace(t.Branch)
	if b == "" || isAutoWorktreeBranch(b, t.ID) {
		return strings.TrimSpace(proj.Branch)
	}
	return b
}

func (s *desktop) sessionCard(c *ui.Context, p palette, t domain.Thread, now time.Time) {
	selected := t.ID == s.visibleSessionSelection()
	proj := s.projectFor(t.ProjectID)
	state := s.threadState(t.ID)
	relTime := s.formatRelativeTime(now, s.threadActivityTime(t.ID))
	rawBranch := strings.TrimSpace(t.Branch)
	if rawBranch == "" {
		rawBranch = strings.TrimSpace(proj.Branch)
	}
	displayBranch := displayThreadBranch(t, proj)

	actionClicked := false
	cardTr := sidebarRowTransition(p, c.Preferences().ReduceMotion || s.prefs.ReduceMotion)
	card := ui.ButtonBase(c.Key(t.ID)).Label(t.Title).Column().AlignItems(ui.Stretch).Justify(ui.Start).
		FillWidth().Padding(8, 10, 8, 11).Gap(5).Radius(8).Cursor(ui.CursorPointer).Transition(cardTr)

	switch {
	case selected:
		selBorder := p.Border
		if p.Dark {
			selBorder = p.BorderStrong.Alpha(0.85)
		}
		card.Background(p.SidebarRowSelected).Border(1, selBorder).Clip()
		card.Draw(func(pt *ui.Painter, r ui.Rect) {
			barH := max(float32(0), r.H-20)
			if barH > 4 {
				pt.Fill(ui.Rect{X: r.X + 2.5, Y: r.Y + 10, W: 2, H: barH}, p.Primary.Alpha(0.82), 1)
			}
		})
	case card.Hovered():
		card.Background(p.SidebarRowHover).Border(1, ui.Transparent)
	default:
		card.Background(ui.Transparent).Border(1, ui.Transparent)
	}

	card.Children(func() {
		// Row 1: Fixed 20px height so hovering in/out (relative time <-> settle action) never shifts card height.
		ui.Row(c).FillWidth().Height(20).AlignItems(ui.Center).Gap(6).Children(func() {
			projectBadge(c, proj, p.Dark, 17)
			projCol := p.TextMuted
			if selected {
				projCol = p.Text.Mix(p.TextMuted, 0.45)
			}
			ui.Text(c, proj.Name).FontSize(12).FontWeight(520).TextColor(projCol).
				SingleLine().Ellipsis("…").MinWidth(0).Grow(1)

			canSettle := state != domain.Running && state != domain.Dispatching && state != domain.Cancelling && state != domain.NeedsReconcile && state != domain.Queued
			switch {
			case state == domain.Running || state == domain.Dispatching:
				ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
					cardMode := orbWorking
					if activeRun, ok := s.active(t.ID); ok {
						var hist []domain.Entry
						if sv := s.sessions[t.ID]; sv != nil {
							hist = sv.history
						}
						cardMode = inferActiveOrbMode(hist, activeRun.ID, activeRun.State)
					}
					thinkingLogoOrb(c, "card-orb-"+t.ID, cardMode, 16, true, thinkingLogoSpec{
						Brand:     modelBrandSlug(t.Runtime, s.effectiveThreadModel(t)),
						Effort:    s.effectiveThreadEffort(t),
						Dark:      p.Dark,
						Theme:     p,
						StartMark: true,
					}, p.Text, ui.Element{}, 0, 0)
					lbl := s.tr("Active")
					if relTime != "" {
						lbl += " " + relTime
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(560).TextColor(p.Text).SingleLine()
				})
			case card.Hovered() && canSettle:
				settleBtn := ui.ButtonBase(c.Key("settle-"+t.ID)).Label(s.tr("Settle session")).
					Height(20).Padding(0, 6).Gap(3).Radius(6).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer)
				if settleBtn.Hovered() {
					settleBtn.Background(p.SurfaceHover)
				}
				settleBtn.Children(func() {
					ui.Icon(c, kubai.Check()).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
					ui.Text(c, s.tr("Settle")).FontSize(11).FontWeight(500).TextColor(p.TextMuted).SingleLine()
				})
				overlay.Tooltip(c, settleBtn, s.tr("Settle session"), overlay.TooltipProps{})
				if settleBtn.Clicked() {
					actionClicked = true
					s.setSettled(t.ID, true)
				}
			default:
				if state == domain.Failed {
					feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeError}, nil).AlignSelf(ui.Center)
				} else if state == domain.Cancelling || state == domain.NeedsReconcile {
					feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeWarning}, nil).AlignSelf(ui.Center)
				}
				if relTime != "" {
					ui.Text(c, relTime).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
			}
		})

		// Row 2: Crisp Thread Title
		titleColor := p.Text
		if !selected && !card.Hovered() {
			titleColor = p.Text.Mix(p.TextMuted, 0.14)
		}
		ui.Text(c, t.Title).FontSize(13).FontWeight(480).TextColor(titleColor).LineHeight(1.36).
			MaxLines(2).Ellipsis("…").MinWidth(0)

		// Row 3: Branch Name or Local Folder (+ optional Task pill) | Full-color AI Brand Logo
		ui.Row(c).FillWidth().Height(18).AlignItems(ui.Center).Gap(6).Children(func() {
			if displayBranch != "" {
				ui.Row(c).AlignItems(ui.Center).Gap(4).MinWidth(0).Children(func() {
					ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, displayBranch).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MinWidth(0)
				})
			} else {
				ui.Row(c).AlignItems(ui.Center).Gap(4).MinWidth(0).Children(func() {
					ui.Icon(c, kubai.Folder()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, s.tr("Local folder")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MinWidth(0)
				})
			}
			if t.TaskID != "" {
				ui.Text(c, s.tr("Task")).FontSize(10).FontWeight(580).TextColor(p.Accent).
					Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
			}
			ui.Spacer(c)
			if p.Nebula {
				agentTileBadge(c, t.Runtime, p.Dark, 16, false)
			} else {
				runtimeLogo(c, t.Runtime, 15)
			}
		})
	})
	if card.Clicked() && !actionClicked {
		s.selectThread(t)
		s.narrowPage = 1
	}
	s.threadContextMenu(c, p, card, t, rawBranch, false)
}

func (s *desktop) empty(c *ui.Context, p palette, title, body, actionLabel string, run func()) {
	emptyBg := p.Canvas
	if p.Nebula {
		emptyBg = ui.Transparent
	}
	ui.Column(c).Grow(1).MinHeight(0).MinWidth(0).FillWidth().Center().Padding(28).Background(emptyBg).Children(func() {
		ui.Column(c).MaxWidth(440).Gap(14).AlignItems(ui.Center).Children(func() {
			if p.Nebula {
				vortexBrandMark(c, p, 44)
			} else {
				heroOrbSquircle(c, p, "empty-hero-orb", 56, "")
			}
			ui.Text(c, title).FontSize(22).FontWeight(650).TextColor(p.Text).TextAlign(ui.Center)
			ui.Text(c, body).FontSize(13.5).LineHeight(1.55).TextAlign(ui.Center).TextColor(p.TextMuted)

			if run != nil {
				if p.Nebula {
					nebulaGradientButton(c, p, "empty-primary-action", actionLabel, kubai.Plus(), 34, !s.connected, run).Margin(8, 0, 0, 0)
				} else {
					lobeBtn(c, p, "empty-primary-action", actionLabel, btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Middle,
						Icon:     kubai.Plus(),
						Disabled: !s.connected,
					}).Margin(8, 0, 0, 0).OnClick(run)
				}
			}
		})
	})
}

func (s *desktop) stateColor(p palette, state domain.State) ui.Color {
	switch state {
	case domain.Running, domain.Dispatching:
		return p.Accent
	case domain.Cancelling, domain.NeedsReconcile:
		return p.Warning
	case domain.Failed:
		return p.Danger
	case domain.Completed:
		return p.Success
	default:
		return p.TextMuted
	}
}

func (s *desktop) stateTagColor(state domain.State) display.TagColor {
	switch state {
	case domain.Running, domain.Dispatching:
		return display.TagProcessing
	case domain.Cancelling, domain.NeedsReconcile:
		return display.TagWarning
	case domain.Failed:
		return display.TagError
	case domain.Completed:
		return display.TagSuccess
	default:
		return display.TagGray
	}
}

func (s *desktop) threadState(id string) domain.State {
	if s.indexRuns() {
		positions := s.threadRunPositions[id]
		if positions.active > 0 {
			return s.snapshot.Runs[positions.active-1].State
		}
		if positions.recent > 0 {
			return s.snapshot.Runs[positions.recent-1].State
		}
		return ""
	}
	var recent domain.State
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != id {
			continue
		}
		if recent == "" {
			recent = r.State
		}
		if isActiveRunState(r.State) {
			return r.State
		}
	}
	return recent
}

type paletteEntry struct {
	id, title, subtitle, group, hotkey string
	icon                               *ui.SVG
	project                            string
	runtimeID                          string
	run                                func()
}

func (s *desktop) commandPalette(c *ui.Context, p palette) {
	s.commandPaletteWithTrigger(c, p, false)
}

func (s *desktop) commandPaletteWithTrigger(c *ui.Context, p palette, openedByKbd bool) {
	if !s.paletteOpen {
		return
	}
	t, found := s.current()
	var all []paletteEntry
	for _, th := range s.snapshot.Threads {
		thread := th
		proj := s.projectFor(thread.ProjectID)
		sub := proj.Name
		if thread.Branch != "" {
			sub += " · " + thread.Branch
		}
		all = append(all, paletteEntry{
			id:        "thread:" + thread.ID,
			title:     thread.Title,
			subtitle:  sub,
			group:     s.tr("Sessions"),
			project:   proj.Name,
			runtimeID: thread.Runtime,
			run:       func() { s.selectThread(thread); s.narrowPage = 1 },
		})
	}
	if s.connected && s.project != "" {
		all = append(all, paletteEntry{
			id: "cmd:new-session", title: s.tr("New session"), subtitle: s.projectFor(s.project).Name,
			group: s.tr("Commands"), hotkey: "mod+n", icon: kubai.Plus(), run: s.openNew,
		})
	}
	if s.connected {
		all = append(all, paletteEntry{
			id: "cmd:open-project", title: s.tr("Open project"), group: s.tr("Commands"),
			icon: kubai.FolderPlus(), run: s.pickProject,
		})
	}
	all = append(all,
		paletteEntry{
			id: "cmd:toggle-sidebar", title: s.tr("Toggle sidebar"), group: s.tr("Commands"),
			hotkey: "mod+b", icon: kubai.PanelLeft(), run: func() { s.prefs.SidebarHidden = !s.prefs.SidebarHidden },
		},
	)
	if found {
		settleTitle, settleIcon := s.tr("Settle session"), kubai.CircleCheck()
		if s.isSettled(t.ID) {
			settleTitle, settleIcon = s.tr("Reopen session"), kubai.RotateCcw()
		}
		all = append(all,
			paletteEntry{
				id: "cmd:settle", title: settleTitle, group: s.tr("Commands"),
				hotkey: "mod+e", icon: settleIcon, run: func() { s.setSettled(t.ID, !s.isSettled(t.ID)) },
			},
			paletteEntry{
				id: "cmd:changes", title: s.tr("Inspect git changes"), group: s.tr("Commands"),
				icon: kubai.FileDiff(), run: func() { s.openWorkspaceTab(1) },
			},
			paletteEntry{
				id: "cmd:workspace", title: s.tr("Toggle workspace panel"), group: s.tr("Commands"),
				hotkey: "mod+\\", icon: kubai.PanelRight(), run: func() {
					s.toggleWorkspacePanel()
				},
			},
			paletteEntry{
				id: "cmd:git-log", title: s.tr("Toggle Git log"), group: s.tr("Commands"),
				hotkey: "mod+j", icon: kubai.GitBranch(), run: func() { s.toggleBottomDrawer(t) },
			},
		)
	}
	all = append(all,
		paletteEntry{
			id: "cmd:appearance", title: s.tr("Switch dark / light appearance"), group: s.tr("Commands"),
			icon: kubai.Moon(), run: func() {
				if s.prefs.Appearance == "dark" {
					s.prefs.Appearance = "light"
				} else {
					s.prefs.Appearance = "dark"
				}
			},
		},
		paletteEntry{
			id: "cmd:wb-board", title: "任务看板 (Task Board)", subtitle: "GitHub Issues · 人工建单 · AI 拆解任务",
			group: s.tr("Commands"), icon: kubai.Layers(), run: func() { s.setWorkbenchMode(workbenchBoard) },
		},
		paletteEntry{
			id: "cmd:wb-cli", title: "多标签 Agent 终端 (Tern CLI)", subtitle: "Claude · Codex · AGY 持久化多标签确认",
			group: s.tr("Commands"), icon: kubai.Terminal(), run: func() { s.setWorkbenchMode(workbenchCLI) },
		},
		paletteEntry{
			id: "cmd:wb-dag", title: "DAG 可视化编排工作台", subtitle: "XYFlow · Mu/Jev 判断路由 · 黑盒容器隔离",
			group: s.tr("Commands"), icon: kubai.GitFork(), run: func() { s.setWorkbenchMode(workbenchDAG) },
		},
		paletteEntry{
			id: "cmd:agents-launch", title: s.tr("Agents & Launch"), subtitle: "Codex · Claude Code · AGY",
			group: s.tr("Commands"), icon: kubai.Terminal(), run: func() { s.openSettings(1, "") },
		},
		paletteEntry{
			id: "cmd:project-settings", title: s.tr("Project settings"),
			group: s.tr("Commands"), icon: kubai.PanelsTopLeft(), run: func() { s.openProjectSettings(s.project) },
		},
		paletteEntry{
			id: "cmd:settings", title: s.tr("Settings"), group: s.tr("Commands"),
			hotkey: "mod+comma", icon: kubai.Settings(), run: func() { s.openSettings(-1, "") },
		},
	)

	query := strings.ToLower(strings.TrimSpace(s.paletteQuery))
	var matches []paletteEntry
	for _, item := range all {
		if query == "" || strings.Contains(strings.ToLower(item.title+" "+item.subtitle+" "+item.group), query) {
			matches = append(matches, item)
		}
	}
	if len(matches) == 0 {
		s.paletteIndex = 0
	} else if s.paletteIndex >= len(matches) {
		s.paletteIndex = 0
	} else if s.paletteIndex < 0 {
		s.paletteIndex = len(matches) - 1
	}

	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	rowTr := searchResultRowTransition(p, reduceMotion, instant)
	grpTr := searchGroupHeaderTransition(p, reduceMotion, instant)
	emptyTr := searchEmptyStateTransition(p, reduceMotion, instant)
	scrimTr := searchModalScrimTransition(p, reduceMotion, instant)
	modalTr := searchModalSurfaceTransition(p, reduceMotion, instant, openedByKbd)
	emitSearchFilterSnapshot("cmd-palette", searchFilterSnapshot{
		Query:         query,
		ResultCount:   len(matches),
		RowTransition: rowTr,
		ModalOpenDur:  modalTr.Duration,
		ReduceMotion:  reduceMotion,
	})

	if p.Nebula {
		// Spec 5.9, 30-command-palette: 600px opaque Nebula modal, 48px search header + Esc,
		// 10.5/650 group headers, 34px rows, 30px keyboard footer.
		ui.Overlay(c.Key("command-palette"), func() {
			ov := ui.Column(c.Key("command-palette-scrim")).Absolute().Left(0).Top(0).Right(0).Bottom(0).Modal().
				Material(modalScrimGlassMaterial(p, nebulaModalBackdropColor(p.Dark), 7)).
				AlignItems(ui.Center).Justify(ui.Start).Padding(110, 20, 20, 20).
				Transition(scrimTr)
			if ov.OverlayShortcut(0, ui.KeyEscape) {
				s.paletteOpen = false
			}
			ov.Children(func() {
				card := ui.Column(c.Key("command-palette-card")).Width(600).MaxWidth(600).Radius(16).
					Material(liquidDialogMaterial(p, s.themeWave.active)).Border(1, liquidGlassBorder(p)).
					Shadow(0, 30, 80, 0, liquidGlassShadow(p)).Clip().
					Transition(modalTr)
				if card.PressedOutside() {
					s.paletteOpen = false
				}
				card.Children(func() {
					ui.Row(c).FillWidth().Height(48).Padding(0, 14).Gap(10).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
						ui.Icon(c, kubai.Search()).FontSize(15).TextColor(p.IconMuted).Shrink(0)
						in := glassTextInput(c.Key("palette-query"), p, &s.paletteQuery).
							Placeholder(s.tr("Jump to session or run a command…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Command palette")).Grow(1).MinWidth(0).FontSize(14).TextColor(p.Text).FocusRing(false)
						if s.paletteFocus {
							s.paletteFocus = false
							in.Focus()
						}
						in.OnTextKey(func(key ui.TextKey) bool {
							switch key.Key {
							case ui.KeyDown:
								if len(matches) > 0 {
									s.paletteIndex = (s.paletteIndex + 1) % len(matches)
								}
								return true
							case ui.KeyUp:
								if len(matches) > 0 {
									s.paletteIndex = (s.paletteIndex - 1 + len(matches)) % len(matches)
								}
								return true
							case ui.KeyEnter:
								if len(matches) > 0 && s.paletteIndex >= 0 && s.paletteIndex < len(matches) {
									chosen := matches[s.paletteIndex]
									s.paletteOpen = false
									if chosen.run != nil {
										chosen.run()
									}
									return true
								}
							case ui.KeyEscape:
								s.paletteOpen = false
								return true
							case ui.KeyK:
								if key.Mods == ui.Cmd {
									s.paletteOpen = false
									return true
								}
							}
							return false
						})
						nebulaKbd(c, "Esc", p.TextMuted, p.BorderStrong)
					})

					ui.Scroll(c.Key("palette-list")).MaxHeight(360).FillWidth().ScrollbarInsets(4, 0, 4, 0).Children(func() {
						listCol := ui.Column(c.Key("palette-list-col")).Gap(2).Padding(6, scrollbarGutter, 6, 6).FillWidth()
						var hlItems []menuHighlightItem
						var selectedID, hoveredID string
						var hlActive bool
						paintPaletteHL := func(pt *ui.Painter, pr ui.Rect, _, selectedMix, alpha float32) {
							paintSearchHighlight(pt, pr, 8, p.SurfaceHover, p.SidebarRowSelected, p.Border, selectedMix, alpha)
						}
						listCol.Children(func() {
							if len(matches) == 0 {
								ui.Box(c.Key("pal-empty")).FillWidth().Transition(emptyTr).Children(func() {
									nebulaEmptyState(c, p, kubai.Search(), s.tr("No matching sessions."), "", "", nil)
								})
								return
							}
							lastGroup := ""
							for i, item := range matches {
								entry := item
								if entry.group != lastGroup {
									lastGroup = entry.group
									ui.Text(c.Key("pal-grp-"+lastGroup), lastGroup).FontSize(10.5).FontWeight(650).TextColor(p.TextSubtle).Padding(8, 10, 4, 10).Transition(grpTr)
								}
								isSel := i == s.paletteIndex
								row := ui.ButtonBase(c.Key(entry.id)).Label(entry.title).FillWidth().Height(34).
									Padding(0, 10).Gap(10).Radius(8).AlignItems(ui.Center).Justify(ui.Start).
									Border(1, ui.Transparent).Cursor(ui.CursorPointer).Transition(rowTr)
								hov := row.Hovered()
								if isSel {
									selectedID = entry.id
								}
								if hov {
									hoveredID = entry.id
								}
								hlItems = append(hlItems, menuHighlightItem{Key: entry.id, El: row, Selected: isSel})
								if isSel || hov {
									selMix := float32(0)
									if isSel {
										selMix = 1
									}
									row.Draw(func(pt *ui.Painter, r ui.Rect) {
										if hlActive {
											return
										}
										paintPaletteHL(pt, r, 0, selMix, 1)
									})
								}
								row.Children(func() {
									if entry.project != "" {
										projectMonogram(c, entry.project, p.Dark, 18)
									} else if entry.icon != nil {
										ui.Icon(c, entry.icon).FontSize(14).TextColor(p.IconMuted).Shrink(0)
									}
									ui.Text(c, entry.title).FontSize(13).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									if entry.subtitle != "" {
										ui.Text(c, entry.subtitle).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(180)
									}
									if entry.runtimeID != "" {
										runtimeLogo(c, entry.runtimeID, 14)
									}
									if entry.hotkey != "" {
										display.Hotkey(c, entry.hotkey, display.HotkeyProps{Compact: true, Size: ltheme.Small})
									}
								}).OnClick(func() {
									s.paletteOpen = false
									if entry.run != nil {
										entry.run()
									}
								})
							}
						})
						if len(hlItems) > 0 {
							activeKey, fromKbd := resolveMenuActiveHighlight(listCol, "cmd-palette-hl", selectedID, hoveredID)
							hlSnap := attachSlidingMenuHighlight(listCol, "cmd-palette-hl", activeKey, hlItems, menuHighlightOpts{
								ReduceMotion:      reduceMotion,
								Instant:           instant || p.Transition.Duration < 0,
								KeyboardTriggered: fromKbd,
							}, paintPaletteHL)
							hlActive = hlSnap.Active
						}
					})

					ui.Row(c).FillWidth().Height(30).Padding(0, 14).AlignItems(ui.Center).
						BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
						ui.Text(c, s.tr("↑ ↓ navigate · Enter select · Esc close")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					})
				})
			})
		})
		return
	}

	feedback.Modal(c.Key("command-palette"), &s.paletteOpen, feedback.ModalProps{
		Title:    s.tr("Command palette"),
		Width:    560,
		NoFooter: true,
	}, func() {
		ui.Column(c).Gap(10).Children(func() {
			in := field.SearchBar(c.Key("palette-query"), &s.paletteQuery, field.SearchBarProps{
				Placeholder: s.tr("Jump to session or run a command…"),
				Variant:     field.InputOutlined,
				Size:        ltheme.Middle,
			}).Label(s.tr("Command palette"))
			if s.paletteFocus {
				s.paletteFocus = false
				in.Focus()
			}
			in.OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyDown:
					if len(matches) > 0 {
						s.paletteIndex = (s.paletteIndex + 1) % len(matches)
					}
					return true
				case ui.KeyUp:
					if len(matches) > 0 {
						s.paletteIndex = (s.paletteIndex - 1 + len(matches)) % len(matches)
					}
					return true
				case ui.KeyEnter:
					if len(matches) > 0 && s.paletteIndex >= 0 && s.paletteIndex < len(matches) {
						chosen := matches[s.paletteIndex]
						s.paletteOpen = false
						if chosen.run != nil {
							chosen.run()
						}
						return true
					}
				case ui.KeyEscape:
					s.paletteOpen = false
					return true
				case ui.KeyK:
					if key.Mods == ui.Cmd {
						s.paletteOpen = false
						return true
					}
				}
				return false
			})

			ui.Scroll(c.Key("palette-list")).MaxHeight(340).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(4, 0, 4, 0).Children(func() {
				listCol := ui.Column(c.Key("palette-list-col")).Gap(2).FillWidth()
				var hlItems []menuHighlightItem
				var selectedID, hoveredID string
				var hlActive bool
				paintClassicHL := func(pt *ui.Painter, pr ui.Rect, _, selectedMix, alpha float32) {
					paintSearchHighlight(pt, pr, 8, p.Surface, p.SurfaceHover, ui.Transparent, selectedMix, alpha)
				}
				listCol.Children(func() {
					if len(matches) == 0 {
						ui.Box(c.Key("pal-empty")).FillWidth().Transition(emptyTr).Children(func() {
							display.Empty(c, display.EmptyProps{
								Icon:  kubai.Search(),
								Title: s.tr("No matching sessions."),
							})
						})
						return
					}
					lastGroup := ""
					for i, item := range matches {
						entry := item
						if entry.group != lastGroup {
							lastGroup = entry.group
							ui.Text(c.Key("pal-grp-"+lastGroup), lastGroup).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(8, 8, 4, 8).Transition(grpTr)
						}
						isSel := i == s.paletteIndex
						row := ui.ButtonBase(c.Key(entry.id)).Label(entry.title).FillWidth().MinHeight(38).
							Padding(6, 10).Gap(10).Radius(8).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(rowTr)
						hov := row.Hovered()
						if isSel {
							selectedID = entry.id
						}
						if hov {
							hoveredID = entry.id
						}
						hlItems = append(hlItems, menuHighlightItem{Key: entry.id, El: row, Selected: isSel})
						if isSel || hov {
							selMix := float32(0)
							if isSel {
								selMix = 1
							}
							row.Draw(func(pt *ui.Painter, r ui.Rect) {
								if hlActive {
									return
								}
								paintClassicHL(pt, r, 0, selMix, 1)
							})
						}
						row.Children(func() {
							if entry.project != "" {
								projectMonogram(c, entry.project, p.Dark, 20)
							} else if entry.icon != nil {
								ui.Icon(c, entry.icon).FontSize(15).TextColor(p.IconMuted).Shrink(0)
							}
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, entry.title).FontSize(13).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
								if entry.subtitle != "" {
									ui.Text(c, entry.subtitle).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
								}
							})
							if entry.runtimeID != "" {
								runtimeLogo(c, entry.runtimeID, 14)
							}
							if entry.hotkey != "" {
								display.Hotkey(c, entry.hotkey, display.HotkeyProps{Compact: true, Size: ltheme.Small})
							}
						}).OnClick(func() {
							s.paletteOpen = false
							if entry.run != nil {
								entry.run()
							}
						})
					}
				})
				if len(hlItems) > 0 {
					activeKey, fromKbd := resolveMenuActiveHighlight(listCol, "cmd-palette-hl", selectedID, hoveredID)
					hlSnap := attachSlidingMenuHighlight(listCol, "cmd-palette-hl", activeKey, hlItems, menuHighlightOpts{
						ReduceMotion:      reduceMotion,
						Instant:           instant || p.Transition.Duration < 0,
						KeyboardTriggered: fromKbd,
					}, paintClassicHL)
					hlActive = hlSnap.Active
				}
			})

			layout.Divider(c, layout.DividerProps{})
			ui.Row(c).Gap(12).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("↑ ↓ navigate · Enter select · Esc close")).FontSize(11).TextColor(p.TextSubtle)
			})
		})
	})
}

func (s *desktop) dialogs(c *ui.Context, p palette) {
	s.projectPickerModal(c, p)
	s.codexQuotaResetPickerModal(c, p)

	// Confirmation Modal (Spec 5.11, 40-remove-project-confirm: 440px, R=16, P=20, 36px Danger icon tile,
	// mono path block, secondary Cancel + solid Danger confirmation button).
	confirmTitle := s.confirmTitle
	if confirmTitle == "" {
		confirmTitle = s.tr("Confirm action")
	}
	confirmAction := s.confirmAction
	if confirmAction == "" {
		confirmAction = s.tr("Continue")
	}
	confirmIcon := s.confirmIcon
	if confirmIcon == nil {
		confirmIcon = kubai.Trash2()
	}
	if p.Nebula {
		if s.needsConfirm {
			reduceMotion := s.reduceMotion(c)
			scrimTr := overlayFadeTransition(p, reduceMotion)
			cardTr := settingsModalTransition(p, reduceMotion)
			emitModalA11ySnapshot("confirm-modal-scrim", scrimTr, reduceMotion)
			emitModalA11ySnapshot("confirm-modal-card", cardTr, reduceMotion)
			ui.Overlay(c.Key("confirm-modal"), func() {
				ov := ui.Column(c.Key("confirm-modal-scrim")).Absolute().Left(0).Top(0).Right(0).Bottom(0).Modal().
					Material(modalScrimGlassMaterial(p, nebulaModalBackdropColor(p.Dark), 7)).Center().Padding(20).
					Transition(scrimTr)
				if ov.OverlayShortcut(0, ui.KeyEscape) {
					s.needsConfirm = false
				}
				ov.Children(func() {
					card := ui.Column(c.Key("confirm-modal-card")).Width(440).MaxWidth(440).Padding(20).Gap(14).Radius(18).
						Material(liquidDialogMaterial(p, s.themeWave.active)).Border(1, liquidGlassBorder(p)).
						Shadow(0, 30, 80, 0, liquidGlassShadow(p)).
						Transition(cardTr)
					if card.PressedOutside() {
						s.needsConfirm = false
					}
					card.Children(func() {
						ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Start).Children(func() {
							ui.Box(c).Size(36, 36).Radius(10).Center().Shrink(0).
								Background(p.Danger.Alpha(0.14)).Border(1, p.Danger.Alpha(0.32)).Children(func() {
								ui.Icon(c, confirmIcon).FontSize(17).TextColor(p.Danger)
							})
							ui.Column(c).Grow(1).MinWidth(0).Gap(6).Children(func() {
								ui.Text(c, confirmTitle).FontSize(15).FontWeight(700).TextColor(p.Text)
								ui.Text(c, s.confirmLabel).FontSize(12.5).LineHeight(1.55).TextColor(p.TextMuted)
							})
						})
						if s.confirmPath != "" {
							ui.Row(c).FillWidth().Padding(8, 12).Radius(8).Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
								ui.Text(c, s.confirmPath).Font(p.CodeFont).FontSize(11.5).TextColor(p.Text).SingleLine().Ellipsis("…")
							})
						}
						ui.Row(c).FillWidth().Gap(8).Justify(ui.End).Padding(4, 0, 0, 0).Children(func() {
							nebulaSecondaryButton(c, p, "dismiss-confirmation", s.tr("Cancel"), nil, 30, false, func() {
								s.needsConfirm = false
							})
							nebulaDangerButton(c, p, "apply-confirmation", confirmAction, confirmIcon, 30, true, false, func() {
								s.needsConfirm = false
								if s.confirm != nil {
									s.confirm()
								}
							})
						})
					})
				})
			})
		}
		return
	}

	feedback.Modal(c.Key("confirm-modal"), &s.needsConfirm, feedback.ModalProps{
		Title:    confirmTitle,
		Width:    440,
		NoFooter: true,
	}, func() {
		ui.Column(c).Gap(16).Children(func() {
			ui.Text(c, s.confirmLabel).FontSize(13).LineHeight(1.55).TextColor(p.Text)
			ui.Row(c).Gap(8).Justify(ui.End).Children(func() {
				lobeBtn(c, p, "dismiss-confirmation", s.tr("Cancel"), btnOpts{Variant: action.Default}).
					OnClick(func() { s.needsConfirm = false })
				lobeBtn(c, p, "apply-confirmation", confirmAction, btnOpts{
					Variant: action.Default,
					Danger:  true,
				}).OnClick(func() {
					s.needsConfirm = false
					if s.confirm != nil {
						s.confirm()
					}
				})
			})
		})
	})
}

func (s *desktop) ask(label string, yes func()) {
	s.askWith("", label, "", yes)
}

func (s *desktop) askWith(title, label, actionLabel string, yes func()) {
	s.confirmTitle = title
	s.confirmLabel = label
	s.confirmPath = ""
	s.confirmAction = actionLabel
	s.confirmIcon = nil
	s.confirm = yes
	s.needsConfirm = true
}

func (s *desktop) askWithPath(title, label, path, actionLabel string, yes func()) {
	s.confirmTitle = title
	s.confirmLabel = label
	s.confirmPath = path
	s.confirmAction = actionLabel
	s.confirmIcon = nil
	s.confirm = yes
	s.needsConfirm = true
}

func (s *desktop) changeRun(method string, id string) {
	s.call(method, app.RunParams{RunID: id}, nil, nil)
}
