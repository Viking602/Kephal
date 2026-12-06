package ui

import (
	"context"
	"strings"
	"time"

	"kephal/internal/browser"
	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

type browserView struct {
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
	s.prefs.ShowWorkspace = true
	s.wsExpanded = panel.browser.workspaceExpanded
	s.refreshBrowserState(threadID, &panel.browser)
}

func isBrowserNewTabURL(raw string) bool {
	u := strings.TrimSpace(strings.ToLower(raw))
	return u == "" || u == "about:blank"
}

// Native menus handle Escape themselves. The workspace handles its own
// shortcuts only after browser overlays and panels have had a chance to close.
func (s *desktop) browserOverlayHandlesEscape(c *ui.Context, t domain.Thread, found bool) bool {
	if !found || !s.prefs.ShowWorkspace || s.page != wsPageBrowser || s.settings ||
		s.paletteOpen || s.imageViewer.open || s.picker.open || s.needsConfirm ||
		s.handoff.open || s.reviewOpen || s.narrowSidebarDrawerOpen {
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
	if v.library.page == "" && !v.findOpen {
		return false
	}
	if c.Shortcut(0, ui.KeyEscape) {
		if v.library.page != "" {
			v.library.page = ""
		} else {
			s.closeBrowserFind(t.ID, v, tab.Snapshot.TabID)
		}
	}
	return true
}

func (s *desktop) browser(c *ui.Context, p palette, t domain.Thread, v *browserView) {
	if v.issue != "" {
		s.pushErrorToast(v.issue)
		v.issue = ""
	}
	s.ensureBrowserSynced(t, v)

	ui.Column(c.Key("browser-root")).Fill().Grow(1).MinWidth(0).MinHeight(0).Children(func() {
		activeTab, hasTab := s.activeBrowserTab(v)

		// While the Chromium runtime is not yet installed or is downloading/failing
		// and there are no active tabs, show the calm onboarding/download view cleanly.
		if v.engine.Status != browser.EngineInstalled && v.engine.Status != browser.EngineReady &&
			(!hasTab || activeTab.Residency.Phase == browser.PhaseHibernated) {
			s.browserSetupView(c, p, t, v)
			return
		}

		var activePtr *browser.TabRecord
		if hasTab {
			activePtr = &activeTab
			if activeTab.Residency.Phase == browser.PhaseHibernated && s.connected && s.ctx != nil &&
				v.wakeRequested != activeTab.Snapshot.TabID {
				v.wakeRequested = activeTab.Snapshot.TabID
				v.wakeErr = ""
				s.browserTabAction(t.ID, v, activeTab.Snapshot.TabID, "focus", false)
			}
		}

		if hasTab && activeTab.Snapshot.Fullscreen {
			if v.fullscreenSeen != activeTab.Snapshot.TabID {
				v.fullscreenSeen = activeTab.Snapshot.TabID
				s.enterBrowserFullscreen(t.ID, v, v.fullscreenSeen, true)
			}
		} else {
			v.fullscreenSeen = 0
		}
		if s.browserFull.view != v {
			s.browserToolbar(c, p, t, v, activePtr)
		}

		if hasTab {
			s.browserContextBars(c, p, t, v, activeTab)
		}

		showNTP := !hasTab || isBrowserNewTabURL(activeTab.Snapshot.URL)
		contextMenu := v.contextMenu(activeTab)
		if contextMenu != nil && (showNTP || v.library.page != "" || v.menuOpen || v.site.open) {
			s.finishBrowserContextMenu(v, activeTab.Snapshot.TabID, contextMenu.ID, "dismiss")
			contextMenu = nil
		}
		if hasTab && s.prefs.ShowWorkspace && !s.windowHidden {
			s.browserVisibleTab = activeTab.Snapshot.TabID
			if !showNTP &&
				!v.findOpen && !v.menuOpen && !v.site.open && v.library.page == "" && contextMenu == nil &&
				activeTab.Residency.Phase != browser.PhaseHibernated &&
				activeTab.Residency.Phase != browser.PhaseWaking {
				s.browserFastInputTab = activeTab.Snapshot.TabID
			}
		}

		// Keep the find bar and page menu outside the page's resize path.
		vpHost := ui.Box(c.Key("browser-viewport-host")).Fill().Grow(1).MinWidth(0).MinHeight(0).Clip()
		vpHost.Draw(func(pt *ui.Painter, r ui.Rect) {
			if s.browserSurface != nil && r.W >= 1 && r.H >= 1 {
				s.browserSurface.recordViewport(r.W, r.H, pt.Scale())
			}
		})
		vpHost.Children(func() {
			if v.library.page != "" {
				s.browserLibrary(c, p, t, v, hasTab && activeTab.Snapshot.Context.Kind == "private")
				return
			}
			if showNTP {
				s.browserNewTabPage(c, p, t, v, activePtr)
			} else {
				tabID := activeTab.Snapshot.TabID
				renderBrowserSurface(c, p, s, activeTab, browserSurfaceHooks{
					onFullscreen: func() { s.toggleBrowserFullscreen(t.ID, v, tabID) },
					onDevTools:   func() { s.browserNativeAction(v, tabID, "dev_tools", false) },
					onPrint:      func() { s.browserNativeAction(v, tabID, "print", false) },
					onReopenTab:  func() { s.reopenBrowserTab(t.ID, v) },
					onBookmark:   func() { s.saveBrowserBookmark(t.ID, v, activeTab) },
					onLibrary:    func(page string) { s.openBrowserLibrary(t.ID, v, page) },
					onZoom: func(dir int) {
						s.browserTabZoom(t.ID, v, tabID, dir)
					},
					onNewTab: func() {
						s.openBrowserNewTab(t.ID, v, false)
					},
					onNewPrivateTab: func() {
						s.openBrowserNewTab(t.ID, v, true)
					},
					onCloseTab: func() {
						s.closeBrowserTab(t.ID, v, tabID)
					},
					onReload: func(ignoreCache bool) {
						s.browserTabAction(t.ID, v, tabID, "reload", ignoreCache)
					},
					onBack: func() {
						if activeTab.Snapshot.CanGoBack {
							s.browserTabAction(t.ID, v, tabID, "back", false)
						}
					},
					onForward: func() {
						if activeTab.Snapshot.CanGoForward {
							s.browserTabAction(t.ID, v, tabID, "forward", false)
						}
					},
					onToggleFind: func() {
						v.menuOpen = false
						v.findOpen = true
					},
					onEscape: func() bool {
						if s.browserFull.tabID == tabID {
							s.leaveBrowserFullscreen(true)
							return true
						}
						if v.menuOpen {
							v.menuOpen = false
							return true
						}
						if v.findOpen {
							s.closeBrowserFind(t.ID, v, tabID)
							return true
						}
						return false
					},
				})
				if activeTab.Residency.Phase == browser.PhaseHibernated || activeTab.Residency.Phase == browser.PhaseWaking {
					ui.Column(c.Key("browser-wake-overlay")).Absolute().Fill().Center().Gap(6).
						Background(p.Surface.Alpha(0.84)).Children(func() {
						if v.wakeRequested == tabID && v.wakeErr != "" {
							ui.Text(c, v.wakeErr).FontSize(12.5).TextColor(p.Danger)
							nebulaSecondaryButton(c, p, "browser-retry-wake", s.tr("Retry"), nil, 26, !s.connected, func() {
								v.wakeRequested, v.wakeErr = 0, ""
							})
							return
						}
						ui.Text(c, s.tr("Waking hibernated tab…")).FontSize(12.5).FontWeight(560).TextColor(p.Text)
					})
				}
			}

			if v.findOpen && hasTab {
				s.browserFindOverlay(c, p, t, v, activeTab)
			}
			if contextMenu != nil && s.browserSurface != nil {
				s.browserPageContextMenu(c, p, t, v, activeTab, contextMenu)
			}
		})
	})
}
