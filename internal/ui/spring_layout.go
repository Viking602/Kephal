package ui

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

const (
	workspaceOpenDuration = 280 * time.Millisecond
	workspaceSlideOffset  = 24
)

var workspaceOpenEase = ui.CubicBezier(0.35, 0, 0.25, 1)

func (s *desktop) atelierOpenNewSession() {
	if len(s.snapshot.Projects) == 0 {
		s.pickProject()
		return
	}
	if s.workbench.cliMode {
		s.openNewCLISession()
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
	s.openNewFor(targetProj)
}

func (s *desktop) atelierChangeStats(t domain.Thread, found bool) (files, added, removed int) {
	if !found {
		return 0, 0, 0
	}
	pv := s.panels[t.ID]
	if pv == nil || len(pv.changes) == 0 {
		return 0, 0, 0
	}
	files = len(pv.changes)
	for _, ch := range pv.changes {
		added += ch.Added
		removed += ch.Removed
	}
	return files, added, removed
}

// atelierShell renders the unified fused workbench shell shared across ALL color themes
// (Spring Missive, Nebula Glass, and all coding presets):
//  1. Full-width unified frameless top command bar (brand + branch chip + nav | quota + panel toggles)
//  2. Single freely resizable left sidebar card that magnetically snaps into a 48px floating icon rail
//  3. Elevated floating main stage island (+ collapsible right workspace & subagent floating islands)
func (s *desktop) atelierShell(c *ui.Context, p palette, t domain.Thread, found, resetPanels bool) {
	winW, winH := c.Size()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	// A native WebView resizes through the OS compositor. Commit its new
	// viewport once on dock toggles instead of resizing the HWND every frame.
	nativeStage := s.activeStageUsesNativeWebView()
	chrome := resolveAtelierChrome(p)

	s.prefs.Sidebar = clampSidebarWidth(s.prefs.Sidebar)
	maxSideW, canDockExpanded := atelierSidebarBudget(winW)
	if canDockExpanded {
		s.narrowSidebarDrawerOpen = false
	}
	sidebarCollapsed := s.prefs.SidebarHidden || !canDockExpanded
	expandedTargetW := min(s.prefs.Sidebar, maxSideW)
	wsT, wsFound := s.workspaceTarget(t, found)
	wsOpen := s.prefs.ShowWorkspace && wsFound
	if !canDockExpanded {
		expandedTargetW = atelierRailWidth
	} else if wsOpen {
		// Gently yield the expanded sidebar down toward sidebarMinWidth when Workspace is open
		// so medium desktop windows (e.g. 1160px laptops) can dock all 3 columns side by side
		// while preserving Conversation >= minConversationPaneWidth and Workspace >= minWorkspacePaneWidth.
		dockNeed := minConversationPaneWidth + minWorkspacePaneWidth + atelierStageGapWidth
		if availWithWS := winW - atelierBodyChromeWidth - dockNeed; availWithWS >= sidebarMinWidth {
			expandedTargetW = min(expandedTargetW, availWithWS)
		}
	}

	s.atelierTopCommandBar(c, p, chrome, t, found)
	s.noticeBar(c, p)

	body := ui.Row(c.Key("atelier-body")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).
		Padding(10, 10, 10, 10).Gap(0)

	// Compute current sidebar width: direct pointer tracking while dragging, smooth SoftEase
	// morphing between expanded width [216..maxSideW] and 48px minimal icon rail otherwise.
	// Always reserves >= minConversationPaneWidth for the main conversation stage.
	var curSideW float32
	if s.sidebarDragActive && canDockExpanded {
		curSideW = clampF32(s.sidebarDragRawW, atelierRailWidth, maxSideW)
		body.Jump("atelier-sidebar-w", curSideW)
	} else {
		if !canDockExpanded {
			s.sidebarDragActive = false
		}
		targetW := expandedTargetW
		dur := sidePanelOpenDur
		if sidebarCollapsed {
			targetW = atelierRailWidth
			dur = sidePanelCloseDur
		}
		if reduceMotion || nativeStage {
			curSideW = body.Jump("atelier-sidebar-w", targetW)
		} else {
			curSideW = clampF32(body.AnimateTo("atelier-sidebar-w", targetW, ui.Animation{
				Duration: dur,
				Ease:     motion.SoftEase,
			}), atelierRailWidth, max(atelierRailWidth, maxSideW))
		}
	}

	bodyResized := detectHostBoundsResized(body, "atelier-body")
	canDockSideChanged := detectBreakpointChanged(body, "atelier-can-dock-side", canDockExpanded)

	subOpen := s.subagentPanelOpen && found && !s.composingNew && s.workbench.mode == ""
	s.syncSubagentPanelOpenState(subOpen)
	subProg := panelRevealProgress(body, "atelier-sub-open", subOpen, reduceMotion, resetPanels)
	sbDrawerOpen := !canDockExpanded && s.narrowSidebarDrawerOpen
	sbDrawerKbd := s.syncNarrowSidebarOpenState(sbDrawerOpen)
	sbDrawerW := clampF32(s.prefs.Sidebar, sidebarMinWidth, max(sidebarMinWidth, min(float32(300), winW-120)))
	sbOvSnap := evalDrawerReveal(c, body, "atelier-sb-overlay-drawer", sbDrawerOpen, sbDrawerKbd, reduceMotion, resetPanels, s.themeWave.active || bodyResized || canDockSideChanged, -sbDrawerW, 0)

	stageW := max(winW-curSideW-atelierBodyChromeWidth, 0)
	// Resize a native WebView once. The regular stage can yield space in step
	// with the workspace reveal, so the conversation and panel move together.
	stageFitsDock := stageW >= minConversationPaneWidth+minWorkspacePaneWidth+atelierStageGapWidth
	nativeDock := nativeStage && stageFitsDock
	wsProg := workspaceRevealProgress(body, wsOpen, reduceMotion || nativeDock || resetPanels || s.wsExpanded)
	wsAnimating := !s.wsExpanded && ((wsOpen && wsProg < 0.995) || (!wsOpen && wsProg > 0.005))
	dockSideW := curSideW
	if !s.sidebarDragActive && !sidebarCollapsed && canDockExpanded {
		// While an expanded sidebar yields for an opening workspace or re-expands for a
		// closing workspace on a medium window (e.g. 1160px), keep evaluating dock
		// eligibility against the yielded sidebar width only while the live stage fits
		// Conversation plus the currently revealed workspace fraction. When collapsing
		// the sidebar to the 48px rail (sidebarCollapsed), stay on live curSideW so an
		// already-open overlay workspace keeps its scrim and never overflows before the
		// rail animation frees enough room to dock.
		targetSideW := expandedTargetW
		if !wsOpen && wsProg > 0.005 {
			dockNeed := minConversationPaneWidth + minWorkspacePaneWidth + atelierStageGapWidth
			if availWithWS := winW - atelierBodyChromeWidth - dockNeed; availWithWS >= sidebarMinWidth {
				targetSideW = min(targetSideW, availWithWS)
			}
		}
		if candSideW := min(curSideW, targetSideW); candSideW < curSideW {
			needNow := minConversationPaneWidth + (minWorkspacePaneWidth+atelierStageGapWidth)*wsProg
			if stageW >= needNow-1 {
				dockSideW = candSideW
			}
		}
	}
	dockStageW := max(winW-dockSideW-atelierBodyChromeWidth, 0)
	wsCanDock, wsMinMainPct, wsMaxMainPct := atelierWorkspaceSplitBounds(dockStageW)
	liveCanDock, liveMin, liveMax := atelierWorkspaceSplitBounds(stageW)
	if liveCanDock {
		wsMinMainPct, wsMaxMainPct = liveMin, liveMax
	}
	wsDocked := wsOpen && wsCanDock
	subDockRight, subDockW := atelierSubagentDockWidth(stageW, wsDocked)
	wsStageW := stageW
	if subProg > 0.005 && subDockRight && found && !s.composingNew {
		wsStageW = max(stageW-subDockW*subProg-atelierStageGapWidth, 0)
		wsDockStageW := max(dockStageW-subDockW*subProg-atelierStageGapWidth, 0)
		wsCanDock, wsMinMainPct, wsMaxMainPct = atelierWorkspaceSplitBounds(wsDockStageW)
		liveCanDock, liveMin, liveMax = atelierWorkspaceSplitBounds(wsStageW)
		if liveCanDock {
			wsMinMainPct, wsMaxMainPct = liveMin, liveMax
		}
		if wsCanDock && !liveCanDock {
			needNow := minConversationPaneWidth + (minWorkspacePaneWidth+atelierStageGapWidth)*wsProg
			if wsStageW < needNow-1 {
				wsCanDock = false
			}
		}
		wsDocked = wsOpen && wsCanDock
	}
	subBottomOpen := subOpen && !subDockRight && found && !s.composingNew
	if !wsDocked || !liveCanDock || wsProg < 0.995 {
		s.wsDragActive = false
	}
	wsCanDockChanged := detectBreakpointChanged(body, "atelier-ws-can-dock", wsCanDock)
	wsOverlayW := clampF32(stageW*0.58, minWorkspacePaneWidth, max(minWorkspacePaneWidth, min(float32(460), stageW-36)))
	wsOverlayOpen := !wsCanDock && !s.wsExpanded && wsOpen && wsFound
	wsOvSnap := evalDrawerReveal(c, body, "atelier-ws-overlay-drawer", wsOverlayOpen, false, reduceMotion, resetPanels, s.themeWave.active || bodyResized || wsCanDockChanged, wsOverlayW, 0)
	s.workbench.wsOverlayOpen = !wsCanDock && !s.wsExpanded && wsOvSnap.Mounted && wsFound

	body.Children(func() {
		// ── Zone 2: Single Morphing Sidebar Card (Expanded <-> 48px Minimal Icon Rail) ──
		s.atelierMorphSidebar(c, p, chrome, t, found, curSideW, expandedTargetW, sidebarCollapsed, canDockExpanded, nativeStage && !reduceMotion && !resetPanels)

		// ── Interactive 10px Resize Gutter with Magnetic Snap Feedback ──
		if canDockExpanded {
			s.atelierResizeGutter(c, p, chrome, curSideW, maxSideW)
		} else {
			ui.Box(c.Key("atelier-sidebar-gap")).Width(10).FillHeight().MinHeight(0).Shrink(0)
		}

		// ── Zone 3 & 4: Main Stage Floating Island + Collapsible Right Floating Islands ──
		ui.Row(c.Key("atelier-stage-wrap")).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Gap(atelierStageGapWidth).Children(func() {
			renderMain := func() {
				s.atelierMainIsland(c, p, chrome, t, found, winH, subBottomOpen, reduceMotion, resetPanels)
			}

			// Keep a single structurally persistent split tree across closed, animating, and
			// docked workspace states so toggling the right panel NEVER unmounts/remounts
			// atelier-main-island (preventing chat flash, scroll reset, and session-switch replay)
			// and never remounts atelier-ws-island when the slide animation settles.
			type wsExpandState struct {
				initialized bool
				wasExpanded bool
				mode        string // "ws-expand" or "ws-restore"
				startedAt   time.Time
				dur         time.Duration
				active      bool
				rmRun       bool
				lastStageW  float32
				hasStageW   bool
			}
			splitRow := ui.Row(c.Key("atelier-workspace-split")).Grow(1).Fill().MinWidth(0).MinHeight(0).Gap(0)
			wsExpandedFull := wsOpen && s.wsExpanded && wsFound
			wsDockedVisible := !wsExpandedFull && wsCanDock && wsProg > 0.005 && wsFound
			wsSettledDocked := wsDocked && liveCanDock && !s.wsExpanded && wsProg >= 0.995
			expSt := ui.Local(splitRow, "ws-exp-st", func() wsExpandState { return wsExpandState{} })
			stageResized := expSt.hasStageW && wsStageW > 1 && absF32(wsStageW-expSt.lastStageW) > 1.0
			if wsStageW > 1 {
				expSt.lastStageW, expSt.hasStageW = wsStageW, true
			}
			if !expSt.initialized {
				expSt.initialized = true
				expSt.wasExpanded = wsExpandedFull
			} else if wsExpandedFull != expSt.wasExpanded {
				expSt.wasExpanded = wsExpandedFull
				if resetPanels || s.themeWave.active || (!wsExpandedFull && !wsSettledDocked) {
					expSt.active = false
				} else {
					if wsExpandedFull {
						expSt.mode = "ws-expand"
					} else {
						expSt.mode = "ws-restore"
					}
					expSt.startedAt = c.Now()
					expSt.active = true
					if reduceMotion {
						expSt.rmRun = true
						expSt.dur = reduceMotionFadeDur
					} else {
						expSt.rmRun = false
						expSt.dur = workspaceOpenDuration
					}
				}
			} else if expSt.active && (stageResized || resetPanels || s.themeWave.active || s.wsDragActive) {
				expSt.active = false
			}
			var wsExpK, wsExpBodyAlpha, wsExpStageAlpha float32 = 1, 1, 1
			wsExpInFlight := false
			wsExpDur := time.Duration(0)
			if expSt.active {
				el := c.Now().Sub(expSt.startedAt)
				if el < 0 {
					el = 0
				}
				if expSt.dur <= 0 || el >= expSt.dur {
					expSt.active = false
				} else {
					raw := clamp01(float32(el) / float32(expSt.dur))
					wsExpInFlight = true
					wsExpDur = expSt.dur
					c.AnimationFrame()
					if expSt.rmRun || reduceMotion {
						wsExpK = ui.EaseOut(raw)
						wsExpStageAlpha = wsExpK
					} else {
						wsExpK = motion.SoftEase(raw)
						wsExpBodyAlpha = clamp01((wsExpK - 0.35) / 0.65)
					}
				}
			}
			emitCardExpandSnapshot("ws-expand", cardExpandSnapshot{
				Mode:         expSt.mode,
				Progress:     wsExpK,
				ScaleX:       1,
				ScaleY:       1,
				BodyAlpha:    wsExpBodyAlpha,
				StageAlpha:   wsExpStageAlpha,
				Duration:     wsExpDur,
				InFlight:     wsExpInFlight,
				ReduceMotion: reduceMotion,
			})

			splitRow.Children(func() {
				renderWorkspace := func(moving bool, opacity float32) {
					s.atelierFloatingRightIsland(c, p, chrome, "atelier-ws-island", moving, func() {
						ui.Box(c.Key("workspace-reveal-content")).Fill().MinWidth(0).MinHeight(0).
							Opacity(opacity).Children(func() { s.workspace(c, p, wsT, moving) })
					})
				}

				usableW := max(wsStageW-atelierStageGapWidth, minConversationPaneWidth+minWorkspacePaneWidth)
				minMainW := minConversationPaneWidth
				maxMainW := max(minMainW, usableW-minWorkspacePaneWidth)
				effMain := clampF32(s.prefs.Main, wsMinMainPct, wsMaxMainPct)
				curMainW := clampF32(usableW*(effMain/100), minMainW, maxMainW)
				if s.wsDragActive {
					curMainW = clampF32(s.wsDragRawMainW, minMainW, maxMainW)
				}
				wsW := max(minWorkspacePaneWidth, usableW-curMainW)

				if !wsExpandedFull {
					mainSlot := ui.Box(c.Key("atelier-ws-main-slot")).Grow(1).FillHeight().MinHeight(0)
					if wsSettledDocked {
						mainSlot.MinWidth(minMainW)
					} else {
						mainSlot.MinWidth(0)
					}
					if wsExpInFlight && expSt.mode == "ws-restore" {
						if expSt.rmRun || reduceMotion {
							mainSlot.Opacity(wsExpStageAlpha)
						} else {
							mainSlot.Opacity(wsExpBodyAlpha)
						}
					}
					mainSlot.Children(renderMain)
				}

				if wsExpandedFull {
					rightSlot := ui.Box(c.Key("atelier-ws-right-slot")).Grow(1).Fill().MinWidth(0).MinHeight(0)
					if reduceMotion {
						if wsExpInFlight {
							rightSlot.Opacity(wsExpStageAlpha)
						}
					} else if !resetPanels && !nativeStage {
						rightSlot.ZIndex(1).Transition(workspaceExpandTransition())
					}
					rightSlot.Children(func() {
						ui.Box(c.Key("atelier-ws-right-inner")).Fill().MinWidth(0).MinHeight(0).Children(func() {
							renderWorkspace(false, 1)
						})
					})
				} else if wsDockedVisible {
					if wsSettledDocked {
						s.atelierWorkspaceResizeGutter(c, p, curMainW, usableW, minMainW, maxMainW, wsMinMainPct, wsMaxMainPct)
					} else {
						ui.Box(c.Key("atelier-workspace-splitter")).Width(atelierStageGapWidth * wsProg).FillHeight().MinHeight(0).Shrink(0)
					}
					rightSlot := ui.Box(c.Key("atelier-ws-right-slot")).FillHeight().MinHeight(0).Shrink(0)
					if wsSettledDocked {
						rightSlot.Width(wsW)
						if reduceMotion {
							if wsExpInFlight && expSt.mode == "ws-restore" {
								rightSlot.Opacity(wsExpStageAlpha)
							}
						} else if !resetPanels {
							if s.wsDragActive {
								// Keep the transition record alive without Exit while dragging
								// so starting a splitter drag never spawns an exit ghost.
								rightSlot.Transition(ui.ElementTransition{})
							} else if nativeDock {
								rightSlot.ZIndex(1).Transition(workspaceDockTransition())
							} else if wsExpInFlight && expSt.mode == "ws-restore" {
								rightSlot.ZIndex(1).Transition(workspaceRestoreTransition())
							}
						}
					} else {
						rightSlot.Width(wsW * wsProg).Clip()
					}
					rightSlot.Children(func() {
						inner := ui.Box(c.Key("atelier-ws-right-inner")).FillHeight().MinHeight(0)
						if wsSettledDocked {
							inner.FillWidth()
						} else {
							inner.Width(wsW).Translate((1-wsProg)*workspaceSlideOffset, 0)
						}
						inner.Children(func() {
							renderWorkspace(wsAnimating || s.wsDragActive, wsProg)
						})
					})
				}
			})

			if subProg > 0.005 && subDockRight && found && !s.composingNew {
				ui.Box(c.Key("atelier-sub-slot")).Width(subDockW * subProg).FillHeight().MinHeight(0).Clip().Shrink(0).Children(func() {
					ui.Box(c).Width(subDockW).FillHeight().MinHeight(0).
						Opacity(clampF32(subProg*1.15, 0, 1)).
						Translate((1-subProg)*22, 0).Children(func() {
						s.atelierFloatingRightIsland(c, p, chrome, "atelier-sub-island", subProg < 0.995, func() {
							s.subagentPanel(c, p, t, s.sessions[t.ID], false)
						})
					})
				})
			}

			// Floating Workspace overlay sheet when the stage is too narrow to dock
			// Conversation/CLI (>=620px) + Workspace (>=280px) side by side.
			if !wsCanDock && !s.wsExpanded && wsOvSnap.Mounted && wsFound {
				scrimCol := ui.RGBA(12, 16, 28, 0.16*wsOvSnap.ScrimAlpha)
				if p.Dark {
					scrimCol = ui.RGBA(0, 0, 0, 0.36*wsOvSnap.ScrimAlpha)
				}
				wsLayer := ui.Box(c.Key("atelier-ws-overlay-layer")).Absolute().Top(0).Bottom(0).Left(0).Right(0).Clip()
				if !wsOvSnap.Open {
					wsLayer.IgnoreInput(true)
				}
				wsLayer.Children(func() {
					ui.Box(c.Key("atelier-ws-overlay-scrim")).Fill().Radius(14).Background(scrimCol).
						OnClick(func() { s.prefs.ShowWorkspace = false })
					panel := ui.Box(c.Key("atelier-ws-overlay-panel")).Absolute().Top(0).Bottom(0).Right(0).
						Width(wsOverlayW).MinHeight(0).Radius(14).Background(p.PanelOpaque).ZIndex(2)
					if wsOvSnap.TranslateX != 0 {
						panel.Translate(wsOvSnap.TranslateX, 0)
					}
					if wsOvSnap.Opacity < 0.999 {
						panel.Opacity(wsOvSnap.Opacity)
					}
					panel.Children(func() {
						s.atelierFloatingRightIsland(c, p, chrome, "atelier-ws-island-overlay", wsOvSnap.InFlight, func() {
							s.workspace(c, p, wsT, wsOvSnap.InFlight)
						})
					})
				})
			}
		})

		// Floating expanded sidebar drawer when the window is narrower than atelierExpandedMinWindow
		// and the user explicitly toggles the sidebar open from the 48px icon rail.
		if !canDockExpanded && sbOvSnap.Mounted {
			scrimCol := ui.RGBA(12, 16, 28, 0.18*sbOvSnap.ScrimAlpha)
			if p.Dark {
				scrimCol = ui.RGBA(0, 0, 0, 0.42*sbOvSnap.ScrimAlpha)
			}
			sbLayer := ui.Box(c.Key("atelier-sb-overlay-layer")).Absolute().Top(10).Bottom(10).Left(10).Right(10).Clip()
			if !sbOvSnap.Open {
				sbLayer.IgnoreInput(true)
			}
			sbLayer.Children(func() {
				ui.Box(c.Key("atelier-sb-overlay-scrim")).Fill().Radius(14).Background(scrimCol).
					OnClick(func() { s.narrowSidebarDrawerOpen = false })
				card := ui.Box(c.Key("atelier-sb-overlay-card")).Absolute().Top(0).Bottom(0).Left(0).
					Width(sbDrawerW).MinHeight(0).Radius(14).Clip().ZIndex(2).
					Background(p.PanelOpaque).
					Border(1, chrome.SidebarBorder).
					Shadow(0, 14, 34, 0, chrome.SidebarShadow)
				if sbOvSnap.TranslateX != 0 {
					card.Translate(sbOvSnap.TranslateX, 0)
				}
				if sbOvSnap.Opacity < 0.999 {
					card.Opacity(sbOvSnap.Opacity)
				}
				card.Children(func() {
					s.atelierExpandedSidebar(c, p, chrome, t, found, false)
				})
			})
		}
	})
}

func workspaceRevealProgress(body ui.Element, open, instant bool) float32 {
	const key = "atelier-ws-open"
	target := boolToF32(open)
	if instant {
		return body.Jump(key, target)
	}
	if !open {
		return clamp01(body.AnimateTo(key, target, ui.Animation{Duration: sidePanelCloseDur, Ease: motion.SoftEase}))
	}
	return clamp01(body.AnimateTo(key, target, ui.Animation{Duration: workspaceOpenDuration, Ease: workspaceOpenEase}))
}

func workspaceDockTransition() ui.ElementTransition {
	return ui.ElementTransition{
		Duration:     workspaceOpenDuration,
		Ease:         workspaceOpenEase,
		ExitDuration: sidePanelCloseDur,
		ExitEase:     ui.EaseOut,
		Position:     true,
		Width:        true,
		ScaleContent: true,
		Enter:        &ui.Motion{X: workspaceSlideOffset},
		Exit:         &ui.Motion{Opacity: 1, XPercent: 100, X: 10},
	}
}

func workspaceExpandTransition() ui.ElementTransition {
	return ui.ElementTransition{
		Duration:     workspaceOpenDuration,
		Ease:         workspaceOpenEase,
		Position:     true,
		Width:        true,
		ScaleContent: true,
		Enter:        &ui.Motion{X: workspaceSlideOffset},
	}
}

func workspaceRestoreTransition() ui.ElementTransition {
	return ui.ElementTransition{
		Duration:     workspaceOpenDuration,
		Ease:         workspaceOpenEase,
		Position:     true,
		Width:        true,
		ScaleContent: true,
	}
}

// atelierMorphSidebar renders the single floating left sidebar card that freely resizes
// between [216..maxSideW] and smoothly morphs into the 48px minimal icon rail when collapsed.
func (s *desktop) atelierMorphSidebar(c *ui.Context, p palette, chrome atelierChrome, t domain.Thread, found bool, curW, expandedTargetW float32, sidebarCollapsed, canDockExpanded, animateContents bool) {
	sbLightA, sbDarkA := float32(0.74), float32(0.76)
	if p.Mono {
		sbLightA, sbDarkA = 0.72, 0.76
	} else if p.Nebula && !p.Spring {
		sbLightA, sbDarkA = 0.70, 0.74
	}
	settledCollapsed := (!s.sidebarDragActive || !canDockExpanded) && sidebarCollapsed && curW <= atelierRailWidth+1.5
	settledExpanded := canDockExpanded && !s.sidebarDragActive && !sidebarCollapsed && curW >= expandedTargetW-1.5
	sbSettled := settledCollapsed || settledExpanded
	host := ui.Box(c.Key("atelier-sidebar-host")).Width(curW).FillHeight().MinHeight(0).Shrink(0)
	makeSidebarLayer := func(key string) ui.Element {
		layer := ui.Box(c.Key(key)).Fill().MinHeight(0)
		if animateContents {
			layer.Transition(ui.ElementTransition{
				Duration: sidePanelOpenDur, Ease: ui.EaseOut, Position: true,
				Enter: &ui.Motion{Opacity: 1, X: -16},
			})
		}
		return layer
	}

	host.Children(func() {
		// Fuse sidebar outer shadow + silk glass wash + optical sheen gradients + 1px border
		// into a single cached GPU bitmap when settled so scrolling/hover/themeWave never
		// re-evaluates full-height boxShadow() erf integrals or sheen linear gradients.
		sbBg := ui.Box(c.Key("atelier-sidebar-bg")).Absolute().Fill().ZIndex(-1).IgnoreInput(true).
			Radius(radiusShell).
			Material(wallpaperShellGlassMaterial(p, chrome.SidebarBg, sbLightA, sbDarkA, s.sidebarDragActive)).
			Border(shellBorderInset, chrome.SidebarBorder).
			Shadow(0, 4, 18, 0, chrome.SidebarShadow)
		if sbSettled {
			sbBg.Cache()
		}
		card := ui.Box(c.Key("atelier-sidebar-card")).Absolute().Top(shellBorderInset).Bottom(shellBorderInset).
			Left(shellBorderInset).Right(shellBorderInset).MinHeight(0).Radius(radiusShellInner).Clip()
		card.Children(func() {
			if !settledCollapsed && s.railProjectFlyoutID != "" {
				s.railProjectFlyoutID = ""
			}
			if settledCollapsed {
				makeSidebarLayer("atelier-sb-rail-layer").Children(func() {
					s.atelierMinimalRail(c, p, chrome, t, found, canDockExpanded)
				})
				return
			}
			if settledExpanded {
				makeSidebarLayer("atelier-sb-expanded-layer").Children(func() {
					s.atelierExpandedSidebar(c, p, chrome, t, found, canDockExpanded)
				})
				return
			}

			// Mid-drag or mid-animation crossfade between expanded sidebar and 48px minimal rail.
			// During programmatic/magnetic snap transitions, lock inner width to expandedTargetW so
			// session rows clip cleanly without triggering horizontal re-layout jitter; during live
			// drags, track max(curW, sidebarMinWidth) fluidly.
			innerW := max(expandedTargetW, sidebarMinWidth)
			if s.sidebarDragActive {
				innerW = max(curW, sidebarMinWidth)
			}
			contentAlpha := clampF32((curW-64)/116, 0, 1)
			railAlpha := clampF32((152-curW)/84, 0, 1)
			if contentAlpha > 0.01 {
				ui.Box(c.Key("atelier-sb-expanded-layer")).Absolute().Top(0).Bottom(0).Left(0).
					Width(innerW).MinHeight(0).Opacity(contentAlpha).Children(func() {
					s.atelierExpandedSidebar(c, p, chrome, t, found, canDockExpanded)
				})
			}
			if railAlpha > 0.01 {
				ui.Box(c.Key("atelier-sb-rail-layer")).Absolute().Top(0).Bottom(0).Left(0).
					Width(atelierRailWidth).MinHeight(0).Opacity(railAlpha).Children(func() {
					s.atelierMinimalRail(c, p, chrome, t, found, canDockExpanded)
				})
			}
		})
	})
}

// atelierResizeGutter renders the 10px interactive channel between the morphing sidebar
// and main stage island, supporting live drag resizing, <148px magnetic snap to 48px rail,
// >=108px drag-out expansion, double-click width reset, and keyboard arrow resizing.
func (s *desktop) atelierResizeGutter(c *ui.Context, p palette, chrome atelierChrome, curW, maxSideW float32) {
	gutter := ui.Box(c.Key("atelier-sidebar-splitter")).Width(10).FillHeight().MinHeight(0).Shrink(0).
		Focusable().Role(ui.RoleSplitter).Label(s.tr("Resize sidebar")).Cursor(ui.CursorResizeEW)

	if gutter.DoubleClicked() {
		s.sidebarDragActive = false
		s.prefs.SidebarHidden = false
		s.prefs.Sidebar = sidebarDefaultWidth
	} else {
		if gutter.Shortcut(0, ui.KeyLeft) {
			if !s.prefs.SidebarHidden {
				next := s.prefs.Sidebar - 16
				if next < sidebarMinWidth {
					s.prefs.SidebarHidden = true
				} else {
					s.prefs.Sidebar = clampSidebarWidth(next)
				}
			}
		}
		if gutter.Shortcut(0, ui.KeyRight) {
			if s.prefs.SidebarHidden {
				s.prefs.SidebarHidden = false
			} else {
				s.prefs.Sidebar = clampSidebarWidth(min(s.prefs.Sidebar+16, maxSideW))
			}
		}

		dx, _, held := gutter.Dragged()

		// Dragged also reports a stationary press. Keep settled layout and glass
		// until the pointer actually moves horizontally.
		if held && dx != 0 {
			if !s.sidebarDragActive {
				s.sidebarDragActive = true
				s.sidebarDragStartCollapsed = s.prefs.SidebarHidden
				s.sidebarDragRawW = curW
			}
			s.sidebarDragRawW += dx
			liveW := clampF32(s.sidebarDragRawW, atelierRailWidth, maxSideW)
			// Remember valid expanded width live while preserving >= sidebarMinWidth
			// whenever the user drags down into the magnetic collapse zone.
			if liveW >= sidebarMinWidth {
				s.prefs.Sidebar = clampSidebarWidth(liveW)
			}
		} else if !held && s.sidebarDragActive {
			if !gutter.PressCanceled() {
				liveW := clampF32(s.sidebarDragRawW, atelierRailWidth, maxSideW)
				if !s.sidebarDragStartCollapsed {
					if liveW < sidebarSnapThreshold {
						s.prefs.SidebarHidden = true
					} else {
						s.prefs.SidebarHidden = false
						s.prefs.Sidebar = clampSidebarWidth(max(liveW, sidebarMinWidth))
					}
				} else {
					if liveW >= sidebarExpandDragMin {
						s.prefs.SidebarHidden = false
						if liveW >= sidebarMinWidth {
							s.prefs.Sidebar = clampSidebarWidth(liveW)
						}
					} else {
						s.prefs.SidebarHidden = true
					}
				}
			}
			s.sidebarDragActive = false
		}
	}

	hov := gutter.Hovered()
	focused := gutter.FocusVisible()
	dragging := s.sidebarDragActive
	inSnapZone := dragging && ((!s.sidebarDragStartCollapsed && curW < sidebarSnapThreshold) ||
		(s.sidebarDragStartCollapsed && curW >= sidebarExpandDragMin))

	gutter.Draw(func(pt *ui.Painter, r ui.Rect) {
		if !hov && !dragging && !focused {
			return
		}
		pillW := float32(3)
		pillH := float32(44)
		col := p.BorderStrong.Alpha(0.75)
		if dragging {
			pillH = 58
			col = p.AccentFill
		}
		if inSnapZone {
			pillW = 3.5
			pillH = 68
			col = chrome.RibbonGrad[0]
		} else if focused && !dragging {
			col = p.AccentFill.Alpha(0.85)
		}
		pr := ui.Rect{
			X: r.X + (r.W-pillW)/2,
			Y: r.Y + (r.H-pillH)/2,
			W: pillW,
			H: min(pillH, max(float32(0), r.H-24)),
		}
		if pr.H > 0 {
			pt.Fill(pr, col, pillW/2)
		}
	})
}

// atelierWorkspaceResizeGutter renders the 10px interactive channel between the main stage island
// and the docked right Workspace island using the exact same quiet floating-pill visual language
// as atelierResizeGutter (clean at rest; centered short pill on hover/drag/focus — no full-height line).
func (s *desktop) atelierWorkspaceResizeGutter(c *ui.Context, p palette, curMainW, usableW, minMainW, maxMainW, minMainPct, maxMainPct float32) {
	gutter := ui.Box(c.Key("atelier-workspace-splitter")).Width(atelierStageGapWidth).FillHeight().MinHeight(0).Shrink(0).
		Focusable().Role(ui.RoleSplitter).Label(s.tr("Resize workspace")).Cursor(ui.CursorResizeEW)

	commitMainW := func(nextMainW float32) {
		clampedW := clampF32(nextMainW, minMainW, maxMainW)
		if usableW > 0 {
			s.prefs.Main = clampF32(clampedW/usableW*100, minMainPct, maxMainPct)
		}
	}

	if gutter.DoubleClicked() {
		s.wsDragActive = false
		s.prefs.Main = clampF32(62, minMainPct, maxMainPct)
	} else {
		if gutter.Shortcut(0, ui.KeyLeft) {
			commitMainW(curMainW - 16)
		}
		if gutter.Shortcut(0, ui.KeyRight) {
			commitMainW(curMainW + 16)
		}

		dx, _, held := gutter.Dragged()

		if held && dx != 0 {
			if !s.wsDragActive {
				s.wsDragActive = true
				s.wsDragRawMainW = curMainW
			}
			s.wsDragRawMainW += dx
			commitMainW(s.wsDragRawMainW)
		} else if !held && s.wsDragActive {
			if !gutter.PressCanceled() {
				commitMainW(s.wsDragRawMainW)
			}
			s.wsDragActive = false
		}
	}

	hov := gutter.Hovered()
	focused := gutter.FocusVisible()
	dragging := s.wsDragActive

	gutter.Draw(func(pt *ui.Painter, r ui.Rect) {
		if !hov && !dragging && !focused {
			return
		}
		pillW := float32(3)
		pillH := float32(44)
		col := p.BorderStrong.Alpha(0.75)
		if dragging {
			pillH = 58
			col = p.AccentFill
		} else if focused {
			col = p.AccentFill.Alpha(0.85)
		}
		pr := ui.Rect{
			X: r.X + (r.W-pillW)/2,
			Y: r.Y + (r.H-pillH)/2,
			W: pillW,
			H: min(pillH, max(float32(0), r.H-24)),
		}
		if pr.H > 0 {
			pt.Fill(pr, col, pillW/2)
		}
	})
}

// atelierBottomResizeHandle renders an invisible-at-rest 7px vertical resize grip overlaid on
// the top edge of the docked bottom Git Log slot, matching atelierWorkspaceResizeGutter's quiet
// floating-pill language while keeping Conversation and Git Log in a single unbroken flex tree
// (eliminating the unmount/remount flicker caused by swapping to ui.SplitVerticalPercent).
func (s *desktop) atelierBottomResizeHandle(c *ui.Context, p palette, curTopH, totalH, minTopH, maxTopH, minTopPct, maxTopPct float32) {
	handle := ui.Box(c.Key("atelier-bottom-splitter")).Absolute().Top(0).Left(0).Right(0).Height(7).ZIndex(4).
		Focusable().Role(ui.RoleSplitter).Label(s.tr("Resize Git log")).Cursor(ui.CursorResizeNS)

	commitTopH := func(nextTopH float32) {
		clampedTopH := clampF32(nextTopH, minTopH, maxTopH)
		if totalH > 0 {
			s.prefs.TerminalSplit = clampF32(clampedTopH/totalH*100, minTopPct, maxTopPct)
		}
	}

	if handle.DoubleClicked() {
		s.bottomDragActive = false
		s.termSplitActive = false
		s.prefs.TerminalSplit = clampF32(70, minTopPct, maxTopPct)
	} else {
		if handle.Shortcut(0, ui.KeyUp) {
			commitTopH(curTopH - 16)
		}
		if handle.Shortcut(0, ui.KeyDown) {
			commitTopH(curTopH + 16)
		}

		_, dy, held := handle.Dragged()
		if held && dy != 0 {
			if !s.bottomDragActive {
				s.bottomDragActive = true
				s.bottomDragRawTopH = curTopH
			}
			s.bottomDragRawTopH += dy
			commitTopH(s.bottomDragRawTopH)
		} else if !held && s.bottomDragActive {
			if !handle.PressCanceled() {
				commitTopH(s.bottomDragRawTopH)
			}
			s.bottomDragActive = false
		}
		s.termSplitActive = s.bottomDragActive
	}

	hov := handle.Hovered()
	focused := handle.FocusVisible()
	dragging := s.bottomDragActive

	handle.Draw(func(pt *ui.Painter, r ui.Rect) {
		if !hov && !dragging && !focused {
			return
		}
		pillW := float32(44)
		pillH := float32(3)
		col := p.BorderStrong.Alpha(0.75)
		if dragging {
			pillW = 58
			col = p.AccentFill
		} else if focused {
			col = p.AccentFill.Alpha(0.85)
		}
		pr := ui.Rect{
			X: r.X + (r.W-pillW)/2,
			Y: r.Y + 2,
			W: min(pillW, max(float32(0), r.W-24)),
			H: pillH,
		}
		if pr.W > 0 {
			pt.Fill(pr, col, pillH/2)
		}
	})
}

// drawRightIslandAmbientAura paints a calm, theme-harmonized luminous backdrop wash
// beneath the right floating island's GPU Frosted Glass so frosted bokeh depth and
// specular glass rims remain unmistakably visible on both light and dark themes.
func drawRightIslandAmbientAura(pt *ui.Painter, r ui.Rect, p palette) {
	if r.W <= 0 || r.H <= 0 || glassIsSolid(p.GlassLevel) {
		return
	}
	if p.Mono {
		if p.Dark {
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.12, Y: 0.06},
				Radius: max(r.W*0.64, 260),
				Stops: []ui.GradientStop{
					{Color: ui.RGBA(255, 255, 255, 0.032), At: 0},
					{Color: ui.RGBA(255, 255, 255, 0), At: 0.76},
				},
			}, radiusShellInner)
		} else {
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.12, Y: 0.06},
				Radius: max(r.W*0.66, 280),
				Stops: []ui.GradientStop{
					{Color: ui.RGBA(255, 255, 255, 0.22), At: 0},
					{Color: ui.RGBA(255, 255, 255, 0), At: 0.76},
				},
			}, radiusShellInner)
		}
		return
	}
	scale := clampF32(p.GlassLevel/defaultGlassLevel, 0.35, 1.35)
	c1, c2, c3 := p.SendGrad[0], p.SendGrad[1], p.Accent
	a1, a2, a3 := float32(0.11)*scale, float32(0.09)*scale, float32(0.07)*scale
	if p.Spring {
		if p.Dark {
			c1, c2, c3 = ui.Hex("#248F83"), ui.Hex("#CBB27D"), ui.Hex("#5B7FE6")
			a1, a2, a3 = 0.14*scale, 0.10*scale, 0.09*scale
		} else {
			c1, c2, c3 = ui.Hex("#47C1B2"), ui.Hex("#E7C784"), ui.Hex("#8BB4F6")
			a1, a2, a3 = 0.15*scale, 0.14*scale, 0.11*scale
		}
	} else if p.Nebula {
		if p.Dark {
			c1, c2, c3 = ui.Hex("#7C3AED"), ui.Hex("#2563EB"), ui.Hex("#06B6D4")
			a1, a2, a3 = 0.18*scale, 0.14*scale, 0.11*scale
		} else {
			c1, c2, c3 = ui.Hex("#A78BFA"), ui.Hex("#60A5FA"), ui.Hex("#F472B6")
			a1, a2, a3 = 0.16*scale, 0.13*scale, 0.10*scale
		}
	}
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.16, Y: 0.14},
		Radius: max(r.W*0.72, 260),
		Stops: []ui.GradientStop{
			{Color: c1.Alpha(a1), At: 0},
			{Color: c1.Alpha(0), At: 0.78},
		},
	}, radiusShellInner)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.86, Y: 0.42},
		Radius: max(r.W*0.68, 240),
		Stops: []ui.GradientStop{
			{Color: c2.Alpha(a2), At: 0},
			{Color: c2.Alpha(0), At: 0.78},
		},
	}, radiusShellInner)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.34, Y: 0.88},
		Radius: max(r.W*0.75, 280),
		Stops: []ui.GradientStop{
			{Color: c3.Alpha(a3), At: 0},
			{Color: c3.Alpha(0), At: 0.78},
		},
	}, radiusShellInner)
}

func (s *desktop) atelierFloatingRightIsland(c *ui.Context, p palette, chrome atelierChrome, key string, moving bool, content func()) {
	bypass := s.workbench.stageAnim.active
	rLightA, rDarkA := float32(0.76), float32(0.80)
	if p.Spring {
		rLightA, rDarkA = 0.78, 0.80
	} else if p.Nebula && !p.Mono {
		rLightA, rDarkA = 0.74, 0.78
	}
	material := wallpaperRightIslandMaterial(p, chrome.RightIslandBg, rLightA, rDarkA, 22, bypass)
	if moving {
		material.Radius = 0
	}
	ui.Box(c.Key(key)).Fill().MinWidth(0).MinHeight(0).Children(func() {
		// Fuse right-island drop shadow + 3-radial-gradient ambient aura + silk glass wash +
		// 1px border into one cached GPU texture when settled so scrolling/themeWave never
		// re-evaluates full-island boxShadow() erf integrals or radial fills.
		bg := ui.Box(c.Key(key+"-bg")).Absolute().Fill().
			ZIndex(-1).IgnoreInput(true).
			Radius(radiusShell).Border(shellBorderInset, chrome.RightIslandBd).Shadow(0, 6, 22, 0, chrome.RightIslandSh).
			Draw(func(pt *ui.Painter, r ui.Rect) {
				inner := ui.Rect{X: r.X + shellBorderInset, Y: r.Y + shellBorderInset,
					W: max(0, r.W-2*shellBorderInset), H: max(0, r.H-2*shellBorderInset)}
				drawRightIslandAmbientAura(pt, inner, p)
				material.PaintMaterial(pt, inner, [4]float32{radiusShellInner, radiusShellInner, radiusShellInner, radiusShellInner})
			})
		if !moving && !bypass && !s.sidebarDragActive && !s.wsDragActive {
			bg.Cache()
		}
		ui.Column(c.Key(key + "-glass")).Absolute().Top(shellBorderInset).Bottom(shellBorderInset).
			Left(shellBorderInset).Right(shellBorderInset).MinWidth(0).MinHeight(0).Radius(radiusShellInner).Clip().Children(content)
	})
}

// atelierTopCommandBar renders Zone 1: the unified floating capsule top command bar.
// Optically centers the floating pill bar and its controls on the macOS traffic-light axis,
// keeping symmetrical 10px spacing on top, left, right, and between the topbar and body cards.
func (s *desktop) atelierTopCommandBar(c *ui.Context, p palette, chrome atelierChrome, t domain.Thread, found bool) {
	bar := c.TitleBar()
	const (
		sideMargin float32 = 10
		innerH     float32 = 40
	)
	padTop := float32(10)
	if bar.Left > 0 && bar.Height > 0 {
		// Center the 40px floating bar cleanly onto the macOS traffic-light axis (bar.Height / 2).
		// With TrafficLightPosition{X: 24, Y: 23} (bar.Height == 60), padTop is exactly 10px —
		// matching left/right/bottom/inter-card margins symmetrically.
		padTop = max(float32(2), (bar.Height-innerH)/2)
	}
	innerLeftPad := float32(14)
	if bar.Left > 0 {
		innerLeftPad = max(innerLeftPad, bar.Left+12-sideMargin)
	}
	showWinControls := s.useCustomWindowsCaption(c)
	innerRightPad := float32(12)
	if showWinControls {
		// Exact 6px right inset aligns 28px-tall Radius(8) caption controls concentrically
		// inside the 40px-tall Radius(14) floating Liquid Glass topbar capsule.
		innerRightPad = 6
	} else if bar.Right > 0 {
		innerRightPad = max(innerRightPad, bar.Right+8-sideMargin)
	}
	winW, _ := c.Size()

	topLightA, topDarkA := float32(0.74), float32(0.76)
	if p.Nebula && !p.Spring && !p.Mono {
		topLightA, topDarkA = 0.70, 0.72
	}
	barShadow := ui.RGBA(18, 24, 34, 0.08)
	if p.Dark {
		barShadow = ui.RGBA(0, 0, 0, 0.30)
	}

	softPillBg := ui.RGBA(255, 255, 255, 0.44)
	softPillHov := ui.RGBA(255, 255, 255, 0.68)
	branchBd := ui.RGBA(255, 255, 255, 0.70)
	if p.Mono && !p.Dark {
		softPillBg = ui.RGBA(255, 255, 255, 0.36)
		softPillHov = ui.RGBA(255, 255, 255, 0.58)
		branchBd = ui.RGBA(255, 255, 255, 0.62)
	} else if p.Dark {
		softPillBg = ui.RGBA(255, 255, 255, 0.08)
		softPillHov = ui.RGBA(255, 255, 255, 0.13)
		branchBd = ui.RGBA(255, 255, 255, 0.16)
	}

	ui.Box(c.Key("atelier-cmd-topbar-wrap")).FillWidth().Padding(padTop, sideMargin, 0, sideMargin).
		Shrink(0).DragWindow().Children(func() {
		ui.Box(c.Key("atelier-cmd-topbar-host")).FillWidth().Height(innerH).DragWindow().Children(func() {
			// Cache the static topbar drop shadow + silk glass + optical sheen gradients +
			// 1px border into one GPU texture so scrolling/hover/themeWave never re-shades them.
			ui.Box(c.Key("atelier-cmd-topbar-bg")).Absolute().Fill().ZIndex(-1).IgnoreInput(true).
				Radius(radiusShell).
				Material(wallpaperShellGlassMaterial(p, chrome.TopbarBg, topLightA, topDarkA, false)).
				Border(shellBorderInset, chrome.TopbarBorder).Shadow(0, 2, 10, 0, barShadow).Cache()
			ui.Row(c.Key("atelier-cmd-topbar")).Absolute().Top(1).Bottom(1).Left(1).Right(1).
				Padding(0, innerRightPad, 0, innerLeftPad).Gap(10).
				AlignItems(ui.Center).DragWindow().Children(func() {
				// ── Left: Brand Mark + Kephal | [Folder Project ▾] [GitBranch main] ──
				projMaxW := float32(168)
				branchMaxW := float32(148)
				if winW < 920 {
					projMaxW = 112
					branchMaxW = 92
				}
				ui.Row(c).Gap(8).AlignItems(ui.Center).MinWidth(0).Shrink(1).Children(func() {
					vortexBrandMark(c, p, 17)
					ui.Text(c, buildinfo.ProductName).FontSize(14).FontWeight(660).LetterSpacing(-0.2).
						TextColor(p.Text).SingleLine().Shrink(0)

					var proj domain.Project
					var branchLabel string
					if s.composingNew {
						proj = s.projectFor(s.project)
						branchLabel = strings.TrimSpace(proj.Branch)
					} else if s.workbench.mode != "" {
						proj = s.projectFor(s.activeBoardProjectID())
						branchLabel = strings.TrimSpace(proj.Branch)
					} else if found {
						proj = s.projectFor(t.ProjectID)
						branchLabel = displayThreadBranch(t, proj)
					} else if s.project != "" {
						proj = s.projectFor(s.project)
						branchLabel = strings.TrimSpace(proj.Branch)
					}
					projLabel := strings.TrimSpace(proj.Name)
					if projLabel != "" || branchLabel != "" || s.workbench.mode != "" {
						ui.Box(c).Width(1).Height(13).Background(p.BorderStrong.Alpha(0.42)).Margin(0, 1).Shrink(0)

						if projLabel != "" {
							// Calm non-interactive project identity pill (branch switching lives on the Git branch chip).
							ui.Row(c.Key("topbar-project-pill")).Height(26).Padding(0, 10).Gap(5.5).Radius(13).
								AlignItems(ui.Center).MinWidth(0).Shrink(1).Border(1, branchBd).Children(func() {
								ui.Icon(c, kubai.Folder()).FontSize(12).TextColor(p.TextMuted).Shrink(0)
								ui.Text(c, projLabel).FontSize(12).FontWeight(560).
									TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(projMaxW).MinWidth(0).Shrink(1)
							})
						} else {
							openBtn := ui.ButtonBase(c.Key("topbar-open-project")).Label(s.tr("Open project")).
								Height(26).Padding(0, 10).Gap(5.5).Radius(13).AlignItems(ui.Center).MinWidth(0).Shrink(1).
								Background(softPillBg).Border(1, ui.Transparent).Cursor(ui.CursorPointer).Transition(p.Transition)
							if openBtn.Hovered() {
								openBtn.Background(softPillHov).BorderColor(p.Border)
							}
							openBtn.Children(func() {
								ui.Icon(c, kubai.FolderPlus()).FontSize(12.5).TextColor(p.TextMuted).Shrink(0)
								ui.Text(c, s.tr("Open project")).FontSize(12).FontWeight(560).
									TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(projMaxW).MinWidth(0).Shrink(1)
							}).OnClick(s.pickProject)
						}

						if branchLabel != "" {
							s.renderTopbarBranchControl(c, p, t, found, proj, branchLabel, branchMaxW, softPillBg, softPillHov, branchBd)
						}
					}
				})

				ui.Spacer(c)

				// ── Right: [GUI | CLI] Capsule + Compact Quota Capsule + Borderless Panel Toggles ──
				// Keeping the trailing dock toggle slot at a constant 56px width guarantees the
				// [GUI | CLI] switch and Quota pill stay locked at identical X coordinates across
				// GUI <-> CLI <-> Board <-> DAG transitions (zero jump, zero topbar reflow).
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					s.maybeLoadPluginBadges()
					if winW >= 1060 && len(s.ext.pluginBadges) > 0 {
						s.headerPluginBadges(c, p)
					}
					s.headerCLIGUISwitch(c, p)
					if winW >= 960 {
						s.headerQuotaPill(c, p)
					}
					_, wsFound := s.workspaceTarget(t, found)
					showBottomToggle := found && !s.composingNew && s.workbench.mode == workbenchSessions
					showRightToggle := wsFound

					const dockSlotW float32 = 56
					dockSlot := ui.Row(c.Key("atelier-dock-toggles-wrap")).
						Width(dockSlotW).Height(28).Gap(4).AlignItems(ui.Center).Justify(ui.End).Shrink(0)
					if showBottomToggle || showRightToggle {
						dockSlot.Children(func() {
							dockToggle := func(key, tip, hk string, icon *ui.SVG, active bool, onClick func(ui.Element)) ui.Element {
								b := ui.ButtonBase(c.Key(key)).Label(tip).
									Size(26, 26).Radius(radiusControl).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
								icCol := p.TextMuted
								if active {
									b.Background(softPillBg)
									icCol = p.Text
								} else if b.Hovered() {
									b.Background(softPillBg)
									icCol = p.Text
								}
								b.Children(func() {
									ui.Icon(c, icon).FontSize(15).TextColor(icCol)
								}).OnClick(func() { onClick(b) })
								if !b.Focused() {
									overlay.Tooltip(c, b, tip, overlay.TooltipProps{Hotkey: hk})
								}
								return b
							}

							if showBottomToggle {
								checksBtn := dockToggle("show-checks", s.tr("Toggle Git log"), "mod+j", kubai.PanelBottom(), s.prefs.ShowChecks, func(btn ui.Element) {
									s.markBottomDrawerTriggered(btn.FocusVisible(), true)
									s.toggleBottomDrawer(t)
								})
								s.consumeBottomDrawerRestoreTrigger(checksBtn)
							}
							if showRightToggle {
								dockToggle("toggle-workspace", s.tr("Toggle workspace panel"), "mod+\\", kubai.PanelRight(), s.prefs.ShowWorkspace, func(_ ui.Element) {
									s.toggleWorkspacePanel()
								})
							}
						})
					}
					if showWinControls {
						s.renderWindowsCaptionControls(c, p, "atelier-win-ctrl", !s.hasModalCoveringTopbar())
					}
				})
			})
		})
	})
}

// headerPluginBadges renders declarative status pills contributed by enabled moejs script
// plugins directly inside the topbar with native MyGo styling (0 FPS when idle).
func (s *desktop) headerPluginBadges(c *ui.Context, p palette) {
	ui.Row(c.Key("atelier-plugin-badges")).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
		for _, badgeItem := range s.ext.pluginBadges {
			b := badgeItem
			bg, bd, fg := p.SidebarControl, p.Border, p.TextMuted
			switch b.Tone {
			case "accent":
				bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.32), p.Accent
			case "success":
				bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.32), p.Success
			case "warning":
				bg, bd, fg = p.WarningSurface, p.Warning.Alpha(0.32), p.Warning
			case "danger":
				bg, bd, fg = p.DangerSurface, p.Danger.Alpha(0.32), p.Danger
			}
			text := b.Label
			if b.Value != "" {
				text += " · " + b.Value
			}
			key := "pl-badge-" + b.PluginID + "-" + b.ID
			el := ui.ButtonBase(c.Key(key)).Label(text).
				Height(26).Padding(0, 9).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
				Background(bg).Border(1, bd).Transition(p.Transition)
			if b.Command != "" {
				el.Cursor(ui.CursorPointer)
				if el.Hovered() {
					el.BorderColor(p.Accent)
				}
			}
			el.Children(func() {
				ui.Icon(c, kubai.Puzzle()).FontSize(11.5).TextColor(fg).Shrink(0)
				ui.Text(c, text).FontSize(11).FontWeight(580).FontFeatures("tnum").TextColor(fg).SingleLine()
			})
			if b.Command != "" {
				el.OnClick(func() {
					s.invokeScriptPlugin(app.InvokePluginParams{
						PluginID:    b.PluginID,
						Command:     b.Command,
						Worktree:    s.activeExtensionsWorktree(),
						ProjectPath: s.activeExtensionsProjectPath(),
					}, nil)
				})
			}
			if b.Tooltip != "" {
				overlay.Tooltip(c, el, b.Tooltip, overlay.TooltipProps{})
			}
		}
	})
}

// drawAtelierPrimaryCTA paints the primary New Session CTA in both the expanded sidebar
// and the 48px minimal icon rail: silk daylight gradient in Light mode, and a calm
// nocturnal jewel-glass fill (zero neon glare) in Dark mode.
func drawAtelierPrimaryCTA(pt *ui.Painter, r ui.Rect, p palette, radius float32, hovered bool) {
	if p.Mono {
		if p.Dark {
			c0, c1 := ui.Hex("#2B2E36"), ui.Hex("#383C46")
			rimA := float32(0.22)
			if hovered {
				c0, c1 = ui.Hex("#333741"), ui.Hex("#434855")
				rimA = 0.30
			}
			pt.Shadow(r, radius, 0, 4, 14, 0, ui.RGBA(0, 0, 0, 0.38))
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 145,
				Stops: []ui.GradientStop{
					{Color: c0, At: 0},
					{Color: c1, At: 1},
				},
			}, radius)
			pt.Stroke(r, ui.RGBA(255, 255, 255, rimA), radius, 1)
			paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
				ui.RGBA(255, 255, 255, 0.06),
				ui.RGBA(255, 255, 255, 0.28),
			)
			return
		}
		// Sculpted anodized obsidian anchor pill (matching the dark monolith language).
		c0, c1 := ui.Hex("#1E2025"), ui.Hex("#2D3038")
		if hovered {
			c0, c1 = ui.Hex("#25282F"), ui.Hex("#373B45")
		}
		pt.Shadow(r, radius, 0, 5, 16, 0, ui.RGBA(14, 18, 26, 0.22))
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 145,
			Stops: []ui.GradientStop{
				{Color: c0, At: 0},
				{Color: c1, At: 1},
			},
		}, radius)
		pt.Stroke(r, ui.RGBA(255, 255, 255, 0.16), radius, 1)
		paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
			ui.RGBA(255, 255, 255, 0.08),
			ui.RGBA(255, 255, 255, 0.26),
		)
		return
	}
	if p.Dark {
		a0, a1, rimA := float32(0.28), float32(0.16), float32(0.36)
		if hovered {
			a0, a1, rimA = 0.38, 0.24, 0.52
		}
		pt.Shadow(r, radius, 0, 4, 14, 0, ui.RGBA(0, 0, 0, 0.36))
		pt.Fill(r, p.SurfaceRaised.Alpha(0.46), radius)
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 145,
			Stops: []ui.GradientStop{
				{Color: p.SendGrad[0].Alpha(a0), At: 0},
				{Color: p.SendGrad[1].Alpha(a1), At: 1},
			},
		}, radius)
		pt.Stroke(r, p.SendGrad[0].Mix(ui.Hex("#FFFFFF"), 0.28).Alpha(rimA), radius, 1)
		paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
			ui.RGBA(255, 255, 255, 0.065),
			ui.RGBA(255, 255, 255, 0.26),
		)
		return
	}
	a := float32(0.96)
	if hovered {
		a = 1.0
	}
	pt.Shadow(r, radius, 0, 5, 16, 0, p.SendGrad[0].Alpha(0.24))
	pt.FillGradient(r, ui.LinearGradient{
		Angle: 145,
		Stops: []ui.GradientStop{
			{Color: p.SendGrad[0].Alpha(a), At: 0},
			{Color: p.SendGrad[1].Alpha(a), At: 1},
		},
	}, radius)
	pt.Stroke(r, ui.RGBA(255, 255, 255, 0.24), radius, 1)
	paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
		ui.RGBA(255, 255, 255, 0.11),
		ui.RGBA(255, 255, 255, 0.32),
	)
}

// atelierMinimalRail renders the collapsed 48px floating Liquid Glass icon rail:
// Top frosted nav capsule ([+] | [💬] [☰] [>_] [⑂] [📁] [✨]) | etched divider |
// Scrollable Projects (selected project highlighted; live working sessions shown inline under
// their project; clicking any project opens a right-side Liquid Glass session flyout) |
// etched divider | [🔍] [🌙/☀️] [⚙].
func (s *desktop) atelierMinimalRail(c *ui.Context, p palette, chrome atelierChrome, t domain.Thread, found, canDockExpanded bool) {
	changeFiles, _, _ := s.atelierChangeStats(t, found)
	_, subs := s.threadSubagents(t)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	railGlassWellDraw := func(pt *ui.Painter, r ui.Rect, rad float32, emphasized bool) {
		if p.Dark {
			fillA := float32(0.05)
			rimA := float32(0.10)
			if emphasized {
				fillA = 0.075
				rimA = 0.14
			}
			pt.Fill(r, ui.RGBA(255, 255, 255, fillA), rad)
			pt.Stroke(r, ui.RGBA(255, 255, 255, rimA), rad, 1)
			paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
				ui.RGBA(255, 255, 255, 0.03),
				ui.RGBA(255, 255, 255, 0.12),
			)
			return
		}
		wellFill := ui.RGBA(255, 255, 255, 0.44)
		if p.Spring {
			wellFill = ui.RGBA(255, 254, 249, 0.50)
		}
		if emphasized {
			wellFill = wellFill.Alpha(0.58)
		}
		pt.Shadow(r, rad, 0, 2, 10, 0, ui.RGBA(28, 36, 48, 0.055))
		pt.Fill(r, wellFill, rad)
		pt.Stroke(r, ui.RGBA(255, 255, 255, 0.78), rad, 1)
		paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
			ui.RGBA(255, 255, 255, 0.10),
			ui.RGBA(255, 255, 255, 0.42),
		)
	}

	ui.Column(c.Key("atelier-minimal-rail")).Fill().MinHeight(0).
		Padding(7, 0, 7, 0).Gap(0).AlignItems(ui.Center).Children(func() {
		railBtn := func(key, tip, hk string, icon *ui.SVG, sz float32, active, disabled, badgeDot bool, onClick func()) ui.Element {
			b := ui.ButtonBase(c.Key(key)).Label(tip).Size(sz, sz).Radius(radiusControl).Center().Shrink(0).
				Disabled(disabled).Transition(p.Transition)
			fg := p.IconMuted
			if disabled {
				b.Opacity(0.40).Border(1, ui.Transparent).Cursor(ui.CursorNotAllowed)
			} else {
				b.Cursor(ui.CursorPointer)
				switch {
				case active:
					b.Background(chrome.RailActiveBg).Border(1, chrome.RailActiveBd)
					if !p.Dark {
						b.Shadow(0, 1, 4, 0, p.Shadow.Alpha(0.28))
					}
					fg = chrome.RailActiveFg
				case b.Hovered():
					b.Background(p.SidebarRowHover).Border(1, ui.Transparent)
					fg = p.Text
				default:
					b.Border(1, ui.Transparent)
				}
			}
			b.Children(func() {
				ui.Icon(c, icon).FontSize(14).TextColor(fg)
				if badgeDot {
					dotCol := chrome.BrandChipFg
					if p.Spring && !p.Dark {
						dotCol = p.Primary
					} else if p.Dark {
						dotCol = p.Accent
					}
					ui.Box(c).Absolute().Top(3.5).Right(3.5).Size(5, 5).Radius(2.5).Background(dotCol)
				}
			}).OnClick(onClick)
			if !b.Focused() {
				overlay.Tooltip(c, b, tip, overlay.TooltipProps{Hotkey: hk})
			}
			return b
		}

		// ── Zone A: Translucent Frosted Glass Top Action Capsule (zero harsh black) ──
		const navWellRad float32 = 10
		navWell := ui.Column(c.Key("atelier-rail-nav-well")).Width(36).Padding(4, 0).Gap(3).
			Radius(navWellRad).AlignItems(ui.Center).Shrink(0)
		navWell.Draw(func(pt *ui.Painter, r ui.Rect) {
			railGlassWellDraw(pt, r, navWellRad, false)
		})
		navWell.Children(func() {
			// Primary "+" New Session button — harmonious theme glass CTA (no solid black in any theme).
			newDisabled := !s.connected
			fab := ui.ButtonBase(c.Key("new-session")).Label(s.tr("New session")).
				Size(28, 28).Radius(radiusControl).Center().Shrink(0).Disabled(newDisabled).Transition(p.Transition)
			if newDisabled {
				fab.Opacity(0.46).Cursor(ui.CursorNotAllowed)
			} else {
				fab.Cursor(ui.CursorPointer)
			}
			fabHov := fab.Hovered()
			fabFg := ui.Hex("#FFFFFF")
			if p.Mono && !p.Dark {
				// Crisp frosted pearl-glass CTA in Graphite Light (no solid black block).
				fabFg = p.Text
				fab.Draw(func(pt *ui.Painter, r ui.Rect) {
					fill := ui.RGBA(255, 255, 255, 0.86)
					bd := ui.RGBA(22, 26, 34, 0.16)
					if fabHov {
						fill = ui.RGBA(255, 255, 255, 0.96)
						bd = ui.RGBA(22, 26, 34, 0.24)
					}
					pt.Shadow(r, radiusControl, 0, 2, 8, 0, ui.RGBA(18, 24, 34, 0.08))
					pt.Fill(r, fill, radiusControl)
					pt.Stroke(r, bd, radiusControl, 1)
				})
			} else {
				if p.Dark {
					fabFg = p.Text
				}
				fab.Draw(func(pt *ui.Painter, r ui.Rect) {
					drawAtelierPrimaryCTA(pt, r, p, radiusControl, fabHov)
				})
			}
			fab.Children(func() {
				ui.Icon(c, kubai.Plus()).FontSize(14.5).TextColor(fabFg)
			}).OnClick(s.atelierOpenNewSession)
			fabTip := s.tr("New session")
			if s.workbench.cliMode {
				fabTip = "New Terminal"
				if s.isZH() {
					fabTip = "新建终端"
				}
			}
			overlay.Tooltip(c, fab, fabTip, overlay.TooltipProps{Hotkey: "mod+n"})

			ui.Box(c).Width(18).Height(1).Margin(1, 0).Background(sidebarSectionDividerColor(p)).Shrink(0)

			var railSessBtn ui.Element
			railSessBtn = railBtn("rail-sessions", s.tr("Show sidebar"), "mod+b", kubai.MessageSquare(), 28,
				s.workbench.mode == "" && (!canDockExpanded && s.narrowSidebarDrawerOpen || canDockExpanded), false, false, func() {
					s.railProjectFlyoutID = ""
					if s.workbench.mode != "" {
						s.setWorkbenchMode(workbenchSessions)
						return
					}
					if canDockExpanded {
						s.prefs.SidebarHidden = false
					} else {
						s.markNarrowSidebarTriggered(railSessBtn.FocusVisible())
						s.narrowSidebarDrawerOpen = !s.narrowSidebarDrawerOpen
					}
				})
			s.consumeNarrowSidebarRestoreTrigger(railSessBtn)
			railBtn("rail-board", "Task Board", "", kubai.Layers(), 28, s.workbench.mode == workbenchBoard, false, false, func() {
				s.railProjectFlyoutID = ""
				s.setWorkbenchMode(workbenchBoard)
			})
			railBtn("rail-cli", "Agent CLI", "", kubai.Terminal(), 28, s.workbench.mode == workbenchCLI, false, len(s.workbench.ternStatus.Tabs) > 0, func() {
				s.railProjectFlyoutID = ""
				s.setWorkbenchMode(workbenchCLI)
			})
			railBtn("rail-dag", "DAG Workflow", "", kubai.GitFork(), 28, s.workbench.mode == workbenchDAG, false, false, func() {
				s.railProjectFlyoutID = ""
				s.setWorkbenchMode(workbenchDAG)
			})
			_, wsFound := s.workspaceTarget(t, found)
			railBtn("rail-workspace", s.tr("Workspace"), "mod+\\", kubai.Folder(), 28, s.prefs.ShowWorkspace && wsFound, !wsFound, changeFiles > 0, func() {
				s.toggleWorkspacePanel()
			})
			railBtn("rail-subagents", s.tr("Subagents"), "", kubai.Sparkles(), 28, s.subagentPanelOpen && found, !found || s.composingNew || len(subs) == 0, len(subs) > 0, func() {
				s.subagentPanelOpen = !s.subagentPanelOpen
			})
		})

		ui.Box(c).Height(6).Shrink(0)
		sidebarEtchedDivider(c, p, "atelier-rail-top-divider")

		// ── Zone B: Scrollable Projects & Direct 1-Click Session Switcher ──
		s.atelierRailProjectsSection(c, p, chrome, t, found, reduceMotion, railGlassWellDraw)

		sidebarEtchedDivider(c, p, "atelier-rail-bot-divider")
		ui.Box(c).Height(5).Shrink(0)

		// ── Zone C: Bottom Utility Icons — unified frosted glass (zero black settings box) ──
		ui.Column(c.Key("atelier-rail-footer")).FillWidth().Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
			var railSearchBtn ui.Element
			railSearchBtn = railBtn("rail-search", s.tr("Command palette"), "mod+k", kubai.Search(), 30, s.paletteOpen, false, false, func() {
				s.railProjectFlyoutID = ""
				armModalTriggerFocus(railSearchBtn, "cmd-palette", railSearchBtn.FocusVisible())
				s.openPalette()
			})
			syncModalTriggerFocus(railSearchBtn, "cmd-palette", s.paletteOpen, s.settings || s.picker.open || s.composingNew)

			themeTip := s.tr("Switch to dark mode")
			themeIcon := kubai.Moon()
			if p.Dark {
				themeTip = s.tr("Switch to light mode")
				themeIcon = kubai.Sun()
			}
			var railThemeBtn ui.Element
			railThemeBtn = railBtn("toggle-appearance", themeTip, "", themeIcon, 30, false, false, false, func() {
				s.toggleAppearanceFrom(c, p, railThemeBtn.Bounds())
			}).KeepFocus()

			var railSettingsBtn ui.Element
			railSettingsBtn = railBtn("settings-button", s.tr("Settings"), "mod+,", kubai.Settings(), 30, s.settings, false, false, func() {
				s.railProjectFlyoutID = ""
				armModalTriggerFocus(railSettingsBtn, "settings-modal", railSettingsBtn.FocusVisible())
				s.openSettings(-1, "")
			})
			syncModalTriggerFocus(railSettingsBtn, "settings-modal", s.settings, s.paletteOpen || s.picker.open || s.needsConfirm)
		})
	})
}

// atelierRailProjectsSection fills the middle scrollable zone of the 48px collapsed rail with:
//   - Every visible project rendered as a color-coded monogram/icon badge (stable sidebar order),
//     with the currently selected project highlighted via elevated glass + left accent pill;
//   - Idle sessions stay cleanly out of the narrow rail; ONLY actively working sessions
//     (running / dispatching / awaiting approval) appear inline beneath their project badge for
//     live status visibility and 1-click jump;
//   - Clicking any project badge opens a right-anchored Liquid Glass session flyout listing all
//     sessions in that project for instant switching or starting a new session.
func (s *desktop) atelierRailProjectsSection(
	c *ui.Context,
	p palette,
	chrome atelierChrome,
	curThread domain.Thread,
	found bool,
	reduceMotion bool,
	drawWell func(pt *ui.Painter, r ui.Rect, rad float32, emphasized bool),
) {
	projects := s.sortedVisibleProjects()
	now := c.Now()
	var activeThreads []domain.Thread
	if len(s.snapshot.Projects) > 0 {
		activeThreads, _ = s.splitInboxThreads("")
	}
	_, projGroups := s.groupSidebarThreadsByProject(activeThreads)

	type railProjEntry struct {
		projKey   string
		project   domain.Project
		threads   []domain.Thread
		liveCount int
	}
	entries := make([]railProjEntry, 0, len(projects))
	idxByProj := make(map[string]int, len(projects))
	for _, pr := range projects {
		pid := strings.TrimSpace(pr.ID)
		if pid == "" {
			continue
		}
		if _, dup := idxByProj[pid]; dup {
			continue
		}
		idxByProj[pid] = len(entries)
		entries = append(entries, railProjEntry{
			projKey: pid,
			project: pr,
		})
	}
	for _, pg := range projGroups {
		pid := strings.TrimSpace(pg.projectID)
		if idx, ok := idxByProj[pid]; ok {
			entries[idx].threads = pg.threads
			entries[idx].liveCount = pg.liveCount
		} else {
			key := pid
			if key == "" {
				key = "_default"
			}
			idxByProj[pid] = len(entries)
			entries = append(entries, railProjEntry{
				projKey:   key,
				project:   pg.project,
				threads:   pg.threads,
				liveCount: pg.liveCount,
			})
		}
	}

	activeProjID := strings.TrimSpace(s.project)
	if found && strings.TrimSpace(curThread.ProjectID) != "" {
		activeProjID = strings.TrimSpace(curThread.ProjectID)
	}
	selectedID := s.visibleSessionSelection()

	liveDotColor := func() ui.Color {
		if p.Mono {
			return p.Text.Alpha(0.75)
		}
		if p.Nebula {
			return p.Primary
		}
		return p.RunAccent
	}
	accentBarColor := func() ui.Color {
		if p.Mono {
			return p.Text.Alpha(0.65)
		}
		return chrome.RibbonGrad[0]
	}

	renderSessionIcon := func(keyPrefix string, th domain.Thread, sz float32) {
		state := s.threadState(th.ID)
		phase := s.threadOrbPhase(th, state)
		running := state == domain.Running || state == domain.Dispatching
		live := s.threadIsLive(th)
		waiting := phase == phaseApproval || phase == phaseConfirm || s.threadHasPendingApproval(th.ID)
		working := running && !waiting
		hasStatus := state == domain.Failed || state == domain.Interrupted || state == domain.Queued
		spec := agentColors(th.Runtime, p.Dark)

		slot := ui.Box(c.Key(keyPrefix+"-ic-"+th.ID)).Size(sz, sz).Center().Shrink(0)
		if live && working {
			type railSpinSt struct {
				angle    float64
				lastTick time.Time
			}
			spinSt := ui.Local(slot, "rail-spin", func() railSpinSt { return railSpinSt{} })
			slot.Draw(func(pt *ui.Painter, r ui.Rect) {
				nowPt := pt.Now()
				if !reduceMotion {
					if !spinSt.lastTick.IsZero() {
						dt := nowPt.Sub(spinSt.lastTick).Seconds()
						if dt > 0 && dt < 0.25 {
							spinSt.angle = math.Mod(spinSt.angle+dt*2*math.Pi/1.05, 2*math.Pi)
						}
					}
					spinSt.lastTick = nowPt
					pt.AnimationFrameRate(36)
				} else {
					spinSt.lastTick = time.Time{}
				}
				paintSidebarMiniSpinner(pt, r.X+r.W/2, r.Y+r.H/2, sz*0.36, 1.55, float32(spinSt.angle), 1, p)
			})
			return
		}
		slot.Children(func() {
			if live && waiting {
				ui.Box(c).Size(12, 12).Radius(6).Center().Background(p.WaitAccent.Alpha(0.22)).Children(func() {
					ui.Box(c).Size(6, 6).Radius(3).Background(p.WaitAccent)
				})
				return
			}
			if hasBrandLogo(th.Runtime) {
				runtimeLogoTinted(c, th.Runtime, sz-2, spec.LogoMono)
			} else {
				name := runtimeName(th.Runtime)
				if name == "" {
					name = th.Runtime
				}
				ui.Text(c, monogramLetters(name)).FontSize(9.5).FontWeight(720).TextColor(spec.Acc).SingleLine()
			}
			if hasStatus {
				dotCol := p.Warning
				if state == domain.Failed {
					dotCol = p.Danger
				} else if state == domain.Queued {
					dotCol = p.Accent
				}
				ui.Box(c).Absolute().Right(-1).Bottom(-1).Size(5.5, 5.5).Radius(2.75).
					Background(dotCol).Border(1, chrome.SidebarBg)
			}
		})
	}

	renderProjectFlyout := func(anchor ui.Element, ent railProjEntry, projTitle, projBranch string) {
		open := s.railProjectFlyoutID == ent.projKey
		instant := s.themeWave.active || p.Transition.Duration < 0
		ui.PopoverBase(c.Key("rail-proj-pop-"+ent.projKey), anchor, &open, func(panel ui.Element) {
			panel.AttachTo(anchor, ui.AnchorTopEnd, ui.AnchorTopStart).Margin(0, 0, 0, 14).AttachedOrigin()
			panel.Width(292).Radius(14).Material(liquidDropdownMaterial(p, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
				Clip().TextColor(p.Text).Transition(panelCornerOpenTransition(motion.Left, reduceMotion, instant))

			panel.Children(func() {
				ui.Column(c).FillWidth().Children(func() {
					// Flyout header: [Badge] ProjectName [branch]  [+]
					ui.Row(c).FillWidth().Height(42).Padding(0, 8, 0, 12).Gap(8).AlignItems(ui.Center).
						BorderWidth(0, 0, 1, 0).BorderColor(sidebarSectionDividerColor(p)).Children(func() {
						projectBadge(c, ent.project, p.Dark, 20)
						ui.Column(c).Grow(1).MinWidth(0).Gap(0).Children(func() {
							ui.Text(c, projTitle).FontSize(13).FontWeight(620).TextColor(p.Text).
								SingleLine().Ellipsis("…").MinWidth(0)
							meta := fmt.Sprintf(s.tr("%d sessions"), len(ent.threads))
							if projBranch != "" && projBranch != projTitle {
								meta = projBranch + " · " + meta
							}
							ui.Text(c, meta).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).
								SingleLine().Ellipsis("…").MinWidth(0)
						})
						if ent.project.ID != "" {
							newBtn := ui.ButtonBase(c.Key("rail-fly-new-"+ent.project.ID)).
								Label(s.tr("New session in project")).Size(26, 26).Radius(7).Center().Shrink(0).
								Disabled(!s.connected).Cursor(ui.CursorPointer).Transition(p.Transition)
							newFg := p.IconMuted
							if !s.connected {
								newBtn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
							} else if newBtn.Hovered() {
								newBtn.Background(settingsGlassHoverBg(p))
								newFg = p.Text
							}
							newBtn.Children(func() {
								ui.Icon(c, kubai.SquarePen()).FontSize(13.5).TextColor(newFg)
							}).OnClick(func() {
								s.railProjectFlyoutID = ""
								s.openNewFor(ent.project.ID)
							})
							overlay.Tooltip(c, newBtn, s.tr("New session in project"), overlay.TooltipProps{})
						}
					})

					// Session list inside flyout
					if len(ent.threads) == 0 {
						ui.Column(c).FillWidth().Padding(18, 14).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Text(c, s.tr("No sessions yet")).FontSize(12).TextColor(p.TextMuted)
							if ent.project.ID != "" {
								nebulaSecondaryButton(c, p, "rail-fly-empty-new-"+ent.project.ID, s.tr("New session"), kubai.Plus(), 28, !s.connected, func() {
									s.railProjectFlyoutID = ""
									s.openNewFor(ent.project.ID)
								})
							}
						})
						return
					}

					const flyoutDefaultLimit = 5
					hasOverflow := len(ent.threads) > flyoutDefaultLimit
					expandedAll := s.sidebarProjExpandedAll[ent.projKey]
					shown := ent.threads
					if hasOverflow && !expandedAll {
						shown = ent.threads[:flyoutDefaultLimit]
					}

					ui.Scroll(c.Key("rail-fly-scroll-" + ent.projKey)).FillWidth().MaxHeight(340).Children(func() {
						ui.Column(c).FillWidth().Padding(6, 6).Gap(2).Children(func() {
							for _, thItem := range shown {
								th := thItem
								sel := th.ID == selectedID
								state := s.threadState(th.ID)
								live := s.threadIsLive(th)
								phase := s.threadOrbPhase(th, state)
								waiting := phase == phaseApproval || phase == phaseConfirm || s.threadHasPendingApproval(th.ID)
								activity := s.threadActivityTime(th.ID)

								row := ui.ButtonBase(c.Key("rail-fly-sess-"+th.ID)).Label(th.Title).
									FillWidth().Height(34).Padding(0, 10, 0, 9).Gap(8).Radius(radiusControl).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
								switch {
								case sel:
									row.Background(p.SidebarRowSelected)
								case row.Hovered():
									row.Background(settingsGlassHoverBg(p))
								}
								row.Children(func() {
									renderSessionIcon("rail-fly", th, 16)
									titleW := 500
									titleCol := p.Text.Alpha(0.92)
									if sel {
										titleW = 600
										titleCol = p.Text
									} else if live {
										titleW = 560
										titleCol = p.Text
									}
									ui.Text(c, th.Title).FontSize(12.5).FontWeight(titleW).TextColor(titleCol).
										SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									if live && waiting {
										lbl, _ := s.nebulaSessionStatus(p, th, state)
										ui.Text(c, lbl).FontSize(10.5).FontWeight(580).TextColor(p.WaitAccent).SingleLine().Shrink(0)
									} else if live {
										lt := s.sidebarLiveActivityText(c, th, phase, now, activity)
										ui.Text(c, lt).FontSize(10.5).FontWeight(540).FontFeatures("tnum").
											TextColor(liveDotColor()).SingleLine().Shrink(0)
									} else if ts := s.sidebarRowTime(now, activity); ts != "" {
										ui.Text(c, ts).FontSize(10.5).FontFeatures("tnum").
											TextColor(p.TextSubtle.Alpha(0.76)).SingleLine().Shrink(0)
									}
									if sel {
										ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Primary).Shrink(0)
									}
								}).OnClick(func() {
									s.railProjectFlyoutID = ""
									s.selectThread(th)
									s.narrowPage = 1
								})
							}

							if hasOverflow {
								moreLbl := s.tr("Show less")
								moreIc := kubai.ChevronUp()
								if !expandedAll {
									moreLbl = fmt.Sprintf(s.tr("Show %d more"), len(ent.threads)-flyoutDefaultLimit)
									moreIc = kubai.ChevronDown()
								}
								moreBtn := ui.ButtonBase(c.Key("rail-fly-more-"+ent.projKey)).Label(moreLbl).
									FillWidth().Height(28).Padding(0, 10).Gap(6).Radius(radiusControl).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
								moreFg := p.TextSubtle
								if moreBtn.Hovered() {
									moreBtn.Background(settingsGlassHoverBg(p))
									moreFg = p.Text
								}
								moreBtn.Children(func() {
									ui.Icon(c, moreIc).FontSize(12.5).TextColor(moreFg).Shrink(0)
									ui.Text(c, moreLbl).FontSize(11.5).FontWeight(520).FontFeatures("tnum").
										TextColor(moreFg).SingleLine()
								}).OnClick(func() {
									if s.sidebarProjExpandedAll == nil {
										s.sidebarProjExpandedAll = make(map[string]bool)
									}
									s.sidebarProjExpandedAll[ent.projKey] = !s.sidebarProjExpandedAll[ent.projKey]
								})
							}
						})
					})
				})
			})
		})
		if !open && s.railProjectFlyoutID == ent.projKey {
			s.railProjectFlyoutID = ""
		}
	}

	ui.Scroll(c.Key("atelier-rail-proj-scroll")).Grow(1).FillWidth().MinHeight(0).Children(func() {
		ui.Column(c.Key("atelier-rail-proj-list")).FillWidth().Padding(7, 0, 7, 0).Gap(6).AlignItems(ui.Center).Children(func() {
			for _, entItem := range entries {
				ent := entItem
				projTitle := strings.TrimSpace(ent.project.Name)
				if projTitle == "" {
					projTitle = s.tr("Local folder")
				}
				projBranch := strings.TrimSpace(ent.project.Branch)
				projTip := fmt.Sprintf("%s · "+s.tr("%d sessions"), projTitle, len(ent.threads))
				if projBranch != "" && projBranch != projTitle {
					projTip = fmt.Sprintf("%s (%s) · "+s.tr("%d sessions"), projTitle, projBranch, len(ent.threads))
				}
				isActiveProj := ent.project.ID != "" && ent.project.ID == activeProjID
				flyOpen := s.railProjectFlyoutID == ent.projKey

				// Only actively working sessions (running / dispatching / awaiting approval)
				// are surfaced inline under their project badge; idle sessions stay in the flyout.
				var liveSessions []domain.Thread
				for _, thItem := range ent.threads {
					if s.threadIsLive(thItem) {
						liveSessions = append(liveSessions, thItem)
					}
				}

				if len(liveSessions) > 0 {
					const grpRad float32 = 10.5
					grpBox := ui.Column(c.Key("rail-proj-grp-"+ent.projKey)).Width(38).
						Padding(4, 0, 4, 0).Gap(3).Radius(grpRad).AlignItems(ui.Center).Shrink(0)
					grpBox.Draw(func(pt *ui.Painter, r ui.Rect) {
						drawWell(pt, r, grpRad, isActiveProj)
					})
					grpBox.Children(func() {
						projBtn := ui.ButtonBase(c.Key("rail-proj-"+ent.projKey)).Label(projTitle).
							Size(30, 30).Radius(radiusControl).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
						if flyOpen || isActiveProj {
							projBtn.Background(chrome.RailActiveBg).Border(1, chrome.RailActiveBd)
							if !p.Dark {
								projBtn.Shadow(0, 1, 4, 0, p.Shadow.Alpha(0.22))
							}
						} else if projBtn.Hovered() {
							projBtn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
						} else {
							projBtn.Border(1, ui.Transparent)
						}
						projBtn.Children(func() {
							if isActiveProj {
								ui.Box(c).Absolute().Left(-4).Top(8).Width(2.5).Height(14).Radius(1.25).
									Background(accentBarColor())
							}
							projectBadge(c, ent.project, p.Dark, 22)
						}).OnClick(func() {
							if s.railProjectFlyoutID == ent.projKey {
								s.railProjectFlyoutID = ""
							} else {
								s.railProjectFlyoutID = ent.projKey
							}
						})
						if !flyOpen {
							overlay.Tooltip(c, projBtn, projTip, overlay.TooltipProps{})
						}
						renderProjectFlyout(projBtn, ent, projTitle, projBranch)

						ui.Box(c).Width(16).Height(1).Margin(1, 0).Background(sidebarSectionDividerColor(p)).Shrink(0)
						for _, thItem := range liveSessions {
							th := thItem
							sel := th.ID == selectedID
							state := s.threadState(th.ID)

							sBtn := ui.ButtonBase(c.Key("rail-sess-"+th.ID)).Label(th.Title).
								Size(28, 28).Radius(7.5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
							switch {
							case sel:
								sBtn.Background(chrome.RailActiveBg).Border(1, chrome.RailActiveBd)
								if !p.Dark {
									sBtn.Shadow(0, 1, 4, 0, p.Shadow.Alpha(0.24))
								}
							case sBtn.Hovered():
								sBtn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
							default:
								sBtn.Border(1, ui.Transparent)
							}
							sBtn.Children(func() {
								if sel {
									ui.Box(c).Absolute().Left(-4.5).Top(8).Width(2.5).Height(12).Radius(1.25).
										Background(accentBarColor())
								}
								renderSessionIcon("rail-chip", th, 16)
							}).OnClick(func() {
								s.railProjectFlyoutID = ""
								s.selectThread(th)
								s.narrowPage = 1
							})

							tip := th.Title
							if lbl, _ := s.nebulaSessionStatus(p, th, state); lbl != "" {
								tip = tip + " · " + lbl
							}
							overlay.Tooltip(c, sBtn, tip, overlay.TooltipProps{})
						}
					})
					continue
				}

				// Project badge without live sessions: clean 34×34 trigger; selected project gets elevated glass + left accent pill
				projBtn := ui.ButtonBase(c.Key("rail-proj-"+ent.projKey)).Label(projTitle).
					Size(34, 34).Radius(9.5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				if flyOpen || isActiveProj {
					projBtn.Background(chrome.RailActiveBg).Border(1, chrome.RailActiveBd)
					if !p.Dark {
						projBtn.Shadow(0, 1, 5, 0, p.Shadow.Alpha(0.24))
					}
				} else if projBtn.Hovered() {
					projBtn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
				} else {
					projBtn.Border(1, ui.Transparent)
				}
				projBtn.Children(func() {
					if isActiveProj {
						ui.Box(c).Absolute().Left(-4.5).Top(10).Width(2.5).Height(14).Radius(1.25).
							Background(accentBarColor())
					}
					projectBadge(c, ent.project, p.Dark, 24)
				}).OnClick(func() {
					if s.railProjectFlyoutID == ent.projKey {
						s.railProjectFlyoutID = ""
					} else {
						s.railProjectFlyoutID = ent.projKey
					}
				})
				if !flyOpen {
					overlay.Tooltip(c, projBtn, projTip, overlay.TooltipProps{})
				}
				renderProjectFlyout(projBtn, ent, projTitle, projBranch)
			}

			// Quiet Add Project icon at end of project stack
			if s.connected {
				addBtn := ui.ButtonBase(c.Key("rail-add-project")).Label(s.tr("Add project")).
					Size(28, 28).Radius(radiusControl).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				addFg := p.IconMuted.Alpha(0.78)
				if addBtn.Hovered() {
					addBtn.Background(p.SidebarRowHover)
					addFg = p.Text
				}
				addBtn.Children(func() {
					ui.Icon(c, kubai.FolderPlus()).FontSize(13.5).TextColor(addFg)
				}).OnClick(func() {
					s.railProjectFlyoutID = ""
					armModalTriggerFocus(addBtn, "project-picker", addBtn.FocusVisible())
					s.pickProject()
				})
				overlay.Tooltip(c, addBtn, s.tr("Add project"), overlay.TooltipProps{})
			}
		})
	})
}

// sidebarSectionDividerColor returns a crisp, theme-calibrated structural hairline color
// separating fixed sidebar zones (top nav, scrollable sessions, settled drawer, utility footer).
func sidebarSectionDividerColor(p palette) ui.Color {
	if p.Dark {
		return ui.RGBA(255, 255, 255, 0.15)
	}
	switch {
	case p.Mono:
		return ui.RGBA(22, 26, 34, 0.15)
	case p.Spring:
		return ui.RGBA(42, 46, 54, 0.16)
	case p.Nebula:
		return ui.RGBA(34, 26, 82, 0.15)
	default:
		return p.Border
	}
}

// sidebarEtchedDivider paints a full-width Liquid Glass etched seam (1px crisp hairline
// paired with a 1px specular bevel lip) so scrollable content cleanly tucks underneath.
func sidebarEtchedDivider(c *ui.Context, p palette, key string) {
	lineCol := sidebarSectionDividerColor(p)
	bevelCol := ui.RGBA(255, 255, 255, 0.68)
	if p.Dark {
		bevelCol = ui.RGBA(0, 0, 0, 0.28)
	}
	ui.Box(c.Key(key)).FillWidth().Height(2).Shrink(0).Draw(func(pt *ui.Painter, r ui.Rect) {
		pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: 1}, lineCol, 0)
		pt.Fill(ui.Rect{X: r.X, Y: r.Y + 1, W: r.W, H: 1}, bevelCol, 0)
	})
}

// atelierExpandedSidebar renders the single-column expanded sidebar inside the morphing
// floating card with 1:1 control parity with the 48px minimal icon rail.
func (s *desktop) atelierExpandedSidebar(c *ui.Context, p palette, chrome atelierChrome, t domain.Thread, found, canDockExpanded bool) {
	projects := s.sortedVisibleProjects()
	query := strings.ToLower(strings.TrimSpace(s.search))
	now := c.Now()
	var activeThreads, settledThreads []domain.Thread
	if len(s.snapshot.Projects) > 0 {
		activeThreads, settledThreads = s.splitInboxThreads(query)
	}
	liveThreads, projGroups := s.groupSidebarThreadsByProject(activeThreads)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	changeFiles, _, _ := s.atelierChangeStats(t, found)
	_, subs := s.threadSubagents(t)

	ui.Column(c.Key("atelier-session-shelf")).Fill().MinHeight(0).Gap(0).Children(func() {
		// ── Classic Codex App Top Action Row: flat borderless [✎ 新建会话] + [⇤] ──
		sbTopStack := ui.Column(c.Key("atelier-sb-top-stack")).FillWidth().Padding(10, 10, 2, 10).Gap(2).Shrink(0)
		sbTopStack.Children(func() {
			ui.Row(c).FillWidth().Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
				if s.workbench.cliMode {
					s.sidebarNewCLIButton(c, p)
				} else {
					newDisabled := !s.connected
					nb := ui.ButtonBase(c.Key("new-session")).Label(s.tr("New session")).
						Grow(1).MinWidth(0).Height(34).Padding(0, 10).Gap(10).Radius(8.5).
						AlignItems(ui.Center).Justify(ui.Start).Disabled(newDisabled).Transition(p.Transition)
					ctaFg := p.Text.Alpha(0.90)
					ctaIconFg := p.IconMuted
					switch {
					case newDisabled:
						nb.Opacity(0.45).Cursor(ui.CursorNotAllowed)
					case nb.Hovered():
						nb.Cursor(ui.CursorPointer).Background(p.SidebarRowHover).Border(1, ui.Transparent)
						ctaFg = p.Text
						ctaIconFg = p.Text
					default:
						nb.Cursor(ui.CursorPointer).Background(ui.Transparent).Border(1, ui.Transparent)
					}
					nb.Children(func() {
						ui.Icon(c, kubai.SquarePen()).FontSize(15.5).TextColor(ctaIconFg).Shrink(0)
						ui.Text(c, s.tr("New session")).FontSize(13.5).FontWeight(520).TextColor(ctaFg).
							SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
						ui.Text(c, shortcut("N")).Font(p.CodeFont).FontSize(10.5).FontWeight(500).
							TextColor(p.TextSubtle.Alpha(0.68)).SingleLine().Shrink(0)
					}).OnClick(s.atelierOpenNewSession)
					overlay.Tooltip(c, nb, s.tr("New session"), overlay.TooltipProps{Hotkey: "mod+n"})
				}

				collapseBtn := ui.ButtonBase(c.Key("collapse-sidebar")).Label(s.tr("Hide sidebar")).
					Size(32, 32).Radius(8.5).Center().Shrink(0).
					Background(ui.Transparent).Border(1, ui.Transparent).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				colFg := p.IconMuted
				if collapseBtn.Hovered() {
					collapseBtn.Background(p.SidebarRowHover)
					colFg = p.Text
				}
				collapseBtn.Children(func() {
					ui.Icon(c, kubai.PanelLeftClose()).FontSize(15.5).TextColor(colFg)
				}).OnClick(func() {
					if canDockExpanded {
						s.prefs.SidebarHidden = true
					} else {
						s.narrowSidebarDrawerOpen = false
					}
				})
				overlay.Tooltip(c, collapseBtn, s.tr("Hide sidebar"), overlay.TooltipProps{Hotkey: "mod+b"})
			})

			// Inline search strip only when a query is active (keeps top clean; Cmd+K / bottom 🔍 opens palette)
			inlineSearchOpen := s.search != "" || s.searchFocus
			s.animatedDisclosureOn(c, sbTopStack, "atelier-sb-inline-search", inlineSearchOpen, reduceMotion, func() {
				searchRow := ui.Row(c.Key("atelier-sb-search-row")).FillWidth().Height(32).Padding(0, 8, 0, 10).Gap(6).
					AlignItems(ui.Center).Shrink(0)
				styleGlassField(searchRow, p, false).Transition(searchBarRevealTransition(p, reduceMotion, s.themeWave.active))
				searchRow.Children(func() {
					ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.TextSubtle).Shrink(0)
					in := glassTextInput(c.Key("search-sessions"), p, &s.search).
						Placeholder(s.tr("Search sessions…")).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Search sessions")).Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false)
					if s.searchFocus {
						s.searchFocus = false
						in.Focus()
					}
					clr := ui.ButtonBase(c.Key("clear-search")).Label(s.tr("Clear search")).
						Size(18, 18).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).
						Transition(searchControlSwapTransition(p, reduceMotion, s.themeWave.active))
					if clr.Hovered() {
						clr.Background(p.SurfaceHover)
					}
					clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted) }).
						OnClick(func() { s.search = "" })
				})
			})
		})

		s.sidebarModeNav(c, p)
		sidebarEtchedDivider(c, p, "atelier-sb-nav-divider")
		sbModeKey := "sb:gui"
		sbModeOrder := 0
		if s.workbench.cliMode {
			sbModeKey = "sb:cli"
			sbModeOrder = 1
		}
		sbProg, sbDir, _ := s.workbench.sidebarModeAnim.eval(c, sbModeKey, sbModeOrder, wbSidebarRevealDur, reduceMotion, s.themeWave.active)
		sbBodyWrap := ui.Column(c.Key("atelier-sb-mode-body")).Grow(1).FillWidth().MinHeight(0).MinWidth(0).Clip()
		applyDirectionalReveal(sbBodyWrap, sbProg, sbDir, true, 16, 0)
		sbBodyWrap.Children(func() {
			// Soft downward scroll-under lip so scrolled sessions visibly tuck beneath the fixed nav zone.
			ui.Box(c.Key("atelier-sb-scroll-lip")).Absolute().Top(0).Left(0).Right(0).Height(6).
				ZIndex(2).IgnoreInput(true).Draw(func(pt *ui.Painter, r ui.Rect) {
				topSh := ui.RGBA(24, 30, 42, 0.055)
				if p.Dark {
					topSh = ui.RGBA(0, 0, 0, 0.22)
				}
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 180,
					Stops: []ui.GradientStop{
						{Color: topSh, At: 0},
						{Color: topSh.Alpha(0), At: 1},
					},
				}, 0)
			})
			if s.workbench.cliMode {
				s.sidebarCLIWorkspaceBody(c, p)
			} else {
				ui.Scroll(c).Grow(1).MinHeight(0).FillWidth().Padding(0, 4, 0, 0).ScrollbarInsets(4, 0, 6, 0).Children(func() {
					// Breathable borderless scope & live-filter strip (scrolls smoothly with sessions).
					if len(projects) > 0 {
						ui.Row(c.Key("sidebar-proj-scope-row")).FillWidth().Padding(8, 12, 2, 10).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Box(c).Grow(1).MinWidth(0).Children(func() {
								s.sidebarProjectFilterPopover(c, p, true)
							})
							addBtn := ui.ButtonBase(c.Key("add-project")).Label(s.tr("Add project")).Size(28, 28).Radius(7.5).Center().
								Disabled(!s.connected).Background(ui.Transparent).Border(1, ui.Transparent).
								Cursor(ui.CursorPointer).Shrink(0).Transition(p.Transition)
							addFg := p.IconMuted
							if !s.connected {
								addBtn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
							} else if addBtn.Hovered() {
								addBtn.Background(p.SidebarRowHover)
								addFg = p.Text
							}
							addBtn.Children(func() { ui.Icon(c, kubai.FolderPlus()).FontSize(15).TextColor(addFg) }).OnClick(func() {
								armModalTriggerFocus(addBtn, "project-picker", addBtn.FocusVisible())
								s.pickProject()
							})
							syncModalTriggerFocus(addBtn, "project-picker", s.picker.open, s.settings || s.paletteOpen)
							overlay.Tooltip(c, addBtn, s.tr("Add project"), overlay.TooltipProps{})
						})
					}

					ui.Row(c.Key("sidebar-running-filter")).FillWidth().Padding(4, 12, 6, 14).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
						if len(liveThreads) > 0 {
							liveDotCol := p.RunAccent
							if p.Mono {
								liveDotCol = p.Text.Alpha(0.75)
							} else if p.Nebula {
								liveDotCol = p.Primary
							}
							ui.Box(c).Size(6, 6).Radius(3).Background(liveDotCol).Shrink(0)
						}
						liveLblCol := p.TextSubtle.Alpha(0.84)
						liveLblWeight := 540
						if len(liveThreads) > 0 {
							liveLblCol = p.Text
							liveLblWeight = 580
						}
						cntEl := ui.Text(c.Key("sb-live-count"), fmt.Sprintf("%s · %d", s.tr("In progress"), len(liveThreads))).
							FontSize(11.5).FontWeight(liveLblWeight).FontFeatures("tnum").TextColor(liveLblCol).SingleLine().Grow(1)
						if !reduceMotion && p.Transition.Duration >= 0 {
							cntEl.ContentTransition(ui.ContentTransition{Animation: &ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut}})
						}
						ro := ui.ButtonBase(c.Key("filter-running-only")).Label(s.tr("Running only")).
							Height(24).Padding(0, 8.5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						fg := p.TextSubtle
						if s.filterActiveOnly {
							ro.Background(p.AccentFill.Alpha(0.14)).Border(1, p.AccentFill.Alpha(0.32))
							fg = chrome.RailActiveFg
						} else if ro.Hovered() {
							ro.Background(p.SidebarRowHover).Border(1, ui.Transparent)
							fg = p.Text
						} else {
							ro.Background(ui.Transparent).Border(1, ui.Transparent)
						}
						ro.Children(func() {
							ui.Text(c, s.tr("Running only")).FontSize(11.5).FontWeight(550).TextColor(fg).SingleLine()
						}).OnClick(func() { s.filterActiveOnly = !s.filterActiveOnly })
					})
					listCol := ui.Column(c.Key("atelier-sb-list")).FillWidth().Padding(0, 8, 12, 8).Gap(2)
					visibleThreads := make([]domain.Thread, 0, len(activeThreads))
					listCol.Children(func() {
						if len(s.snapshot.Projects) == 0 {
							ui.Column(c).Margin(6, 4).Padding(18, 12).Gap(10).Radius(12).AlignItems(ui.Center).
								Background(p.SurfaceRaised.Alpha(0.88)).Border(1, p.BorderStrong).BorderStyle(ui.BorderDashed).Children(func() {
								ui.Text(c, s.tr("No projects yet.")).FontSize(13).FontWeight(600).TextColor(p.Text)
								ui.Text(c, s.tr("Import a local folder or Git repository to start creating sessions.")).
									FontSize(12).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)
								nebulaSecondaryButton(c, p, "sidebar-empty-add-proj", s.tr("Add project"), kubai.FolderPlus(), 30, !s.connected, s.pickProject)
							})
							return
						}
						if len(activeThreads) == 0 {
							msg := s.tr("No sessions yet")
							if query != "" || len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly {
								msg = s.tr("No matching sessions.")
							}
							ui.Box(c.Key("sb-empty-state")).FillWidth().Transition(sidebarGroupHeaderTransition(p, reduceMotion)).Children(func() {
								nebulaEmptyState(c, p, kubai.Search(), msg, "", "", nil)
							})
							return
						}
						const sidebarDefaultProjectSessionLimit = 5
						groupTr := sidebarGroupHeaderTransition(p, reduceMotion)
						firstGroup := true
						prevExpanded := false
						for _, pg := range projGroups {
							if len(pg.threads) == 0 {
								continue
							}
							grp := pg
							proj := grp.project
							projKey := grp.projectID
							if projKey == "" {
								projKey = "_default"
							}
							projTitle := strings.TrimSpace(proj.Name)
							if projTitle == "" {
								projTitle = s.tr("Local folder")
							}
							projBranch := strings.TrimSpace(proj.Branch)
							collapsed := s.sidebarProjCollapsed[projKey] && query == "" && !s.filterActiveOnly

							topMargin := float32(0)
							if !firstGroup {
								if prevExpanded {
									// Subtle section break after an expanded project's session rows.
									topMargin = 8
								} else {
									// Tight, even rhythm between consecutive collapsed project folders.
									topMargin = 2
								}
							}
							firstGroup = false
							prevExpanded = !collapsed

							// Classic Codex App project folder row: [📂] ProjectName [branch]  [spinner?]  [+]
							ui.Row(c.Key("sb-proj-grp-"+projKey)).FillWidth().Height(32).
								Margin(topMargin, 0, 0, 0).Padding(0, 2, 0, 2).
								Gap(2).AlignItems(ui.Center).Shrink(0).Transition(groupTr).Children(func() {
								hdrBtn := ui.ButtonBase(c.Key("sb-proj-hdr-"+projKey)).Label(projTitle).
									Grow(1).MinWidth(0).Height(32).Padding(0, 8, 0, 8).Gap(9).Radius(8).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
								folderCol := p.IconMuted
								if hdrBtn.Hovered() {
									hdrBtn.Background(p.SidebarRowHover)
									folderCol = p.Text
								}
								hdrBtn.Children(func() {
									folderIcon := kubai.FolderOpen()
									if collapsed {
										folderIcon = kubai.Folder()
									}
									ui.Icon(c, folderIcon).FontSize(15.5).TextColor(folderCol).Shrink(0)
									ui.Text(c, projTitle).FontSize(13.5).FontWeight(560).TextColor(p.Text).
										SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
									if projBranch != "" && projBranch != projTitle {
										ui.Text(c, projBranch).Font(p.CodeFont).FontSize(11).FontWeight(460).
											TextColor(p.TextSubtle.Alpha(0.68)).SingleLine().Ellipsis("…").MaxWidth(76).MinWidth(0).Shrink(1)
									}
									ui.Spacer(c)
									if collapsed && grp.liveCount > 0 {
										// Quiet inline Codex spinner on collapsed folders with active runs.
										ui.Row(c.Key("sb-proj-live-" + projKey)).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
											spinBox := ui.Box(c.Key("sb-proj-spin-"+projKey)).Size(14, 14).Shrink(0)
											type grpSpinState struct {
												angle    float64
												lastTick time.Time
											}
											spinSt := ui.Local(spinBox, "sb-proj-spin-st", func() grpSpinState { return grpSpinState{} })
											spinBox.Draw(func(pt *ui.Painter, r ui.Rect) {
												nowPt := pt.Now()
												if !reduceMotion {
													if !spinSt.lastTick.IsZero() {
														dt := nowPt.Sub(spinSt.lastTick).Seconds()
														if dt > 0 && dt < 0.25 {
															spinSt.angle = math.Mod(spinSt.angle+dt*2*math.Pi/1.05, 2*math.Pi)
														}
													}
													spinSt.lastTick = nowPt
													pt.AnimationFrameRate(36)
												} else {
													spinSt.lastTick = time.Time{}
												}
												paintSidebarMiniSpinner(pt, r.X+r.W/2, r.Y+r.H/2, 4.8, 1.45, float32(spinSt.angle), 1, p)
											})
											if grp.liveCount > 1 {
												cntCol := p.RunAccent
												if p.Mono {
													cntCol = p.TextMuted
												} else if p.Nebula {
													cntCol = p.Primary
												}
												ui.Text(c, fmt.Sprintf("%d", grp.liveCount)).FontSize(11).FontWeight(580).
													FontFeatures("tnum").TextColor(cntCol).SingleLine().Shrink(0)
											}
										})
									}
								}).OnClick(func() {
									if s.sidebarProjCollapsed == nil {
										s.sidebarProjCollapsed = make(map[string]bool)
									}
									s.sidebarProjCollapsed[projKey] = !s.sidebarProjCollapsed[projKey]
								})

								if proj.ID != "" {
									newInProj := ui.ButtonBase(c.Key("sb-proj-new-"+proj.ID)).Label(s.tr("New session")+" · "+projTitle).
										Size(28, 28).Radius(7).Center().Shrink(0).Disabled(!s.connected).
										Cursor(ui.CursorPointer).Transition(p.Transition)
									plusCol := p.TextSubtle.Alpha(0.75)
									if newInProj.Hovered() {
										newInProj.Background(p.SidebarRowHover)
										plusCol = p.Text
									}
									newInProj.Children(func() {
										ui.Icon(c, kubai.SquarePen()).FontSize(14).TextColor(plusCol)
									}).OnClick(func() {
										s.openNewFor(proj.ID)
									})
									overlay.Tooltip(c, newInProj, s.tr("New session")+" · "+projTitle, overlay.TooltipProps{})
								}
							})
							if collapsed {
								for _, th := range grp.threads {
									delete(s.sidebarRowRects, th.ID)
								}
							} else {
								hasOverflow := query == "" && !s.filterActiveOnly && len(grp.threads) > sidebarDefaultProjectSessionLimit
								expandedAll := s.sidebarProjExpandedAll[projKey]
								shownThreads := grp.threads
								if hasOverflow && !expandedAll {
									shownThreads = grp.threads[:sidebarDefaultProjectSessionLimit]
									for _, hidden := range grp.threads[sidebarDefaultProjectSessionLimit:] {
										delete(s.sidebarRowRects, hidden.ID)
									}
								}
								for _, th := range shownThreads {
									visibleThreads = append(visibleThreads, th)
									s.nebulaSessionRow(c, p, th, now, query)
								}
								if hasOverflow {
									moreLabel := s.tr("Show less")
									moreIcon := kubai.ChevronUp()
									if !expandedAll {
										moreLabel = fmt.Sprintf(s.tr("Show %d more"), len(grp.threads)-sidebarDefaultProjectSessionLimit)
										moreIcon = kubai.ChevronDown()
									}
									moreBtn := ui.ButtonBase(c.Key("sb-proj-more-"+projKey)).Label(moreLabel).
										FillWidth().Height(28).Padding(0, 10, 0, 22).Gap(7).Radius(radiusControl).
										AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
									moreFg := p.TextSubtle.Alpha(0.86)
									if moreBtn.Hovered() {
										moreBtn.Background(p.SidebarRowHover)
										moreFg = p.Text
									}
									moreBtn.Children(func() {
										ui.Icon(c, moreIcon).FontSize(13).TextColor(moreFg).Shrink(0)
										ui.Text(c, moreLabel).FontSize(12).FontWeight(500).FontFeatures("tnum").
											TextColor(moreFg).SingleLine().Ellipsis("…").MinWidth(0)
									}).OnClick(func() {
										if s.sidebarProjExpandedAll == nil {
											s.sidebarProjExpandedAll = make(map[string]bool)
										}
										s.sidebarProjExpandedAll[projKey] = !s.sidebarProjExpandedAll[projKey]
									})
								}
							}
						}
					})
					s.sidebarGlideActive = s.attachSidebarSelectionGlide(listCol, p, chrome, visibleThreads, reduceMotion)
				})

				// ── Docked Settled Drawer ──
				if len(settledThreads) > 0 {
					s.settledSection(c, p, settledThreads, query, now)
				}
			}
		})

		// ── Comfortable Bottom Utility Bar (1:1 parity with 48px Minimal Icon Rail) ──
		utilBtn := func(key, tip, hk string, icon *ui.SVG, active, disabled, badgeDot bool, onClick func()) ui.Element {
			b := ui.ButtonBase(c.Key(key)).Label(tip).Size(32, 32).Radius(8.5).Center().Shrink(0).
				Disabled(disabled).Transition(p.Transition)
			fg := p.IconMuted
			if disabled {
				b.Opacity(0.44).Border(1, ui.Transparent).Cursor(ui.CursorNotAllowed)
			} else {
				b.Cursor(ui.CursorPointer)
				switch {
				case active:
					b.Background(chrome.RailActiveBg).Border(1, chrome.RailActiveBd)
					fg = chrome.RailActiveFg
				case b.Hovered():
					b.Background(p.SurfaceHover.Alpha(0.82)).Border(1, ui.Transparent)
					fg = p.Text
				default:
					b.Border(1, ui.Transparent)
				}
			}
			b.Children(func() {
				ui.Icon(c, icon).FontSize(15.5).TextColor(fg)
				if badgeDot {
					dotCol := chrome.BrandChipFg
					if p.Spring {
						dotCol = ui.Hex("#B8904C")
					}
					ui.Box(c).Absolute().Top(5).Right(5).Size(5.5, 5.5).Radius(2.75).Background(dotCol)
				}
			}).OnClick(onClick)
			if !b.Focused() {
				overlay.Tooltip(c, b, tip, overlay.TooltipProps{Hotkey: hk})
			}
			return b
		}

		ui.Row(c.Key("atelier-sb-footer")).Shrink(0).FillWidth().Height(44).
			BorderWidth(1, 0, 0, 0).BorderColor(sidebarSectionDividerColor(p)).
			Padding(0, 10).Gap(3).AlignItems(ui.Center).Children(func() {
			// Classic Codex App bottom-left labeled Settings button.
			var footerSettingsBtn ui.Element
			footerSettingsBtn = ui.ButtonBase(c.Key("settings-button")).Label(s.tr("Settings")).
				Height(32).Padding(0, 9).Gap(7.5).Radius(8.5).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			setFg := p.TextMuted
			setIc := p.IconMuted
			switch {
			case s.settings:
				footerSettingsBtn.Background(chrome.RailActiveBg).Border(1, chrome.RailActiveBd)
				setFg = chrome.RailActiveFg
				setIc = chrome.RailActiveFg
			case footerSettingsBtn.Hovered():
				footerSettingsBtn.Background(p.SurfaceHover.Alpha(0.82)).Border(1, ui.Transparent)
				setFg = p.Text
				setIc = p.Text
			default:
				footerSettingsBtn.Border(1, ui.Transparent)
			}
			footerSettingsBtn.Children(func() {
				ui.Icon(c, kubai.Settings()).FontSize(15).TextColor(setIc).Shrink(0)
				ui.Text(c, s.tr("Settings")).FontSize(13).FontWeight(520).TextColor(setFg).SingleLine()
			}).OnClick(func() {
				armModalTriggerFocus(footerSettingsBtn, "settings-modal", footerSettingsBtn.FocusVisible())
				s.openSettings(-1, "")
			})
			syncModalTriggerFocus(footerSettingsBtn, "settings-modal", s.settings, s.paletteOpen || s.picker.open || s.needsConfirm)
			if !footerSettingsBtn.Focused() {
				overlay.Tooltip(c, footerSettingsBtn, s.tr("Settings"), overlay.TooltipProps{Hotkey: "mod+,"})
			}

			ui.Spacer(c)

			var footerSearchBtn ui.Element
			footerSearchBtn = utilBtn("rail-search", s.tr("Command palette"), "mod+k", kubai.Search(), s.paletteOpen, false, false, func() {
				armModalTriggerFocus(footerSearchBtn, "cmd-palette", footerSearchBtn.FocusVisible())
				s.openPalette()
			})
			syncModalTriggerFocus(footerSearchBtn, "cmd-palette", s.paletteOpen, s.settings || s.picker.open || s.composingNew)
			_, wsFound := s.workspaceTarget(t, found)
			utilBtn("rail-workspace", s.tr("Workspace"), "mod+\\", kubai.Folder(), s.prefs.ShowWorkspace && wsFound, !wsFound, changeFiles > 0, func() {
				s.toggleWorkspacePanel()
			})
			utilBtn("rail-subagents", s.tr("Subagents"), "", kubai.Sparkles(), s.subagentPanelOpen && found, !found || s.composingNew || len(subs) == 0, len(subs) > 0, func() {
				s.subagentPanelOpen = !s.subagentPanelOpen
			})
			themeTip := s.tr("Switch to dark mode")
			themeIcon := kubai.Moon()
			if p.Dark {
				themeTip = s.tr("Switch to light mode")
				themeIcon = kubai.Sun()
			}
			var footerThemeBtn ui.Element
			footerThemeBtn = utilBtn("toggle-appearance", themeTip, "", themeIcon, false, false, false, func() {
				s.toggleAppearanceFrom(c, p, footerThemeBtn.Bounds())
			}).KeepFocus()
		})
	})
}

// atelierMainIsland renders Zone 3: the Elevated Floating Stage Island containing the
// slim session sub-header, conversation stream, collapsible terminal drawer, and composer.
func (s *desktop) atelierMainIsland(c *ui.Context, p palette, chrome atelierChrome, t domain.Thread, found bool, winH float32, subBottomOpen, reduceMotion, resetPanels bool) {
	wbKey, wbOrder, wbHoriz := s.workbenchStageKey(t.ID)
	// Restore the conversation with its settled material on the first frame
	// whenever entering sessions from New Session, CLI, Board, DAG, or startup.
	// Sliding the transcript under the floating header would bypass its backdrop
	// blur and flash an opaque header bar before re-rendering back to glass.
	resumeConversation := found && wbKey == "gui:sessions" && s.workbench.stageAnim.key != wbKey
	wbProg, wbDir, _ := s.workbench.stageAnim.eval(c, wbKey, wbOrder, wbStageRevealDur, reduceMotion, s.themeWave.active || resumeConversation)
	s.workbench.lastStageOrder = wbOrder

	islandBypass := s.workbench.stageAnim.active || s.sidebarDragActive || s.wsDragActive
	islandHost := ui.Box(c.Key("atelier-main-island-host")).Fill().MinWidth(0).MinHeight(0)

	var stageDelta float32
	if reduceMotion || p.Transition.Duration < 0 || s.themeWave.active {
		islandHost.Jump("session-switch", float32(s.sessionSwitchGen))
	} else {
		stageAnim := islandHost.AnimateTo("session-switch", float32(s.sessionSwitchGen), ui.Animation{
			Duration: 210 * time.Millisecond,
			Ease:     motion.SoftEase,
		})
		stageDelta = clampF32(float32(s.sessionSwitchGen)-stageAnim, -1, 1)
	}
	absStageDelta := absF32(stageDelta)
	stageSlideY := stageDelta * 7
	if s.sessionSwitchDir != 0 {
		stageSlideY = stageDelta * 10 * s.sessionSwitchDir
	}

	islandHost.Children(func() {
		// Fuse the static island drop shadow + translucent fill + 2 full-island radial
		// corner glows + optical bevel + 1px border into ONE cached GPU texture when
		// settled so 120–500 Hz scrolling & theme waves draw 1 OpImage instead of running
		// full-island boxShadow() erf integrals and radial shaders every frame.
		islandBg := ui.Box(c.Key("atelier-main-island-bg")).Absolute().Fill().
			ZIndex(-1).IgnoreInput(true).
			Radius(radiusShell).Border(shellBorderInset, chrome.IslandBorder).Shadow(0, 4, 18, 0, chrome.IslandShadow).
			Draw(func(pt *ui.Painter, r ui.Rect) {
				inner := ui.Rect{X: r.X + shellBorderInset, Y: r.Y + shellBorderInset,
					W: max(0, r.W-2*shellBorderInset), H: max(0, r.H-2*shellBorderInset)}
				drawAtelierIslandBgWithBypass(pt, inner, p, radiusShellInner, islandBypass)
			})
		if !islandBypass {
			islandBg.Cache()
		}

		ui.Column(c.Key("atelier-main-island")).Absolute().Top(shellBorderInset).Bottom(shellBorderInset).
			Left(shellBorderInset).Right(shellBorderInset).MinWidth(0).MinHeight(0).Radius(radiusShellInner).Clip().Children(func() {

			// ── Full-Width Translucent Glass Session Sub-Header (40px, uniform edge-to-edge) ──
			// Sits cleanly above the clipped conversation stage using the same uniform optical
			// glass material as the topbar and sidebar (no partial-width 804px backdrop blur
			// patch, no dark top-gap bleed into the island, and zero GPU backdrop pass cost).
			showSessionHdr := found && !s.composingNew && s.workbench.mode == ""
			if showSessionHdr {
				changeFiles, added, removed := s.atelierChangeStats(t, found)
				activeRun, running := s.active(t.ID)
				sessView := s.session(t.ID)
				sessionStats := s.computeSessionStats(t, sessView, activeRun, running, c.Now())
				hdrBase := p.Canvas
				if p.Mono {
					hdrBase = p.Canvas
				} else if p.Spring {
					hdrBase = ui.Hex("#FCFBF8")
					if p.Dark {
						hdrBase = ui.Hex("#171E32")
					}
				} else if p.Nebula {
					hdrBase = ui.Hex("#FFFFFF")
					if p.Dark {
						hdrBase = ui.Hex("#120F28")
					}
				} else if p.Dark {
					hdrBase = p.Canvas.Mix(p.Surface, 0.55)
				}
				hdrMat := translucentGlassMaterial(p, hdrBase, 0.30, 0.30)
				// Avoid stacking a second specular sheen band on top of atelier-main-island's
				// own Liquid Glass bevel so the top of the center island stays seamlessly flush.
				hdrMat.SheenTop = ui.Transparent
				hdrMat.SpecEdge = ui.Transparent
				ui.Row(c.Key("atelier-island-hdr")).FillWidth().Height(40).Padding(0, 16).Gap(8).
					AlignItems(ui.Center).Shrink(0).
					Material(hdrMat).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					titleGrp := ui.Row(c).Gap(8).AlignItems(ui.Center).MinWidth(0).Shrink(1)
					if absStageDelta > 0.005 {
						titleGrp.Translate(0, stageSlideY*0.4).Opacity(clampF32(1.0-absStageDelta*0.55, 0.45, 1.0))
					}
					titleGrp.Children(func() {
						dotCol := p.AccentFill
						if state := s.threadState(t.ID); state == domain.Failed {
							dotCol = p.Danger
						}
						ui.Box(c).Size(7, 7).Radius(3.5).Background(dotCol).Shadow(0, 0, 0, 2, dotCol.Alpha(0.18)).Shrink(0)
						ui.Text(c, t.Title).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
						if t.TaskID != "" {
							display.Tag(c, s.tr("Worker"), display.TagProps{
								Color: display.TagInfo,
								Size:  ltheme.Small,
								Round: true,
							})
						}
					})
					ui.Spacer(c)
					if state := s.threadState(t.ID); state == domain.NeedsReconcile {
						statusPill(c, s.state(state), p.Warning, p.WarningSurface, false)
					}
					s.sessionTelemetryPill(c, p, t, sessionStats, activeRun, running, true)
					if changeFiles > 0 {
						diffBg, diffBd := ui.RGBA(255, 255, 255, 0.48), ui.RGBA(255, 255, 255, 0.78)
						diffHovBg, diffHovBd := ui.RGBA(255, 255, 255, 0.72), ui.RGBA(255, 255, 255, 0.92)
						if p.Dark {
							diffBg, diffBd = ui.RGBA(255, 255, 255, 0.07), ui.RGBA(255, 255, 255, 0.14)
							diffHovBg, diffHovBd = ui.RGBA(255, 255, 255, 0.12), ui.RGBA(255, 255, 255, 0.24)
						}
						diffBtn := ui.ButtonBase(c.Key("atelier-inline-diff")).Label(s.tr("Changes")).
							Height(24).Padding(0, 9).Gap(6).Radius(8).AlignItems(ui.Center).Shrink(0).
							Cursor(ui.CursorPointer).Background(diffBg).
							Border(1, diffBd).Transition(p.Transition)
						if diffBtn.Hovered() {
							diffBtn.Background(diffHovBg).BorderColor(diffHovBd)
						}
						diffBtn.Children(func() {
							filesLbl := fmt.Sprintf("%d files", changeFiles)
							if s.isZH() {
								filesLbl = fmt.Sprintf("%d 个文件", changeFiles)
							}
							ui.Text(c, filesLbl).FontSize(11).FontWeight(560).TextColor(p.TextMuted).SingleLine()
							renderDiffDeltaPair(c, p, added, removed, 11, 640)
						}).OnClick(func() {
							s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
							if s.prefs.ShowWorkspace {
								s.page = 1
								s.refreshPanel()
							}
						})
					}
				})
			}

			// ── Main Stage Content (New Session OR Conversation / Workbench Mode Stage) ──
			// Stage entrances settle without a transform so text and WebViews stay crisp.
			useWebViewStage := s.activeStageUsesNativeWebView()

			stageBody := ui.Column(c.Key("atelier-stage-motion")).Grow(1).Fill().MinWidth(0).MinHeight(0)
			// Avoid translating a container wrapping a native OS WebView HWND (WebView2 on Windows)
			// every frame, which triggers synchronous Win32 SetWindowPos compositor stutter.
			nativeReveal := float32(1)
			if useWebViewStage {
				nativeReveal = wbProg
			} else {
				applyDirectionalReveal(stageBody, wbProg, wbDir, wbHoriz, 18, 0)
			}
			stageBody.Children(func() {
				if s.composingNew {
					s.newSessionCanvas(c, p)
					return
				}
				if s.workbench.mode != "" {
					s.renderWorkbenchModeStage(c, p, nativeReveal)
					return
				}

				chkWrap := ui.Column(c.Key("atelier-checks-stage")).Grow(1).Fill().MinWidth(0).MinHeight(0).Clip()
				chkOpen := s.prefs.ShowChecks && found
				chkKbd := s.syncBottomDrawerOpenState(chkOpen)
				chkResized := detectHostBoundsResized(chkWrap, "atelier-checks-stage")
				islandH := max(winH-66, 360)
				if showSessionHdr {
					islandH = max(winH-106, 320)
				}
				if bH := chkWrap.Bounds().H; bH > 200 {
					islandH = bH
				}
				minTopPct, maxTopPct := atelierTerminalSplitBounds(islandH)
				effTop := clampF32(s.prefs.TerminalSplit, minTopPct, maxTopPct)
				minTopH := minConversationPaneHeight
				maxTopH := max(minTopH, islandH-minTerminalPaneHeight)
				maxChkH := max(minTerminalPaneHeight, islandH-minTopH)
				splitTopH := clampF32(effTop/100*islandH, minTopH, maxTopH)
				chkTargetH := clampF32(islandH-splitTopH, minTerminalPaneHeight, maxChkH)
				chkSnap := evalDrawerReveal(c, chkWrap, "atelier-checks-drawer", chkOpen, chkKbd, reduceMotion, resetPanels, s.themeWave.active || chkResized, 0, chkTargetH)
				chkDocked := chkSnap.SettledOpen || (chkOpen && chkSnap.ReduceMotion)
				s.syncBottomDrawerSettledState(chkDocked)
				if !chkDocked {
					s.bottomDragActive = false
					s.termSplitActive = false
				}
				// Unified single-tree flex elevation: Conversation stays permanently mounted at slot #0
				// and the Git Log drawer grows smoothly in sibling slot #1 (0 <-> chkTargetH) while its
				// fixed-height inner layout stays completely non-reflowing. This eliminates the remount
				// strobe, 90%->0% glass opacity flash, text bleed-through, and Frame-0 width jump.
				chkWrap.Children(func() {
					s.bottomDrawerInFlight = chkSnap.InFlight && !chkSnap.ReduceMotion
					ui.Column(c.Key("atelier-conv-slot")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Clip().Children(func() {
						s.conversation(c, p, t, found)
					})
					s.bottomDrawerInFlight = false
					if chkSnap.Mounted && found {
						liveH := chkTargetH
						if !chkSnap.ReduceMotion && !chkDocked {
							liveH = chkTargetH * chkSnap.Progress
						}
						if liveH < 0 {
							liveH = 0
						}
						slot := ui.Box(c.Key("atelier-gitlog-slot")).FillWidth().MinWidth(0).MinHeight(0).
							Height(liveH).Shrink(0).Clip()
						if !chkSnap.Open {
							slot.IgnoreInput(true)
						}
						if chkSnap.Opacity < 0.999 {
							slot.Opacity(chkSnap.Opacity)
						}
						slot.Children(func() {
							inner := ui.Box(c.Key("atelier-gitlog-inner")).Absolute().Top(0).Left(0).Right(0).
								Height(chkTargetH).MinWidth(0).Clip()
							inner.Children(func() {
								s.bottomDrawerAvailW = chkWrap.Bounds().W
								s.bottom(c, p, t, false)
								s.bottomDrawerAvailW = 0
							})
							if chkDocked {
								s.atelierBottomResizeHandle(c, p, islandH-chkTargetH, islandH, minTopH, maxTopH, minTopPct, maxTopPct)
							}
						})
					}
				})

				// Bottom Subagent Drawer fallback when horizontal stage cannot dock the Subagent panel
				// side by side without squeezing Conversation below minConversationPaneWidth.
				subDrawerH := clampF32(islandH*0.42, 200, max(200, min(float32(380), islandH-minConversationPaneHeight)))
				subResized := detectHostBoundsResized(stageBody, "atelier-sub-bottom-stage")
				subBotSnap := evalDrawerReveal(c, stageBody, "atelier-sub-bottom-drawer", subBottomOpen, false, reduceMotion, resetPanels, s.themeWave.active || subResized, 0, subDrawerH)
				subBotDocked := subBotSnap.SettledOpen || (subBottomOpen && subBotSnap.ReduceMotion)
				if subBotDocked && found {
					slot := ui.Box(c.Key("atelier-sub-bottom-slot")).FillWidth().Height(subDrawerH).Clip().Shrink(0).
						Background(p.PanelOpaque).
						BorderWidth(1, 0, 0, 0).BorderColor(liquidGlassBorder(p).Alpha(0.75))
					if subBotSnap.Opacity < 0.999 {
						slot.Opacity(subBotSnap.Opacity)
					}
					slot.Children(func() {
						s.subagentPanel(c, p, t, s.sessions[t.ID], true)
					})
				} else if subBotSnap.Mounted && found {
					sheet := ui.Box(c.Key("atelier-sub-bottom-sheet")).Absolute().Bottom(0).Left(0).Right(0).
						Height(subDrawerH).Clip().Background(p.PanelOpaque).ZIndex(2).
						BorderWidth(1, 0, 0, 0).BorderColor(liquidGlassBorder(p).Alpha(0.75)).
						Shadow(0, -8, 22, 0, ui.RGBA(0, 0, 0, 0.14*subBotSnap.Progress))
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
		})
	})
}
