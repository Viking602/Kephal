package ui

import (
	"cmp"
	"fmt"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/layout"
	"github.com/lobehub/lobe-mygo/pkg/motion"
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

// panelRevealAnim drives smooth 0<->1 slide/reveal transitions for all sidebars
// and drawers. Jumps immediately when ReduceMotion is enabled or resetSeq bumps
// (e.g. after switching threads, so panels from the previous session never ghost).
func panelRevealAnim(open func() bool, reduceMotion func() bool, resetSeq func() uint64) *ui.Animated {
	initOpen := open != nil && ui.Untrack(open)
	prog := ui.NewAnimated(boolToF32(initOpen), ui.Animation{
		Duration: sidePanelOpenDur,
		Ease:     motion.SoftEase,
	})
	if open == nil {
		return prog
	}
	c := ui.Current()
	type panelRevealKey struct {
		open     bool
		resetSeq uint64
	}
	initialized := false
	ui.Watch(func() panelRevealKey {
		var seq uint64
		if resetSeq != nil {
			seq = resetSeq()
		}
		return panelRevealKey{
			open:     open(),
			resetSeq: seq,
		}
	}, func(cur, prev panelRevealKey) {
		target := boolToF32(cur.open)
		if !initialized {
			initialized = true
			prog.Jump(target)
			return
		}
		rm := false
		if reduceMotion != nil {
			rm = ui.Untrack(reduceMotion)
		}
		rm = rm || ui.Untrack(c.Preferences).ReduceMotion
		if cur.resetSeq != prev.resetSeq || rm {
			prog.Jump(target)
			return
		}
		if cur.open == prev.open {
			return
		}
		dur := sidePanelOpenDur
		if !cur.open {
			dur = sidePanelCloseDur
		}
		prog.Animate(target, ui.Animation{
			Duration: dur,
			Ease:     motion.SoftEase,
		})
	})
	return prog
}

func (s *desktop) syncAfterSelectThread() {
	rx := s.rxInit()
	s.setSelected(s.selected)
	s.setProject(s.project)
	s.setComposingNew(s.composingNew)
	s.setSettingsOpen(s.settings)
	s.setNarrowSidebarDrawerOpen(s.narrowSidebarDrawerOpen)
	s.setContextPopOpen(s.contextPopOpen)
	s.setStatsPopOpen(s.statsPopOpen)
	if rx.workbenchMode.Peek() != s.workbench.mode {
		rx.workbenchMode.Set(s.workbench.mode)
		s.bumpWorkbench()
	}
	if rx.cliMode.Peek() != s.workbench.cliMode {
		rx.cliMode.Set(s.workbench.cliMode)
		s.bumpWorkbench()
	}
}

func (s *desktop) syncAfterFilterChange() {
	s.setFilterProject(s.filterProject)
	s.bumpPrefs()
}

func (s *desktop) syncOpenPalette(openedByKbd bool) {
	rx := s.rxInit()
	rx.paletteOpenedByKbd.Set(openedByKbd)
	s.openPalette()
	s.setPaletteQuery(s.paletteQuery)
	s.setPaletteIndex(s.paletteIndex)
	s.setPaletteOpen(true)
	s.requestPaletteFocus()
}

func (s *desktop) syncAfterToggleWorkspace() {
	s.setShowWorkspace(s.prefs.ShowWorkspace)
	s.setWsExpanded(s.wsExpanded)
	s.setPage(s.page)
}

func (s *desktop) syncAfterOpenSettings() {
	s.setSettingsTab(s.settingsTab)
	s.setSettingsOpen(s.settings)
}

// handleBrowserOverlayEscape checks whether an active embedded-browser overlay
// owns the current Escape key press, closing internal browser panels when needed.
func (s *desktop) handleBrowserOverlayEscape(t domain.Thread, found bool) bool {
	rx := s.rxInit()
	if !found || !rx.showWorkspace.Peek() || rx.page.Peek() != wsPageBrowser || rx.settings.Peek() ||
		rx.paletteOpen.Peek() || rx.imageViewerOpen.Peek() || rx.pickerOpen.Peek() || rx.needsConfirm.Peek() ||
		rx.handoffOpen.Peek() || rx.reviewOpen.Peek() || rx.narrowSidebarDrawerOpen.Peek() {
		return false
	}
	panel := s.panels[t.ID]
	if panel == nil {
		return false
	}
	v := &panel.browser
	tab, _ := s.activeBrowserTab(v)
	if v.menuOpen || v.site.open || (v.library.page == "" && !isBrowserNewTabURL(tab.Snapshot.URL) && v.contextMenu(tab) != nil) {
		return true
	}
	if v.library.page != "" {
		v.library.page = ""
		panel.bumpBrowser()
		return true
	}
	if v.findOpen {
		s.closeBrowserFind(t.ID, v, tab.Snapshot.TabID)
		panel.bumpBrowser()
		return true
	}
	return false
}

func (s *desktop) view() {
	c := ui.Current()
	rx := s.rxInit()
	s.initViewReactive(c)
	s.attachViewLifecycleWatch(c)
	c.SetMenuPresentation(ui.PopoverMenus)

	// workbench-backdrop covers 100% of the window opaquely right behind the shell;
	// clearing c.Root()'s default theme background eliminates a hidden full-window
	// solid Fill pass on every frame (idle, scrolling, and themeWave).
	c.Root().Style(style.Background(func() style.Color {
		if !rx.starting.Get() {
			return style.Transparent
		}
		return s.pal().Canvas
	}))

	// Mirror widget-bound signals back to plain fields so non-reactive callers stay in lockstep.
	mainPctInit := false
	ui.Watch(rx.mainPct.Get, func(v, _ float32) {
		s.prefs.Main = v
		if !mainPctInit {
			mainPctInit = true
			return
		}
		s.persistLayout()
	})
	ui.Watch(rx.narrowPage.Get, func(v, _ int) { s.narrowPage = v })
	ui.Watch(rx.sidebarW.Get, func(w, _ float32) {
		if clamped := clampSidebarWidth(w); w != clamped {
			s.setSidebarWidth(clamped)
		}
	})
	ui.Watch(rx.search.Get, func(v, _ string) { s.search = v })
	ui.Watch(rx.projectFilterQuery.Get, func(v, _ string) { s.projectFilterQuery = v })
	ui.Watch(rx.filterMenuOpen.Get, func(v, _ bool) { s.filterMenuOpen = v })
	ui.Watch(rx.paletteQuery.Get, func(v, _ string) { s.paletteQuery = v })
	ui.Watch(rx.paletteOpen.Get, func(v, _ bool) { s.paletteOpen = v })
	ui.Watch(rx.needsConfirm.Get, func(v, _ bool) { s.needsConfirm = v })

	// Handle selection changes made outside selectThreadWithHistory.
	selInit := false
	ui.Watch(rx.selected.Get, func(next, prev string) {
		if !selInit {
			selInit = true
			s.sidePanelThreadID = next
			return
		}
		if s.sidePanelThreadID != "" && next != s.sidePanelThreadID {
			s.rememberSessionBrowser(s.sidePanelThreadID)
			s.closeSessionSidePanels()
			s.restoreSessionBrowser(next)
			if rx.showWorkspace.Peek() != s.prefs.ShowWorkspace {
				s.setShowWorkspace(s.prefs.ShowWorkspace)
			}
			if rx.wsExpanded.Peek() != s.wsExpanded {
				s.setWsExpanded(s.wsExpanded)
			}
			if rx.page.Peek() != s.page {
				s.setPage(s.page)
			}
			s.bumpPanelReset()
		} else if prev != "" && next != prev {
			s.bumpPanelReset()
		}
		s.sidePanelThreadID = next
	})

	// Clear Quota Cockpit whenever leaving Settings tab 4.
	type settingsCockpitKey struct {
		open bool
		tab  int
	}
	ui.Watch(func() settingsCockpitKey {
		return settingsCockpitKey{open: rx.settings.Get(), tab: rx.settingsTab.Get()}
	}, func(k, _ settingsCockpitKey) {
		if (!k.open || k.tab != 4) && rx.quotaCockpitOpen.Peek() {
			s.setQuotaCockpitOpen(false)
		}
	})

	// Auto-exit browser fullscreen if session, tab, settings, or workspace invariants break.
	type browserFullWatchKey struct {
		tabID         uint64
		threadID      string
		found         bool
		settings      bool
		page          int
		showWorkspace bool
		browserRev    uint64
	}
	ui.Watch(func() browserFullWatchKey {
		tabID := rx.browserFullTabID.Get()
		t, found := s.currentReactive()
		var browserRev uint64
		if tabID != 0 && found {
			if pv := s.panels[t.ID]; pv != nil {
				browserRev = pv.rxInit().browserRev.Get()
			}
		}
		return browserFullWatchKey{
			tabID:         tabID,
			threadID:      t.ID,
			found:         found,
			settings:      rx.settings.Get(),
			page:          rx.page.Get(),
			showWorkspace: rx.showWorkspace.Get(),
			browserRev:    browserRev,
		}
	}, func(k, _ browserFullWatchKey) {
		if k.tabID == 0 {
			return
		}
		full := s.browserFull
		if full.tabID == 0 || full.view == nil {
			s.setBrowserFullTabID(0)
			return
		}
		tab, hasTab := full.view.tab(full.tabID)
		switch {
		case !k.found || k.threadID != full.threadID || !hasTab || full.view.activeTabID != full.tabID ||
			k.settings || k.page != wsPageBrowser || !k.showWorkspace:
			s.leaveBrowserFullscreen(true)
			s.setBrowserFullTabID(s.browserFull.tabID)
		case full.pageRequest && !tab.Snapshot.Fullscreen:
			s.leaveBrowserFullscreen(false)
			s.setBrowserFullTabID(s.browserFull.tabID)
		}
	})

	// Drain any legacy s.notice assignment reactively into the top toast overlay.
	ui.Watch(rx.notice.Get, func(msg, _ string) {
		if strings.TrimSpace(msg) != "" {
			s.drainLegacyNotice()
		}
	})

	// Sync embedded browser visibility and fast-input state reactively (no per-frame loop).
	type browserSyncKey struct {
		starting       bool
		connected      bool
		windowHidden   bool
		fullTabID      uint64
		selected       string
		showWorkspace  bool
		page           int
		composingNew   bool
		wbMode         workbenchMode
		overlayBlocked bool
		browserRev     uint64
	}
	ui.Watch(func() browserSyncKey {
		t, found := s.currentReactive()
		fullID := rx.browserFullTabID.Get()
		showWS := rx.showWorkspace.Get()
		pg := rx.page.Get()
		var browserRev uint64
		if found && (fullID != 0 || (showWS && pg == wsPageBrowser)) {
			if pv := s.panels[t.ID]; pv != nil {
				browserRev = pv.rxInit().browserRev.Get()
			}
		}
		blocked := rx.settings.Get() || rx.paletteOpen.Get() || rx.pickerOpen.Get() || rx.needsConfirm.Get() ||
			rx.handoffOpen.Get() || rx.reviewOpen.Get() || rx.imageViewerOpen.Get() ||
			rx.narrowSidebarDrawerOpen.Get() || rx.subagentPanelOpen.Get() || rx.railProjectFlyoutID.Get() != "" ||
			rx.sidebarDragActive.Get() || rx.wsDragActive.Get() || rx.bottomDragActive.Get() ||
			rx.filterMenuOpen.Get() || rx.quotaPopOpen.Get() || rx.statsPopOpen.Get() || rx.contextPopOpen.Get() ||
			rx.contextWindowOptionsOpen.Get() || rx.modelPopOpen.Get() || rx.effortPopOpen.Get() || rx.speedPopOpen.Get() ||
			rx.composerPermMenuOpen.Get() || rx.composerSpeedMenu.Get() || rx.quickSpeedMenuOpen.Get() ||
			rx.modeMenuOpen.Get() || rx.modelPermMenuOpen.Get() || rx.newModelPopOpen.Get() || rx.newEffortPopOpen.Get() ||
			rx.newSpeedPopOpen.Get() || rx.newProjectMenuOpen.Get() || rx.newWorkspaceMenuOpen.Get() ||
			rx.newPermMenuOpen.Get() || rx.themeWaveActive.Get()
		return browserSyncKey{
			starting:       rx.starting.Get(),
			connected:      rx.connected.Get(),
			windowHidden:   rx.windowHidden.Get(),
			fullTabID:      fullID,
			selected:       t.ID,
			showWorkspace:  showWS,
			page:           pg,
			composingNew:   rx.composingNew.Get(),
			wbMode:         rx.workbenchMode.Get(),
			overlayBlocked: blocked,
			browserRev:     browserRev,
		}
	}, func(k, _ browserSyncKey) {
		browserShown := !k.starting && (k.fullTabID != 0 || (k.showWorkspace && k.page == wsPageBrowser && !k.composingNew && k.wbMode == workbenchSessions))
		if !browserShown {
			s.browserVisibleTab = 0
			s.browserFastInputTab = 0
		}
		s.syncBrowserVisibility(s.browserVisibleTab)
		s.syncBrowserFastInput()
	})

	// --- Window-level shortcuts ---

	ui.Shortcut(ui.Cmd, ui.KeyK, func() {
		if rx.browserFullTabID.Peek() != 0 {
			return
		}
		if rx.paletteOpen.Peek() {
			s.setPaletteOpen(false)
		} else {
			s.syncOpenPalette(true)
		}
	})

	ui.Shortcut(ui.Cmd, ui.KeyB, func() {
		if rx.browserFullTabID.Peek() != 0 {
			return
		}
		w := c.Size().Peek().Width
		if w < atelierCompactShellThreshold {
			return
		}
		if _, canDock := atelierSidebarBudget(w); canDock {
			s.setSidebarHidden(!rx.sidebarHidden.Peek())
			s.setNarrowSidebarDrawerOpen(false)
		} else {
			s.markNarrowSidebarTriggered(true)
			s.setNarrowSidebarDrawerOpen(!rx.narrowSidebarDrawerOpen.Peek())
		}
	})

	ui.Shortcut(ui.Cmd, ui.KeyJ, func() {
		if rx.browserFullTabID.Peek() != 0 {
			return
		}
		t, found := s.current()
		if !found || rx.cliMode.Peek() || rx.workbenchMode.Peek() != workbenchSessions {
			return
		}
		s.markBottomDrawerTriggered(true, false)
		s.toggleBottomDrawer(t)
		s.setShowChecks(s.prefs.ShowChecks)
	})

	ui.Shortcut(ui.Cmd, ui.KeyBackslash, func() {
		if rx.browserFullTabID.Peek() != 0 {
			return
		}
		if c.Size().Peek().Width < atelierCompactShellThreshold {
			return
		}
		t, found := s.current()
		if _, wsFound := s.workspaceTarget(t, found); wsFound {
			s.toggleWorkspacePanel()
			s.syncAfterToggleWorkspace()
		}
	})

	ui.Shortcut(ui.Cmd, ui.KeyN, func() {
		if rx.browserFullTabID.Peek() != 0 || !rx.connected.Peek() {
			return
		}
		if rx.cliMode.Peek() {
			s.openNewCLISession()
			s.bumpWorkbench()
		} else if rx.project.Peek() != "" {
			s.openNew()
			s.setComposingNew(s.composingNew)
			s.setProject(s.project)
		}
	})

	cliTermCanHandle := func() *nativeTerminalView {
		if rx.browserFullTabID.Peek() != 0 || rx.settings.Peek() || rx.paletteOpen.Peek() || rx.pickerOpen.Peek() || rx.imageViewerOpen.Peek() {
			return nil
		}
		return s.activeCLIBuiltinTerminal()
	}
	if runtime.GOOS == "darwin" {
		ui.Shortcut(ui.Super|ui.Shift, ui.KeyD, func() {
			if activeTerm := cliTermCanHandle(); activeTerm != nil {
				activeTerm.splitActive(true)
				s.bumpWorkbench()
			}
		})
		ui.Shortcut(ui.Super, ui.KeyD, func() {
			if activeTerm := cliTermCanHandle(); activeTerm != nil {
				activeTerm.splitActive(false)
				s.bumpWorkbench()
			}
		})
		ui.Shortcut(ui.Super|ui.Shift, ui.KeyEnter, func() {
			if activeTerm := cliTermCanHandle(); activeTerm != nil {
				activeTerm.toggleZoomActive()
				s.bumpWorkbench()
			}
		})
	} else {
		ui.Shortcut(ui.Ctrl|ui.Shift, ui.KeyD, func() {
			if activeTerm := cliTermCanHandle(); activeTerm != nil {
				activeTerm.splitActive(false)
				s.bumpWorkbench()
			}
		})
		ui.Shortcut(ui.Ctrl|ui.Shift, ui.KeyE, func() {
			if activeTerm := cliTermCanHandle(); activeTerm != nil {
				activeTerm.splitActive(true)
				s.bumpWorkbench()
			}
		})
	}

	ui.Shortcut(ui.Cmd, ui.KeyComma, func() {
		if rx.browserFullTabID.Peek() != 0 || rx.settings.Peek() {
			return
		}
		s.openSettings(-1, "")
		s.syncAfterOpenSettings()
	})

	ui.Shortcut(0, ui.KeyEscape, func() {
		if rx.browserFullTabID.Peek() != 0 {
			return
		}
		t, found := s.current()
		if s.handleBrowserOverlayEscape(t, found) {
			return
		}
		imgOpen := rx.imageViewerOpen.Peek()
		setOpen := rx.settings.Peek()
		palOpen := rx.paletteOpen.Peek()
		pickOpen := rx.pickerOpen.Peek()
		confOpen := rx.needsConfirm.Peek()
		wbMode := rx.workbenchMode.Peek()
		inChat := !rx.cliMode.Peek() && wbMode == workbenchSessions && !rx.composingNew.Peek()
		switch {
		case rx.railProjectFlyoutID.Peek() != "" && !imgOpen && !setOpen && !palOpen && !pickOpen:
			s.setRailProjectFlyoutID("")
		case rx.narrowSidebarDrawerOpen.Peek() && !imgOpen && !setOpen && !palOpen && !pickOpen:
			s.markNarrowSidebarTriggered(true)
			s.setNarrowSidebarDrawerOpen(false)
		case rx.wsExpanded.Peek() && !rx.cliMode.Peek() && !imgOpen && !setOpen && !palOpen && !pickOpen && !confOpen:
			s.setWsExpanded(false)
		case (wbMode == workbenchBoard || wbMode == workbenchDAG) && !setOpen && !palOpen && !pickOpen &&
			!s.workbench.dagTplMenuOpen && !s.workbench.dagAgentMenuOpen && !s.workbench.topBranchMenuOpen &&
			!s.workbench.boardProjMenuOpen && !s.workbench.boardSourceMenuOpen:
			switch wbMode {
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
					rx.workbenchMode.Set(s.workbench.mode)
					rx.cliMode.Set(s.workbench.cliMode)
				}
				s.bumpWorkbench()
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
					rx.workbenchMode.Set(s.workbench.mode)
					rx.cliMode.Set(s.workbench.cliMode)
				}
				s.bumpWorkbench()
			}
		case rx.cliMode.Peek() && s.workbench.composingCLI && len(s.workbench.ternStatus.Tabs) > 0 &&
			!s.workbench.cliProjMenuOpen && !s.workbench.cliAgentMenuOpen && !s.workbench.cliHostMenuOpen && !s.workbench.cliShellMenuOpen:
			s.workbench.composingCLI = false
			s.bumpWorkbench()
		case rx.cliMode.Peek() && wbMode == workbenchCLI && !s.workbench.composingCLI && !s.isTerminalInputBlockedPeek():
			if activeTerm := s.activeCLIBuiltinTerminal(); activeTerm != nil {
				activeTerm.sendKeyToActive("Escape", 0)
				activeTerm.requestFocusActive()
			}
		case rx.composingNew.Peek() && !imgOpen && !setOpen && !palOpen && !pickOpen && !confOpen &&
			!rx.newModelPopOpen.Peek() && !rx.newEffortPopOpen.Peek() && !rx.newSpeedPopOpen.Peek() &&
			!rx.newProjectMenuOpen.Peek() && !rx.newWorkspaceMenuOpen.Peek() && found:
			s.setComposingNew(false)
			s.triggerSessionSwitch("", t.ID)
			if s.writes == nil || s.session(t.ID).timelineLoaded {
				s.triggerContentReveal(-1)
			}
		case inChat && found && !imgOpen && !setOpen && !palOpen && !pickOpen &&
			s.sessions[t.ID] != nil && s.sessions[t.ID].rxInit().planCapsuleOpen.Peek():
			s.sessions[t.ID].setPlanCapsuleOpen(false)
		case inChat && found && !imgOpen && !setOpen && !palOpen && !pickOpen && rx.subagentPanelOpen.Peek():
			s.setSubagentPanelOpen(false)
		case inChat && found && !imgOpen && !setOpen && !palOpen && !pickOpen &&
			s.sessions[t.ID] != nil && s.sessions[t.ID].rxInit().editingQueueID.Peek() != "":
			s.cancelEditQueued(s.sessions[t.ID])
		case inChat && found && !imgOpen && !setOpen && !palOpen && !pickOpen &&
			!confOpen && !rx.handoffOpen.Peek() && !rx.reviewOpen.Peek() &&
			!rx.modelPopOpen.Peek() && !rx.effortPopOpen.Peek() && !rx.speedPopOpen.Peek() &&
			!rx.composerPermMenuOpen.Peek() && !rx.composerSpeedMenu.Peek():
			if activeRun, hasActive := s.active(t.ID); hasActive && (activeRun.State == domain.Running || activeRun.State == domain.Dispatching) {
				s.changeRun("run.cancel", activeRun.ID)
			}
		}
	})

	cycleSubagent := func(delta int) {
		if rx.browserFullTabID.Peek() != 0 {
			return
		}
		t, found := s.current()
		if found && rx.subagentPanelOpen.Peek() && !rx.settings.Peek() && !rx.paletteOpen.Peek() && !rx.pickerOpen.Peek() && !rx.imageViewerOpen.Peek() {
			s.cycleSubagentPanelTab(t, delta)
		}
	}
	ui.Shortcut(ui.Cmd, ui.KeyBracketLeft, func() { cycleSubagent(-1) })
	ui.Shortcut(ui.Cmd, ui.KeyBracketRight, func() { cycleSubagent(1) })

	ui.Shortcut(ui.Cmd, ui.KeyM, func() {
		if rx.browserFullTabID.Peek() != 0 || rx.cliMode.Peek() || rx.workbenchMode.Peek() != workbenchSessions ||
			rx.settings.Peek() || rx.paletteOpen.Peek() || rx.pickerOpen.Peek() ||
			rx.needsConfirm.Peek() || rx.handoffOpen.Peek() || rx.reviewOpen.Peek() {
			return
		}
		t, found := s.current()
		if rx.composingNew.Peek() {
			if rx.connected.Peek() && len(s.availableRuntimes()) > 0 {
				next := !rx.newModelPopOpen.Peek()
				s.setNewModelPopOpen(next)
				if next {
					s.prepareFullModelPicker(true, s.newRuntime)
				}
			}
		} else if found && t.Role != "reviewer" {
			_, running := s.active(t.ID)
			if rx.connected.Peek() && !running {
				next := !rx.modelPopOpen.Peek()
				s.setModelPopOpen(next)
				if next {
					s.prepareFullModelPicker(t.TaskID == "", t.Runtime)
				}
			}
		}
	})

	ui.Shortcut(ui.Cmd, ui.KeyE, func() {
		if rx.browserFullTabID.Peek() != 0 || rx.cliMode.Peek() || rx.workbenchMode.Peek() != workbenchSessions {
			return
		}
		t, found := s.current()
		if !found || rx.settings.Peek() || rx.composingNew.Peek() || rx.needsConfirm.Peek() || rx.paletteOpen.Peek() || rx.pickerOpen.Peek() {
			return
		}
		if s.isSettled(t.ID) {
			s.unarchiveThread(t)
		} else {
			s.confirmArchiveThread(t)
		}
	})

	narrow := ui.NewMemo(func() bool {
		return c.Size().Get().Width < atelierCompactShellThreshold
	})
	settingsNarrow := ui.NewMemo(func() bool {
		return c.Size().Get().Width < 840
	})

	root := ui.Column().Style(
		style.Width(style.Fill),
		style.Height(style.Fill),
		style.TextColor(func() style.Color { return s.pal().Text }),
	)
	root.ObserveInput(func(ev ui.InputEvent) {
		if ev.Button == 0 {
			switch ev.Kind {
			case ui.InputPointerDown:
				if !s.primaryPointerDown {
					s.primaryPointerDown = true
					s.syncBrowserFastInput()
				}
			case ui.InputPointerUp:
				if s.primaryPointerDown {
					s.primaryPointerDown = false
					s.syncBrowserFastInput()
				}
			}
		}
	})

	root.Children(func() {
		ui.Show(func() bool { return rx.browserFullTabID.Get() != 0 }, func() {
			ui.Shortcut(0, ui.KeyF11, func() {
				s.leaveBrowserFullscreen(true)
				s.setBrowserFullTabID(s.browserFull.tabID)
			})
			ui.Shortcut(0, ui.KeyEscape, func() {
				t, found := s.current()
				if s.handleBrowserOverlayEscape(t, found) {
					return
				}
				s.leaveBrowserFullscreen(true)
				s.setBrowserFullTabID(s.browserFull.tabID)
			})
			ui.DynamicOn(rx.browserFullTabID.Get, func(tabID uint64) {
				if tabID == 0 {
					return
				}
				full := s.browserFull
				if full.tabID == 0 || full.view == nil {
					return
				}
				t, found := s.current()
				if !found || t.ID != full.threadID {
					return
				}
				s.browser(t, full.view)
			})
		}, func() {
			ui.Show(func() bool { return !rx.starting.Get() }, func() {
				s.renderWorkbenchBackdrop()
				// Do NOT wrap atelier-shell-root in an offscreen .Cache() during themeWave:
				//  1. Each L1 shell background (topbar, sidebar, main island, right island) already
				//     holds its own persistent .Cache() texture, so themeWave frames reuse them directly
				//     with zero coordinate shifts and zero extra redraws when the wave finishes.
				//  2. Live Liquid Glass descendants (floating composer dock, hanging task progress pill,
				//     open plan sheet) MUST sample the real workbench-backdrop beneath the shell; an
				//     isolated shell offscreen bitmap blinds their backdrop sampler to the wallpaper and
				//     causes a jarring second re-render pop (10-25 RGB) the frame themeWave ends.
				//  3. Keeps native subpixel text rendering uniform across Windows without a grayscale-AA
				//     switch when themeWave settles.
				shellWrap := ui.Column().Key("atelier-shell-root").Style(
					style.Width(style.Fill),
					style.Height(style.Fill),
					style.MinWidth(0),
					style.MinHeight(0),
				)
				shellWrap.Children(func() {
					ui.Show(narrow.Get, func() {
						s.header(true)
						s.compactLayout()
					}, func() {
						s.atelierShell()
					})
				})
				ui.Show(rx.settings.Get, func() {
					s.settingsView(settingsNarrow.Get)
				})
				s.dialogs()
				s.commandPalette()
				s.handoffDialog()
				s.reviewDialog()
				s.imageViewerOverlay()
				s.renderTopToast()
			})
			// Mounted last so the startup overlay fades out cleanly over the revealed shell.
			s.renderStartup()
		})
	})
}

func (s *desktop) mainArea(withSidebar bool) {
	c := ui.Current()
	rx := s.rxInit()
	winSize := c.Size()

	ui.Column().Style(
		style.Width(style.Fill),
		style.Height(style.Fill),
		style.MinWidth(0),
		style.MinHeight(0),
		style.Background(func() style.Color {
			p := s.pal()
			if p.Nebula {
				return style.Transparent
			}
			return p.Canvas
		}),
	).Children(func() {
		s.header(!withSidebar)

		ui.Column().Style(
			style.Grow(1),
			style.Width(style.Fill),
			style.MinWidth(0),
			style.MinHeight(0),
		).Children(func() {
			ui.Show(rx.composingNew.Get, s.newSessionCanvas, func() {
				ui.Show(func() bool { return rx.workbenchMode.Get() != "" }, func() {
					s.renderWorkbenchModeStage(func() float32 { return 1 })
				}, func() {
					// Right Workspace Inspector (session-scoped, smooth slide open/close + draggable split when settled)
					topWorkArea := func() {
						wsWrap := ui.Row().Key("ws-panel-stage").Style(
							style.Grow(1), style.Width(style.Fill), style.Height(style.Fill),
							style.MinWidth(0), style.MinHeight(0),
						)
						wsOpen := ui.NewMemo(func() bool {
							_, found := s.currentReactive()
							return rx.showWorkspace.Get() && found
						})
						wsProg := panelRevealAnim(wsOpen.Get, s.reduceMotion, rx.panelResetRev.Get)
						type wsStageMode int
						const (
							wsStageClosed wsStageMode = iota
							wsStageAnim
							wsStageSplit
						)
						wsMode := ui.NewMemo(func() wsStageMode {
							_, found := s.currentReactive()
							if !found {
								return wsStageClosed
							}
							prog := clampF32(wsProg.Get(), 0, 1)
							if wsOpen.Get() && prog >= 0.995 {
								return wsStageSplit
							}
							if prog > 0.005 {
								return wsStageAnim
							}
							return wsStageClosed
						})
						wsTargetW := func() float32 {
							availW := winSize.Get().Width
							if withSidebar {
								availW = max(availW-rx.sidebarW.Get(), 420)
							}
							return clampF32(availW*(1-rx.mainPct.Get()/100), 280, max(320, availW*0.62))
						}
						wsWrap.Children(func() {
							ui.DynamicOn(wsMode.Get, func(mode wsStageMode) {
								switch mode {
								case wsStageSplit:
									ui.SplitPercent(rx.mainPct,
										s.conversation,
										func() { s.workspace(func() bool { return false }) },
									).Key("workspace-split").Style(
										style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Height(style.Fill),
									)
								case wsStageAnim:
									ui.Column().Key("conv-anim-slot").Style(
										style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
									).Children(s.conversation)
									ui.Box().Key("ws-anim-slot").Style(
										style.Width(func() float32 { return wsTargetW() * clampF32(wsProg.Get(), 0, 1) }),
										style.Height(style.Fill), style.MinHeight(0),
										style.Overflow(style.Clip), style.NoShrink(true),
									).Children(func() {
										ui.Box().Style(
											style.Width(wsTargetW),
											style.Height(style.Fill),
											style.MinHeight(0),
											ui.LivePose(func() style.Transform {
												return style.Transform{X: (1 - clampF32(wsProg.Get(), 0, 1)) * 24}
											}),
										).Children(func() {
											s.workspace(func() bool { return true })
										})
									})
								default:
									s.conversation()
								}
							})
						})
					}

					// Bottom Terminal / Verification Drawer (session-scoped, GPU-composited slide + draggable split when settled)
					renderWork := func() {
						chkWrap := ui.Column().Key("checks-panel-stage").Style(
							style.Grow(1), style.Width(style.Fill), style.Height(style.Fill),
							style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip),
						)
						chkResize := newHostResizeTracker(chkWrap)
						chkOpen := ui.NewMemo(func() bool {
							_, found := s.currentReactive()
							return rx.showChecks.Get() && found
						})
						chkKbd := ui.NewSignal(false)
						ui.Watch(chkOpen.Get, func(open, _ bool) {
							chkKbd.Set(s.syncBottomDrawerOpenState(open))
						})
						availH := ui.NewMemo(func() float32 {
							if sz := chkResize.Size.Get(); sz.Height > 200 {
								return sz.Height
							}
							return max(winSize.Get().Height-56, 360)
						})
						chkTargetH := ui.NewMemo(func() float32 {
							ah := availH.Get()
							minTopH := float32(160)
							maxTopH := max(minTopH, ah-180)
							splitTopH := clampF32(rx.terminalSplit.Get()/100*ah, minTopH, maxTopH)
							return clampF32(ah-splitTopH, 180, max(220, ah*0.65))
						})
						chkCtrl := newFrameAlignedDrawerReveal("classic-checks-drawer", func() drawerLayoutState {
							return drawerLayoutState{
								reveal: drawerRevealOpts{
									Open:         chkOpen.Get(),
									ByKeyboard:   chkKbd.Get(),
									ReduceMotion: s.reduceMotion(),
									StaticExempt: s.themeWaveActive(),
									SlideY:       chkTargetH.Get(),
								},
								window:    winSize.Get(),
								resizeSeq: chkResize.ResizeSeq.Get(),
								resetSeq:  rx.panelResetRev.Get(),
							}
						})
						chkDocked := ui.NewMemo(func() bool {
							sn := chkCtrl.Snap()
							return sn.SettledOpen || (chkOpen.Get() && sn.ReduceMotion)
						})
						ui.Watch(chkDocked.Get, func(docked, _ bool) {
							s.syncBottomDrawerSettledState(docked)
							if !docked {
								s.syncBottomDrag(false)
							}
						})
						ui.Watch(func() bool {
							sn := chkCtrl.Snap()
							return sn.InFlight && !sn.ReduceMotion
						}, func(inFlight, _ bool) {
							s.bottomDrawerInFlight = inFlight
						})
						ui.Watch(chkResize.Size.Get, func(sz, _ ui.Size) {
							s.bottomDrawerAvailW = sz.Width
						})
						ui.OnCleanup(func() {
							s.bottomDrawerInFlight = false
							s.bottomDrawerAvailW = 0
						})

						chkWrap.Children(func() {
							ui.Column().Key("classic-conv-slot").Style(
								style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip),
							).Children(topWorkArea)
							ui.Show(func() bool {
								_, found := s.currentReactive()
								return chkCtrl.Snap().Mounted && found
							}, func() {
								slot := ui.Box().Key("classic-gitlog-slot").Style(
									style.Width(style.Fill),
									style.MinWidth(0),
									style.MinHeight(0),
									style.NoShrink(true),
									style.Overflow(style.Clip),
									style.Height(func() float32 {
										sn := chkCtrl.Snap()
										h := chkTargetH.Get()
										if !sn.ReduceMotion && !chkDocked.Get() {
											h *= sn.Progress
										}
										if h < 0 {
											return 0
										}
										return h
									}),
									ui.LiveOpacity(func() float32 {
										return chkCtrl.Snap().Opacity
									}),
								).IgnoreInput(func() bool {
									return !chkCtrl.Snap().Open
								})
								slot.Children(func() {
									inner := ui.Box().Key("classic-gitlog-inner").Style(
										style.Position(style.Absolute),
										style.Top(0), style.Left(0), style.Right(0),
										style.Height(chkTargetH.Get),
										style.MinWidth(0),
										style.Overflow(style.Clip),
									)
									inner.Children(func() {
										s.bottom(false)
									})
									ui.Show(chkDocked.Get, func() {
										s.atelierBottomResizeHandle(
											func() float32 { return availH.Get() - chkTargetH.Get() },
											availH.Get,
											func() float32 { return 160 },
											func() float32 { return max(float32(160), availH.Get()-180) },
											func() float32 {
												minPct, _ := atelierTerminalSplitBounds(availH.Get())
												return minPct
											},
											func() float32 {
												_, maxPct := atelierTerminalSplitBounds(availH.Get())
												return maxPct
											},
										)
									})
								})
							})
						})
					}

					// Right / Bottom Floating Subagent Side Panel (session-scoped, smooth non-reflow slide)
					compactSub := ui.NewMemo(func() bool {
						return winSize.Get().Width < 1100
					})
					subOpen := ui.NewMemo(func() bool {
						_, found := s.currentReactive()
						return rx.subagentPanelOpen.Get() && found
					})

					stage := ui.Column().Key("sub-panel-stage").Style(
						style.Grow(1), style.Width(style.Fill), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
						style.Dynamic(func() style.Attr {
							if compactSub.Get() {
								return style.Of(style.Direction(style.Vertical), style.Overflow(style.Clip))
							}
							return style.Direction(style.Horizontal)
						}),
					)
					stage.Children(func() {
						// Keep the conversation and Git log mounted at the subagent docking breakpoint.
						ui.Column().Key("work-main-col").Style(
							style.Grow(1), style.MinWidth(0), style.MinHeight(0),
							style.Dynamic(func() style.Attr {
								if compactSub.Get() {
									return style.Width(style.Fill)
								}
								return style.Height(style.Fill)
							}),
						).Children(renderWork)
						ui.Show(compactSub.Get, func() {
							drawerH := ui.NewMemo(func() float32 {
								return clampF32(winSize.Get().Height*0.48, 260, 440)
							})
							subResize := newHostResizeTracker(stage)
							var seenSubResize, seenSubReset uint64
							subBotCtrl := newDrawerReveal("classic-sub-bottom-drawer", func() drawerRevealOpts {
								rSeq := subResize.ResizeSeq.Get()
								resized := rSeq != seenSubResize
								seenSubResize = rSeq
								pSeq := rx.panelResetRev.Get()
								resetNow := pSeq != seenSubReset
								seenSubReset = pSeq
								return drawerRevealOpts{
									Open:         subOpen.Get(),
									ByKeyboard:   false,
									ReduceMotion: s.reduceMotion(),
									ResetNow:     resetNow,
									StaticExempt: s.themeWaveActive() || resized,
									SlideX:       0,
									SlideY:       drawerH.Get(),
								}
							})
							subBotMode := ui.NewMemo(func() int {
								_, found := s.currentReactive()
								if !found {
									return 0
								}
								sn := subBotCtrl.Snap()
								if sn.SettledOpen || (subOpen.Get() && sn.ReduceMotion) {
									return 2
								}
								if sn.Mounted {
									return 1
								}
								return 0
							})
							ui.DynamicOn(subBotMode.Get, func(mode int) {
								switch mode {
								case 2:
									slot := ui.Box().Key("sub-panel-slot").Style(
										style.Width(style.Fill),
										style.Height(drawerH.Get),
										style.Overflow(style.Clip),
										style.NoShrink(true),
										style.Background(func() style.Color { return s.pal().PanelOpaque }),
										ui.LiveOpacity(func() float32 { return subBotCtrl.Snap().Opacity }),
									)
									slot.Children(func() {
										s.subagentPanel(true)
									})
								case 1:
									sheet := ui.Box().Key("sub-panel-sheet").Style(
										style.Position(style.Absolute),
										style.Bottom(0), style.Left(0), style.Right(0),
										style.Height(drawerH.Get),
										style.Overflow(style.Clip),
										style.Background(func() style.Color { return s.pal().PanelOpaque }),
										style.ZIndex(2),
										style.Shadow(func() style.BoxShadow {
											return style.BoxShadow{
												X: 0, Y: -8, Blur: 20, Spread: 0,
												Color: style.RGBA(0, 0, 0, 0.14*subBotCtrl.Snap().Progress),
											}
										}),
										ui.LivePose(func() style.Transform {
											return style.Transform{Y: subBotCtrl.Snap().TranslateY}
										}),
										ui.LiveOpacity(func() float32 {
											return subBotCtrl.Snap().Opacity
										}),
									).IgnoreInput(func() bool {
										return !subBotCtrl.Snap().Open
									})
									sheet.Children(func() {
										s.subagentPanel(true)
									})
								}
							})
						}, func() {
							subProg := panelRevealAnim(subOpen.Get, s.reduceMotion, rx.panelResetRev.Get)
							ui.Show(func() bool {
								_, found := s.currentReactive()
								return subProg.Get() > 0.005 && found
							}, func() {
								const panelW = float32(438)
								ui.Box().Key("sub-panel-slot").Style(
									style.Width(func() float32 { return panelW * clampF32(subProg.Get(), 0, 1) }),
									style.Height(style.Fill), style.MinHeight(0),
									style.Overflow(style.Clip), style.NoShrink(true),
								).Children(func() {
									ui.Box().Style(
										style.Width(panelW),
										style.Height(style.Fill),
										style.MinHeight(0),
										ui.LiveOpacity(func() float32 { return clampF32(subProg.Get()*1.15, 0, 1) }),
										ui.LivePose(func() style.Transform {
											return style.Transform{X: (1 - clampF32(subProg.Get(), 0, 1)) * 26}
										}),
									).Children(func() {
										s.subagentPanel(false)
									})
								})
							})
						})
					})
				})
			})
		})
	})
}

// noticeBar is kept as a zero-height legacy drain hook: all notices and
// connection alerts now render exclusively via the unified top drop-down
// toast overlay in renderTopToast so layout never shifts.
func (s *desktop) noticeBar() {
	s.drainLegacyNotice()
}

func (s *desktop) header(fullWidth bool) {
	c := ui.Current()
	rx := s.rxInit()
	titleBar := c.TitleBar()
	winSize := c.Size()
	showWinControls := s.useCustomWindowsCaption()
	narrow := ui.NewMemo(func() bool {
		return winSize.Get().Width < atelierCompactShellThreshold
	})

	ui.Row().Style(
		style.Gap(8),
		style.Align(style.Center),
		style.NoShrink(true),
		style.BorderWidth(0, 0, 1, 0),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			bar := titleBar.Get()
			headerH := max(bar.Height, 48)
			topPad := float32(0)
			if p.Spring {
				topPad = 3
				headerH = max(headerH, 50)
			}
			leftPad := float32(18)
			if fullWidth && bar.Left > 0 {
				leftPad = max(leftPad, bar.Left+12)
			}
			rightPad := float32(14)
			if showWinControls {
				rightPad = 8
			} else if bar.Right > 0 {
				rightPad = max(rightPad, bar.Right+10)
			}
			return style.Of(
				style.Height(headerH),
				style.Padding(topPad, rightPad, 0, leftPad),
				style.Background(p.Toolbar),
				style.BorderColor(p.ToolbarBorder),
			)
		}),
	).DragWindow().Children(func() {
		ui.Show(func() bool { return fullWidth && rx.sidebarHidden.Get() }, func() {
			sidebarIconBtn(s.pal, "expand-sidebar", s.trSig("Show sidebar"), "mod+b", kubai.PanelLeft(), false, false).
				OnClick(func() { s.setSidebarHidden(false) })
		})

		ui.Show(rx.composingNew.Get, func() {
			ui.DynamicOn(func() string {
				proj := s.projectForReactive(rx.project.Get())
				return proj.ID + "|" + proj.Name
			}, func(_ string) {
				proj := s.projectFor(rx.project.Peek())
				if proj.Name == "" {
					return
				}
				projectBadge(proj, func() bool { return s.pal().Dark }, 21)
				ui.Text(proj.Name).Style(
					style.FontSize(13), style.FontWeight(540),
					style.TextColor(func() style.Color { return s.pal().TextMuted }),
					style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(160),
				)
				ui.Icon(kubai.ChevronRight()).Style(
					style.FontSize(12.5),
					style.TextColor(func() style.Color { return s.pal().TextSubtle }),
					style.NoShrink(true),
				)
			})
			ui.Text(s.trSig("New session")).Style(
				style.FontSize(13.5), style.FontWeight(620),
				style.TextColor(func() style.Color { return s.pal().Text }),
				style.SingleLine(true),
			)
		}, func() {
			ui.Show(func() bool {
				_, found := s.currentReactive()
				return found
			}, func() {
				ui.DynamicOn(func() string {
					t, ok := s.currentReactive()
					if !ok {
						return ""
					}
					proj := s.projectForReactive(t.ProjectID)
					return proj.ID + "|" + proj.Name
				}, func(_ string) {
					t, ok := s.current()
					if !ok {
						return
					}
					proj := s.projectFor(t.ProjectID)
					projectBadge(proj, func() bool { return s.pal().Dark }, 21)
				})
				ui.Text(func() string {
					t, ok := s.currentReactive()
					if !ok {
						return ""
					}
					return s.projectForReactive(t.ProjectID).Name
				}).Style(
					style.FontSize(13), style.FontWeight(540),
					style.TextColor(func() style.Color { return s.pal().TextMuted }),
					style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(150),
				)
				ui.Icon(kubai.ChevronRight()).Style(
					style.FontSize(12.5),
					style.TextColor(func() style.Color { return s.pal().TextSubtle }),
					style.NoShrink(true),
				)
				ui.Text(func() string {
					t, ok := s.currentReactive()
					if !ok {
						return ""
					}
					return t.Title
				}).Style(
					style.FontSize(13.5), style.FontWeight(620),
					style.TextColor(func() style.Color { return s.pal().Text }),
					style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
				)

				ui.Show(func() bool { return winSize.Get().Width >= 1040 }, func() {
					ui.Row().Style(
						style.Height(22), style.Padding(0, 7), style.Gap(4), style.Radius(6),
						style.Align(style.Center), style.NoShrink(true),
						style.Background(func() style.Color { return s.pal().Surface }),
						style.BorderWidth(1),
						style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
						style.Margin(0, 0, 0, 2),
					).Children(func() {
						ui.Icon(func() *ui.SVG {
							t, ok := s.currentReactive()
							if !ok {
								return kubai.Folder()
							}
							if displayThreadBranch(t, s.projectForReactive(t.ProjectID)) == "" {
								return kubai.Folder()
							}
							return kubai.GitBranch()
						}).Style(
							style.FontSize(10.5),
							style.TextColor(func() style.Color { return s.pal().IconMuted }),
							style.NoShrink(true),
						)
						ui.Text(func() string {
							_ = rx.language.Get()
							t, ok := s.currentReactive()
							if !ok {
								return s.tr("Local folder")
							}
							if lbl := displayThreadBranch(t, s.projectForReactive(t.ProjectID)); lbl != "" {
								return lbl
							}
							return s.tr("Local folder")
						}).Style(
							style.FontSize(11), style.FontWeight(500),
							style.TextColor(func() style.Color { return s.pal().TextMuted }),
							style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(120),
						)
					})
				})

				ui.Show(func() bool { return winSize.Get().Width >= 900 }, func() {
					type sandboxBadge struct{ label, tooltip string }
					ui.DynamicOn(func() sandboxBadge {
						_ = rx.settingsRev.Get()
						_ = rx.sandboxRev.Get()
						_ = rx.language.Get()
						t, ok := s.currentReactive()
						if !ok {
							return sandboxBadge{}
						}
						dir := firstNonEmptyUI(t.Worktree, s.projectForReactive(t.ProjectID).Path)
						return sandboxBadge{s.activeSandboxBadge(dir), s.tr("Agents in this session run inside the OS sandbox")}
					}, func(badge sandboxBadge) {
						if badge.label != "" {
							s.sandboxChip("hdr-sandbox-chip", badge.label, false, badge.tooltip)
						}
					})
				})

				ui.Show(func() bool {
					t, ok := s.currentReactive()
					return ok && t.TaskID != ""
				}, func() {
					ui.DynamicOn(rx.language.Get, func(_ string) {
						display.Tag(s.tr("Worker"), display.TagProps{
							Color: display.TagInfo,
							Size:  ltheme.Small,
							Round: true,
						})
					})
				})
			}, func() {
				ui.Text(s.trSig("Local workbench")).Style(
					style.FontSize(13.5), style.FontWeight(620),
					style.TextColor(func() style.Color { return s.pal().Text }),
				)
			})
		})

		ui.Spacer()

		ui.Show(func() bool {
			t, found := s.currentReactive()
			return found && !rx.composingNew.Get() && s.threadStateReactive(t.ID) == domain.NeedsReconcile
		}, func() {
			statusPill(
				func() string {
					_ = rx.language.Get()
					return s.state(domain.NeedsReconcile)
				},
				func() style.Color { return s.pal().Warning },
				func() style.Color { return s.pal().WarningSurface },
				false,
			)
		})

		s.headerUpdatePill()
		ui.Show(func() bool { return !narrow.Get() }, func() {
			s.headerCLIGUISwitch()
		})
		ui.Show(func() bool { return !narrow.Get() && winSize.Get().Width >= 980 }, func() {
			s.headerQuotaPill()
		})

		ui.Show(func() bool { return !narrow.Get() }, func() {
			showBottomToggle := ui.NewMemo(func() bool {
				_, found := s.currentReactive()
				return found && !rx.composingNew.Get() && rx.workbenchMode.Get() == workbenchSessions
			})
			showRightToggle := ui.NewMemo(func() bool {
				_, wsFound := s.workspaceTargetReactive()
				return wsFound
			})
			const dockSlotW float32 = 56
			dockSlot := ui.Row().Key("hdr-dock-toggles-wrap").Style(
				style.Width(dockSlotW), style.Height(28), style.Gap(4),
				style.Align(style.Center), style.Justify(style.End), style.NoShrink(true),
			)
			headerToggle := func(key string, title func() string, hk string, icon *ui.SVG, active func() bool, onClick func(ui.Element)) ui.Element {
				btn := ui.ButtonBase().Key(key).Label(title).Style(
					style.Width(26), style.Height(26),
					style.Radius(7), style.Align(style.Center), style.Justify(style.Center),
					style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						if active() {
							return style.Of(
								style.Background(p.SurfaceHover),
								style.TextColor(p.Text),
								p.TransitionAttr,
							)
						}
						return style.Of(
							style.Background(style.Transparent),
							style.TextColor(p.TextMuted),
							style.Hover(style.Background(p.SurfaceHover), style.TextColor(p.Text)),
							p.TransitionAttr,
						)
					}),
				)
				btn.Children(func() {
					ui.Icon(icon).Style(style.FontSize(15))
				}).OnClick(func() { onClick(btn) })
				overlay.Tooltip(btn, title, overlay.TooltipProps{Hotkey: hk})
				return btn
			}
			dockSlot.Children(func() {
				ui.Show(showBottomToggle.Get, func() {
					checksBtn := headerToggle("show-checks", s.trSig("Toggle Git log"), "mod+j", kubai.PanelBottom(), rx.showChecks.Get, func(btn ui.Element) {
						s.markBottomDrawerTriggered(btn.FocusVisible(), true)
						if t, ok := s.current(); ok {
							s.toggleBottomDrawer(t)
							s.setShowChecks(s.prefs.ShowChecks)
						}
					})
					ui.Watch(rx.showChecks.Get, func(open, _ bool) {
						if !open {
							s.consumeBottomDrawerRestoreTrigger(checksBtn)
						}
					})
				})
				ui.Show(showRightToggle.Get, func() {
					headerToggle("toggle-workspace", s.trSig("Toggle workspace panel"), "mod+\\", kubai.PanelRight(), rx.showWorkspace.Get, func(_ ui.Element) {
						s.toggleWorkspacePanel()
						s.syncAfterToggleWorkspace()
					})
				})
			})
		})

		ui.Show(func() bool { return narrow.Get() && rx.narrowPage.Get() != 0 }, func() {
			hdrSettingsBtn := sidebarIconBtn(s.pal, "settings-button", s.trSig("Settings"), "mod+,", kubai.Settings(), false, false)
			focusH := syncModalTriggerFocus(hdrSettingsBtn, rx.settings.Get, func() bool {
				return rx.paletteOpen.Peek() || rx.pickerOpen.Peek() || rx.needsConfirm.Peek()
			})
			hdrSettingsBtn.OnClick(func() {
				focusH.Arm(hdrSettingsBtn.FocusVisible())
				s.openSettings(-1, "")
				s.syncAfterOpenSettings()
			})
		})

		if showWinControls {
			s.renderWindowsCaptionControls("hdr-win-ctrl", func() bool {
				return !s.hasModalCoveringTopbar()
			})
		}
	})
}

func (s *desktop) compactLayout() {
	rx := s.rxInit()
	ui.Row().Style(
		style.Padding(8, 14),
		style.Background(func() style.Color { return s.pal().Toolbar }),
		style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
		style.BorderWidth(0, 0, 1, 0),
	).Children(func() {
		ui.DynamicOn(rx.language.Get, func(_ string) {
			glassTabs(s.pal, "compact-tabs", rx.narrowPage, []glassChoice{
				{label: s.tr("Projects"), icon: kubai.Folder()},
				{label: s.tr("Conversation"), icon: kubai.Sparkles()},
				{label: s.tr("Workspace"), icon: kubai.PanelRight()},
			})
		})
	})

	pageKey := ui.NewMemo(func() string {
		np := rx.narrowPage.Get()
		if np == 1 && rx.composingNew.Get() {
			return "compact-page-new-session"
		}
		return fmt.Sprintf("compact-page-%d", np)
	})
	host := ui.Column().Key("compact-page-host").Style(
		style.Grow(1), style.Width(style.Fill), style.Height(style.Fill),
		style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip),
	)
	host.Children(func() {
		page := ui.Column().Key("compact-page-stage").Style(
			style.Width(style.Fill), style.Height(style.Fill),
			style.MinWidth(0), style.MinHeight(0),
		)
		s.applyTabContentReveal(page, "compact-page-motion", pageKey.Get, rx.narrowPage.Get, sidePanelOpenDur, 18, true, s.reduceMotion)
		page.Children(func() {
			s.renderCompactPage()
		})
	})
}

func (s *desktop) renderCompactPage() {
	c := ui.Current()
	rx := s.rxInit()
	ui.DynamicOn(rx.narrowPage.Get, func(np int) {
		switch np {
		case 0:
			s.sidebar(true)
		case 1:
			ui.Show(rx.composingNew.Get, s.newSessionCanvas, func() {
				subOpen := ui.NewMemo(func() bool {
					_, found := s.currentReactive()
					return rx.subagentPanelOpen.Get() && found
				})
				narrowSub := ui.NewMemo(func() bool {
					return c.Size().Get().Width < minConversationPaneWidth+minSubagentPaneWidth
				})
				ui.Show(narrowSub.Get, func() {
					stage := ui.Column().Key("compact-sub-stage").Style(
						style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip),
					)
					drawerH := ui.NewMemo(func() float32 {
						return clampF32(c.Size().Get().Height*0.48, 260, 440)
					})
					subResize := newHostResizeTracker(stage)
					var seenSubResize, seenSubReset uint64
					subBotCtrl := newDrawerReveal("compact-sub-bottom-drawer", func() drawerRevealOpts {
						rSeq := subResize.ResizeSeq.Get()
						resized := rSeq != seenSubResize
						seenSubResize = rSeq
						pSeq := rx.panelResetRev.Get()
						resetNow := pSeq != seenSubReset
						seenSubReset = pSeq
						return drawerRevealOpts{
							Open:         subOpen.Get(),
							ByKeyboard:   false,
							ReduceMotion: s.reduceMotion(),
							ResetNow:     resetNow,
							StaticExempt: s.themeWaveActive() || resized,
							SlideX:       0,
							SlideY:       drawerH.Get(),
						}
					})
					subBotMode := ui.NewMemo(func() int {
						_, found := s.currentReactive()
						if !found {
							return 0
						}
						sn := subBotCtrl.Snap()
						if sn.SettledOpen || (subOpen.Get() && sn.ReduceMotion) {
							return 2
						}
						if sn.Mounted {
							return 1
						}
						return 0
					})
					stage.Children(func() {
						ui.Column().Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0)).Children(s.conversation)
						ui.DynamicOn(subBotMode.Get, func(mode int) {
							switch mode {
							case 2:
								slot := ui.Box().Key("compact-sub-slot").Style(
									style.Width(style.Fill),
									style.Height(drawerH.Get),
									style.Overflow(style.Clip),
									style.NoShrink(true),
									style.Background(func() style.Color { return s.pal().PanelOpaque }),
									style.BorderColor(func() style.Color { return liquidGlassBorder(s.pal()) }),
									style.BorderWidth(1, 0, 0, 0),
									ui.LiveOpacity(func() float32 { return subBotCtrl.Snap().Opacity }),
								)
								slot.Children(func() {
									s.subagentPanel(true)
								})
							case 1:
								sheet := ui.Box().Key("compact-sub-sheet").Style(
									style.Position(style.Absolute),
									style.Bottom(0), style.Left(0), style.Right(0),
									style.Height(drawerH.Get),
									style.Overflow(style.Clip),
									style.Background(func() style.Color { return s.pal().PanelOpaque }),
									style.ZIndex(2),
									style.BorderColor(func() style.Color { return liquidGlassBorder(s.pal()) }),
									style.BorderWidth(1, 0, 0, 0),
									style.Shadow(func() style.BoxShadow {
										return style.BoxShadow{
											X: 0, Y: -8, Blur: 20, Spread: 0,
											Color: style.RGBA(0, 0, 0, 0.14*subBotCtrl.Snap().Progress),
										}
									}),
									ui.LivePose(func() style.Transform {
										return style.Transform{Y: subBotCtrl.Snap().TranslateY}
									}),
									ui.LiveOpacity(func() float32 {
										return subBotCtrl.Snap().Opacity
									}),
								).IgnoreInput(func() bool {
									return !subBotCtrl.Snap().Open
								})
								sheet.Children(func() {
									s.subagentPanel(true)
								})
							}
						})
					})
				}, func() {
					stage := ui.Row().Key("compact-sub-stage").Style(
						style.Grow(1), style.Width(style.Fill), style.Height(style.Fill),
						style.MinWidth(0), style.MinHeight(0),
					)
					subProg := panelRevealAnim(subOpen.Get, s.reduceMotion, rx.panelResetRev.Get)
					stage.Children(func() {
						ui.Column().Style(
							style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
						).Children(s.conversation)
						ui.Show(func() bool {
							_, found := s.currentReactive()
							return subProg.Get() > 0.005 && found
						}, func() {
							const panelW = float32(438)
							ui.Box().Key("compact-sub-slot").Style(
								style.Width(func() float32 { return panelW * clampF32(subProg.Get(), 0, 1) }),
								style.Height(style.Fill), style.MinHeight(0),
								style.Overflow(style.Clip), style.NoShrink(true),
								style.BorderColor(func() style.Color { return liquidGlassBorder(s.pal()) }),
								style.BorderWidth(0, 0, 0, 1),
							).MaterialFunc(func() ui.Material {
								p := s.pal()
								chrome := resolveAtelierChrome(p)
								return wallpaperRightIslandMaterial(p, chrome.RightIslandBg, 0.56, 0.52, 18, s.stageAnimActive())
							}).Children(func() {
								ui.Box().Style(
									style.Width(panelW),
									style.Height(style.Fill),
									style.MinHeight(0),
									ui.LiveOpacity(func() float32 { return clampF32(subProg.Get()*1.15, 0, 1) }),
									ui.LivePose(func() style.Transform {
										return style.Transform{X: (1 - clampF32(subProg.Get(), 0, 1)) * 26}
									}),
								).Children(func() {
									s.subagentPanel(false)
								})
							})
						})
					})
				})
			})
		default:
			ui.Show(func() bool {
				_, found := s.currentReactive()
				return found && !rx.composingNew.Get()
			}, func() {
				ui.Column().Style(style.Grow(1), style.MinHeight(0)).Children(func() {
					s.workspace(func() bool { return false })
					s.bottom(true)
				})
			}, func() {
				s.empty(s.trSig("Choose a session"), s.trSig("Files and changes are tied to the active session."), nil, nil)
			})
		}
	})
}

func (s *desktop) projectFor(id string) domain.Project {
	for _, pr := range s.snapshot.Projects {
		if pr.ID == id {
			return pr
		}
	}
	return domain.Project{}
}

func (s *desktop) projectForReactive(id string) domain.Project {
	for _, pr := range s.rxInit().projects.Get() {
		if pr.ID == id {
			return pr
		}
	}
	return domain.Project{}
}

func (s *desktop) threadStateReactive(id string) domain.State {
	_ = s.rxInit().runsRev.Get()
	return s.threadState(id)
}

func (s *desktop) workspaceTargetReactive() (domain.Thread, bool) {
	rx := s.rxInit()
	t, found := s.currentReactive()
	_ = rx.composingNew.Get()
	_ = rx.workbenchMode.Get()
	_ = rx.cliMode.Get()
	_ = rx.workbenchRev.Get()
	return s.workspaceTarget(t, found)
}

func (s *desktop) sidebar(compact bool) {
	c := ui.Current()
	rx := s.rxInit()
	titleBar := c.TitleBar()

	openNewSession := func() {
		if len(s.snapshot.Projects) == 0 {
			s.pickProject()
			s.setPickerOpen(s.picker.open)
			s.bumpPicker()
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
		if rx.cliMode.Peek() {
			s.openNewCLISession()
			s.bumpWorkbench()
			return
		}
		s.openNewFor(targetProj)
		s.setComposingNew(s.composingNew)
		s.setProject(s.project)
	}

	brandMarkBadge := func() {
		ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			kephalBrandMarkReactive(s.pal, 15)
			ui.Text(buildinfo.ProductName).Style(
				style.FontSize(14), style.FontWeight(700), style.LetterSpacing(-0.2),
				style.TextColor(func() style.Color { return s.pal().Text }),
				style.SingleLine(true), style.NoShrink(true),
			)
		})
	}

	navBackDisabled := func() bool {
		_ = rx.selected.Get()
		_ = rx.workbenchMode.Get()
		_ = rx.cliMode.Get()
		_ = rx.workbenchRev.Get()
		return !s.canNavBack()
	}
	navFwdDisabled := func() bool {
		_ = rx.selected.Get()
		_ = rx.workbenchMode.Get()
		_ = rx.cliMode.Get()
		_ = rx.workbenchRev.Get()
		return !s.canNavForward()
	}

	ui.Show(func() bool { return s.pal().Nebula }, func() {
		s.nebulaSidebar(openNewSession)
	}, func() {
		ui.Column().Style(
			style.Width(style.Fill),
			style.Height(style.Fill),
			style.MinHeight(0),
			style.Background(func() style.Color { return s.pal().Sidebar }),
			style.BorderColor(func() style.Color { return s.pal().SidebarBorder }),
			style.BorderWidth(0, 1, 0, 0),
		).Children(func() {
			if !compact {
				hdr := ui.Row().Style(
					style.Gap(6), style.Align(style.Center), style.NoShrink(true),
					style.Dynamic(func() style.Attr {
						bar := titleBar.Get()
						headerH := max(bar.Height, 48)
						leftPad := float32(12)
						if bar.Left > 0 {
							leftPad = max(leftPad, bar.Left+10)
						}
						attrs := []style.Attr{
							style.Height(headerH),
							style.Padding(0, 8, 0, leftPad),
						}
						if bar.Left == 0 {
							attrs = append(attrs, style.BorderWidth(0, 0, 1, 0), style.BorderColor(s.pal().SidebarBorder))
						}
						return style.Of(attrs...)
					}),
				).DragWindow()
				hdr.Children(func() {
					ui.Show(func() bool { return titleBar.Get().Left > 0 }, func() {
						// macOS titlebar: [traffic lights] [|] [A] Kephal   ← →
						sidebarIconBtn(s.pal, "collapse-sidebar", s.trSig("Hide sidebar"), "mod+b", kubai.PanelLeft(), false, false).
							OnClick(func() { s.setSidebarHidden(true) })
						brandMarkBadge()
						ui.Spacer()
						ui.Row().Style(style.Gap(1), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							sidebarIconBtn(s.pal, "nav-back", s.trSig("Back"), "", kubai.ArrowLeft(), false, navBackDisabled).
								OnClick(func() {
									s.navBack()
									s.syncAfterSelectThread()
									s.bumpWorkbench()
								})
							sidebarIconBtn(s.pal, "nav-forward", s.trSig("Forward"), "", kubai.ArrowRight(), false, navFwdDisabled).
								OnClick(func() {
									s.navForward()
									s.syncAfterSelectThread()
								})
						})
					}, func() {
						brandMarkBadge()
						ui.Spacer()
						ui.Row().Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							sidebarIconBtn(s.pal, "nav-back", s.trSig("Back"), "", kubai.ArrowLeft(), false, navBackDisabled).
								OnClick(func() {
									s.navBack()
									s.syncAfterSelectThread()
									s.bumpWorkbench()
								})
							sidebarIconBtn(s.pal, "nav-forward", s.trSig("Forward"), "", kubai.ArrowRight(), false, navFwdDisabled).
								OnClick(func() {
									s.navForward()
									s.syncAfterSelectThread()
								})
							sidebarIconBtn(s.pal, "collapse-sidebar", s.trSig("Hide sidebar"), "mod+b", kubai.PanelLeft(), false, false).
								OnClick(func() { s.setSidebarHidden(true) })
						})
					})
				})
			}

			// Recessed elevated Search capsule + compact Filter / Add Project / New Session row
			ui.Column().Style(
				style.Gap(6), style.NoShrink(true),
				style.Padding(func() style.Edges {
					top := float32(10)
					if !compact && titleBar.Get().Left > 0 {
						top = 4
					}
					return style.Pad(top, 10, 6, 10)
				}),
			).Children(func() {
				ui.Row().Style(style.Height(32), style.Gap(5), style.Align(style.Center)).Children(func() {
					searchRow := ui.Row().Style(
						style.Grow(1), style.MinWidth(0), style.Height(30),
						style.Padding(0, 6, 0, 8), style.Gap(6), style.Align(style.Center),
					)
					styleGlassField(searchRow, s.pal, nil)
					searchRow.Children(func() {
						ui.Icon(kubai.Search()).Style(
							style.FontSize(13),
							style.TextColor(func() style.Color { return s.pal().IconMuted }),
							style.NoShrink(true),
						)
						in := glassTextInput(s.pal, rx.search).Placeholder(s.trSig("Search"))
						in.Key("sidebar-search").Label(s.trSig("Search sessions")).FocusRing(false).Style(
							style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
							style.Grow(1), style.MinWidth(0), style.FontSize(12.5),
							style.TextColor(func() style.Color { return s.pal().Text }),
						)
						ui.Watch(rx.searchFocusRev.Get, func(rev, _ uint64) {
							if rev > 0 || s.searchFocus {
								s.searchFocus = false
								in.Focus()
							}
						})
						ui.Show(func() bool { return rx.search.Get() != "" }, func() {
							clr := ui.ButtonBase().Key("clear-search").Label(s.trSig("Clear search")).Style(
								style.Width(18), style.Height(18),
								style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
								style.NoShrink(true), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.Hover(style.Background(p.SurfaceHover)),
										searchControlSwapTransition(p, s.reduceMotion(), s.themeWaveActive()),
									)
								}),
							)
							clr.Children(func() {
								ui.Icon(kubai.X()).Style(
									style.FontSize(11.5),
									style.TextColor(func() style.Color { return s.pal().TextMuted }),
								)
							}).OnClick(func() {
								s.setSearch("")
								s.requestSearchFocus()
							})
						}, func() {
							ui.Row().Key("search-kbd-hint").Style(
								style.Height(18), style.Padding(0, 5), style.Radius(5),
								style.Align(style.Center), style.NoShrink(true),
								style.BorderWidth(1),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									return style.Of(
										style.Background(p.Surface),
										style.BorderColor(p.BorderSubtle),
										searchControlSwapTransition(p, s.reduceMotion(), s.themeWaveActive()),
									)
								}),
							).Children(func() {
								ui.Text(shortcut("K")).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(9.5),
									style.TextColor(func() style.Color { return s.pal().TextSubtle }),
									style.SingleLine(true),
								)
							})
						})
					})

					ui.Row().Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						hasProjects := ui.NewMemo(func() bool {
							return len(rx.projects.Get()) > 0
						})
						ui.Show(hasProjects.Get, func() {
							s.sidebarProjectFilterPopover()
						})
						addProjBtn := sidebarIconBtn(
							s.pal,
							"add-project",
							func() string {
								_ = rx.language.Get()
								if hasProjects.Get() {
									return s.tr("Add project")
								}
								return s.tr("Open project")
							},
							"",
							kubai.FolderPlus(),
							false,
							func() bool { return !rx.connected.Get() },
						)
						addFocus := syncModalTriggerFocus(addProjBtn, rx.pickerOpen.Get, func() bool {
							return rx.settings.Peek() || rx.paletteOpen.Peek()
						})
						addProjBtn.OnClick(func() {
							addFocus.Arm(addProjBtn.FocusVisible())
							s.pickProject()
							s.setPickerOpen(s.picker.open)
							s.bumpPicker()
						})
						sidebarIconBtn(
							s.pal,
							"new-session",
							s.trSig("New session"),
							"mod+n",
							kubai.SquarePen(),
							rx.composingNew.Get,
							func() bool { return !rx.connected.Get() || !hasProjects.Get() },
						).OnClick(openNewSession)
					})
				})
			})

			s.sidebarModeNav()

			ui.Show(rx.cliMode.Get, func() {
				s.sidebarCLIWorkspaceBody()
			}, func() {
				type inboxSplit struct {
					hasProjects bool
					hasFilter   bool
					activeCount int
					running     []domain.Thread
					idle        []domain.Thread
				}
				inboxMemo := ui.NewMemoFunc(func() inboxSplit {
					projs := rx.projects.Get()
					_ = rx.threads.Get()
					_ = rx.runsRev.Get()
					_ = rx.filterProject.Get()
					_ = rx.prefsRev.Get()
					_ = rx.archivedRev.Get()
					q := strings.ToLower(strings.TrimSpace(rx.search.Get()))
					actOnly := rx.filterActiveOnly.Get()
					if len(projs) == 0 {
						return inboxSplit{}
					}
					activeThreads, _ := s.splitInboxThreads(q)
					var running, idle []domain.Thread
					for _, th := range activeThreads {
						st := s.threadState(th.ID)
						if st == domain.Running || st == domain.Dispatching {
							running = append(running, th)
						} else {
							idle = append(idle, th)
						}
					}
					return inboxSplit{
						hasProjects: true,
						hasFilter:   q != "" || len(s.activeFilterProjectIDs()) > 0 || actOnly,
						activeCount: len(activeThreads),
						running:     running,
						idle:        idle,
					}
				}, nil)

				ui.ScrollView().Style(
					style.Grow(1), style.MinHeight(0), style.Width(style.Fill),
				).ScrollbarInsets(style.Pad(4, 0, 6, 0)).Children(func() {
					ui.Column().Style(
						style.Width(style.Fill), style.Padding(4, scrollbarGutter, 12, 10), style.Gap(6),
					).Children(func() {
						ui.Show(func() bool { return !inboxMemo.Get().hasProjects }, func() {
							ui.Column().Style(
								style.Padding(20, 14), style.Gap(10), style.Radius(12), style.Align(style.Center),
								style.Background(func() style.Color { return s.pal().SurfaceRaised }),
								style.BorderWidth(1),
								style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
							).Children(func() {
								ui.Box().Style(
									style.Width(36), style.Height(36),
									style.Radius(10), style.Align(style.Center), style.Justify(style.Center),
									style.Background(func() style.Color { return s.pal().AccentSurface }),
									style.BorderWidth(1),
									style.BorderColor(func() style.Color { return s.pal().Accent.Alpha(0.24) }),
								).Children(func() {
									ui.Icon(kubai.FolderPlus()).Style(
										style.FontSize(18),
										style.TextColor(func() style.Color { return s.pal().Accent }),
									)
								})
								ui.Text(s.trSig("No projects yet.")).Style(
									style.FontSize(13), style.FontWeight(580),
									style.TextColor(func() style.Color { return s.pal().Text }),
								)
								ui.Text(s.trSig("Import a local folder or Git repository to start creating sessions.")).Style(
									style.FontSize(12), style.LineHeight(1.45),
									style.TextColor(func() style.Color { return s.pal().TextMuted }),
									style.TextAlign(style.Center),
								)
								lobeBtn(s.pal, "empty-add-project", s.trSig("Open project"), btnOpts{
									Variant:    action.Primary,
									Size:       ltheme.Small,
									Icon:       kubai.FolderPlus(),
									DisabledFn: func() bool { return !rx.connected.Get() },
								}).OnClick(func() {
									s.pickProject()
									s.setPickerOpen(s.picker.open)
									s.bumpPicker()
								})
							})
						}, func() {
							ui.Show(func() bool { return inboxMemo.Get().activeCount == 0 }, func() {
								ui.Show(func() bool { return inboxMemo.Get().hasFilter }, func() {
									ui.DynamicOn(rx.language.Get, func(_ string) {
										display.Empty(display.EmptyProps{
											Icon:  kubai.Search(),
											Title: s.tr("No matching sessions."),
											Action: func() {
												ui.Show(func() bool {
													_ = rx.filterProject.Get()
													_ = rx.prefsRev.Get()
													return len(s.activeFilterProjectIDs()) > 0 || rx.filterActiveOnly.Get() || rx.search.Get() != ""
												}, func() {
													lobeBtn(s.pal, "reset-filters", s.trSig("Clear filters"), btnOpts{
														Variant: action.Default,
														Size:    ltheme.Small,
													}).OnClick(func() {
														s.setSearch("")
														s.setFilterActiveOnly(false)
														s.clearProjectFilter()
														s.syncAfterFilterChange()
													})
												})
											},
										})
									})
								}, func() {
									ui.DynamicOn(rx.language.Get, func(_ string) {
										display.Empty(display.EmptyProps{
											Icon:        kubai.SquarePen(),
											Title:       s.tr("No sessions yet"),
											Description: s.tr("Create a session in the selected project to start working."),
											Action: func() {
												lobeBtn(s.pal, "empty-new-session", s.trSig("New session"), btnOpts{
													Variant:    action.Primary,
													Size:       ltheme.Small,
													Icon:       kubai.SquarePen(),
													DisabledFn: func() bool { return !rx.connected.Get() },
												}).OnClick(func() {
													if len(s.snapshot.Projects) > 0 {
														s.openNewFor(s.snapshot.Projects[0].ID)
														s.setComposingNew(s.composingNew)
														s.setProject(s.project)
													}
												})
											},
										})
									})
								})
							}, func() {
								ui.Show(func() bool { return len(inboxMemo.Get().running) > 0 }, func() {
									ui.Row().Key("sb-hdr-running").Style(
										style.Width(style.Fill), style.Padding(2, 4, 0, 4), style.Align(style.Center),
										style.Dynamic(func() style.Attr {
											return sidebarGroupHeaderTransition(s.pal(), s.reduceMotion())
										}),
									).Children(func() {
										ui.Text(s.trSig("Running")).Style(
											style.FontSize(11), style.FontWeight(580),
											style.TextColor(func() style.Color { return s.pal().TextMuted }),
											style.Grow(1),
										)
										cntEl := ui.Text(func() string {
											return fmt.Sprint(len(inboxMemo.Get().running))
										}).Key("sb-run-cnt").Style(
											style.FontSize(11), style.FontFeatures("tnum"),
											style.TextColor(func() style.Color { return s.pal().TextSubtle }),
											style.SingleLine(true),
										)
										if !s.reduceMotionPeek() && !s.palPeek().InstantTransition {
											cntEl.ContentTransition(ui.ContentTransition{
												Animation: ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut},
											})
										}
									})
									runningIDsMemo := ui.NewMemoFunc(func() []string {
										return threadIDsOf(inboxMemo.Get().running)
									}, slices.Equal)
									ui.For(runningIDsMemo, func(id string) string {
										return id
									}, func(threadID string) {
										if thread, ok := s.thread(threadID); ok {
											s.sidebarRunningCard(s.palPeek(), thread, c.Now())
										}
									})
									ui.Show(func() bool { return len(inboxMemo.Get().idle) > 0 }, func() {
										ui.Row().Key("sb-hdr-sessions").Style(
											style.Width(style.Fill), style.Padding(6, 4, 0, 4), style.Align(style.Center),
											style.Dynamic(func() style.Attr {
												return sidebarGroupHeaderTransition(s.pal(), s.reduceMotion())
											}),
										).Children(func() {
											ui.Text(s.trSig("Sessions")).Style(
												style.FontSize(11), style.FontWeight(580),
												style.TextColor(func() style.Color { return s.pal().TextSubtle }),
												style.Grow(1),
											)
										})
									})
								})
								idleIDsMemo := ui.NewMemoFunc(func() []string {
									return threadIDsOf(inboxMemo.Get().idle)
								}, slices.Equal)
								ui.For(idleIDsMemo, func(id string) string {
									return id
								}, func(threadID string) {
									s.sessionCard(threadID)
								})
							})
						})
					})
				})
			})

			// Balanced sidebar utility dock: Settings on left, quick tools + appearance toggle on right
			ui.Row().Style(
				style.NoShrink(true), style.Height(44),
				style.BorderColor(func() style.Color { return s.pal().SidebarBorder }),
				style.Padding(0, 10), style.Gap(4), style.Align(style.Center),
				style.BorderWidth(1, 0, 0, 0),
			).Children(func() {
				settingsBtn := ui.ButtonBase().Key("settings-button").Label(s.trSig("Settings")).Style(
					style.Height(28), style.Padding(0, 9, 0, 8), style.Gap(6), style.Radius(8),
					style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						return style.Of(
							style.Background(style.Transparent),
							style.TextColor(p.TextMuted),
							style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
							p.TransitionAttr,
						)
					}),
				)
				focusH := syncModalTriggerFocus(settingsBtn, rx.settings.Get, func() bool {
					return rx.paletteOpen.Peek() || rx.pickerOpen.Peek() || rx.needsConfirm.Peek()
				})
				settingsBtn.Children(func() {
					ui.Icon(kubai.Settings()).Style(style.FontSize(14), style.NoShrink(true))
					ui.Text(s.trSig("Settings")).Style(style.FontSize(12), style.FontWeight(520), style.SingleLine(true))
				}).OnClick(func() {
					focusH.Arm(settingsBtn.FocusVisible())
					s.openSettings(-1, "")
					s.syncAfterOpenSettings()
				})
				overlay.Tooltip(settingsBtn, s.trSig("Settings"), overlay.TooltipProps{Hotkey: "mod+comma"})

				ui.Spacer()

				ui.Row().Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					sidebarIconBtn(s.pal, "open-usage-stats", s.trSig("Usage & stats"), "", kubai.BarChart(), false, false).
						OnClick(func() {
							s.openSettings(4, "")
							s.syncAfterOpenSettings()
						})
					sidebarIconBtn(s.pal, "open-palette", s.trSig("Command palette"), "mod+k", kubai.Command(), false, false).
						OnClick(func() {
							s.syncOpenPalette(false)
						})
					sidebarIconBtn(
						s.pal,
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
						false,
						false,
					).OnClick(func() {
						if s.palPeek().Dark {
							s.setAppearancePref("light")
						} else {
							s.setAppearancePref("dark")
						}
					})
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

func layoutKbd(label string, fg, border func() style.Color) {
	ui.Row().Style(
		style.Height(18), style.Padding(0, 5), style.Radius(5),
		style.Align(style.Center), style.NoShrink(true),
		style.BorderWidth(1), style.BorderColor(border),
	).Children(func() {
		ui.Text(label).Style(
			style.Font(defaultCodeFont), style.FontSize(10),
			style.TextColor(fg), style.SingleLine(true),
		)
	})
}

// sidebarProjectFilterPopover renders the searchable project scope filter:
// the trigger icon transforms into the selected project's icon (or stacked icons for multi-select),
// and each row exposes hover Project Settings (⚙) and Pin (📌) controls.
func (s *desktop) sidebarProjectFilterPopover(wide ...bool) {
	c := ui.Current()
	rx := s.rxInit()
	isWide := len(wide) > 0 && wide[0]

	type filterSelState struct {
		ids      []string
		projects []domain.Project
		names    []string
	}
	selState := ui.NewMemoFunc(func() filterSelState {
		_ = rx.projects.Get()
		_ = rx.filterProject.Get()
		_ = rx.prefsRev.Get()
		ids := s.activeFilterProjectIDs()
		projs := make([]domain.Project, 0, len(ids))
		names := make([]string, 0, len(ids))
		for _, id := range ids {
			if pr := s.projectFor(id); pr.ID != "" {
				projs = append(projs, pr)
				names = append(names, pr.Name)
			}
		}
		return filterSelState{ids: ids, projects: projs, names: names}
	}, func(a, b filterSelState) bool {
		return slices.Equal(a.ids, b.ids) && slices.Equal(a.names, b.names)
	})

	hasFilter := func() bool {
		return len(selState.Get().projects) > 0 || rx.filterActiveOnly.Get()
	}

	tip := func() string {
		_ = rx.language.Get()
		st := selState.Get()
		out := s.tr("Filter threads by project")
		if len(st.names) > 0 {
			out += ": " + strings.Join(st.names, ", ")
		}
		if rx.filterActiveOnly.Get() {
			out += " · " + s.tr("Active only")
		}
		return out
	}

	trigger := ui.ButtonBase().Key("sidebar-filter-menu").Label(s.trSig("Filter threads by project"))
	if isWide {
		// Spacious, borderless project-filter trigger (30px height, 13px legible label, zero stacked white box).
		trigger.Style(
			style.Width(style.Fill), style.Height(30),
			style.Padding(0, 7, 0, 7), style.Gap(7), style.Radius(8),
			style.Align(style.Center), style.BorderWidth(1),
			style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				open := rx.filterMenuOpen.Get()
				hasSel := len(selState.Get().projects) > 0
				switch {
				case open:
					return style.Of(
						style.Background(p.SidebarRowHover),
						style.BorderColor(style.Transparent),
						style.TextColor(p.Text),
						p.TransitionAttr,
					)
				case hasSel:
					return style.Of(
						style.Background(p.AccentSurface),
						style.BorderColor(p.AccentFill.Alpha(0.28)),
						style.TextColor(p.Text),
						p.TransitionAttr,
					)
				default:
					return style.Of(
						style.Background(style.Transparent),
						style.BorderColor(style.Transparent),
						style.TextColor(p.TextMuted),
						style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
						p.TransitionAttr,
					)
				}
			}),
		)
		trigger.Children(func() {
			ui.DynamicOn(func() string {
				st := selState.Get()
				return strings.Join(st.ids, ",") + "|" + strings.Join(st.names, ",")
			}, func(_ string) {
				projs := selState.Peek().projects
				switch {
				case len(projs) >= 2:
					ui.Row().Style(style.Align(style.Center), style.NoShrink(true)).Children(func() {
						projectBadge(projs[0], func() bool { return s.pal().Dark }, 16)
						ui.Box().Style(
							style.Margin(0, 0, 0, -5), style.Radius(4.5), style.BorderWidth(1.5),
							style.BorderColor(func() style.Color { return s.pal().Sidebar }),
						).Children(func() {
							projectBadge(projs[1], func() bool { return s.pal().Dark }, 16)
						})
					})
				case len(projs) == 1:
					projectBadge(projs[0], func() bool { return s.pal().Dark }, 16)
				default:
					ui.Icon(kubai.Folder()).Style(
						style.FontSize(14.5),
						style.TextColor(func() style.Color { return s.pal().TextSubtle }),
						style.NoShrink(true),
					)
				}
			})
			ui.Text(func() string {
				_ = rx.language.Get()
				projs := selState.Get().projects
				switch {
				case len(projs) == 1:
					return projs[0].Name
				case len(projs) > 1:
					return fmt.Sprintf(s.tr("%s and %d total"), projs[0].Name, len(projs))
				default:
					return s.tr("All projects")
				}
			}).Style(
				style.FontSize(13), style.FontWeight(580),
				style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
			)
			ui.Text(func() string {
				_ = rx.projects.Get()
				return fmt.Sprintf("%d", len(s.sortedVisibleProjects()))
			}).Style(
				style.FontSize(11.5), style.FontFeatures("tnum"),
				style.TextColor(func() style.Color { return s.pal().TextSubtle.Alpha(0.78) }),
				style.SingleLine(true), style.NoShrink(true),
			)
			ui.Icon(kubai.ChevronsUpDown()).Style(
				style.FontSize(12.5),
				style.TextColor(func() style.Color { return s.pal().TextSubtle }),
				style.NoShrink(true),
			)
		})
	} else {
		trigger.Style(
			style.Width(26), style.Height(26), style.Radius(6),
			style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
			style.Cursor(style.CursorPointer),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				open := rx.filterMenuOpen.Get()
				flt := hasFilter()
				actOnly := rx.filterActiveOnly.Get()
				icCol := p.IconMuted
				if flt || open {
					icCol = p.Text
				}
				if actOnly {
					icCol = p.Accent
				}
				switch {
				case open:
					return style.Of(
						style.Background(p.SidebarRowSelected),
						style.TextColor(icCol),
						p.TransitionAttr,
					)
				case flt:
					return style.Of(
						style.Background(p.AccentSurface),
						style.TextColor(icCol),
						p.TransitionAttr,
					)
				default:
					return style.Of(
						style.Background(style.Transparent),
						style.TextColor(icCol),
						style.Hover(style.Background(p.SidebarRowHover), style.TextColor(p.Text)),
						p.TransitionAttr,
					)
				}
			}),
		)
		trigger.Children(func() {
			ui.DynamicOn(func() string {
				st := selState.Get()
				return strings.Join(st.ids, ",") + "|" + strings.Join(st.names, ",")
			}, func(_ string) {
				projs := selState.Peek().projects
				if len(projs) >= 2 {
					ui.Row().Style(style.Align(style.Center)).Children(func() {
						projectBadge(projs[0], func() bool { return s.pal().Dark }, 14)
						ui.Box().Style(
							style.Margin(0, 0, 0, -5), style.Radius(4), style.BorderWidth(1.5),
							style.BorderColor(func() style.Color { return s.pal().Sidebar }),
						).Children(func() {
							projectBadge(projs[1], func() bool { return s.pal().Dark }, 14)
						})
					})
				} else if len(projs) == 1 {
					projectBadge(projs[0], func() bool { return s.pal().Dark }, 17)
				} else {
					ui.Icon(kubai.ListFilter()).Style(style.FontSize(14.5))
				}
			})
			ui.Show(rx.filterActiveOnly.Get, func() {
				ui.Box().Style(
					style.Position(style.Absolute), style.Top(2), style.Right(2),
					style.Width(5.5), style.Height(5.5), style.Radius(3),
					style.Background(func() style.Color { return s.pal().Accent }),
					style.BorderWidth(1),
					style.BorderColor(func() style.Color { return s.pal().Sidebar }),
				)
			})
		})
	}
	overlay.Tooltip(trigger, tip, overlay.TooltipProps{})

	trigger.OnClick(func() {
		next := !rx.filterMenuOpen.Peek()
		s.setFilterMenuOpen(next)
		if next {
			s.setProjectFilterQuery("")
			s.requestProjectFilterFocus()
		}
	})

	popFocus := syncPopoverFocus(trigger, rx.filterMenuOpen.Get)

	ui.PopoverBase(trigger, rx.filterMenuOpen, func(panel ui.Element) {
		popFocus.TrackPanel(panel)
		panel.Key("sidebar-filter-pop").Style(
			style.Width(284),
			style.Radius(14),
			style.BorderWidth(1),
			style.Overflow(style.Clip),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				rm := s.reduceMotion()
				inst := s.themeWaveActive() || p.InstantTransition
				return style.Of(
					style.BorderColor(liquidGlassBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: liquidGlassShadow(p)}),
					style.TextColor(p.Text),
					panelCornerOpenTransition(motion.Bottom, rm, inst),
				)
			}),
		).MaterialFunc(func() ui.Material {
			return liquidDropdownMaterial(s.pal(), false)
		})

		panel.Children(func() {
			ui.Column().Style(style.Width(style.Fill)).Children(func() {
				// Top search input (ComboboxSearchInput)
				ui.Row().Style(
					style.Width(style.Fill), style.Height(38), style.Padding(0, 10), style.Gap(7),
					style.Align(style.Center),
					style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
					style.BorderWidth(0, 0, 1, 0),
				).Children(func() {
					ui.Icon(kubai.Search()).Style(
						style.FontSize(13.5),
						style.TextColor(func() style.Color { return s.pal().IconMuted }),
						style.NoShrink(true),
					)
					in := glassTextInput(s.pal, rx.projectFilterQuery).Placeholder(s.trSig("Search projects…"))
					in.Key("sidebar-filter-search").Label(s.trSig("Search projects…")).FocusRing(false).AutoFocus().Style(
						style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
						style.Grow(1), style.MinWidth(0), style.FontSize(12.5),
						style.TextColor(func() style.Color { return s.pal().Text }),
					)
					ui.Watch(rx.projectFilterFocusRev.Get, func(rev, _ uint64) {
						if rev > 0 || s.projectFilterFocus {
							s.projectFilterFocus = false
							in.Focus()
						}
					})
					ui.Show(func() bool { return rx.projectFilterQuery.Get() != "" }, func() {
						clr := ui.ButtonBase().Key("sidebar-filter-clear-q").Label(s.trSig("Clear search")).Style(
							style.Width(18), style.Height(18), style.Radius(9),
							style.Align(style.Center), style.Justify(style.Center),
							style.NoShrink(true), style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								return style.Hover(style.Background(settingsGlassHoverBg(s.pal())))
							}),
						)
						clr.Children(func() {
							ui.Icon(kubai.X()).Style(
								style.FontSize(11),
								style.TextColor(func() style.Color { return s.pal().TextMuted }),
							)
						}).OnClick(func() {
							s.setProjectFilterQuery("")
							s.requestProjectFilterFocus()
						})
					}, func() {
						layoutKbd(
							"Esc",
							func() style.Color { return s.pal().TextMuted },
							func() style.Color { return s.pal().BorderStrong },
						)
					})
				})

				// Thread counts per project (reactive without rebuilding project rows)
				projCountsMemo := ui.NewMemoFunc(func() map[string]int {
					threads := rx.threads.Get()
					counts := make(map[string]int, len(rx.projects.Get()))
					for _, th := range threads {
						counts[th.ProjectID]++
					}
					return counts
				}, nil)

				// Scrollable project list (All projects + active projects sorted pinned-first)
				type filterRowItem struct {
					key      string
					isAll    bool
					isDiv    bool
					projID   string
					name     string
					pinned   bool
					iconKind string
					iconName string
					iconText string
					iconCol  string
				}
				type filterListData struct {
					rows     []filterRowItem
					projects map[string]domain.Project
					empty    bool
				}
				filterListMemo := ui.NewMemoFunc(func() filterListData {
					_ = rx.projects.Get()
					_ = rx.language.Get()
					q := strings.ToLower(strings.TrimSpace(rx.projectFilterQuery.Get()))
					visibleProjects := s.sortedVisibleProjects()
					var matched []domain.Project
					projMap := make(map[string]domain.Project, len(visibleProjects))
					for _, pr := range visibleProjects {
						if q == "" || strings.Contains(strings.ToLower(pr.Name+" "+pr.Path), q) {
							matched = append(matched, pr)
							projMap[pr.ID] = pr
						}
					}
					showAllRow := q == "" || strings.Contains(strings.ToLower(s.tr("All projects")+" "+s.tr("Show all projects")+" all projects"), q)
					if !showAllRow && len(matched) == 0 {
						return filterListData{empty: true}
					}
					rows := make([]filterRowItem, 0, len(matched)+2)
					if showAllRow {
						rows = append(rows, filterRowItem{key: "sidebar-filter-all", isAll: true})
						if len(matched) > 0 {
							rows = append(rows, filterRowItem{key: "sidebar-filter-div", isDiv: true})
						}
					}
					for _, pr := range matched {
						it := filterRowItem{
							key:    "sidebar-filter-proj-" + pr.ID,
							projID: pr.ID,
							name:   pr.Name,
							pinned: pr.Pinned,
						}
						if pr.Icon != nil {
							it.iconKind = pr.Icon.Kind
							it.iconName = pr.Icon.Name
							it.iconText = pr.Icon.Text
							it.iconCol = pr.Icon.Color
						}
						rows = append(rows, it)
					}
					return filterListData{rows: rows, projects: projMap}
				}, nil)

				ui.ScrollView().Key("sidebar-filter-list").Style(
					style.MaxHeight(272), style.Width(style.Fill),
				).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
					listCol := ui.Column().Key("sidebar-filter-col").Style(
						style.Width(style.Fill), style.Padding(5, scrollbarGutter, 5, 5), style.Gap(1),
					)
					hlOwned := ui.NewSignal(false)
					hoveredKey := ui.NewSignal("")
					rowEls := make(map[string]ui.Element)

					initData := ui.Untrack(filterListMemo.Get)
					initCount := 0
					for _, r := range initData.rows {
						if !r.isDiv {
							initCount++
						}
					}
					rm0 := s.reduceMotionPeek()
					instant0 := s.themeWaveActivePeek() || s.palPeek().InstantTransition
					stagger := beginMenuStagger(listCol, "sidebar-filter", initCount, rm0, instant0)
					mountVisIdx := 0

					selectedOptionStyle := func(p palette, rowTr style.Attr) style.Attr {
						if !glassIsSolid(p.GlassLevel) && !p.Dark {
							return style.Of(
								style.Background(settingsGlassActivePillBg(p)),
								style.BorderWidth(1),
								style.BorderColor(p.Accent.Alpha(0.32)),
								style.Shadow(style.BoxShadow{X: 0, Y: 1, Blur: 5, Spread: 0, Color: p.PrimaryFill.Alpha(0.10)}),
								rowTr,
							)
						}
						return style.Of(
							style.Background(settingsGlassActivePillBg(p)),
							style.BorderWidth(1),
							style.BorderColor(p.Accent.Alpha(0.32)),
							rowTr,
						)
					}

					listCol.Children(func() {
						ui.Show(func() bool { return filterListMemo.Get().empty }, func() {
							ui.Row().Style(
								style.Width(style.Fill), style.Padding(18, 10),
								style.Align(style.Center), style.Justify(style.Center),
							).Children(func() {
								ui.Text(s.trSig("No matching projects.")).Style(
									style.FontSize(12.5),
									style.TextColor(func() style.Color { return s.pal().TextMuted }),
								)
							})
						}, func() {
							ui.For(func() []filterRowItem {
								return filterListMemo.Get().rows
							}, func(it filterRowItem) string {
								return it.key
							}, func(it filterRowItem) {
								if it.isDiv {
									div := ui.Box().Key(it.key).Style(
										style.Width(style.Fill), style.Height(1), style.Margin(4, 4),
										style.Background(func() style.Color { return s.pal().BorderSubtle }),
									)
									stagger.Apply(div, mountVisIdx, 1)
									return
								}

								if it.isAll {
									allSelected := func() bool { return len(selState.Get().ids) == 0 }
									allHov := ui.NewSignal(false)
									allRow := ui.ButtonBase().Key("sidebar-filter-all").Label(s.trSig("All projects")).Style(
										style.Width(style.Fill), style.Height(30), style.Padding(0, 8), style.Gap(9),
										style.Radius(8), style.Align(style.Center), style.Justify(style.Start),
										style.Cursor(style.CursorPointer),
										style.Dynamic(func() style.Attr {
											p := s.pal()
											rowTr := menuRowReflowTransition(p, s.reduceMotion(), s.themeWaveActive())
											if allSelected() {
												return selectedOptionStyle(p, rowTr)
											}
											return style.Of(
												style.Background(style.Transparent),
												style.BorderWidth(1),
												style.BorderColor(style.Transparent),
												rowTr,
											)
										}),
									)
									allRow.OnHover(func(in bool) {
										allHov.Set(in)
										if in {
											hoveredKey.Set("sidebar-filter-all")
										} else if hoveredKey.Peek() == "sidebar-filter-all" {
											hoveredKey.Set("")
										}
									})
									paintElasticPillFallbackReactive(
										allRow,
										func() bool { return allHov.Get() && !allSelected() },
										hlOwned.Get,
										0,
										func(pt *ui.Painter, pr ui.Rect, alpha float32) {
											paintGlassHoverHighlight(pt, s.palPeek(), pr, 8, alpha)
										},
									)
									stagger.Apply(allRow, mountVisIdx, 1)
									mountVisIdx++
									rowEls["sidebar-filter-all"] = allRow
									ui.OnCleanup(func() {
										if rowEls["sidebar-filter-all"] == allRow {
											delete(rowEls, "sidebar-filter-all")
										}
									})
									allRow.Children(func() {
										ui.Icon(kubai.Layers()).Style(
											style.FontSize(14),
											style.TextColor(func() style.Color { return s.pal().IconMuted }),
											style.NoShrink(true),
										)
										ui.Text(func() string {
											_ = rx.language.Get()
											if s.pal().Nebula {
												return s.tr("Show all projects")
											}
											return s.tr("All projects")
										}).Style(
											style.FontSize(12.5), style.FontWeight(480),
											style.TextColor(func() style.Color { return s.pal().Text }),
											style.SingleLine(true), style.Grow(1), style.MinWidth(0),
										)
										ui.Text(func() string {
											return fmt.Sprintf("%d", len(rx.threads.Get()))
										}).Style(
											style.FontSize(11), style.FontFeatures("tnum"),
											style.TextColor(func() style.Color { return s.pal().TextSubtle }),
											style.SingleLine(true), style.NoShrink(true),
										)
									}).OnClick(func() {
										s.clearProjectFilter()
										s.syncAfterFilterChange()
										s.setFilterMenuOpen(false)
									})
									return
								}

								proj := filterListMemo.Peek().projects[it.projID]
								if proj.ID == "" {
									proj = s.projectFor(it.projID)
								}
								rowKey := it.key
								isSelected := func() bool {
									_ = selState.Get()
									return s.isProjectFiltered(proj.ID)
								}
								rowHov := ui.NewSignal(false)
								actionClicked := false

								row := ui.ButtonBase().Key(rowKey).Label(func() string {
									_ = rx.language.Get()
									return s.tr("Filter by project") + ": " + proj.Name
								}).Style(
									style.Width(style.Fill), style.Height(30), style.Padding(0, 6, 0, 8), style.Gap(8),
									style.Radius(8), style.Align(style.Center), style.Justify(style.Start),
									style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										p := s.pal()
										rowTr := menuRowReflowTransition(p, s.reduceMotion(), s.themeWaveActive())
										if isSelected() {
											return selectedOptionStyle(p, rowTr)
										}
										return style.Of(
											style.Background(style.Transparent),
											style.BorderWidth(1),
											style.BorderColor(style.Transparent),
											rowTr,
										)
									}),
								)
								row.OnHover(func(in bool) {
									rowHov.Set(in)
									if in {
										hoveredKey.Set(rowKey)
									} else if hoveredKey.Peek() == rowKey {
										hoveredKey.Set("")
									}
								})
								paintElasticPillFallbackReactive(
									row,
									func() bool { return rowHov.Get() && !isSelected() },
									hlOwned.Get,
									0,
									func(pt *ui.Painter, pr ui.Rect, alpha float32) {
										paintGlassHoverHighlight(pt, s.palPeek(), pr, 8, alpha)
									},
								)
								stagger.Apply(row, mountVisIdx, 1)
								mountVisIdx++
								rowEls[rowKey] = row
								ui.OnCleanup(func() {
									if rowEls[rowKey] == row {
										delete(rowEls, rowKey)
									}
								})

								row.Children(func() {
									nebulaCheckbox(s.pal, isSelected)
									projectBadge(proj, func() bool { return s.pal().Dark }, 16)
									ui.Text(proj.Name).Style(
										style.FontSize(12.5), style.FontWeight(480),
										style.TextColor(func() style.Color { return s.pal().Text }),
										style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
									)

									// Right actions on hover (Settings + Pin) or clean thread count when idle
									ui.Show(rowHov.Get, func() {
										ui.Row().Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
											cfgBtn := ui.ButtonBase().Key("sidebar-filter-cfg-"+proj.ID).Label(func() string {
												_ = rx.language.Get()
												return s.tr("Project settings") + ": " + proj.Name
											}).Style(
												style.Width(22), style.Height(22), style.Radius(6),
												style.Align(style.Center), style.Justify(style.Center),
												style.Cursor(style.CursorPointer),
												style.Dynamic(func() style.Attr {
													p := s.pal()
													return style.Of(
														style.Hover(style.Background(settingsGlassHoverBg(p))),
														p.TransitionAttr,
													)
												}),
											)
											cfgBtn.Children(func() {
												ui.Icon(kubai.Settings()).Style(
													style.FontSize(12.5),
													style.TextColor(func() style.Color { return s.pal().IconMuted }),
												)
											})
											overlay.Tooltip(cfgBtn, s.trSig("Project settings"), overlay.TooltipProps{})
											cfgBtn.OnClick(func() {
												actionClicked = true
												popFocus.MarkPressedOutside()
												s.setFilterMenuOpen(false)
												s.openProjectSettings(proj.ID)
												s.syncAfterOpenSettings()
											})

											pinTipFn := func() string {
												_ = rx.language.Get()
												if proj.Pinned {
													return s.tr("Unpin project")
												}
												return s.tr("Pin project")
											}
											pinBtn := ui.ButtonBase().Key("sidebar-filter-pin-"+proj.ID).Label(func() string {
												return pinTipFn() + ": " + proj.Name
											}).Style(
												style.Width(22), style.Height(22), style.Radius(6),
												style.Align(style.Center), style.Justify(style.Center),
												style.Cursor(style.CursorPointer),
												style.Dynamic(func() style.Attr {
													p := s.pal()
													return style.Of(
														style.Hover(style.Background(settingsGlassHoverBg(p))),
														p.TransitionAttr,
													)
												}),
											)
											pinBtn.Children(func() {
												ui.Icon(kubai.Pin()).Style(
													style.FontSize(12.5),
													style.TextColor(func() style.Color {
														p := s.pal()
														if proj.Pinned {
															return p.Accent
														}
														return p.IconMuted
													}),
												)
											})
											overlay.Tooltip(pinBtn, pinTipFn, overlay.TooltipProps{})
											pinBtn.OnClick(func() {
												actionClicked = true
												nextPinned := !proj.Pinned
												s.updateProject(app.ProjectUpdateParams{
													ProjectID: proj.ID,
													Pinned:    &nextPinned,
												})
											})
										})
									}, func() {
										ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
											if proj.Pinned {
												ui.Icon(kubai.Pin()).Style(
													style.FontSize(11),
													style.TextColor(func() style.Color { return s.pal().Accent }),
													style.NoShrink(true),
												)
											}
											ui.Text(func() string {
												return fmt.Sprintf("%d", projCountsMemo.Get()[proj.ID])
											}).Style(
												style.FontSize(11), style.FontFeatures("tnum"),
												style.TextColor(func() style.Color { return s.pal().TextSubtle }),
												style.SingleLine(true),
											)
										})
									})
								})

								row.OnClick(func() {
									if actionClicked {
										actionClicked = false
										return
									}
									if c.Modifiers()&ui.Shift != 0 {
										s.toggleProjectFilterKey(proj.ID)
										s.syncAfterFilterChange()
									} else {
										s.setSingleProjectFilter(proj.ID)
										s.syncAfterFilterChange()
										s.setFilterMenuOpen(false)
									}
								})
							})
						})
					})

					activeHoverKey := func() string {
						data := filterListMemo.Get()
						if data.empty {
							return ""
						}
						hk := hoveredKey.Get()
						if hk == "" {
							return ""
						}
						if hk == "sidebar-filter-all" {
							if len(selState.Get().ids) == 0 {
								return ""
							}
							if _, ok := rowEls[hk]; !ok {
								return ""
							}
							return hk
						}
						if strings.HasPrefix(hk, "sidebar-filter-proj-") {
							pid := strings.TrimPrefix(hk, "sidebar-filter-proj-")
							if _, ok := data.projects[pid]; !ok {
								return ""
							}
							_ = selState.Get()
							if s.isProjectFiltered(pid) {
								return ""
							}
						}
						return hk
					}
					attachSlidingMenuHighlightReactive(
						listCol, "sidebar-filter-hl",
						activeHoverKey,
						func() []menuHighlightItem {
							rows := filterListMemo.Peek().rows
							out := make([]menuHighlightItem, 0, len(rows))
							for _, r := range rows {
								if r.isDiv {
									continue
								}
								if el, ok := rowEls[r.key]; ok {
									out = append(out, menuHighlightItem{Key: r.key, El: el})
								}
							}
							return out
						},
						func() menuHighlightOpts {
							p := s.pal()
							return menuHighlightOpts{
								Radius:       8,
								ReduceMotion: s.reduceMotion(),
								Instant:      s.themeWaveActive() || p.InstantTransition,
							}
						},
						hlOwned,
						func(pt *ui.Painter, pr ui.Rect, _, _, alpha float32) {
							paintGlassHoverHighlight(pt, s.palPeek(), pr, 8, alpha)
						},
					)
				})

				// Bottom strip (Spec 5.1, Screen 09): Shift multi-select hint + Project settings + Add project
				ui.Column().Style(
					style.Width(style.Fill),
					style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
					style.BorderWidth(1, 0, 0, 0),
				).Children(func() {
					ui.Show(func() bool { return !s.pal().Nebula }, func() {
						actRow := ui.ButtonBase().Key("sidebar-filter-active").Label(s.trSig("Active only")).Style(
							style.Width(style.Fill), style.Height(30), style.Padding(0, 10), style.Gap(8),
							style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.Hover(style.Background(p.SurfaceHover)),
									p.TransitionAttr,
								)
							}),
						)
						actRow.Children(func() {
							nebulaCheckbox(s.pal, rx.filterActiveOnly)
							ui.Text(s.trSig("Active only")).Style(
								style.FontSize(12),
								style.TextColor(func() style.Color { return s.pal().Text }),
								style.SingleLine(true), style.Grow(1),
							)
						}).OnClick(func() {
							s.setFilterActiveOnly(!rx.filterActiveOnly.Peek())
						})
					})
					ui.Row().Style(style.Width(style.Fill), style.Padding(5, 10, 2, 10), style.Align(style.Center)).Children(func() {
						ui.Text(s.trSig("Hold Shift to multi-select")).Style(
							style.FontSize(10.5),
							style.TextColor(func() style.Color { return s.pal().TextSubtle }),
							style.SingleLine(true),
						)
					})
					ui.Row().Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 6, 4, 6), style.Gap(4), style.Align(style.Center)).Children(func() {
						settingsBtn := ui.ButtonBase().Key("sidebar-filter-settings").Label(s.trSig("Project settings")).Style(
							style.Height(24), style.Padding(0, 7), style.Gap(5), style.Radius(6),
							style.Align(style.Center), style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.Hover(style.Background(p.SurfaceHover)),
									p.TransitionAttr,
								)
							}),
						)
						settingsBtn.Children(func() {
							ui.Icon(kubai.Settings()).Style(
								style.FontSize(12),
								style.TextColor(func() style.Color { return s.pal().IconMuted }),
								style.NoShrink(true),
							)
							ui.Text(s.trSig("Project settings")).Style(
								style.FontSize(11.5), style.FontWeight(500),
								style.TextColor(func() style.Color { return s.pal().TextMuted }),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							targetProj := ""
							if ids := s.activeFilterProjectIDs(); len(ids) > 0 {
								targetProj = ids[0]
							} else if cur, ok := s.current(); ok && cur.ProjectID != "" {
								targetProj = cur.ProjectID
							} else if vis := s.sortedVisibleProjects(); len(vis) > 0 {
								targetProj = vis[0].ID
							}
							popFocus.MarkPressedOutside()
							s.setFilterMenuOpen(false)
							s.openProjectSettings(targetProj)
							s.syncAfterOpenSettings()
						})

						ui.Spacer()

						addProjBtn := ui.ButtonBase().Key("sidebar-filter-add-proj").Label(s.trSig("Add project")).Style(
							style.Height(24), style.Padding(0, 7), style.Gap(4), style.Radius(6),
							style.Align(style.Center), style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.Hover(style.Background(p.SurfaceHover)),
									p.TransitionAttr,
								)
							}),
						)
						addProjBtn.Children(func() {
							ui.Icon(kubai.FolderPlus()).Style(
								style.FontSize(12),
								style.TextColor(func() style.Color { return s.pal().IconMuted }),
								style.NoShrink(true),
							)
							ui.Text(s.trSig("Add project")).Style(
								style.FontSize(11.5), style.FontWeight(520),
								style.TextColor(func() style.Color { return s.pal().TextMuted }),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							popFocus.MarkPressedOutside()
							s.setFilterMenuOpen(false)
							s.pickProject()
							s.setPickerOpen(s.picker.open)
							s.bumpPicker()
						})
					})
				})
			})
		})
	}, ui.Placement{Side: ui.SideBottom, Align: style.Start, Offset: 6})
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
		if domain.IsDAGNodeRole(th.Role) {
			continue
		}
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

func (s *desktop) threadRawBranch(t domain.Thread) string {
	if b := strings.TrimSpace(t.Branch); b != "" {
		return b
	}
	return strings.TrimSpace(s.projectFor(t.ProjectID).Branch)
}

func (s *desktop) threadContextMenu(target ui.Element, t domain.Thread, branch string, settled bool) {
	rx := s.rxInit()
	threadID := t.ID
	curThreadAndBranch := func() (domain.Thread, string) {
		if live, ok := s.thread(threadID); ok {
			return live, s.threadRawBranch(live)
		}
		return t, branch
	}
	items := func() []overlay.MenuItem {
		_ = rx.language.Get()
		_ = rx.threads.Get()
		_ = rx.projects.Get()
		_ = rx.filterProject.Get()
		_ = rx.prefsRev.Get()
		_ = rx.titleGenRev.Get()
		cur, curBranch := curThreadAndBranch()
		return s.threadMenuItems(cur, curBranch, settled)
	}
	liquidContextMenu(target, items, s.pal, s.themeWaveActive, func(key string) {
		cur, curBranch := curThreadAndBranch()
		s.handleThreadMenu(key, cur, curBranch, settled)
	})
}

// threadMenuItems is shared by the row context menu and the sidebar 更多 button.
func (s *desktop) threadMenuItems(t domain.Thread, branch string, settled bool) []overlay.MenuItem {
	toggleLabel, toggleIcon := s.tr("Archive session"), kubai.Archive()
	if settled {
		toggleLabel, toggleIcon = s.tr("Unarchive session"), kubai.RotateCcw()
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

func (s *desktop) handleThreadMenu(key string, t domain.Thread, branch string, settled bool) {
	proj := s.projectFor(t.ProjectID)
	switch key {
	case "toggle-settle":
		if settled {
			s.unarchiveThread(t)
		} else {
			s.confirmArchiveThread(t)
		}
	case "regen-title":
		s.generateThreadTitle(t.ID, "", "", true)
	case "filter-project":
		if s.isProjectFiltered(proj.ID) && len(s.activeFilterProjectIDs()) == 1 {
			s.clearProjectFilter()
		} else {
			s.setSingleProjectFilter(proj.ID)
		}
		s.syncAfterFilterChange()
	case "project-settings":
		s.openProjectSettings(proj.ID)
		s.syncAfterOpenSettings()
	case "copy-branch":
		ui.Current().Clipboard().SetText(branch)
	case "copy-wt":
		ui.Current().Clipboard().SetText(t.Worktree)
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

// splitAutoWorktreeBranch detects Kephal's auto-generated worktree branches ("kephal/<id>").
func splitAutoWorktreeBranch(branch string) (prefix, suffix string, ok bool) {
	b := strings.TrimSpace(branch)
	if sfx, matched := strings.CutPrefix(b, "kephal/"); matched && sfx != "" {
		return "kephal/", sfx, true
	}
	return "", "", false
}

// isAutoWorktreeBranch reports whether branch is an auto-generated internal worktree
// branch such as "kephal/<12+ hex>" or "<prefix>/<thread-id>".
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

func (s *desktop) sessionCard(threadID string) {
	c := ui.Current()
	rx := s.rxInit()
	lookupThread := func() domain.Thread {
		t, _ := s.thread(threadID)
		return t
	}
	cardMeta := ui.NewMemo(func() struct {
		projectID string
		title     string
		branch    string
		runtime   string
		model     string
		effort    domain.EffortLevel
		taskID    string
	} {
		_ = rx.threads.Get()
		t := lookupThread()
		return struct {
			projectID string
			title     string
			branch    string
			runtime   string
			model     string
			effort    domain.EffortLevel
			taskID    string
		}{projectID: t.ProjectID, title: t.Title, branch: t.Branch, runtime: t.Runtime, model: t.Model, effort: t.Effort, taskID: t.TaskID}
	})
	selected := ui.NewMemo(func() bool {
		return rx.selectedSel.Is(threadID) && !rx.composingNew.Get() && rx.workbenchMode.Get() == workbenchSessions
	})
	hovered := ui.NewSignal(false)
	projMemo := ui.NewMemoFunc(func() domain.Project {
		return s.projectForReactive(cardMeta.Get().projectID)
	}, func(a, b domain.Project) bool {
		return a.ID == b.ID && a.Name == b.Name && a.Branch == b.Branch && a.Path == b.Path && a.Icon == b.Icon
	})
	stateMemo := ui.NewMemo(func() domain.State {
		return s.threadStateReactive(threadID)
	})
	relTime := ui.NewMemo(func() string {
		_ = rx.runsRev.Get()
		_ = rx.language.Get()
		return s.formatRelativeTime(c.Now(), s.threadActivityTime(threadID))
	})

	actionClicked := false
	card := ui.ButtonBase().Key(threadID).Label(func() string { return cardMeta.Get().title }).Style(
		style.Direction(style.Vertical),
		style.Align(style.Stretch),
		style.Justify(style.Start),
		style.Width(style.Fill),
		style.Padding(8, 10, 8, 11),
		style.Gap(5),
		style.Radius(8),
		style.BorderWidth(1),
		style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			tr := sidebarRowTransition(p, s.reduceMotion())
			if selected.Get() {
				selBorder := p.Border
				if p.Dark {
					selBorder = p.BorderStrong.Alpha(0.85)
				}
				return style.Of(
					style.Background(p.SidebarRowSelected),
					style.BorderColor(selBorder),
					style.Overflow(style.Clip),
					tr,
				)
			}
			return style.Of(
				style.Background(style.Transparent),
				style.BorderColor(style.Transparent),
				style.Hover(style.Background(p.SidebarRowHover)),
				tr,
			)
		}),
	)
	card.OnHover(hovered.Set)

	ui.Effect(func() {
		_ = selected.Get()
		_ = s.pal()
		card.Repaint()
	})
	card.Draw(func(pt *ui.Painter, r ui.Rect) {
		if !selected.Peek() {
			return
		}
		p := s.palPeek()
		barH := max(float32(0), r.H-20)
		if barH > 4 {
			pt.Fill(ui.Rect{X: r.X + 2.5, Y: r.Y + 10, W: 2, H: barH}, p.Primary.Alpha(0.82), 1)
		}
	})

	type cardStatusMode int
	const (
		cardStatusDefault cardStatusMode = iota
		cardStatusRunning
		cardStatusArchive
	)
	statusMode := ui.NewMemo(func() cardStatusMode {
		st := stateMemo.Get()
		if st == domain.Running || st == domain.Dispatching {
			return cardStatusRunning
		}
		canSettle := st != domain.Cancelling && st != domain.NeedsReconcile && st != domain.Queued
		if hovered.Get() && canSettle {
			return cardStatusArchive
		}
		return cardStatusDefault
	})

	card.Children(func() {
		// Row 1: Fixed 20px height so hovering in/out (relative time <-> settle action) never shifts card height.
		ui.Row().Style(style.Width(style.Fill), style.Height(20), style.Align(style.Center), style.Gap(6)).Children(func() {
			ui.DynamicOn(func() string {
				pr := projMemo.Get()
				return pr.ID + "|" + pr.Name
			}, func(_ string) {
				projectBadge(projMemo.Peek(), func() bool { return s.pal().Dark }, 17)
			})
			ui.Text(func() string { return projMemo.Get().Name }).Style(
				style.FontSize(12), style.FontWeight(520),
				style.TextColor(func() style.Color {
					p := s.pal()
					if selected.Get() {
						return p.Text.Mix(p.TextMuted, 0.45)
					}
					return p.TextMuted
				}),
				style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Grow(1),
			)

			ui.DynamicOn(statusMode.Get, func(mode cardStatusMode) {
				switch mode {
				case cardStatusRunning:
					ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						ui.Dynamic(func() {
							p := s.pal()
							_ = rx.runsRev.Get()
							_ = rx.settingsRev.Get()
							_ = cardMeta.Get()
							t := lookupThread()
							cardMode := orbWorking
							if activeRun, ok := s.active(threadID); ok {
								var hist []domain.Entry
								if sv := s.sessions[threadID]; sv != nil {
									hist = sv.history
								}
								cardMode = inferActiveOrbMode(hist, activeRun.ID, activeRun.State)
							}
							thinkingLogoOrb("card-orb-"+threadID, cardMode, 16, true, thinkingLogoSpec{
								Brand:     modelBrandSlug(t.Runtime, s.effectiveThreadModel(t)),
								Effort:    s.effectiveThreadEffort(t),
								Dark:      p.Dark,
								Theme:     p,
								StartMark: true,
							}, p.Text, ui.Element{}, 0, 0)
						})
						ui.Text(func() string {
							_ = rx.language.Get()
							lbl := s.tr("Active")
							if rt := relTime.Get(); rt != "" {
								lbl += " " + rt
							}
							return lbl
						}).Style(
							style.FontSize(11), style.FontWeight(560),
							style.TextColor(func() style.Color { return s.pal().Text }),
							style.SingleLine(true),
						)
					})
				case cardStatusArchive:
					settleBtn := ui.ButtonBase().Key("settle-"+threadID).Label(s.trSig("Archive session")).Style(
						style.Height(20), style.Padding(0, 6), style.Gap(3), style.Radius(6),
						style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							return style.Hover(style.Background(s.pal().SurfaceHover))
						}),
					)
					settleBtn.Children(func() {
						ui.Icon(kubai.Archive()).Style(
							style.FontSize(11.5),
							style.TextColor(func() style.Color { return s.pal().TextMuted }),
							style.NoShrink(true),
						)
						ui.Text(s.trSig("Archive")).Style(
							style.FontSize(11), style.FontWeight(500),
							style.TextColor(func() style.Color { return s.pal().TextMuted }),
							style.SingleLine(true),
						)
					})
					overlay.Tooltip(settleBtn, s.trSig("Archive session"), overlay.TooltipProps{})
					settleBtn.OnClick(func() {
						actionClicked = true
						if curT := lookupThread(); curT.ID != "" {
							s.confirmArchiveThread(curT)
						}
					})
				default:
					ui.Show(func() bool { return stateMemo.Get() == domain.Failed }, func() {
						feedback.Badge(feedback.BadgeProps{Status: feedback.BadgeError}, nil).Style(style.AlignSelf(style.Center))
					})
					ui.Show(func() bool {
						st := stateMemo.Get()
						return st == domain.Cancelling || st == domain.NeedsReconcile
					}, func() {
						feedback.Badge(feedback.BadgeProps{Status: feedback.BadgeWarning}, nil).Style(style.AlignSelf(style.Center))
					})
					ui.Show(func() bool { return relTime.Get() != "" }, func() {
						ui.Text(relTime.Get).Style(
							style.FontSize(11), style.FontFeatures("tnum"),
							style.TextColor(func() style.Color { return s.pal().TextSubtle }),
							style.SingleLine(true), style.NoShrink(true),
						)
					})
				}
			})
		})

		// Row 2: Crisp Thread Title
		ui.Text(func() string { return cardMeta.Get().title }).Style(
			style.FontSize(13), style.FontWeight(480),
			style.TextColor(func() style.Color {
				p := s.pal()
				if !selected.Get() && !hovered.Get() {
					return p.Text.Mix(p.TextMuted, 0.14)
				}
				return p.Text
			}),
			style.LineHeight(1.36), style.MaxLines(2), style.Ellipsis("…"), style.MinWidth(0),
		)

		// Row 3: Branch Name or Local Folder (+ optional Task pill) | Full-color AI Brand Logo
		ui.Row().Style(style.Width(style.Fill), style.Height(18), style.Align(style.Center), style.Gap(6)).Children(func() {
			branchMemo := ui.NewMemo(func() string {
				_ = cardMeta.Get()
				return displayThreadBranch(lookupThread(), projMemo.Get())
			})
			ui.Row().Style(style.Align(style.Center), style.Gap(4), style.MinWidth(0)).Children(func() {
				ui.Icon(func() *ui.SVG {
					if branchMemo.Get() != "" {
						return kubai.GitBranch()
					}
					return kubai.Folder()
				}).Style(
					style.FontSize(11),
					style.TextColor(func() style.Color { return s.pal().TextSubtle }),
					style.NoShrink(true),
				)
				ui.Text(func() string {
					_ = rx.language.Get()
					if b := branchMemo.Get(); b != "" {
						return b
					}
					return s.tr("Local folder")
				}).Style(
					style.FontSize(11.5),
					style.TextColor(func() style.Color { return s.pal().TextSubtle }),
					style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0),
				)
			})
			ui.Show(func() bool { return cardMeta.Get().taskID != "" }, func() {
				ui.Text(s.trSig("Task")).Style(
					style.FontSize(10), style.FontWeight(580),
					style.TextColor(func() style.Color { return s.pal().Accent }),
					style.Padding(1, 5), style.Radius(4),
					style.Background(func() style.Color { return s.pal().AccentSurface }),
					style.SingleLine(true), style.NoShrink(true),
				)
			})
			ui.Spacer()
			ui.DynamicOn(func() string { return cardMeta.Get().runtime }, func(rt string) {
				ui.Show(func() bool { return s.pal().Nebula }, func() {
					ui.DynamicOn(func() bool { return s.pal().Dark }, func(dark bool) {
						agentTileBadge(rt, dark, 16, false)
					})
				}, func() {
					runtimeLogo(rt, 15)
				})
			})
		})
	})

	card.OnClick(func() {
		if actionClicked {
			actionClicked = false
			return
		}
		if curT := lookupThread(); curT.ID != "" {
			s.selectThread(curT)
			s.syncAfterSelectThread()
			s.setNarrowPage(1)
		}
	})

	curT := lookupThread()
	rawBranch := strings.TrimSpace(curT.Branch)
	if rawBranch == "" {
		rawBranch = strings.TrimSpace(s.projectFor(curT.ProjectID).Branch)
	}
	s.threadContextMenu(card, curT, rawBranch, false)
}

func (s *desktop) empty(title, body, actionLabel func() string, run func()) {
	rx := s.rxInit()
	if title == nil {
		title = func() string { return "" }
	}
	if body == nil {
		body = func() string { return "" }
	}
	if actionLabel == nil {
		actionLabel = func() string { return "" }
	}
	ui.Column().Style(
		style.Grow(1), style.MinHeight(0), style.MinWidth(0), style.Width(style.Fill),
		style.Align(style.Center), style.Justify(style.Center), style.Padding(28),
		style.Background(func() style.Color {
			p := s.pal()
			if p.Nebula {
				return style.Transparent
			}
			return p.Canvas
		}),
	).Children(func() {
		ui.Column().Style(style.MaxWidth(440), style.Gap(14), style.Align(style.Center)).Children(func() {
			ui.Show(func() bool { return s.pal().Nebula }, func() {
				kephalBrandMarkReactive(s.pal, 44)
			}, func() {
				heroOrbSquircle(s.pal, "empty-hero-orb", 56, "")
			})
			ui.Text(title).Style(
				style.FontSize(22), style.FontWeight(650),
				style.TextColor(func() style.Color { return s.pal().Text }),
				style.TextAlign(style.Center),
			)
			ui.Text(body).Style(
				style.FontSize(13.5), style.LineHeight(1.55),
				style.TextAlign(style.Center),
				style.TextColor(func() style.Color { return s.pal().TextMuted }),
			)

			if run != nil {
				disabled := func() bool { return !rx.connected.Get() }
				ui.Show(func() bool { return s.pal().Nebula }, func() {
					nebulaGradientButton(s.pal, "empty-primary-action", actionLabel, kubai.Plus(), 34, disabled, run).
						Style(style.Margin(8, 0, 0, 0))
				}, func() {
					lobeBtn(s.pal, "empty-primary-action", actionLabel, btnOpts{
						Variant:    action.Primary,
						Size:       ltheme.Middle,
						Icon:       kubai.Plus(),
						DisabledFn: disabled,
					}).Style(style.Margin(8, 0, 0, 0)).OnClick(run)
				})
			}
		})
	})
}

func (s *desktop) stateColor(p palette, state domain.State) style.Color {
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

func (s *desktop) buildPaletteEntries(t domain.Thread, found bool) []paletteEntry {
	rx := s.rxInit()
	var all []paletteEntry
	for _, th := range s.snapshot.Threads {
		if s.isSettled(th.ID) {
			continue
		}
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
			run: func() {
				s.selectThread(thread)
				s.syncAfterSelectThread()
				s.setNarrowPage(1)
			},
		})
	}
	if rx.connected.Peek() && rx.project.Peek() != "" {
		all = append(all, paletteEntry{
			id: "cmd:new-session", title: s.tr("New session"), subtitle: s.projectFor(rx.project.Peek()).Name,
			group: s.tr("Commands"), hotkey: "mod+n", icon: kubai.Plus(),
			run: func() {
				s.openNew()
				s.setComposingNew(s.composingNew)
				s.setProject(s.project)
			},
		})
	}
	if rx.connected.Peek() {
		all = append(all, paletteEntry{
			id: "cmd:open-project", title: s.tr("Open project"), group: s.tr("Commands"),
			icon: kubai.FolderPlus(),
			run: func() {
				s.pickProject()
				s.setPickerOpen(s.picker.open)
				s.bumpPicker()
			},
		})
	}
	all = append(all,
		paletteEntry{
			id: "cmd:toggle-sidebar", title: s.tr("Toggle sidebar"), group: s.tr("Commands"),
			hotkey: "mod+b", icon: kubai.PanelLeft(),
			run: func() { s.setSidebarHidden(!rx.sidebarHidden.Peek()) },
		},
		paletteEntry{
			id: "cmd:archived-sessions", title: s.tr("Archived sessions"), group: s.tr("Commands"),
			icon: kubai.Archive(),
			run: func() {
				s.openSettings(11, "")
				s.syncAfterOpenSettings()
			},
		},
	)
	if found {
		curThread := t
		archiveTitle, archiveIcon := s.tr("Archive session"), kubai.Archive()
		if s.isSettled(curThread.ID) {
			archiveTitle, archiveIcon = s.tr("Unarchive session"), kubai.RotateCcw()
		}
		all = append(all,
			paletteEntry{
				id: "cmd:settle", title: archiveTitle, group: s.tr("Commands"),
				hotkey: "mod+e", icon: archiveIcon, run: func() {
					if s.isSettled(curThread.ID) {
						s.unarchiveThread(curThread)
					} else {
						s.confirmArchiveThread(curThread)
					}
				},
			},
			paletteEntry{
				id: "cmd:changes", title: s.tr("Inspect git changes"), group: s.tr("Commands"),
				icon: kubai.FileDiff(), run: func() {
					s.openWorkspaceTab(1)
					s.syncAfterToggleWorkspace()
				},
			},
			paletteEntry{
				id: "cmd:workspace", title: s.tr("Toggle workspace panel"), group: s.tr("Commands"),
				hotkey: "mod+\\", icon: kubai.PanelRight(), run: func() {
					s.toggleWorkspacePanel()
					s.syncAfterToggleWorkspace()
				},
			},
			paletteEntry{
				id: "cmd:git-log", title: s.tr("Toggle Git log"), group: s.tr("Commands"),
				hotkey: "mod+j", icon: kubai.GitBranch(), run: func() {
					s.toggleBottomDrawer(curThread)
					s.setShowChecks(s.prefs.ShowChecks)
				},
			},
		)
	}
	all = append(all,
		paletteEntry{
			id: "cmd:appearance", title: s.tr("Switch dark / light appearance"), group: s.tr("Commands"),
			icon: kubai.Moon(), run: func() {
				if rx.appearance.Peek() == "dark" {
					s.setAppearancePref("light")
				} else {
					s.setAppearancePref("dark")
				}
			},
		},
		paletteEntry{
			id: "cmd:wb-board", title: "任务看板 (Task Board)", subtitle: "GitHub Issues · 人工建单 · AI 拆解任务",
			group: s.tr("Commands"), icon: kubai.Layers(),
			run: func() {
				s.setWorkbenchMode(workbenchBoard)
				rx.workbenchMode.Set(s.workbench.mode)
				rx.cliMode.Set(s.workbench.cliMode)
				s.bumpWorkbench()
			},
		},
		paletteEntry{
			id: "cmd:wb-cli", title: "多标签 Agent 终端 (Tern CLI)", subtitle: "Claude · Codex · AGY 持久化多标签确认",
			group: s.tr("Commands"), icon: kubai.Terminal(),
			run: func() {
				s.setWorkbenchMode(workbenchCLI)
				rx.workbenchMode.Set(s.workbench.mode)
				rx.cliMode.Set(s.workbench.cliMode)
				s.bumpWorkbench()
			},
		},
		paletteEntry{
			id: "cmd:wb-dag", title: "DAG 可视化编排工作台", subtitle: "XYFlow · Mu/Jev 判断路由 · 黑盒容器隔离",
			group: s.tr("Commands"), icon: kubai.GitFork(),
			run: func() {
				s.setWorkbenchMode(workbenchDAG)
				rx.workbenchMode.Set(s.workbench.mode)
				rx.cliMode.Set(s.workbench.cliMode)
				s.bumpWorkbench()
			},
		},
		paletteEntry{
			id: "cmd:agents-launch", title: s.tr("Agents & Launch"), subtitle: "Codex · Claude Code · AGY",
			group: s.tr("Commands"), icon: kubai.Terminal(),
			run: func() {
				s.openSettings(1, "")
				s.syncAfterOpenSettings()
			},
		},
		paletteEntry{
			id: "cmd:project-settings", title: s.tr("Project settings"),
			group: s.tr("Commands"), icon: kubai.PanelsTopLeft(),
			run: func() {
				s.openProjectSettings(rx.project.Peek())
				s.syncAfterOpenSettings()
			},
		},
		paletteEntry{
			id: "cmd:check-updates", title: s.tr("Check for updates"), subtitle: "GitHub Releases",
			group: s.tr("Commands"), icon: kubai.ArrowUpCircle(),
			run: func() {
				s.openSettings(settingsTabUpdates, "")
				s.syncAfterOpenSettings()
				s.checkAppUpdates(true, false)
			},
		},
		paletteEntry{
			id: "cmd:settings", title: s.tr("Settings"), group: s.tr("Commands"),
			hotkey: "mod+comma", icon: kubai.Settings(),
			run: func() {
				s.openSettings(-1, "")
				s.syncAfterOpenSettings()
			},
		},
	)
	return all
}

func (s *desktop) commandPalette() {
	s.renderCommandPalette(s.rxInit().paletteOpenedByKbd.Get)
}

func (s *desktop) commandPaletteWithTrigger(openedByKbd bool) {
	s.renderCommandPalette(func() bool { return openedByKbd })
}

func (s *desktop) renderCommandPalette(openedByKbd func() bool) {
	rx := s.rxInit()

	type paletteRowItem struct {
		key       string
		isGroup   bool
		group     string
		title     string
		subtitle  string
		hotkey    string
		icon      *ui.SVG
		project   string
		runtimeID string
	}
	type paletteMatches struct {
		query   string
		entries []paletteEntry
		rows    []paletteRowItem
		byID    map[string]paletteEntry
	}

	buildBody := func(nebula bool) {
		matchesMemo := ui.NewMemoFunc(func() paletteMatches {
			_ = rx.language.Get()
			_ = rx.threads.Get()
			_ = rx.projects.Get()
			_ = rx.connected.Get()
			_ = rx.project.Get()
			_ = rx.prefsRev.Get()
			_ = rx.archivedRev.Get()
			t, found := s.currentReactive()
			all := s.buildPaletteEntries(t, found)
			q := strings.ToLower(strings.TrimSpace(rx.paletteQuery.Get()))
			var matches []paletteEntry
			for _, item := range all {
				if q == "" || strings.Contains(strings.ToLower(item.title+" "+item.subtitle+" "+item.group), q) {
					matches = append(matches, item)
				}
			}
			rows := make([]paletteRowItem, 0, len(matches)+2)
			byID := make(map[string]paletteEntry, len(matches))
			lastGroup := ""
			for _, entry := range matches {
				byID[entry.id] = entry
				if entry.group != lastGroup {
					lastGroup = entry.group
					rows = append(rows, paletteRowItem{
						key:     "pal-grp-" + lastGroup,
						isGroup: true,
						group:   lastGroup,
					})
				}
				rows = append(rows, paletteRowItem{
					key:       entry.id,
					group:     entry.group,
					title:     entry.title,
					subtitle:  entry.subtitle,
					hotkey:    entry.hotkey,
					icon:      entry.icon,
					project:   entry.project,
					runtimeID: entry.runtimeID,
				})
			}
			return paletteMatches{query: q, entries: matches, rows: rows, byID: byID}
		}, nil)

		ui.Watch(func() int { return len(matchesMemo.Get().entries) }, func(n, _ int) {
			idx := rx.paletteIndex.Peek()
			if n == 0 {
				if idx != 0 {
					s.setPaletteIndex(0)
				}
			} else if idx >= n {
				s.setPaletteIndex(0)
			} else if idx < 0 {
				s.setPaletteIndex(n - 1)
			}
		})

		safeIndex := ui.NewMemo(func() int {
			n := len(matchesMemo.Get().entries)
			if n == 0 {
				return 0
			}
			idx := rx.paletteIndex.Get()
			if idx >= n {
				return 0
			}
			if idx < 0 {
				return n - 1
			}
			return idx
		})

		ui.Effect(func() {
			p := s.pal()
			rm := s.reduceMotion()
			inst := s.themeWaveActive()
			m := matchesMemo.Get()
			kbd := openedByKbd != nil && openedByKbd()
			rowTr := searchResultRowTransition(p, rm, inst)
			modalTr := searchModalSurfaceTransition(p, rm, inst, kbd)
			emitSearchFilterSnapshot("cmd-palette", searchFilterSnapshot{
				Query:         m.query,
				ResultCount:   len(m.entries),
				RowTransition: rowTr,
				ModalOpenDur:  transitionDuration(modalTr, rm),
				ReduceMotion:  rm,
			})
		})

		handlePaletteKey := func(key ui.TextKey) bool {
			matches := matchesMemo.Peek().entries
			switch key.Key {
			case ui.KeyDown:
				if len(matches) > 0 {
					s.setPaletteIndex((rx.paletteIndex.Peek() + 1) % len(matches))
				}
				return true
			case ui.KeyUp:
				if len(matches) > 0 {
					s.setPaletteIndex((rx.paletteIndex.Peek() - 1 + len(matches)) % len(matches))
				}
				return true
			case ui.KeyEnter:
				idx := rx.paletteIndex.Peek()
				if len(matches) > 0 && idx >= 0 && idx < len(matches) {
					chosen := matches[idx]
					s.setPaletteOpen(false)
					if chosen.run != nil {
						chosen.run()
					}
					return true
				}
			case ui.KeyEscape:
				s.setPaletteOpen(false)
				return true
			case ui.KeyK:
				if key.Mods == ui.Cmd {
					s.setPaletteOpen(false)
					return true
				}
			}
			return false
		}

		renderResultsList := func(maxH float32, padEdges style.Edges, classicMode bool) {
			scrollStyle := []style.Attr{style.MaxHeight(maxH), style.Width(style.Fill)}
			if classicMode {
				scrollStyle = append(scrollStyle, style.Padding(0, scrollbarCompactGutter, 0, 0))
			}
			ui.ScrollView().Key("palette-list").Style(scrollStyle...).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
				colStyle := []style.Attr{style.Gap(2), style.Width(style.Fill)}
				if !classicMode {
					colStyle = append(colStyle, style.Padding(padEdges))
				}
				listCol := ui.Column().Key("palette-list-col").Style(colStyle...)
				hoveredID := ui.NewSignal("")
				hlActive := ui.NewSignal(false)
				rowEls := make(map[string]ui.Element)
				selectedID := ui.NewMemo(func() string {
					m := matchesMemo.Get()
					idx := safeIndex.Get()
					if idx >= 0 && idx < len(m.entries) {
						return m.entries[idx].id
					}
					return ""
				})
				activeHL := resolveMenuActiveHighlight(selectedID.Get, func() string {
					hk := hoveredID.Get()
					if hk == "" {
						return ""
					}
					if _, ok := matchesMemo.Get().byID[hk]; !ok {
						return ""
					}
					return hk
				})
				paintHL := func(pt *ui.Painter, pr ui.Rect, _, selectedMix, alpha float32) {
					p := s.palPeek()
					if classicMode {
						paintSearchHighlight(pt, pr, 8, p.Surface, p.SurfaceHover, style.Transparent, selectedMix, alpha)
					} else {
						paintSearchHighlight(pt, pr, 8, p.SurfaceHover, p.SidebarRowSelected, p.Border, selectedMix, alpha)
					}
				}
				optsFn := func() menuHighlightOpts {
					p := s.pal()
					return menuHighlightOpts{
						ReduceMotion:      s.reduceMotion(),
						Instant:           s.themeWaveActive() || p.InstantTransition,
						KeyboardTriggered: activeHL.Get().FromKeyboard,
					}
				}

				listCol.Children(func() {
					ui.Show(func() bool { return len(matchesMemo.Get().entries) == 0 }, func() {
						ui.Box().Key("pal-empty").Style(
							style.Width(style.Fill),
							style.Dynamic(func() style.Attr {
								return searchEmptyStateTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
							}),
						).Children(func() {
							if classicMode {
								ui.DynamicOn(rx.language.Get, func(_ string) {
									display.Empty(display.EmptyProps{
										Icon:  kubai.Search(),
										Title: s.tr("No matching sessions."),
									})
								})
							} else {
								nebulaEmptyState(s.pal, kubai.Search(), s.trSig("No matching sessions."), "", "", nil)
							}
						})
					}, func() {
						ui.For(func() []paletteRowItem {
							return matchesMemo.Get().rows
						}, func(it paletteRowItem) string {
							return it.key
						}, func(it paletteRowItem) {
							if it.isGroup {
								if classicMode {
									ui.Text(it.group).Key(it.key).Style(
										style.FontSize(11), style.FontWeight(600),
										style.TextColor(func() style.Color { return s.pal().TextSubtle }),
										style.Padding(8, 8, 4, 8),
										style.Dynamic(func() style.Attr {
											return searchGroupHeaderTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
										}),
									)
								} else {
									ui.Text(it.group).Key(it.key).Style(
										style.FontSize(10.5), style.FontWeight(650),
										style.TextColor(func() style.Color { return s.pal().TextSubtle }),
										style.Padding(8, 10, 4, 10),
										style.Dynamic(func() style.Attr {
											return searchGroupHeaderTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
										}),
									)
								}
								return
							}

							var row ui.Element
							if classicMode {
								row = ui.ButtonBase().Key(it.key).Label(it.title).Style(
									style.Width(style.Fill), style.MinHeight(38), style.Padding(6, 10), style.Gap(10),
									style.Radius(8), style.Justify(style.Start), style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										return searchResultRowTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
									}),
								)
							} else {
								row = ui.ButtonBase().Key(it.key).Label(it.title).Style(
									style.Width(style.Fill), style.Height(34), style.Padding(0, 10), style.Gap(10),
									style.Radius(8), style.Align(style.Center), style.Justify(style.Start),
									style.BorderWidth(1), style.BorderColor(style.Transparent),
									style.Cursor(style.CursorPointer),
									style.Dynamic(func() style.Attr {
										return searchResultRowTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
									}),
								)
							}

							rowID := it.key
							row.OnHover(func(in bool) {
								if in {
									hoveredID.Set(rowID)
								} else if hoveredID.Peek() == rowID {
									hoveredID.Set("")
								}
							})
							paintElasticPillFallbackReactive(
								row,
								func() bool { return selectedID.Get() == rowID || hoveredID.Get() == rowID },
								hlActive.Get,
								0,
								func(pt *ui.Painter, r ui.Rect, alpha float32) {
									selMix := float32(0)
									if selectedID.Peek() == rowID {
										selMix = 1
									}
									paintHL(pt, r, 0, selMix, alpha)
								},
							)
							rowEls[rowID] = row
							ui.OnCleanup(func() {
								if rowEls[rowID] == row {
									delete(rowEls, rowID)
								}
							})

							row.Children(func() {
								if it.project != "" {
									sz := float32(18)
									if classicMode {
										sz = 20
									}
									projectMonogram(it.project, func() bool { return s.pal().Dark }, sz)
								} else if it.icon != nil {
									icSz := float32(14)
									if classicMode {
										icSz = 15
									}
									ui.Icon(it.icon).Style(
										style.FontSize(icSz),
										style.TextColor(func() style.Color { return s.pal().IconMuted }),
										style.NoShrink(true),
									)
								}
								if classicMode {
									ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
										ui.Text(it.title).Style(
											style.FontSize(13), style.FontWeight(540),
											style.TextColor(func() style.Color { return s.pal().Text }),
											style.SingleLine(true), style.Ellipsis("…"),
										)
										if it.subtitle != "" {
											ui.Text(it.subtitle).Style(
												style.FontSize(11),
												style.TextColor(func() style.Color { return s.pal().TextMuted }),
												style.SingleLine(true), style.Ellipsis("…"),
											)
										}
									})
								} else {
									ui.Text(it.title).Style(
										style.FontSize(13), style.FontWeight(540),
										style.TextColor(func() style.Color { return s.pal().Text }),
										style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
									)
									if it.subtitle != "" {
										ui.Text(it.subtitle).Style(
											style.FontSize(11),
											style.TextColor(func() style.Color { return s.pal().TextSubtle }),
											style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(180),
										)
									}
								}
								if it.runtimeID != "" {
									runtimeLogo(it.runtimeID, 14)
								}
								if it.hotkey != "" {
									display.Hotkey(it.hotkey, display.HotkeyProps{Compact: true, Size: ltheme.Small})
								}
							}).OnClick(func() {
								entry := matchesMemo.Peek().byID[rowID]
								s.setPaletteOpen(false)
								if entry.run != nil {
									entry.run()
								}
							})
						})
					})
				})

				attachSlidingMenuHighlightReactive(
					listCol,
					"cmd-palette-hl",
					func() string {
						if len(matchesMemo.Get().entries) == 0 {
							return ""
						}
						return activeHL.Get().Key
					},
					func() []menuHighlightItem {
						entries := matchesMemo.Peek().entries
						sel := selectedID.Peek()
						out := make([]menuHighlightItem, 0, len(entries))
						for _, entry := range entries {
							if el, ok := rowEls[entry.id]; ok {
								out = append(out, menuHighlightItem{Key: entry.id, El: el, Selected: entry.id == sel})
							}
						}
						return out
					},
					optsFn,
					hlActive,
					paintHL,
				)
			})
		}

		if nebula {
			// Spec 5.9, 30-command-palette: 600px Nebula modal, 48px search header + Esc,
			// 10.5/650 group headers, 34px rows, 30px keyboard footer.
			ui.Overlay(func() {
				ov := ui.Column().Key("command-palette-scrim").Style(
					style.Position(style.Absolute),
					style.Left(0), style.Top(0), style.Right(0), style.Bottom(0),
					style.Align(style.Center), style.Justify(style.Start),
					style.Padding(110, 20, 20, 20),
					style.Dynamic(func() style.Attr {
						return searchModalScrimTransition(s.pal(), s.reduceMotion(), s.themeWaveActive())
					}),
				).Modal().MaterialFunc(func() ui.Material {
					p := s.pal()
					return modalScrimGlassMaterial(p, nebulaModalBackdropColor(p.Dark), 7)
				})
				ov.OverlayShortcut(0, ui.KeyEscape, func() {
					s.setPaletteOpen(false)
				})
				ov.Children(func() {
					card := ui.Column().Key("command-palette-card").Style(
						style.Width(600), style.MaxWidth(600), style.Radius(16),
						style.BorderWidth(1),
						style.Overflow(style.Clip),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							kbd := openedByKbd != nil && openedByKbd()
							return style.Of(
								style.BorderColor(liquidGlassBorder(p)),
								style.Shadow(style.BoxShadow{X: 0, Y: 30, Blur: 80, Spread: 0, Color: liquidGlassShadow(p)}),
								searchModalSurfaceTransition(p, s.reduceMotion(), s.themeWaveActive(), kbd),
							)
						}),
					).MaterialFunc(func() ui.Material {
						return liquidDialogMaterial(s.pal(), false)
					})
					card.OnPressOutside(func() {
						s.setPaletteOpen(false)
					})
					card.Children(func() {
						ui.Row().Style(
							style.Width(style.Fill), style.Height(48), style.Padding(0, 14), style.Gap(10),
							style.Align(style.Center),
							style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
							style.BorderWidth(0, 0, 1, 0),
						).Children(func() {
							ui.Icon(kubai.Search()).Style(
								style.FontSize(15),
								style.TextColor(func() style.Color { return s.pal().IconMuted }),
								style.NoShrink(true),
							)
							in := glassTextInput(s.pal, rx.paletteQuery).
								Placeholder(s.trSig("Jump to session or run a command…")).
								OnTextKey(handlePaletteKey)
							in.Key("palette-query").Label(s.trSig("Command palette")).FocusRing(false).AutoFocus().Style(
								style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
								style.Grow(1), style.MinWidth(0), style.FontSize(14),
								style.TextColor(func() style.Color { return s.pal().Text }),
							)
							ui.Watch(rx.paletteFocusRev.Get, func(rev, _ uint64) {
								if rev > 0 || s.paletteFocus {
									s.paletteFocus = false
									in.Focus()
								}
							})
							layoutKbd(
								"Esc",
								func() style.Color { return s.pal().TextMuted },
								func() style.Color { return s.pal().BorderStrong },
							)
						})

						renderResultsList(360, style.Pad(6, scrollbarGutter, 6, 6), false)

						ui.Row().Style(
							style.Width(style.Fill), style.Height(30), style.Padding(0, 14),
							style.Align(style.Center),
							style.BorderColor(func() style.Color { return s.pal().BorderSubtle }),
							style.BorderWidth(1, 0, 0, 0),
						).Children(func() {
							ui.Text(s.trSig("↑ ↓ navigate · Enter select · Esc close")).Style(
								style.FontSize(11),
								style.TextColor(func() style.Color { return s.pal().TextSubtle }),
								style.SingleLine(true),
							)
						})
					})
				})
			})
			return
		}

		ui.Column().Style(style.Gap(10)).Children(func() {
			in := s.glassSearchInput("palette-query", rx.paletteQuery, s.trSig("Jump to session or run a command…"), 32).
				OnTextKey(handlePaletteKey)
			in.Label(s.trSig("Command palette")).AutoFocus()
			ui.Watch(rx.paletteFocusRev.Get, func(rev, _ uint64) {
				if rev > 0 || s.paletteFocus {
					s.paletteFocus = false
					in.Focus()
				}
			})

			renderResultsList(340, style.Pad(0), true)

			layout.Divider(layout.DividerProps{})
			ui.Row().Style(style.Gap(12), style.Align(style.Center)).Children(func() {
				ui.Text(s.trSig("↑ ↓ navigate · Enter select · Esc close")).Style(
					style.FontSize(11),
					style.TextColor(func() style.Color { return s.pal().TextSubtle }),
				)
			})
		})
	}

	ui.Show(func() bool { return s.pal().Nebula }, func() {
		ui.Show(rx.paletteOpen.Get, func() {
			buildBody(true)
		})
	}, func() {
		ui.DynamicOn(rx.language.Get, func(_ string) {
			feedback.Modal(rx.paletteOpen, feedback.ModalProps{
				Title:    s.tr("Command palette"),
				Width:    560,
				NoFooter: true,
			}, func() {
				buildBody(false)
			})
		})
	})
}

func (s *desktop) dialogs() {
	rx := s.rxInit()
	s.projectPickerModal()
	s.codexQuotaResetPickerModal()

	// Confirmation Modal (Spec 5.11, 40-remove-project-confirm: 440px, R=16, P=20, 36px Danger icon tile,
	// mono path block, secondary Cancel + solid Danger confirmation button).
	type confirmViewData struct {
		title   string
		label   string
		path    string
		action  string
		icon    *ui.SVG
		primary bool
	}
	confirmData := ui.NewMemo(func() confirmViewData {
		_ = rx.confirmRev.Get()
		_ = rx.language.Get()
		title := s.confirmTitle
		if title == "" {
			title = s.tr("Confirm action")
		}
		act := s.confirmAction
		if act == "" {
			act = s.tr("Continue")
		}
		ic := s.confirmIcon
		if ic == nil {
			ic = kubai.Trash2()
		}
		return confirmViewData{
			title:   title,
			label:   s.confirmLabel,
			path:    s.confirmPath,
			action:  act,
			icon:    ic,
			primary: s.confirmPrimary,
		}
	})

	onConfirm := func() {
		s.setNeedsConfirm(false)
		if s.confirm != nil {
			s.confirm()
		}
	}

	ui.Show(func() bool { return s.pal().Nebula }, func() {
		ui.Show(rx.needsConfirm.Get, func() {
			ui.Effect(func() {
				p := s.pal()
				rm := s.reduceMotion()
				emitModalA11ySnapshot("confirm-modal-scrim", overlayFadeTransition(p, rm), rm)
				emitModalA11ySnapshot("confirm-modal-card", liquidModalPanelTransition(p, rm), rm)
			})
			ui.Overlay(func() {
				ov := ui.Column().Key("confirm-modal-scrim").Style(
					style.Position(style.Absolute),
					style.Left(0), style.Top(0), style.Right(0), style.Bottom(0),
					style.Align(style.Center), style.Justify(style.Center), style.Padding(20),
					style.Dynamic(func() style.Attr {
						return overlayFadeTransition(s.pal(), s.reduceMotion())
					}),
				).Modal().MaterialFunc(func() ui.Material {
					p := s.pal()
					return modalScrimGlassMaterial(p, nebulaModalBackdropColor(p.Dark), 7)
				})
				ov.OverlayShortcut(0, ui.KeyEscape, func() {
					s.setNeedsConfirm(false)
				})
				ov.Children(func() {
					card := ui.Column().Key("confirm-modal-card").Style(
						style.Width(440), style.MaxWidth(440), style.Padding(20), style.Gap(14),
						style.Radius(18), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(
								style.BorderColor(liquidGlassBorder(p)),
								style.Shadow(style.BoxShadow{X: 0, Y: 30, Blur: 80, Spread: 0, Color: liquidGlassShadow(p)}),
								liquidModalPanelTransition(p, s.reduceMotion()),
							)
						}),
					).MaterialFunc(func() ui.Material {
						return liquidDialogMaterial(s.pal(), false)
					})
					card.OnPressOutside(func() {
						s.setNeedsConfirm(false)
					})
					card.Children(func() {
						tone := func() style.Color {
							p := s.pal()
							if confirmData.Get().primary {
								return p.Accent
							}
							return p.Danger
						}
						ui.Row().Style(style.Width(style.Fill), style.Gap(12), style.Align(style.Start)).Children(func() {
							ui.Box().Style(
								style.Width(36), style.Height(36),
								style.Radius(10), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
								style.Background(func() style.Color { return tone().Alpha(0.14) }),
								style.BorderWidth(1),
								style.BorderColor(func() style.Color { return tone().Alpha(0.32) }),
							).Children(func() {
								ui.Icon(func() *ui.SVG { return confirmData.Get().icon }).Style(
									style.FontSize(17),
									style.TextColor(tone),
								)
							})
							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(6)).Children(func() {
								ui.Text(func() string { return confirmData.Get().title }).Style(
									style.FontSize(15), style.FontWeight(700),
									style.TextColor(func() style.Color { return s.pal().Text }),
								)
								ui.Text(func() string { return confirmData.Get().label }).Style(
									style.FontSize(12.5), style.LineHeight(1.55),
									style.TextColor(func() style.Color { return s.pal().TextMuted }),
								)
							})
						})
						ui.Show(func() bool { return confirmData.Get().path != "" }, func() {
							ui.Row().Style(
								style.Width(style.Fill), style.Padding(8, 12), style.Radius(8),
								style.Background(func() style.Color { return s.pal().CodeBg }),
								style.BorderWidth(1),
								style.BorderColor(func() style.Color { return s.pal().CodeBorder }),
							).Children(func() {
								ui.Text(func() string { return confirmData.Get().path }).Style(
									style.TextColor(func() style.Color { return s.pal().Text }),
									style.SingleLine(true), style.Ellipsis("…"),
									style.Dynamic(func() style.Attr {
										if !confirmData.Get().primary {
											return style.Of(style.Font(s.pal().CodeFont), style.FontSize(11.5))
										}
										return style.Of(style.FontSize(12), style.FontWeight(540))
									}),
								)
							})
						})
						ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Justify(style.End), style.Padding(4, 0, 0, 0)).Children(func() {
							nebulaSecondaryButton(s.pal, "dismiss-confirmation", s.trSig("Cancel"), nil, 30, false, func() {
								s.setNeedsConfirm(false)
							}).AutoFocus()
							ui.DynamicOn(func() string {
								d := confirmData.Get()
								return fmt.Sprintf("%t|%s|%p", d.primary, d.action, d.icon)
							}, func(_ string) {
								d := confirmData.Peek()
								if d.primary {
									nebulaGradientButton(s.pal, "apply-confirmation", d.action, d.icon, 30, false, onConfirm)
								} else {
									nebulaDangerButton(s.pal, "apply-confirmation", d.action, d.icon, 30, true, false, onConfirm)
								}
							})
						})
					})
				})
			})
		})
	}, func() {
		ui.DynamicOn(func() string { return confirmData.Get().title }, func(title string) {
			feedback.Modal(rx.needsConfirm, feedback.ModalProps{
				Title:    title,
				Width:    440,
				NoFooter: true,
			}, func() {
				ui.Column().Style(style.Gap(16)).Children(func() {
					ui.Text(func() string { return confirmData.Get().label }).Style(
						style.FontSize(13), style.LineHeight(1.55),
						style.TextColor(func() style.Color { return s.pal().Text }),
					)
					ui.Show(func() bool { return confirmData.Get().path != "" }, func() {
						ui.Row().Style(
							style.Width(style.Fill), style.Padding(8, 12), style.Radius(8),
							style.Background(func() style.Color { return s.pal().CodeBg }),
							style.BorderWidth(1),
							style.BorderColor(func() style.Color { return s.pal().CodeBorder }),
						).Children(func() {
							ui.Text(func() string { return confirmData.Get().path }).Style(
								style.TextColor(func() style.Color { return s.pal().Text }),
								style.SingleLine(true), style.Ellipsis("…"),
								style.Dynamic(func() style.Attr {
									if !confirmData.Get().primary {
										return style.Of(style.Font(s.pal().CodeFont), style.FontSize(11.5))
									}
									return style.Of(style.FontSize(12), style.FontWeight(540))
								}),
							)
						})
					})
					ui.Row().Style(style.Gap(8), style.Justify(style.End)).Children(func() {
						lobeBtn(s.pal, "dismiss-confirmation", s.trSig("Cancel"), btnOpts{Variant: action.Default}).
							AutoFocus().OnClick(func() { s.setNeedsConfirm(false) })
						ui.DynamicOn(func() bool { return confirmData.Get().primary }, func(primary bool) {
							btnVariant := action.Default
							if primary {
								btnVariant = action.Primary
							}
							lobeBtn(s.pal, "apply-confirmation", func() string { return confirmData.Get().action }, btnOpts{
								Variant: btnVariant,
								Danger:  !primary,
							}).OnClick(onConfirm)
						})
					})
				})
			})
		})
	})
}

func (s *desktop) ask(label string, yes func()) {
	s.askWith("", label, "", yes)
}

func (s *desktop) askWith(title, label, actionLabel string, yes func()) {
	s.confirmPrimary = false
	s.confirmTitle = title
	s.confirmLabel = label
	s.confirmPath = ""
	s.confirmAction = actionLabel
	s.confirmIcon = nil
	s.confirm = yes
	s.bumpConfirm()
	s.setNeedsConfirm(true)
}

func (s *desktop) askWithPath(title, label, path, actionLabel string, yes func()) {
	s.confirmPrimary = false
	s.confirmTitle = title
	s.confirmLabel = label
	s.confirmPath = path
	s.confirmAction = actionLabel
	s.confirmIcon = nil
	s.confirm = yes
	s.bumpConfirm()
	s.setNeedsConfirm(true)
}

func (s *desktop) askPrimary(title, label, detail, actionLabel string, icon *ui.SVG, yes func()) {
	s.confirmPrimary = true
	s.confirmTitle = title
	s.confirmLabel = label
	s.confirmPath = detail
	s.confirmAction = actionLabel
	s.confirmIcon = icon
	s.confirm = yes
	s.bumpConfirm()
	s.setNeedsConfirm(true)
}

func (s *desktop) changeRun(method string, id string) {
	s.call(method, app.RunParams{RunID: id}, nil, nil)
}
