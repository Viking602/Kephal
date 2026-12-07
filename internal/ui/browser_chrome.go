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

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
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
	if v.loaded && s.ctx != nil && s.browserSurface != nil && v.engine.Status == browser.EngineReady && v.engine.SocketPath != "" {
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
			defer s.bumpBrowserView(threadID, v)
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
	v.setMenuOpen(false)
	v.setFindOpen(false)
	v.setFindQuery("")
	v.cancelFind()
	v.setLibraryPage("")
	v.activeTabID = tabID
	v.revealTabID = tabID
	s.bumpBrowserView(threadID, v)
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
			v.setAddress(rec.Snapshot.TabID, rec.Snapshot.URL)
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
			defer s.bumpBrowserView(threadID, v)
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
			defer s.bumpBrowserView(threadID, v)
			v.setAddress(secondRec.Snapshot.TabID, secondRec.Snapshot.URL)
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
			defer s.bumpBrowserView(threadID, v)
			t, found := s.current()
			t, found = s.workspaceTarget(t, found)
			inWorkspace := found && t.ID == threadID
			wasSelected := inWorkspace && s.page == wsPageBrowser && v.activeTabID == tabID
			if inWorkspace && len(v.tabs) == 0 && v.openingTabs == 0 {
				s.removeWorkspaceTab(wsPageBrowser)
			}
			if v.activeTabID == tabID {
				v.activeTabID = 0
				v.setMenuOpen(false)
				v.setFindOpen(false)
				v.setFindQuery("")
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
					s.bumpBrowserView(threadID, v)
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
			s.bumpBrowserView(threadID, v)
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
			s.bumpBrowserView(threadID, v)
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
	toolbarBg     style.Color
	toolbarBorder style.Color
	navIcon       style.Color
	privateTint   style.Color
	privateBg     style.Color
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

func renderBrowserTabIcon[P paletteValue, C style.ColorValue, B ui.BoolValue](pal P, tab browser.TabRecord, fg C, reduceMotion B) {
	read := func() palette { return readPalette(pal) }
	var favicon ui.ImageSource
	mime, data, ok := strings.Cut(tab.Snapshot.Favicon, ",")
	if ok && (mime == "data:image/png;base64" || mime == "data:image/svg+xml;base64") {
		if raw, err := base64.StdEncoding.DecodeString(data); err == nil {
			favicon, _ = ui.DecodeImage(raw)
		}
	}

	private := tab.Snapshot.Context.Kind == "private"
	ui.Box().Key("browser-tab-icon").Style(
		style.Width(16), style.Height(16), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
	).Children(func() {
		kind := "globe"
		switch {
		case favicon != nil:
			kind = "fav"
		case private:
			kind = "private"
		}
		ui.Box().Key("browser-tab-icon-slot-"+kind).Style(
			style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill),
			style.Align(style.Center), style.Justify(style.Center),
			style.Dynamic(func() style.Attr {
				if readBool(reduceMotion) {
					return style.Attr{}
				}
				fade := style.Opacity(0)
				return style.Of(
					style.Enter(fade), style.Exit(fade),
					ui.Animate(&ui.Transition{Opacity: true, Animation: ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut}}),
				)
			}),
		).Children(func() {
			switch kind {
			case "fav":
				ui.Image(func() ui.ImageSource { return favicon }).Fit(ui.Contain).Key("browser-favicon").
					Style(style.Width(16), style.Height(16))
			case "private":
				ui.Icon(kubai.ShieldCheck()).Style(style.FontSize(12.5), style.TextColor(func() style.Color { return read().Accent }))
			default:
				ui.Icon(kubai.Globe()).Style(style.FontSize(12.5), style.TextColor(fg))
			}
		})
		if tab.Unseen {
			ui.Box().Style(
				style.Position(style.Absolute), style.Bottom(0), style.Right(0), style.Width(6), style.Height(6), style.Radius(3),
				style.Background(func() style.Color { return read().Accent }),
			).IgnoreInput(true)
		}
		if private && favicon != nil {
			ui.Icon(kubai.ShieldCheck()).Style(
				style.Position(style.Absolute), style.Top(0), style.Right(0), style.FontSize(8),
				style.Background(func() style.Color { return read().Surface }), style.TextColor(func() style.Color { return read().Accent }),
			).IgnoreInput(true)
		}
	})
}

// browserToolbar renders the active workspace tab's address and navigation controls.
func (s *desktop) browserToolbar(t domain.Thread, v *browserView, active func() browser.TabRecord) {
	rx := v.rxInit()
	ui.OnCleanup(func() { v.addressFocused = false })
	private := func() bool { return active().Snapshot.Context.Kind == "private" }
	loading := func() bool {
		tab := active().Snapshot
		return tab.Loading && !isBrowserNewTabURL(tab.URL)
	}
	zoom := func() float64 {
		if z := active().Snapshot.Zoom; z > 0 {
			return z
		}
		return 1
	}
	type addressTarget struct {
		tabID uint64
		url   string
	}
	ui.Watch(func() addressTarget {
		tab := active().Snapshot
		return addressTarget{tab.TabID, tab.URL}
	}, func(k, _ addressTarget) {
		if v.addressTabID != k.tabID || !v.addressFocused && v.addressSyncedURL != k.url {
			v.setAddress(k.tabID, k.url)
		}
	})
	run := func(action string) func() {
		return func() {
			v.setMenuOpen(false)
			tab, _ := s.activeBrowserTab(v)
			s.browserTabAction(t.ID, v, tab.Snapshot.TabID, action, false)
		}
	}

	ui.Column().Key("browser-toolbar-wrap").Style(
		style.Width(style.Fill), style.BorderWidth(0, 0, 1, 0),
		s.palStyle(func(p palette) style.Attr {
			cp := resolveBrowserChromePalette(p, private())
			return style.Of(style.Background(cp.toolbarBg), style.BorderColor(cp.toolbarBorder))
		}),
	).Children(func() {
		ui.Row().Key("browser-toolbar").Style(
			style.Width(style.Fill), style.Height(42), style.Padding(0, 10), style.Gap(7), style.Align(style.Center),
		).Children(func() {
			ui.Row().Key("bnav-cluster").Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				s.browserIconButton("bnav-back", s.trSig("Back"), kubai.ArrowLeft(),
					func() bool { return !active().Snapshot.CanGoBack }, nil, run("back"))
				s.browserIconButton("bnav-fwd", s.trSig("Forward"), kubai.ArrowRight(),
					func() bool { return !active().Snapshot.CanGoForward }, nil, run("forward"))
				ui.Show(loading, func() {
					stop := ui.ButtonBase().Key("bnav-reload").Label(s.trSig("Stop")).Style(
						style.Width(28), style.Height(28), style.Radius(8),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
						browserChromeButtonStyle(s.pal, nil, nil, s.reduceMotion),
					)
					stop.Children(func() {
						paintSpinningIcon("browser-reload-spinner", kubai.LoaderCircle(), 14, 14,
							s.palColor(func(p palette) style.Color { return p.IconMuted }), time.Second, s.reduceMotion)
					}).OnClick(run("stop"))
				}, func() {
					s.browserIconButton("bnav-reload", s.trSig("Reload"), kubai.RotateCw(),
						func() bool { return isBrowserNewTabURL(active().Snapshot.URL) }, nil, run("reload"))
				})
			})

			omnibox := ui.Row().Key("bnav-omnibox").Style(
				style.Grow(1), style.MinWidth(0), style.Height(30), style.Padding(0, 7, 0, 3), style.Gap(4),
				style.Align(style.Center), style.Overflow(style.Clip), glassFieldStyle(s.pal, nil),
			)
			omnibox.Children(func() {
				s.browserSiteBadge(t, v)
				glassTextInput(s.pal, rx.address).
					Placeholder(s.trSig("Search or enter web address")).
					OnChange(func() { v.addressDraft = rx.address.Peek() }).
					OnSubmit(func() {
						v.setMenuOpen(false)
						v.setLibraryPage("")
						s.bumpBrowserView(t.ID, v)
						tab, _ := s.activeBrowserTab(v)
						s.navigateBrowserTab(t.ID, v, tab.Snapshot.TabID, rx.address.Peek())
					}).
					OnTextKey(func(k ui.TextKey) bool {
						if k.Key != ui.KeyEscape || k.Mods != 0 {
							return false
						}
						tab, _ := s.activeBrowserTab(v)
						url := tab.Snapshot.URL
						if isBrowserNewTabURL(url) {
							url = ""
						}
						if k.Text() == url {
							return false
						}
						v.setAddress(tab.Snapshot.TabID, tab.Snapshot.URL)
						return true
					}).
					FocusRing(false).Key("bnav-address").Label(s.trSig("Address bar")).
					Style(
						style.Grow(1), style.MinWidth(0), style.FontSize(12.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					).OnFocus(func(focused bool) {
					v.addressFocused = focused
					if !focused {
						tab, _ := s.activeBrowserTab(v)
						if v.addressSyncedURL != tab.Snapshot.URL {
							v.setAddress(tab.Snapshot.TabID, tab.Snapshot.URL)
						}
					}
				})

				ui.Show(private, func() {
					ui.Row().Key("bnav-private-pill").Style(
						style.Height(20), style.Padding(0, 7), style.Gap(4), style.Radius(10),
						style.Align(style.Center), style.NoShrink(true),
						style.Background(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.13) })),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					).Children(func() {
						ui.Icon(kubai.ShieldCheck()).Style(style.FontSize(10.5))
						ui.Text(s.trSig("Private")).Style(style.FontSize(10.5), style.FontWeight(580), style.SingleLine(true))
					})
				})

				ui.Show(func() bool { return zoom() < 0.99 || zoom() > 1.01 }, func() {
					ui.ButtonBase().Key("bnav-zoom-reset").Label(s.trSig("Reset zoom")).Style(
						style.Height(20), style.Padding(0, 7), style.Radius(10),
						style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(
								style.Background(p.Accent.Alpha(0.14)), style.Hover(style.Background(p.Accent.Alpha(0.22))),
								style.Font(p.CodeFont), style.TextColor(p.Accent), p.TransitionAttr,
							)
						}),
					).Children(func() {
						ui.Text(func() string { return fmt.Sprintf("%d%%", int(zoom()*100+0.5)) }).Style(
							style.FontFeatures("tnum"), style.FontSize(10.5), style.FontWeight(580), style.SingleLine(true),
						)
					}).OnClick(func() {
						tab, _ := s.activeBrowserTab(v)
						s.browserTabZoom(t.ID, v, tab.Snapshot.TabID, 0)
					})
				})
			})

			ui.Row().Key("bnav-actions").Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				s.browserIconButton("bnav-ext", s.trSig("Open in external browser"), kubai.ExternalLink(), func() bool {
					url := strings.ToLower(active().Snapshot.URL)
					return !strings.HasPrefix(url, "http://") && !strings.HasPrefix(url, "https://")
				}, nil, func() {
					v.setMenuOpen(false)
					tab, _ := s.activeBrowserTab(v)
					openExternalURL(tab.Snapshot.URL)
				})
				s.browserToolbarMenu(t, v)
			})
		})
	})
}

func (s *desktop) browserFindOverlay(t domain.Thread, v *browserView, active func() browser.TabRecord, viewportWidth func() float32) {
	rx := v.rxInit()
	ui.Watch(rx.findOpen.Get, func(open, prev bool) {
		if !open && prev && v.findOpen {
			tab, _ := s.activeBrowserTab(v)
			s.closeBrowserFind(t.ID, v, tab.Snapshot.TabID)
		}
	})
	size := func() float32 {
		if width := viewportWidth(); width > 0 {
			return min(365, max(1, width-12))
		}
		return s.browserPopoverWidth(365)
	}
	anchor := ui.Box().Key("browser-find-anchor").IgnoreInput(true).Style(
		style.Position(style.Absolute), style.Right(8), style.Top(0), style.Width(size), style.Height(0),
	)
	liquidPopover("browser-find-bar", anchor, rx.findOpen, overlay.Bottom, s.pal, s.stageAnimActive, func() {
		find := func(forward, next bool) {
			tab, _ := s.activeBrowserTab(v)
			v.findQuery = rx.findQuery.Peek()
			s.browserFind(t.ID, v, tab.Snapshot.TabID, v.findQuery, forward, next)
		}
		closeFind := func() {
			tab, _ := s.activeBrowserTab(v)
			s.closeBrowserFind(t.ID, v, tab.Snapshot.TabID)
		}
		ui.Row().Style(style.Width(func() float32 { return max(1, size()-16) }), style.Height(30), style.Gap(4), style.Align(style.Center)).Children(func() {
			s.browserSearchField("browser-find-input", rx.findQuery, s.trSig("Find in page…"),
				func() { find(true, false) }, func() { find(true, true) }).Style(style.Grow(1), style.Height(30))
			ui.Show(func() bool { return rx.findQuery.Get() != "" }, func() {
				ui.Text(func() string {
					tab := active()
					return fmt.Sprintf("%d / %d", tab.FindActive, tab.FindCount)
				}).Style(
					style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true), style.NoShrink(true),
				)
			})
			disabled := func() bool { return active().FindCount == 0 }
			s.browserIconButton("bfind-prev", s.trSig("Previous match"), kubai.ChevronUp(), disabled, nil, func() { find(false, true) })
			s.browserIconButton("bfind-next", s.trSig("Next match"), kubai.ChevronDown(), disabled, nil, func() { find(true, true) })
			s.browserIconButton("bfind-close", s.trSig("Close find bar"), kubai.X(), nil, nil, closeFind)
		})
	})
}

func (s *desktop) closeBrowserFind(threadID string, v *browserView, tabID uint64) {
	v.setFindOpen(false)
	v.setFindQuery("")
	s.browserFind(threadID, v, tabID, "", true, false)
	s.bumpBrowserView(threadID, v)
}

func (s *desktop) browserContextBars(t domain.Thread, v *browserView, active func() browser.TabRecord) {
	firstDownload := func() (browser.DownloadFile, bool) {
		for _, file := range active().Downloads {
			if file.State == browser.DownloadWaiting || file.State == browser.DownloadPending || file.State == browser.DownloadPaused {
				return file, true
			}
		}
		return browser.DownloadFile{}, false
	}
	hasNotices := func() bool {
		tab := active()
		_, downloading := firstDownload()
		return downloading || v.engine.Hung || tab.FilePicker != nil || tab.Refusal != "" || tab.BlockedPopup != "" ||
			tab.PendingDialog != nil || tab.PendingPerm != nil || tab.Snapshot.LoadError != ""
	}

	c := ui.Current()
	guarded := ui.NewSignal(false)
	var cancelGuard func()
	ui.Watch(func() time.Time {
		tab := active()
		if tab.Snapshot.AgentDriven {
			return tab.RevealedAt
		}
		return time.Time{}
	}, func(revealed, _ time.Time) {
		if cancelGuard != nil {
			cancelGuard()
		}
		left := time.Until(revealed.Add(agentPromptGuardWindow))
		guarded.Set(!revealed.IsZero() && left > 0)
		if guarded.Peek() {
			cancelGuard = c.After(left, func() { guarded.Set(false) })
		}
	})
	ui.OnCleanup(func() {
		if cancelGuard != nil {
			cancelGuard()
		}
	})

	button := func(key, label string, primary bool, disabled func() bool, run func()) {
		variant := action.Default
		if primary {
			variant = action.Primary
		}
		lobeBtn(s.pal, key, s.trSig(label), btnOpts{Variant: variant, Size: ltheme.Small, DisabledFn: disabled}).OnClick(run)
	}
	ui.Show(hasNotices, func() {
		ui.Column().Key("browser-notices").Style(
			style.Width(style.Fill), style.Padding(6, 10), style.Gap(5),
			style.Background(s.palColor(func(p palette) style.Color { return p.Toolbar })),
		).Children(func() {
			ui.DynamicOn(func() *browser.PageFilePicker { return active().FilePicker }, func(request *browser.PageFilePicker) {
				if request != nil {
					s.browserFilePickerBar(v, ui.Untrack(active))
				}
			})
			ui.DynamicOn(func() browser.DownloadFile {
				file, _ := firstDownload()
				return file
			}, func(file browser.DownloadFile) {
				if file.ID != "" {
					s.browserDownloadRow(v, file)
				}
			})
			ui.Show(func() bool {
				_ = s.browserStateRev(t.ID, v)
				return v.engine.Hung
			}, func() {
				browserNoticeRow(s.pal, "browser-hung-bar", s.trSig("Browser engine is unresponsive."), kubai.ShieldAlert(), true, func() {
					button("browser-hung-recover", "Reconnect", false, nil, func() { s.ensureBrowserEngine(t.ID, v) })
				})
			})
			ui.Show(func() bool { return active().Refusal != "" }, func() {
				browserNoticeRow(s.pal, "browser-refusal-bar", func() string {
					return fmt.Sprintf("%s (%s)", s.trSig("Navigation blocked by browser security policy")(), active().Refusal)
				}, kubai.ShieldAlert(), true, nil)
			})
			ui.Show(func() bool { return active().BlockedPopup != "" }, func() {
				browserNoticeRow(s.pal, "browser-popup-bar", func() string {
					return s.trSig("Popup blocked")() + " · " + displayElidedURL(active().BlockedPopup, 48)
				}, kubai.Info(), false, func() {
					button("bpopup-allow", "Open in Tab", true, guarded.Get, func() {
						tab, _ := s.activeBrowserTab(v)
						s.openBrowserTab(t.ID, v, tab.BlockedPopup, tab.Snapshot.Context.Kind == "private")
					})
				})
			})

			type pendingDialog struct {
				tabID  uint64
				dialog browser.PageDialog
			}
			ui.DynamicOn(func() pendingDialog {
				tab := active()
				if tab.PendingDialog == nil {
					return pendingDialog{}
				}
				return pendingDialog{tab.Snapshot.TabID, *tab.PendingDialog}
			}, func(prompt pendingDialog) {
				if prompt.tabID == 0 {
					return
				}
				dlg, tabID := prompt.dialog, prompt.tabID
				if v.dialogID != dlg.ID {
					v.dialogID, v.dialogInput = dlg.ID, dlg.DefaultText
				}
				draft := ui.NewSignal(v.dialogInput)
				answer := func(accept bool) {
					s.browserAnswerDialog(t.ID, v, tabID, dlg.ID, accept, draft.Peek())
				}
				ui.Column().Key(fmt.Sprintf("browser-dlg-%d", dlg.ID)).Style(
					style.Width(style.Fill), style.Padding(8, 10), style.Gap(6), style.Radius(9), style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(settingsGlassControlBg(p, false)), style.BorderColor(p.BorderSubtle))
					}),
				).Children(func() {
					ui.Row().Style(style.Gap(7), style.Align(style.Center)).Children(func() {
						ui.Icon(kubai.Info()).Style(
							style.FontSize(14), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })), style.NoShrink(true),
						)
						ui.Text(func() string {
							if dlg.Origin != "" {
								return dlg.Origin
							}
							return s.trSig("Page dialog")()
						}).Style(
							style.FontSize(12), style.FontWeight(600), style.MinWidth(0), style.SingleLine(true), style.Ellipsis("…"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					})
					if dlg.Message != "" {
						ui.Text(dlg.Message).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted }))).Selectable()
					}
					if dlg.Kind == browser.DialogPrompt {
						glassFieldInput(s.pal, draft, field.InputProps{Size: ltheme.Small}).
							Placeholder(s.trSig("Enter response…")).OnChange(func() { v.dialogInput = draft.Peek() }).OnSubmit(func() {
							if !guarded.Peek() {
								answer(true)
							}
						})
					}
					ui.Row().Style(style.Gap(6), style.Justify(style.End)).Children(func() {
						if dlg.Kind != browser.DialogAlert {
							button("bdlg-cancel", "Cancel", false, guarded.Get, func() {
								s.browserAnswerDialog(t.ID, v, tabID, dlg.ID, false, "")
							})
						}
						button("bdlg-ok", "Confirm", true, guarded.Get, func() { answer(true) })
					})
				})
			})

			type pendingPermission struct {
				tabID      uint64
				permission *browser.PermissionPrompt
				remember   bool
			}
			ui.DynamicOn(func() pendingPermission {
				tab := active()
				perm := tab.PendingPerm
				if perm == nil {
					return pendingPermission{}
				}
				remember := perm.IsMedia && perm.Origin == perm.TopOrigin && tab.Snapshot.Context.Kind != "private" && !tab.Snapshot.AgentDriven
				return pendingPermission{tab.Snapshot.TabID, perm, remember}
			}, func(prompt pendingPermission) {
				perm, tabID := prompt.permission, prompt.tabID
				if perm == nil {
					return
				}
				message := func() string {
					_ = s.rxInit().language.Get()
					kinds := make([]string, 0, len(perm.Kinds))
					for _, kind := range perm.Kinds {
						key := "Site permission: " + string(kind)
						label := s.tr(key)
						if label == key {
							label = s.tr(string(kind))
						}
						kinds = append(kinds, label)
					}
					return fmt.Sprintf("%s %s · %s", perm.Origin, s.tr("requests permission"), strings.Join(kinds, ", "))
				}
				browserNoticeRow(s.pal, fmt.Sprintf("browser-perm-%d", perm.ID), message, kubai.ShieldCheck(), false, func() {
					button("bperm-deny", "Deny", false, nil, func() {
						s.browserAnswerPermission(t.ID, v, tabID, perm.ID, false, false, false)
					})
					if perm.IsMedia {
						button("bperm-once", "Allow once", false, guarded.Get, func() {
							s.browserAnswerPermission(t.ID, v, tabID, perm.ID, true, false, false)
						})
					}
					if prompt.remember || !perm.IsMedia {
						label := "Allow"
						if prompt.remember {
							label = "Always allow"
						}
						button("bperm-always", label, true, guarded.Get, func() {
							s.browserAnswerPermission(t.ID, v, tabID, perm.ID, true, false, prompt.remember)
						})
					}
				})
			})
			ui.Show(func() bool { return active().Snapshot.LoadError != "" }, func() {
				browserNoticeRow(s.pal, "browser-load-err", func() string {
					return s.trSig("Page failed to load")() + " · " + active().Snapshot.LoadError
				}, kubai.ShieldAlert(), true, func() {
					button("berr-reload", "Reload", false, nil, func() {
						tab, _ := s.activeBrowserTab(v)
						s.browserTabAction(t.ID, v, tab.Snapshot.TabID, "reload", true)
					})
				})
			})
		})
	})
}

// browserSetupView presents the browser installation state in the workspace.
func (s *desktop) browserSetupView(t domain.Thread, v *browserView) {
	status := func() browser.EngineStatus {
		_ = s.browserStateRev(t.ID, v)
		return v.engine.Status
	}
	install := func() browser.InstallState {
		_ = s.browserStateRev(t.ID, v)
		return v.engine.Install
	}
	progress := func() float32 {
		inst := install()
		if inst.TotalBytes <= 0 {
			return 0
		}
		return min(1, float32(inst.DownloadedBytes)/float32(inst.TotalBytes))
	}
	accent := s.palColor(func(p palette) style.Color { return p.Accent })
	ui.Column().Key("browser-setup").Style(
		style.Width(style.Fill), style.Height(style.Fill), style.Grow(1),
		style.Padding(18), style.Align(style.Center), style.Justify(style.Center),
	).Children(func() {
		ui.Column().Key("browser-setup-card").Style(
			style.Width(style.Fill), style.MaxWidth(356), style.Padding(24, 20, 20, 20),
			style.Gap(14), style.Radius(16), style.Align(style.Center), style.BorderWidth(1),
			style.BorderColor(s.palColor(floatingDockGlassBorder)),
			style.Shadow(func() style.BoxShadow {
				return style.BoxShadow{Y: 10, Blur: 32, Color: floatingDockGlassShadow(s.pal())}
			}),
		).MaterialFunc(func() ui.Material {
			p := s.pal()
			return shellGlassMaterial(p, resolveAtelierChrome(p).TopbarBg, 0.68, 0.70, 24, s.stageAnimActive())
		}).Children(func() {
			ui.Box().Style(
				style.Width(50), style.Height(50), style.Radius(15), style.Align(style.Center), style.Justify(style.Center),
				style.BorderWidth(1), style.BorderColor(s.palColor(floatingDockGlassBorder)),
				style.Shadow(func() style.BoxShadow {
					return style.BoxShadow{Y: 4, Blur: 16, Color: floatingDockGlassShadow(s.pal())}
				}),
			).MaterialFunc(func() ui.Material {
				p := s.pal()
				return liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceRaised, false, s.stageAnimActive())
			}).Children(func() {
				ui.Icon(kubai.Globe()).Style(style.FontSize(23), style.TextColor(accent))
			})
			ui.Text(s.trSig("Built-in Browser")).Style(
				style.FontSize(15), style.FontWeight(630), style.TextAlign(style.Center),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)

			ui.DynamicOn(status, func(st browser.EngineStatus) {
				switch st {
				case browser.EngineDownloading:
					ui.Column().Style(style.Width(style.Fill), style.Gap(7), style.Padding(4, 2)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
							ui.Text(s.trSig("Preparing browser component…")).Style(
								style.FontSize(11.5), style.FontWeight(560), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
							ui.Spacer()
							ui.Text(func() string {
								inst := install()
								const mb = 1024 * 1024
								if inst.TotalBytes > 0 {
									return fmt.Sprintf("%.1f / %.1f MB · %d%%",
										float64(inst.DownloadedBytes)/mb, float64(inst.TotalBytes)/mb, int(progress()*100+0.5))
								}
								if inst.DownloadedBytes > 0 {
									return fmt.Sprintf("%.1f MB", float64(inst.DownloadedBytes)/mb)
								}
								return ""
							}).Style(
								style.Font(func() string { return s.pal().CodeFont }), style.FontFeatures("tnum"), style.FontSize(11),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
						})
						browserProgressBar(s.pal, progress)
					})
				case browser.EngineVerifying, browser.EngineConnecting:
					icon, label := kubai.ShieldCheck(), "Verifying browser component…"
					if st == browser.EngineConnecting {
						icon, label = kubai.Globe(), "Starting built-in browser…"
					}
					ui.Row().Style(
						style.Padding(7, 12), style.Gap(7), style.Radius(9), style.Align(style.Center), style.BorderWidth(1),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Background(p.Accent.Alpha(0.10)), style.BorderColor(p.Accent.Alpha(0.24)), style.TextColor(p.Accent))
						}),
					).Children(func() {
						ui.Icon(icon).Style(style.FontSize(13))
						ui.Text(s.trSig(label)).Style(style.FontSize(11.5), style.FontWeight(560))
					})
				case browser.EngineFailed:
					browserNoticeRow(s.pal, "browser-install-error", func() string {
						if msg := strings.TrimSpace(install().Error); msg != "" {
							return msg
						}
						return s.trSig("Unable to start the built-in browser. Please try again.")()
					}, kubai.ShieldAlert(), true, nil)
				}
			})

			ui.Column().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Show(func() bool {
					st := status()
					return st == browser.EngineNotInstalled || st == browser.EngineFailed
				}, func() {
					label := func() string {
						if status() == browser.EngineFailed {
							return s.trSig("Retry")()
						}
						return s.trSig("Install Browser Component")()
					}
					nebulaGradientButton(s.pal, "browser-install-btn", label, kubai.Download(), 32,
						func() bool { return !s.rxInit().connected.Get() }, func() { s.startBrowserInstall(t.ID, v) })
				})
				settingsGlassButton(s.pal, "browser-setup-chrome", s.trSig("Open in Google Chrome"), kubai.ExternalLink(),
					false, false, false, func() { s.openChrome(v, nil, false) })
			})
		})
	})
}

// browserNewTabPage renders the workspace's new-tab shortcuts and address field.
func (s *desktop) browserNewTabPage(t domain.Thread, v *browserView, active func() browser.TabRecord) {
	query := v.rxInit().newTabQuery
	private := func() bool { return active().Snapshot.Context.Kind == "private" }
	goURL := func(raw string) {
		if raw = strings.TrimSpace(raw); raw == "" {
			return
		}
		v.setMenuOpen(false)
		v.ntpDraft = ""
		query.Set("")
		tab, _ := s.activeBrowserTab(v)
		if tab.Snapshot.TabID != 0 {
			s.navigateBrowserTab(t.ID, v, tab.Snapshot.TabID, raw)
		} else {
			s.openBrowserTab(t.ID, v, raw, false)
		}
	}
	accent := s.palColor(func(p palette) style.Color { return p.Accent })
	ui.Column().Key("browser-ntp").Style(
		style.Width(style.Fill), style.Height(style.Fill), style.Grow(1),
		style.Padding(16), style.Align(style.Center), style.Justify(style.Center), style.Gap(16),
	).Children(func() {
		ui.Column().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Show(private, func() {
				ui.Box().Style(
					style.Width(56), style.Height(56), style.Radius(28), style.Align(style.Center), style.Justify(style.Center),
					style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.32) })),
					style.Background(s.palColor(func(p palette) style.Color { return p.Accent.Alpha(0.13) })),
				).Children(func() {
					ui.Icon(kubai.ShieldCheck()).Style(style.FontSize(26), style.TextColor(accent))
				})
				ui.Text(s.trSig("Private browsing")).Style(
					style.FontSize(17), style.FontWeight(620), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
			}, func() {
				ui.Box().Style(
					style.Width(46), style.Height(46), style.Radius(14), style.Align(style.Center), style.Justify(style.Center),
					style.BorderWidth(1), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassControlBg(p, false) })),
				).Children(func() {
					ui.Icon(kubai.Globe()).Style(style.FontSize(22), style.TextColor(accent))
				})
			})
		})

		ui.Row().Key("browser-ntp-search").Style(
			style.Width(style.Fill), style.MaxWidth(440), style.Height(40), style.Padding(0, 6, 0, 11),
			style.Gap(8), style.Align(style.Center), glassFieldStyle(s.pal, nil),
		).Children(func() {
			subtle := s.palColor(func(p palette) style.Color { return p.TextSubtle })
			ui.Icon(kubai.Search()).Style(style.FontSize(15), style.TextColor(subtle), style.NoShrink(true))
			label := s.trSig("Search or enter web address")
			submit := func() { goURL(query.Peek()) }
			glassTextInput(s.pal, query).Placeholder(label).
				OnChange(func() { v.ntpDraft = query.Peek() }).OnSubmit(submit).FocusRing(false).Key("browser-ntp-input").Label(label).
				Style(
					style.Grow(1), style.MinWidth(0), style.FontSize(13), style.PlaceholderColor(subtle),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
			ui.Show(func() bool { return strings.TrimSpace(query.Get()) != "" }, func() {
				s.browserIconButton("browser-ntp-go", s.trSig("Go"), kubai.ArrowRight(), nil, func() bool { return true }, submit)
			})
		})

		type shortcut struct {
			key, label, url string
			icon            *ui.SVG
			tint            func() style.Color
		}
		shortcuts := []shortcut{
			{"preset-3000", ":3000", "http://127.0.0.1:3000", kubai.Terminal(), accent},
			{"preset-5173", ":5173", "http://127.0.0.1:5173", kubai.Code(), accent},
			{"preset-8080", ":8080", "http://127.0.0.1:8080", kubai.Globe(), accent},
			{"preset-google", "Google", "https://www.google.com", kubai.Search(), s.palColor(func(p palette) style.Color { return p.IconMuted })},
			{"preset-github", "GitHub", "https://github.com", kubai.GitBranch(), s.palColor(func(p palette) style.Color { return p.Text })},
		}
		ui.Row().Key("browser-ntp-shortcuts").Style(
			style.Width(style.Fill), style.MaxWidth(440), style.Gap(6), style.Align(style.Start), style.Justify(style.Center),
		).Children(func() {
			ui.For(shortcuts, func(item shortcut) string { return item.key }, func(item shortcut) {
				ui.ButtonBase().Key(item.key).Label(item.label).Style(
					style.Width(66), style.MinWidth(38), style.Shrink(1), style.Padding(6, 2), style.Gap(5),
					style.Radius(9), style.Align(style.Center), style.Cursor(style.CursorPointer),
					glassOptionRowStyle(s.pal, nil),
				).Children(func() {
					ui.Column().Style(style.Gap(5), style.Align(style.Center), style.MinWidth(0)).Children(func() {
						ui.Box().Style(
							style.Width(32), style.Height(32), style.Radius(8), style.Align(style.Center), style.Justify(style.Center),
							style.Background(s.palColor(func(p palette) style.Color { return settingsGlassControlBg(p, false) })),
						).Children(func() {
							ui.Icon(item.icon).Style(style.FontSize(15), style.TextColor(item.tint))
						})
						ui.Text(item.label).Style(
							style.FontSize(11), style.FontWeight(510), style.MinWidth(0), style.SingleLine(true), style.Ellipsis("…"),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					})
				}).OnClick(func() { goURL(item.url) })
			})
		})

		ui.Show(private, func() {
			ui.Text(s.trSig("Pages you view in this tab stay isolated and are cleared when closed.")).Style(
				style.FontSize(11.5), style.LineHeight(1.5), style.TextAlign(style.Center), style.MaxWidth(340),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
		})
	})
}
