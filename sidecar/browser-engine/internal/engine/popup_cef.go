package engine

import (
	"path/filepath"

	"kephal-browser-engine/internal/cef"
	"kephal-browser-engine/internal/policy"
	"kephal-browser-engine/internal/shm"
	"kephal-browser-engine/internal/wire"
)

type cefPopupKey struct {
	opener uint64
	id     int32
}

type cefPopup struct {
	key        cefPopupKey
	background bool
}

func (t *cefTab) OnBeforePopup(id int32, url string, disposition int32, userGesture bool, info *cef.WindowInfo, settings *cef.BrowserSettings) uintptr {
	b := t.backend
	if !userGesture || t.snap.AgentDriven || b.tabs[t.tabID] != t || !policy.IsNavigationAllowed(url) {
		return 0
	}
	if url == "" {
		url = "about:blank"
	}
	key := cefPopupKey{opener: t.tabID, id: id}
	if b.pendingPopups[key] != nil {
		return 0
	}
	b.nextPopupID++
	tabID := b.nextPopupID
	const newBackgroundTab = 4 // CEF_WOD_NEW_BACKGROUND_TAB
	popup := &cefTab{
		backend: b, tabID: tabID, widthPt: t.widthPt, heightPt: t.heightPt, scale: t.scale,
		keepAlive: t.keepAlive, accelerated: t.accelerated && !b.gpuFailed,
		popup: &cefPopup{key: key, background: disposition == newBackgroundTab},
		snap: wire.TabSnapshot{
			TabID: tabID, URL: url, Title: "New tab", Zoom: 1,
			Loading: url != "about:blank", Cursor: wire.CursorDefault, Context: t.snap.Context,
		},
		ring:       shm.NewTabRing(tabID, filepath.Join(b.profileDir, "shm")),
		cdpPending: make(map[int]uint64),
	}
	popup.pinned = cef.RegisterTab(tabID, popup)
	popup.awake.Store(!popup.popup.background)
	popup.armFirstPaint(url)
	window := cef.WindowlessInfo(popup.accelerated)
	info.WindowlessRenderingEnabled = window.WindowlessRenderingEnabled
	info.SharedTextureEnabled = window.SharedTextureEnabled
	info.ExternalBeginFrameEnabled = window.ExternalBeginFrameEnabled
	info.RuntimeStyle = window.RuntimeStyle
	settings.WindowlessFrameRate = b.currentPaneFPS()
	b.pendingPopups[key] = popup
	return popup.pinned.ClientPtr()
}

func (t *cefTab) OnPopupAborted(id int32) {
	t.backend.discardPendingPopup(cefPopupKey{opener: t.tabID, id: id})
}

func (b *CEFBackend) discardPendingPopup(key cefPopupKey) {
	if t := b.pendingPopups[key]; t != nil {
		delete(b.pendingPopups, key)
		t.ring.Release()
		cef.UnregisterTab(t.tabID)
		t.pinned.Unpin()
	}
}

func (t *cefTab) OnAfterCreated(browser uintptr) {
	if t.popup == nil || browser == 0 {
		return
	}
	b, popup := t.backend, t.popup
	t.popup = nil
	delete(b.pendingPopups, popup.key)
	b.mu.Lock()
	b.tabs[t.tabID] = t
	if !popup.background {
		b.focusedTab = t.tabID
	}
	snap := t.snap
	b.mu.Unlock()
	b.hub.SendControl(wire.EngineMsg{
		Type: "popup_created", TabID: popup.key.opener, Tab: &snap, Background: popup.background,
	})
	cef.AddRef(browser)
	t.attachBrowser(browser)
	b.applyPageLanguage(t)
	b.sendInternalCDP(t, "Runtime.enable", nil)
	b.sendInternalCDP(t, "Log.enable", nil)
	if b.dark != nil {
		b.sendColorScheme(t, *b.dark)
	}
	if !popup.background {
		t.setFocus(true)
	}
}
