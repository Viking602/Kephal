package ui

import (
	"encoding/base64"
	"fmt"
	"slices"
	"strings"
	"time"

	"vortex/internal/app"
	"vortex/internal/browser"
	"vortex/internal/browser/policy"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

const agentPromptGuardWindow = 500 * time.Millisecond

func (s *desktop) ensureBrowserSynced(t domain.Thread, v *browserView) {
	if !s.connected {
		return
	}
	now := time.Now()
	if v.lastThreadID != t.ID {
		v.lastThreadID = t.ID
		v.loaded = false
		v.autoOpenedDefault = false
		v.openingTabs = 0
		v.activeTabID = 0
		v.addressTabID = 0
		v.addressSyncedURL = ""
	}
	if !v.loaded && !v.refreshing {
		s.refreshBrowserState(t.ID, v)
		return
	}
	// The engine can stay ready when the GUI's separate surface connection is lost.
	if v.loaded && s.ctx != nil && v.engine.Status == browser.EngineReady && v.engine.SocketPath != "" {
		s.browserSurface.syncConnect(s.ctx, v.engine.SocketPath, true, s.postSafe)
	}
	// Poll periodically while downloading/extracting/connecting so progress bar updates smoothly.
	if (v.engine.Status == browser.EngineDownloading ||
		v.engine.Status == browser.EngineVerifying ||
		v.engine.Status == browser.EngineConnecting) &&
		!v.refreshing && now.Sub(v.lastPollAt) > 350*time.Millisecond {
		s.refreshBrowserState(t.ID, v)
	}
}

func (s *desktop) refreshActiveBrowser() {
	if t, ok := s.current(); ok {
		pv := s.panel(t.ID)
		s.refreshBrowserState(t.ID, &pv.browser)
	}
}

func (s *desktop) postBrowser(v *browserView, fn func()) {
	if v != nil && v.postOverride != nil {
		v.postOverride(fn)
		return
	}
	s.post(fn)
}

func (s *desktop) refreshBrowserState(threadID string, v *browserView) {
	if v == nil || s.ctx == nil || !s.connected {
		return
	}
	if v.refreshing {
		v.refreshPending = true
		return
	}
	v.refreshing = true
	v.lastPollAt = time.Now()
	revision := v.tabRevision
	go func() {
		var resp app.BrowserStateResponse
		err := s.client.Call(s.ctx, "browser.status", "", app.BrowserTabsParams{ThreadID: threadID}, &resp)
		s.postBrowser(v, func() {
			v.refreshing = false
			stale := revision != v.tabRevision
			if v.refreshPending || stale {
				v.refreshPending = false
				defer s.refreshBrowserState(threadID, v)
			}
			if stale {
				return
			}
			if err != nil {
				return
			}
			v.loaded = true
			v.engine = resp.Engine
			v.tabs = resp.Tabs
			for tabID, closePreview := range v.previewClosers {
				if _, ok := v.tab(tabID); !ok {
					closePreview()
					delete(v.previewClosers, tabID)
				}
			}
			if len(v.tabs) > 0 {
				v.autoOpenedDefault = true
			}
			s.reconcileActiveBrowserTab(v)
			if s.browserSurface != nil {
				ready := resp.Engine.Status == browser.EngineReady && resp.Engine.SocketPath != ""
				s.browserSurface.syncConnect(s.ctx, resp.Engine.SocketPath, ready, s.postSafe)
			}
			// Silently pre-warm the sidecar & headless Chromium as soon as the user opens
			// the Browser panel so the first tab opens near-instantly.
			if resp.Engine.Status == browser.EngineInstalled && !v.prewarmed {
				v.prewarmed = true
				s.ensureBrowserEngine(threadID, v)
			}
			s.openReadyLocalPreviews(threadID, v)
			// Materialize the default 1st "New Tab" once the engine is ready so the tab
			// shown on screen is immediately backed by a real tab (and clicking "+" adds Tab 2).
			if resp.Engine.Status == browser.EngineReady && len(v.tabs) == 0 && !v.autoOpenedDefault && v.openingTabs == 0 {
				v.autoOpenedDefault = true
				s.openBrowserTab(threadID, v, "about:blank", false)
			}
		})
	}()
}

func (s *desktop) reconcileActiveBrowserTab(v *browserView) {
	if len(v.tabs) == 0 {
		v.activeTabID = 0
		return
	}
	for _, tab := range v.tabs {
		if tab.Snapshot.TabID == v.activeTabID {
			return
		}
	}
	v.activeTabID = v.tabs[len(v.tabs)-1].Snapshot.TabID
}

func (v *browserView) tab(id uint64) (browser.TabRecord, bool) {
	for _, tab := range v.tabs {
		if tab.Snapshot.TabID == id {
			return tab, true
		}
	}
	return browser.TabRecord{}, false
}

func (s *desktop) activeBrowserTab(v *browserView) (browser.TabRecord, bool) {
	if tab, ok := v.tab(v.activeTabID); ok {
		return tab, true
	}
	if len(v.tabs) > 0 {
		return v.tabs[0], true
	}
	return browser.TabRecord{}, false
}

func (s *desktop) browserTabTitle(tab browser.TabRecord) string {
	if isBrowserNewTabURL(tab.Snapshot.URL) {
		return s.tr("New Tab")
	}
	if title := strings.TrimSpace(tab.Snapshot.Title); title != "" {
		return title
	}
	return displayElidedURL(tab.Snapshot.URL, 60)
}

func (s *desktop) selectBrowserTab(threadID string, v *browserView, tabID uint64) {
	if v.activeTabID == tabID {
		return
	}
	v.menuOpen, v.findOpen, v.findQuery = false, false, ""
	v.activeTabID = tabID
	v.revealTabID = tabID
	if s.browserSurface != nil {
		s.browserSurface.clearLastResize(tabID)
	}
	if s.connected && s.ctx != nil {
		s.browserTabAction(threadID, v, tabID, "focus", false)
	}
}

func (s *desktop) syncBrowserVisibility(visibleTabID uint64) {
	if s.browserSurface != nil {
		s.browserSurface.setVisibleTab(visibleTabID)
	}
	if !s.connected || s.ctx == nil {
		return
	}
	if s.browserVisibilityPending || s.browserLastVisibleTab == visibleTabID {
		return
	}
	s.browserVisibilityPending = true
	s.browserLastVisibleTab = visibleTabID
	var ids []uint64
	if visibleTabID != 0 {
		ids = []uint64{visibleTabID}
	}
	go func() {
		_ = s.client.Call(s.ctx, "browser.visible", "", app.BrowserVisibleParams{TabIDs: ids}, nil)
		s.postSafe(func() {
			s.browserVisibilityPending = false
			s.syncBrowserVisibility(s.browserVisibleTab)
		})
	}()
}

func (s *desktop) openBrowserTab(threadID string, v *browserView, rawURL string, private bool) {
	s.openBrowserTabWithPreview(threadID, v, rawURL, private, nil)
}

func (s *desktop) openBrowserTabWithPreview(threadID string, v *browserView, rawURL string, private bool, closePreview func()) {
	if !s.connected || s.ctx == nil {
		if closePreview != nil {
			closePreview()
		}
		return
	}
	target := strings.TrimSpace(rawURL)
	if target == "" {
		target = "about:blank"
	}
	v.autoOpenedDefault = true
	v.openingTabs++
	wPt, hPt, sc := s.browserSurface.preferredViewport()
	go func() {
		var rec browser.TabRecord
		err := s.client.Call(s.ctx, "browser.open", "", app.BrowserOpenParams{
			ThreadID: threadID,
			URL:      target,
			WidthPt:  wPt,
			HeightPt: hPt,
			Scale:    sc,
			Focused:  true,
			Private:  private,
		}, &rec)
		s.postBrowser(v, func() {
			if v.openingTabs > 0 {
				v.openingTabs--
			}
			if err != nil {
				if closePreview != nil {
					closePreview()
				}
				s.pushErrorToast(err.Error())
				return
			}
			if closePreview != nil {
				if v.previewClosers == nil {
					v.previewClosers = make(map[uint64]func())
				}
				v.previewClosers[rec.Snapshot.TabID] = closePreview
			}
			if s.browserSurface != nil {
				s.browserSurface.clearLastResize(rec.Snapshot.TabID)
			}
			v.activeTabID = rec.Snapshot.TabID
			v.revealTabID = rec.Snapshot.TabID
			v.addressTabID = rec.Snapshot.TabID
			v.addressSyncedURL = rec.Snapshot.URL
			if isBrowserNewTabURL(rec.Snapshot.URL) {
				v.addressDraft = ""
			} else {
				v.addressDraft = rec.Snapshot.URL
			}
			found := false
			for i := range v.tabs {
				if v.tabs[i].Snapshot.TabID == rec.Snapshot.TabID {
					v.tabs[i] = rec
					found = true
					break
				}
			}
			if !found {
				v.tabs = append(v.tabs, rec)
			}
			v.tabRevision++
			s.refreshBrowserState(threadID, v)
		})
	}()
}

// openBrowserNewTab handles explicit user "+ New Tab" / "New Private Tab" actions.
// When the UI is currently displaying the default placeholder New Tab (0 backend tabs
// and none in flight), it materializes that default 1st tab first and then adds the
// new focused 2nd tab right beside it so "+" always appends a new tab as expected.
func (s *desktop) openBrowserNewTab(threadID string, v *browserView, private bool) {
	if !s.connected || s.ctx == nil {
		return
	}
	if len(v.tabs)+v.openingTabs > 0 {
		s.openBrowserTab(threadID, v, "about:blank", private)
		return
	}
	v.autoOpenedDefault = true
	v.openingTabs += 2
	wPt, hPt, sc := s.browserSurface.preferredViewport()
	go func() {
		var firstRec, secondRec browser.TabRecord
		err := s.client.Call(s.ctx, "browser.open", "", app.BrowserOpenParams{
			ThreadID: threadID,
			URL:      "about:blank",
			WidthPt:  wPt,
			HeightPt: hPt,
			Scale:    sc,
			Focused:  false,
			Private:  false,
		}, &firstRec)
		if err == nil {
			err = s.client.Call(s.ctx, "browser.open", "", app.BrowserOpenParams{
				ThreadID: threadID,
				URL:      "about:blank",
				WidthPt:  wPt,
				HeightPt: hPt,
				Scale:    sc,
				Focused:  true,
				Private:  private,
			}, &secondRec)
		}
		s.postBrowser(v, func() {
			if v.openingTabs >= 2 {
				v.openingTabs -= 2
			} else {
				v.openingTabs = 0
			}
			if err != nil {
				s.pushErrorToast(err.Error())
				if firstRec.Snapshot.TabID != 0 {
					s.refreshBrowserState(threadID, v)
				}
				return
			}
			appendRec := func(rec browser.TabRecord) {
				if rec.Snapshot.TabID == 0 {
					return
				}
				for i := range v.tabs {
					if v.tabs[i].Snapshot.TabID == rec.Snapshot.TabID {
						v.tabs[i] = rec
						return
					}
				}
				v.tabs = append(v.tabs, rec)
			}
			appendRec(firstRec)
			appendRec(secondRec)
			if s.browserSurface != nil {
				s.browserSurface.clearLastResize(secondRec.Snapshot.TabID)
			}
			v.activeTabID = secondRec.Snapshot.TabID
			v.revealTabID = secondRec.Snapshot.TabID
			v.tabRevision++
			v.addressTabID = secondRec.Snapshot.TabID
			v.addressSyncedURL = secondRec.Snapshot.URL
			v.addressDraft = ""
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) closeBrowserTab(threadID string, v *browserView, tabID uint64) {
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	go func() {
		err := s.client.Call(s.ctx, "browser.close", "", app.BrowserTabIDParams{TabID: tabID}, nil)
		s.postBrowser(v, func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			if closePreview := v.previewClosers[tabID]; closePreview != nil {
				closePreview()
				delete(v.previewClosers, tabID)
			}
			if s.browserSurface != nil {
				s.browserSurface.dropTab(tabID)
			}

			order := s.workspaceTabKeys(v)
			i := slices.Index(order, workspaceTabKey{page: wsPageBrowser, browserID: tabID})
			var neighbor workspaceTabKey
			switch {
			case i >= 0 && i+1 < len(order):
				neighbor = order[i+1]
			case i > 0:
				neighbor = order[i-1]
			}
			v.tabs = slices.DeleteFunc(v.tabs, func(tab browser.TabRecord) bool { return tab.Snapshot.TabID == tabID })
			v.tabRevision++
			t, found := s.current()
			t, found = s.workspaceTarget(t, found)
			inWorkspace := found && t.ID == threadID
			wasSelected := inWorkspace && s.page == wsPageBrowser && v.activeTabID == tabID
			if inWorkspace && len(v.tabs) == 0 && v.openingTabs == 0 {
				s.closeWorkspaceTab(wsPageBrowser)
			}
			if v.activeTabID == tabID {
				v.activeTabID = 0
				v.menuOpen, v.findOpen, v.findQuery = false, false, ""
				s.reconcileActiveBrowserTab(v)
			}
			if wasSelected && len(order) > 1 && i >= 0 {
				s.selectWorkspaceTab(t, v, neighbor)
			}
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) navigateBrowserTab(threadID string, v *browserView, tabID uint64, rawURL string) {
	if !s.connected || s.ctx == nil {
		return
	}
	target := strings.TrimSpace(rawURL)
	if target == "" {
		return
	}
	if tabID == 0 {
		s.openBrowserTab(threadID, v, target, false)
		return
	}
	go func() {
		err := s.client.Call(s.ctx, "browser.navigate", "", app.BrowserNavigateParams{
			TabID: tabID,
			URL:   target,
		}, nil)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) browserTabAction(threadID string, v *browserView, tabID uint64, act string, ignoreCache bool) {
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	go func() {
		err := s.client.Call(s.ctx, "browser.action", "", app.BrowserActionParams{
			TabID:       tabID,
			Action:      act,
			IgnoreCache: ignoreCache,
		}, nil)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) browserTabZoom(threadID string, v *browserView, tabID uint64, dir int) {
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	go func() {
		var factor float64
		err := s.client.Call(s.ctx, "browser.zoom", "", app.BrowserZoomParams{
			TabID: tabID,
			Dir:   dir,
		}, &factor)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) browserFind(threadID string, v *browserView, tabID uint64, query string, forward, findNext bool) {
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	go func() {
		_ = s.client.Call(s.ctx, "browser.find", "", app.BrowserFindParams{
			TabID:    tabID,
			Query:    query,
			Forward:  forward,
			FindNext: findNext,
		}, nil)
		s.post(func() { s.refreshBrowserState(threadID, v) })
	}()
}

func (s *desktop) browserAnswerDialog(threadID string, v *browserView, tabID, dialogID uint64, accept bool, text string) {
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	go func() {
		err := s.client.Call(s.ctx, "browser.dialog", "", app.BrowserDialogParams{
			TabID:  tabID,
			ID:     dialogID,
			Accept: accept,
			Text:   text,
		}, nil)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			v.dialogInput = ""
			v.dialogID = 0
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) browserAnswerPermission(threadID string, v *browserView, tabID, permID uint64, allow, dismiss, persist bool) {
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	go func() {
		err := s.client.Call(s.ctx, "browser.permission", "", app.BrowserPermissionParams{
			TabID:   tabID,
			ID:      permID,
			Allow:   allow,
			Dismiss: dismiss,
			Persist: persist,
		}, nil)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) startBrowserInstall(threadID string, v *browserView) {
	if !s.connected || s.ctx == nil {
		return
	}
	src := strings.TrimSpace(v.installSource)
	go func() {
		var st browser.InstallState
		err := s.client.Call(s.ctx, "browser.install", "", app.BrowserInstallParams{SourceURL: src}, &st)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			v.engine.Install = st
			v.engine.Status = st.Status
			s.refreshBrowserState(threadID, v)
		})
	}()
}

func (s *desktop) ensureBrowserEngine(threadID string, v *browserView) {
	if !s.connected || s.ctx == nil {
		return
	}
	go func() {
		var info browser.ConnectInfo
		err := s.client.Call(s.ctx, "browser.ensure", "", nil, &info)
		s.post(func() {
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			v.engine = info
			s.refreshBrowserState(threadID, v)
		})
	}()
}

// isAgentPromptGuarded enforces the 500ms anti-misclick window after an
// agent-driven tab first becomes visible before high-risk prompts can be accepted.
func isAgentPromptGuarded(tab browser.TabRecord) bool {
	if !tab.Snapshot.AgentDriven || tab.RevealedAt.IsZero() {
		return false
	}
	return time.Since(tab.RevealedAt) < agentPromptGuardWindow
}

func displayElidedURL(raw string, maxHost int) string {
	scheme, host, rest, _ := policy.ElideHostLeft(raw, maxHost)
	if scheme == "" {
		return host
	}
	return host + rest
}

type chromePalette struct {
	toolbarBg      ui.Color
	toolbarBorder  ui.Color
	omniboxBg      ui.Color
	omniboxBorder  ui.Color
	omniboxHoverBg ui.Color
	omniboxFocusBg ui.Color
	navIcon        ui.Color
	ntpBg          ui.Color
	ntpSearchBg    ui.Color
	ntpTileBg      ui.Color
	ntpTileHoverBg ui.Color
	privateTint    ui.Color
	privateBg      ui.Color
}

func resolveBrowserChromePalette(p palette, isPrivate bool) chromePalette {
	if p.Dark {
		cp := chromePalette{
			toolbarBg:      ui.RGB(34, 36, 41),
			toolbarBorder:  ui.RGBA(255, 255, 255, 0.10),
			omniboxBg:      ui.RGB(43, 45, 51),
			omniboxBorder:  ui.RGBA(255, 255, 255, 0.07),
			omniboxHoverBg: ui.RGB(51, 54, 60),
			omniboxFocusBg: ui.RGB(37, 39, 45),
			navIcon:        ui.RGB(174, 179, 186),
			ntpBg:          ui.RGB(32, 34, 41),
			ntpSearchBg:    ui.RGB(43, 46, 55),
			ntpTileBg:      ui.RGB(47, 51, 61),
			ntpTileHoverBg: ui.RGB(58, 63, 76),
			privateTint:    ui.RGB(196, 172, 255),
			privateBg:      ui.RGBA(139, 92, 246, 0.22),
		}
		if isPrivate {
			cp.toolbarBg = ui.RGB(41, 36, 52)
			cp.omniboxBg = ui.RGB(49, 43, 62)
			cp.omniboxHoverBg = ui.RGB(58, 51, 72)
			cp.omniboxFocusBg = ui.RGB(38, 32, 50)
			cp.ntpBg = ui.RGB(29, 25, 42)
			cp.ntpSearchBg = ui.RGB(44, 38, 60)
		}
		return cp
	}
	cp := chromePalette{
		toolbarBg:      ui.RGB(253, 253, 252),
		toolbarBorder:  ui.RGBA(31, 38, 35, 0.12),
		omniboxBg:      ui.RGB(246, 247, 245),
		omniboxBorder:  ui.RGBA(31, 38, 35, 0.065),
		omniboxHoverBg: ui.RGB(238, 240, 237),
		omniboxFocusBg: ui.RGB(255, 255, 255),
		navIcon:        ui.RGB(90, 97, 94),
		ntpBg:          ui.RGB(255, 255, 255),
		ntpSearchBg:    ui.RGB(255, 255, 255),
		ntpTileBg:      ui.RGB(241, 243, 247),
		ntpTileHoverBg: ui.RGB(230, 235, 243),
		privateTint:    ui.RGB(109, 40, 217),
		privateBg:      ui.RGBA(109, 40, 217, 0.11),
	}
	if isPrivate {
		cp.toolbarBg = ui.RGB(251, 249, 255)
		cp.omniboxBg = ui.RGB(245, 241, 250)
		cp.omniboxHoverBg = ui.RGB(238, 232, 246)
		cp.ntpBg = ui.RGB(251, 249, 255)
	}
	return cp
}

const browserToolbarButtonSize = 30

func styleBrowserChromeButton(btn ui.Element, p palette, cp chromePalette, active, reduceMotion bool) ui.Color {
	btn.Cursor(ui.CursorPointer).Background(ui.Transparent)
	if !reduceMotion {
		btn.Transition(ui.ElementTransition{Duration: 120 * time.Millisecond, Ease: ui.EaseOut, Colors: true})
	}
	if active {
		btn.Background(p.Accent.Alpha(0.12))
		return p.Accent
	}
	if btn.Pressed() || btn.Hovered() {
		btn.Background(cp.omniboxHoverBg)
		return p.Text
	}
	return cp.navIcon
}

type browserTabIcon struct {
	data  string
	image ui.ImageSource
}

func renderBrowserTabIcon(c *ui.Context, p palette, tabRec browser.TabRecord, fg ui.Color, reduceMotion bool) {
	host := ui.Box(c.Key("browser-tab-icon")).Size(16, 16).Center().Shrink(0)
	cached := ui.Local(host, "favicon", func() browserTabIcon { return browserTabIcon{} })
	data := tabRec.Snapshot.Favicon
	if cached.data != data {
		*cached = browserTabIcon{data: data}
		mime, encoded, ok := strings.Cut(data, ",")
		if ok && (mime == "data:image/png;base64" || mime == "data:image/svg+xml;base64") {
			if raw, err := base64.StdEncoding.DecodeString(encoded); err == nil {
				cached.image, _ = ui.DecodeImage(raw)
			}
		}
	}
	private := tabRec.Snapshot.Context.Kind == "private"
	kindKey := "globe"
	switch {
	case cached.image != nil:
		kindKey = "fav"
	case private:
		kindKey = "private"
	case isBrowserNewTabURL(tabRec.Snapshot.URL):
		kindKey = "chrome"
	}
	host.Children(func() {
		slot := ui.Box(c.Key("browser-tab-icon-slot-" + kindKey)).Absolute().Fill().Center()
		if !reduceMotion {
			slot.Transition(ui.ElementTransition{
				Duration: 180 * time.Millisecond,
				Ease:     ui.EaseOut,
				Enter:    &ui.Motion{Opacity: 0, Scale: 0.85},
				Exit:     &ui.Motion{Opacity: 0, Scale: 0.85},
			})
		}
		slot.Children(func() {
			switch kindKey {
			case "fav":
				img := ui.Image(c.Key("browser-favicon"), cached.image).Size(16, 16).Fit(ui.Contain)
				if !reduceMotion {
					img.ContentTransition(ui.ContentTransition{
						Animation: &ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut},
					})
				}
			case "private":
				ui.Icon(c, kubai.ShieldCheck()).FontSize(12.5).TextColor(resolveBrowserChromePalette(p, true).privateTint)
			case "chrome":
				runtimeLogo(c, "chrome", 13.5)
			default:
				ui.Icon(c, kubai.Globe()).FontSize(12.5).TextColor(fg)
			}
		})
		if tabRec.Unseen {
			ui.Box(c).Absolute().Bottom(0).Right(0).Size(6, 6).Radius(3).Background(p.Accent).IgnoreInput(true)
		}
		if private && cached.image != nil {
			ui.Icon(c, kubai.ShieldCheck()).Absolute().Top(0).Right(0).FontSize(8).
				Background(p.Surface).TextColor(resolveBrowserChromePalette(p, true).privateTint).IgnoreInput(true)
		}
	})
}

// browserToolbar renders the active workspace tab's address and navigation controls.
func (s *desktop) browserToolbar(c *ui.Context, p palette, t domain.Thread, v *browserView, activeTab *browser.TabRecord) {
	hasTab := activeTab != nil
	var tabID uint64
	var canBack, canFwd, loading, isPrivate bool
	var curURL string
	var zoom float64 = 1.0
	if hasTab {
		tabID = activeTab.Snapshot.TabID
		canBack = activeTab.Snapshot.CanGoBack
		canFwd = activeTab.Snapshot.CanGoForward
		loading = activeTab.Snapshot.Loading
		curURL = activeTab.Snapshot.URL
		isPrivate = activeTab.Snapshot.Context.Kind == "private"
		if activeTab.Snapshot.Zoom > 0 {
			zoom = activeTab.Snapshot.Zoom
		}
	}
	cp := resolveBrowserChromePalette(p, isPrivate)
	reduceMotion := s.reduceMotion(c)
	isHTTP := strings.HasPrefix(strings.ToLower(curURL), "http://") || strings.HasPrefix(strings.ToLower(curURL), "https://")
	isNTP := !hasTab || isBrowserNewTabURL(curURL)
	if isNTP {
		loading = false
	}

	ui.Column(c.Key("browser-toolbar-wrap")).FillWidth().Background(cp.toolbarBg).
		BorderWidth(0, 0, 1, 0).BorderColor(cp.toolbarBorder).Children(func() {
		ui.Row(c.Key("browser-toolbar")).FillWidth().Height(42).Padding(0, 10).Gap(7).
			AlignItems(ui.Center).Children(func() {
			chromeIconBtn := func(key, label string, ic *ui.SVG, disabled, active bool, onClick func()) {
				btn := ui.ButtonBase(c.Key(key)).Label(label).Size(browserToolbarButtonSize, browserToolbarButtonSize).
					Radius(7).Center().Shrink(0).Disabled(disabled)
				var col ui.Color
				if disabled {
					col = cp.navIcon.Alpha(0.36)
					if !reduceMotion {
						btn.Transition(ui.ElementTransition{Duration: 140 * time.Millisecond, Ease: ui.EaseOut, Colors: true})
					}
				} else {
					col = styleBrowserChromeButton(btn, p, cp, active, reduceMotion)
				}
				btn.Children(func() {
					if ic == nil {
						wsSpinnerRing(c, p, "browser-reload-spinner", 14, col, reduceMotion)
					} else {
						ui.Icon(c, ic).FontSize(14).TextColor(col)
					}
				}).OnClick(onClick)
			}

			// Left navigation cluster: Back, Forward, Reload/Stop
			ui.Row(c.Key("bnav-cluster")).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				chromeIconBtn("bnav-back", s.tr("Back"), kubai.ArrowLeft(), !hasTab || !canBack, false, func() {
					v.menuOpen = false
					s.browserTabAction(t.ID, v, tabID, "back", false)
				})
				chromeIconBtn("bnav-fwd", s.tr("Forward"), kubai.ArrowRight(), !hasTab || !canFwd, false, func() {
					v.menuOpen = false
					s.browserTabAction(t.ID, v, tabID, "forward", false)
				})
				if loading {
					chromeIconBtn("bnav-reload", s.tr("Stop"), nil, false, false, func() {
						v.menuOpen = false
						s.browserTabAction(t.ID, v, tabID, "stop", false)
					})
				} else {
					chromeIconBtn("bnav-reload", s.tr("Reload"), kubai.RotateCw(), !hasTab || isNTP, false, func() {
						v.menuOpen = false
						s.browserTabAction(t.ID, v, tabID, "reload", false)
					})
				}
			})

			// Sync address draft before TextInputBase renders so URL updates appear on frame 1
			if !v.addressFocused && (v.addressTabID != tabID || v.addressSyncedURL != curURL) {
				v.addressTabID = tabID
				v.addressSyncedURL = curURL
				if isBrowserNewTabURL(curURL) {
					v.addressDraft = ""
				} else {
					v.addressDraft = curURL
				}
			}

			omnibox := ui.Row(c.Key("bnav-omnibox")).Grow(1).MinWidth(0).Height(28).Padding(0, 8, 0, 3).Gap(4).
				Radius(7).AlignItems(ui.Center).Clip().
				Background(cp.omniboxBg).Border(1, cp.omniboxBorder)
			if !reduceMotion {
				omnibox.Transition(ui.ElementTransition{Duration: 140 * time.Millisecond, Ease: ui.EaseOut, Colors: true})
			}

			var addrInput ui.Element
			omnibox.Children(func() {
				s.browserSiteBadge(c, p, v, activeTab, cp, reduceMotion)

				addrInput = ui.TextInputBase(c.Key("browser-address-input"), &v.addressDraft).
					Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text.Mix(cp.navIcon, 0.27)).
					FocusRing(false).Label(s.tr("Address bar")).
					Placeholder(s.tr("Search or enter web address")).
					PlaceholderColor(cp.navIcon.Alpha(0.86)).
					OnSubmit(func() {
						v.menuOpen = false
						s.navigateBrowserTab(t.ID, v, tabID, v.addressDraft)
					})

				// Private / Incognito pill inside Omnibox
				if isPrivate {
					ui.Row(c.Key("bnav-private-pill")).Height(20).Padding(0, 7).Gap(4).Radius(10).
						AlignItems(ui.Center).Shrink(0).Background(cp.privateBg).Children(func() {
						ui.Icon(c, kubai.ShieldCheck()).FontSize(10.5).TextColor(cp.privateTint)
						ui.Text(c, s.tr("Private")).FontSize(10.5).FontWeight(580).TextColor(cp.privateTint).SingleLine()
					})
				}

				// Chrome Zoom pill inside Omnibox when zoomed != 100%
				if hasTab && (zoom < 0.99 || zoom > 1.01) {
					pct := fmt.Sprintf("%d%%", int(zoom*100+0.5))
					zBtn := ui.ButtonBase(c.Key("bnav-zoom-reset")).Label(s.tr("Reset zoom")).
						Height(20).Padding(0, 7).Radius(10).Center().Shrink(0).
						Background(p.Accent.Alpha(0.14)).Cursor(ui.CursorPointer)
					if !reduceMotion {
						zBtn.Transition(ui.ElementTransition{
							Duration: 180 * time.Millisecond,
							Ease:     ui.EaseOut,
							Colors:   true,
							Enter:    &ui.Motion{Opacity: 0, Collapse: true},
							Exit:     &ui.Motion{Opacity: 0, Collapse: true},
						})
					}
					if zBtn.Hovered() {
						zBtn.Background(p.Accent.Alpha(0.22))
					}
					zBtn.Children(func() {
						ui.Text(c, pct).Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
					}).OnClick(func() {
						s.browserTabZoom(t.ID, v, tabID, 0)
					})
				}
			})
			v.addressFocused = addrInput.Focused()
			if v.addressFocused {
				omnibox.Background(cp.omniboxFocusBg).Border(1, p.Accent.Alpha(0.68))
				addrInput.TextColor(p.Text)
			} else if omnibox.Hovered() {
				omnibox.Background(cp.omniboxHoverBg)
			}

			// Keep the controls aligned as a new tab navigates to a website.
			ui.Row(c.Key("bnav-actions")).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				chromeIconBtn("bnav-ext", s.tr("Open in external browser"), kubai.ExternalLink(), !isHTTP, false, func() {
					v.menuOpen = false
					openExternalURL(curURL)
				})
				chromeIconBtn("bnav-menu", s.tr("More options"), kubai.Ellipsis(), false, v.menuOpen, func() {
					v.menuOpen = !v.menuOpen
				})
			})
		})
	})
}

// browserFindOverlay renders Chrome's floating top-right Find-in-page card
// over the viewport without shifting page layout or triggering OSR resizes.
func (s *desktop) browserFindOverlay(c *ui.Context, p palette, t domain.Thread, v *browserView, tab browser.TabRecord) {
	tabID := tab.Snapshot.TabID
	ui.Row(c.Key("browser-find-bar")).Absolute().Top(10).Right(14).
		Width(312).Height(40).Padding(0, 6, 0, 12).Gap(5).Radius(10).
		AlignItems(ui.Center).Background(p.SurfaceRaised).
		Border(1, p.Border).Shadow(0, 8, 24, 0, floatingDockGlassShadow(p)).Children(func() {
		ui.TextInputBase(c.Key("browser-find-input"), &v.findQuery).
			Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false).
			Label(s.tr("Find in page")).Placeholder(s.tr("Find in page…")).
			PlaceholderColor(p.TextSubtle.Alpha(0.78)).
			OnSubmit(func() {
				s.browserFind(t.ID, v, tabID, v.findQuery, true, true)
			}).
			OnChange(func() {
				s.browserFind(t.ID, v, tabID, v.findQuery, true, false)
			})

		if v.findQuery != "" {
			ui.Text(c, fmt.Sprintf("%d / %d", tab.FindActive, tab.FindCount)).
				Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).Shrink(0)
		}

		ui.Box(c).Size(1, 18).Margin(0, 2).Background(p.BorderSubtle).Shrink(0)

		findBtn := func(key, label string, ic *ui.SVG, onClick func()) {
			btn := ui.ButtonBase(c.Key(key)).Label(label).Size(24, 24).Radius(12).Center().Shrink(0).Cursor(ui.CursorPointer)
			if btn.Hovered() {
				btn.Background(p.SurfaceHover.Alpha(0.85))
			}
			btn.Children(func() {
				col := p.TextMuted
				if btn.Hovered() {
					col = p.Text
				}
				ui.Icon(c, ic).FontSize(13).TextColor(col)
			}).OnClick(onClick)
		}
		findBtn("bfind-prev", s.tr("Previous match"), kubai.ChevronUp(), func() {
			s.browserFind(t.ID, v, tabID, v.findQuery, false, true)
		})
		findBtn("bfind-next", s.tr("Next match"), kubai.ChevronDown(), func() {
			s.browserFind(t.ID, v, tabID, v.findQuery, true, true)
		})
		findBtn("bfind-close", s.tr("Close find bar"), kubai.X(), func() {
			v.findOpen = false
			v.findQuery = ""
			s.browserFind(t.ID, v, tabID, "", true, false)
		})
	})
}

// browserMenuOverlay renders Chrome's 3-dot dropdown menu (New Tab, Private Tab,
// Chrome-style inline Zoom row, Find, Copy link, Open in system browser).
func (s *desktop) browserMenuOverlay(c *ui.Context, p palette, t domain.Thread, v *browserView, activeTab *browser.TabRecord) {
	hasTab := activeTab != nil
	var tabID uint64
	var curURL string
	zoom := 1.0
	if hasTab {
		tabID = activeTab.Snapshot.TabID
		curURL = activeTab.Snapshot.URL
		if activeTab.Snapshot.Zoom > 0 {
			zoom = activeTab.Snapshot.Zoom
		}
	}
	isHTTP := strings.HasPrefix(strings.ToLower(curURL), "http://") || strings.HasPrefix(strings.ToLower(curURL), "https://")
	isNTP := !hasTab || isBrowserNewTabURL(curURL)

	// Click-away dismiss backdrop covering the viewport behind the menu card.
	ui.ButtonBase(c.Key("browser-menu-backdrop")).Absolute().Fill().
		Background(ui.Transparent).OnClick(func() { v.menuOpen = false })

	ui.Column(c.Key("browser-menu-card")).Absolute().Top(6).Right(10).
		Width(242).Padding(6).Gap(2).Radius(12).
		Background(p.SurfaceRaised).Border(1, p.Border).
		Shadow(0, 12, 32, 0, floatingDockGlassShadow(p)).Children(func() {
		menuRow := func(key, label, shortcut string, ic *ui.SVG, disabled bool, onClick func()) {
			row := ui.ButtonBase(c.Key(key)).Label(label).FillWidth().Height(32).Padding(0, 10).Gap(9).
				Radius(8).AlignItems(ui.Center).Disabled(disabled)
			if disabled {
				row.Cursor(ui.CursorNotAllowed)
			} else {
				row.Cursor(ui.CursorPointer)
				if row.Hovered() {
					row.Background(p.SurfaceHover.Alpha(0.85))
				}
			}
			row.Children(func() {
				icCol := p.TextMuted
				txtCol := p.Text
				if disabled {
					icCol = p.TextSubtle.Alpha(0.4)
					txtCol = p.TextSubtle.Alpha(0.45)
				}
				ui.Icon(c, ic).FontSize(13.5).TextColor(icCol).Shrink(0)
				ui.Text(c, label).FontSize(12).TextColor(txtCol).SingleLine().Grow(1)
				if shortcut != "" {
					ui.Text(c, shortcut).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
			}).OnClick(func() {
				v.menuOpen = false
				if onClick != nil {
					onClick()
				}
			})
		}

		menuRow("bmenu-new-tab", s.tr("New Tab"), "Ctrl+T", kubai.Plus(), false, func() {
			s.openBrowserNewTab(t.ID, v, false)
		})
		menuRow("bmenu-new-private", s.tr("New Private Tab"), "Ctrl+Shift+N", kubai.ShieldCheck(), false, func() {
			s.openBrowserNewTab(t.ID, v, true)
		})

		ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)

		// Chrome's signature inline Zoom row: Zoom   [ - ] 100% [ + ]
		ui.Row(c.Key("bmenu-zoom-row")).FillWidth().Height(32).Padding(0, 8, 0, 10).Gap(8).
			AlignItems(ui.Center).Children(func() {
			ui.Icon(c, kubai.ZoomIn()).FontSize(13.5).TextColor(p.TextMuted).Shrink(0)
			ui.Text(c, s.tr("Zoom")).FontSize(12).TextColor(p.Text).SingleLine().Grow(1)

			zoomStepBtn := func(key, label string, ic *ui.SVG, dir int) {
				b := ui.ButtonBase(c.Key(key)).Label(label).Size(24, 24).Radius(12).Center().
					Disabled(!hasTab || isNTP).Border(1, p.BorderSubtle)
				if hasTab && !isNTP {
					b.Cursor(ui.CursorPointer)
					if b.Hovered() {
						b.Background(p.SurfaceHover.Alpha(0.85))
					}
				}
				b.Children(func() {
					col := p.TextMuted
					if !hasTab || isNTP {
						col = p.TextSubtle.Alpha(0.4)
					}
					ui.Icon(c, ic).FontSize(11.5).TextColor(col)
				}).OnClick(func() {
					s.browserTabZoom(t.ID, v, tabID, dir)
				})
			}

			zoomStepBtn("bmenu-zoom-out", s.tr("Zoom out"), kubai.ZoomOut(), -1)
			pctBtn := ui.ButtonBase(c.Key("bmenu-zoom-reset")).Label(s.tr("Reset zoom")).
				Height(24).MinWidth(44).Padding(0, 6).Radius(6).Center().Disabled(!hasTab || isNTP)
			if hasTab && !isNTP {
				pctBtn.Cursor(ui.CursorPointer)
				if pctBtn.Hovered() {
					pctBtn.Background(p.SurfaceHover.Alpha(0.85))
				}
			}
			pctBtn.Children(func() {
				col := p.Text
				if !hasTab || isNTP {
					col = p.TextSubtle.Alpha(0.45)
				}
				ui.Text(c, fmt.Sprintf("%d%%", int(zoom*100+0.5))).
					Font(p.CodeFont).FontFeatures("tnum").FontSize(11).FontWeight(560).TextColor(col).SingleLine()
			}).OnClick(func() {
				s.browserTabZoom(t.ID, v, tabID, 0)
			})
			zoomStepBtn("bmenu-zoom-in", s.tr("Zoom in"), kubai.ZoomIn(), 1)
		})

		ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)

		menuRow("bmenu-find", s.tr("Find in page"), "Ctrl+F", kubai.Search(), !hasTab || isNTP, func() {
			v.findOpen = true
		})
		menuRow("bmenu-copy", s.tr("Copy link"), "", kubai.Copy(), !hasTab || !isHTTP, func() {
			c.WriteClipboard(curURL)
			s.pushInfoToast(s.tr("Link copied"))
		})
		menuRow("bmenu-ext", s.tr("Open in external browser"), "", kubai.ExternalLink(), !hasTab || !isHTTP, func() {
			openExternalURL(curURL)
		})
	})
}

func (s *desktop) browserContextBars(c *ui.Context, p palette, t domain.Thread, v *browserView, tab browser.TabRecord) {
	tabID := tab.Snapshot.TabID

	if v.engine.Hung {
		ui.Row(c.Key("browser-hung-bar")).FillWidth().Padding(6, 10).Gap(8).AlignItems(ui.Center).
			Background(p.DangerSurface).BorderWidth(0, 0, 1, 0).BorderColor(p.Danger.Alpha(0.35)).Children(func() {
			ui.Icon(c, kubai.ShieldAlert()).FontSize(13).TextColor(p.Danger)
			ui.Text(c, s.tr("Browser engine is unresponsive.")).FontSize(11.5).TextColor(p.Text).Grow(1)
			lobeBtn(c, p, "browser-hung-recover", s.tr("Reconnect"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
			}).OnClick(func() { s.ensureBrowserEngine(t.ID, v) })
		})
	}

	if tab.Refusal != "" {
		ui.Row(c.Key("browser-refusal-bar")).FillWidth().Padding(6, 10).Gap(8).AlignItems(ui.Center).
			Background(p.DangerSurface).BorderWidth(0, 0, 1, 0).BorderColor(p.Danger.Alpha(0.3)).Children(func() {
			ui.Icon(c, kubai.ShieldAlert()).FontSize(13).TextColor(p.Danger)
			ui.Text(c, fmt.Sprintf("%s (%s)", s.tr("Navigation blocked by browser security policy"), tab.Refusal)).
				FontSize(11.5).TextColor(p.Text).Grow(1)
		})
	}

	if tab.BlockedPopup != "" {
		guarded := isAgentPromptGuarded(tab)
		ui.Row(c.Key("browser-popup-bar")).FillWidth().Padding(6, 10).Gap(8).AlignItems(ui.Center).
			Background(p.SurfaceRaised).BorderWidth(0, 0, 1, 0).BorderColor(p.Border).Children(func() {
			ui.Icon(c, kubai.Info()).FontSize(13).TextColor(p.Accent)
			ui.Text(c, fmt.Sprintf("%s: %s", s.tr("Popup blocked"), displayElidedURL(tab.BlockedPopup, 48))).
				FontSize(11.5).TextColor(p.Text).Grow(1).SingleLine()
			lobeBtn(c, p, "bpopup-allow", s.tr("Open in Tab"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Disabled: guarded,
			}).OnClick(func() {
				s.openBrowserTab(t.ID, v, tab.BlockedPopup, tab.Snapshot.Context.Kind == "private")
			})
		})
	}

	if tab.PendingDialog != nil {
		dlg := tab.PendingDialog
		if v.dialogID != dlg.ID {
			v.dialogID = dlg.ID
			v.dialogInput = dlg.DefaultText
		}
		guarded := isAgentPromptGuarded(tab)
		ui.Column(c.Key(fmt.Sprintf("browser-dlg-%d", dlg.ID))).FillWidth().Padding(8, 10).Gap(6).
			Background(p.SurfaceRaised).BorderWidth(0, 0, 1, 0).BorderColor(p.Accent.Alpha(0.35)).Children(func() {
			ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.Info()).FontSize(13).TextColor(p.Accent)
				hdr := dlg.Origin
				if hdr == "" {
					hdr = s.tr("Page dialog")
				}
				ui.Text(c, hdr).FontSize(11.5).FontWeight(600).TextColor(p.Text)
			})
			if dlg.Message != "" {
				ui.Text(c, dlg.Message).FontSize(12).TextColor(p.TextMuted).Selectable()
			}
			if dlg.Kind == browser.DialogPrompt {
				field.Input(c.Key("browser-dlg-input"), &v.dialogInput, field.InputProps{
					Placeholder: s.tr("Enter response…"),
					Size:        ltheme.Small,
				}).Label(s.tr("Prompt input")).OnSubmit(func() {
					if !guarded {
						s.browserAnswerDialog(t.ID, v, tabID, dlg.ID, true, v.dialogInput)
					}
				})
			}
			ui.Row(c).Gap(6).Justify(ui.End).Children(func() {
				if dlg.Kind != browser.DialogAlert {
					lobeBtn(c, p, "bdlg-cancel", s.tr("Cancel"), btnOpts{
						Variant:  action.Default,
						Size:     ltheme.Small,
						Disabled: guarded,
					}).OnClick(func() { s.browserAnswerDialog(t.ID, v, tabID, dlg.ID, false, "") })
				}
				lobeBtn(c, p, "bdlg-ok", s.tr("Confirm"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Disabled: guarded,
				}).OnClick(func() { s.browserAnswerDialog(t.ID, v, tabID, dlg.ID, true, v.dialogInput) })
			})
		})
	}

	if tab.PendingPerm != nil {
		perm := tab.PendingPerm
		guarded := isAgentPromptGuarded(tab)
		var kindLabels []string
		for _, k := range perm.Kinds {
			kindLabels = append(kindLabels, string(k))
		}
		ui.Row(c.Key(fmt.Sprintf("browser-perm-%d", perm.ID))).FillWidth().Padding(7, 10).Gap(8).AlignItems(ui.Center).
			Background(p.SurfaceRaised).BorderWidth(0, 0, 1, 0).BorderColor(p.Accent.Alpha(0.35)).Children(func() {
			ui.Icon(c, kubai.ShieldCheck()).FontSize(13.5).TextColor(p.Accent)
			ui.Text(c, fmt.Sprintf("%s %s: %s", perm.Origin, s.tr("requests permission"), strings.Join(kindLabels, ", "))).
				FontSize(11.5).TextColor(p.Text).Grow(1)
			lobeBtn(c, p, "bperm-deny", s.tr("Deny"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
			}).OnClick(func() { s.browserAnswerPermission(t.ID, v, tabID, perm.ID, false, false, false) })
			lobeBtn(c, p, "bperm-once", s.tr("Allow once"), btnOpts{
				Variant:  action.Default,
				Size:     ltheme.Small,
				Disabled: guarded,
			}).OnClick(func() { s.browserAnswerPermission(t.ID, v, tabID, perm.ID, true, false, false) })
			lobeBtn(c, p, "bperm-always", s.tr("Always allow"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Disabled: guarded,
			}).OnClick(func() { s.browserAnswerPermission(t.ID, v, tabID, perm.ID, true, false, true) })
		})
	}

	if tab.Snapshot.LoadError != "" {
		ui.Row(c.Key("browser-load-err")).FillWidth().Padding(6, 10).Gap(8).AlignItems(ui.Center).
			Background(p.DangerSurface).BorderWidth(0, 0, 1, 0).BorderColor(p.Danger.Alpha(0.3)).Children(func() {
			ui.Icon(c, kubai.ShieldAlert()).FontSize(13).TextColor(p.Danger)
			ui.Text(c, fmt.Sprintf("%s: %s", s.tr("Page failed to load"), tab.Snapshot.LoadError)).
				FontSize(11.5).TextColor(p.Text).Grow(1)
			lobeBtn(c, p, "berr-reload", s.tr("Reload"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
			}).OnClick(func() { s.browserTabAction(t.ID, v, tabID, "reload", true) })
		})
	}
}

// browserSetupView renders a calm, Atelier-grade Liquid Glass onboarding & download
// card floating seamlessly over Vortex's frosted wallpaper canvas.
func (s *desktop) browserSetupView(c *ui.Context, p palette, t domain.Thread, v *browserView) {
	st := v.engine.Status
	inst := v.engine.Install
	chrome := resolveAtelierChrome(p)
	bypassGlass := s.themeWave.active || s.workbench.stageAnim.active
	reduceMotion := s.reduceMotion(c)

	ui.Column(c.Key("browser-setup")).Fill().Grow(1).Padding(18).Center().Children(func() {
		ui.Column(c.Key("browser-setup-card")).FillWidth().MaxWidth(356).Padding(24, 20, 20, 20).Gap(14).
			Radius(16).AlignItems(ui.Center).
			Material(shellGlassMaterial(p, chrome.TopbarBg, 0.68, 0.70, 24, bypassGlass)).
			Border(1, floatingDockGlassBorder(p)).
			Shadow(0, 10, 32, 0, floatingDockGlassShadow(p)).Children(func() {
			// Elevated Liquid Glass icon medallion
			ui.Box(c).Size(50, 50).Radius(15).Center().
				Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceRaised, false, bypassGlass)).
				Border(1, floatingDockGlassBorder(p)).
				Shadow(0, 4, 16, 0, floatingDockGlassShadow(p)).Children(func() {
				runtimeLogo(c, "chrome", 26)
			})

			ui.Column(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("Built-in Browser")).
					FontSize(15).FontWeight(630).TextColor(p.Text).TextAlign(ui.Center)
				ui.Text(c, s.tr("Preview local apps and web pages right in this workspace, with optional agent assistance.")).
					FontSize(12).LineHeight(1.55).TextColor(p.TextMuted).TextAlign(ui.Center).MaxWidth(308)
			})

			switch st {
			case browser.EngineDownloading:
				pct := float32(0)
				if inst.TotalBytes > 0 {
					pct = float32(inst.DownloadedBytes) / float32(inst.TotalBytes)
					if pct > 1 {
						pct = 1
					}
				}
				ui.Column(c).FillWidth().Gap(7).Padding(4, 2).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
						ui.Text(c, s.tr("Preparing browser component…")).FontSize(11.5).FontWeight(560).TextColor(p.Text)
						ui.Spacer(c)
						if inst.TotalBytes > 0 {
							ui.Text(c, fmt.Sprintf("%.1f / %.1f MB · %d%%",
								float64(inst.DownloadedBytes)/(1024*1024),
								float64(inst.TotalBytes)/(1024*1024),
								int(pct*100+0.5))).
								Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted)
						} else if inst.DownloadedBytes > 0 {
							ui.Text(c, fmt.Sprintf("%.1f MB", float64(inst.DownloadedBytes)/(1024*1024))).
								Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted)
						}
					})
					ui.Row(c).FillWidth().Height(6).Radius(3).Background(p.BorderSubtle.Alpha(0.7)).Clip().Children(func() {
						fillPct := pct
						if fillPct < 0.04 {
							fillPct = 0.04
						}
						ui.Box(c).Height(6).Grow(fillPct).Radius(3).Background(p.Accent)
						if fillPct < 1 {
							ui.Box(c).Height(6).Grow(1 - fillPct)
						}
					})
				})

			case browser.EngineVerifying:
				ui.Row(c).Padding(7, 12).Gap(7).Radius(9).AlignItems(ui.Center).
					Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.24)).Children(func() {
					ui.Icon(c, kubai.ShieldCheck()).FontSize(13).TextColor(p.Accent)
					ui.Text(c, s.tr("Verifying browser component…")).FontSize(11.5).FontWeight(560).TextColor(p.Accent)
				})

			case browser.EngineConnecting:
				ui.Row(c).Padding(7, 12).Gap(7).Radius(9).AlignItems(ui.Center).
					Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.24)).Children(func() {
					ui.Icon(c, kubai.Globe()).FontSize(13).TextColor(p.Accent)
					ui.Text(c, s.tr("Starting built-in browser…")).FontSize(11.5).FontWeight(560).TextColor(p.Accent)
				})

			case browser.EngineFailed:
				errMsg := strings.TrimSpace(inst.Error)
				if errMsg == "" {
					errMsg = s.tr("Unable to start the built-in browser. Please try again.")
				}
				ui.Row(c).FillWidth().Padding(8, 10).Gap(7).Radius(9).AlignItems(ui.Start).
					Background(p.DangerSurface.Alpha(0.8)).Border(1, p.Danger.Alpha(0.28)).Children(func() {
					ui.Icon(c, kubai.ShieldAlert()).FontSize(13).TextColor(p.Danger).Shrink(0)
					ui.Text(c, errMsg).FontSize(11.5).LineHeight(1.45).TextColor(p.Danger).Selectable().Grow(1)
				})
			}

			ui.Row(c).Gap(8).Margin(4, 0, 0, 0).AlignItems(ui.Center).Justify(ui.Center).Children(func() {
				if st == browser.EngineNotInstalled || st == browser.EngineFailed {
					label := s.tr("Install Browser Component")
					if st == browser.EngineFailed {
						label = s.tr("Retry")
					}
					priBtn := ui.ButtonBase(c.Key("browser-install-btn")).Label(label).
						Height(34).Padding(0, 18).Gap(6).Radius(17).AlignItems(ui.Center).
						Background(p.Accent).Cursor(ui.CursorPointer).Disabled(!s.connected)
					applyGlassButtonMotion(priBtn, p, reduceMotion, false)
					priBtn.Children(func() {
						ui.Icon(c, kubai.Download()).FontSize(13).TextColor(ui.Hex("#FFFFFF"))
						ui.Text(c, label).FontSize(12.5).FontWeight(580).TextColor(ui.Hex("#FFFFFF")).SingleLine()
					}).OnClick(func() { s.startBrowserInstall(t.ID, v) })
				}
			})

			ui.Text(c, s.tr("Session-isolated · Keeps your system browser untouched")).
				FontSize(10.5).LineHeight(1.45).TextColor(p.TextSubtle.Alpha(0.8)).TextAlign(ui.Center).MaxWidth(308)
		})
	})
}

// browserNewTabPage renders a clean native-Chrome New Tab Page (centered emblem,
// full-pill search/URL box, and circular quick-access shortcut tiles).
func (s *desktop) browserNewTabPage(c *ui.Context, p palette, t domain.Thread, v *browserView, activeTab *browser.TabRecord) {
	isPrivate := activeTab != nil && activeTab.Snapshot.Context.Kind == "private"
	cp := resolveBrowserChromePalette(p, isPrivate)
	reduceMotion := s.reduceMotion(c)

	var targetTabID uint64
	if activeTab != nil {
		targetTabID = activeTab.Snapshot.TabID
	}
	goURL := func(raw string) {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			return
		}
		v.menuOpen = false
		v.ntpDraft = ""
		if targetTabID != 0 {
			s.navigateBrowserTab(t.ID, v, targetTabID, trimmed)
		} else {
			s.openBrowserTab(t.ID, v, trimmed, isPrivate)
		}
	}

	ui.Column(c.Key("browser-ntp")).Fill().Grow(1).Padding(24).Center().Gap(22).
		Background(cp.ntpBg).Children(func() {
		// Brand emblem or Incognito medallion
		ui.Column(c).Gap(8).AlignItems(ui.Center).Children(func() {
			if isPrivate {
				ui.Box(c).Size(56, 56).Radius(28).Center().
					Background(cp.privateBg).Border(1, cp.privateTint.Alpha(0.32)).Children(func() {
					ui.Icon(c, kubai.ShieldCheck()).FontSize(26).TextColor(cp.privateTint)
				})
				ui.Text(c, s.tr("Private browsing")).FontSize(17).FontWeight(620).TextColor(p.Text)
			} else {
				runtimeLogo(c, "chrome", 44)
			}
		})

		// Centered Chrome Pill Search / URL Box
		searchBox := ui.Row(c.Key("browser-ntp-search")).FillWidth().MaxWidth(456).Height(44).
			Padding(0, 8, 0, 16).Gap(10).Radius(22).AlignItems(ui.Center).
			Background(cp.ntpSearchBg).Border(1, cp.toolbarBorder).
			Shadow(0, 2, 12, 0, floatingDockGlassShadow(p))
		var ntpInput ui.Element
		searchBox.Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(15).TextColor(p.TextSubtle).Shrink(0)
			ntpInput = ui.TextInputBase(c.Key("browser-ntp-input"), &v.ntpDraft).
				Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false).
				Label(s.tr("Search or enter web address")).
				Placeholder(s.tr("Search or enter web address")).
				PlaceholderColor(p.TextSubtle.Alpha(0.75)).
				OnSubmit(func() { goURL(v.ntpDraft) })
			if strings.TrimSpace(v.ntpDraft) != "" {
				goBtn := ui.ButtonBase(c.Key("browser-ntp-go")).Label(s.tr("Go")).
					Size(28, 28).Radius(14).Center().Shrink(0).Background(p.Accent).Cursor(ui.CursorPointer)
				goBtn.Children(func() {
					ui.Icon(c, kubai.ArrowRight()).FontSize(13.5).TextColor(ui.Hex("#FFFFFF"))
				}).OnClick(func() { goURL(v.ntpDraft) })
			}
		})
		if ntpInput.Focused() {
			searchBox.Border(1.5, p.Accent.Alpha(0.80))
		}

		// Chrome circular quick-access shortcut tiles
		ui.Row(c.Key("browser-ntp-shortcuts")).Gap(6).AlignItems(ui.Start).Justify(ui.Center).Children(func() {
			shortcuts := []struct {
				key   string
				label string
				url   string
				icon  *ui.SVG
				tint  ui.Color
			}{
				{"preset-3000", ":3000", "http://127.0.0.1:3000", kubai.Terminal(), p.Accent},
				{"preset-5173", ":5173", "http://127.0.0.1:5173", kubai.Code(), p.Accent},
				{"preset-8080", ":8080", "http://127.0.0.1:8080", kubai.Globe(), p.Accent},
				{"preset-google", "Google", "https://www.google.com", kubai.Search(), ui.RGB(66, 133, 244)},
				{"preset-github", "GitHub", "https://github.com", kubai.GitBranch(), p.Text},
			}
			for _, sc := range shortcuts {
				item := sc
				tile := ui.ButtonBase(c.Key(item.key)).Label(item.label).
					Width(68).Padding(8, 2).Gap(7).Radius(12).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				applyGlassButtonMotion(tile, p, reduceMotion, false)
				if tile.Hovered() {
					tile.Background(cp.ntpTileHoverBg.Alpha(0.6))
				}
				tile.Children(func() {
					ui.Column(c).Gap(7).AlignItems(ui.Center).Children(func() {
						circleBg := cp.ntpTileBg
						if tile.Hovered() {
							circleBg = cp.ntpTileHoverBg
						}
						ui.Box(c).Size(44, 44).Radius(22).Center().
							Background(circleBg).Children(func() {
							ui.Icon(c, item.icon).FontSize(17.5).TextColor(item.tint)
						})
						ui.Text(c, item.label).FontSize(11).FontWeight(510).TextColor(p.Text).SingleLine()
					})
				}).OnClick(func() { goURL(item.url) })
			}
		})

		if isPrivate {
			ui.Text(c, s.tr("Pages you view in this tab stay isolated and are cleared when closed.")).
				FontSize(11.5).LineHeight(1.5).TextColor(p.TextSubtle).TextAlign(ui.Center).MaxWidth(340)
		}
	})
}
