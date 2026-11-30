package ui

import (
	"strings"
	"time"

	"vortex/internal/browser"
	"vortex/internal/domain"

	"github.com/egoist/mygo/ui"
)

type browserView struct {
	loaded            bool
	refreshing        bool
	refreshPending    bool
	prewarmed         bool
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
	menuOpen          bool
	site              browserSiteView
	dialogInput       string
	dialogID          uint64
	installSource     string
	issue             string
	postOverride      func(func())
}

func isBrowserNewTabURL(raw string) bool {
	u := strings.TrimSpace(strings.ToLower(raw))
	return u == "" || u == "about:blank"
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
		if !hasTab && v.engine.Status != browser.EngineInstalled && v.engine.Status != browser.EngineReady {
			s.browserSetupView(c, p, t, v)
			return
		}

		var activePtr *browser.TabRecord
		if hasTab {
			activePtr = &activeTab
		}

		s.browserToolbar(c, p, t, v, activePtr)

		if hasTab {
			s.browserContextBars(c, p, t, v, activeTab)
		}

		showNTP := !hasTab || isBrowserNewTabURL(activeTab.Snapshot.URL)
		if hasTab && s.prefs.ShowWorkspace && !s.windowHidden {
			s.browserVisibleTab = activeTab.Snapshot.TabID
			if !showNTP &&
				!v.findOpen && !v.menuOpen && !v.site.open &&
				activeTab.Residency.Phase != browser.PhaseHibernated &&
				activeTab.Residency.Phase != browser.PhaseWaking {
				s.browserFastInputTab = activeTab.Snapshot.TabID
			}
		}

		// Viewport host: holds either the live Chromium SHM surface or Chrome New Tab Page,
		// plus floating Chrome overlays (Find bar & 3-dot Menu) that never shift page layout.
		vpHost := ui.Box(c.Key("browser-viewport-host")).Fill().Grow(1).MinWidth(0).MinHeight(0).Clip()
		vpHost.Draw(func(pt *ui.Painter, r ui.Rect) {
			if s.browserSurface != nil && r.W >= 1 && r.H >= 1 {
				s.browserSurface.recordViewport(r.W, r.H, pt.Scale())
			}
		})
		vpHost.Children(func() {
			if showNTP {
				s.browserNewTabPage(c, p, t, v, activePtr)
			} else {
				tabID := activeTab.Snapshot.TabID
				renderBrowserSurface(c, p, s, activeTab, browserSurfaceHooks{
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
						if v.menuOpen {
							v.menuOpen = false
							return true
						}
						if v.findOpen {
							v.findOpen = false
							v.findQuery = ""
							s.browserFind(t.ID, v, tabID, "", true, false)
							return true
						}
						return false
					},
				})
				if activeTab.Residency.Phase == browser.PhaseHibernated || activeTab.Residency.Phase == browser.PhaseWaking {
					ui.Column(c.Key("browser-wake-overlay")).Absolute().Fill().Center().Gap(6).
						Background(p.Surface.Alpha(0.84)).Children(func() {
						ui.Text(c, s.tr("Waking hibernated tab…")).FontSize(12.5).FontWeight(560).TextColor(p.Text)
					})
				}
			}

			if v.findOpen && hasTab {
				s.browserFindOverlay(c, p, t, v, activeTab)
			}
			if v.menuOpen {
				s.browserMenuOverlay(c, p, t, v, activePtr)
			}
		})
	})
}
