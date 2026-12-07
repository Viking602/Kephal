package ui

import (
	"fmt"
	"math"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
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

func projectBadgeKey(pr domain.Project) string {
	if pr.Icon == nil {
		return pr.ID + "|" + pr.Name
	}
	return pr.ID + "|" + pr.Name + "|" + pr.Icon.Kind + "|" + pr.Icon.Text + "|" + pr.Icon.Name + "|" + pr.Icon.Color
}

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

func (s *desktop) atelierChangeStatsReactive(t domain.Thread, found bool) (files, added, removed int) {
	if !found || t.ID == "" {
		return 0, 0, 0
	}
	pv := s.panel(t.ID)
	changes := pv.rxInit().changes.Get()
	if len(changes) == 0 && len(pv.changes) > 0 {
		changes = pv.changes
	}
	files = len(changes)
	for _, ch := range changes {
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
func (s *desktop) atelierShell() {
	c := ui.Current()
	rx := s.rxInit()
	winSize := c.Size()

	ui.Watch(rx.notice.Get, func(msg, _ string) {
		if strings.TrimSpace(msg) != "" {
			s.drainLegacyNotice()
		}
	})

	// A native WebView resizes through the OS compositor. Commit its new
	// viewport once on dock toggles instead of resizing the HWND every frame.
	nativeStageMemo := ui.NewMemo(func() bool {
		_ = rx.workbenchMode.Get()
		_ = rx.cliMode.Get()
		_ = rx.workbenchRev.Get()
		_ = rx.composingNew.Get()
		_ = rx.selected.Get()
		return s.activeStageUsesNativeWebView()
	})

	type sidebarBudgetState struct {
		maxSideW        float32
		canDockExpanded bool
	}
	sidebarBudgetMemo := ui.NewMemo(func() sidebarBudgetState {
		maxW, canDock := atelierSidebarBudget(winSize.Get().Width)
		return sidebarBudgetState{maxSideW: maxW, canDockExpanded: canDock}
	})
	canDockExpandedFn := func() bool { return sidebarBudgetMemo.Get().canDockExpanded }
	maxSideWFn := func() float32 { return sidebarBudgetMemo.Get().maxSideW }

	ui.Watch(canDockExpandedFn, func(canDock, _ bool) {
		if canDock {
			if rx.narrowSidebarDrawerOpen.Peek() {
				s.setNarrowSidebarDrawerOpen(false)
			}
		} else {
			if rx.sidebarDragActive.Peek() {
				s.syncSidebarDrag(false, rx.sidebarDragRawW.Peek())
			}
		}
	})

	wsFoundFn := func() bool {
		_, ok := s.workspaceTargetReactive()
		return ok
	}
	wsOpenMemo := ui.NewMemo(func() bool {
		return rx.showWorkspace.Get() && wsFoundFn()
	})

	sidebarCollapsedMemo := ui.NewMemo(func() bool {
		return rx.sidebarHidden.Get() || !canDockExpandedFn()
	})
	expandedTargetWMemo := ui.NewMemo(func() float32 {
		b := sidebarBudgetMemo.Get()
		if !b.canDockExpanded {
			return atelierRailWidth
		}
		w := min(clampSidebarWidth(rx.sidebarW.Get()), b.maxSideW)
		if wsOpenMemo.Get() {
			// Gently yield the expanded sidebar down toward sidebarMinWidth when Workspace is open
			// so medium desktop windows (e.g. 1160px laptops) can dock all 3 columns side by side
			// while preserving Conversation >= minConversationPaneWidth and Workspace >= minWorkspacePaneWidth.
			dockNeed := minConversationPaneWidth + minWorkspacePaneWidth + atelierStageGapWidth
			if availWithWS := winSize.Get().Width - atelierBodyChromeWidth - dockNeed; availWithWS >= sidebarMinWidth {
				w = min(w, availWithWS)
			}
		}
		return w
	})

	sbRestoreSeq := ui.NewSignal[uint64](0)
	bottomRestoreSeq := ui.NewSignal[uint64](0)

	s.atelierTopCommandBar(bottomRestoreSeq)

	body := ui.Row().Key("atelier-body").Style(
		style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0),
		style.Padding(10, 10, 10, 10), style.Gap(0),
	)

	// Compute current sidebar width: direct pointer tracking while dragging, smooth SoftEase
	// morphing between expanded width [216..maxSideW] and 48px minimal icon rail otherwise.
	// Always reserves >= minConversationPaneWidth for the main conversation stage.
	initSideW := ui.Untrack(func() float32 {
		b := sidebarBudgetMemo.Get()
		if rx.sidebarDragActive.Get() && b.canDockExpanded {
			return clampF32(rx.sidebarDragRawW.Get(), atelierRailWidth, b.maxSideW)
		}
		if sidebarCollapsedMemo.Get() {
			return atelierRailWidth
		}
		return expandedTargetWMemo.Get()
	})
	sideWAnim := ui.NewAnimated(initSideW, ui.Animation{Duration: sidePanelOpenDur, Ease: motion.SoftEase})
	type sideWWatchKey struct {
		collapsed       bool
		expandedTargetW float32
		dragActive      bool
		dragRawW        float32
		canDock         bool
		maxSideW        float32
		reduceMotion    bool
		nativeStage     bool
	}
	sideWInited := false
	ui.Watch(func() sideWWatchKey {
		b := sidebarBudgetMemo.Get()
		return sideWWatchKey{
			collapsed:       sidebarCollapsedMemo.Get(),
			expandedTargetW: expandedTargetWMemo.Get(),
			dragActive:      rx.sidebarDragActive.Get(),
			dragRawW:        rx.sidebarDragRawW.Get(),
			canDock:         b.canDockExpanded,
			maxSideW:        b.maxSideW,
			reduceMotion:    s.reduceMotion(),
			nativeStage:     nativeStageMemo.Get(),
		}
	}, func(cur, _ sideWWatchKey) {
		if cur.dragActive && cur.canDock {
			sideWInited = true
			sideWAnim.Jump(clampF32(cur.dragRawW, atelierRailWidth, cur.maxSideW))
			return
		}
		targetW := cur.expandedTargetW
		dur := sidePanelOpenDur
		if cur.collapsed {
			targetW = atelierRailWidth
			dur = sidePanelCloseDur
		}
		if !sideWInited || cur.reduceMotion || cur.nativeStage {
			sideWInited = true
			sideWAnim.Jump(targetW)
			return
		}
		sideWAnim.Animate(targetW, ui.Animation{Duration: dur, Ease: motion.SoftEase})
	})

	curSideWMemo := ui.NewMemo(func() float32 {
		b := sidebarBudgetMemo.Get()
		if rx.sidebarDragActive.Get() && b.canDockExpanded {
			return clampF32(rx.sidebarDragRawW.Get(), atelierRailWidth, b.maxSideW)
		}
		return clampF32(sideWAnim.Get(), atelierRailWidth, max(atelierRailWidth, b.maxSideW))
	})

	bodyResize := newHostResizeTracker(body)
	canDockSideBreak := newBreakpointTracker(canDockExpandedFn)

	subOpenMemo := ui.NewMemo(func() bool {
		_, found := s.currentReactive()
		return rx.subagentPanelOpen.Get() && found && !rx.composingNew.Get() && rx.workbenchMode.Get() == ""
	})
	ui.Watch(subOpenMemo.Get, func(open, _ bool) {
		s.syncSubagentPanelOpenState(open)
	})
	subProgAnim := panelRevealAnim(subOpenMemo.Get, s.reduceMotion, rx.panelResetRev.Get)

	sbDrawerOpenMemo := ui.NewMemo(func() bool {
		return !canDockExpandedFn() && rx.narrowSidebarDrawerOpen.Get()
	})
	ui.Watch(sbDrawerOpenMemo.Get, func(open, _ bool) {
		_ = s.syncNarrowSidebarOpenState(open)
		if !open {
			bumpU64(sbRestoreSeq)
		}
	})
	sbDrawerWMemo := ui.NewMemo(func() float32 {
		w := winSize.Get().Width
		return clampF32(clampSidebarWidth(rx.sidebarW.Get()), sidebarMinWidth, max(sidebarMinWidth, min(float32(300), w-120)))
	})
	sbDrawer := func() *drawerRevealController {
		var (
			inited       bool
			lastBodySeq  uint64
			lastBreakSeq uint64
			lastResetRev uint64
			lastCanDock  bool
			lastWinW     float32
			lastWinH     float32
		)
		return newDrawerReveal("atelier-sb-overlay-drawer", func() drawerRevealOpts {
			sz := winSize.Get()
			canDock := canDockExpandedFn()
			bodySeq := bodyResize.ResizeSeq.Get()
			breakSeq := canDockSideBreak.ChangeSeq.Get()
			resetRev := rx.panelResetRev.Get()
			open := sbDrawerOpenMemo.Get()
			kbd := s.syncNarrowSidebarOpenState(open)
			resetNow := false
			staticExempt := s.themeWaveActive()
			if !inited {
				inited = true
				lastBodySeq, lastBreakSeq, lastResetRev = bodySeq, breakSeq, resetRev
				lastCanDock, lastWinW, lastWinH = canDock, sz.Width, sz.Height
			} else {
				if resetRev != lastResetRev {
					resetNow = true
					lastResetRev = resetRev
				}
				if bodySeq != lastBodySeq || breakSeq != lastBreakSeq || canDock != lastCanDock ||
					(sz.Width > 1 && lastWinW > 1 && (absF32(sz.Width-lastWinW) > 1.5 || absF32(sz.Height-lastWinH) > 1.5)) {
					staticExempt = true
					lastBodySeq, lastBreakSeq = bodySeq, breakSeq
					lastCanDock, lastWinW, lastWinH = canDock, sz.Width, sz.Height
				}
			}
			return drawerRevealOpts{
				Open:         open,
				ByKeyboard:   kbd,
				ReduceMotion: s.reduceMotion(),
				ResetNow:     resetNow,
				StaticExempt: staticExempt,
				SlideX:       -sbDrawerWMemo.Get(),
				SlideY:       0,
			}
		})
	}()

	stageWMemo := ui.NewMemo(func() float32 {
		return max(winSize.Get().Width-curSideWMemo.Get()-atelierBodyChromeWidth, 0)
	})
	// Resize a native WebView once. The regular stage can yield space in step
	// with the workspace reveal, so the conversation and panel move together.
	nativeDockMemo := ui.NewMemo(func() bool {
		stageFitsDock := stageWMemo.Get() >= minConversationPaneWidth+minWorkspacePaneWidth+atelierStageGapWidth
		return nativeStageMemo.Get() && stageFitsDock
	})

	wsProgAnim := newWorkspaceRevealAnim(
		wsOpenMemo.Get,
		func() bool { return s.reduceMotion() || nativeDockMemo.Get() || rx.wsExpanded.Get() },
		rx.panelResetRev.Get,
	)

	type atelierStageLayout struct {
		wsOpen        bool
		wsFound       bool
		wsProg        float32
		wsAnimating   bool
		wsCanDock     bool
		liveCanDock   bool
		wsDocked      bool
		wsMinMainPct  float32
		wsMaxMainPct  float32
		wsStageW      float32
		subDockRight  bool
		subDockW      float32
		subBottomOpen bool
		wsOverlayW    float32
		wsOverlayOpen bool
	}
	stageLayoutMemo := ui.NewMemo(func() atelierStageLayout {
		winW := winSize.Get().Width
		curSideW := curSideWMemo.Get()
		expandedTargetW := expandedTargetWMemo.Get()
		sidebarCollapsed := sidebarCollapsedMemo.Get()
		canDockExpanded := canDockExpandedFn()
		sidebarDragActive := rx.sidebarDragActive.Get()
		wsOpen := wsOpenMemo.Get()
		wsFound := wsFoundFn()
		wsExpanded := rx.wsExpanded.Get()
		wsProg := clamp01(wsProgAnim.Get())
		subOpen := subOpenMemo.Get()
		subProg := clamp01(subProgAnim.Get())
		_, found := s.currentReactive()
		composingNew := rx.composingNew.Get()

		stageW := max(winW-curSideW-atelierBodyChromeWidth, 0)
		wsAnimating := !wsExpanded && ((wsOpen && wsProg < 0.995) || (!wsOpen && wsProg > 0.005))

		dockSideW := curSideW
		if !sidebarDragActive && !sidebarCollapsed && canDockExpanded {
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
		if subProg > 0.005 && subDockRight && found && !composingNew {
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
		subBottomOpen := subOpen && !subDockRight && found && !composingNew
		wsOverlayW := clampF32(stageW*0.58, minWorkspacePaneWidth, max(minWorkspacePaneWidth, min(float32(460), stageW-36)))
		wsOverlayOpen := !wsCanDock && !wsExpanded && wsOpen && wsFound
		return atelierStageLayout{
			wsOpen:        wsOpen,
			wsFound:       wsFound,
			wsProg:        wsProg,
			wsAnimating:   wsAnimating,
			wsCanDock:     wsCanDock,
			liveCanDock:   liveCanDock,
			wsDocked:      wsDocked,
			wsMinMainPct:  wsMinMainPct,
			wsMaxMainPct:  wsMaxMainPct,
			wsStageW:      wsStageW,
			subDockRight:  subDockRight,
			subDockW:      subDockW,
			subBottomOpen: subBottomOpen,
			wsOverlayW:    wsOverlayW,
			wsOverlayOpen: wsOverlayOpen,
		}
	})

	wsCanDragMemo := ui.NewMemo(func() bool {
		l := stageLayoutMemo.Get()
		return l.wsDocked && l.liveCanDock && l.wsProg >= 0.995
	})
	ui.Watch(wsCanDragMemo.Get, func(ok, _ bool) {
		if !ok && rx.wsDragActive.Peek() {
			s.syncWsDrag(false, rx.wsDragRawMainW.Peek())
		}
	})

	wsDrawer := newFrameAlignedDrawerReveal("atelier-ws-overlay-drawer", func() drawerLayoutState {
		l := stageLayoutMemo.Get()
		return drawerLayoutState{
			reveal: drawerRevealOpts{
				Open:         l.wsOverlayOpen,
				ReduceMotion: s.reduceMotion(),
				StaticExempt: s.themeWaveActive(),
				SlideX:       l.wsOverlayW,
			},
			window:    winSize.Get(),
			resizeSeq: bodyResize.ResizeSeq.Get(),
			resetSeq:  rx.panelResetRev.Get(),
			docked:    l.wsCanDock,
		}
	})
	wsOverlayMountedMemo := ui.NewMemo(func() bool {
		l := stageLayoutMemo.Get()
		return !l.wsCanDock && !rx.wsExpanded.Get() && wsDrawer.Snap().Mounted && l.wsFound
	})
	ui.Watch(wsOverlayMountedMemo.Get, func(on, _ bool) {
		s.workbench.wsOverlayOpen = on
	})

	body.Children(func() {
		// ── Zone 2: Single Morphing Sidebar Card (Expanded <-> 48px Minimal Icon Rail) ──
		s.atelierMorphSidebar(
			curSideWMemo.Get,
			expandedTargetWMemo.Get,
			sidebarCollapsedMemo.Get,
			canDockExpandedFn,
			sideWAnim.Settled,
			func() bool { return nativeStageMemo.Get() && !s.reduceMotion() && !s.themeWaveActive() },
			sbRestoreSeq,
		)

		// ── Interactive 10px Resize Gutter with Magnetic Snap Feedback ──
		ui.Show(canDockExpandedFn, func() {
			s.atelierResizeGutter(curSideWMemo.Get, maxSideWFn)
		}, func() {
			ui.Box().Key("atelier-sidebar-gap").Style(
				style.Width(10), style.Height(style.Fill), style.MinHeight(0), style.NoShrink(true),
			)
		})

		// ── Zone 3 & 4: Main Stage Floating Island + Collapsible Right Floating Islands ──
		ui.Row().Key("atelier-stage-wrap").Style(
			style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
			style.Gap(atelierStageGapWidth),
		).Children(func() {
			// Keep a single structurally persistent split tree across closed, animating, and
			// docked workspace states so toggling the right panel NEVER unmounts/remounts
			// atelier-main-island (preventing chat flash, scroll reset, and session-switch replay)
			// and never remounts atelier-ws-island when the slide animation settles.
			splitRow := ui.Row().Key("atelier-workspace-split").Style(
				style.Grow(1), style.Width(style.Fill), style.Height(style.Fill),
				style.MinWidth(0), style.MinHeight(0), style.Gap(0),
			)

			wsExpandedFullMemo := ui.NewMemo(func() bool {
				l := stageLayoutMemo.Get()
				return l.wsOpen && rx.wsExpanded.Get() && l.wsFound
			})
			wsDockedVisibleMemo := ui.NewMemo(func() bool {
				l := stageLayoutMemo.Get()
				return !wsExpandedFullMemo.Get() && l.wsCanDock && l.wsProg > 0.005 && l.wsFound
			})
			wsSettledDockedMemo := ui.NewMemo(func() bool {
				l := stageLayoutMemo.Get()
				return l.wsDocked && l.liveCanDock && !rx.wsExpanded.Get() && l.wsProg >= 0.995
			})

			type wsExpandMeta struct {
				mode  string
				dur   time.Duration
				rmRun bool
				seq   uint64
			}
			wsExpAnim := ui.NewAnimated(1, ui.Animation{Duration: workspaceOpenDuration, Ease: motion.SoftEase})
			wsExpMetaSig := ui.NewSignal(wsExpandMeta{})

			type wsExpWatchKey struct {
				expandedFull  bool
				settledDocked bool
				stageW        float32
				resetRev      uint64
				themeWave     bool
				wsDragActive  bool
				reduceMotion  bool
			}
			var (
				expInit         bool
				expWasExpanded  bool
				expLastStageW   float32
				expHasStageW    bool
				expLastResetRev uint64
			)
			ui.Watch(func() wsExpWatchKey {
				return wsExpWatchKey{
					expandedFull:  wsExpandedFullMemo.Get(),
					settledDocked: wsSettledDockedMemo.Get(),
					stageW:        stageLayoutMemo.Get().wsStageW,
					resetRev:      rx.panelResetRev.Get(),
					themeWave:     s.themeWaveActive(),
					wsDragActive:  rx.wsDragActive.Get(),
					reduceMotion:  s.reduceMotion(),
				}
			}, func(cur, _ wsExpWatchKey) {
				stageResized := expHasStageW && cur.stageW > 1 && absF32(cur.stageW-expLastStageW) > 1.0
				if cur.stageW > 1 {
					expLastStageW, expHasStageW = cur.stageW, true
				}
				resetNow := expInit && cur.resetRev != expLastResetRev
				expLastResetRev = cur.resetRev

				if !expInit {
					expInit = true
					expWasExpanded = cur.expandedFull
					wsExpAnim.Jump(1)
					return
				}
				if cur.expandedFull != expWasExpanded {
					expWasExpanded = cur.expandedFull
					if resetNow || cur.themeWave || (!cur.expandedFull && !cur.settledDocked) {
						wsExpAnim.Jump(1)
						m := wsExpMetaSig.Peek()
						m.dur = 0
						m.seq++
						wsExpMetaSig.Set(m)
						return
					}
					mode := "ws-restore"
					if cur.expandedFull {
						mode = "ws-expand"
					}
					dur := workspaceOpenDuration
					ease := motion.SoftEase
					if cur.reduceMotion {
						dur = reduceMotionFadeDur
						ease = ui.EaseOut
					}
					wsExpMetaSig.Set(wsExpandMeta{
						mode:  mode,
						dur:   dur,
						rmRun: cur.reduceMotion,
						seq:   wsExpMetaSig.Peek().seq + 1,
					})
					wsExpAnim.Jump(0)
					wsExpAnim.Animate(1, ui.Animation{Duration: dur, Ease: ease, NonMotion: cur.reduceMotion})
					return
				}
				if !wsExpAnim.Settled() && (stageResized || resetNow || cur.themeWave || cur.wsDragActive) {
					wsExpAnim.Jump(1)
					m := wsExpMetaSig.Peek()
					m.dur = 0
					m.seq++
					wsExpMetaSig.Set(m)
				}
			})

			wsExpSnapMemo := ui.NewMemo(func() cardExpandSnapshot {
				m := wsExpMetaSig.Get()
				k := clamp01(wsExpAnim.Get())
				inFlight := !wsExpAnim.Settled() && k < 0.999
				rm := s.reduceMotion()
				bodyAlpha := float32(1)
				stageAlpha := float32(1)
				dur := time.Duration(0)
				if inFlight {
					dur = m.dur
					if m.rmRun || rm {
						stageAlpha = k
					} else {
						bodyAlpha = clamp01((k - 0.35) / 0.65)
					}
				} else {
					k = 1
				}
				return cardExpandSnapshot{
					Mode:         m.mode,
					Progress:     k,
					ScaleX:       1,
					ScaleY:       1,
					BodyAlpha:    bodyAlpha,
					StageAlpha:   stageAlpha,
					Duration:     dur,
					InFlight:     inFlight,
					ReduceMotion: rm,
				}
			})
			ui.Effect(func() {
				emitCardExpandSnapshot("ws-expand", wsExpSnapMemo.Get())
			})

			type wsSplitWidths struct {
				usableW  float32
				minMainW float32
				maxMainW float32
				curMainW float32
				wsW      float32
			}
			wsWidthsMemo := ui.NewMemo(func() wsSplitWidths {
				l := stageLayoutMemo.Get()
				usableW := max(l.wsStageW-atelierStageGapWidth, minConversationPaneWidth+minWorkspacePaneWidth)
				minMainW := minConversationPaneWidth
				maxMainW := max(minMainW, usableW-minWorkspacePaneWidth)
				effMain := clampF32(rx.mainPct.Get(), l.wsMinMainPct, l.wsMaxMainPct)
				curMainW := clampF32(usableW*(effMain/100), minMainW, maxMainW)
				if rx.wsDragActive.Get() {
					curMainW = clampF32(rx.wsDragRawMainW.Get(), minMainW, maxMainW)
				}
				wsW := max(minWorkspacePaneWidth, usableW-curMainW)
				return wsSplitWidths{
					usableW:  usableW,
					minMainW: minMainW,
					maxMainW: maxMainW,
					curMainW: curMainW,
					wsW:      wsW,
				}
			})

			splitRow.Children(func() {
				ui.Show(func() bool { return !wsExpandedFullMemo.Get() }, func() {
					mainSlot := ui.Box().Key("atelier-ws-main-slot").Style(
						style.Grow(1), style.Height(style.Fill), style.MinHeight(0),
						style.MinWidth(func() float32 {
							if wsSettledDockedMemo.Get() {
								return wsWidthsMemo.Get().minMainW
							}
							return 0
						}),
						ui.LiveOpacity(func() float32 {
							snap := wsExpSnapMemo.Get()
							if snap.InFlight && snap.Mode == "ws-restore" {
								if snap.ReduceMotion {
									return snap.StageAlpha
								}
								return snap.BodyAlpha
							}
							return 1
						}),
					)
					mainSlot.Children(func() {
						s.atelierMainIsland(
							func() float32 { return winSize.Get().Height },
							func() bool { return stageLayoutMemo.Get().subBottomOpen },
							bottomRestoreSeq,
						)
					})
				})

				ui.Show(func() bool { return wsExpandedFullMemo.Get() || wsDockedVisibleMemo.Get() }, func() {
					ui.Show(func() bool { return !wsExpandedFullMemo.Get() }, func() {
						ui.Show(wsSettledDockedMemo.Get, func() {
							s.atelierWorkspaceResizeGutter(
								func() float32 { return wsWidthsMemo.Get().curMainW },
								func() float32 { return wsWidthsMemo.Get().usableW },
								func() float32 { return wsWidthsMemo.Get().minMainW },
								func() float32 { return wsWidthsMemo.Get().maxMainW },
								func() float32 { return stageLayoutMemo.Get().wsMinMainPct },
								func() float32 { return stageLayoutMemo.Get().wsMaxMainPct },
							)
						}, func() {
							ui.Box().Key("atelier-workspace-splitter").Style(
								style.Width(func() float32 { return atelierStageGapWidth * stageLayoutMemo.Get().wsProg }),
								style.Height(style.Fill), style.MinHeight(0), style.NoShrink(true),
							)
						})
					})

					rightSlot := ui.Box().Key("atelier-ws-right-slot").Style(
						style.Height(style.Fill), style.MinHeight(0),
						style.Dynamic(func() style.Attr {
							if wsExpandedFullMemo.Get() {
								attrs := []style.Attr{
									style.Grow(1), style.Width(style.Fill), style.MinWidth(0),
								}
								if !s.reduceMotion() && !nativeStageMemo.Get() && !s.themeWaveActive() {
									attrs = append(attrs, style.ZIndex(1), workspaceExpandTransition())
								}
								return style.Of(attrs...)
							}
							w := wsWidthsMemo.Get().wsW
							if wsSettledDockedMemo.Get() {
								attrs := []style.Attr{
									style.NoShrink(true), style.Width(w),
								}
								if !s.reduceMotion() && !s.themeWaveActive() {
									switch {
									case rx.wsDragActive.Get():
										// Keep the transition record clean without Exit while dragging
										// so starting a splitter drag never spawns an exit ghost.
										attrs = append(attrs, instantTransitionAttr)
									case nativeDockMemo.Get():
										attrs = append(attrs, style.ZIndex(1), workspaceDockTransition())
									default:
										snap := wsExpSnapMemo.Get()
										if snap.InFlight && snap.Mode == "ws-restore" {
											attrs = append(attrs, style.ZIndex(1), workspaceRestoreTransition())
										}
									}
								}
								return style.Of(attrs...)
							}
							return style.Of(
								style.NoShrink(true),
								style.Width(w*stageLayoutMemo.Get().wsProg),
								style.Overflow(style.Clip),
							)
						}),
						ui.LiveOpacity(func() float32 {
							snap := wsExpSnapMemo.Get()
							if !s.reduceMotion() || !snap.InFlight {
								return 1
							}
							if wsExpandedFullMemo.Get() || (wsSettledDockedMemo.Get() && snap.Mode == "ws-restore") {
								return snap.StageAlpha
							}
							return 1
						}),
					)
					rightSlot.Children(func() {
						wsMovingFn := func() bool {
							if wsExpandedFullMemo.Get() {
								return false
							}
							return stageLayoutMemo.Get().wsAnimating || rx.wsDragActive.Get()
						}
						wsOpacityFn := func() float32 {
							if wsExpandedFullMemo.Get() {
								return 1
							}
							return stageLayoutMemo.Get().wsProg
						}
						inner := ui.Box().Key("atelier-ws-right-inner").Style(
							style.Height(style.Fill), style.MinHeight(0),
							style.Dynamic(func() style.Attr {
								if wsExpandedFullMemo.Get() || wsSettledDockedMemo.Get() {
									return style.Of(style.Width(style.Fill), style.MinWidth(0))
								}
								return style.Width(wsWidthsMemo.Get().wsW)
							}),
							ui.LivePose(func() style.Transform {
								if wsExpandedFullMemo.Get() || wsSettledDockedMemo.Get() {
									return style.Transform{}
								}
								prog := stageLayoutMemo.Get().wsProg
								return style.Transform{X: (1 - prog) * workspaceSlideOffset}
							}),
						)
						inner.Children(func() {
							s.atelierFloatingRightIsland("atelier-ws-island", wsMovingFn, func() {
								ui.Box().Key("workspace-reveal-content").Style(
									style.Width(style.Fill), style.Height(style.Fill),
									style.MinWidth(0), style.MinHeight(0),
									ui.LiveOpacity(wsOpacityFn),
								).Children(func() {
									s.workspace(wsMovingFn)
								})
							})
						})
					})
				})
			})

			// Docked right Subagent island
			ui.Show(func() bool {
				_, found := s.currentReactive()
				l := stageLayoutMemo.Get()
				return clamp01(subProgAnim.Get()) > 0.005 && l.subDockRight && found && !rx.composingNew.Get()
			}, func() {
				subProgFn := func() float32 { return clamp01(subProgAnim.Get()) }
				ui.Box().Key("atelier-sub-slot").Style(
					style.Width(func() float32 { return stageLayoutMemo.Get().subDockW * subProgFn() }),
					style.Height(style.Fill), style.MinHeight(0),
					style.Overflow(style.Clip), style.NoShrink(true),
				).Children(func() {
					ui.Box().Style(
						style.Width(func() float32 { return stageLayoutMemo.Get().subDockW }),
						style.Height(style.Fill), style.MinHeight(0),
						ui.LiveOpacity(func() float32 { return clampF32(subProgFn()*1.15, 0, 1) }),
						ui.LivePose(func() style.Transform { return style.Transform{X: (1 - subProgFn()) * 22} }),
					).Children(func() {
						s.atelierFloatingRightIsland("atelier-sub-island", func() bool { return subProgFn() < 0.995 }, func() {
							s.subagentPanel(false)
						})
					})
				})
			})

			// Floating Workspace overlay sheet when the stage is too narrow to dock
			// Conversation/CLI (>=620px) + Workspace (>=280px) side by side.
			ui.Show(wsOverlayMountedMemo.Get, func() {
				wsLayer := ui.Box().Key("atelier-ws-overlay-layer").Style(
					style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0), style.Right(0),
					style.Overflow(style.Clip),
				).IgnoreInput(func() bool { return !wsDrawer.Snap().Open })
				wsLayer.Children(func() {
					ui.Box().Key("atelier-ws-overlay-scrim").Style(
						style.Width(style.Fill), style.Height(style.Fill), style.Radius(14),
						style.Background(func() style.Color {
							p := s.pal()
							a := wsDrawer.Snap().ScrimAlpha
							if p.Dark {
								return style.RGBA(0, 0, 0, 0.36*a)
							}
							return style.RGBA(12, 16, 28, 0.16*a)
						}),
					).OnClick(func() { s.setShowWorkspace(false) })

					panel := ui.Box().Key("atelier-ws-overlay-panel").Style(
						style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Right(0),
						style.Width(func() float32 { return stageLayoutMemo.Get().wsOverlayW }),
						style.MinHeight(0), style.Radius(14),
						style.Background(s.palColor(func(p palette) style.Color { return p.PanelOpaque })),
						style.ZIndex(2),
						ui.LivePose(func() style.Transform {
							tx := wsDrawer.Snap().TranslateX
							if tx == 0 {
								return style.Transform{}
							}
							return style.Transform{X: tx}
						}),
						ui.LiveOpacity(func() float32 {
							op := wsDrawer.Snap().Opacity
							if op >= 0.999 {
								return 1
							}
							return op
						}),
					)
					panel.Children(func() {
						movingFn := func() bool { return wsDrawer.Snap().InFlight }
						s.atelierFloatingRightIsland("atelier-ws-island-overlay", movingFn, func() {
							s.workspace(movingFn)
						})
					})
				})
			})
		})

		// Floating expanded sidebar drawer when the window is narrower than atelierExpandedMinWindow
		// and the user explicitly toggles the sidebar open from the 48px icon rail.
		ui.Show(func() bool { return !canDockExpandedFn() && sbDrawer.Snap().Mounted }, func() {
			sbLayer := ui.Box().Key("atelier-sb-overlay-layer").Style(
				style.Position(style.Absolute), style.Top(10), style.Bottom(10), style.Left(10), style.Right(10),
				style.Overflow(style.Clip),
			).IgnoreInput(func() bool { return !sbDrawer.Snap().Open })
			sbLayer.Children(func() {
				ui.Box().Key("atelier-sb-overlay-scrim").Style(
					style.Width(style.Fill), style.Height(style.Fill), style.Radius(14),
					style.Background(func() style.Color {
						p := s.pal()
						a := sbDrawer.Snap().ScrimAlpha
						if p.Dark {
							return style.RGBA(0, 0, 0, 0.42*a)
						}
						return style.RGBA(12, 16, 28, 0.18*a)
					}),
				).OnClick(func() { s.setNarrowSidebarDrawerOpen(false) })

				card := ui.Box().Key("atelier-sb-overlay-card").Style(
					style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0),
					style.Width(sbDrawerWMemo), style.MinHeight(0),
					style.Radius(14), style.Overflow(style.Clip), style.ZIndex(2),
					style.Background(s.palColor(func(p palette) style.Color { return p.PanelOpaque })),
					style.BorderWidth(1),
					style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).SidebarBorder }),
					style.Shadow(func() style.BoxShadow {
						chrome := resolveAtelierChrome(s.pal())
						return style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: chrome.SidebarShadow}
					}),
					ui.LivePose(func() style.Transform {
						tx := sbDrawer.Snap().TranslateX
						if tx == 0 {
							return style.Transform{}
						}
						return style.Transform{X: tx}
					}),
					ui.LiveOpacity(func() float32 {
						op := sbDrawer.Snap().Opacity
						if op >= 0.999 {
							return 1
						}
						return op
					}),
				)
				card.Children(func() {
					s.atelierExpandedSidebar(func() bool { return false })
				})
			})
		})
	})
}

type drawerLayoutState struct {
	reveal    drawerRevealOpts
	window    ui.Size
	resizeSeq uint64
	resetSeq  uint64
	docked    bool
}

// Start slide transitions on the frame that mounts or undocks the drawer, so
// the outgoing layout and the first animated layout share the same geometry.
func newFrameAlignedDrawerReveal(key string, layout func() drawerLayoutState) *drawerRevealController {
	ready := ui.NewSignal(ui.Untrack(layout).reveal)
	var pending drawerRevealOpts
	start := ui.OnFrame(func(ui.Frame) bool {
		ready.Set(pending)
		return false
	})
	start.Stop()
	ui.Watch(layout, func(current, previous drawerLayoutState) {
		next := current.reveal
		if previous.window.Width > 1 {
			windowResized := absF32(current.window.Width-previous.window.Width) > 1.5 ||
				absF32(current.window.Height-previous.window.Height) > 1.5
			next.StaticExempt = next.StaticExempt || windowResized || current.resizeSeq != previous.resizeSeq || current.docked != previous.docked
			next.ResetNow = current.resetSeq != previous.resetSeq
		}
		if next.Open == ready.Peek().Open || next.ReduceMotion || next.ResetNow || next.StaticExempt {
			start.Stop()
			ready.Set(next)
			return
		}
		pending = next
		start.Start()
	})
	return newDrawerReveal(key, ready.Get)
}

func newWorkspaceRevealAnim(open, instant func() bool, resetSeq func() uint64) *ui.Animated {
	initVal := float32(0)
	if open != nil && ui.Untrack(open) {
		initVal = 1
	}
	anim := ui.NewAnimated(initVal, ui.Animation{Duration: workspaceOpenDuration, Ease: workspaceOpenEase})
	type wsRevealKey struct {
		open    bool
		instant bool
		reset   uint64
	}
	inited := false
	var lastReset uint64
	ui.Watch(func() wsRevealKey {
		o := open != nil && open()
		ins := instant != nil && instant()
		var r uint64
		if resetSeq != nil {
			r = resetSeq()
		}
		return wsRevealKey{open: o, instant: ins, reset: r}
	}, func(cur, _ wsRevealKey) {
		target := boolToF32(cur.open)
		resetNow := inited && cur.reset != lastReset
		lastReset = cur.reset
		if !inited || cur.instant || resetNow {
			inited = true
			anim.Jump(target)
			return
		}
		if !cur.open {
			anim.Animate(target, ui.Animation{Duration: sidePanelCloseDur, Ease: motion.SoftEase})
			return
		}
		anim.Animate(target, ui.Animation{Duration: workspaceOpenDuration, Ease: workspaceOpenEase})
	})
	return anim
}

func workspaceDockTransition() style.Attr {
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: workspaceOpenDuration, Ease: workspaceOpenEase},
			ExitDuration: sidePanelCloseDur,
			ExitEase:     ui.EaseOut,
			Position:     true,
			Width:        true,
			ScaleContent: true,
		}),
		style.Enter(style.X(workspaceSlideOffset)),
		style.Exit(style.Opacity(1), style.Pose(style.Transform{XPercent: 100, X: 10})),
	)
}

func workspaceExpandTransition() style.Attr {
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: workspaceOpenDuration, Ease: workspaceOpenEase},
			Position:     true,
			Width:        true,
			ScaleContent: true,
		}),
		style.Enter(style.X(workspaceSlideOffset)),
	)
}

func workspaceRestoreTransition() style.Attr {
	return ui.Animate(&ui.Transition{
		Animation:    ui.Animation{Duration: workspaceOpenDuration, Ease: workspaceOpenEase},
		Position:     true,
		Width:        true,
		ScaleContent: true,
	})
}

var atelierSidebarLayerEnterAttr = style.Of(
	ui.Animate(&ui.Transition{
		Animation: ui.Animation{Duration: sidePanelOpenDur, Ease: ui.EaseOut},
		Position:  true,
	}),
	style.Enter(style.Opacity(1), style.X(-16)),
)

// atelierMorphSidebar renders the single floating left sidebar card that freely resizes
// between [216..maxSideW] and smoothly morphs into the 48px minimal icon rail when collapsed.
func (s *desktop) atelierMorphSidebar(
	curWFn, expandedTargetWFn func() float32,
	sidebarCollapsedFn, canDockExpandedFn, widthSettledFn, animateContentsFn func() bool,
	sbRestoreSeq *ui.Signal[uint64],
) {
	rx := s.rxInit()

	settledCollapsedMemo := ui.NewMemo(func() bool {
		return sidebarCollapsedFn() && (!canDockExpandedFn() ||
			!rx.sidebarDragActive.Get() && widthSettledFn() && curWFn() <= atelierRailWidth)
	})
	settledExpandedMemo := ui.NewMemo(func() bool {
		return canDockExpandedFn() && !rx.sidebarDragActive.Get() && !sidebarCollapsedFn() && curWFn() >= expandedTargetWFn()-1.5
	})
	ui.Watch(settledCollapsedMemo.Get, func(collapsed, _ bool) {
		if !collapsed && rx.railProjectFlyoutID.Peek() != "" {
			s.setRailProjectFlyoutID("")
		}
	})

	host := ui.Box().Key("atelier-sidebar-host").Style(
		style.Width(curWFn), style.Height(style.Fill), style.MinHeight(0), style.NoShrink(true),
	)
	makeSidebarLayer := func(key string, settled func() bool, width, opacity func() float32) ui.Element {
		return ui.Box().Key(key).Style(
			style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0), style.MinHeight(0),
			style.Width(func() style.Length {
				if settled() {
					return style.Fill
				}
				return style.Px(width())
			}),
			ui.LiveOpacity(func() float32 {
				if settled() {
					return 1
				}
				return opacity()
			}),
			style.Dynamic(func() style.Attr {
				if settled() && animateContentsFn() {
					return atelierSidebarLayerEnterAttr
				}
				return style.Attr{}
			}),
		)
	}

	host.Children(func() {
		// Fuse sidebar outer shadow + silk glass wash + optical sheen gradients + 1px border
		// into a single cached GPU bitmap when settled so scrolling/hover/themeWave never
		// re-evaluates full-height boxShadow() erf integrals or sheen linear gradients.
		ui.Box().Key("atelier-sidebar-bg").Style(
			style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill),
			style.ZIndex(-1), style.Radius(radiusShell),
			style.BorderWidth(shellBorderInset),
			style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).SidebarBorder }),
			style.Shadow(func() style.BoxShadow {
				chrome := resolveAtelierChrome(s.pal())
				return style.BoxShadow{X: 0, Y: 4, Blur: 18, Spread: 0, Color: chrome.SidebarShadow}
			}),
		).IgnoreInput(true).MaterialFunc(func() ui.Material {
			p := s.pal()
			chrome := resolveAtelierChrome(p)
			sbLightA, sbDarkA := float32(0.74), float32(0.76)
			if p.Mono {
				sbLightA, sbDarkA = 0.72, 0.76
			} else if p.Nebula && !p.Spring {
				sbLightA, sbDarkA = 0.70, 0.74
			}
			return wallpaperShellGlassMaterial(p, chrome.SidebarBg, sbLightA, sbDarkA, rx.sidebarDragActive.Get())
		}).Cache()

		card := ui.Box().Key("atelier-sidebar-card").Style(
			style.Position(style.Absolute),
			style.Top(shellBorderInset), style.Bottom(shellBorderInset),
			style.Left(shellBorderInset), style.Right(shellBorderInset),
			style.MinHeight(0), style.Radius(radiusShellInner), style.Overflow(style.Clip),
		)
		card.Children(func() {
			contentAlpha := func() float32 {
				const fullOpacityWidth = 180
				return clampF32((curWFn()-atelierRailWidth)/(fullOpacityWidth-atelierRailWidth), 0, 1)
			}
			railAlpha := func() float32 { return clampF32((152-curWFn())/84, 0, 1) }

			// Keep the expanded view mounted through the fade to rail width. Hold
			// its layout width during snaps so the session rows clip in place.
			ui.Show(func() bool { return !settledCollapsedMemo.Get() }, func() {
				makeSidebarLayer("atelier-sb-expanded-layer", settledExpandedMemo.Get, func() float32 {
					if rx.sidebarDragActive.Get() {
						return max(curWFn(), sidebarMinWidth)
					}
					return max(expandedTargetWFn(), sidebarMinWidth)
				}, contentAlpha).Children(func() {
					s.atelierExpandedSidebar(canDockExpandedFn)
				})
			})
			ui.Show(func() bool {
				return settledCollapsedMemo.Get() || !settledExpandedMemo.Get() && railAlpha() > 0.01
			}, func() {
				makeSidebarLayer("atelier-sb-rail-layer", settledCollapsedMemo.Get,
					func() float32 { return atelierRailWidth }, railAlpha).Children(func() {
					s.atelierMinimalRail(canDockExpandedFn, sbRestoreSeq)
				})
			})
		})
	})
}

// atelierResizeGutter renders the 10px interactive channel between the morphing sidebar
// and main stage island, supporting live drag resizing, <148px magnetic snap to 48px rail,
// >=108px drag-out expansion, double-click width reset, and keyboard arrow resizing.
func (s *desktop) atelierResizeGutter(curW, maxSideW func() float32) {
	rx := s.rxInit()
	hovSig := ui.NewSignal(false)

	var (
		pressing    bool
		dragStarted bool
		startWinX   float32
		startW      float32
		startCol    bool
	)

	gutter := ui.Box().Key("atelier-sidebar-splitter").Style(
		style.Width(10), style.Height(style.Fill), style.MinHeight(0), style.NoShrink(true),
		style.Cursor(style.CursorResizeEW),
	).Focusable().Role(ui.RoleSplitter).Label(s.trSig("Resize sidebar"))

	gutter.OnHover(func(in bool) { hovSig.Set(in) })
	gutter.OnShortcut(0, ui.KeyLeft, func() {
		if !rx.sidebarHidden.Peek() {
			next := rx.sidebarW.Peek() - 16
			if next < sidebarMinWidth {
				s.setSidebarHidden(true)
			} else {
				s.setSidebarWidth(next)
				s.persistLayout()
			}
		}
	})
	gutter.OnShortcut(0, ui.KeyRight, func() {
		if rx.sidebarHidden.Peek() {
			s.setSidebarHidden(false)
		} else {
			mw := ui.Untrack(maxSideW)
			s.setSidebarWidth(min(rx.sidebarW.Peek()+16, mw))
			s.persistLayout()
		}
	})
	gutter.OnPointer(func(ev ui.PointerEvent) {
		if ev.Button != 0 && ev.Kind != ui.PointerCancel {
			return
		}
		switch ev.Kind {
		case ui.PointerPress:
			if ev.Clicks >= 2 {
				pressing = false
				dragStarted = false
				s.syncSidebarDrag(false, sidebarDefaultWidth)
				s.setSidebarHidden(false)
				s.setSidebarWidth(sidebarDefaultWidth)
				s.persistLayout()
				return
			}
			pressing = true
			dragStarted = false
			startWinX = ev.Window.X
			startW = ui.Untrack(curW)
			startCol = rx.sidebarHidden.Peek()
		case ui.PointerMove:
			if !pressing {
				return
			}
			dx := ev.Window.X - startWinX
			// Keep settled layout and glass until the pointer actually moves horizontally.
			if !dragStarted {
				if dx == 0 {
					return
				}
				dragStarted = true
				s.sidebarDragStartCollapsed = startCol
			}
			rawW := startW + dx
			mw := ui.Untrack(maxSideW)
			s.syncSidebarDrag(true, rawW)
			liveW := clampF32(rawW, atelierRailWidth, mw)
			// Remember valid expanded width live while preserving >= sidebarMinWidth
			// whenever the user drags down into the magnetic collapse zone.
			if liveW >= sidebarMinWidth {
				s.setSidebarWidth(liveW)
			}
		case ui.PointerRelease:
			if !pressing {
				return
			}
			wasDragging := dragStarted
			pressing = false
			dragStarted = false
			if wasDragging {
				mw := ui.Untrack(maxSideW)
				liveW := clampF32(s.sidebarDragRawW, atelierRailWidth, mw)
				if !s.sidebarDragStartCollapsed {
					if liveW < sidebarSnapThreshold {
						s.setSidebarHidden(true)
					} else {
						s.setSidebarHidden(false)
						s.setSidebarWidth(max(liveW, sidebarMinWidth))
						s.persistLayout()
					}
				} else {
					if liveW >= sidebarExpandDragMin {
						s.setSidebarHidden(false)
						if liveW >= sidebarMinWidth {
							s.setSidebarWidth(liveW)
							s.persistLayout()
						}
					} else {
						s.setSidebarHidden(true)
					}
				}
				s.syncSidebarDrag(false, s.sidebarDragRawW)
			}
		case ui.PointerCancel:
			pressing = false
			dragStarted = false
			if rx.sidebarDragActive.Peek() {
				s.syncSidebarDrag(false, s.sidebarDragRawW)
			}
		}
	})

	ui.Effect(func() {
		_ = s.pal()
		_ = hovSig.Get()
		_ = gutter.FocusVisible()
		_ = rx.sidebarDragActive.Get()
		_ = curW()
		gutter.Repaint()
	})
	gutter.Draw(func(pt *ui.Painter, r ui.Rect) {
		hov := hovSig.Peek()
		focused := ui.Untrack(gutter.FocusVisible)
		dragging := rx.sidebarDragActive.Peek()
		if !hov && !dragging && !focused {
			return
		}
		p := s.palPeek()
		chrome := resolveAtelierChrome(p)
		cw := ui.Untrack(curW)
		inSnapZone := dragging && ((!s.sidebarDragStartCollapsed && cw < sidebarSnapThreshold) ||
			(s.sidebarDragStartCollapsed && cw >= sidebarExpandDragMin))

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
func (s *desktop) atelierWorkspaceResizeGutter(curMainW, usableW, minMainW, maxMainW, minMainPct, maxMainPct func() float32) {
	rx := s.rxInit()
	hovSig := ui.NewSignal(false)

	var (
		pressing    bool
		dragStarted bool
		startWinX   float32
		startMainW  float32
	)

	gutter := ui.Box().Key("atelier-workspace-splitter").Style(
		style.Width(atelierStageGapWidth), style.Height(style.Fill), style.MinHeight(0),
		style.NoShrink(true), style.Cursor(style.CursorResizeEW),
	).Focusable().Role(ui.RoleSplitter).Label(s.trSig("Resize workspace"))

	commitMainW := func(nextMainW float32) {
		clampedW := clampF32(nextMainW, ui.Untrack(minMainW), ui.Untrack(maxMainW))
		uw := ui.Untrack(usableW)
		if uw > 0 {
			s.setMainPct(clampF32(clampedW/uw*100, ui.Untrack(minMainPct), ui.Untrack(maxMainPct)))
		}
	}

	gutter.OnHover(func(in bool) { hovSig.Set(in) })
	gutter.OnShortcut(0, ui.KeyLeft, func() {
		commitMainW(ui.Untrack(curMainW) - 16)
		s.persistLayout()
	})
	gutter.OnShortcut(0, ui.KeyRight, func() {
		commitMainW(ui.Untrack(curMainW) + 16)
		s.persistLayout()
	})
	gutter.OnPointer(func(ev ui.PointerEvent) {
		if ev.Button != 0 && ev.Kind != ui.PointerCancel {
			return
		}
		switch ev.Kind {
		case ui.PointerPress:
			if ev.Clicks >= 2 {
				pressing = false
				dragStarted = false
				s.syncWsDrag(false, s.wsDragRawMainW)
				s.setMainPct(clampF32(62, ui.Untrack(minMainPct), ui.Untrack(maxMainPct)))
				s.persistLayout()
				return
			}
			pressing = true
			dragStarted = false
			startWinX = ev.Window.X
			startMainW = ui.Untrack(curMainW)
		case ui.PointerMove:
			if !pressing {
				return
			}
			dx := ev.Window.X - startWinX
			if !dragStarted {
				if dx == 0 {
					return
				}
				dragStarted = true
			}
			rawMainW := startMainW + dx
			s.syncWsDrag(true, rawMainW)
			commitMainW(rawMainW)
		case ui.PointerRelease:
			if !pressing {
				return
			}
			wasDragging := dragStarted
			pressing = false
			dragStarted = false
			if wasDragging {
				commitMainW(s.wsDragRawMainW)
				s.syncWsDrag(false, s.wsDragRawMainW)
				s.persistLayout()
			}
		case ui.PointerCancel:
			pressing = false
			dragStarted = false
			if rx.wsDragActive.Peek() {
				s.syncWsDrag(false, s.wsDragRawMainW)
			}
		}
	})

	ui.Effect(func() {
		_ = s.pal()
		_ = hovSig.Get()
		_ = gutter.FocusVisible()
		_ = rx.wsDragActive.Get()
		gutter.Repaint()
	})
	gutter.Draw(func(pt *ui.Painter, r ui.Rect) {
		hov := hovSig.Peek()
		focused := ui.Untrack(gutter.FocusVisible)
		dragging := rx.wsDragActive.Peek()
		if !hov && !dragging && !focused {
			return
		}
		p := s.palPeek()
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
func (s *desktop) atelierBottomResizeHandle(curTopH, totalH, minTopH, maxTopH, minTopPct, maxTopPct func() float32) {
	rx := s.rxInit()
	hovSig := ui.NewSignal(false)

	var (
		pressing    bool
		dragStarted bool
		startWinY   float32
		startTopH   float32
	)

	handle := ui.Box().Key("atelier-bottom-splitter").Style(
		style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0),
		style.Height(7), style.ZIndex(4), style.Cursor(style.CursorResizeNS),
	).Focusable().Role(ui.RoleSplitter).Label(s.trSig("Resize Git log"))

	commitTopH := func(nextTopH float32) {
		clampedTopH := clampF32(nextTopH, ui.Untrack(minTopH), ui.Untrack(maxTopH))
		th := ui.Untrack(totalH)
		if th > 0 {
			s.setTerminalSplit(clampF32(clampedTopH/th*100, ui.Untrack(minTopPct), ui.Untrack(maxTopPct)))
		}
	}

	handle.OnHover(func(in bool) { hovSig.Set(in) })
	handle.OnShortcut(0, ui.KeyUp, func() {
		commitTopH(ui.Untrack(curTopH) - 16)
		s.persistLayout()
	})
	handle.OnShortcut(0, ui.KeyDown, func() {
		commitTopH(ui.Untrack(curTopH) + 16)
		s.persistLayout()
	})
	handle.OnPointer(func(ev ui.PointerEvent) {
		if ev.Button != 0 && ev.Kind != ui.PointerCancel {
			return
		}
		switch ev.Kind {
		case ui.PointerPress:
			if ev.Clicks >= 2 {
				pressing = false
				dragStarted = false
				s.syncBottomDrag(false)
				s.setTerminalSplit(clampF32(70, ui.Untrack(minTopPct), ui.Untrack(maxTopPct)))
				s.persistLayout()
				return
			}
			pressing = true
			dragStarted = false
			startWinY = ev.Window.Y
			startTopH = ui.Untrack(curTopH)
		case ui.PointerMove:
			if !pressing {
				return
			}
			dy := ev.Window.Y - startWinY
			if !dragStarted {
				if dy == 0 {
					return
				}
				dragStarted = true
			}
			s.bottomDragRawTopH = startTopH + dy
			s.syncBottomDrag(true)
			commitTopH(s.bottomDragRawTopH)
		case ui.PointerRelease:
			if !pressing {
				return
			}
			wasDragging := dragStarted
			pressing = false
			dragStarted = false
			if wasDragging {
				commitTopH(s.bottomDragRawTopH)
				s.syncBottomDrag(false)
				s.persistLayout()
			}
		case ui.PointerCancel:
			pressing = false
			dragStarted = false
			if rx.bottomDragActive.Peek() {
				s.syncBottomDrag(false)
			}
		}
	})

	ui.Effect(func() {
		_ = s.pal()
		_ = hovSig.Get()
		_ = handle.FocusVisible()
		_ = rx.bottomDragActive.Get()
		handle.Repaint()
	})
	handle.Draw(func(pt *ui.Painter, r ui.Rect) {
		hov := hovSig.Peek()
		focused := ui.Untrack(handle.FocusVisible)
		dragging := rx.bottomDragActive.Peek()
		if !hov && !dragging && !focused {
			return
		}
		p := s.palPeek()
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
					{Color: style.RGBA(255, 255, 255, 0.032), At: 0},
					{Color: style.RGBA(255, 255, 255, 0), At: 0.76},
				},
			}, radiusShellInner)
		} else {
			fillAmbientGradient(pt, r, ui.RadialGradient{
				Center: ui.Point{X: 0.12, Y: 0.06},
				Radius: max(r.W*0.66, 280),
				Stops: []ui.GradientStop{
					{Color: style.RGBA(255, 255, 255, 0.22), At: 0},
					{Color: style.RGBA(255, 255, 255, 0), At: 0.76},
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
			c1, c2, c3 = style.Hex("#248F83"), style.Hex("#CBB27D"), style.Hex("#5B7FE6")
			a1, a2, a3 = 0.14*scale, 0.10*scale, 0.09*scale
		} else {
			c1, c2, c3 = style.Hex("#47C1B2"), style.Hex("#E7C784"), style.Hex("#8BB4F6")
			a1, a2, a3 = 0.15*scale, 0.14*scale, 0.11*scale
		}
	} else if p.Nebula {
		if p.Dark {
			c1, c2, c3 = style.Hex("#7C3AED"), style.Hex("#2563EB"), style.Hex("#06B6D4")
			a1, a2, a3 = 0.18*scale, 0.14*scale, 0.11*scale
		} else {
			c1, c2, c3 = style.Hex("#A78BFA"), style.Hex("#60A5FA"), style.Hex("#F472B6")
			a1, a2, a3 = 0.16*scale, 0.13*scale, 0.10*scale
		}
	}
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.16, Y: 0.14},
		Radius: max(r.W*0.72, 260),
		Stops: []ui.GradientStop{
			{Color: style.RGBA(c1.R, c1.G, c1.B, a1), At: 0},
			{Color: style.RGBA(c1.R, c1.G, c1.B, 0), At: 0.78},
		},
	}, radiusShellInner)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.86, Y: 0.42},
		Radius: max(r.W*0.68, 240),
		Stops: []ui.GradientStop{
			{Color: style.RGBA(c2.R, c2.G, c2.B, a2), At: 0},
			{Color: style.RGBA(c2.R, c2.G, c2.B, 0), At: 0.78},
		},
	}, radiusShellInner)
	fillAmbientGradient(pt, r, ui.RadialGradient{
		Center: ui.Point{X: 0.34, Y: 0.88},
		Radius: max(r.W*0.75, 280),
		Stops: []ui.GradientStop{
			{Color: style.RGBA(c3.R, c3.G, c3.B, a3), At: 0},
			{Color: style.RGBA(c3.R, c3.G, c3.B, 0), At: 0.78},
		},
	}, radiusShellInner)
}

func (s *desktop) atelierFloatingRightIsland(key string, movingFn func() bool, content func()) {
	c := ui.Current()
	ui.Box().Key(key).Style(
		style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
	).Children(func() {
		// Fuse right-island drop shadow + 3-radial-gradient ambient aura + silk glass wash +
		// 1px border into one cached GPU texture when settled so scrolling/themeWave never
		// re-evaluates full-island boxShadow() erf integrals or radial fills.
		bg := ui.Box().Key(key+"-bg").Style(
			style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill),
			style.ZIndex(-1), style.Radius(radiusShell),
			style.BorderWidth(shellBorderInset),
			style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).RightIslandBd }),
			style.Shadow(func() style.BoxShadow {
				chrome := resolveAtelierChrome(s.pal())
				return style.BoxShadow{X: 0, Y: 6, Blur: 22, Spread: 0, Color: chrome.RightIslandSh}
			}),
		).IgnoreInput(true).Cache()
		bg.Children(func() {
			bgDraw := ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill)).IgnoreInput(true)
			type rightIslandPaint struct {
				material                   frostedMaterial
				dark, mono, spring, nebula bool
				reduceTransparency         bool
				glassLevel                 float32
				sendGrad                   [2]style.Color
				accent                     style.Color
			}
			paint := ui.NewMemo(func() rightIslandPaint {
				p := s.pal()
				rLightA, rDarkA := float32(0.76), float32(0.80)
				if p.Spring {
					rLightA, rDarkA = 0.78, 0.80
				} else if p.Nebula && !p.Mono {
					rLightA, rDarkA = 0.74, 0.78
				}
				material := wallpaperRightIslandMaterial(p, resolveAtelierChrome(p).RightIslandBg, rLightA, rDarkA, 22, s.stageAnimActive())
				if movingFn != nil && movingFn() {
					material.Radius = 0
				}
				return rightIslandPaint{
					material:           material,
					dark:               p.Dark,
					mono:               p.Mono,
					spring:             p.Spring,
					nebula:             p.Nebula,
					reduceTransparency: c.Preferences().ReduceTransparency,
					glassLevel:         p.GlassLevel,
					sendGrad:           p.SendGrad,
					accent:             p.Accent,
				}
			})
			ui.Watch(paint.Get, func(_, _ rightIslandPaint) { bgDraw.Repaint() })
			bgDraw.Draw(func(pt *ui.Painter, r ui.Rect) {
				drawRightIslandAmbientAura(pt, r, s.palPeek())
				paint.Peek().material.PaintMaterial(pt, r, [4]float32{radiusShellInner, radiusShellInner, radiusShellInner, radiusShellInner})
			})
		})

		ui.Column().Key(key+"-glass").Style(
			style.Position(style.Absolute),
			style.Top(shellBorderInset), style.Bottom(shellBorderInset),
			style.Left(shellBorderInset), style.Right(shellBorderInset),
			style.MinWidth(0), style.MinHeight(0),
			style.Radius(radiusShellInner), style.Overflow(style.Clip),
		).Children(content)
	})
}

func atelierTopbarSoftPillColors(p palette) (bg, hov, branchBd style.Color) {
	if p.Dark {
		return style.RGBA(255, 255, 255, 0.08), style.RGBA(255, 255, 255, 0.13), style.RGBA(255, 255, 255, 0.16)
	}
	if p.Mono {
		return style.RGBA(255, 255, 255, 0.36), style.RGBA(255, 255, 255, 0.58), style.RGBA(255, 255, 255, 0.62)
	}
	return style.RGBA(255, 255, 255, 0.44), style.RGBA(255, 255, 255, 0.68), style.RGBA(255, 255, 255, 0.70)
}

// atelierTopCommandBar renders Zone 1: the unified floating capsule top command bar.
// Optically centers the floating pill bar and its controls on the macOS traffic-light axis,
// keeping symmetrical 10px spacing on top, left, right, and between the topbar and body cards.
func (s *desktop) atelierTopCommandBar(bottomRestoreSeq *ui.Signal[uint64]) {
	c := ui.Current()
	rx := s.rxInit()
	barReader := c.TitleBar()
	winSize := c.Size()

	ui.Watch(rx.connected.Get, func(conn, _ bool) {
		if conn {
			s.maybeLoadPluginBadges()
		}
	})

	const (
		sideMargin float32 = 10
		innerH     float32 = 40
	)

	ui.Box().Key("atelier-cmd-topbar-wrap").Style(
		style.Width(style.Fill),
		style.Padding(func() style.Edges {
			bar := barReader.Get()
			padTop := float32(10)
			if bar.Left > 0 && bar.Height > 0 {
				// Center the 40px floating bar cleanly onto the macOS traffic-light axis (bar.Height / 2).
				// With TrafficLightPosition{X: 24, Y: 23} (bar.Height == 60), padTop is exactly 10px —
				// matching left/right/bottom/inter-card margins symmetrically.
				padTop = max(float32(2), (bar.Height-innerH)/2)
			}
			return style.Pad(padTop, sideMargin, 0, sideMargin)
		}),
		style.NoShrink(true),
	).DragWindow().Children(func() {
		ui.Box().Key("atelier-cmd-topbar-host").Style(
			style.Width(style.Fill), style.Height(innerH),
		).DragWindow().Children(func() {
			// Cache the static topbar drop shadow + silk glass + optical sheen gradients +
			// 1px border into one GPU texture so scrolling/hover/themeWave never re-shades them.
			ui.Box().Key("atelier-cmd-topbar-bg").Style(
				style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill),
				style.ZIndex(-1), style.Radius(radiusShell),
				style.BorderWidth(shellBorderInset),
				style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).TopbarBorder }),
				style.Shadow(func() style.BoxShadow {
					p := s.pal()
					barShadow := style.RGBA(18, 24, 34, 0.08)
					if p.Dark {
						barShadow = style.RGBA(0, 0, 0, 0.30)
					}
					return style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: barShadow}
				}),
			).IgnoreInput(true).MaterialFunc(func() ui.Material {
				p := s.pal()
				chrome := resolveAtelierChrome(p)
				topLightA, topDarkA := float32(0.74), float32(0.76)
				if p.Nebula && !p.Spring && !p.Mono {
					topLightA, topDarkA = 0.70, 0.72
				}
				return wallpaperShellGlassMaterial(p, chrome.TopbarBg, topLightA, topDarkA, false)
			}).Cache()

			ui.Row().Key("atelier-cmd-topbar").Style(
				style.Position(style.Absolute), style.Top(1), style.Bottom(1), style.Left(1), style.Right(1),
				style.Padding(func() style.Edges {
					bar := barReader.Get()
					innerLeftPad := float32(14)
					if bar.Left > 0 {
						innerLeftPad = max(innerLeftPad, bar.Left+12-sideMargin)
					}
					innerRightPad := float32(12)
					if s.useCustomWindowsCaption() {
						// Exact 6px right inset aligns 28px-tall Radius(8) caption controls concentrically
						// inside the 40px-tall Radius(14) floating Liquid Glass topbar capsule.
						innerRightPad = 6
					} else if bar.Right > 0 {
						innerRightPad = max(innerRightPad, bar.Right+8-sideMargin)
					}
					return style.Pad(0, innerRightPad, 0, innerLeftPad)
				}),
				style.Gap(10), style.Align(style.Center),
			).DragWindow().Children(func() {
				// ── Left: Brand Mark + Kephal | [Folder Project ▾] [GitBranch main] ──
				projMaxWFn := func() float32 {
					if winSize.Get().Width < 920 {
						return 112
					}
					return 168
				}
				branchMaxWFn := func() float32 {
					if winSize.Get().Width < 920 {
						return 92
					}
					return 148
				}

				type topbarIdentity struct {
					projLabel   string
					branchLabel string
					hasSection  bool
				}
				identMemo := ui.NewMemo(func() topbarIdentity {
					_ = rx.topBranchRev.Get()
					_ = rx.projects.Get()
					t, found := s.currentReactive()
					mode := rx.workbenchMode.Get()
					var proj domain.Project
					var branchLabel string
					if rx.composingNew.Get() {
						proj = s.projectForReactive(rx.project.Get())
						branchLabel = strings.TrimSpace(proj.Branch)
					} else if mode != "" {
						_ = rx.workbenchRev.Get()
						proj = s.projectForReactive(s.activeBoardProjectID())
						branchLabel = strings.TrimSpace(proj.Branch)
					} else if found {
						proj = s.projectForReactive(t.ProjectID)
						branchLabel = displayThreadBranch(t, proj)
					} else if pid := rx.project.Get(); pid != "" {
						proj = s.projectForReactive(pid)
						branchLabel = strings.TrimSpace(proj.Branch)
					}
					projLabel := strings.TrimSpace(proj.Name)
					return topbarIdentity{
						projLabel:   projLabel,
						branchLabel: branchLabel,
						hasSection:  projLabel != "" || branchLabel != "" || mode != "",
					}
				})

				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.MinWidth(0), style.Shrink(1)).Children(func() {
					kephalBrandMarkReactive(s.pal, 17)
					ui.Text(buildinfo.ProductName).Style(
						style.FontSize(14), style.FontWeight(660), style.LetterSpacing(-0.2),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true), style.NoShrink(true),
					)

					ui.Show(func() bool { return identMemo.Get().hasSection }, func() {
						ui.Box().Style(
							style.Width(1), style.Height(13),
							style.Background(s.palColor(func(p palette) style.Color { return p.BorderStrong.Alpha(0.42) })),
							style.Margin(0, 1), style.NoShrink(true),
						)

						ui.Show(func() bool { return identMemo.Get().projLabel != "" }, func() {
							// Calm non-interactive project identity pill (branch switching lives on the Git branch chip).
							ui.Row().Key("topbar-project-pill").Style(
								style.Height(26), style.Padding(0, 10), style.Gap(5.5), style.Radius(13),
								style.Align(style.Center), style.MinWidth(0), style.Shrink(1),
								style.BorderWidth(1),
								style.BorderColor(func() style.Color {
									_, _, branchBd := atelierTopbarSoftPillColors(s.pal())
									return branchBd
								}),
							).Children(func() {
								ui.Icon(kubai.Folder()).Style(
									style.FontSize(12),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.NoShrink(true),
								)
								ui.Text(func() string { return identMemo.Get().projLabel }).Style(
									style.FontSize(12), style.FontWeight(560),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true), style.Ellipsis("…"),
									style.MaxWidth(projMaxWFn), style.MinWidth(0), style.Shrink(1),
								)
							})
						}, func() {
							openBtn := ui.ButtonBase().Key("topbar-open-project").Label(s.trSig("Open project")).Style(
								style.Height(26), style.Padding(0, 10), style.Gap(5.5), style.Radius(13),
								style.Align(style.Center), style.MinWidth(0), style.Shrink(1),
								style.BorderWidth(1), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									softBg, softHov, _ := atelierTopbarSoftPillColors(p)
									return style.Of(
										style.Background(softBg),
										style.BorderColor(style.Transparent),
										style.Hover(style.Background(softHov), style.BorderColor(p.Border)),
										p.TransitionAttr,
									)
								}),
							)
							openBtn.Children(func() {
								ui.Icon(kubai.FolderPlus()).Style(
									style.FontSize(12.5),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.NoShrink(true),
								)
								ui.Text(s.trSig("Open project")).Style(
									style.FontSize(12), style.FontWeight(560),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
									style.SingleLine(true), style.Ellipsis("…"),
									style.MaxWidth(projMaxWFn), style.MinWidth(0), style.Shrink(1),
								)
							}).OnClick(s.pickProject)
						})

						ui.Show(func() bool { return identMemo.Get().branchLabel != "" }, func() {
							s.renderTopbarBranchControl(branchMaxWFn)
						})
					})
				})

				ui.Spacer()

				// ── Right: [GUI | CLI] Capsule + Compact Quota Capsule + Borderless Panel Toggles ──
				// Keeping the trailing dock toggle slot at a constant 56px width guarantees the
				// [GUI | CLI] switch and Quota pill stay locked at identical X coordinates across
				// GUI <-> CLI <-> Board <-> DAG transitions (zero jump, zero topbar reflow).
				ui.Row().Style(style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Show(func() bool {
						_ = rx.extRev.Get()
						return winSize.Get().Width >= 1060 && len(s.ext.pluginBadges) > 0
					}, func() {
						s.headerPluginBadges()
					})
					s.headerCLIGUISwitch()
					ui.Show(func() bool { return winSize.Get().Width >= 960 }, func() {
						s.headerQuotaPill()
					})

					showBottomToggleFn := func() bool {
						_, found := s.currentReactive()
						return found && !rx.composingNew.Get() && rx.workbenchMode.Get() == workbenchSessions
					}
					showRightToggleFn := func() bool {
						_, wsFound := s.workspaceTargetReactive()
						return wsFound
					}

					const dockSlotW float32 = 56
					dockSlot := ui.Row().Key("atelier-dock-toggles-wrap").Style(
						style.Width(dockSlotW), style.Height(28), style.Gap(4),
						style.Align(style.Center), style.Justify(style.End), style.NoShrink(true),
					)
					dockSlot.Children(func() {
						dockToggle := func(key string, tip func() string, hk string, icon *ui.SVG, active func() bool, onClick func(ui.Element)) ui.Element {
							b := ui.ButtonBase().Key(key).Label(tip).Style(
								style.Width(26), style.Height(26), style.Radius(radiusControl),
								style.Align(style.Center), style.Justify(style.Center),
								style.NoShrink(true), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									softBg, _, _ := atelierTopbarSoftPillColors(p)
									if active() {
										return style.Of(
											style.Background(softBg),
											style.TextColor(p.Text),
											p.TransitionAttr,
										)
									}
									return style.Of(
										style.Background(style.Transparent),
										style.TextColor(p.TextMuted),
										style.Hover(style.Background(softBg), style.TextColor(p.Text)),
										p.TransitionAttr,
									)
								}),
							)
							b.Children(func() {
								ui.Icon(icon).Style(style.FontSize(15))
							}).OnClick(func() { onClick(b) })
							ui.Show(func() bool { return !b.Focused() }, func() {
								overlay.Tooltip(b, tip, overlay.TooltipProps{Hotkey: hk})
							})
							return b
						}

						ui.Show(showBottomToggleFn, func() {
							checksBtn := dockToggle("show-checks", s.trSig("Toggle Git log"), "mod+j", kubai.PanelBottom(), rx.showChecks.Get, func(btn ui.Element) {
								s.markBottomDrawerTriggered(btn.FocusVisible(), true)
								if t, ok := s.current(); ok {
									s.toggleBottomDrawer(t)
								}
							})
							if bottomRestoreSeq != nil {
								ui.Watch(bottomRestoreSeq.Get, func(v, _ uint64) {
									if v > 0 {
										s.consumeBottomDrawerRestoreTrigger(checksBtn)
									}
								})
							}
						})
						ui.Show(showRightToggleFn, func() {
							dockToggle("toggle-workspace", s.trSig("Toggle workspace panel"), "mod+\\", kubai.PanelRight(), rx.showWorkspace.Get, func(_ ui.Element) {
								s.toggleWorkspacePanel()
							})
						})
					})

					ui.Show(s.useCustomWindowsCaption, func() {
						s.renderWindowsCaptionControls("atelier-win-ctrl", func() bool { return !s.hasModalCoveringTopbar() })
					})
				})
			})
		})
	})
}

// headerPluginBadges renders declarative status pills contributed by enabled moejs script
// plugins directly inside the topbar with native MyGo styling (0 FPS when idle).
func (s *desktop) headerPluginBadges() {
	rx := s.rxInit()
	badgesMemo := ui.NewMemoFunc(func() []domain.PluginBadge {
		_ = rx.extRev.Get()
		if len(s.ext.pluginBadges) == 0 {
			return nil
		}
		out := make([]domain.PluginBadge, len(s.ext.pluginBadges))
		copy(out, s.ext.pluginBadges)
		return out
	}, nil)

	ui.Row().Key("atelier-plugin-badges").Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.For(badgesMemo, func(b domain.PluginBadge) string {
			return b.PluginID + "-" + b.ID
		}, func(b domain.PluginBadge) {
			text := b.Label
			if b.Value != "" {
				text += " · " + b.Value
			}
			key := "pl-badge-" + b.PluginID + "-" + b.ID
			toneColors := func(p palette) (bg, bd, fg style.Color) {
				switch b.Tone {
				case "accent":
					return p.AccentSurface, p.Accent.Alpha(0.32), p.Accent
				case "success":
					return p.SuccessSurface, p.Success.Alpha(0.32), p.Success
				case "warning":
					return p.WarningSurface, p.Warning.Alpha(0.32), p.Warning
				case "danger":
					return p.DangerSurface, p.Danger.Alpha(0.32), p.Danger
				default:
					return p.SidebarControl, p.Border, p.TextMuted
				}
			}

			el := ui.ButtonBase().Key(key).Label(text).Style(
				style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(8),
				style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bg, bd, fg := toneColors(p)
					if b.Command != "" {
						return style.Of(
							style.Background(bg),
							style.BorderColor(bd),
							style.TextColor(fg),
							style.Cursor(style.CursorPointer),
							style.Hover(style.BorderColor(p.Accent)),
							p.TransitionAttr,
						)
					}
					return style.Of(
						style.Background(bg),
						style.BorderColor(bd),
						style.TextColor(fg),
						p.TransitionAttr,
					)
				}),
			)
			el.Children(func() {
				ui.Icon(kubai.Puzzle()).Style(style.FontSize(11.5), style.NoShrink(true))
				ui.Text(text).Style(
					style.FontSize(11), style.FontWeight(580), style.FontFeatures("tnum"),
					style.SingleLine(true),
				)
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
				overlay.Tooltip(el, b.Tooltip, overlay.TooltipProps{})
			}
		})
	})
}

// drawAtelierPrimaryCTA paints the primary New Session CTA in both the expanded sidebar
// and the 48px minimal icon rail: silk daylight gradient in Light mode, and a calm
// nocturnal jewel-glass fill (zero neon glare) in Dark mode.
func drawAtelierPrimaryCTA(pt *ui.Painter, r ui.Rect, p palette, radius float32, hovered bool) {
	if p.Mono {
		if p.Dark {
			c0, c1 := style.Hex("#2B2E36"), style.Hex("#383C46")
			rimA := float32(0.22)
			if hovered {
				c0, c1 = style.Hex("#333741"), style.Hex("#434855")
				rimA = 0.30
			}
			pt.Shadow(r, radius, 0, 4, 14, 0, style.RGBA(0, 0, 0, 0.38))
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 145,
				Stops: []ui.GradientStop{
					{Color: c0, At: 0},
					{Color: c1, At: 1},
				},
			}, radius)
			pt.Border(r, style.RGBA(255, 255, 255, rimA), 1, radius)
			paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
				style.RGBA(255, 255, 255, 0.06),
				style.RGBA(255, 255, 255, 0.28),
			)
			return
		}
		// Sculpted anodized obsidian anchor pill (matching the dark monolith language).
		c0, c1 := style.Hex("#1E2025"), style.Hex("#2D3038")
		if hovered {
			c0, c1 = style.Hex("#25282F"), style.Hex("#373B45")
		}
		pt.Shadow(r, radius, 0, 5, 16, 0, style.RGBA(14, 18, 26, 0.22))
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 145,
			Stops: []ui.GradientStop{
				{Color: c0, At: 0},
				{Color: c1, At: 1},
			},
		}, radius)
		pt.Border(r, style.RGBA(255, 255, 255, 0.16), 1, radius)
		paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
			style.RGBA(255, 255, 255, 0.08),
			style.RGBA(255, 255, 255, 0.26),
		)
		return
	}
	if p.Dark {
		a0, a1, rimA := float32(0.28), float32(0.16), float32(0.36)
		if hovered {
			a0, a1, rimA = 0.38, 0.24, 0.52
		}
		pt.Shadow(r, radius, 0, 4, 14, 0, style.RGBA(0, 0, 0, 0.36))
		pt.Fill(r, p.SurfaceRaised.Alpha(0.46), radius)
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 145,
			Stops: []ui.GradientStop{
				{Color: p.SendGrad[0].Alpha(a0), At: 0},
				{Color: p.SendGrad[1].Alpha(a1), At: 1},
			},
		}, radius)
		pt.Border(r, p.SendGrad[0].Mix(style.Hex("#FFFFFF"), 0.28).Alpha(rimA), 1, radius)
		paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
			style.RGBA(255, 255, 255, 0.065),
			style.RGBA(255, 255, 255, 0.26),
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
	pt.Border(r, style.RGBA(255, 255, 255, 0.24), 1, radius)
	paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
		style.RGBA(255, 255, 255, 0.11),
		style.RGBA(255, 255, 255, 0.32),
	)
}

func paintAtelierRailGlassWell(pt *ui.Painter, r ui.Rect, p palette, rad float32, emphasized bool) {
	if p.Dark {
		fillA := float32(0.05)
		rimA := float32(0.10)
		if emphasized {
			fillA = 0.075
			rimA = 0.14
		}
		pt.Fill(r, style.RGBA(255, 255, 255, fillA), rad)
		pt.Border(r, style.RGBA(255, 255, 255, rimA), 1, rad)
		paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
			style.RGBA(255, 255, 255, 0.03),
			style.RGBA(255, 255, 255, 0.12),
		)
		return
	}
	wellFill := style.RGBA(255, 255, 255, 0.44)
	if p.Spring {
		wellFill = style.RGBA(255, 254, 249, 0.50)
	}
	if emphasized {
		if p.Spring {
			wellFill = style.RGBA(255, 254, 249, 0.58)
		} else {
			wellFill = style.RGBA(255, 255, 255, 0.58)
		}
	}
	pt.Shadow(r, rad, 0, 2, 10, 0, style.RGBA(28, 36, 48, 0.055))
	pt.Fill(r, wellFill, rad)
	pt.Border(r, style.RGBA(255, 255, 255, 0.78), 1, rad)
	paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
		style.RGBA(255, 255, 255, 0.10),
		style.RGBA(255, 255, 255, 0.42),
	)
}

// atelierMinimalRail renders the collapsed 48px floating Liquid Glass icon rail:
// Top frosted nav capsule ([+] | [💬] [☰] [>_] [⑂] [📁] [✨]) | etched divider |
// Scrollable Projects (selected project highlighted; live working sessions shown inline under
// their project; clicking any project opens a right-side Liquid Glass session flyout) |
// etched divider | [🔍] [🌙/☀️] [⚙].
func (s *desktop) atelierMinimalRail(canDockExpandedFn func() bool, sbRestoreSeq *ui.Signal[uint64]) {
	rx := s.rxInit()

	hasChangeFilesFn := func() bool {
		t, found := s.currentReactive()
		files, _, _ := s.atelierChangeStatsReactive(t, found)
		return files > 0
	}
	subagentCountFn := func() int {
		t, found := s.currentReactive()
		if !found {
			return 0
		}
		_ = rx.runsRev.Get()
		_ = s.session(t.ID).rxInit().subagentsRev.Get()
		_, subs := s.threadSubagents(t)
		return len(subs)
	}

	ui.Column().Key("atelier-minimal-rail").Style(
		style.Width(style.Fill), style.Height(style.Fill), style.MinHeight(0),
		style.Padding(7, 0, 7, 0), style.Gap(0), style.Align(style.Center),
	).Children(func() {
		railBtn := func(
			key string,
			tip func() string,
			hk string,
			iconFn func() *ui.SVG,
			sz float32,
			activeFn, disabledFn, badgeDotFn func() bool,
			onClick func(),
		) ui.Element {
			b := ui.ButtonBase().Key(key).Label(tip)
			if disabledFn != nil {
				b.Disabled(disabledFn)
			}
			b.Style(
				style.Width(sz), style.Height(sz), style.Radius(radiusControl),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					chrome := resolveAtelierChrome(p)
					if disabledFn != nil && disabledFn() {
						return style.Of(
							style.Opacity(0.40),
							style.BorderColor(style.Transparent),
							style.TextColor(p.IconMuted),
							style.Cursor(style.CursorNotAllowed),
							p.TransitionAttr,
						)
					}
					if activeFn != nil && activeFn() {
						attrs := []style.Attr{
							style.Cursor(style.CursorPointer),
							style.Background(chrome.RailActiveBg),
							style.BorderColor(chrome.RailActiveBd),
							style.TextColor(chrome.RailActiveFg),
							p.TransitionAttr,
						}
						if !p.Dark {
							attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 4, Spread: 0, Color: p.Shadow.Alpha(0.28)}))
						}
						return style.Of(attrs...)
					}
					return style.Of(
						style.Cursor(style.CursorPointer),
						style.Background(style.Transparent),
						style.BorderColor(style.Transparent),
						style.TextColor(p.IconMuted),
						style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
						p.TransitionAttr,
					)
				}),
			)
			b.Children(func() {
				ui.Icon(iconFn).Style(style.FontSize(14))
				if badgeDotFn != nil {
					ui.Show(badgeDotFn, func() {
						ui.Box().Style(
							style.Position(style.Absolute), style.Top(3.5), style.Right(3.5),
							style.Width(5), style.Height(5), style.Radius(2.5),
							style.Background(func() style.Color {
								p := s.pal()
								chrome := resolveAtelierChrome(p)
								if p.Spring && !p.Dark {
									return p.Primary
								}
								if p.Dark {
									return p.Accent
								}
								return chrome.BrandChipFg
							}),
						)
					})
				}
			}).OnClick(onClick)
			ui.Show(func() bool { return !b.Focused() }, func() {
				overlay.Tooltip(b, tip, overlay.TooltipProps{Hotkey: hk})
			})
			return b
		}

		// ── Zone A: Translucent Frosted Glass Top Action Capsule (zero harsh black) ──
		const navWellRad float32 = 10
		navWell := ui.Column().Key("atelier-rail-nav-well").Style(
			style.Width(36), style.Padding(4, 0), style.Gap(3), style.Radius(navWellRad),
			style.Align(style.Center), style.NoShrink(true),
		)
		ui.Effect(func() {
			_ = s.pal()
			navWell.Repaint()
		})
		navWell.Draw(func(pt *ui.Painter, r ui.Rect) {
			paintAtelierRailGlassWell(pt, r, s.palPeek(), navWellRad, false)
		})
		navWell.Children(func() {
			// Primary "+" New Session button — harmonious theme glass CTA (no solid black in any theme).
			newDisabledFn := func() bool { return !rx.connected.Get() }
			fabHov := ui.NewSignal(false)
			fab := ui.ButtonBase().Key("new-session").Label(s.trSig("New session")).Disabled(newDisabledFn).Style(
				style.Width(28), style.Height(28), style.Radius(radiusControl),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					if newDisabledFn() {
						return style.Of(style.Opacity(0.46), style.Cursor(style.CursorNotAllowed), p.TransitionAttr)
					}
					return style.Of(style.Cursor(style.CursorPointer), p.TransitionAttr)
				}),
			)
			fab.OnHover(func(in bool) { fabHov.Set(in) })
			ui.Effect(func() {
				_ = s.pal()
				_ = fabHov.Get()
				fab.Repaint()
			})
			fab.Draw(func(pt *ui.Painter, r ui.Rect) {
				p := s.palPeek()
				hov := fabHov.Peek()
				if p.Mono && !p.Dark {
					// Crisp frosted pearl-glass CTA in Graphite Light (no solid black block).
					fill := style.RGBA(255, 255, 255, 0.86)
					bd := style.RGBA(22, 26, 34, 0.16)
					if hov {
						fill = style.RGBA(255, 255, 255, 0.96)
						bd = style.RGBA(22, 26, 34, 0.24)
					}
					pt.Shadow(r, radiusControl, 0, 2, 8, 0, style.RGBA(18, 24, 34, 0.08))
					pt.Fill(r, fill, radiusControl)
					pt.Border(r, bd, 1, radiusControl)
					return
				}
				drawAtelierPrimaryCTA(pt, r, p, radiusControl, hov)
			})
			fab.Children(func() {
				ui.Icon(kubai.Plus()).Style(
					style.FontSize(14.5),
					style.TextColor(func() style.Color {
						p := s.pal()
						if (p.Mono && !p.Dark) || p.Dark {
							return p.Text
						}
						return style.Hex("#FFFFFF")
					}),
				)
			}).OnClick(s.atelierOpenNewSession)
			fabTipFn := func() string {
				_ = rx.language.Get()
				if rx.cliMode.Get() {
					if s.isZH() {
						return "新建终端"
					}
					return "New Terminal"
				}
				return s.tr("New session")
			}
			overlay.Tooltip(fab, fabTipFn, overlay.TooltipProps{Hotkey: "mod+n"})

			ui.Box().Style(
				style.Width(18), style.Height(1), style.Margin(1, 0),
				style.Background(s.palColor(sidebarSectionDividerColor)),
				style.NoShrink(true),
			)

			var railSessBtn ui.Element
			railSessBtn = railBtn(
				"rail-sessions",
				s.trSig("Show sidebar"),
				"mod+b",
				kubai.MessageSquare,
				28,
				func() bool {
					return rx.workbenchMode.Get() == "" && ((!canDockExpandedFn() && rx.narrowSidebarDrawerOpen.Get()) || canDockExpandedFn())
				},
				nil,
				nil,
				func() {
					s.setRailProjectFlyoutID("")
					if rx.workbenchMode.Peek() != "" {
						s.setWorkbenchMode(workbenchSessions)
						return
					}
					if ui.Untrack(canDockExpandedFn) {
						s.setSidebarHidden(false)
					} else {
						s.markNarrowSidebarTriggered(railSessBtn.FocusVisible())
						s.setNarrowSidebarDrawerOpen(!rx.narrowSidebarDrawerOpen.Peek())
					}
				},
			)
			if sbRestoreSeq != nil {
				ui.Watch(sbRestoreSeq.Get, func(v, _ uint64) {
					if v > 0 {
						s.consumeNarrowSidebarRestoreTrigger(railSessBtn)
					}
				})
			}

			railBtn(
				"rail-board",
				func() string { return "Task Board" },
				"",
				kubai.Layers,
				28,
				func() bool { return rx.workbenchMode.Get() == workbenchBoard },
				nil,
				nil,
				func() {
					s.setRailProjectFlyoutID("")
					s.setWorkbenchMode(workbenchBoard)
				},
			)
			railBtn(
				"rail-cli",
				func() string { return "Agent CLI" },
				"",
				kubai.Terminal,
				28,
				func() bool { return rx.workbenchMode.Get() == workbenchCLI },
				nil,
				func() bool {
					_ = rx.workbenchRev.Get()
					return len(s.workbench.ternStatus.Tabs) > 0
				},
				func() {
					s.setRailProjectFlyoutID("")
					s.setWorkbenchMode(workbenchCLI)
				},
			)
			railBtn(
				"rail-dag",
				func() string { return "DAG Workflow" },
				"",
				kubai.GitFork,
				28,
				func() bool { return rx.workbenchMode.Get() == workbenchDAG },
				nil,
				nil,
				func() {
					s.setRailProjectFlyoutID("")
					s.setWorkbenchMode(workbenchDAG)
				},
			)
			railBtn(
				"rail-workspace",
				s.trSig("Workspace"),
				"mod+\\",
				kubai.Folder,
				28,
				func() bool {
					_, wsFound := s.workspaceTargetReactive()
					return rx.showWorkspace.Get() && wsFound
				},
				func() bool {
					_, wsFound := s.workspaceTargetReactive()
					return !wsFound
				},
				hasChangeFilesFn,
				func() { s.toggleWorkspacePanel() },
			)
			railBtn(
				"rail-subagents",
				s.trSig("Subagents"),
				"",
				kubai.Sparkles,
				28,
				func() bool {
					_, found := s.currentReactive()
					return rx.subagentPanelOpen.Get() && found
				},
				func() bool {
					_, found := s.currentReactive()
					return !found || rx.composingNew.Get() || subagentCountFn() == 0
				},
				func() bool { return subagentCountFn() > 0 },
				func() { s.setSubagentPanelOpen(!rx.subagentPanelOpen.Peek()) },
			)
		})

		ui.Box().Style(style.Height(6), style.NoShrink(true))
		sidebarEtchedDivider(s.pal, "atelier-rail-top-divider")

		// ── Zone B: Scrollable Projects & Direct 1-Click Session Switcher ──
		s.atelierRailProjectsSection()

		sidebarEtchedDivider(s.pal, "atelier-rail-bot-divider")
		ui.Box().Style(style.Height(5), style.NoShrink(true))

		// ── Zone C: Bottom Utility Icons — unified frosted glass (zero black settings box) ──
		ui.Column().Key("atelier-rail-footer").Style(
			style.Width(style.Fill), style.Gap(3), style.Align(style.Center), style.NoShrink(true),
		).Children(func() {
			var railSearchBtn ui.Element
			var railSearchFocus *modalTriggerFocus
			railSearchBtn = railBtn(
				"rail-search",
				s.trSig("Command palette"),
				"mod+k",
				kubai.Search,
				30,
				rx.paletteOpen.Get,
				nil,
				nil,
				func() {
					s.setRailProjectFlyoutID("")
					railSearchFocus.Arm(railSearchBtn.FocusVisible())
					s.openPalette()
				},
			)
			railSearchFocus = syncModalTriggerFocus(
				railSearchBtn,
				rx.paletteOpen.Get,
				func() bool { return rx.settings.Get() || rx.pickerOpen.Get() || rx.composingNew.Get() },
			)

			var railThemeBtn ui.Element
			railThemeBtn = railBtn(
				"toggle-appearance",
				func() string {
					_ = rx.language.Get()
					if s.pal().Dark {
						return s.tr("Switch to light mode")
					}
					return s.tr("Switch to dark mode")
				},
				"",
				func() *ui.SVG {
					if s.pal().Dark {
						return kubai.Sun()
					}
					return kubai.Moon()
				},
				30,
				nil,
				nil,
				nil,
				func() {
					s.toggleAppearanceFrom(s.palPeek(), railThemeBtn.Bounds())
				},
			).KeepFocus()

			var railSettingsBtn ui.Element
			var railSettingsFocus *modalTriggerFocus
			railSettingsBtn = railBtn(
				"settings-button",
				s.trSig("Settings"),
				"mod+,",
				kubai.Settings,
				30,
				rx.settings.Get,
				nil,
				nil,
				func() {
					s.setRailProjectFlyoutID("")
					railSettingsFocus.Arm(railSettingsBtn.FocusVisible())
					s.openSettings(-1, "")
				},
			)
			railSettingsFocus = syncModalTriggerFocus(
				railSettingsBtn,
				rx.settings.Get,
				func() bool { return rx.paletteOpen.Get() || rx.pickerOpen.Get() || rx.needsConfirm.Get() },
			)
		})
	})
}

type railSpinSt struct {
	angle    float64
	lastTick time.Time
}

type railProjEntry struct {
	projKey   string
	project   domain.Project
	threads   []domain.Thread
	liveCount int
}

// atelierRailProjectsSection fills the middle scrollable zone of the 48px collapsed rail with:
//   - Every visible project rendered as a color-coded monogram/icon badge (stable sidebar order),
//     with the currently selected project highlighted via elevated glass + left accent pill;
//   - Idle sessions stay cleanly out of the narrow rail; ONLY actively working sessions
//     (running / dispatching / awaiting approval) appear inline beneath their project badge for
//     live status visibility and 1-click jump;
//   - Clicking any project badge opens a right-anchored Liquid Glass session flyout listing all
//     sessions in that project for instant switching or starting a new session.
func (s *desktop) atelierRailProjectsSection() {
	c := ui.Current()
	rx := s.rxInit()

	entriesMemo := ui.NewMemoFunc(func() []railProjEntry {
		_ = rx.projects.Get()
		_ = rx.threads.Get()
		_ = rx.runsRev.Get()
		_ = rx.approvals.Get()
		_ = rx.filterProject.Get()
		_ = rx.filterActiveOnly.Get()
		_ = rx.snapshotRev.Get()
		_ = rx.prefsRev.Get()

		projects := s.sortedVisibleProjects()
		var activeThreads []domain.Thread
		if len(s.snapshot.Projects) > 0 {
			activeThreads, _ = s.splitInboxThreads("")
		}
		_, projGroups := s.groupSidebarThreadsByProject(activeThreads)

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
		return entries
	}, nil)

	entryKeysMemo := ui.NewMemoFunc(func() []string {
		entries := entriesMemo.Get()
		keys := make([]string, len(entries))
		for i, ent := range entries {
			keys[i] = ent.projKey
		}
		return keys
	}, slices.Equal)

	activeProjIDMemo := ui.NewMemo(func() string {
		t, found := s.currentReactive()
		if found && strings.TrimSpace(t.ProjectID) != "" {
			return strings.TrimSpace(t.ProjectID)
		}
		return strings.TrimSpace(rx.project.Get())
	})
	selectedIDMemo := ui.NewMemo(func() string {
		if rx.composingNew.Get() || rx.workbenchMode.Get() != workbenchSessions {
			return ""
		}
		return rx.selected.Get()
	})

	liveDotColor := func() style.Color {
		p := s.pal()
		if p.Mono {
			return p.Text.Alpha(0.75)
		}
		if p.Nebula {
			return p.Primary
		}
		return p.RunAccent
	}
	accentBarColor := func() style.Color {
		p := s.pal()
		if p.Mono {
			return p.Text.Alpha(0.65)
		}
		return resolveAtelierChrome(p).RibbonGrad[0]
	}

	renderSessionIcon := func(keyPrefix string, th domain.Thread, sz float32) {
		type sessIconState struct {
			working   bool
			waiting   bool
			hasStatus bool
			state     domain.State
		}
		iconStateMemo := ui.NewMemo(func() sessIconState {
			_ = rx.approvals.Get()
			state := s.threadStateReactive(th.ID)
			phase := s.threadOrbPhase(th, state)
			running := state == domain.Running || state == domain.Dispatching
			live := s.threadIsLive(th)
			waiting := phase == phaseApproval || phase == phaseConfirm || s.threadHasPendingApproval(th.ID)
			working := live && running && !waiting
			hasStatus := state == domain.Failed || state == domain.Interrupted || state == domain.Queued
			return sessIconState{
				working:   working,
				waiting:   live && waiting,
				hasStatus: hasStatus,
				state:     state,
			}
		})

		slot := ui.Box().Key(keyPrefix+"-ic-"+th.ID).Style(
			style.Width(sz), style.Height(sz),
			style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		)
		slot.Children(func() {
			ui.Show(func() bool { return iconStateMemo.Get().working }, func() {
				spinBox := ui.Box().Style(style.Width(sz), style.Height(sz), style.NoShrink(true))
				spinSt := &railSpinSt{}
				ui.Effect(func() {
					_ = s.pal()
					_ = s.reduceMotion()
					spinBox.Repaint()
				})
				spinBox.Draw(func(pt *ui.Painter, r ui.Rect) {
					nowPt := pt.Now()
					if !s.reduceMotionPeek() {
						if !spinSt.lastTick.IsZero() {
							dt := nowPt.Sub(spinSt.lastTick).Seconds()
							if dt > 0 && dt < 0.25 {
								spinSt.angle = math.Mod(spinSt.angle+dt*2*math.Pi/1.05, 2*math.Pi)
							}
						}
						spinSt.lastTick = nowPt
						pt.AnimationFrame()
					} else {
						spinSt.lastTick = time.Time{}
					}
					paintSidebarMiniSpinner(pt, r.X+r.W/2, r.Y+r.H/2, sz*0.36, 1.55, float32(spinSt.angle), 1, s.palPeek())
				})
			}, func() {
				ui.Show(func() bool { return iconStateMemo.Get().waiting }, func() {
					ui.Box().Style(
						style.Width(12), style.Height(12), style.Radius(6),
						style.Align(style.Center), style.Justify(style.Center),
						style.Background(s.palColor(func(p palette) style.Color { return p.WaitAccent.Alpha(0.22) })),
					).Children(func() {
						ui.Box().Style(
							style.Width(6), style.Height(6), style.Radius(3),
							style.Background(s.palColor(func(p palette) style.Color { return p.WaitAccent })),
						)
					})
				}, func() {
					if hasBrandLogo(th.Runtime) {
						runtimeLogoTinted(th.Runtime, sz-2, func() style.Color {
							return agentColors(th.Runtime, s.pal().Dark).LogoMono
						})
					} else {
						name := runtimeName(th.Runtime)
						if name == "" {
							name = th.Runtime
						}
						ui.Text(monogramLetters(name)).Style(
							style.FontSize(9.5), style.FontWeight(720),
							style.TextColor(func() style.Color { return agentColors(th.Runtime, s.pal().Dark).Acc }),
							style.SingleLine(true),
						)
					}
					ui.Show(func() bool { return iconStateMemo.Get().hasStatus }, func() {
						ui.Box().Style(
							style.Position(style.Absolute), style.Right(-1), style.Bottom(-1),
							style.Width(5.5), style.Height(5.5), style.Radius(2.75),
							style.Background(func() style.Color {
								p := s.pal()
								switch iconStateMemo.Get().state {
								case domain.Failed:
									return p.Danger
								case domain.Queued:
									return p.Accent
								default:
									return p.Warning
								}
							}),
							style.BorderWidth(1),
							style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).SidebarBg }),
						)
					})
				})
			})
		})
	}

	renderProjectFlyout := func(anchor ui.Element, projKey string, entMemo *ui.Memo[railProjEntry]) {
		popOpen := ui.NewSignal(rx.railProjectFlyoutID.Peek() == projKey)
		ui.Watch(func() bool { return rx.railProjectFlyoutID.Get() == projKey }, func(want, _ bool) {
			if popOpen.Peek() != want {
				popOpen.Set(want)
			}
		})
		ui.Watch(popOpen.Get, func(isOpen, prev bool) {
			if !isOpen && prev && rx.railProjectFlyoutID.Peek() == projKey {
				s.setRailProjectFlyoutID("")
			}
		})

		ui.PopoverBase(anchor, popOpen, func(panel ui.Element) {
			panel.Key("rail-proj-pop-"+projKey).Style(
				style.Width(292), style.Radius(14), style.BorderWidth(1), style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					instant := s.themeWaveActive() || p.InstantTransition
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: liquidGlassShadow(p)}),
						style.TextColor(p.Text),
						panelCornerOpenTransition(motion.Left, s.reduceMotion(), instant),
					)
				}),
			).MaterialFunc(func() ui.Material {
				return liquidDropdownMaterial(s.pal(), false)
			})

			projTitleFn := func() string {
				_ = rx.language.Get()
				title := strings.TrimSpace(entMemo.Get().project.Name)
				if title == "" {
					return s.tr("Local folder")
				}
				return title
			}
			projMetaFn := func() string {
				_ = rx.language.Get()
				ent := entMemo.Get()
				title := strings.TrimSpace(ent.project.Name)
				if title == "" {
					title = s.tr("Local folder")
				}
				branch := strings.TrimSpace(ent.project.Branch)
				meta := fmt.Sprintf(s.tr("%d sessions"), len(ent.threads))
				if branch != "" && branch != title {
					meta = branch + " · " + meta
				}
				return meta
			}

			panel.Children(func() {
				ui.Column().Style(style.Width(style.Fill)).Children(func() {
					// Flyout header: [Badge] ProjectName [branch]  [+]
					ui.Row().Style(
						style.Width(style.Fill), style.Height(42), style.Padding(0, 8, 0, 12), style.Gap(8),
						style.Align(style.Center),
						style.BorderColor(s.palColor(sidebarSectionDividerColor)),
						style.BorderWidth(0, 0, 1, 0),
					).Children(func() {
						ui.DynamicOn(func() string {
							return projectBadgeKey(entMemo.Get().project)
						}, func(_ string) {
							projectBadge(entMemo.Peek().project, func() bool { return s.pal().Dark }, 20)
						})
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(0)).Children(func() {
							ui.Text(projTitleFn).Style(
								style.FontSize(13), style.FontWeight(620),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
							)
							ui.Text(projMetaFn).Style(
								style.FontSize(10.5), style.FontFeatures("tnum"),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
							)
						})
						ui.Show(func() bool { return entMemo.Get().project.ID != "" }, func() {
							projID := entMemo.Peek().project.ID
							newBtn := ui.ButtonBase().Key("rail-fly-new-"+projID).
								Label(s.trSig("New session in project")).
								Disabled(func() bool { return !rx.connected.Get() }).
								Style(
									style.Width(26), style.Height(26), style.Radius(7),
									style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										if !rx.connected.Get() {
											return style.Of(
												style.Opacity(0.45),
												style.Cursor(style.CursorNotAllowed),
												style.TextColor(p.IconMuted),
												p.TransitionAttr,
											)
										}
										return style.Of(
											style.Cursor(style.CursorPointer),
											style.Background(style.Transparent),
											style.TextColor(p.IconMuted),
											style.Hover(style.Background(settingsGlassHoverBg(p)), style.TextColor(p.Text)),
											p.TransitionAttr,
										)
									}),
								)
							newBtn.Children(func() {
								ui.Icon(kubai.SquarePen()).Style(style.FontSize(13.5))
							}).OnClick(func() {
								s.setRailProjectFlyoutID("")
								s.openNewFor(entMemo.Peek().project.ID)
							})
							overlay.Tooltip(newBtn, s.trSig("New session in project"), overlay.TooltipProps{})
						})
					})

					// Session list inside flyout
					ui.Show(func() bool { return len(entMemo.Get().threads) == 0 }, func() {
						ui.Column().Style(
							style.Width(style.Fill), style.Padding(18, 14), style.Gap(8), style.Align(style.Center),
						).Children(func() {
							ui.Text(s.trSig("No sessions yet")).Style(
								style.FontSize(12),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
							ui.Show(func() bool { return entMemo.Get().project.ID != "" }, func() {
								pid := entMemo.Peek().project.ID
								nebulaSecondaryButton(
									s.pal,
									"rail-fly-empty-new-"+pid,
									s.trSig("New session"),
									kubai.Plus(),
									28,
									func() bool { return !rx.connected.Get() },
									func() {
										s.setRailProjectFlyoutID("")
										s.openNewFor(entMemo.Peek().project.ID)
									},
								)
							})
						})
					}, func() {
						const flyoutDefaultLimit = 5
						hasOverflowFn := func() bool { return len(entMemo.Get().threads) > flyoutDefaultLimit }
						expandedAllFn := func() bool { return s.isSidebarProjExpandedAll(projKey) }
						shownMemo := ui.NewMemoFunc(func() []domain.Thread {
							ths := entMemo.Get().threads
							if len(ths) > flyoutDefaultLimit && !expandedAllFn() {
								return ths[:flyoutDefaultLimit]
							}
							return ths
						}, nil)

						ui.ScrollView().Key("rail-fly-scroll-"+projKey).Style(
							style.Width(style.Fill), style.MaxHeight(340),
						).Children(func() {
							ui.Column().Style(style.Width(style.Fill), style.Padding(6, 6), style.Gap(2)).Children(func() {
								ui.For(shownMemo, func(th domain.Thread) string { return th.ID }, func(th domain.Thread) {
									selFn := func() bool { return selectedIDMemo.Get() == th.ID }
									rowStatusMemo := ui.NewMemo(func() struct {
										state   domain.State
										live    bool
										waiting bool
										phase   orbPhase
									} {
										_ = rx.approvals.Get()
										st := s.threadStateReactive(th.ID)
										lv := s.threadIsLive(th)
										ph := s.threadOrbPhase(th, st)
										wt := ph == phaseApproval || ph == phaseConfirm || s.threadHasPendingApproval(th.ID)
										return struct {
											state   domain.State
											live    bool
											waiting bool
											phase   orbPhase
										}{state: st, live: lv, waiting: wt, phase: ph}
									})

									row := ui.ButtonBase().Key("rail-fly-sess-"+th.ID).Label(th.Title).Style(
										style.Width(style.Fill), style.Height(34), style.Padding(0, 10, 0, 9),
										style.Gap(8), style.Radius(radiusControl),
										style.Align(style.Center), style.Justify(style.Start),
										style.Cursor(style.CursorPointer),
										style.Dynamic(func() style.Attr {
											p := s.pal()
											if selFn() {
												return style.Of(style.Background(p.SidebarRowSelected), p.TransitionAttr)
											}
											return style.Of(
												style.Background(style.Transparent),
												style.Hover(style.Background(settingsGlassHoverBg(p))),
												p.TransitionAttr,
											)
										}),
									)
									row.Children(func() {
										renderSessionIcon("rail-fly", th, 16)
										ui.Text(th.Title).Style(
											style.FontSize(12.5),
											style.FontWeight(func() style.Weight {
												if selFn() {
													return 600
												}
												if rowStatusMemo.Get().live {
													return 560
												}
												return 500
											}),
											style.TextColor(func() style.Color {
												p := s.pal()
												if selFn() || rowStatusMemo.Get().live {
													return p.Text
												}
												return p.Text.Alpha(0.92)
											}),
											style.SingleLine(true), style.Ellipsis("…"),
											style.Grow(1), style.MinWidth(0),
										)

										ui.Show(func() bool {
											rs := rowStatusMemo.Get()
											return rs.live && rs.waiting
										}, func() {
											ui.Text(func() string {
												_ = rx.language.Get()
												lbl, _ := s.nebulaSessionStatus(s.pal(), th, rowStatusMemo.Get().state)
												return lbl
											}).Style(
												style.FontSize(10.5), style.FontWeight(580),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.WaitAccent })),
												style.SingleLine(true), style.NoShrink(true),
											)
										}, func() {
											ui.Show(func() bool { return rowStatusMemo.Get().live }, func() {
												ui.Text(func() string {
													_ = rx.language.Get()
													rs := rowStatusMemo.Get()
													return s.sidebarLiveActivityText(th, rs.phase, c.Now(), s.threadActivityTime(th.ID))
												}).Style(
													style.FontSize(10.5), style.FontWeight(540), style.FontFeatures("tnum"),
													style.TextColor(liveDotColor), style.SingleLine(true), style.NoShrink(true),
												)
											}, func() {
												tsFn := func() string {
													_ = rx.language.Get()
													_ = rx.runsRev.Get()
													return s.sidebarRowTime(c.Now(), s.threadActivityTime(th.ID))
												}
												ui.Show(func() bool { return tsFn() != "" }, func() {
													ui.Text(tsFn).Style(
														style.FontSize(10.5), style.FontFeatures("tnum"),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.76) })),
														style.SingleLine(true), style.NoShrink(true),
													)
												})
											})
										})

										ui.Show(selFn, func() {
											ui.Icon(kubai.Check()).Style(
												style.FontSize(13),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Primary })),
												style.NoShrink(true),
											)
										})
									}).OnClick(func() {
										s.setRailProjectFlyoutID("")
										s.selectThread(th)
										s.setNarrowPage(1)
									})
								})

								ui.Show(hasOverflowFn, func() {
									moreLblFn := func() string {
										_ = rx.language.Get()
										if expandedAllFn() {
											return s.tr("Show less")
										}
										return fmt.Sprintf(s.tr("Show %d more"), len(entMemo.Get().threads)-flyoutDefaultLimit)
									}
									moreBtn := ui.ButtonBase().Key("rail-fly-more-"+projKey).Label(moreLblFn).Style(
										style.Width(style.Fill), style.Height(28), style.Padding(0, 10),
										style.Gap(6), style.Radius(radiusControl),
										style.Align(style.Center), style.Justify(style.Start),
										style.Cursor(style.CursorPointer),
										style.Dynamic(func() style.Attr {
											p := s.pal()
											return style.Of(
												style.Background(style.Transparent),
												style.TextColor(p.TextSubtle),
												style.Hover(style.Background(settingsGlassHoverBg(p)), style.TextColor(p.Text)),
												p.TransitionAttr,
											)
										}),
									)
									moreBtn.Children(func() {
										ui.Icon(func() *ui.SVG {
											if expandedAllFn() {
												return kubai.ChevronUp()
											}
											return kubai.ChevronDown()
										}).Style(style.FontSize(12.5), style.NoShrink(true))
										ui.Text(moreLblFn).Style(
											style.FontSize(11.5), style.FontWeight(520), style.FontFeatures("tnum"),
											style.SingleLine(true),
										)
									}).OnClick(func() {
										s.toggleSidebarProjExpandedAll(projKey)
									})
								})
							})
						})
					})
				})
			})
		}, ui.Placement{Side: ui.SideRight, Align: style.Start, Offset: 14})
	}

	ui.ScrollView().Key("atelier-rail-proj-scroll").Style(
		style.Grow(1), style.Width(style.Fill), style.MinHeight(0),
	).Children(func() {
		ui.Column().Key("atelier-rail-proj-list").Style(
			style.Width(style.Fill), style.Padding(7, 0, 7, 0), style.Gap(6), style.Align(style.Center),
		).Children(func() {
			ui.For(entryKeysMemo, func(k string) string { return k }, func(projKey string) {
				entMemo := ui.NewMemoFunc(func() railProjEntry {
					for _, ent := range entriesMemo.Get() {
						if ent.projKey == projKey {
							return ent
						}
					}
					return railProjEntry{projKey: projKey}
				}, nil)

				projTitleFn := func() string {
					_ = rx.language.Get()
					title := strings.TrimSpace(entMemo.Get().project.Name)
					if title == "" {
						return s.tr("Local folder")
					}
					return title
				}
				projTipFn := func() string {
					_ = rx.language.Get()
					ent := entMemo.Get()
					title := strings.TrimSpace(ent.project.Name)
					if title == "" {
						title = s.tr("Local folder")
					}
					branch := strings.TrimSpace(ent.project.Branch)
					if branch != "" && branch != title {
						return fmt.Sprintf("%s (%s) · "+s.tr("%d sessions"), title, branch, len(ent.threads))
					}
					return fmt.Sprintf("%s · "+s.tr("%d sessions"), title, len(ent.threads))
				}
				isActiveProjFn := func() bool {
					pid := entMemo.Get().project.ID
					return pid != "" && pid == activeProjIDMemo.Get()
				}
				flyOpenFn := func() bool { return rx.railProjectFlyoutID.Get() == projKey }

				// Only actively working sessions (running / dispatching / awaiting approval)
				// are surfaced inline under their project badge; idle sessions stay in the flyout.
				liveSessionsMemo := ui.NewMemoFunc(func() []domain.Thread {
					_ = rx.runsRev.Get()
					_ = rx.approvals.Get()
					var live []domain.Thread
					for _, th := range entMemo.Get().threads {
						if s.threadIsLive(th) {
							live = append(live, th)
						}
					}
					return live
				}, nil)

				toggleFlyout := func() {
					if rx.railProjectFlyoutID.Peek() == projKey {
						s.setRailProjectFlyoutID("")
					} else {
						s.setRailProjectFlyoutID(projKey)
					}
				}

				ui.Show(func() bool { return len(liveSessionsMemo.Get()) > 0 }, func() {
					const grpRad float32 = 10.5
					grpBox := ui.Column().Key("rail-proj-grp-"+projKey).Style(
						style.Width(38), style.Padding(4, 0, 4, 0), style.Gap(3), style.Radius(grpRad),
						style.Align(style.Center), style.NoShrink(true),
					)
					ui.Effect(func() {
						_ = s.pal()
						_ = isActiveProjFn()
						grpBox.Repaint()
					})
					grpBox.Draw(func(pt *ui.Painter, r ui.Rect) {
						paintAtelierRailGlassWell(pt, r, s.palPeek(), grpRad, ui.Untrack(isActiveProjFn))
					})
					grpBox.Children(func() {
						projBtn := ui.ButtonBase().Key("rail-proj-"+projKey).Label(projTitleFn).Style(
							style.Width(30), style.Height(30), style.Radius(radiusControl),
							style.Align(style.Center), style.Justify(style.Center),
							style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								chrome := resolveAtelierChrome(p)
								if flyOpenFn() || isActiveProjFn() {
									attrs := []style.Attr{
										style.Background(chrome.RailActiveBg),
										style.BorderColor(chrome.RailActiveBd),
										p.TransitionAttr,
									}
									if !p.Dark {
										attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 4, Spread: 0, Color: p.Shadow.Alpha(0.22)}))
									}
									return style.Of(attrs...)
								}
								return style.Of(
									style.Background(style.Transparent),
									style.BorderColor(style.Transparent),
									style.Hover(style.Background(p.SidebarRowHover)),
									p.TransitionAttr,
								)
							}),
						)
						projBtn.Children(func() {
							ui.Show(isActiveProjFn, func() {
								ui.Box().Style(
									style.Position(style.Absolute), style.Left(-4), style.Top(8),
									style.Width(2.5), style.Height(14), style.Radius(1.25),
									style.Background(accentBarColor),
								)
							})
							ui.DynamicOn(func() string {
								return projectBadgeKey(entMemo.Get().project)
							}, func(_ string) {
								projectBadge(entMemo.Peek().project, func() bool { return s.pal().Dark }, 22)
							})
						}).OnClick(toggleFlyout)

						ui.Show(func() bool { return !flyOpenFn() }, func() {
							overlay.Tooltip(projBtn, projTipFn, overlay.TooltipProps{})
						})
						renderProjectFlyout(projBtn, projKey, entMemo)

						ui.Box().Style(
							style.Width(16), style.Height(1), style.Margin(1, 0),
							style.Background(s.palColor(sidebarSectionDividerColor)), style.NoShrink(true),
						)
						ui.For(liveSessionsMemo, func(th domain.Thread) string { return th.ID }, func(th domain.Thread) {
							selFn := func() bool { return selectedIDMemo.Get() == th.ID }
							sBtn := ui.ButtonBase().Key("rail-sess-"+th.ID).Label(th.Title).Style(
								style.Width(28), style.Height(28), style.Radius(7.5),
								style.Align(style.Center), style.Justify(style.Center),
								style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									chrome := resolveAtelierChrome(p)
									if selFn() {
										attrs := []style.Attr{
											style.Background(chrome.RailActiveBg),
											style.BorderColor(chrome.RailActiveBd),
											p.TransitionAttr,
										}
										if !p.Dark {
											attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 4, Spread: 0, Color: p.Shadow.Alpha(0.24)}))
										}
										return style.Of(attrs...)
									}
									return style.Of(
										style.Background(style.Transparent),
										style.BorderColor(style.Transparent),
										style.Hover(style.Background(p.SidebarRowHover)),
										p.TransitionAttr,
									)
								}),
							)
							sBtn.Children(func() {
								ui.Show(selFn, func() {
									ui.Box().Style(
										style.Position(style.Absolute), style.Left(-4.5), style.Top(8),
										style.Width(2.5), style.Height(12), style.Radius(1.25),
										style.Background(accentBarColor),
									)
								})
								renderSessionIcon("rail-chip", th, 16)
							}).OnClick(func() {
								s.setRailProjectFlyoutID("")
								s.selectThread(th)
								s.setNarrowPage(1)
							})

							overlay.Tooltip(sBtn, func() string {
								_ = rx.language.Get()
								st := s.threadStateReactive(th.ID)
								if lbl, _ := s.nebulaSessionStatus(s.pal(), th, st); lbl != "" {
									return th.Title + " · " + lbl
								}
								return th.Title
							}, overlay.TooltipProps{})
						})
					})
				}, func() {
					// Project badge without live sessions: clean 34×34 trigger; selected project gets elevated glass + left accent pill
					projBtn := ui.ButtonBase().Key("rail-proj-"+projKey).Label(projTitleFn).Style(
						style.Width(34), style.Height(34), style.Radius(9.5),
						style.Align(style.Center), style.Justify(style.Center),
						style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							chrome := resolveAtelierChrome(p)
							if flyOpenFn() || isActiveProjFn() {
								attrs := []style.Attr{
									style.Background(chrome.RailActiveBg),
									style.BorderColor(chrome.RailActiveBd),
									p.TransitionAttr,
								}
								if !p.Dark {
									attrs = append(attrs, style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 5, Spread: 0, Color: p.Shadow.Alpha(0.24)}))
								}
								return style.Of(attrs...)
							}
							return style.Of(
								style.Background(style.Transparent),
								style.BorderColor(style.Transparent),
								style.Hover(style.Background(p.SidebarRowHover)),
								p.TransitionAttr,
							)
						}),
					)
					projBtn.Children(func() {
						ui.Show(isActiveProjFn, func() {
							ui.Box().Style(
								style.Position(style.Absolute), style.Left(-4.5), style.Top(10),
								style.Width(2.5), style.Height(14), style.Radius(1.25),
								style.Background(accentBarColor),
							)
						})
						ui.DynamicOn(func() string {
							return projectBadgeKey(entMemo.Get().project)
						}, func(_ string) {
							projectBadge(entMemo.Peek().project, func() bool { return s.pal().Dark }, 24)
						})
					}).OnClick(toggleFlyout)

					ui.Show(func() bool { return !flyOpenFn() }, func() {
						overlay.Tooltip(projBtn, projTipFn, overlay.TooltipProps{})
					})
					renderProjectFlyout(projBtn, projKey, entMemo)
				})
			})

			// Quiet Add Project icon at end of project stack
			ui.Show(rx.connected.Get, func() {
				var addBtn ui.Element
				var addFocus *modalTriggerFocus
				addBtn = ui.ButtonBase().Key("rail-add-project").Label(s.trSig("Add project")).Style(
					style.Width(28), style.Height(28), style.Radius(radiusControl),
					style.Align(style.Center), style.Justify(style.Center),
					style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						return style.Of(
							style.Background(style.Transparent),
							style.TextColor(p.IconMuted.Alpha(0.78)),
							style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
							p.TransitionAttr,
						)
					}),
				)
				addBtn.Children(func() {
					ui.Icon(kubai.FolderPlus()).Style(style.FontSize(13.5))
				}).OnClick(func() {
					s.setRailProjectFlyoutID("")
					addFocus.Arm(addBtn.FocusVisible())
					s.pickProject()
				})
				addFocus = syncModalTriggerFocus(
					addBtn,
					rx.pickerOpen.Get,
					func() bool { return rx.settings.Get() || rx.paletteOpen.Get() },
				)
				overlay.Tooltip(addBtn, s.trSig("Add project"), overlay.TooltipProps{})
			})
		})
	})
}

// sidebarSectionDividerColor returns a crisp, theme-calibrated structural hairline color
// separating fixed sidebar zones (top nav, scrollable sessions, settled drawer, utility footer).
func sidebarSectionDividerColor(p palette) style.Color {
	if p.Dark {
		return style.RGBA(255, 255, 255, 0.15)
	}
	switch {
	case p.Mono:
		return style.RGBA(22, 26, 34, 0.15)
	case p.Spring:
		return style.RGBA(42, 46, 54, 0.16)
	case p.Nebula:
		return style.RGBA(34, 26, 82, 0.15)
	default:
		return p.Border
	}
}

// sidebarEtchedDivider paints a full-width Liquid Glass etched seam (1px crisp hairline
// paired with a 1px specular bevel lip) so scrollable content cleanly tucks underneath.
func sidebarEtchedDivider(pal func() palette, key string) {
	el := ui.Box().Key(key).Style(style.Width(style.Fill), style.Height(2), style.NoShrink(true))
	ui.Effect(func() {
		_ = pal()
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := ui.Untrack(pal)
		lineCol := sidebarSectionDividerColor(p)
		bevelCol := style.RGBA(255, 255, 255, 0.68)
		if p.Dark {
			bevelCol = style.RGBA(0, 0, 0, 0.28)
		}
		pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: 1}, lineCol, 0)
		pt.Fill(ui.Rect{X: r.X, Y: r.Y + 1, W: r.W, H: 1}, bevelCol, 0)
	})
}

type atelierSidebarGroupEntry struct {
	projKey      string
	project      domain.Project
	liveCount    int
	threads      []domain.Thread
	shownThreads []domain.Thread
	collapsed    bool
	hasOverflow  bool
	expandedAll  bool
	topMargin    float32
}

type atelierSidebarData struct {
	projects       []domain.Project
	activeThreads  []domain.Thread
	liveThreads    []domain.Thread
	groups         []atelierSidebarGroupEntry
	visibleThreads []domain.Thread
	hiddenIDs      []string
	seq            uint64
}

// atelierExpandedSidebar renders the single-column expanded sidebar inside the morphing
// floating card with 1:1 control parity with the 48px minimal icon rail.
func (s *desktop) atelierExpandedSidebar(canDockExpandedFn func() bool) {
	rx := s.rxInit()

	hasChangeFilesFn := func() bool {
		t, found := s.currentReactive()
		files, _, _ := s.atelierChangeStatsReactive(t, found)
		return files > 0
	}
	subagentCountFn := func() int {
		t, found := s.currentReactive()
		if !found {
			return 0
		}
		_ = rx.runsRev.Get()
		_ = s.session(t.ID).rxInit().subagentsRev.Get()
		_, subs := s.threadSubagents(t)
		return len(subs)
	}

	ui.Column().Key("atelier-session-shelf").Style(
		style.Width(style.Fill), style.Height(style.Fill), style.MinHeight(0), style.Gap(0),
	).Children(func() {
		// ── Classic Codex App Top Action Row: flat borderless [✎ 新建会话] + [⇤] ──
		sbTopStack := ui.Column().Key("atelier-sb-top-stack").Style(
			style.Width(style.Fill), style.Padding(10, 10, 2, 10), style.Gap(2), style.NoShrink(true),
		)
		sbTopStack.Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				ui.Show(rx.cliMode.Get, func() {
					s.sidebarNewCLIButton()
				}, func() {
					newDisabledFn := func() bool { return !rx.connected.Get() }
					nbHov := ui.NewSignal(false)
					nb := ui.ButtonBase().Key("new-session").Label(s.trSig("New session")).Disabled(newDisabledFn).Style(
						style.Grow(1), style.MinWidth(0), style.Height(34), style.Padding(0, 10), style.Gap(10),
						style.Radius(8.5), style.Align(style.Center), style.Justify(style.Start),
						style.BorderWidth(1), style.BorderColor(style.Transparent),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if newDisabledFn() {
								return style.Of(
									style.Opacity(0.45),
									style.Cursor(style.CursorNotAllowed),
									style.Background(style.Transparent),
									p.TransitionAttr,
								)
							}
							return style.Of(
								style.Cursor(style.CursorPointer),
								style.Background(style.Transparent),
								style.Hover(style.Background(p.SidebarRowHover)),
								p.TransitionAttr,
							)
						}),
					)
					nb.OnHover(func(in bool) { nbHov.Set(in) })
					nb.Children(func() {
						ui.Icon(kubai.SquarePen()).Style(
							style.FontSize(15.5),
							style.TextColor(func() style.Color {
								p := s.pal()
								if nbHov.Get() && !newDisabledFn() {
									return p.Text
								}
								return p.IconMuted
							}),
							style.NoShrink(true),
						)
						ui.Text(s.trSig("New session")).Style(
							style.FontSize(13.5), style.FontWeight(520),
							style.TextColor(func() style.Color {
								p := s.pal()
								if nbHov.Get() && !newDisabledFn() {
									return p.Text
								}
								return p.Text.Alpha(0.90)
							}),
							style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Grow(1),
						)
						ui.Text(shortcut("N")).Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontSize(10.5), style.FontWeight(500),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.68) })),
							style.SingleLine(true), style.NoShrink(true),
						)
					}).OnClick(s.atelierOpenNewSession)
					overlay.Tooltip(nb, s.trSig("New session"), overlay.TooltipProps{Hotkey: "mod+n"})
				})

				collapseBtn := ui.ButtonBase().Key("collapse-sidebar").Label(s.trSig("Hide sidebar")).Style(
					style.Width(32), style.Height(32), style.Radius(8.5),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.BorderWidth(1), style.BorderColor(style.Transparent),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						return style.Of(
							style.Background(style.Transparent),
							style.TextColor(p.IconMuted),
							style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
							p.TransitionAttr,
						)
					}),
				)
				collapseBtn.Children(func() {
					ui.Icon(kubai.PanelLeftClose()).Style(style.FontSize(15.5))
				}).OnClick(func() {
					if ui.Untrack(canDockExpandedFn) {
						s.setSidebarHidden(true)
					} else {
						s.setNarrowSidebarDrawerOpen(false)
					}
				})
				overlay.Tooltip(collapseBtn, s.trSig("Hide sidebar"), overlay.TooltipProps{Hotkey: "mod+b"})
			})

			// Inline search strip only when a query is active (keeps top clean; Cmd+K / bottom 🔍 opens palette)
			inlineSearchOpenFn := func() bool {
				_ = rx.searchFocusRev.Get()
				return rx.search.Get() != "" || s.searchFocus
			}
			s.animatedDisclosure("atelier-sb-inline-search", inlineSearchOpenFn, s.reduceMotion, func() {
				searchRow := ui.Row().Key("atelier-sb-search-row").Style(
					style.Width(style.Fill), style.Height(32), style.Padding(0, 8, 0, 10),
					style.Gap(6), style.Align(style.Center), style.NoShrink(true),
					style.Dynamic(func() style.Attr {
						return searchBarRevealTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
					}),
				)
				styleGlassField(searchRow, s.pal, nil)
				searchRow.Children(func() {
					ui.Icon(kubai.Search()).Style(
						style.FontSize(13),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.NoShrink(true),
					)
					in := glassTextInput(s.pal, rx.search).
						Placeholder(s.trSig("Search sessions…")).
						OnChange(func() { s.search = rx.search.Peek() })
					in.Key("sidebar-search-input").
						Label(s.trSig("Search sessions")).
						FocusRing(false).
						Style(
							style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.Grow(1), style.MinWidth(0), style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					ui.Watch(rx.searchFocusRev.Get, func(_, _ uint64) {
						if s.searchFocus {
							s.searchFocus = false
							in.Focus()
						}
					})
					clr := ui.ButtonBase().Key("clear-search").Label(s.trSig("Clear search")).Style(
						style.Width(18), style.Height(18), style.Radius(6),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.Background(style.Transparent),
								style.Hover(style.Background(p.SurfaceHover)),
								searchControlSwapTransition(p, s.reduceMotion(), s.themeWaveActive()),
							)
						}),
					)
					clr.Children(func() {
						ui.Icon(kubai.X()).Style(
							style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						)
					}).OnClick(func() { s.setSearch("") })
				})
			})
		})

		s.sidebarModeNav()
		sidebarEtchedDivider(s.pal, "atelier-sb-nav-divider")

		sbModeAnim := s.localRevealAnim(
			"atelier-sb-mode",
			func() string {
				if rx.cliMode.Get() {
					return "sb:cli"
				}
				return "sb:gui"
			},
			func() int {
				if rx.cliMode.Get() {
					return 1
				}
				return 0
			},
			wbSidebarRevealDur,
			s.reduceMotion,
		)
		sbBodyWrap := ui.Column().Key("atelier-sb-mode-body").Style(
			style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.MinWidth(0),
			style.Overflow(style.Clip),
			ui.LivePose(func() style.Transform {
				prog := sbModeAnim.Progress.Get()
				if prog >= 0.999 {
					return style.Transform{}
				}
				dir := sbModeAnim.Dir.Get()
				if dir == 0 {
					dir = 1
				}
				return style.Transform{X: (1 - prog) * 16 * dir}
			}),
		)
		sbBodyWrap.Children(func() {
			// Soft downward scroll-under lip so scrolled sessions visibly tuck beneath the fixed nav zone.
			lip := ui.Box().Key("atelier-sb-scroll-lip").Style(
				style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0),
				style.Height(6), style.ZIndex(2),
			).IgnoreInput(true)
			ui.Effect(func() {
				_ = s.pal()
				lip.Repaint()
			})
			lip.Draw(func(pt *ui.Painter, r ui.Rect) {
				p := s.palPeek()
				topSh := style.RGBA(24, 30, 42, 0.055)
				if p.Dark {
					topSh = style.RGBA(0, 0, 0, 0.22)
				}
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 180,
					Stops: []ui.GradientStop{
						{Color: topSh, At: 0},
						{Color: style.Transparent, At: 1},
					},
				}, 0)
			})

			ui.Show(rx.cliMode.Get, func() {
				s.sidebarCLIWorkspaceBody()
			}, func() {
				const sidebarDefaultProjectSessionLimit = 5
				queryFn := func() string { return strings.ToLower(strings.TrimSpace(rx.search.Get())) }

				var dataSeq uint64
				sidebarDataMemo := ui.NewMemoFunc(func() atelierSidebarData {
					_ = rx.projects.Get()
					_ = rx.threads.Get()
					_ = rx.runsRev.Get()
					_ = rx.approvals.Get()
					_ = rx.filterProject.Get()
					_ = rx.snapshotRev.Get()
					_ = rx.prefsRev.Get()
					query := queryFn()
					filterActiveOnly := rx.filterActiveOnly.Get()

					projects := s.sortedVisibleProjects()
					var activeThreads []domain.Thread
					if len(s.snapshot.Projects) > 0 {
						activeThreads, _ = s.splitInboxThreads(query)
					}
					liveThreads, projGroups := s.groupSidebarThreadsByProject(activeThreads)

					groups := make([]atelierSidebarGroupEntry, 0, len(projGroups))
					visibleThreads := make([]domain.Thread, 0, len(activeThreads))
					var hiddenIDs []string
					firstGroup := true
					prevExpanded := false
					for _, pg := range projGroups {
						if len(pg.threads) == 0 {
							continue
						}
						projKey := pg.projectID
						if projKey == "" {
							projKey = "_default"
						}
						collapsed := s.isSidebarProjCollapsed(projKey) && query == "" && !filterActiveOnly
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

						hasOverflow := query == "" && !filterActiveOnly && len(pg.threads) > sidebarDefaultProjectSessionLimit
						expandedAll := s.isSidebarProjExpandedAll(projKey)
						var shownThreads []domain.Thread
						if collapsed {
							for _, th := range pg.threads {
								hiddenIDs = append(hiddenIDs, th.ID)
							}
						} else {
							shownThreads = pg.threads
							if hasOverflow && !expandedAll {
								shownThreads = pg.threads[:sidebarDefaultProjectSessionLimit]
								for _, hidden := range pg.threads[sidebarDefaultProjectSessionLimit:] {
									hiddenIDs = append(hiddenIDs, hidden.ID)
								}
							}
							visibleThreads = append(visibleThreads, shownThreads...)
						}
						groups = append(groups, atelierSidebarGroupEntry{
							projKey:      projKey,
							project:      pg.project,
							liveCount:    pg.liveCount,
							threads:      pg.threads,
							shownThreads: shownThreads,
							collapsed:    collapsed,
							hasOverflow:  hasOverflow,
							expandedAll:  expandedAll,
							topMargin:    topMargin,
						})
					}
					dataSeq++
					return atelierSidebarData{
						projects:       projects,
						activeThreads:  activeThreads,
						liveThreads:    liveThreads,
						groups:         groups,
						visibleThreads: visibleThreads,
						hiddenIDs:      hiddenIDs,
						seq:            dataSeq,
					}
				}, nil)

				ui.Watch(func() uint64 { return sidebarDataMemo.Get().seq }, func(_, _ uint64) {
					if s.sidebarRowRects == nil {
						return
					}
					for _, id := range sidebarDataMemo.Peek().hiddenIDs {
						delete(s.sidebarRowRects, id)
					}
				})

				groupKeysMemo := ui.NewMemoFunc(func() []string {
					grps := sidebarDataMemo.Get().groups
					keys := make([]string, len(grps))
					for i, g := range grps {
						keys[i] = g.projKey
					}
					return keys
				}, slices.Equal)

				ui.ScrollView().Style(
					style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Padding(0, 4, 0, 0),
				).ScrollbarInsets(style.Pad(4, 0, 6, 0)).Children(func() {
					// Breathable borderless scope & live-filter strip (scrolls smoothly with sessions).
					ui.Show(func() bool { return len(sidebarDataMemo.Get().projects) > 0 }, func() {
						ui.Row().Key("sidebar-proj-scope-row").Style(
							style.Width(style.Fill), style.Padding(8, 12, 2, 10), style.Gap(6),
							style.Align(style.Center), style.NoShrink(true),
						).Children(func() {
							ui.Box().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
								s.sidebarProjectFilterPopover(true)
							})
							var addBtn ui.Element
							var addFocus *modalTriggerFocus
							addBtn = ui.ButtonBase().Key("add-project").Label(s.trSig("Add project")).
								Disabled(func() bool { return !rx.connected.Get() }).
								Style(
									style.Width(28), style.Height(28), style.Radius(7.5),
									style.Align(style.Center), style.Justify(style.Center),
									style.BorderWidth(1), style.BorderColor(style.Transparent),
									style.NoShrink(true),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										if !rx.connected.Get() {
											return style.Of(
												style.Opacity(0.45),
												style.Cursor(style.CursorNotAllowed),
												style.Background(style.Transparent),
												style.TextColor(p.IconMuted),
												p.TransitionAttr,
											)
										}
										return style.Of(
											style.Cursor(style.CursorPointer),
											style.Background(style.Transparent),
											style.TextColor(p.IconMuted),
											style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
											p.TransitionAttr,
										)
									}),
								)
							addBtn.Children(func() {
								ui.Icon(kubai.FolderPlus()).Style(style.FontSize(15))
							}).OnClick(func() {
								addFocus.Arm(addBtn.FocusVisible())
								s.pickProject()
							})
							addFocus = syncModalTriggerFocus(
								addBtn,
								rx.pickerOpen.Get,
								func() bool { return rx.settings.Get() || rx.paletteOpen.Get() },
							)
							overlay.Tooltip(addBtn, s.trSig("Add project"), overlay.TooltipProps{})
						})
					})

					ui.Row().Key("sidebar-running-filter").Style(
						style.Width(style.Fill), style.Padding(4, 12, 6, 14), style.Gap(6),
						style.Align(style.Center), style.NoShrink(true),
					).Children(func() {
						hasLiveFn := func() bool { return len(sidebarDataMemo.Get().liveThreads) > 0 }
						ui.Show(hasLiveFn, func() {
							ui.Box().Style(
								style.Width(6), style.Height(6), style.Radius(3),
								style.Background(func() style.Color {
									p := s.pal()
									if p.Mono {
										return p.Text.Alpha(0.75)
									}
									if p.Nebula {
										return p.Primary
									}
									return p.RunAccent
								}),
								style.NoShrink(true),
							)
						})

						cntEl := ui.Text(func() string {
							_ = rx.language.Get()
							return fmt.Sprintf("%s · %d", s.tr("In progress"), len(sidebarDataMemo.Get().liveThreads))
						}).Key("sb-live-count").Style(
							style.FontSize(11.5),
							style.FontWeight(func() style.Weight {
								if hasLiveFn() {
									return 580
								}
								return 540
							}),
							style.FontFeatures("tnum"),
							style.TextColor(func() style.Color {
								p := s.pal()
								if hasLiveFn() {
									return p.Text
								}
								return p.TextSubtle.Alpha(0.84)
							}),
							style.SingleLine(true), style.Grow(1),
						)
						if !s.reduceMotionPeek() && !s.palPeek().InstantTransition {
							cntEl.ContentTransition(ui.ContentTransition{
								Animation: ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut},
							})
						}

						ro := ui.ButtonBase().Key("filter-running-only").Label(s.trSig("Running only")).Style(
							style.Height(24), style.Padding(0, 8.5), style.Radius(7),
							style.Align(style.Center), style.Cursor(style.CursorPointer),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								chrome := resolveAtelierChrome(p)
								if rx.filterActiveOnly.Get() {
									return style.Of(
										style.Background(p.AccentFill.Alpha(0.14)),
										style.BorderColor(p.AccentFill.Alpha(0.32)),
										style.TextColor(chrome.RailActiveFg),
										p.TransitionAttr,
									)
								}
								return style.Of(
									style.Background(style.Transparent),
									style.BorderColor(style.Transparent),
									style.TextColor(p.TextSubtle),
									style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
									p.TransitionAttr,
								)
							}),
						)
						ro.Children(func() {
							ui.Text(s.trSig("Running only")).Style(
								style.FontSize(11.5), style.FontWeight(550), style.SingleLine(true),
							)
						}).OnClick(func() { s.setFilterActiveOnly(!rx.filterActiveOnly.Peek()) })
					})

					listCol := ui.Column().Key("atelier-sb-list").Style(
						style.Width(style.Fill), style.Padding(0, 8, 12, 8), style.Gap(2),
					)
					listCol.Children(func() {
						ui.Show(func() bool { return len(rx.projects.Get()) == 0 }, func() {
							ui.Column().Style(
								style.Margin(6, 4), style.Padding(18, 12), style.Gap(10), style.Radius(12),
								style.Align(style.Center),
								style.Background(s.palColor(func(p palette) style.Color { return p.SurfaceRaised.Alpha(0.88) })),
								style.BorderWidth(1),
								style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderStrong })),
								style.BorderStyle(style.Dashed),
							).Children(func() {
								ui.Text(s.trSig("No projects yet.")).Style(
									style.FontSize(13), style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								)
								ui.Text(s.trSig("Import a local folder or Git repository to start creating sessions.")).Style(
									style.FontSize(12), style.LineHeight(1.45),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.TextAlign(style.Center),
								)
								nebulaSecondaryButton(
									s.pal,
									"sidebar-empty-add-proj",
									s.trSig("Add project"),
									kubai.FolderPlus(),
									30,
									func() bool { return !rx.connected.Get() },
									s.pickProject,
								)
							})
						}, func() {
							ui.Show(func() bool { return len(sidebarDataMemo.Get().activeThreads) == 0 }, func() {
								msgFn := func() string {
									_ = rx.language.Get()
									_ = rx.filterProject.Get()
									if queryFn() != "" || len(s.activeFilterProjectIDs()) > 0 || rx.filterActiveOnly.Get() {
										return s.tr("No matching sessions.")
									}
									return s.tr("No sessions yet")
								}
								ui.Box().Key("sb-empty-state").Style(
									style.Width(style.Fill),
									style.Dynamic(func() style.Attr {
										return sidebarGroupHeaderTransition(s.pal(), s.reduceMotion())
									}),
								).Children(func() {
									nebulaEmptyState(s.pal, kubai.Search(), msgFn, "", "", nil)
								})
							}, func() {
								ui.For(groupKeysMemo, func(k string) string { return k }, func(projKey string) {
									grpMemo := ui.NewMemoFunc(func() atelierSidebarGroupEntry {
										for _, g := range sidebarDataMemo.Get().groups {
											if g.projKey == projKey {
												return g
											}
										}
										return atelierSidebarGroupEntry{projKey: projKey}
									}, nil)

									projTitleFn := func() string {
										_ = rx.language.Get()
										t := strings.TrimSpace(grpMemo.Get().project.Name)
										if t == "" {
											return s.tr("Local folder")
										}
										return t
									}
									projBranchFn := func() string {
										return strings.TrimSpace(grpMemo.Get().project.Branch)
									}
									collapsedFn := func() bool { return grpMemo.Get().collapsed }

									// Classic Codex App project folder row: [📂] ProjectName [branch]  [spinner?]  [+]
									ui.Row().Key("sb-proj-grp-"+projKey).Style(
										style.Width(style.Fill), style.Height(32),
										style.Margin(func() style.Edges { return style.Pad(grpMemo.Get().topMargin, 0, 0, 0) }),
										style.Padding(0, 2, 0, 2), style.Gap(2),
										style.Align(style.Center), style.NoShrink(true),
										style.Dynamic(func() style.Attr {
											return sidebarGroupHeaderTransition(s.pal(), s.reduceMotion())
										}),
									).Children(func() {
										hdrHov := ui.NewSignal(false)
										hdrBtn := ui.ButtonBase().Key("sb-proj-hdr-"+projKey).Label(projTitleFn).Style(
											style.Grow(1), style.MinWidth(0), style.Height(32),
											style.Padding(0, 8, 0, 8), style.Gap(9), style.Radius(8),
											style.Align(style.Center), style.Justify(style.Start),
											style.Cursor(style.CursorPointer),
											style.Dynamic(func() style.Attr {
												p := s.pal()
												return style.Of(
													style.Background(style.Transparent),
													style.Hover(style.Background(p.SidebarRowHover)),
													p.TransitionAttr,
												)
											}),
										)
										hdrBtn.OnHover(func(in bool) { hdrHov.Set(in) })
										hdrBtn.Children(func() {
											ui.Icon(func() *ui.SVG {
												if collapsedFn() {
													return kubai.Folder()
												}
												return kubai.FolderOpen()
											}).Style(
												style.FontSize(15.5),
												style.TextColor(func() style.Color {
													p := s.pal()
													if hdrHov.Get() {
														return p.Text
													}
													return p.IconMuted
												}),
												style.NoShrink(true),
											)
											ui.Text(projTitleFn).Style(
												style.FontSize(13.5), style.FontWeight(560),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
												style.SingleLine(true), style.Ellipsis("…"),
												style.MinWidth(0), style.Shrink(1),
											)
											ui.Show(func() bool {
												br := projBranchFn()
												return br != "" && br != projTitleFn()
											}, func() {
												ui.Text(projBranchFn).Style(
													style.Font(func() string { return s.pal().CodeFont }),
													style.FontSize(11), style.FontWeight(460),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.68) })),
													style.SingleLine(true), style.Ellipsis("…"),
													style.MaxWidth(76), style.MinWidth(0), style.Shrink(1),
												)
											})
											ui.Spacer()
											ui.Show(func() bool { return collapsedFn() && grpMemo.Get().liveCount > 0 }, func() {
												// Quiet inline Codex spinner on collapsed folders with active runs.
												ui.Row().Key("sb-proj-live-"+projKey).Style(
													style.Gap(4), style.Align(style.Center), style.NoShrink(true),
												).Children(func() {
													spinBox := ui.Box().Key("sb-proj-spin-"+projKey).Style(
														style.Width(14), style.Height(14), style.NoShrink(true),
													)
													spinSt := &railSpinSt{}
													ui.Effect(func() {
														_ = s.pal()
														_ = s.reduceMotion()
														spinBox.Repaint()
													})
													spinBox.Draw(func(pt *ui.Painter, r ui.Rect) {
														nowPt := pt.Now()
														if !s.reduceMotionPeek() {
															if !spinSt.lastTick.IsZero() {
																dt := nowPt.Sub(spinSt.lastTick).Seconds()
																if dt > 0 && dt < 0.25 {
																	spinSt.angle = math.Mod(spinSt.angle+dt*2*math.Pi/1.05, 2*math.Pi)
																}
															}
															spinSt.lastTick = nowPt
															pt.AnimationFrame()
														} else {
															spinSt.lastTick = time.Time{}
														}
														paintSidebarMiniSpinner(pt, r.X+r.W/2, r.Y+r.H/2, 4.8, 1.45, float32(spinSt.angle), 1, s.palPeek())
													})
													ui.Show(func() bool { return grpMemo.Get().liveCount > 1 }, func() {
														ui.Text(func() string {
															return fmt.Sprintf("%d", grpMemo.Get().liveCount)
														}).Style(
															style.FontSize(11), style.FontWeight(580), style.FontFeatures("tnum"),
															style.TextColor(func() style.Color {
																p := s.pal()
																if p.Mono {
																	return p.TextMuted
																}
																if p.Nebula {
																	return p.Primary
																}
																return p.RunAccent
															}),
															style.SingleLine(true), style.NoShrink(true),
														)
													})
												})
											})
										}).OnClick(func() {
											s.toggleSidebarProjCollapsed(projKey)
										})

										ui.Show(func() bool { return grpMemo.Get().project.ID != "" }, func() {
											projID := grpMemo.Peek().project.ID
											tipFn := func() string {
												_ = rx.language.Get()
												return s.tr("New session") + " · " + projTitleFn()
											}
											newInProj := ui.ButtonBase().Key("sb-proj-new-"+projID).Label(tipFn).
												Disabled(func() bool { return !rx.connected.Get() }).
												Style(
													style.Width(28), style.Height(28), style.Radius(7),
													style.Align(style.Center), style.Justify(style.Center),
													style.NoShrink(true), style.Cursor(style.CursorPointer),
													style.Dynamic(func() style.Attr {
														p := s.pal()
														return style.Of(
															style.Background(style.Transparent),
															style.TextColor(p.TextSubtle.Alpha(0.75)),
															style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
															style.Disabled(style.Opacity(0.45), style.Cursor(style.CursorNotAllowed)),
															p.TransitionAttr,
														)
													}),
												)
											newInProj.Children(func() {
												ui.Icon(kubai.SquarePen()).Style(style.FontSize(14))
											}).OnClick(func() {
												s.openNewFor(grpMemo.Peek().project.ID)
											})
											overlay.Tooltip(newInProj, tipFn, overlay.TooltipProps{})
										})
									})

									ui.Show(func() bool { return !collapsedFn() }, func() {
										shownThreadsFn := func() []domain.Thread { return grpMemo.Get().shownThreads }
										ui.For(shownThreadsFn, func(th domain.Thread) string { return th.ID }, func(th domain.Thread) {
											s.nebulaSessionRow(th, queryFn)
										})

										ui.Show(func() bool { return grpMemo.Get().hasOverflow }, func() {
											moreLblFn := func() string {
												_ = rx.language.Get()
												g := grpMemo.Get()
												if g.expandedAll {
													return s.tr("Show less")
												}
												return fmt.Sprintf(s.tr("Show %d more"), len(g.threads)-sidebarDefaultProjectSessionLimit)
											}
											moreBtn := ui.ButtonBase().Key("sb-proj-more-"+projKey).Label(moreLblFn).Style(
												style.Width(style.Fill), style.Height(28),
												style.Padding(0, 10, 0, 22), style.Gap(7), style.Radius(radiusControl),
												style.Align(style.Center), style.Justify(style.Start),
												style.Cursor(style.CursorPointer),
												style.Dynamic(func() style.Attr {
													p := s.pal()
													return style.Of(
														style.Background(style.Transparent),
														style.TextColor(p.TextSubtle.Alpha(0.86)),
														style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
														p.TransitionAttr,
													)
												}),
											)
											moreBtn.Children(func() {
												ui.Icon(func() *ui.SVG {
													if grpMemo.Get().expandedAll {
														return kubai.ChevronUp()
													}
													return kubai.ChevronDown()
												}).Style(style.FontSize(13), style.NoShrink(true))
												ui.Text(moreLblFn).Style(
													style.FontSize(12), style.FontWeight(500), style.FontFeatures("tnum"),
													style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
												)
											}).OnClick(func() {
												s.toggleSidebarProjExpandedAll(projKey)
											})
										})
									})
								})
							})
						})
					})

					glideActiveSig := ui.NewSignal(false)
					s.attachSidebarSelectionGlide(listCol, func() []domain.Thread {
						return sidebarDataMemo.Get().visibleThreads
					}, s.reduceMotion, glideActiveSig)
					ui.Watch(glideActiveSig.Get, func(on, _ bool) {
						s.sidebarGlideActive = on
					})
				})
			})
		})

		// ── Comfortable Bottom Utility Bar (1:1 parity with 48px Minimal Icon Rail) ──
		utilBtn := func(
			key string,
			tip func() string,
			hk string,
			iconFn func() *ui.SVG,
			activeFn, disabledFn, badgeDotFn func() bool,
			onClick func(),
		) ui.Element {
			b := ui.ButtonBase().Key(key).Label(tip)
			if disabledFn != nil {
				b.Disabled(disabledFn)
			}
			b.Style(
				style.Width(32), style.Height(32), style.Radius(8.5),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					chrome := resolveAtelierChrome(p)
					if disabledFn != nil && disabledFn() {
						return style.Of(
							style.Opacity(0.44),
							style.BorderColor(style.Transparent),
							style.TextColor(p.IconMuted),
							style.Cursor(style.CursorNotAllowed),
							p.TransitionAttr,
						)
					}
					if activeFn != nil && activeFn() {
						return style.Of(
							style.Cursor(style.CursorPointer),
							style.Background(chrome.RailActiveBg),
							style.BorderColor(chrome.RailActiveBd),
							style.TextColor(chrome.RailActiveFg),
							p.TransitionAttr,
						)
					}
					return style.Of(
						style.Cursor(style.CursorPointer),
						style.Background(style.Transparent),
						style.BorderColor(style.Transparent),
						style.TextColor(p.IconMuted),
						style.Hover(style.Background(p.SurfaceHover.Alpha(0.82)), style.TextColor(p.Text)),
						p.TransitionAttr,
					)
				}),
			)
			b.Children(func() {
				ui.Icon(iconFn).Style(style.FontSize(15.5))
				if badgeDotFn != nil {
					ui.Show(badgeDotFn, func() {
						ui.Box().Style(
							style.Position(style.Absolute), style.Top(5), style.Right(5),
							style.Width(5.5), style.Height(5.5), style.Radius(2.75),
							style.Background(func() style.Color {
								p := s.pal()
								if p.Spring {
									return style.Hex("#B8904C")
								}
								return resolveAtelierChrome(p).BrandChipFg
							}),
						)
					})
				}
			}).OnClick(onClick)
			ui.Show(func() bool { return !b.Focused() }, func() {
				overlay.Tooltip(b, tip, overlay.TooltipProps{Hotkey: hk})
			})
			return b
		}

		ui.Row().Key("atelier-sb-footer").Style(
			style.NoShrink(true), style.Width(style.Fill), style.Height(44),
			style.BorderColor(s.palColor(sidebarSectionDividerColor)),
			style.Padding(0, 10), style.Gap(3), style.Align(style.Center),
			style.BorderWidth(1, 0, 0, 0),
		).Children(func() {
			// Classic Codex App bottom-left labeled Settings button.
			var footerSettingsBtn ui.Element
			var footerSettingsFocus *modalTriggerFocus
			footerSettingsHov := ui.NewSignal(false)
			footerSettingsBtn = ui.ButtonBase().Key("settings-button").Label(s.trSig("Settings")).Style(
				style.Height(32), style.Padding(0, 9), style.Gap(7.5), style.Radius(8.5),
				style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					chrome := resolveAtelierChrome(p)
					if rx.settings.Get() {
						return style.Of(
							style.Background(chrome.RailActiveBg),
							style.BorderColor(chrome.RailActiveBd),
							p.TransitionAttr,
						)
					}
					return style.Of(
						style.Background(style.Transparent),
						style.BorderColor(style.Transparent),
						style.Hover(style.Background(p.SurfaceHover.Alpha(0.82))),
						p.TransitionAttr,
					)
				}),
			)
			footerSettingsBtn.OnHover(func(in bool) { footerSettingsHov.Set(in) })
			footerSettingsBtn.Children(func() {
				ui.Icon(kubai.Settings()).Style(
					style.FontSize(15),
					style.TextColor(func() style.Color {
						p := s.pal()
						if rx.settings.Get() {
							return resolveAtelierChrome(p).RailActiveFg
						}
						if footerSettingsHov.Get() {
							return p.Text
						}
						return p.IconMuted
					}),
					style.NoShrink(true),
				)
				ui.Text(s.trSig("Settings")).Style(
					style.FontSize(13), style.FontWeight(520),
					style.TextColor(func() style.Color {
						p := s.pal()
						if rx.settings.Get() {
							return resolveAtelierChrome(p).RailActiveFg
						}
						if footerSettingsHov.Get() {
							return p.Text
						}
						return p.TextMuted
					}),
					style.SingleLine(true),
				)
			}).OnClick(func() {
				footerSettingsFocus.Arm(footerSettingsBtn.FocusVisible())
				s.openSettings(-1, "")
			})
			footerSettingsFocus = syncModalTriggerFocus(
				footerSettingsBtn,
				rx.settings.Get,
				func() bool { return rx.paletteOpen.Get() || rx.pickerOpen.Get() || rx.needsConfirm.Get() },
			)
			ui.Show(func() bool { return !footerSettingsBtn.Focused() }, func() {
				overlay.Tooltip(footerSettingsBtn, s.trSig("Settings"), overlay.TooltipProps{Hotkey: "mod+,"})
			})

			ui.Spacer()

			var footerSearchBtn ui.Element
			var footerSearchFocus *modalTriggerFocus
			footerSearchBtn = utilBtn(
				"rail-search",
				s.trSig("Command palette"),
				"mod+k",
				kubai.Search,
				rx.paletteOpen.Get,
				nil,
				nil,
				func() {
					footerSearchFocus.Arm(footerSearchBtn.FocusVisible())
					s.openPalette()
				},
			)
			footerSearchFocus = syncModalTriggerFocus(
				footerSearchBtn,
				rx.paletteOpen.Get,
				func() bool { return rx.settings.Get() || rx.pickerOpen.Get() || rx.composingNew.Get() },
			)

			utilBtn(
				"rail-workspace",
				s.trSig("Workspace"),
				"mod+\\",
				kubai.Folder,
				func() bool {
					_, wsFound := s.workspaceTargetReactive()
					return rx.showWorkspace.Get() && wsFound
				},
				func() bool {
					_, wsFound := s.workspaceTargetReactive()
					return !wsFound
				},
				hasChangeFilesFn,
				func() { s.toggleWorkspacePanel() },
			)
			utilBtn(
				"rail-subagents",
				s.trSig("Subagents"),
				"",
				kubai.Sparkles,
				func() bool {
					_, found := s.currentReactive()
					return rx.subagentPanelOpen.Get() && found
				},
				func() bool {
					_, found := s.currentReactive()
					return !found || rx.composingNew.Get() || subagentCountFn() == 0
				},
				func() bool { return subagentCountFn() > 0 },
				func() { s.setSubagentPanelOpen(!rx.subagentPanelOpen.Peek()) },
			)

			var footerThemeBtn ui.Element
			footerThemeBtn = utilBtn(
				"toggle-appearance",
				func() string {
					_ = rx.language.Get()
					if s.pal().Dark {
						return s.tr("Switch to light mode")
					}
					return s.tr("Switch to dark mode")
				},
				"",
				func() *ui.SVG {
					if s.pal().Dark {
						return kubai.Sun()
					}
					return kubai.Moon()
				},
				nil,
				nil,
				nil,
				func() {
					s.toggleAppearanceFrom(s.palPeek(), footerThemeBtn.Bounds())
				},
			).KeepFocus()
		})
	})
}

// atelierMainIsland renders Zone 3: the Elevated Floating Stage Island containing the
// slim session sub-header, conversation stream, collapsible terminal drawer, and composer.
func (s *desktop) atelierMainIsland(winH func() float32, subBottomOpenFn func() bool, bottomRestoreSeq *ui.Signal[uint64]) {
	c := ui.Current()
	rx := s.rxInit()
	winSize := c.Size()

	type wbStageSpec struct {
		key   string
		order int
		horiz bool
	}
	wbStageMemo := ui.NewMemo(func() wbStageSpec {
		t, _ := s.currentReactive()
		_ = rx.composingNew.Get()
		_ = rx.workbenchMode.Get()
		k, ord, horiz := s.workbenchStageKey(t.ID)
		return wbStageSpec{key: k, order: ord, horiz: horiz}
	})
	wbStageAnim := s.localRevealAnim(
		"atelier-wb-stage",
		func() string { return wbStageMemo.Get().key },
		func() int { return wbStageMemo.Get().order },
		wbStageRevealDur,
		s.reduceMotion,
	)
	// Restore the conversation with its settled material on the first frame
	// whenever entering sessions from New Session, CLI, Board, DAG, or startup.
	// Sliding the transcript under the floating header would bypass its backdrop
	// blur and flash an opaque header bar before re-rendering back to glass.
	prevStageKey := ui.Untrack(func() string { return wbStageMemo.Get().key })
	ui.Watch(wbStageMemo.Get, func(cur, _ wbStageSpec) {
		found := ui.Untrack(func() bool {
			_, ok := s.currentReactive()
			return ok
		})
		if found && cur.key == "gui:sessions" && prevStageKey != cur.key {
			wbStageAnim.Progress.Jump(1)
			wbStageAnim.Dir.Set(0)
		}
		prevStageKey = cur.key
		s.workbench.lastStageOrder = cur.order
	})
	ui.Watch(func() bool { return wbStageAnim.Progress.Get() < 0.999 }, func(active, _ bool) {
		s.setStageAnimActive(active)
	})

	initSwitchGen := float32(rx.sessionSwitchGen.Peek())
	sessionSwitchAnim := ui.NewAnimated(initSwitchGen, ui.Animation{Duration: 210 * time.Millisecond, Ease: motion.SoftEase})
	switchInited := false
	ui.Watch(rx.sessionSwitchGen.Get, func(gen, _ int) {
		target := float32(gen)
		p := s.palPeek()
		if !switchInited || s.reduceMotionPeek() || p.InstantTransition || s.themeWaveActivePeek() {
			switchInited = true
			sessionSwitchAnim.Jump(target)
			return
		}
		sessionSwitchAnim.Animate(target, ui.Animation{Duration: 210 * time.Millisecond, Ease: motion.SoftEase})
	})
	stageDeltaFn := func() float32 {
		return clampF32(float32(rx.sessionSwitchGen.Get())-sessionSwitchAnim.Get(), -1, 1)
	}

	islandHost := ui.Box().Key("atelier-main-island-host").Style(
		style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
	)
	islandHost.Children(func() {
		// Fuse the static island drop shadow + translucent fill + 2 full-island radial
		// corner glows + optical bevel + 1px border into ONE cached GPU texture when
		// settled so 120–500 Hz scrolling & theme waves draw 1 OpImage instead of running
		// full-island boxShadow() erf integrals and radial shaders every frame.
		islandBg := ui.Box().Key("atelier-main-island-bg").Style(
			style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill),
			style.ZIndex(-1), style.Radius(radiusShell),
			style.BorderWidth(shellBorderInset),
			style.BorderColor(func() style.Color { return resolveAtelierChrome(s.pal()).IslandBorder }),
			style.Shadow(func() style.BoxShadow {
				chrome := resolveAtelierChrome(s.pal())
				return style.BoxShadow{X: 0, Y: 4, Blur: 18, Spread: 0, Color: chrome.IslandShadow}
			}),
		).IgnoreInput(true).Cache()
		islandBg.Children(func() {
			islandBgDraw := ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill)).IgnoreInput(true)
			type mainIslandPaint struct {
				dark, mono, spring, nebula bool
				hasWallpaper               bool
				reduceTransparency         bool
				canvas, surface            style.Color
				glassLevel                 float32
			}
			ui.Watch(func() mainIslandPaint {
				p := s.pal()
				return mainIslandPaint{
					dark:               p.Dark,
					mono:               p.Mono,
					spring:             p.Spring,
					nebula:             p.Nebula,
					hasWallpaper:       p.hasWallpaper(),
					reduceTransparency: c.Preferences().ReduceTransparency,
					canvas:             p.Canvas,
					surface:            p.Surface,
					glassLevel:         p.GlassLevel,
				}
			}, func(_, _ mainIslandPaint) { islandBgDraw.Repaint() })
			islandBgDraw.Draw(func(pt *ui.Painter, r ui.Rect) {
				drawAtelierIslandBg(pt, r, s.palPeek(), radiusShellInner)
			})
		})

		ui.Column().Key("atelier-main-island").Style(
			style.Position(style.Absolute),
			style.Top(shellBorderInset), style.Bottom(shellBorderInset),
			style.Left(shellBorderInset), style.Right(shellBorderInset),
			style.MinWidth(0), style.MinHeight(0),
			style.Radius(radiusShellInner), style.Overflow(style.Clip),
		).Children(func() {
			// ── Full-Width Translucent Glass Session Sub-Header (40px, uniform edge-to-edge) ──
			// Sits cleanly above the clipped conversation stage using the same uniform optical
			// glass material as the topbar and sidebar (no partial-width 804px backdrop blur
			// patch, no dark top-gap bleed into the island, and zero GPU backdrop pass cost).
			showSessionHdrMemo := ui.NewMemo(func() bool {
				_, found := s.currentReactive()
				return found && !rx.composingNew.Get() && rx.workbenchMode.Get() == ""
			})
			ui.Show(showSessionHdrMemo.Get, func() {
				ui.Row().Key("atelier-island-hdr").Style(
					style.Width(style.Fill), style.Height(40), style.Padding(0, 16), style.Gap(8),
					style.Align(style.Center), style.NoShrink(true),
					style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					style.BorderWidth(0, 0, 1, 0),
				).MaterialFunc(func() ui.Material {
					p := s.pal()
					hdrBase := p.Canvas
					if p.Mono {
						hdrBase = p.Canvas
					} else if p.Spring {
						hdrBase = style.Hex("#FCFBF8")
						if p.Dark {
							hdrBase = style.Hex("#171E32")
						}
					} else if p.Nebula {
						hdrBase = style.Hex("#FFFFFF")
						if p.Dark {
							hdrBase = style.Hex("#120F28")
						}
					} else if p.Dark {
						hdrBase = p.Canvas.Mix(p.Surface, 0.55)
					}
					hdrMat := translucentGlassMaterial(p, hdrBase, 0.30, 0.30)
					// Avoid stacking a second specular sheen band on top of atelier-main-island's
					// own Liquid Glass bevel so the top of the center island stays seamlessly flush.
					hdrMat.SheenTop = style.Transparent
					hdrMat.SpecEdge = style.Transparent
					return hdrMat
				}).Children(func() {
					titleGrp := ui.Row().Style(
						style.Gap(8), style.Align(style.Center), style.MinWidth(0), style.Shrink(1),
						ui.LivePose(func() style.Transform {
							delta := stageDeltaFn()
							if absF32(delta) <= 0.005 {
								return style.Transform{}
							}
							slideY := delta * 7
							if s.sessionSwitchDir != 0 {
								slideY = delta * 10 * s.sessionSwitchDir
							}
							return style.Transform{Y: slideY * 0.4}
						}),
						ui.LiveOpacity(func() float32 {
							absDelta := absF32(stageDeltaFn())
							if absDelta <= 0.005 {
								return 1
							}
							return clampF32(1.0-absDelta*0.55, 0.45, 1.0)
						}),
					)
					titleGrp.Children(func() {
						dotColFn := func() style.Color {
							p := s.pal()
							t, found := s.currentReactive()
							if found && s.threadStateReactive(t.ID) == domain.Failed {
								return p.Danger
							}
							return p.AccentFill
						}
						ui.Box().Style(
							style.Width(7), style.Height(7), style.Radius(3.5),
							style.Background(dotColFn),
							style.Shadow(func() style.BoxShadow {
								c := dotColFn()
								return style.BoxShadow{X: 0, Y: 0, Blur: 0, Spread: 2, Color: c.Alpha(0.18)}
							}),
							style.NoShrink(true),
						)
						ui.Text(func() string {
							t, _ := s.currentReactive()
							return t.Title
						}).Style(
							style.FontSize(13), style.FontWeight(620),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Shrink(1),
						)
						ui.Show(func() bool {
							t, found := s.currentReactive()
							return found && t.TaskID != ""
						}, func() {
							ui.DynamicOn(rx.language.Get, func(_ string) {
								display.Tag(s.tr("Worker"), display.TagProps{
									Color: display.TagInfo,
									Size:  ltheme.Small,
									Round: true,
								})
							})
						})
					})

					ui.Spacer()

					ui.Show(func() bool {
						t, found := s.currentReactive()
						return found && s.threadStateReactive(t.ID) == domain.NeedsReconcile
					}, func() {
						statusPill(
							func() string {
								_ = rx.language.Get()
								return s.state(domain.NeedsReconcile)
							},
							s.palColor(func(p palette) style.Color { return p.Warning }),
							s.palColor(func(p palette) style.Color { return p.WarningSurface }),
							false,
						)
					})

					s.sessionTelemetryPill(true)

					type diffStats struct {
						files, added, removed int
					}
					diffStatsMemo := ui.NewMemo(func() diffStats {
						t, found := s.currentReactive()
						f, a, rm := s.atelierChangeStatsReactive(t, found)
						return diffStats{files: f, added: a, removed: rm}
					})
					ui.Show(func() bool { return diffStatsMemo.Get().files > 0 }, func() {
						diffBtn := ui.ButtonBase().Key("atelier-inline-diff").Label(s.trSig("Changes")).Style(
							style.Height(24), style.Padding(0, 9), style.Gap(6), style.Radius(8),
							style.Align(style.Center), style.NoShrink(true),
							style.Cursor(style.CursorPointer), style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								diffBg, diffBd := style.RGBA(255, 255, 255, 0.48), style.RGBA(255, 255, 255, 0.78)
								diffHovBg, diffHovBd := style.RGBA(255, 255, 255, 0.72), style.RGBA(255, 255, 255, 0.92)
								if p.Dark {
									diffBg, diffBd = style.RGBA(255, 255, 255, 0.07), style.RGBA(255, 255, 255, 0.14)
									diffHovBg, diffHovBd = style.RGBA(255, 255, 255, 0.12), style.RGBA(255, 255, 255, 0.24)
								}
								return style.Of(
									style.Background(diffBg),
									style.BorderColor(diffBd),
									style.Hover(style.Background(diffHovBg), style.BorderColor(diffHovBd)),
									p.TransitionAttr,
								)
							}),
						)
						diffBtn.Children(func() {
							ui.Text(func() string {
								_ = rx.language.Get()
								n := diffStatsMemo.Get().files
								if s.isZH() {
									return fmt.Sprintf("%d 个文件", n)
								}
								return fmt.Sprintf("%d files", n)
							}).Style(
								style.FontSize(11), style.FontWeight(560),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								style.SingleLine(true),
							)
							ui.DynamicOn(func() [2]int {
								st := diffStatsMemo.Get()
								return [2]int{st.added, st.removed}
							}, func(delta [2]int) {
								renderDiffDeltaPair(s.pal, delta[0], delta[1], 11, 640)
							})
						}).OnClick(func() {
							next := !rx.showWorkspace.Peek()
							s.setShowWorkspace(next)
							if next {
								s.setPage(1)
								s.refreshPanel()
							}
						})
					})
				})
			})

			// ── Main Stage Content (New Session OR Conversation / Workbench Mode Stage) ──
			// Stage entrances settle without a transform so text and WebViews stay crisp.
			useWebViewStageMemo := ui.NewMemo(func() bool {
				_ = rx.workbenchMode.Get()
				_ = rx.cliMode.Get()
				_ = rx.workbenchRev.Get()
				_ = rx.composingNew.Get()
				_ = rx.selected.Get()
				return s.activeStageUsesNativeWebView()
			})

			stageBody := ui.Column().Key("atelier-stage-motion").Style(
				style.Grow(1), style.Width(style.Fill), style.Height(style.Fill),
				style.MinWidth(0), style.MinHeight(0),
				ui.LivePose(func() style.Transform {
					// Avoid translating a container wrapping a native OS WebView HWND (WebView2 on Windows)
					// every frame, which triggers synchronous Win32 SetWindowPos compositor stutter.
					if useWebViewStageMemo.Get() {
						return style.Transform{}
					}
					prog := wbStageAnim.Progress.Get()
					if prog >= 0.999 {
						return style.Transform{}
					}
					dir := wbStageAnim.Dir.Get()
					if dir == 0 {
						dir = 1
					}
					off := (1 - prog) * 18 * dir
					if wbStageMemo.Get().horiz {
						return style.Transform{X: off}
					}
					return style.Transform{Y: off}
				}),
			)
			nativeRevealFn := func() float32 {
				if useWebViewStageMemo.Get() {
					return wbStageAnim.Progress.Get()
				}
				return 1
			}

			stageBody.Children(func() {
				ui.Show(rx.composingNew.Get, func() {
					s.newSessionCanvas()
				}, func() {
					ui.Show(func() bool { return rx.workbenchMode.Get() != "" }, func() {
						s.renderWorkbenchModeStage(nativeRevealFn)
					}, func() {
						chkWrap := ui.Column().Key("atelier-checks-stage").Style(
							style.Grow(1), style.Width(style.Fill), style.Height(style.Fill),
							style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip),
						)
						chkResize := newHostResizeTracker(chkWrap)
						ui.Watch(chkResize.Size.Get, func(sz, _ ui.Size) {
							s.bottomDrawerAvailW = sz.Width
						})

						chkOpenFn := func() bool {
							_, found := s.currentReactive()
							return rx.showChecks.Get() && found
						}
						chkKbd := ui.NewSignal(false)
						ui.Watch(chkOpenFn, func(open, _ bool) {
							chkKbd.Set(s.syncBottomDrawerOpenState(open))
							if !open && bottomRestoreSeq != nil {
								bumpU64(bottomRestoreSeq)
							}
						})

						islandHMemo := ui.NewMemo(func() float32 {
							wh := winH()
							h := max(wh-66, 360)
							if showSessionHdrMemo.Get() {
								h = max(wh-106, 320)
							}
							if bH := chkResize.Size.Get().Height; bH > 200 {
								h = bH
							}
							return h
						})
						type bottomDrawerLayout struct {
							islandH    float32
							minTopPct  float32
							maxTopPct  float32
							minTopH    float32
							maxTopH    float32
							chkTargetH float32
						}
						chkLayoutMemo := ui.NewMemo(func() bottomDrawerLayout {
							ih := islandHMemo.Get()
							minTP, maxTP := atelierTerminalSplitBounds(ih)
							effTop := clampF32(rx.terminalSplit.Get(), minTP, maxTP)
							minTH := minConversationPaneHeight
							maxTH := max(minTH, ih-minTerminalPaneHeight)
							maxChkH := max(minTerminalPaneHeight, ih-minTH)
							splitTopH := clampF32(effTop/100*ih, minTH, maxTH)
							targetH := clampF32(ih-splitTopH, minTerminalPaneHeight, maxChkH)
							return bottomDrawerLayout{
								islandH:    ih,
								minTopPct:  minTP,
								maxTopPct:  maxTP,
								minTopH:    minTH,
								maxTopH:    maxTH,
								chkTargetH: targetH,
							}
						})

						chkDrawer := newFrameAlignedDrawerReveal("atelier-checks-drawer", func() drawerLayoutState {
							return drawerLayoutState{
								reveal: drawerRevealOpts{
									Open:         chkOpenFn(),
									ByKeyboard:   chkKbd.Get(),
									ReduceMotion: s.reduceMotion(),
									StaticExempt: s.themeWaveActive(),
									SlideY:       chkLayoutMemo.Get().chkTargetH,
								},
								window:    winSize.Get(),
								resizeSeq: chkResize.ResizeSeq.Get(),
								resetSeq:  rx.panelResetRev.Get(),
							}
						})

						chkDockedMemo := ui.NewMemo(func() bool {
							snap := chkDrawer.Snap()
							return snap.SettledOpen || (chkOpenFn() && snap.ReduceMotion)
						})
						ui.Watch(chkDockedMemo.Get, func(docked, _ bool) {
							s.syncBottomDrawerSettledState(docked)
							if !docked {
								s.syncBottomDrag(false)
							}
						})
						ui.Watch(func() bool {
							snap := chkDrawer.Snap()
							return snap.InFlight && !snap.ReduceMotion
						}, func(inFlight, _ bool) {
							s.bottomDrawerInFlight = inFlight
						})

						// Unified single-tree flex elevation: Conversation stays permanently mounted at slot #0
						// and the Git Log drawer grows smoothly in sibling slot #1 (0 <-> chkTargetH) while its
						// fixed-height inner layout stays completely non-reflowing. This eliminates the remount
						// strobe, 90%->0% glass opacity flash, text bleed-through, and Frame-0 width jump.
						chkWrap.Children(func() {
							ui.Column().Key("atelier-conv-slot").Style(
								style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0),
								style.Overflow(style.Clip),
							).Children(func() {
								s.conversation()
							})

							ui.Show(func() bool {
								_, found := s.currentReactive()
								return chkDrawer.Snap().Mounted && found
							}, func() {
								slot := ui.Box().Key("atelier-gitlog-slot").Style(
									style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0),
									style.Height(func() float32 {
										snap := chkDrawer.Snap()
										targetH := chkLayoutMemo.Get().chkTargetH
										liveH := targetH
										if !snap.ReduceMotion && !chkDockedMemo.Get() {
											liveH = targetH * snap.Progress
										}
										if liveH < 0 {
											return 0
										}
										return liveH
									}),
									style.NoShrink(true), style.Overflow(style.Clip),
									ui.LiveOpacity(func() float32 {
										op := chkDrawer.Snap().Opacity
										if op >= 0.999 {
											return 1
										}
										return op
									}),
								).IgnoreInput(func() bool { return !chkDrawer.Snap().Open })
								slot.Children(func() {
									inner := ui.Box().Key("atelier-gitlog-inner").Style(
										style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0),
										style.Height(func() float32 { return chkLayoutMemo.Get().chkTargetH }),
										style.MinWidth(0), style.Overflow(style.Clip),
									)
									inner.Children(func() {
										s.bottom(false)
									})
									ui.Show(chkDockedMemo.Get, func() {
										s.atelierBottomResizeHandle(
											func() float32 {
												l := chkLayoutMemo.Get()
												return l.islandH - l.chkTargetH
											},
											func() float32 { return chkLayoutMemo.Get().islandH },
											func() float32 { return chkLayoutMemo.Get().minTopH },
											func() float32 { return chkLayoutMemo.Get().maxTopH },
											func() float32 { return chkLayoutMemo.Get().minTopPct },
											func() float32 { return chkLayoutMemo.Get().maxTopPct },
										)
									})
								})
							})
						})

						// Bottom Subagent Drawer fallback when horizontal stage cannot dock the Subagent panel
						// side by side without squeezing Conversation below minConversationPaneWidth.
						subDrawerHMemo := ui.NewMemo(func() float32 {
							ih := islandHMemo.Get()
							return clampF32(ih*0.42, 200, max(200, min(float32(380), ih-minConversationPaneHeight)))
						})
						subResize := newHostResizeTracker(stageBody)
						subBotDrawer := func() *drawerRevealController {
							var (
								inited       bool
								lastSubSeq   uint64
								lastResetRev uint64
								lastWinW     float32
								lastWinH     float32
							)
							return newDrawerReveal("atelier-sub-bottom-drawer", func() drawerRevealOpts {
								sz := winSize.Get()
								subSeq := subResize.ResizeSeq.Get()
								resetRev := rx.panelResetRev.Get()
								resetNow := false
								staticExempt := s.themeWaveActive()
								if !inited {
									inited = true
									lastSubSeq, lastResetRev = subSeq, resetRev
									lastWinW, lastWinH = sz.Width, sz.Height
								} else {
									if resetRev != lastResetRev {
										resetNow = true
										lastResetRev = resetRev
									}
									if subSeq != lastSubSeq ||
										(sz.Width > 1 && lastWinW > 1 && (absF32(sz.Width-lastWinW) > 1.5 || absF32(sz.Height-lastWinH) > 1.5)) {
										staticExempt = true
										lastSubSeq = subSeq
										lastWinW, lastWinH = sz.Width, sz.Height
									}
								}
								return drawerRevealOpts{
									Open:         subBottomOpenFn(),
									ByKeyboard:   false,
									ReduceMotion: s.reduceMotion(),
									ResetNow:     resetNow,
									StaticExempt: staticExempt,
									SlideX:       0,
									SlideY:       subDrawerHMemo.Get(),
								}
							})
						}()
						subBotDockedMemo := ui.NewMemo(func() bool {
							snap := subBotDrawer.Snap()
							return snap.SettledOpen || (subBottomOpenFn() && snap.ReduceMotion)
						})

						ui.Show(func() bool {
							_, found := s.currentReactive()
							return subBotDockedMemo.Get() && found
						}, func() {
							slot := ui.Box().Key("atelier-sub-bottom-slot").Style(
								style.Width(style.Fill), style.Height(subDrawerHMemo),
								style.Overflow(style.Clip), style.NoShrink(true),
								style.Background(s.palColor(func(p palette) style.Color { return p.PanelOpaque })),
								style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.75) })),
								style.BorderWidth(1, 0, 0, 0),
								ui.LiveOpacity(func() float32 {
									op := subBotDrawer.Snap().Opacity
									if op >= 0.999 {
										return 1
									}
									return op
								}),
							)
							slot.Children(func() {
								s.subagentPanel(true)
							})
						}, func() {
							ui.Show(func() bool {
								_, found := s.currentReactive()
								return subBotDrawer.Snap().Mounted && found
							}, func() {
								sheet := ui.Box().Key("atelier-sub-bottom-sheet").Style(
									style.Position(style.Absolute), style.Bottom(0), style.Left(0), style.Right(0),
									style.Height(subDrawerHMemo), style.Overflow(style.Clip),
									style.Background(s.palColor(func(p palette) style.Color { return p.PanelOpaque })),
									style.ZIndex(2),
									style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.75) })),
									style.Shadow(func() style.BoxShadow {
										return style.BoxShadow{X: 0, Y: -8, Blur: 22, Spread: 0, Color: style.RGBA(0, 0, 0, 0.14*subBotDrawer.Snap().Progress)}
									}),
									style.BorderWidth(1, 0, 0, 0),
									ui.LivePose(func() style.Transform {
										ty := subBotDrawer.Snap().TranslateY
										if ty == 0 {
											return style.Transform{}
										}
										return style.Transform{Y: ty}
									}),
									ui.LiveOpacity(func() float32 {
										op := subBotDrawer.Snap().Opacity
										if op >= 0.999 {
											return 1
										}
										return op
									}),
								).IgnoreInput(func() bool { return !subBotDrawer.Snap().Open })
								sheet.Children(func() {
									s.subagentPanel(true)
								})
							})
						})
					})
				})
			})
		})
	})
}
