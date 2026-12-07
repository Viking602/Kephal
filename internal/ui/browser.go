package ui

import (
	"context"
	"strings"
	"time"

	"kephal/internal/browser"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type browserView struct {
	rx                *browserSignals
	loaded            bool
	refreshing        bool
	refreshPending    bool
	prewarmed         bool
	ensuringEngine    bool
	autoOpenedDefault bool
	openingTabs       int
	previewQueue      []localWebPreview
	previewClosers    map[uint64]func()
	lastThreadID      string
	lastPollAt        time.Time
	engine            browser.ConnectInfo
	tabs              []browser.TabRecord
	tabRevision       uint64
	workspaceOrder    []workspaceTabKey
	workspaceOpen     bool
	workspaceExpanded bool
	placeholderTabID  uint64
	activeTabID       uint64
	revealTabID       uint64
	addressDraft      string
	addressTabID      uint64
	addressSyncedURL  string
	addressFocused    bool
	ntpDraft          string
	findOpen          bool
	findQuery         string
	findSeq           uint64
	findCancel        context.CancelFunc
	menuOpen          bool
	fullscreenSeen    uint64
	library           browserLibraryView
	lastContextMenu   browserMenuID
	filePickerBusy    bool
	wakeRequested     uint64
	wakeErr           string
	site              browserSiteView
	dialogInput       string
	dialogID          uint64
	installSource     string
	issue             string
	postOverride      func(func())
}

type browserSignals struct {
	rev          *ui.Signal[uint64]
	siteRev      *ui.Signal[uint64]
	menuOpen     *ui.Signal[bool]
	siteOpen     *ui.Signal[bool]
	libraryQuery *ui.Signal[string]
	address      *ui.Signal[string]
	newTabQuery  *ui.Signal[string]
	findOpen     *ui.Signal[bool]
	findQuery    *ui.Signal[string]
}

func (v *browserView) rxInit() *browserSignals {
	if v.rx == nil {
		v.rx = &browserSignals{
			rev:          ui.NewSignal[uint64](0),
			siteRev:      ui.NewSignal[uint64](0),
			menuOpen:     ui.NewSignal(v.menuOpen),
			siteOpen:     ui.NewSignal(v.site.open),
			libraryQuery: ui.NewSignal(v.library.query),
			address:      ui.NewSignal(v.addressDraft),
			newTabQuery:  ui.NewSignal(v.ntpDraft),
			findOpen:     ui.NewSignal(v.findOpen),
			findQuery:    ui.NewSignal(v.findQuery),
		}
	}
	return v.rx
}

func (v *browserView) bump()     { bumpU64(v.rxInit().rev) }
func (v *browserView) bumpSite() { bumpU64(v.rxInit().siteRev) }

func (s *desktop) bumpBrowserView(threadID string, v *browserView) {
	v.bump()
	if pv := s.panels[threadID]; pv != nil && &pv.browser == v {
		pv.bumpBrowser()
	}
}

func (s *desktop) browserStateRev(threadID string, v *browserView) uint64 {
	rev := v.rxInit().rev.Get()
	if pv := s.panels[threadID]; pv != nil && &pv.browser == v {
		rev += pv.rxInit().browserRev.Get()
	}
	return rev
}

func (v *browserView) setMenuOpen(open bool) {
	v.menuOpen = open
	v.rxInit().menuOpen.Set(open)
}

func (v *browserView) setSiteOpen(open bool) {
	v.site.open = open
	v.rxInit().siteOpen.Set(open)
}

func (v *browserView) setLibraryPage(page string) {
	v.library.page = page
}

func (v *browserView) setLibraryQuery(query string) {
	v.library.query = query
	v.rxInit().libraryQuery.Set(query)
}

func (v *browserView) setFindOpen(open bool) {
	v.findOpen = open
	v.rxInit().findOpen.Set(open)
}

func (v *browserView) setFindQuery(query string) {
	v.findQuery = query
	v.rxInit().findQuery.Set(query)
}

func (v *browserView) setAddress(tabID uint64, url string) {
	v.addressTabID, v.addressSyncedURL = tabID, url
	if isBrowserNewTabURL(url) {
		url = ""
	}
	v.addressDraft = url
	v.rxInit().address.Set(url)
}

func (s *desktop) rememberSessionBrowser(threadID string) {
	if s.composingNew || s.workbench.mode != workbenchSessions {
		return
	}
	if panel := s.panels[threadID]; panel != nil {
		panel.browser.workspaceOpen = s.prefs.ShowWorkspace && s.page == wsPageBrowser
		panel.browser.workspaceExpanded = panel.browser.workspaceOpen && s.wsExpanded
	}
}

func (s *desktop) restoreSessionBrowser(threadID string) {
	panel := s.panels[threadID]
	if panel == nil || !panel.browser.workspaceOpen {
		return
	}
	s.openWorkspacePage(wsPageBrowser)
	s.setShowWorkspace(true)
	s.setWsExpanded(panel.browser.workspaceExpanded)
	s.refreshBrowserState(threadID, &panel.browser)
}

func isBrowserNewTabURL(raw string) bool {
	u := strings.TrimSpace(strings.ToLower(raw))
	return u == "" || u == "about:blank"
}

func (s *desktop) browser(t domain.Thread, v *browserView) {
	c := ui.Current()
	rx := s.rxInit()
	active := func() browser.TabRecord {
		_ = s.browserStateRev(t.ID, v)
		tab, _ := s.activeBrowserTab(v)
		return tab
	}
	setup := func() bool {
		tab := active()
		return v.engine.Status != browser.EngineInstalled && v.engine.Status != browser.EngineReady &&
			(tab.Snapshot.TabID == 0 || tab.Residency.Phase == browser.PhaseHibernated)
	}

	// Sync the engine and retry the frame connection while the browser is mounted.
	var cancelPoll func()
	var poll func()
	poll = func() {
		s.ensureBrowserSynced(t, v)
		if !s.connected || s.ctx == nil {
			return
		}
		switch v.engine.Status {
		case browser.EngineDownloading, browser.EngineVerifying, browser.EngineConnecting:
			cancelPoll = c.After(375*time.Millisecond, poll)
		case browser.EngineReady:
			if s.browserSurface != nil && v.engine.SocketPath != "" {
				// The frame socket can disconnect independently of the daemon.
				cancelPoll = c.After(2*time.Second, poll)
			}
		}
	}
	type engineState struct {
		connected  bool
		status     browser.EngineStatus
		socketPath string
	}
	ui.Watch(func() engineState {
		_ = s.browserStateRev(t.ID, v)
		return engineState{rx.connected.Get(), v.engine.Status, v.engine.SocketPath}
	}, func(_, _ engineState) {
		if cancelPoll != nil {
			cancelPoll()
			cancelPoll = nil
		}
		poll()
	})
	ui.OnCleanup(func() {
		if cancelPoll != nil {
			cancelPoll()
		}
	})

	type browserIssue struct {
		rev   uint64
		issue string
	}
	ui.Watch(func() browserIssue {
		return browserIssue{s.browserStateRev(t.ID, v), v.issue}
	}, func(k, _ browserIssue) {
		if k.issue != "" {
			v.issue = ""
			s.pushErrorToast(k.issue)
		}
	})

	type activeState struct {
		tabID      uint64
		fullscreen bool
		hibernated bool
		ready      bool
	}
	ui.Watch(func() activeState {
		tab := active()
		connected := rx.connected.Get()
		return activeState{tab.Snapshot.TabID, tab.Snapshot.Fullscreen, tab.Residency.Phase == browser.PhaseHibernated, connected && !setup()}
	}, func(k, _ activeState) {
		if k.ready && k.tabID != 0 && k.hibernated && v.wakeRequested != k.tabID && s.ctx != nil {
			v.wakeRequested, v.wakeErr = k.tabID, ""
			s.browserTabAction(t.ID, v, k.tabID, "focus", false)
		}
		if !k.fullscreen {
			v.fullscreenSeen = 0
		} else if k.ready && v.fullscreenSeen != k.tabID {
			v.fullscreenSeen = k.tabID
			s.enterBrowserFullscreen(t.ID, v, k.tabID, true)
			s.setBrowserFullTabID(s.browserFull.tabID)
		}
	})

	type visibility struct {
		visibleTab, fastTab uint64
		dismissMenu         browserMenuID
	}
	var shown visibility
	ui.Watch(func() visibility {
		tab := active()
		id := tab.Snapshot.TabID
		ntp := isBrowserNewTabURL(tab.Snapshot.URL)
		library := v.library.page != ""
		menuOpen := v.rxInit().menuOpen.Get()
		siteOpen := v.rxInit().siteOpen.Get()
		findOpen := v.rxInit().findOpen.Get()
		showWorkspace := rx.showWorkspace.Get()
		windowHidden := rx.windowHidden.Get()
		menu := v.contextMenu(tab)
		var vis visibility
		if menu != nil && (ntp || library || menuOpen || siteOpen) {
			vis.dismissMenu = browserMenuID{id, menu.ID}
		}
		if id != 0 && showWorkspace && !windowHidden && !setup() {
			vis.visibleTab = id
			if !ntp && !findOpen && !menuOpen && !siteOpen && !library && menu == nil &&
				tab.Residency.Phase != browser.PhaseHibernated && tab.Residency.Phase != browser.PhaseWaking {
				vis.fastTab = id
			}
		}
		return vis
	}, func(next, _ visibility) {
		shown = next
		s.browserVisibleTab, s.browserFastInputTab = next.visibleTab, next.fastTab
		s.syncBrowserVisibility(next.visibleTab)
		s.syncBrowserFastInput()
		if menu := next.dismissMenu; menu.menu != 0 {
			s.finishBrowserContextMenu(v, menu.tab, menu.menu, "dismiss")
		}
	})
	ui.OnCleanup(func() {
		if shown.visibleTab != 0 && s.browserVisibleTab == shown.visibleTab {
			s.browserVisibleTab, s.browserFastInputTab = 0, 0
			s.syncBrowserVisibility(0)
			s.syncBrowserFastInput()
		}
	})

	ui.Column().Key("browser-root").Style(style.Width(style.Fill), style.Height(style.Fill), style.Grow(1), style.MinWidth(0), style.MinHeight(0)).Children(func() {
		ui.Show(setup, func() {
			s.browserSetupView(t, v)
		}, func() {
			ui.Show(func() bool {
				return rx.browserFullTabID.Get() == 0 || s.browserFull.view != v
			}, func() {
				s.browserToolbar(t, v, active)
			})
			s.browserContextBars(t, v, active)

			// Keep the find bar and menus outside the page's resize path.
			vpHost := ui.Box().Key("browser-viewport-host").Style(style.Width(style.Fill), style.Height(style.Fill), style.Grow(1), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip))
			vpHost.Draw(func(pt *ui.Painter, r ui.Rect) {
				if s.browserSurface != nil && r.W >= 1 && r.H >= 1 {
					s.browserSurface.recordViewport(r.W, r.H, pt.Scale())
				}
			})
			vpHost.Children(func() {
				ui.Show(func() bool {
					_ = s.browserStateRev(t.ID, v)
					return v.library.page != ""
				}, func() {
					ui.DynamicOn(func() bool {
						return active().Snapshot.Context.Kind == "private"
					}, func(private bool) {
						s.browserLibrary(s.palPeek(), t, v, private)
					})
				}, func() {
					ui.DynamicOn(func() uint64 {
						tab := active()
						if isBrowserNewTabURL(tab.Snapshot.URL) {
							return 0
						}
						return tab.Snapshot.TabID
					}, func(tabID uint64) {
						if tabID == 0 {
							s.browserNewTabPage(t, v, active)
						} else {
							s.browserTabSurface(t, v, tabID)
						}
					})
					s.browserFindOverlay(t, v, active, func() float32 { return vpHost.Size().Get().Width })
					type pageMenu struct {
						tabID uint64
						menu  *browser.PageContextMenu
					}
					ui.DynamicOn(func() pageMenu {
						tab := active()
						if s.browserSurface == nil || isBrowserNewTabURL(tab.Snapshot.URL) ||
							v.rxInit().menuOpen.Get() || v.rxInit().siteOpen.Get() {
							return pageMenu{}
						}
						return pageMenu{tab.Snapshot.TabID, v.contextMenu(tab)}
					}, func(key pageMenu) {
						if key.menu != nil {
							if tab, ok := v.tab(key.tabID); ok {
								s.browserPageContextMenu(t, v, tab, key.menu)
							}
						}
					})
				})
			})
		})
	})
}

func (s *desktop) browserTabSurface(t domain.Thread, v *browserView, tabID uint64) {
	tab, _ := v.tab(tabID)
	// The tab ID owns the surface. Read navigation state at the time of the shortcut.
	renderBrowserSurface(s.palPeek(), s, tab, browserSurfaceHooks{
		onFullscreen: func() { s.toggleBrowserFullscreen(t.ID, v, tabID) },
		onDevTools:   func() { s.browserNativeAction(v, tabID, "dev_tools", false) },
		onPrint:      func() { s.browserNativeAction(v, tabID, "print", false) },
		onReopenTab:  func() { s.reopenBrowserTab(t.ID, v) },
		onBookmark: func() {
			if current, ok := v.tab(tabID); ok {
				s.saveBrowserBookmark(t.ID, v, current)
			}
		},
		onLibrary:       func(page string) { s.openBrowserLibrary(t.ID, v, page) },
		onZoom:          func(dir int) { s.browserTabZoom(t.ID, v, tabID, dir) },
		onNewTab:        func() { s.openBrowserNewTab(t.ID, v, false) },
		onNewPrivateTab: func() { s.openBrowserNewTab(t.ID, v, true) },
		onCloseTab:      func() { s.closeBrowserTab(t.ID, v, tabID) },
		onReload:        func(ignoreCache bool) { s.browserTabAction(t.ID, v, tabID, "reload", ignoreCache) },
		onBack: func() {
			if current, ok := v.tab(tabID); ok && current.Snapshot.CanGoBack {
				s.browserTabAction(t.ID, v, tabID, "back", false)
			}
		},
		onForward: func() {
			if current, ok := v.tab(tabID); ok && current.Snapshot.CanGoForward {
				s.browserTabAction(t.ID, v, tabID, "forward", false)
			}
		},
		onToggleFind: func() {
			v.setMenuOpen(false)
			v.setSiteOpen(false)
			v.setFindOpen(true)
			s.bumpBrowserView(t.ID, v)
		},
		onEscape: func() bool {
			switch {
			case s.rxInit().browserFullTabID.Peek() == tabID:
				s.leaveBrowserFullscreen(true)
				s.setBrowserFullTabID(s.browserFull.tabID)
			case v.menuOpen:
				v.setMenuOpen(false)
				s.bumpBrowserView(t.ID, v)
			case v.findOpen:
				s.closeBrowserFind(t.ID, v, tabID)
			default:
				return false
			}
			return true
		},
	})

	ui.Show(func() bool {
		_ = s.browserStateRev(t.ID, v)
		current, _ := v.tab(tabID)
		return current.Residency.Phase == browser.PhaseHibernated || current.Residency.Phase == browser.PhaseWaking
	}, func() {
		ui.Column().Key("browser-wake-overlay").Style(
			style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill),
			style.Align(style.Center), style.Justify(style.Center), style.Gap(6),
			style.Background(func() style.Color { return s.pal().Surface.Alpha(0.84) }),
		).Children(func() {
			errText := func() string {
				_ = s.browserStateRev(t.ID, v)
				if v.wakeRequested == tabID {
					return v.wakeErr
				}
				return ""
			}
			ui.Show(func() bool { return errText() != "" }, func() {
				ui.Text(errText).Style(style.FontSize(12.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })))
				nebulaSecondaryButton(s.pal, "browser-retry-wake", s.trSig("Retry"), kubai.RefreshCw(), 26,
					func() bool { return !s.rxInit().connected.Get() }, func() {
						v.wakeRequested, v.wakeErr = tabID, ""
						s.bumpBrowserView(t.ID, v)
						s.browserTabAction(t.ID, v, tabID, "focus", false)
					})
			}, func() {
				ui.Text(s.trSig("Waking hibernated tab…")).Style(
					style.FontSize(12.5), style.FontWeight(560), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
			})
		})
	})
}
