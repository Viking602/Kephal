package ui

import (
	"context"
	"encoding/base64"
	"fmt"
	"slices"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/browser/policy"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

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

func (s *desktop) postBrowser(v *browserView, fn func()) bool {
	if v != nil && v.postOverride != nil {
		v.postOverride(fn)
		return true
	}
	return s.post(fn)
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
		ctx, cancel := context.WithTimeout(s.ctx, 8*time.Second)
		defer cancel()
		var resp app.BrowserStateResponse
		err := s.client.Call(ctx, "browser.status", "", app.BrowserTabsParams{ThreadID: threadID}, &resp)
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
			if v.engine.Status != browser.EngineReady {
				v.wakeRequested, v.wakeErr = 0, ""
			}
			for _, tab := range resp.Tabs {
				if tab.PopupOpener == v.activeTabID && !tab.Background {
					if _, present := v.tab(tab.Snapshot.TabID); !present {
						v.activeTabID = tab.Snapshot.TabID
						v.revealTabID = tab.Snapshot.TabID
					}
				}
			}
			v.tabs = resp.Tabs
			if v.library.page == "downloads" {
				s.refreshBrowserLibrary(threadID, v)
			}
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
	if previous, ok := v.tab(v.activeTabID); ok {
		if menu := v.contextMenu(previous); menu != nil {
			s.finishBrowserContextMenu(v, previous.Snapshot.TabID, menu.ID, "dismiss")
		}
	}
	v.menuOpen, v.findOpen, v.findQuery = false, false, ""
	v.cancelFind()
	v.library.page = ""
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
	var ids []uint64
	if visibleTabID != 0 {
		ids = []uint64{visibleTabID}
	}
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
		err := s.client.Call(ctx, "browser.visible", "", app.BrowserVisibleParams{TabIDs: ids}, nil)
		cancel()
		finish := func() {
			s.browserVisibilityPending = false
			if err == nil {
				s.browserLastVisibleTab = visibleTabID
			}
			s.syncBrowserVisibility(s.browserVisibleTab)
		}
		if err != nil && s.ctx.Err() == nil {
			time.AfterFunc(500*time.Millisecond, func() { s.post(finish) })
			return
		}
		s.post(finish)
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
		_ = s.browserInProc.Ensure(s.ctx, s.client.DataDir)
		var rec browser.TabRecord
		err := s.client.Call(s.ctx, "browser.open", "", app.BrowserOpenParams{
			ThreadID:  threadID,
			URL:       target,
			WidthPt:   wPt,
			HeightPt:  hPt,
			Scale:     sc,
			Focused:   true,
			Private:   private,
			Transient: closePreview != nil,
		}, &rec)
		if !s.postBrowser(v, func() {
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
		}) && closePreview != nil {
			closePreview()
		}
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
		_ = s.browserInProc.Ensure(s.ctx, s.client.DataDir)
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
				s.removeWorkspaceTab(wsPageBrowser)
			}
			if v.activeTabID == tabID {
				v.activeTabID = 0
				v.menuOpen, v.findOpen, v.findQuery = false, false, ""
				v.cancelFind()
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
				if act == "focus" && v.wakeRequested == tabID {
					v.wakeErr = err.Error()
				}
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
	v.cancelFind()
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	seq := v.findSeq
	findCtx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
	v.findCancel = cancel
	go func() {
		defer cancel()
		err := s.client.Call(findCtx, "browser.find", "", app.BrowserFindParams{
			TabID:    tabID,
			Query:    query,
			Forward:  forward,
			FindNext: findNext,
		}, nil)
		s.postBrowser(v, func() {
			if v.findSeq == seq {
				v.findCancel = nil
				if err == nil {
					s.refreshBrowserState(threadID, v)
				}
			}
		})
	}()
}

func (v *browserView) cancelFind() {
	if v.findCancel != nil {
		v.findCancel()
		v.findCancel = nil
	}
	v.findSeq++
}

func (s *desktop) browserAnswerDialog(threadID string, v *browserView, tabID, dialogID uint64, accept bool, text string) {
	if !s.connected || s.ctx == nil || tabID == 0 {
		return
	}
	go func() {
		dlgCtx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		err := s.client.Call(dlgCtx, "browser.dialog", "", app.BrowserDialogParams{
			TabID:  tabID,
			ID:     dialogID,
			Accept: accept,
			Text:   text,
		}, nil)
		cancel()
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
	if !s.connected || s.ctx == nil || v.ensuringEngine {
		return
	}
	v.ensuringEngine = true
	go func() {
		_ = s.browserInProc.Ensure(s.ctx, s.client.DataDir)
		var info browser.ConnectInfo
		err := s.client.Call(s.ctx, "browser.ensure", "", nil, &info)
		s.postBrowser(v, func() {
			v.ensuringEngine = false
			if err != nil {
				s.pushErrorToast(err.Error())
				s.refreshBrowserState(threadID, v)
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
	toolbarBg     ui.Color
	toolbarBorder ui.Color
	navIcon       ui.Color
	privateTint   ui.Color
	privateBg     ui.Color
}

func resolveBrowserChromePalette(p palette, isPrivate bool) chromePalette {
	cp := chromePalette{
		toolbarBg:     p.Toolbar,
		toolbarBorder: p.BorderSubtle,
		navIcon:       p.IconMuted,
		privateTint:   p.Accent,
		privateBg:     p.Accent.Alpha(0.13),
	}
	if isPrivate {
		cp.toolbarBg = cp.toolbarBg.Mix(p.Accent, 0.055)
	}
	return cp
}

func styleBrowserChromeButton(btn ui.Element, p palette, active, reduceMotion bool) ui.Color {
	btn.Cursor(ui.CursorPointer).Background(ui.Transparent).Border(1, ui.Transparent)
	if !reduceMotion {
		btn.Transition(p.Transition)
	}
	if active {
		btn.Background(settingsGlassActivePillBg(p)).BorderColor(p.Accent.Alpha(0.25))
		return p.Accent
	}
	if !btn.IsDisabled() && (btn.Pressed() || btn.Hovered() || btn.Focused()) {
		btn.Background(settingsGlassHoverBg(p)).BorderColor(settingsGlassHoverBorder(p))
		return p.Text
	}
	return p.IconMuted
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
			chromeIconBtn := func(key, label string, ic *ui.SVG, disabled bool, onClick func()) {
				s.browserIconButton(c, p, key, label, ic, disabled, false, onClick)
			}

			// Left navigation cluster: Back, Forward, Reload/Stop
			ui.Row(c.Key("bnav-cluster")).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				chromeIconBtn("bnav-back", s.tr("Back"), kubai.ArrowLeft(), !hasTab || !canBack, func() {
					v.menuOpen = false
					s.browserTabAction(t.ID, v, tabID, "back", false)
				})
				chromeIconBtn("bnav-fwd", s.tr("Forward"), kubai.ArrowRight(), !hasTab || !canFwd, func() {
					v.menuOpen = false
					s.browserTabAction(t.ID, v, tabID, "forward", false)
				})
				if loading {
					stop := ui.ButtonBase(c.Key("bnav-reload")).Label(s.tr("Stop")).
						Size(28, 28).Radius(8).Center().Shrink(0)
					fg := styleBrowserChromeButton(stop, p, false, reduceMotion)
					stop.Children(func() {
						wsSpinnerRing(c, p, "browser-reload-spinner", 14, fg, reduceMotion)
					}).OnClick(func() {
						v.menuOpen = false
						s.browserTabAction(t.ID, v, tabID, "stop", false)
					})
				} else {
					chromeIconBtn("bnav-reload", s.tr("Reload"), kubai.RotateCw(), !hasTab || isNTP, func() {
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

			omnibox := ui.Row(c.Key("bnav-omnibox")).Grow(1).MinWidth(0).Height(30).Padding(0, 7, 0, 3).Gap(4).
				AlignItems(ui.Center).Clip()
			styleGlassField(omnibox, p, false)

			var addrInput ui.Element
			omnibox.Children(func() {
				s.browserSiteBadge(c, p, v, activeTab, cp, reduceMotion)

				addrInput = glassTextInput(c.Key("browser-address-input"), p, &v.addressDraft).
					Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).
					FocusRing(false).Label(s.tr("Address bar")).
					Placeholder(s.tr("Search or enter web address")).
					PlaceholderColor(p.TextSubtle).
					OnSubmit(func() {
						v.menuOpen = false
						v.library.page = ""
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

			// Keep the controls aligned as a new tab navigates to a website.
			ui.Row(c.Key("bnav-actions")).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				chromeIconBtn("bnav-ext", s.tr("Open in external browser"), kubai.ExternalLink(), !isHTTP, func() {
					v.menuOpen = false
					openExternalURL(curURL)
				})
				s.browserToolbarMenu(c, p, t, v, activeTab)
			})
		})
	})
}

// browserFindOverlay keeps the find controls above the current page.
func (s *desktop) browserFindOverlay(c *ui.Context, p palette, t domain.Thread, v *browserView, tab browser.TabRecord) {
	tabID := tab.Snapshot.TabID
	find := func(forward, next bool) {
		s.browserFind(t.ID, v, tabID, v.findQuery, forward, next)
	}
	panel := ui.Row(c.Key("browser-find-bar")).Absolute().Top(8).Right(8).Height(43).Gap(4).AlignItems(ui.Center)
	s.styleBrowserPopover(c, p, panel, 365, 5)
	panel.Children(func() {
		s.browserSearchField(c, p, "browser-find-input", &v.findQuery, s.tr("Find in page…"),
			func() { find(true, false) }, func() { find(true, true) }).Grow(1).Height(30)
		if v.findQuery != "" {
			ui.Text(c, fmt.Sprintf("%d / %d", tab.FindActive, tab.FindCount)).
				Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextMuted).SingleLine().Shrink(0)
		}
		s.browserIconButton(c, p, "bfind-prev", s.tr("Previous match"), kubai.ChevronUp(),
			tab.FindCount == 0, false, func() { find(false, true) })
		s.browserIconButton(c, p, "bfind-next", s.tr("Next match"), kubai.ChevronDown(),
			tab.FindCount == 0, false, func() { find(true, true) })
		s.browserIconButton(c, p, "bfind-close", s.tr("Close find bar"), kubai.X(), false, false,
			func() { s.closeBrowserFind(t.ID, v, tabID) })
	})
}

func (s *desktop) closeBrowserFind(threadID string, v *browserView, tabID uint64) {
	v.findOpen, v.findQuery = false, ""
	s.browserFind(threadID, v, tabID, "", true, false)
}

func (s *desktop) browserContextBars(c *ui.Context, p palette, t domain.Thread, v *browserView, tab browser.TabRecord) {
	tabID := tab.Snapshot.TabID
	var download *browser.DownloadFile
	for i := range tab.Downloads {
		file := &tab.Downloads[i]
		if file.State == browser.DownloadWaiting || file.State == browser.DownloadPending || file.State == browser.DownloadPaused {
			download = file
			break
		}
	}
	if download == nil && !v.engine.Hung && tab.FilePicker == nil && tab.Refusal == "" && tab.BlockedPopup == "" &&
		tab.PendingDialog == nil && tab.PendingPerm == nil && tab.Snapshot.LoadError == "" {
		return
	}

	button := func(key, label string, primary, disabled bool, run func()) {
		variant := action.Default
		if primary {
			variant = action.Primary
		}
		lobeBtn(c, p, key, s.tr(label), btnOpts{Variant: variant, Size: ltheme.Small, Disabled: disabled}).OnClick(run)
	}
	guarded := isAgentPromptGuarded(tab)
	ui.Column(c.Key("browser-notices")).FillWidth().Padding(6, 10).Gap(5).Background(p.Toolbar).Children(func() {
		if tab.FilePicker != nil {
			s.browserFilePickerBar(c, p, v, tab)
		}
		if download != nil {
			s.browserDownloadRow(c, p, v, *download)
		}
		if v.engine.Hung {
			browserNoticeRow(c, p, "browser-hung-bar", s.tr("Browser engine is unresponsive."), kubai.ShieldAlert(), true, func() {
				button("browser-hung-recover", "Reconnect", false, false, func() { s.ensureBrowserEngine(t.ID, v) })
			})
		}
		if tab.Refusal != "" {
			message := fmt.Sprintf("%s (%s)", s.tr("Navigation blocked by browser security policy"), tab.Refusal)
			browserNoticeRow(c, p, "browser-refusal-bar", message, kubai.ShieldAlert(), true, nil)
		}
		if tab.BlockedPopup != "" {
			message := s.tr("Popup blocked") + " · " + displayElidedURL(tab.BlockedPopup, 48)
			browserNoticeRow(c, p, "browser-popup-bar", message, kubai.Info(), false, func() {
				button("bpopup-allow", "Open in Tab", true, guarded, func() {
					s.openBrowserTab(t.ID, v, tab.BlockedPopup, tab.Snapshot.Context.Kind == "private")
				})
			})
		}
		if dlg := tab.PendingDialog; dlg != nil {
			if v.dialogID != dlg.ID {
				v.dialogID, v.dialogInput = dlg.ID, dlg.DefaultText
			}
			answer := func(accept bool) {
				s.browserAnswerDialog(t.ID, v, tabID, dlg.ID, accept, v.dialogInput)
			}
			ui.Column(c.Key(fmt.Sprintf("browser-dlg-%d", dlg.ID))).FillWidth().Padding(8, 10).Gap(6).Radius(9).
				Background(settingsGlassControlBg(p, false)).Border(1, p.BorderSubtle).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
					ui.Icon(c, kubai.Info()).FontSize(14).TextColor(p.Accent).Shrink(0)
					title := dlg.Origin
					if title == "" {
						title = s.tr("Page dialog")
					}
					ui.Text(c, title).FontSize(12).FontWeight(600).TextColor(p.Text).MinWidth(0).SingleLine().Ellipsis("…")
				})
				if dlg.Message != "" {
					ui.Text(c, dlg.Message).FontSize(12).TextColor(p.TextMuted).Selectable().Wrap()
				}
				if dlg.Kind == browser.DialogPrompt {
					glassFieldInput(c.Key("browser-dlg-input"), p, &v.dialogInput, field.InputProps{
						Placeholder: s.tr("Enter response…"), Size: ltheme.Small,
					}).Label(s.tr("Prompt input")).OnSubmit(func() {
						if !guarded {
							answer(true)
						}
					})
				}
				ui.Row(c).Gap(6).Justify(ui.End).Children(func() {
					if dlg.Kind != browser.DialogAlert {
						button("bdlg-cancel", "Cancel", false, guarded, func() {
							s.browserAnswerDialog(t.ID, v, tabID, dlg.ID, false, "")
						})
					}
					button("bdlg-ok", "Confirm", true, guarded, func() { answer(true) })
				})
			})
		}
		if perm := tab.PendingPerm; perm != nil {
			var kinds []string
			for _, kind := range perm.Kinds {
				key := "Site permission: " + string(kind)
				label := s.tr(key)
				if label == key {
					label = s.tr(string(kind))
				}
				kinds = append(kinds, label)
			}
			message := fmt.Sprintf("%s %s · %s", perm.Origin, s.tr("requests permission"), strings.Join(kinds, ", "))
			browserNoticeRow(c, p, fmt.Sprintf("browser-perm-%d", perm.ID), message, kubai.ShieldCheck(), false, func() {
				button("bperm-deny", "Deny", false, false, func() {
					s.browserAnswerPermission(t.ID, v, tabID, perm.ID, false, false, false)
				})
				if perm.IsMedia {
					button("bperm-once", "Allow once", false, guarded, func() {
						s.browserAnswerPermission(t.ID, v, tabID, perm.ID, true, false, false)
					})
				}
				remember := perm.IsMedia && perm.Origin == perm.TopOrigin && tab.Snapshot.Context.Kind != "private" && !tab.Snapshot.AgentDriven
				if remember || !perm.IsMedia {
					label := "Allow"
					if remember {
						label = "Always allow"
					}
					button("bperm-always", label, true, guarded, func() {
						s.browserAnswerPermission(t.ID, v, tabID, perm.ID, true, false, remember)
					})
				}
			})
		}
		if err := tab.Snapshot.LoadError; err != "" {
			browserNoticeRow(c, p, "browser-load-err", s.tr("Page failed to load")+" · "+err, kubai.ShieldAlert(), true, func() {
				button("berr-reload", "Reload", false, false, func() { s.browserTabAction(t.ID, v, tabID, "reload", true) })
			})
		}
	})
}

// browserSetupView presents the browser installation state in the workspace.
func (s *desktop) browserSetupView(c *ui.Context, p palette, t domain.Thread, v *browserView) {
	st := v.engine.Status
	inst := v.engine.Install
	chrome := resolveAtelierChrome(p)
	bypassGlass := s.workbench.stageAnim.active

	ui.Column(c.Key("browser-setup")).Fill().Grow(1).Padding(18).Center().Children(func() {
		ui.Column(c.Key("browser-setup-card")).FillWidth().MaxWidth(356).Padding(24, 20, 20, 20).Gap(14).
			Radius(16).AlignItems(ui.Center).
			Material(shellGlassMaterial(p, chrome.TopbarBg, 0.68, 0.70, 24, bypassGlass)).
			Border(1, floatingDockGlassBorder(p)).
			Shadow(0, 10, 32, 0, floatingDockGlassShadow(p)).Children(func() {
			ui.Box(c).Size(50, 50).Radius(15).Center().
				Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceRaised, false, bypassGlass)).
				Border(1, floatingDockGlassBorder(p)).
				Shadow(0, 4, 16, 0, floatingDockGlassShadow(p)).Children(func() {
				ui.Icon(c, kubai.Globe()).FontSize(23).TextColor(p.Accent)
			})

			ui.Column(c).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("Built-in Browser")).
					FontSize(15).FontWeight(630).TextColor(p.Text).TextAlign(ui.Center)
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
					browserProgressBar(c, p, pct)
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

			ui.Column(c).Gap(8).AlignItems(ui.Center).Children(func() {
				if st == browser.EngineNotInstalled || st == browser.EngineFailed {
					label := s.tr("Install Browser Component")
					if st == browser.EngineFailed {
						label = s.tr("Retry")
					}
					nebulaGradientButton(c, p, "browser-install-btn", label, kubai.Download(), 32, !s.connected,
						func() { s.startBrowserInstall(t.ID, v) })
				}
				settingsGlassButton(c, p, "browser-setup-chrome", s.tr("Open in Google Chrome"), kubai.ExternalLink(),
					false, false, false, func() { s.openChrome(v, nil, false) })
			})
		})
	})
}

// browserNewTabPage renders the workspace's new-tab shortcuts and address field.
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

	ui.Column(c.Key("browser-ntp")).Fill().Grow(1).Padding(16).Center().Gap(16).Children(func() {
		ui.Column(c).Gap(8).AlignItems(ui.Center).Children(func() {
			if isPrivate {
				ui.Box(c).Size(56, 56).Radius(28).Center().
					Background(cp.privateBg).Border(1, cp.privateTint.Alpha(0.32)).Children(func() {
					ui.Icon(c, kubai.ShieldCheck()).FontSize(26).TextColor(cp.privateTint)
				})
				ui.Text(c, s.tr("Private browsing")).FontSize(17).FontWeight(620).TextColor(p.Text)
			} else {
				ui.Box(c).Size(46, 46).Radius(14).Center().
					Background(settingsGlassControlBg(p, false)).Border(1, p.BorderSubtle).Children(func() {
					ui.Icon(c, kubai.Globe()).FontSize(22).TextColor(p.Accent)
				})
			}
		})

		searchBox := ui.Row(c.Key("browser-ntp-search")).FillWidth().MaxWidth(440).Height(40).
			Padding(0, 6, 0, 11).Gap(8).AlignItems(ui.Center)
		styleGlassField(searchBox, p, false)
		searchBox.Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(15).TextColor(p.TextSubtle).Shrink(0)
			glassTextInput(c.Key("browser-ntp-input"), p, &v.ntpDraft).
				Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false).
				Label(s.tr("Search or enter web address")).
				Placeholder(s.tr("Search or enter web address")).
				PlaceholderColor(p.TextSubtle).
				OnSubmit(func() { goURL(v.ntpDraft) })
			if strings.TrimSpace(v.ntpDraft) != "" {
				s.browserIconButton(c, p, "browser-ntp-go", s.tr("Go"), kubai.ArrowRight(), false, true,
					func() { goURL(v.ntpDraft) })
			}
		})

		ui.Row(c.Key("browser-ntp-shortcuts")).FillWidth().MaxWidth(440).Gap(6).
			AlignItems(ui.Start).Justify(ui.Center).Children(func() {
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
				{"preset-google", "Google", "https://www.google.com", kubai.Search(), p.IconMuted},
				{"preset-github", "GitHub", "https://github.com", kubai.GitBranch(), p.Text},
			}
			for _, sc := range shortcuts {
				item := sc
				tile := ui.ButtonBase(c.Key(item.key)).Label(item.label).
					Width(66).MinWidth(38).Shrink(1).Padding(6, 2).Gap(5).Radius(9).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				applyGlassButtonMotion(tile, p, reduceMotion, false)
				styleGlassOptionRow(tile, p, false, tile.Hovered() || tile.Focused())
				tile.Children(func() {
					ui.Column(c).Gap(5).AlignItems(ui.Center).MinWidth(0).Children(func() {
						ui.Box(c).Size(32, 32).Radius(8).Center().
							Background(settingsGlassControlBg(p, false)).Children(func() {
							ui.Icon(c, item.icon).FontSize(15).TextColor(item.tint)
						})
						ui.Text(c, item.label).FontSize(11).FontWeight(510).TextColor(p.Text).MinWidth(0).SingleLine().Ellipsis("…")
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
