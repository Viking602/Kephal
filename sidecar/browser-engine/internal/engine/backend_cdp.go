package engine

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"maps"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"kephal-browser-engine/internal/keys"
	"kephal-browser-engine/internal/output"
	"kephal-browser-engine/internal/policy"
	"kephal-browser-engine/internal/shm"
	"kephal-browser-engine/internal/wire"
)

type rawScreencastFrame struct {
	id          uint64
	dataBase64  string
	deviceWidth float64
}

// Windows can reuse a native RGBA decode buffer. Other platforms use Go's decoder.
var decodeNativeScreencastJPEG func([]byte, *image.RGBA) bool
var screencastRGBABuffers = sync.Pool{New: func() any { return new(image.RGBA) }}

type pendingViewport struct {
	widthPt  float32
	heightPt float32
	scale    float32
}

type cdpTab struct {
	tabID        uint64
	targetID     string
	sessionID    string
	widthPt      float32
	heightPt     float32
	scale        float32
	awake        atomic.Bool
	frozen       bool
	screencastOn bool
	heldButtons  int
	dialogSeq    atomic.Uint64
	frameSeq     atomic.Uint64
	paintMu      sync.Mutex
	lastPaintID  uint64
	resizeSeq    atomic.Uint64
	resizeMu     sync.Mutex
	lastApplyAt  time.Time
	snap         wire.TabSnapshot
	ring         *shm.TabRing

	// 1-deep latest-wins frame decode slot so slow decode never builds up latency.
	frameCh  chan rawScreencastFrame
	stopCh   chan struct{}
	stopOnce sync.Once
}

func (t *cdpTab) closeDecoder() {
	t.awake.Store(false)
	t.stopOnce.Do(func() { close(t.stopCh) })
}

func (t *cdpTab) releaseFrames() {
	t.paintMu.Lock()
	defer t.paintMu.Unlock()
	// A decode started before hiding must not recreate the pool after a wake.
	t.lastPaintID = max(t.lastPaintID, t.frameSeq.Load())
	t.ring.Release()
}

func (t *cdpTab) paintFrame(id uint64, scale float32, img image.Image, hub *output.Hub) {
	t.paintMu.Lock()
	defer t.paintMu.Unlock()
	if !t.awake.Load() || id <= t.lastPaintID {
		return
	}
	t.lastPaintID = id
	t.ring.PaintImage(id, scale, img, hub)
}

// CDPBackend is the 100% pure-Go (CGO_ENABLED=0) off-screen Chromium backend.
// It runs an isolated headless Chromium child process, multiplexes all tabs
// over a single browser-level CDP WebSocket, and decodes live Page.startScreencast
// frames directly into the cross-platform 3-slot zero-copy SHM RGBA ring buffer.
type CDPBackend struct {
	profileDir string
	hub        *output.Hub

	mu              sync.Mutex
	bootMu          sync.Mutex
	proc            *chromiumProc
	cdp             *cdpClient
	chromiumMajor   uint32
	userAgentParams map[string]any
	language        string
	privateCtxID    string
	tabs            map[uint64]*cdpTab
	bySession       map[string]*cdpTab
	pendingResize   map[uint64]pendingViewport
	visibleTabs     map[uint64]bool
	unthrottledTabs map[uint64]bool
	focusedTab      uint64
	dark            *bool
	closed          bool
}

func NewCDPBackend(profileDir string, hub *output.Hub, language string) *CDPBackend {
	return &CDPBackend{
		profileDir:      profileDir,
		hub:             hub,
		chromiumMajor:   136,
		language:        language,
		tabs:            make(map[uint64]*cdpTab),
		bySession:       make(map[string]*cdpTab),
		pendingResize:   make(map[uint64]pendingViewport),
		visibleTabs:     make(map[uint64]bool),
		unthrottledTabs: make(map[uint64]bool),
	}
}

func (b *CDPBackend) Start() error {
	// Pre-warm headless Chromium asynchronously while AF_UNIX "listening" and
	// hello/ready handshakes complete instantaneously, cutting first-tab open latency.
	go func() {
		_, _ = b.ensureChromium()
	}()
	return nil
}

func (b *CDPBackend) WaitsForTexture() bool { return false }

func (b *CDPBackend) PollFrames() {}

func (b *CDPBackend) PumpWork() {}

func (b *CDPBackend) IsEmpty() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.tabs) == 0
}

func (b *CDPBackend) HasAwakeTabs() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, t := range b.tabs {
		if t.awake.Load() {
			return true
		}
	}
	return false
}

func (b *CDPBackend) Close() {
	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return
	}
	b.closed = true
	tabs := make([]*cdpTab, 0, len(b.tabs))
	for _, t := range b.tabs {
		tabs = append(tabs, t)
	}
	b.tabs = make(map[uint64]*cdpTab)
	b.bySession = make(map[string]*cdpTab)
	cdp := b.cdp
	proc := b.proc
	b.cdp = nil
	b.proc = nil
	b.mu.Unlock()

	for _, t := range tabs {
		t.closeDecoder()
		t.releaseFrames()
	}
	if cdp != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 800*time.Millisecond)
		_, _ = cdp.Call(ctx, "", "Browser.close", nil)
		cancel()
		cdp.Close()
	}
	if proc != nil {
		proc.Close()
	}
}

// ensureChromium starts headless Chromium once without holding b.mu so hello/ready,
// resize, and residency messages never stall during browser cold start.
func (b *CDPBackend) ensureChromium() (*cdpClient, error) {
	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return nil, fmt.Errorf("browser backend closed")
	}
	if b.cdp != nil {
		c := b.cdp
		b.mu.Unlock()
		return c, nil
	}
	b.mu.Unlock()

	b.bootMu.Lock()
	defer b.bootMu.Unlock()

	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return nil, fmt.Errorf("browser backend closed")
	}
	if b.cdp != nil {
		c := b.cdp
		b.mu.Unlock()
		return c, nil
	}
	b.mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	proc, err := launchHeadlessChromium(ctx, b.profileDir)
	if err != nil {
		return nil, err
	}
	client, err := dialCDP(ctx, proc.wsURL, b.onCDPEvent)
	if err != nil {
		proc.Close()
		return nil, err
	}

	var major uint32
	var uaParams map[string]any
	if raw, err := client.Call(ctx, "", "Browser.getVersion", nil); err == nil {
		var ver struct {
			Product string `json:"product"`
		}
		if json.Unmarshal(raw, &ver) == nil {
			major = parseChromiumMajor(ver.Product)
			uaParams = buildDesktopChromeUAParams(ver.Product)
		}
	}
	if uaParams == nil {
		uaParams = buildDesktopChromeUAParams(fmt.Sprintf("Chrome/%d.0.0.0", max(int(major), 136)))
	}

	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		client.Close()
		proc.Close()
		return nil, fmt.Errorf("browser backend closed")
	}
	b.proc = proc
	b.cdp = client
	if major > 0 {
		b.chromiumMajor = major
	}
	b.userAgentParams = uaParams
	b.mu.Unlock()
	return client, nil
}

// Keep the desktop UA and client hints independent of viewport size.
func buildDesktopChromeUAParams(product string) map[string]any {
	fullVer := ""
	if idx := strings.IndexByte(product, '/'); idx >= 0 {
		fullVer = strings.TrimSpace(product[idx+1:])
	}
	if fullVer == "" {
		fullVer = "136.0.0.0"
	}
	majorStr := fullVer
	if dot := strings.IndexByte(fullVer, '.'); dot > 0 {
		majorStr = fullVer[:dot]
	}

	var ua string
	switch runtime.GOOS {
	case "windows":
		ua = fmt.Sprintf("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s Safari/537.36", fullVer)
	case "darwin":
		ua = fmt.Sprintf("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s Safari/537.36", fullVer)
	default:
		ua = fmt.Sprintf("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s Safari/537.36", fullVer)
	}

	navPlatform := "Linux x86_64"
	chPlatform := "Linux"
	chPlatformVer := "6.6.0"
	arch := "x86"
	if runtime.GOARCH == "arm64" {
		arch = "arm"
	}
	switch runtime.GOOS {
	case "windows":
		navPlatform = "Win32"
		chPlatform = "Windows"
		chPlatformVer = "15.0.0"
	case "darwin":
		navPlatform = "MacIntel"
		chPlatform = "macOS"
		chPlatformVer = "15.0.0"
	}

	meta := map[string]any{
		"brands": []map[string]any{
			{"brand": "Not:A-Brand", "version": "99"},
			{"brand": "Google Chrome", "version": majorStr},
			{"brand": "Chromium", "version": majorStr},
		},
		"fullVersionList": []map[string]any{
			{"brand": "Not:A-Brand", "version": "99.0.0.0"},
			{"brand": "Google Chrome", "version": fullVer},
			{"brand": "Chromium", "version": fullVer},
		},
		"fullVersion":     fullVer,
		"platform":        chPlatform,
		"platformVersion": chPlatformVer,
		"architecture":    arch,
		"model":           "",
		"mobile":          false,
		"bitness":         "64",
		"wow64":           false,
	}
	return map[string]any{
		"userAgent":         ua,
		"platform":          navPlatform,
		"userAgentMetadata": meta,
	}
}

func parseChromiumMajor(product string) uint32 {
	if idx := strings.IndexByte(product, '/'); idx >= 0 {
		rest := product[idx+1:]
		if dot := strings.IndexByte(rest, '.'); dot > 0 {
			if n, err := strconv.Atoi(rest[:dot]); err == nil && n > 0 {
				return uint32(n)
			}
		}
	}
	return 0
}

func (b *CDPBackend) Handle(clientID uint64, msg wire.HostMsg) bool {
	switch msg.Type {
	case "hello":
		role := output.RoleControl
		if msg.Role == "surface" {
			role = output.RoleSurface
		}
		b.hub.SetRole(clientID, role)

		b.mu.Lock()
		major := b.chromiumMajor
		snaps := make([]wire.TabSnapshot, 0, len(b.tabs))
		tabs := make([]*cdpTab, 0, len(b.tabs))
		for _, t := range b.tabs {
			snaps = append(snaps, t.snap)
			tabs = append(tabs, t)
		}
		b.mu.Unlock()

		b.hub.SendTo(clientID, wire.EngineMsg{
			Type:          "ready",
			ChromiumMajor: major,
			PID:           uint32(os.Getpid()),
			Revision:      wire.EngineRevision,
			ShmFrames:     true,
			TabLifecycle:  true,
			Hibernation:   true,
		})
		if len(snaps) > 0 {
			b.hub.SendTo(clientID, wire.EngineMsg{Type: "tab_list", Tabs: snaps})
			if role == output.RoleSurface {
				for _, t := range tabs {
					t.ring.ForgetReads()
					t.ring.AnnounceTo(clientID, b.hub)
					if t.awake.Load() {
						b.restartScreencast(t)
					}
				}
			}
		}
		return true

	case "open_tab":
		go b.openTab(msg)
		return true

	case "close_tab":
		b.closeTab(msg.TabID, true)
		return true

	case "focus_tab":
		b.mu.Lock()
		b.focusedTab = msg.TabID
		t := b.tabs[msg.TabID]
		cdp := b.cdp
		b.mu.Unlock()
		if t != nil && cdp != nil {
			_ = cdp.Send("", "Target.activateTarget", map[string]any{"targetId": t.targetID})
		}
		return true

	case "set_visible_tabs":
		b.mu.Lock()
		b.visibleTabs = make(map[uint64]bool, len(msg.TabIDs))
		for _, id := range msg.TabIDs {
			b.visibleTabs[id] = true
		}
		b.mu.Unlock()
		b.reconcileResidency()
		return true

	case "set_tab_unthrottled":
		b.mu.Lock()
		if msg.Active {
			b.unthrottledTabs[msg.TabID] = true
		} else {
			delete(b.unthrottledTabs, msg.TabID)
		}
		b.mu.Unlock()
		b.reconcileResidency()
		return true

	case "freeze_tab":
		b.setTabFrozen(msg.TabID, msg.Frozen)
		return true

	case "hibernate_tab":
		b.closeTab(msg.TabID, false)
		return true

	case "navigate":
		if !policy.IsNavigationAllowed(msg.URL) {
			b.hub.SendControl(wire.EngineMsg{Type: "refused", TabID: msg.TabID, Reason: "blocked_scheme"})
			return true
		}
		b.setTabFrozen(msg.TabID, false)
		t, cdp := b.lookup(msg.TabID)
		if t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.navigate", map[string]any{"url": msg.URL})
		}
		return true

	case "back":
		b.navigateHistoryDelta(msg.TabID, -1)
		return true

	case "forward":
		b.navigateHistoryDelta(msg.TabID, +1)
		return true

	case "reload":
		b.setTabFrozen(msg.TabID, false)
		if t, cdp := b.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.reload", map[string]any{"ignoreCache": msg.IgnoreCache})
		}
		return true

	case "stop":
		if t, cdp := b.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.stopLoading", nil)
		}
		return true

	case "set_zoom":
		b.setZoom(msg.TabID, msg.Factor)
		return true

	case "set_color_scheme":
		b.setColorScheme(msg.Dark)
		return true

	case "set_language":
		b.setLanguage(msg.Language)
		return true

	case "resize":
		b.resizeTab(msg.TabID, msg.WidthPt, msg.HeightPt, msg.Scale)
		return true

	case "mouse_move":
		if t, cdp := b.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Input.dispatchMouseEvent", map[string]any{
				"type":      "mouseMoved",
				"x":         float64(msg.X),
				"y":         float64(msg.Y),
				"modifiers": keys.CDPModifiers(msg.Mods),
				"buttons":   t.heldButtons,
			})
		}
		return true

	case "mouse_button":
		b.handleMouseButton(msg)
		return true

	case "wheel":
		if t, cdp := b.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Input.dispatchMouseEvent", map[string]any{
				"type":      "mouseWheel",
				"x":         float64(msg.X),
				"y":         float64(msg.Y),
				"deltaX":    float64(-msg.DX),
				"deltaY":    float64(-msg.DY),
				"modifiers": keys.CDPModifiers(msg.Mods),
			})
		}
		return true

	case "key", "key_char":
		b.handleKey(msg)
		return true

	case "ime":
		if t, cdp := b.lookup(msg.TabID); t != nil && cdp != nil {
			if msg.Commit != "" {
				_ = cdp.Send(t.sessionID, "Input.insertText", map[string]any{"text": msg.Commit})
			} else if msg.Preedit != "" {
				_ = cdp.Send(t.sessionID, "Input.imeSetComposition", map[string]any{
					"text":           msg.Preedit,
					"selectionStart": len([]rune(msg.Preedit)),
					"selectionEnd":   len([]rune(msg.Preedit)),
				})
			}
		}
		return true

	case "edit_cmd":
		b.handleEditCmd(msg.TabID, msg.Cmd)
		return true

	case "find":
		go b.handleFind(msg)
		return true

	case "stop_find":
		if t, cdp := b.lookup(msg.TabID); t != nil && cdp != nil {
			if msg.ClearSelection {
				_ = cdp.Send(t.sessionID, "Runtime.evaluate", map[string]any{
					"expression": "try{window.getSelection&&window.getSelection().removeAllRanges()}catch(e){}",
				})
			}
			b.hub.SendControl(wire.EngineMsg{Type: "find_result", TabID: msg.TabID, Count: 0, ActiveMatch: 0, FinalUpdate: true})
		}
		return true

	case "answer_dialog":
		if t, cdp := b.lookup(msg.TabID); t != nil && cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.handleJavaScriptDialog", map[string]any{
				"accept":     msg.Accept,
				"promptText": msg.Text,
			})
			b.hub.SendControl(wire.EngineMsg{Type: "dialog_closed", TabID: msg.TabID, ID: msg.ID})
		}
		return true

	case "answer_permission":
		return true

	case "cdp_call":
		go b.handleCDPCall(msg)
		return true

	case "frame_read":
		if t, _ := b.lookup(msg.TabID); t != nil {
			t.ring.MarkRead(msg.Pool, msg.FrameID)
		}
		return true

	case "shutdown":
		b.Close()
		return false
	}
	return true
}

func (b *CDPBackend) lookup(tabID uint64) (*cdpTab, *cdpClient) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.tabs[tabID], b.cdp
}

func (b *CDPBackend) openTab(msg wire.HostMsg) {
	if !policy.IsNavigationAllowed(msg.URL) {
		b.hub.SendControl(wire.EngineMsg{Type: "refused", TabID: msg.TabID, Reason: "blocked_scheme"})
		return
	}
	w, h, sc := msg.WidthPt, msg.HeightPt, msg.Scale
	if w < 1 {
		w = 1280
	}
	if h < 1 {
		h = 800
	}
	if sc < 1 {
		sc = 1
	}
	zoom := msg.Factor
	if zoom <= 0 {
		zoom = 1
	}

	b.mu.Lock()
	if _, exists := b.tabs[msg.TabID]; exists {
		b.mu.Unlock()
		return
	}
	alreadyBooted := b.cdp != nil
	priv := msg.Context != nil && msg.Context.Kind == "private"
	privCtxID := b.privateCtxID
	dark := b.dark
	b.mu.Unlock()

	// Acknowledge tab_open immediately while cold-starting Chromium so the host
	// watchdog never reports a false hang during initial browser boot.
	if !alreadyBooted {
		ctxKindEarly := wire.DefaultContext()
		if msg.Context != nil {
			ctxKindEarly = *msg.Context
		}
		b.hub.SendControl(wire.EngineMsg{
			Type: "tab_update",
			Tab: &wire.TabSnapshot{
				TabID:       msg.TabID,
				URL:         msg.URL,
				Loading:     true,
				Zoom:        zoom,
				Cursor:      wire.CursorDefault,
				Context:     ctxKindEarly,
				AgentDriven: msg.AgentDriven,
			},
		})
	}

	cdp, err := b.ensureChromium()
	if err != nil {
		b.hub.SendControl(wire.EngineMsg{
			Type: "tab_update",
			Tab: &wire.TabSnapshot{
				TabID:     msg.TabID,
				URL:       msg.URL,
				LoadError: err.Error(),
			},
		})
		return
	}
	b.mu.Lock()
	if _, exists := b.tabs[msg.TabID]; exists {
		b.mu.Unlock()
		return
	}
	privCtxID = b.privateCtxID
	dark = b.dark
	b.mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	var ctxID string
	if priv {
		if privCtxID == "" {
			if raw, err := cdp.Call(ctx, "", "Target.createBrowserContext", map[string]any{"disposeOnDetach": true}); err == nil {
				var out struct {
					BrowserContextID string `json:"browserContextId"`
				}
				if json.Unmarshal(raw, &out) == nil && out.BrowserContextID != "" {
					b.mu.Lock()
					if b.privateCtxID == "" {
						b.privateCtxID = out.BrowserContextID
					}
					privCtxID = b.privateCtxID
					b.mu.Unlock()
				}
			}
		}
		ctxID = privCtxID
		if ctxID == "" {
			b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &wire.TabSnapshot{
				TabID: msg.TabID, URL: msg.URL, Context: wire.ContextKind{Kind: "private"},
				LoadError: "Could not create a private browser session",
			}})
			return
		}
	}

	createParams := map[string]any{
		"url": "about:blank",
	}
	if ctxID != "" {
		createParams["browserContextId"] = ctxID
	}
	rawTarget, err := cdp.Call(ctx, "", "Target.createTarget", createParams)
	if err != nil {
		b.hub.SendControl(wire.EngineMsg{
			Type: "tab_update",
			Tab:  &wire.TabSnapshot{TabID: msg.TabID, URL: msg.URL, LoadError: err.Error()},
		})
		return
	}
	var targetResp struct {
		TargetID string `json:"targetId"`
	}
	if err := json.Unmarshal(rawTarget, &targetResp); err != nil || targetResp.TargetID == "" {
		return
	}

	rawAttach, err := cdp.Call(ctx, "", "Target.attachToTarget", map[string]any{
		"targetId": targetResp.TargetID,
		"flatten":  true,
	})
	if err != nil {
		return
	}
	var attachResp struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(rawAttach, &attachResp); err != nil || attachResp.SessionID == "" {
		return
	}

	ctxKind := wire.DefaultContext()
	if msg.Context != nil {
		ctxKind = *msg.Context
	}
	tab := &cdpTab{
		tabID:     msg.TabID,
		targetID:  targetResp.TargetID,
		sessionID: attachResp.SessionID,
		widthPt:   w,
		heightPt:  h,
		scale:     sc,
		snap: wire.TabSnapshot{
			TabID:       msg.TabID,
			URL:         msg.URL,
			Loading:     true,
			Zoom:        zoom,
			Cursor:      wire.CursorDefault,
			Context:     ctxKind,
			AgentDriven: msg.AgentDriven,
		},
		ring:    shm.NewTabRing(msg.TabID, filepath.Join(b.profileDir, "shm")),
		frameCh: make(chan rawScreencastFrame, 1),
		stopCh:  make(chan struct{}),
	}

	b.mu.Lock()
	if pr, ok := b.pendingResize[msg.TabID]; ok {
		delete(b.pendingResize, msg.TabID)
		tab.widthPt = pr.widthPt
		tab.heightPt = pr.heightPt
		tab.scale = pr.scale
	}
	isAwake := msg.Focused || b.visibleTabs[msg.TabID] || b.unthrottledTabs[msg.TabID]
	tab.awake.Store(isAwake)
	if msg.Focused {
		b.focusedTab = msg.TabID
	}
	b.tabs[msg.TabID] = tab
	b.bySession[tab.sessionID] = tab
	b.mu.Unlock()

	// Decode independent JPEGs concurrently. The single-slot input still drops
	// stale work, and paintFrame publishes completions in capture order.
	for range min(3, max(1, runtime.GOMAXPROCS(0)-1)) {
		go b.decodeLoop(tab)
	}

	// Pipeline auxiliary CDP domains asynchronously and only block on Page.enable
	// before applying viewport metrics, shaving ~5 round-trips off every tab open.
	_ = cdp.Send(tab.sessionID, "Runtime.enable", nil)
	_ = cdp.Send(tab.sessionID, "Log.enable", nil)
	_ = cdp.Send(tab.sessionID, "Network.enable", nil)
	_ = cdp.Send(tab.sessionID, "DOM.enable", nil)
	_ = cdp.Send(tab.sessionID, "Accessibility.enable", nil)
	if msg.KeepAlive {
		// Keep animations running when this target loses focus or screencasting stops.
		_ = cdp.Send(tab.sessionID, "Emulation.setFocusEmulationEnabled", map[string]any{"enabled": true})
	}
	_, _ = cdp.Call(ctx, tab.sessionID, "Page.enable", nil)

	tab.resizeMu.Lock()
	b.mu.Lock()
	curW, curH, curSc := tab.widthPt, tab.heightPt, tab.scale
	tab.lastApplyAt = time.Now()
	b.applyLanguageLocked(tab.sessionID)
	b.mu.Unlock()
	wInt := max(int(math.Round(float64(curW))), 1)
	hInt := max(int(math.Round(float64(curH))), 1)
	_, _ = cdp.Call(ctx, tab.sessionID, "Emulation.setDeviceMetricsOverride", map[string]any{
		"width":             wInt,
		"height":            hInt,
		"screenWidth":       wInt,
		"screenHeight":      hInt,
		"deviceScaleFactor": float64(curSc),
		"mobile":            false,
	})
	if dark != nil {
		b.applyColorScheme(cdp, tab.sessionID, *dark)
	}
	if isAwake {
		b.startScreencast(tab, cdp)
	}
	tab.resizeMu.Unlock()

	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &tab.snap})

	if msg.URL != "" && !strings.EqualFold(msg.URL, "about:blank") {
		_, _ = cdp.Call(ctx, tab.sessionID, "Page.navigate", map[string]any{"url": msg.URL})
		go func() {
			time.Sleep(150 * time.Millisecond)
			b.refreshTabMetadata(tab, cdp)
		}()
	} else {
		b.mu.Lock()
		tab.snap.Loading = false
		snapCopy := tab.snap
		b.mu.Unlock()
		b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapCopy})
	}
}

func (b *CDPBackend) decodeLoop(t *cdpTab) {
	var raw []byte
	for {
		select {
		case <-t.stopCh:
			return
		case fr := <-t.frameCh:
			if !t.awake.Load() {
				continue
			}
			var err error
			raw, err = base64.StdEncoding.AppendDecode(raw[:0], []byte(fr.dataBase64))
			if err != nil {
				continue
			}
			var img image.Image
			var rgba *image.RGBA
			if decodeNativeScreencastJPEG != nil {
				rgba = screencastRGBABuffers.Get().(*image.RGBA)
				if decodeNativeScreencastJPEG(raw, rgba) {
					img = rgba
				} else {
					screencastRGBABuffers.Put(rgba)
					rgba = nil
				}
			}
			if img == nil {
				img, _, err = image.Decode(bytes.NewReader(raw))
				if err != nil {
					continue
				}
			}
			var frameScale float32
			if fr.deviceWidth > 0 && img.Bounds().Dx() > 0 {
				frameScale = float32(float64(img.Bounds().Dx()) / fr.deviceWidth)
			} else {
				b.mu.Lock()
				frameScale = t.scale
				b.mu.Unlock()
			}
			t.paintFrame(fr.id, frameScale, img, b.hub)
			if rgba != nil {
				screencastRGBABuffers.Put(rgba)
			}
		}
	}
}

func (b *CDPBackend) startScreencast(t *cdpTab, cdp *cdpClient) {
	if cdp == nil || t == nil {
		return
	}
	b.mu.Lock()
	maxW := int(math.Round(float64(t.widthPt * t.scale)))
	maxH := int(math.Round(float64(t.heightPt * t.scale)))
	t.screencastOn = true
	b.mu.Unlock()
	if maxW < 1 {
		maxW = 1280
	}
	if maxH < 1 {
		maxH = 800
	}
	_ = cdp.Send(t.sessionID, "Page.startScreencast", map[string]any{
		"format":        "jpeg",
		"quality":       88,
		"maxWidth":      maxW,
		"maxHeight":     maxH,
		"everyNthFrame": 1,
	})
}

func (b *CDPBackend) restartScreencast(t *cdpTab) {
	b.mu.Lock()
	cdp := b.cdp
	b.mu.Unlock()
	if cdp == nil || t == nil {
		return
	}
	_ = cdp.Send(t.sessionID, "Page.stopScreencast", nil)
	b.startScreencast(t, cdp)
}

func (b *CDPBackend) closeTab(tabID uint64, notify bool) {
	b.mu.Lock()
	delete(b.visibleTabs, tabID)
	delete(b.unthrottledTabs, tabID)
	delete(b.pendingResize, tabID)
	if b.focusedTab == tabID {
		b.focusedTab = 0
	}
	t := b.tabs[tabID]
	delete(b.tabs, tabID)
	if t != nil {
		delete(b.bySession, t.sessionID)
	}
	cdp := b.cdp
	b.mu.Unlock()

	if t != nil {
		t.closeDecoder()
		t.releaseFrames()
		if cdp != nil {
			_ = cdp.Send(t.sessionID, "Page.stopScreencast", nil)
			_ = cdp.Send("", "Target.closeTarget", map[string]any{"targetId": t.targetID})
		}
	}
	if notify {
		b.hub.SendControl(wire.EngineMsg{Type: "tab_closed", TabID: tabID})
	}
}

func (b *CDPBackend) reconcileResidency() {
	b.mu.Lock()
	cdp := b.cdp
	type action struct {
		tab   *cdpTab
		awake bool
		unfrz bool
	}
	var actions []action
	for id, t := range b.tabs {
		wantAwake := b.visibleTabs[id] || b.unthrottledTabs[id]
		prev := t.awake.Swap(wantAwake)
		if wantAwake != prev {
			unfrz := false
			if wantAwake && t.frozen {
				t.frozen = false
				unfrz = true
			}
			actions = append(actions, action{tab: t, awake: wantAwake, unfrz: unfrz})
		}
	}
	b.mu.Unlock()

	for _, a := range actions {
		if a.awake {
			if a.unfrz && cdp != nil {
				_ = cdp.Send(a.tab.sessionID, "Page.setWebLifecycleState", map[string]any{"state": "active"})
			}
			b.startScreencast(a.tab, cdp)
		} else {
			if cdp != nil {
				_ = cdp.Send(a.tab.sessionID, "Page.stopScreencast", nil)
			}
			a.tab.releaseFrames()
		}
	}
}

func (b *CDPBackend) setTabFrozen(tabID uint64, frozen bool) {
	b.mu.Lock()
	t := b.tabs[tabID]
	cdp := b.cdp
	if t == nil || t.frozen == frozen {
		b.mu.Unlock()
		return
	}
	t.frozen = frozen
	b.mu.Unlock()

	if cdp != nil {
		state := "active"
		if frozen {
			state = "frozen"
		}
		_ = cdp.Send(t.sessionID, "Page.setWebLifecycleState", map[string]any{"state": state})
	}
}

func (b *CDPBackend) resizeTab(tabID uint64, wPt, hPt, scale float32) {
	if wPt < 1 || hPt < 1 {
		return
	}
	if scale < 1 {
		scale = 1
	}
	now := time.Now()
	b.mu.Lock()
	t := b.tabs[tabID]
	cdp := b.cdp
	if t == nil {
		// Tab creation is asynchronous (`go openTab`); remember latest viewport so
		// openTab applies it immediately instead of staying stuck at default 960x640/1120x740.
		b.pendingResize[tabID] = pendingViewport{widthPt: wPt, heightPt: hPt, scale: scale}
		b.mu.Unlock()
		return
	}
	changed := math.Abs(float64(t.widthPt-wPt)) > 0.5 ||
		math.Abs(float64(t.heightPt-hPt)) > 0.5 ||
		math.Abs(float64(t.scale-scale)) > 0.01
	shouldApply := changed || (t.awake.Load() && now.Sub(t.lastApplyAt) >= 200*time.Millisecond)
	if changed {
		t.widthPt = wPt
		t.heightPt = hPt
		t.scale = scale
	}
	if shouldApply {
		t.lastApplyAt = now
	}
	b.mu.Unlock()

	if shouldApply && cdp != nil {
		seq := t.resizeSeq.Add(1)
		go b.applyTabResize(t, cdp, seq)
	}
}

// applyTabResize serializes viewport updates per tab and awaits Emulation.setDeviceMetricsOverride
// before restarting Page.startScreencast so Chrome never snaps a stale pre-resize frame.
func (b *CDPBackend) applyTabResize(t *cdpTab, cdp *cdpClient, seq uint64) {
	t.resizeMu.Lock()
	defer t.resizeMu.Unlock()
	// Coalesce bursty resize drags: if a newer resize superseded us, let it win.
	if t.resizeSeq.Load() != seq {
		return
	}
	b.mu.Lock()
	wPt, hPt, scale := t.widthPt, t.heightPt, t.scale
	awake := t.awake.Load()
	b.mu.Unlock()

	wInt := max(int(math.Round(float64(wPt))), 1)
	hInt := max(int(math.Round(float64(hPt))), 1)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	_, _ = cdp.Call(ctx, t.sessionID, "Emulation.setDeviceMetricsOverride", map[string]any{
		"width":             wInt,
		"height":            hInt,
		"screenWidth":       wInt,
		"screenHeight":      hInt,
		"deviceScaleFactor": float64(scale),
		"mobile":            false,
	})
	if t.resizeSeq.Load() != seq {
		return
	}
	if awake {
		b.restartScreencast(t)
	}
}

func (b *CDPBackend) setZoom(tabID uint64, factor float64) {
	if factor <= 0 {
		factor = 1.0
	}
	b.mu.Lock()
	t := b.tabs[tabID]
	cdp := b.cdp
	if t == nil {
		b.mu.Unlock()
		return
	}
	t.snap.Zoom = factor
	snapCopy := t.snap
	b.mu.Unlock()

	applyCDPZoom(cdp, t.sessionID, factor)
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapCopy})
}

func applyCDPZoom(cdp *cdpClient, sessionID string, factor float64) {
	if cdp != nil {
		_ = cdp.Send(sessionID, "Runtime.evaluate", pageCSSZoom(factor))
	}
}

func (b *CDPBackend) setLanguage(language string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if language == "" || language == b.language {
		return
	}
	b.language = language
	for _, tab := range b.tabs {
		b.applyLanguageLocked(tab.sessionID)
	}
}

func (b *CDPBackend) applyLanguageLocked(sessionID string) {
	if b.cdp == nil || b.userAgentParams == nil {
		return
	}
	params := maps.Clone(b.userAgentParams)
	if b.language != "" {
		params["acceptLanguage"] = acceptLanguages(b.language)
	}
	_ = b.cdp.Send(sessionID, "Emulation.setUserAgentOverride", params)
	if b.language != "" {
		_ = b.cdp.Send(sessionID, "Emulation.setLocaleOverride", localeOverride(b.language))
	}
}

func (b *CDPBackend) setColorScheme(dark bool) {
	b.mu.Lock()
	b.dark = &dark
	cdp := b.cdp
	sessions := make([]string, 0, len(b.tabs))
	for _, t := range b.tabs {
		sessions = append(sessions, t.sessionID)
	}
	b.mu.Unlock()
	if cdp != nil {
		for _, sid := range sessions {
			b.applyColorScheme(cdp, sid, dark)
		}
	}
}

func (b *CDPBackend) applyColorScheme(cdp *cdpClient, sessionID string, dark bool) {
	val := "light"
	if dark {
		val = "dark"
	}
	_ = cdp.Send(sessionID, "Emulation.setEmulatedMedia", map[string]any{
		"features": []map[string]any{{"name": "prefers-color-scheme", "value": val}},
	})
}

func (b *CDPBackend) navigateHistoryDelta(tabID uint64, delta int) {
	b.setTabFrozen(tabID, false)
	t, cdp := b.lookup(tabID)
	if t == nil || cdp == nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		raw, err := cdp.Call(ctx, t.sessionID, "Page.getNavigationHistory", nil)
		if err != nil {
			return
		}
		var hist struct {
			CurrentIndex int `json:"currentIndex"`
			Entries      []struct {
				ID int `json:"id"`
			} `json:"entries"`
		}
		if json.Unmarshal(raw, &hist) != nil {
			return
		}
		next := hist.CurrentIndex + delta
		if next < 0 || next >= len(hist.Entries) {
			return
		}
		_ = cdp.Send(t.sessionID, "Page.navigateToHistoryEntry", map[string]any{"entryId": hist.Entries[next].ID})
	}()
}

func (b *CDPBackend) handleMouseButton(msg wire.HostMsg) {
	b.mu.Lock()
	t := b.tabs[msg.TabID]
	cdp := b.cdp
	if t == nil || cdp == nil {
		b.mu.Unlock()
		return
	}
	btn := "left"
	mask := 1
	switch msg.Button {
	case wire.PointerSecondary:
		btn = "right"
		mask = 2
	case wire.PointerMiddle:
		btn = "middle"
		mask = 4
	}
	evType := "mousePressed"
	if msg.Up {
		evType = "mouseReleased"
		t.heldButtons &^= mask
	} else {
		t.heldButtons |= mask
		b.focusedTab = msg.TabID
	}
	buttons := t.heldButtons
	sid := t.sessionID
	b.mu.Unlock()

	clicks := msg.Clicks
	if clicks == 0 {
		clicks = 1
	}
	_ = cdp.Send(sid, "Input.dispatchMouseEvent", map[string]any{
		"type":       evType,
		"x":          float64(msg.X),
		"y":          float64(msg.Y),
		"button":     btn,
		"buttons":    buttons,
		"clickCount": int(clicks),
		"modifiers":  keys.CDPModifiers(msg.Mods),
	})
}

func (b *CDPBackend) handleKey(msg wire.HostMsg) {
	t, cdp := b.lookup(msg.TabID)
	if t == nil || cdp == nil {
		return
	}
	mods := keys.CDPModifiers(msg.Mods)
	if msg.Text != "" {
		for _, ch := range msg.Text {
			key := ch
			if msg.Raw && msg.Mods&wire.ModShift != 0 {
				key = keys.ShiftASCII(ch)
			}
			payload := map[string]any{
				"type":                  "keyUp",
				"key":                   string(key),
				"code":                  keys.AsciiCode(keys.PhysicalChar(msg, ch)),
				"windowsVirtualKeyCode": keys.AsciiVK(ch),
				"modifiers":             mods,
				"autoRepeat":            msg.Repeat,
			}
			switch {
			case msg.Type == "key_char":
				payload["type"] = "char"
				payload["text"] = string(ch)
			case msg.Down && msg.Raw:
				payload["type"] = "rawKeyDown"
			case msg.Down:
				payload["type"] = "keyDown"
				payload["text"] = string(ch)
				payload["unmodifiedText"] = string(ch)
			}
			_ = cdp.Send(t.sessionID, "Input.dispatchKeyEvent", payload)
		}
		return
	}
	if spec, ok := keys.LookupNamed(msg.Named); ok {
		evType := "keyUp"
		if msg.Down {
			evType = "rawKeyDown"
		}
		payload := map[string]any{
			"type":                  evType,
			"key":                   spec.Key,
			"code":                  spec.Code,
			"windowsVirtualKeyCode": int(spec.VK),
			"modifiers":             mods,
			"autoRepeat":            msg.Repeat,
		}
		if msg.Down && spec.Char != 0 {
			payload["type"] = "keyDown"
			payload["text"] = string(rune(spec.Char))
		}
		_ = cdp.Send(t.sessionID, "Input.dispatchKeyEvent", payload)
	}
}

func (b *CDPBackend) handleEditCmd(tabID uint64, cmd string) {
	t, cdp := b.lookup(tabID)
	if t == nil || cdp == nil {
		return
	}
	var jsCmd string
	switch cmd {
	case "copy", "cut", "paste", "selectAll", "undo", "redo":
		jsCmd = cmd
	default:
		return
	}
	_ = cdp.Send(t.sessionID, "Runtime.evaluate", map[string]any{
		"expression": fmt.Sprintf("document.execCommand(%q)", jsCmd),
	})
}

func (b *CDPBackend) handleFind(msg wire.HostMsg) {
	t, cdp := b.lookup(msg.TabID)
	if t == nil || cdp == nil {
		return
	}
	qJSON, _ := json.Marshal(msg.Query)
	expr := fmt.Sprintf(`(function(q,cs,back){
		if(!q){return {count:0,active:0};}
		var ok = window.find(q, cs, back, true, false, false, false);
		var txt = document.body ? document.body.innerText : "";
		var re = new RegExp(q.replace(/[.*+?^${}()|[\]\\]/g,'\\$&'), cs ? 'g' : 'gi');
		var m = txt.match(re);
		var count = m ? m.length : 0;
		return {count: count, active: ok && count > 0 ? 1 : 0};
	})(%s,%v,%v)`, string(qJSON), msg.MatchCase, !msg.Forward)

	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	raw, err := cdp.Call(ctx, t.sessionID, "Runtime.evaluate", map[string]any{
		"expression":    expr,
		"returnByValue": true,
	})
	if err != nil {
		return
	}
	var res struct {
		Result struct {
			Value struct {
				Count  uint32 `json:"count"`
				Active uint32 `json:"active"`
			} `json:"value"`
		} `json:"result"`
	}
	_ = json.Unmarshal(raw, &res)
	b.hub.SendControl(wire.EngineMsg{
		Type:        "find_result",
		TabID:       msg.TabID,
		Count:       res.Result.Value.Count,
		ActiveMatch: res.Result.Value.Active,
		FinalUpdate: true,
	})
}

func (b *CDPBackend) handleCDPCall(msg wire.HostMsg) {
	b.setTabFrozen(msg.TabID, false)
	t, cdp := b.lookup(msg.TabID)
	if t == nil || cdp == nil {
		b.hub.SendControl(wire.EngineMsg{
			Type:      "cdp_response",
			TabID:     msg.TabID,
			RequestID: msg.RequestID,
			OK:        false,
			Result:    json.RawMessage(`{"message":"tab not open in engine"}`),
		})
		return
	}
	sid := t.sessionID
	if msg.SessionID != "" {
		sid = msg.SessionID
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	res, err := cdp.Call(ctx, sid, msg.Method, msg.Params)
	if err != nil {
		errBytes, _ := json.Marshal(map[string]any{"message": err.Error()})
		b.hub.SendControl(wire.EngineMsg{
			Type:      "cdp_response",
			TabID:     msg.TabID,
			RequestID: msg.RequestID,
			OK:        false,
			Result:    errBytes,
		})
		return
	}
	const maxResp = 16 * 1024 * 1024
	if len(res) > maxResp {
		b.hub.SendControl(wire.EngineMsg{
			Type:      "cdp_response",
			TabID:     msg.TabID,
			RequestID: msg.RequestID,
			OK:        false,
			Result:    json.RawMessage(`{"message":"CDP response exceeded 16 MiB cap"}`),
		})
		return
	}
	b.hub.SendControl(wire.EngineMsg{
		Type:      "cdp_response",
		TabID:     msg.TabID,
		RequestID: msg.RequestID,
		OK:        true,
		Result:    res,
	})
}

func (b *CDPBackend) onCDPEvent(sessionID, method string, params json.RawMessage) {
	b.mu.Lock()
	t := b.bySession[sessionID]
	cdp := b.cdp
	b.mu.Unlock()
	if t == nil {
		return
	}

	switch method {
	case "Page.screencastFrame":
		var fr struct {
			Data      string `json:"data"`
			SessionID int64  `json:"sessionId"`
			Metadata  struct {
				DeviceWidth float64 `json:"deviceWidth"`
			} `json:"metadata"`
		}
		if json.Unmarshal(params, &fr) == nil {
			// Ack every frame, including frames the latest-wins decoder queue drops.
			// Otherwise Chromium can exhaust its in-flight screencast quota.
			if cdp != nil {
				_ = cdp.Send(sessionID, "Page.screencastFrameAck", map[string]any{"sessionId": fr.SessionID})
			}
			id := t.frameSeq.Add(1)
			if fr.Data == "" || !t.awake.Load() {
				return
			}
			// Latest-wins: drop stale queued frame if decoder is busy.
			select {
			case <-t.frameCh:
			default:
			}
			select {
			case t.frameCh <- rawScreencastFrame{id: id, dataBase64: fr.Data, deviceWidth: fr.Metadata.DeviceWidth}:
			default:
			}
		}

	case "Page.frameStartedLoading":
		b.mu.Lock()
		t.snap.Loading = true
		snapCopy := t.snap
		b.mu.Unlock()
		b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapCopy})

	case "Page.domContentEventFired":
		b.mu.Lock()
		if t.snap.Zoom != 1 {
			applyCDPZoom(cdp, sessionID, t.snap.Zoom)
		}
		b.mu.Unlock()

	case "Page.frameStoppedLoading", "Page.loadEventFired":
		b.mu.Lock()
		t.snap.Loading = false
		snapCopy := t.snap
		b.mu.Unlock()
		b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapCopy})
		go b.refreshTabMetadata(t, cdp)

	case "Page.frameNavigated":
		var ev struct {
			Frame struct {
				ParentID string `json:"parentId"`
				URL      string `json:"url"`
			} `json:"frame"`
		}
		if json.Unmarshal(params, &ev) == nil && ev.Frame.ParentID == "" && ev.Frame.URL != "" {
			b.mu.Lock()
			t.snap.URL = ev.Frame.URL
			t.snap.Document++
			t.snap.LoadError = ""
			snapCopy := t.snap
			b.mu.Unlock()
			b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapCopy})
			go b.refreshTabMetadata(t, cdp)
		}

	case "Page.navigatedWithinDocument":
		var ev struct {
			URL string `json:"url"`
		}
		if json.Unmarshal(params, &ev) == nil && ev.URL != "" {
			b.mu.Lock()
			t.snap.URL = ev.URL
			snapCopy := t.snap
			b.mu.Unlock()
			b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapCopy})
			go b.refreshTabMetadata(t, cdp)
		}

	case "Page.javascriptDialogOpening":
		var ev struct {
			URL           string `json:"url"`
			Message       string `json:"message"`
			Type          string `json:"type"`
			DefaultPrompt string `json:"defaultPrompt"`
		}
		if json.Unmarshal(params, &ev) == nil {
			kind := ev.Type
			if kind == "beforeunload" {
				kind = "leave"
			}
			id := t.dialogSeq.Add(1)
			b.hub.SendControl(wire.EngineMsg{
				Type:  "dialog_opened",
				TabID: t.tabID,
				Dialog: &wire.PageDialog{
					ID:          id,
					Kind:        kind,
					Origin:      ev.URL,
					Message:     ev.Message,
					DefaultText: ev.DefaultPrompt,
				},
			})
		}

	case "Runtime.consoleAPICalled", "Runtime.exceptionThrown", "Log.entryAdded", "Network.loadingFailed":
		b.hub.SendControl(wire.EngineMsg{
			Type:   "cdp_event",
			TabID:  t.tabID,
			Method: method,
			Params: params,
		})
	}
}

func (b *CDPBackend) refreshTabMetadata(t *cdpTab, cdp *cdpClient) {
	if t == nil || cdp == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	var title string
	if raw, err := cdp.Call(ctx, t.sessionID, "Runtime.evaluate", map[string]any{
		"expression":    "document.title || ''",
		"returnByValue": true,
	}); err == nil {
		var r struct {
			Result struct {
				Value string `json:"value"`
			} `json:"result"`
		}
		if json.Unmarshal(raw, &r) == nil {
			title = r.Result.Value
		}
	}

	var canBack, canFwd bool
	if raw, err := cdp.Call(ctx, t.sessionID, "Page.getNavigationHistory", nil); err == nil {
		var h struct {
			CurrentIndex int `json:"currentIndex"`
			Entries      []struct {
				ID int `json:"id"`
			} `json:"entries"`
		}
		if json.Unmarshal(raw, &h) == nil {
			canBack = h.CurrentIndex > 0
			canFwd = h.CurrentIndex >= 0 && h.CurrentIndex+1 < len(h.Entries)
		}
	}

	b.mu.Lock()
	changed := false
	if title != "" && t.snap.Title != title {
		t.snap.Title = title
		changed = true
	}
	if t.snap.CanGoBack != canBack || t.snap.CanGoForward != canFwd {
		t.snap.CanGoBack = canBack
		t.snap.CanGoForward = canFwd
		changed = true
	}
	snapCopy := t.snap
	b.mu.Unlock()
	if changed {
		b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snapCopy})
	}
}
