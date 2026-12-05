package engine

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf16"
	"unsafe"

	"kephal-browser-engine/internal/cef"
	"kephal-browser-engine/internal/keys"
	"kephal-browser-engine/internal/output"
	"kephal-browser-engine/internal/platform"
	"kephal-browser-engine/internal/policy"
	"kephal-browser-engine/internal/shm"
	"kephal-browser-engine/internal/wire"
)

type cefTab struct {
	backend *CEFBackend
	tabID   uint64

	pinned     *cef.PinnedTab
	browserPtr uintptr // *cef.Browser
	hostPtr    uintptr // *cef.BrowserHost
	cdpRegPtr  uintptr // *cef.Registration

	widthPt            float32
	heightPt           float32
	scale              float32
	lastPaintW         uint32
	lastPaintH         uint32
	lastPaintScale     float32
	awake              atomic.Bool // Frame delivery is active.
	keepAlive          bool        // Chromium stays visible to the page in the background.
	popup              *cefPopup
	frozen             bool
	heldButtons        uint32
	frameSeq           atomic.Uint64
	snap               wire.TabSnapshot
	ring               *shm.TabRing
	textures           textureRing
	readbackBy         uint64
	restartCPU         bool
	accelerated        bool
	hasPainted         bool
	firstPaintDeadline time.Time

	dialogMu        sync.Mutex
	nextDialogID    uint64
	pendingDialogID uint64
	pendingDialogCB uintptr // *cef.JSDialogCallback
	permission      cefPermission
	downloads       map[uint32]*cefDownload
	contextMenu     wire.PageContextMenu
	filePicker      cefFilePicker

	cdpPending map[int]uint64
}

// CEFBackend is a 100% pure-Go (CGO_ENABLED=0) off-screen Chromium backend calling
// Spotify's official CEF 158 C-API (`libcef.dll` / `libcef.so` / CEF Framework)
// directly via purego — zero CGO, zero Rust, zero C compiler, zero headless flags.
type CEFBackend struct {
	profileDir string
	hub        *output.Hub
	wakePump   func(int64)

	lib        *cef.Lib
	privateCtx uintptr
	language   string

	mu              sync.Mutex
	tabs            map[uint64]*cefTab
	downloadTabs    map[uint64]*cefTab
	closing         map[uint64]*cefTab
	visibleTabs     map[uint64]bool
	unthrottledTabs map[uint64]bool
	focusedTab      uint64
	paneFPS         int32
	dark            *bool
	nextCDPID       atomic.Int32
	initialized     bool
	gpu             acceleratedSource
	gpuFailed       bool
	reopen          map[uint64]wire.HostMsg
	pendingPopups   map[cefPopupKey]*cefTab
	nextPopupID     uint64
}

func clampPaneFPS(fps int32) int32 {
	if fps < 60 {
		return 60
	}
	if fps > 250 {
		return 250
	}
	return fps
}

func NewCEFBackend(profileDir string, hub *output.Hub, wakePump func(int64), language string) *CEFBackend {
	b := &CEFBackend{
		profileDir:      profileDir,
		hub:             hub,
		wakePump:        wakePump,
		language:        language,
		tabs:            make(map[uint64]*cefTab),
		downloadTabs:    make(map[uint64]*cefTab),
		closing:         make(map[uint64]*cefTab),
		visibleTabs:     make(map[uint64]bool),
		unthrottledTabs: make(map[uint64]bool),
		paneFPS:         clampPaneFPS(platform.DisplayRefreshRate()),
		reopen:          make(map[uint64]wire.HostMsg),
		pendingPopups:   make(map[cefPopupKey]*cefTab),
		nextPopupID:     1 << 52,
	}
	b.nextCDPID.Store(100)
	return b
}

func resolveSubprocessPath(cefDir string) string {
	if p := strings.TrimSpace(os.Getenv("KEPHAL_CEF_SUBPROCESS")); p != "" {
		return p
	}
	if runtime.GOOS == "darwin" {
		helperRels := []string{
			"Kephal Browser Engine Helper.app/Contents/MacOS/Kephal Browser Engine Helper",
			"Kephal Browser Engine Helper.app/Contents/MacOS/Kephal Browser Engine Helper",
		}
		var dirs []string
		if exe, err := os.Executable(); err == nil {
			dirs = append(dirs, filepath.Join(filepath.Dir(exe), "..", "Frameworks"))
		}
		if cefDir != "" {
			dirs = append(dirs, cefDir, filepath.Dir(cefDir))
		}
		for _, d := range dirs {
			for _, rel := range helperRels {
				cand := filepath.Clean(filepath.Join(d, filepath.FromSlash(rel)))
				if info, serr := os.Stat(cand); serr == nil && !info.IsDir() {
					return cand
				}
			}
		}
		return ""
	}
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	base := strings.ToLower(filepath.Base(exe))
	isTestBin := strings.HasSuffix(base, ".test") || strings.HasSuffix(base, ".test.exe")
	if !isTestBin {
		// Standalone kephal-browser-engine handles --type=... directly at main() startup.
		return exe
	}
	// When invoked from `go test`, never let CEF respawn *.test.exe recursively:
	// look for a built helper/sidecar binary beside CEF or executable.
	names := []string{"kephal-browser-engine", "kephal-browser-engine-helper"}
	if runtime.GOOS == "windows" {
		names = []string{"kephal-browser-engine.exe", "kephal-browser-engine-helper.exe"}
	}
	for _, dir := range []string{cefDir, filepath.Dir(cefDir), filepath.Dir(exe)} {
		for _, n := range names {
			cand := filepath.Join(dir, n)
			if info, serr := os.Stat(cand); serr == nil && !info.IsDir() {
				return cand
			}
		}
	}
	return ""
}

func (b *CEFBackend) Start() error {
	cefDir := cef.ResolveCEFDir()
	cef.SetPumpHandler(b.wakePump)
	if os.Getenv("KEPHAL_BROWSER_GPU") != "0" && os.Getenv("KEPHAL_CEF_GPU_COMPOSITOR") != "0" {
		b.gpu = newAcceleratedSource()
	}

	var luid string
	if b.gpu != nil {
		luid = b.gpu.adapterLUID()
	}

	subPath := resolveSubprocessPath(cefDir)
	lib, err := cef.Initialize(cef.InitOptions{
		CEFDir:          cefDir,
		ProfileDir:      b.profileDir,
		SubprocessPath:  subPath,
		NoSandbox:       true,
		GPUCompositor:   b.gpu != nil,
		AdapterLUID:     luid,
		Language:        b.language,
		AcceptLanguages: acceptLanguages(b.language),
	})
	if err != nil {
		if b.gpu != nil {
			b.gpu.close()
			b.gpu = nil
		}
		return fmt.Errorf("cef init (%s): %w", cefDir, err)
	}
	b.lib = lib
	b.initialized = true
	return nil
}

func (b *CEFBackend) PumpWork() {
	if b.initialized && b.lib != nil {
		b.lib.DoMessageLoopWork()
		b.recoverTextureTabs()
		for id, tab := range b.downloadTabs {
			if len(tab.downloads) == 0 {
				b.closeTab(id, false)
			}
		}
	}
}

func (b *CEFBackend) IsEmpty() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.tabs) == 0 && len(b.downloadTabs) == 0
}

func (b *CEFBackend) HasAwakeTabs() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, t := range b.tabs {
		if t.awake.Load() || t.keepAlive {
			return true
		}
	}
	return false
}

func (b *CEFBackend) currentPaneFPS() int32 {
	b.mu.Lock()
	fps := b.paneFPS
	b.mu.Unlock()
	return clampPaneFPS(fps)
}

func (b *CEFBackend) WaitsForTexture() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, t := range b.tabs {
		if t.awake.Load() && t.textures.blocked {
			return true
		}
	}
	return false
}

func (b *CEFBackend) PollFrames() {
	var writable func(uintptr) bool
	if b.gpu != nil {
		writable = b.gpu.slotWritable
	}
	b.mu.Lock()
	var wake []*cefTab
	for _, t := range b.tabs {
		if t.awake.Load() && t.textures.blocked && t.textures.hasWritable(writable) {
			t.textures.blocked = false
			wake = append(wake, t)
		}
	}
	b.mu.Unlock()
	for _, t := range wake {
		t.invalidate()
	}
}

func (b *CEFBackend) Close() {
	clear(b.reopen)
	b.mu.Lock()
	ids := make([]uint64, 0, len(b.tabs))
	for id := range b.tabs {
		ids = append(ids, id)
	}
	for id := range b.downloadTabs {
		ids = append(ids, id)
	}
	b.mu.Unlock()
	for _, id := range ids {
		b.closeTab(id, false)
	}

	if b.initialized && b.lib != nil {
		// Pump CEF briefly so all closing browsers receive OnBeforeClose cleanly
		// before cef_shutdown() tears down the UI thread.
		deadline := time.Now().Add(1500 * time.Millisecond)
		for time.Now().Before(deadline) {
			b.lib.DoMessageLoopWork()
			b.mu.Lock()
			rem := len(b.closing)
			b.mu.Unlock()
			if rem == 0 {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		if b.privateCtx != 0 {
			cef.Release(b.privateCtx)
			b.privateCtx = 0
		}
		b.lib.Shutdown()
		if b.gpu != nil {
			b.gpu.close()
			b.gpu = nil
		}
		b.initialized = false
	}

	// Safe to unpin any leftover handlers after cef_shutdown.
	b.mu.Lock()
	for id, t := range b.closing {
		cef.UnregisterTab(id)
		t.pinned.Unpin()
		delete(b.closing, id)
	}
	b.mu.Unlock()
	cef.SetPumpHandler(nil)
}

func (b *CEFBackend) Handle(clientID uint64, msg wire.HostMsg) bool {
	switch msg.Type {
	case "hello":
		role := output.RoleControl
		if msg.Role == "surface" {
			role = output.RoleSurface
		}
		b.hub.SetRole(clientID, role)
		b.hub.SetTextureFormat(clientID, msg.Texture, msg.TexturePort)
		b.hub.SendTo(clientID, wire.EngineMsg{
			Type:          "ready",
			ChromiumMajor: cef.ChromeMajor,
			PID:           uint32(os.Getpid()),
			Revision:      wire.EngineRevision,
			ShmFrames:     true,
			TabLifecycle:  true,
			Hibernation:   true,
			CEF:           true,
		})
		b.mu.Lock()
		snaps := make([]wire.TabSnapshot, 0, len(b.tabs))
		tabs := make([]*cefTab, 0, len(b.tabs))
		for _, t := range b.tabs {
			snaps = append(snaps, t.snap)
			tabs = append(tabs, t)
		}
		b.mu.Unlock()
		if len(snaps) > 0 {
			b.hub.SendTo(clientID, wire.EngineMsg{Type: "tab_list", Tabs: snaps})
			if role == output.RoleSurface {
				for _, t := range tabs {
					t.ring.ForgetReads()
					t.ring.AnnounceTo(clientID, b.hub)
					if t.awake.Load() {
						t.notifyResized(true)
						t.invalidate()
					}
				}
			}
		}
		return true

	case "open_tab":
		b.openTab(msg, true)
	case "close_tab":
		delete(b.reopen, msg.TabID)
		if !b.keepDownloadsAfterClose(msg.TabID) {
			b.closeTab(msg.TabID, true)
		}
		b.releaseUnusedPrivateContext()
	case "focus_tab":
		b.mu.Lock()
		b.focusedTab = msg.TabID
		t := b.tabs[msg.TabID]
		b.mu.Unlock()
		if t != nil {
			t.setFocus(true)
		}
	case "set_visible_tabs":
		b.mu.Lock()
		b.visibleTabs = make(map[uint64]bool, len(msg.TabIDs))
		for _, id := range msg.TabIDs {
			b.visibleTabs[id] = true
		}
		b.mu.Unlock()
		b.reconcileResidency()
	case "set_tab_unthrottled":
		b.mu.Lock()
		if msg.Active {
			b.unthrottledTabs[msg.TabID] = true
		} else {
			delete(b.unthrottledTabs, msg.TabID)
		}
		b.mu.Unlock()
		b.reconcileResidency()
	case "freeze_tab":
		b.setFrozen(msg.TabID, msg.Frozen)
	case "hibernate_tab":
		b.closeTab(msg.TabID, false)
	case "navigate":
		if !policy.IsNavigationAllowed(msg.URL) {
			b.hub.SendControl(wire.EngineMsg{Type: "refused", TabID: msg.TabID, Reason: "blocked_scheme"})
			return true
		}
		b.setFrozen(msg.TabID, false)
		if t := b.tab(msg.TabID); t != nil {
			if msg.AgentDriven {
				t.snap.AgentDriven = true
			}
			t.armFirstPaint(msg.URL)
			t.navigate(msg.URL)
		}
	case "back":
		b.setFrozen(msg.TabID, false)
		if t := b.tab(msg.TabID); t != nil {
			t.goBack()
		}
	case "forward":
		b.setFrozen(msg.TabID, false)
		if t := b.tab(msg.TabID); t != nil {
			t.goForward()
		}
	case "reload":
		b.setFrozen(msg.TabID, false)
		if t := b.tab(msg.TabID); t != nil {
			t.reload(msg.IgnoreCache)
		}
	case "stop":
		if t := b.tab(msg.TabID); t != nil {
			t.stopLoad()
		}
	case "set_zoom":
		if t := b.tab(msg.TabID); t != nil && msg.Factor > 0 {
			b.mu.Lock()
			t.snap.Zoom = msg.Factor
			snap := t.snap
			b.mu.Unlock()
			t.applyZoom(msg.Factor)
			b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
		}
	case "set_color_scheme":
		b.mu.Lock()
		d := msg.Dark
		b.dark = &d
		tabs := make([]*cefTab, 0, len(b.tabs))
		for _, t := range b.tabs {
			tabs = append(tabs, t)
		}
		b.mu.Unlock()
		for _, t := range tabs {
			b.sendColorScheme(t, d)
		}
	case "set_language":
		b.setLanguage(msg.Language)
	case "set_frame_rate":
		fps := clampPaneFPS(int32(msg.FPS))
		b.mu.Lock()
		var tabs []*cefTab
		if b.paneFPS != fps {
			b.paneFPS = fps
			tabs = make([]*cefTab, 0, len(b.tabs))
			for _, t := range b.tabs {
				tabs = append(tabs, t)
			}
		}
		b.mu.Unlock()
		for _, t := range tabs {
			t.setWindowlessFrameRate(fps)
		}
	case "resize":
		if t := b.tab(msg.TabID); t != nil {
			sc := msg.Scale
			if sc < 1 {
				sc = 1
			}
			b.mu.Lock()
			scaleChanged := math.Abs(float64(t.scale-sc)) > 0.01
			changed := math.Abs(float64(t.widthPt-msg.WidthPt)) > 0.5 ||
				math.Abs(float64(t.heightPt-msg.HeightPt)) > 0.5 ||
				scaleChanged
			if changed {
				t.widthPt, t.heightPt, t.scale = msg.WidthPt, msg.HeightPt, sc
			}
			staleFrame := !changed && t.awake.Load() && !t.lastPaintMatchesLocked()
			b.mu.Unlock()
			if changed {
				t.notifyResized(scaleChanged)
			} else if staleFrame {
				// Re-trigger CEF layout + repaint when the GUI retries a resize
				// whose previous frame was dropped or captured before wake.
				t.notifyResized(true)
				t.invalidate()
			}
		}
	case "mouse_move":
		if t := b.tab(msg.TabID); t != nil {
			t.sendMouseMove(int32(math.Round(float64(msg.X))), int32(math.Round(float64(msg.Y))), cefMods(msg.Mods)|t.heldButtons, msg.Leave)
		}
	case "mouse_button":
		if t := b.tab(msg.TabID); t != nil {
			mbt := cef.MBTLeft
			flag := cef.EventFlagLeftMouseButton
			switch msg.Button {
			case wire.PointerSecondary:
				mbt = cef.MBTRight
				flag = cef.EventFlagRightMouseButton
			case wire.PointerMiddle:
				mbt = cef.MBTMiddle
				flag = cef.EventFlagMiddleMouseButton
			}
			if msg.Up {
				t.heldButtons &^= flag
			} else {
				t.heldButtons |= flag
				t.setFocus(true)
			}
			clicks := int32(msg.Clicks)
			if clicks == 0 {
				clicks = 1
			}
			t.sendMouseClick(int32(math.Round(float64(msg.X))), int32(math.Round(float64(msg.Y))), mbt, msg.Up, clicks, cefMods(msg.Mods)|t.heldButtons)
		}
	case "wheel":
		if t := b.tab(msg.TabID); t != nil {
			t.sendWheel(msg.X, msg.Y, msg.DX, msg.DY, msg.Precise, cefMods(msg.Mods)|t.heldButtons)
		}
	case "key", "key_char":
		if t := b.tab(msg.TabID); t != nil {
			b.sendCEFKey(t, msg)
		}
	case "ime":
		if t := b.tab(msg.TabID); t != nil {
			if msg.Commit != "" {
				t.imeCommit(msg.Commit)
			} else {
				t.imePreedit(msg.Preedit, msg.Caret)
			}
		}
	case "edit_cmd":
		if t := b.tab(msg.TabID); t != nil {
			t.editCmd(msg.Cmd)
		}
	case "find":
		if t := b.tab(msg.TabID); t != nil {
			t.find(msg.Query, msg.Forward, msg.MatchCase, msg.FindNext)
		}
	case "stop_find":
		if t := b.tab(msg.TabID); t != nil {
			t.stopFind(msg.ClearSelection)
		}
	case "answer_dialog":
		if t := b.tab(msg.TabID); t != nil {
			if t.answerDialog(msg.ID, msg.Accept, msg.Text) {
				b.hub.SendControl(wire.EngineMsg{Type: "dialog_closed", TabID: msg.TabID, ID: msg.ID})
			}
		}
	case "answer_permission":
		if t := b.tab(msg.TabID); t != nil {
			t.answerPermission(msg.ID, msg.Allow, msg.Dismiss)
		}
	case "download_action":
		t := b.tab(msg.TabID)
		if t == nil {
			t = b.downloadTabs[msg.TabID]
		}
		if t != nil {
			t.downloadAction(uint32(msg.ID), msg.Cmd, msg.Path)
		}
	case "context_menu_action":
		if t := b.tab(msg.TabID); t != nil {
			t.contextMenuAction(msg.ID, msg.Cmd)
		}
	case "answer_file_picker":
		if t := b.tab(msg.TabID); t != nil {
			t.answerFilePicker(msg.ID, msg.Paths)
		}
	case "print", "dev_tools", "exit_fullscreen", "set_muted":
		if t := b.tab(msg.TabID); t != nil {
			t.nativeAction(msg.Type, msg.Active)
		}
	case "cdp_call":
		b.setFrozen(msg.TabID, false)
		t := b.tab(msg.TabID)
		if t == nil {
			b.hub.SendControl(wire.EngineMsg{
				Type:      "cdp_response",
				TabID:     msg.TabID,
				RequestID: msg.RequestID,
				OK:        false,
				Result:    json.RawMessage(`{"message":"tab not open in engine"}`),
			})
			return true
		}
		if msg.Method == "Kephal.sitePermissions" {
			t.sitePermissions(msg)
			return true
		}
		cdpID := int(b.nextCDPID.Add(1))
		b.mu.Lock()
		t.cdpPending[cdpID] = msg.RequestID
		b.mu.Unlock()
		payload := map[string]any{"id": cdpID, "method": msg.Method}
		if len(msg.Params) > 0 {
			payload["params"] = msg.Params
		}
		if msg.SessionID != "" {
			payload["sessionId"] = msg.SessionID
		}
		raw, _ := json.Marshal(payload)
		t.sendCDP(raw)
	case "frame_read":
		if t := b.tab(msg.TabID); t != nil {
			t.ring.MarkRead(msg.Pool, msg.FrameID)
		}
	case "texture_read":
		if t := b.tab(msg.TabID); t != nil {
			needsPaint := t.textures.read(clientID, msg.Pool, msg.FrameID)
			if !t.IsAwake() {
				t.textures.releaseIdle()
			} else if needsPaint {
				t.invalidate()
			}
		}
	case "texture_fallback":
		if t := b.tab(msg.TabID); t != nil && b.hub.TextureSurface(textureFormat).ID == clientID {
			t.readbackBy = clientID
			if t.IsAwake() {
				t.invalidate()
			}
		}
	case "shutdown":
		b.Close()
		return false
	}
	return true
}

func (b *CEFBackend) tab(id uint64) *cefTab {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.tabs[id]
}

func (b *CEFBackend) openTab(msg wire.HostMsg, allowTexture bool) {
	if !policy.IsNavigationAllowed(msg.URL) {
		b.hub.SendControl(wire.EngineMsg{Type: "refused", TabID: msg.TabID, Reason: "blocked_scheme"})
		return
	}
	b.mu.Lock()
	if b.tabs[msg.TabID] != nil || b.closing[msg.TabID] != nil {
		b.mu.Unlock()
		return
	}
	isAwake := msg.Focused || b.visibleTabs[msg.TabID] || b.unthrottledTabs[msg.TabID]
	dark := b.dark
	b.mu.Unlock()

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
	ctxKind := wire.DefaultContext()
	if msg.Context != nil {
		ctxKind = *msg.Context
	}
	isPrivate := ctxKind.Kind == "private" || msg.Isolated
	var reqCtx uintptr
	if isPrivate {
		ctxKind.Kind = "private"
		if b.privateCtx == 0 {
			b.privateCtx = b.lib.CreatePrivateRequestContext()
		}
		if b.privateCtx == 0 {
			b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &wire.TabSnapshot{
				TabID: msg.TabID, URL: msg.URL, Context: ctxKind, LoadError: "Could not create a private browser session",
			}})
			return
		}
		reqCtx = b.privateCtx
	}
	zoom := msg.Factor
	if zoom <= 0 {
		zoom = 1
	}

	isBlank := msg.URL == "" || strings.EqualFold(strings.TrimSpace(msg.URL), "about:blank")
	t := &cefTab{
		backend:  b,
		tabID:    msg.TabID,
		widthPt:  w,
		heightPt: h,
		scale:    sc,
		snap: wire.TabSnapshot{
			TabID:       msg.TabID,
			URL:         msg.URL,
			Loading:     !isBlank,
			Zoom:        zoom,
			Cursor:      wire.CursorDefault,
			Context:     ctxKind,
			AgentDriven: msg.AgentDriven,
		},
		ring:        shm.NewTabRing(msg.TabID, filepath.Join(b.profileDir, "shm")),
		cdpPending:  make(map[int]uint64),
		accelerated: allowTexture && b.gpu != nil && !b.gpuFailed,
		keepAlive:   msg.KeepAlive,
	}
	t.awake.Store(isAwake)
	t.armFirstPaint(msg.URL)

	// Register handlers BEFORE CreateBrowserSync so initial GetViewRect /
	// GetScreenInfo / OnLoadStart callbacks immediately see t.
	t.pinned = cef.RegisterTab(msg.TabID, t)

	b.mu.Lock()
	b.tabs[msg.TabID] = t
	if msg.Focused {
		b.focusedTab = msg.TabID
	}
	b.mu.Unlock()

	// Match Chromium's windowless BeginFrame interval to the host display refresh rate.
	fps := b.currentPaneFPS()
	url := msg.URL
	if b.language != "" && !isBlank {
		// Set the page language before the first navigation and its HTTP request.
		url = ""
	}
	browserPtr := b.lib.CreateBrowserSync(t.pinned.ClientPtr(), url, fps, reqCtx, t.accelerated)
	if browserPtr == 0 && t.accelerated {
		t.accelerated = false
		t.firstPaintDeadline = time.Time{}
		browserPtr = b.lib.CreateBrowserSync(t.pinned.ClientPtr(), url, fps, reqCtx, false)
	}
	if browserPtr == 0 {
		b.mu.Lock()
		delete(b.tabs, msg.TabID)
		b.mu.Unlock()
		cef.UnregisterTab(msg.TabID)
		t.pinned.Unpin()
		t.ring.Release()
		t.textures.clear()
		b.releaseUnusedPrivateContext()
		b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &wire.TabSnapshot{
			TabID: msg.TabID, URL: msg.URL, Context: ctxKind, LoadError: "Could not create a browser tab",
		}})
		return
	}
	t.attachBrowser(browserPtr)

	if msg.Focused && isAwake {
		t.setFocus(true)
	}
	b.applyPageLanguage(t)
	b.sendInternalCDP(t, "Runtime.enable", map[string]any{})
	b.sendInternalCDP(t, "Log.enable", map[string]any{})
	if dark != nil {
		b.sendColorScheme(t, *dark)
	}
	if url != msg.URL {
		t.navigate(msg.URL)
	} else if zoom != 1 {
		t.applyZoom(zoom)
	}
	b.mu.Lock()
	snap := t.snap
	b.mu.Unlock()
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
}

func (t *cefTab) attachBrowser(browserPtr uintptr) {
	t.browserPtr = browserPtr
	browser := (*cef.Browser)(unsafe.Pointer(browserPtr))
	t.hostPtr = cef.Call1(browser.GetHost, browserPtr)
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	t.cdpRegPtr = cef.Call2(host.AddDevToolsMessageObserver, t.hostPtr, t.pinned.CDPObserverPtr())
	if !t.IsAwake() && !t.keepAlive {
		cef.Call2(host.WasHidden, t.hostPtr, 1)
	}
}

func (b *CEFBackend) closeTab(tabID uint64, notify bool) {
	b.mu.Lock()
	delete(b.visibleTabs, tabID)
	delete(b.unthrottledTabs, tabID)
	if b.focusedTab == tabID {
		b.focusedTab = 0
	}
	t := b.tabs[tabID]
	delete(b.tabs, tabID)
	if t == nil {
		t = b.downloadTabs[tabID]
		delete(b.downloadTabs, tabID)
	}
	if t != nil {
		b.closing[tabID] = t
	}
	b.mu.Unlock()

	if t != nil {
		t.releaseBrowser(true)
	}
	if notify {
		b.hub.SendControl(wire.EngineMsg{Type: "tab_closed", TabID: tabID})
	}
}

func (t *cefTab) releaseBrowser(closeBrowser bool) {
	t.awake.Store(false)
	t.ring.Release()
	t.textures.clear()
	t.dialogMu.Lock()
	cb := t.pendingDialogCB
	t.pendingDialogCB = 0
	t.pendingDialogID = 0
	t.dialogMu.Unlock()
	if cb != 0 {
		dlg := (*cef.JSDialogCallback)(unsafe.Pointer(cb))
		if closeBrowser {
			cef.Call3(dlg.Cont, cb, 0, 0)
		}
		cef.Release(cb)
	}
	t.closeSiteFeatures()
	cef.Release(t.cdpRegPtr)
	t.cdpRegPtr = 0
	hostPtr, browserPtr := t.hostPtr, t.browserPtr
	t.hostPtr, t.browserPtr = 0, 0
	if closeBrowser && hostPtr != 0 {
		host := (*cef.BrowserHost)(unsafe.Pointer(hostPtr))
		cef.Call2(host.CloseBrowser, hostPtr, 1)
	}
	cef.Release(hostPtr)
	cef.Release(browserPtr)
}

// A closing browser maintains its own reference. A later private tab starts a
// new session once the last managed tab is closed, even if CEF is still closing it.
func (b *CEFBackend) releaseUnusedPrivateContext() {
	if b.privateCtx == 0 {
		return
	}
	b.mu.Lock()
	for _, tab := range b.tabs {
		if tab.snap.Context.Kind == "private" {
			b.mu.Unlock()
			return
		}
	}
	for _, msg := range b.reopen {
		if msg.Context != nil && msg.Context.Kind == "private" {
			b.mu.Unlock()
			return
		}
	}
	b.mu.Unlock()
	cef.Release(b.privateCtx)
	b.privateCtx = 0
}

func (b *CEFBackend) reconcileResidency() {
	b.mu.Lock()
	type action struct {
		t    *cefTab
		wake bool
	}
	var actions []action
	for id, t := range b.tabs {
		want := b.visibleTabs[id] || b.unthrottledTabs[id]
		prev := t.awake.Swap(want)
		if want != prev {
			actions = append(actions, action{t: t, wake: want})
		}
	}
	b.mu.Unlock()

	for _, a := range actions {
		if a.wake {
			b.mu.Lock()
			wasFrozen := a.t.frozen
			a.t.frozen = false
			b.mu.Unlock()
			if wasFrozen {
				b.sendInternalCDP(a.t, "Page.setWebLifecycleState", map[string]any{"state": "active"})
			}
			a.t.setAwake(true)
		} else {
			a.t.setAwake(false)
			a.t.ring.Release()
			a.t.textures.releaseIdle()
		}
	}
}

func (b *CEFBackend) setFrozen(tabID uint64, frozen bool) {
	b.mu.Lock()
	t := b.tabs[tabID]
	if t == nil || t.frozen == frozen {
		b.mu.Unlock()
		return
	}
	t.frozen = frozen
	b.mu.Unlock()
	st := "active"
	if frozen {
		st = "frozen"
	}
	b.sendInternalCDP(t, "Page.setWebLifecycleState", map[string]any{"state": st})
}

func (b *CEFBackend) sendColorScheme(t *cefTab, dark bool) {
	val := "light"
	if dark {
		val = "dark"
	}
	b.sendInternalCDP(t, "Emulation.setEmulatedMedia", map[string]any{
		"features": []map[string]any{{"name": "prefers-color-scheme", "value": val}},
	})
}

func (b *CEFBackend) setLanguage(language string) {
	if language == "" || language == b.language {
		return
	}
	b.language = language
	b.mu.Lock()
	tabs := make([]*cefTab, 0, len(b.tabs))
	for _, tab := range b.tabs {
		tabs = append(tabs, tab)
	}
	b.mu.Unlock()
	for _, tab := range tabs {
		b.applyPageLanguage(tab)
	}
}

func (b *CEFBackend) applyPageLanguage(tab *cefTab) {
	if b.language == "" {
		return
	}
	b.sendInternalCDP(tab, "Emulation.setUserAgentOverride", map[string]any{
		"userAgent":      "",
		"acceptLanguage": acceptLanguages(b.language),
	})
	b.sendInternalCDP(tab, "Emulation.setLocaleOverride", localeOverride(b.language))
}

func (b *CEFBackend) sendInternalCDP(t *cefTab, method string, params map[string]any) {
	id := int(b.nextCDPID.Add(1))
	raw, _ := json.Marshal(map[string]any{"id": id, "method": method, "params": params})
	t.sendCDP(raw)
}

func cefMods(bits uint8) uint32 {
	var f uint32
	if bits&wire.ModShift != 0 {
		f |= cef.EventFlagShiftDown
	}
	if bits&wire.ModCtrl != 0 {
		f |= cef.EventFlagControlDown
	}
	if bits&wire.ModAlt != 0 {
		f |= cef.EventFlagAltDown
	}
	if bits&wire.ModCmd != 0 {
		f |= cef.EventFlagCommandDown
	}
	return f
}

func (b *CEFBackend) sendCEFKey(t *cefTab, msg wire.HostMsg) {
	mods := cefMods(msg.Mods)
	if msg.Repeat {
		mods |= cef.EventFlagIsRepeat
	}
	typeOfKey := cef.KeyEventKeyUp
	if msg.Down {
		typeOfKey = cef.KeyEventRawKeyDown
	}
	if msg.Text != "" {
		for _, ch := range msg.Text {
			physical := keys.PhysicalChar(msg, ch)
			key := ch
			if msg.Raw && msg.Mods&wire.ModShift != 0 {
				key = keys.ShiftASCII(ch)
			}
			spec := keys.KeySpec{
				VK: keys.AsciiVK(ch), Mac: keys.MacKeyCode(physical),
				USB: keys.AsciiUSBCode(physical), DOMKey: 1<<22 | uint32(key),
			}
			if msg.Type != "key_char" {
				t.sendKey(typeOfKey, spec, uint16(key), uint16(ch), mods)
			}
			if msg.Type == "key_char" || (msg.Down && !msg.Raw) {
				spec.VK = int32(ch)
				t.sendKey(cef.KeyEventChar, spec, uint16(ch), uint16(ch), mods)
			}
		}
		return
	}
	if spec, ok := keys.LookupNamed(msg.Named); ok {
		t.sendKey(typeOfKey, spec, spec.Char, spec.Char, mods)
		if msg.Down && spec.Char != 0 {
			t.sendKey(cef.KeyEventChar, spec, spec.Char, spec.Char, mods)
		}
	}
}

// --- Direct Pure-Go CEF vtable calls on cefTab ---

func (t *cefTab) navigate(url string) {
	if t.browserPtr == 0 {
		return
	}
	br := (*cef.Browser)(unsafe.Pointer(t.browserPtr))
	framePtr := cef.Call1(br.GetMainFrame, t.browserPtr)
	if framePtr == 0 {
		return
	}
	fr := (*cef.Frame)(unsafe.Pointer(framePtr))
	u := t.backend.lib.ToCEFString(url)
	cef.Call2(fr.LoadURL, framePtr, uintptr(unsafe.Pointer(&u)))
	t.backend.lib.ClearCEFString(&u)
	cef.Release(framePtr)
}

func (t *cefTab) goBack() {
	if t.browserPtr != 0 {
		br := (*cef.Browser)(unsafe.Pointer(t.browserPtr))
		cef.Call1(br.GoBack, t.browserPtr)
	}
}

func (t *cefTab) goForward() {
	if t.browserPtr != 0 {
		br := (*cef.Browser)(unsafe.Pointer(t.browserPtr))
		cef.Call1(br.GoForward, t.browserPtr)
	}
}

func (t *cefTab) reload(ignoreCache bool) {
	if t.browserPtr == 0 {
		return
	}
	br := (*cef.Browser)(unsafe.Pointer(t.browserPtr))
	if ignoreCache {
		cef.Call1(br.ReloadIgnoreCache, t.browserPtr)
	} else {
		cef.Call1(br.Reload, t.browserPtr)
	}
}

func (t *cefTab) stopLoad() {
	if t.browserPtr != 0 {
		br := (*cef.Browser)(unsafe.Pointer(t.browserPtr))
		cef.Call1(br.StopLoad, t.browserPtr)
	}
}

func (t *cefTab) applyZoom(factor float64) {
	if t.hostPtr == 0 {
		return
	}
	// Chromium's native zoom is limited to 25–500%. Scale page content
	// further for values outside that range.
	nativeFactor := min(5.0, max(0.25, factor))
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	cef.CallSetZoomLevel(host.SetZoomLevel, t.hostPtr, math.Log(nativeFactor)/math.Log(1.2))
	t.backend.sendInternalCDP(t, "Runtime.evaluate", pageCSSZoom(factor/nativeFactor))
}

func (t *cefTab) lastPaintMatchesLocked() bool {
	if t.lastPaintW == 0 || t.lastPaintH == 0 {
		return false
	}
	sc := t.scale
	if sc < 1 {
		sc = 1
	}
	wantW := math.Round(float64(t.widthPt * sc))
	wantH := math.Round(float64(t.heightPt * sc))
	return math.Abs(float64(t.lastPaintW)-wantW) <= 4 &&
		math.Abs(float64(t.lastPaintH)-wantH) <= 4 &&
		math.Abs(float64(t.lastPaintScale-sc)) <= 0.01
}

func (t *cefTab) notifyResized(scaleChanged bool) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	if scaleChanged {
		cef.Call1(host.NotifyScreenInfoChanged, t.hostPtr)
	}
	cef.Call1(host.WasResized, t.hostPtr)
}

func (t *cefTab) setAwake(awake bool) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	if awake {
		t.armFirstPaint(t.snap.URL)
		cef.Call2(host.WasHidden, t.hostPtr, 0)
		t.notifyResized(true)
		cef.Call2(host.Invalidate, t.hostPtr, uintptr(cef.PETView))
	} else {
		t.firstPaintDeadline = time.Time{}
		if !t.keepAlive {
			cef.Call2(host.WasHidden, t.hostPtr, 1)
		}
	}
}

func (t *cefTab) setWindowlessFrameRate(fps int32) {
	if t.hostPtr == 0 || fps < 1 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	if host.SetWindowlessFrameRate != 0 {
		cef.Call2(host.SetWindowlessFrameRate, t.hostPtr, uintptr(fps))
	}
}

func (t *cefTab) invalidate() {
	if t.hostPtr != 0 {
		host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
		cef.Call2(host.Invalidate, t.hostPtr, uintptr(cef.PETView))
	}
}

func (t *cefTab) setFocus(focused bool) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	v := uintptr(0)
	if focused {
		v = 1
	}
	cef.Call2(host.SetFocus, t.hostPtr, v)
}

func (t *cefTab) sendMouseMove(x, y int32, mods uint32, leave bool) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	ev := cef.MouseEvent{X: x, Y: y, Modifiers: mods}
	lv := uintptr(0)
	if leave {
		lv = 1
	}
	cef.Call3(host.SendMouseMoveEvent, t.hostPtr, uintptr(unsafe.Pointer(&ev)), lv)
}

func (t *cefTab) sendMouseClick(x, y int32, btn int32, up bool, clicks int32, mods uint32) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	ev := cef.MouseEvent{X: x, Y: y, Modifiers: mods}
	u := uintptr(0)
	if up {
		u = 1
	}
	cef.Call5(host.SendMouseClickEvent, t.hostPtr, uintptr(unsafe.Pointer(&ev)), uintptr(btn), u, uintptr(clicks))
}

func finiteFloat32(v float32) float32 {
	if math.IsNaN(float64(v)) || math.IsInf(float64(v), 0) {
		return 0
	}
	return v
}

func (t *cefTab) sendWheel(x, y, dx, dy float32, precise bool, mods uint32) {
	if t.hostPtr == 0 {
		return
	}
	x, y = finiteFloat32(x), finiteFloat32(y)
	dx, dy = finiteFloat32(dx), finiteFloat32(dy)
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	if host.SendWheelEvent != 0 {
		ticksX, ticksY := platform.WheelTicks(dx, dy)
		units := cef.GestureScrollPixel
		if precise {
			units = cef.GestureScrollPrecisePixel
		}
		// Leave Timestamp zero so CEF populates base::TimeTicks::Now() in the
		// compositor's clock domain; an arbitrary epoch causes Chromium's smooth
		// scroll ImpulseCurve to treat the event as expired and snap in 1 frame.
		ev := cef.WheelInputEvent{
			Size:               unsafe.Sizeof(cef.WheelInputEvent{}),
			Modifiers:          mods,
			X:                  x,
			Y:                  y,
			ScreenX:            x,
			ScreenY:            y,
			DeltaX:             dx,
			DeltaY:             dy,
			WheelTicksX:        finiteFloat32(ticksX),
			WheelTicksY:        finiteFloat32(ticksY),
			DeltaUnits:         units,
			Phase:              cef.WheelPhaseNone,
			AccelerationRatioX: 1,
			AccelerationRatioY: 1,
		}
		cef.Call2(host.SendWheelEvent, t.hostPtr, uintptr(unsafe.Pointer(&ev)))
		return
	}
	wdx, wdy := platform.WheelDelta(dx, dy)
	t.sendMouseWheel(
		int32(math.Round(float64(x))),
		int32(math.Round(float64(y))),
		int32(math.Round(float64(wdx))),
		int32(math.Round(float64(wdy))),
		mods,
	)
}

func (t *cefTab) sendMouseWheel(x, y, dx, dy int32, mods uint32) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	ev := cef.MouseEvent{X: x, Y: y, Modifiers: mods}
	cef.Call4(host.SendMouseWheelEvent, t.hostPtr, uintptr(unsafe.Pointer(&ev)), uintptr(dx), uintptr(dy))
}

func (t *cefTab) sendKey(evType int32, spec keys.KeySpec, ch, unmod uint16, mods uint32) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	if host.SendKeyboardEvent != 0 && spec.USB != 0 {
		switch {
		case spec.USB >= 0xE0 && spec.USB <= 0xE3:
			mods |= cef.EventFlagIsLeft
		case spec.USB >= 0xE4 && spec.USB <= 0xE7:
			mods |= cef.EventFlagIsRight
		}
		ev := cef.KeyboardInputEvent{
			Size:           unsafe.Sizeof(cef.KeyboardInputEvent{}),
			Type:           evType,
			Modifiers:      mods,
			DOMCode:        0x70000 | uint32(spec.USB),
			DOMKey:         spec.DOMKey,
			WindowsKeyCode: spec.VK,
			Text:           [4]uint16{ch},
			UnmodifiedText: [4]uint16{unmod},
		}
		cef.Call2(host.SendKeyboardEvent, t.hostPtr, uintptr(unsafe.Pointer(&ev)))
		return
	}
	ev := cef.KeyEvent{
		Size:                unsafe.Sizeof(cef.KeyEvent{}),
		Type:                evType,
		Modifiers:           mods,
		WindowsKeyCode:      spec.VK,
		NativeKeyCode:       keys.NativeKeyCode(spec.VK, spec.Mac),
		Character:           ch,
		UnmodifiedCharacter: unmod,
	}
	cef.Call2(host.SendKeyEvent, t.hostPtr, uintptr(unsafe.Pointer(&ev)))
}

func (t *cefTab) imeCommit(text string) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	s := t.backend.lib.ToCEFString(text)
	r := cef.Range{From: math.MaxUint32, To: math.MaxUint32}
	cef.Call4(host.IMECommitText, t.hostPtr, uintptr(unsafe.Pointer(&s)), uintptr(unsafe.Pointer(&r)), 0)
	t.backend.lib.ClearCEFString(&s)
}

func utf16OffsetForRune(text string, runeIdx int) uint32 {
	if runeIdx <= 0 {
		return 0
	}
	var units uint32
	i := 0
	for _, r := range text {
		if i >= runeIdx {
			break
		}
		units += uint32(utf16.RuneLen(r))
		i++
	}
	return units
}

func (t *cefTab) imePreedit(text string, caret *int) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	if text == "" {
		cef.Call1(host.IMECancelComposition, t.hostPtr)
		return
	}
	s := t.backend.lib.ToCEFString(text)
	total := uint32(s.Length)
	caretPos := total
	if caret != nil && *caret >= 0 {
		if pos := utf16OffsetForRune(text, *caret); pos <= total {
			caretPos = pos
		}
	}
	underline := cef.CompositionUnderline{
		Size:            unsafe.Sizeof(cef.CompositionUnderline{}),
		Range:           cef.Range{From: 0, To: total},
		Color:           0xFF000000,
		BackgroundColor: 0x00000000,
		Thick:           0,
		Style:           cef.CompositionUnderlineStyleSolid,
	}
	r := cef.Range{From: math.MaxUint32, To: math.MaxUint32}
	sel := cef.Range{From: caretPos, To: caretPos}
	cef.Call6(
		host.IMESetComposition,
		t.hostPtr,
		uintptr(unsafe.Pointer(&s)),
		1,
		uintptr(unsafe.Pointer(&underline)),
		uintptr(unsafe.Pointer(&r)),
		uintptr(unsafe.Pointer(&sel)),
	)
	t.backend.lib.ClearCEFString(&s)
}

func (t *cefTab) editCmd(cmd string) {
	if t.browserPtr == 0 {
		return
	}
	br := (*cef.Browser)(unsafe.Pointer(t.browserPtr))
	framePtr := cef.Call1(br.GetFocusedFrame, t.browserPtr)
	if framePtr == 0 {
		framePtr = cef.Call1(br.GetMainFrame, t.browserPtr)
	}
	if framePtr == 0 {
		return
	}
	fr := (*cef.Frame)(unsafe.Pointer(framePtr))
	switch cmd {
	case "copy":
		cef.Call1(fr.Copy, framePtr)
	case "cut":
		cef.Call1(fr.Cut, framePtr)
	case "paste":
		cef.Call1(fr.Paste, framePtr)
	case "selectAll":
		cef.Call1(fr.SelectAll, framePtr)
	case "undo":
		cef.Call1(fr.Undo, framePtr)
	case "redo":
		cef.Call1(fr.Redo, framePtr)
	}
	cef.Release(framePtr)
}

func (t *cefTab) find(query string, forward, matchCase, findNext bool) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	q := t.backend.lib.ToCEFString(query)
	b2u := func(v bool) uintptr {
		if v {
			return 1
		}
		return 0
	}
	cef.Call5(host.Find, t.hostPtr, uintptr(unsafe.Pointer(&q)), b2u(forward), b2u(matchCase), b2u(findNext))
	t.backend.lib.ClearCEFString(&q)
}

func (t *cefTab) stopFind(clearSelection bool) {
	if t.hostPtr == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	v := uintptr(0)
	if clearSelection {
		v = 1
	}
	cef.Call2(host.StopFinding, t.hostPtr, v)
}

func (t *cefTab) answerDialog(dialogID uint64, accept bool, text string) bool {
	t.dialogMu.Lock()
	if t.pendingDialogCB == 0 || t.pendingDialogID != dialogID {
		t.dialogMu.Unlock()
		return false
	}
	cb := t.pendingDialogCB
	t.pendingDialogCB = 0
	t.pendingDialogID = 0
	t.dialogMu.Unlock()

	dlg := (*cef.JSDialogCallback)(unsafe.Pointer(cb))
	acc := uintptr(0)
	if accept {
		acc = 1
	}
	s := t.backend.lib.ToCEFString(text)
	cef.Call3(dlg.Cont, cb, acc, uintptr(unsafe.Pointer(&s)))
	t.backend.lib.ClearCEFString(&s)
	cef.Release(cb)
	return true
}

func (t *cefTab) sendCDP(raw []byte) {
	if t.hostPtr == 0 || len(raw) == 0 {
		return
	}
	host := (*cef.BrowserHost)(unsafe.Pointer(t.hostPtr))
	cef.Call3(host.SendDevToolsMessage, t.hostPtr, uintptr(unsafe.Pointer(&raw[0])), uintptr(len(raw)))
	runtime.KeepAlive(raw)
}

// --- cef.TabCallbacks implementation ---

func (t *cefTab) ViewSize() (int32, int32, float32) {
	t.backend.mu.Lock()
	w, h, sc := t.widthPt, t.heightPt, t.scale
	t.backend.mu.Unlock()
	iw := int32(math.Round(float64(w)))
	ih := int32(math.Round(float64(h)))
	if iw < 1 {
		iw = 1
	}
	if ih < 1 {
		ih = 1
	}
	if sc <= 0 {
		sc = 1
	}
	return iw, ih, sc
}

func (t *cefTab) IsAwake() bool { return t.awake.Load() }

func (t *cefTab) armFirstPaint(url string) {
	if !t.accelerated || t.hasPainted || !t.IsAwake() || url == "" || strings.EqualFold(url, "about:blank") {
		return
	}
	t.firstPaintDeadline = time.Now().Add(4 * time.Second)
}

func (t *cefTab) OnPaint(bgra []byte, width, height int) {
	if !t.awake.Load() || len(bgra) == 0 || width <= 0 || height <= 0 {
		return
	}
	t.firstPaintDeadline = time.Time{}
	t.hasPainted = true
	t.backend.mu.Lock()
	sc := t.scale
	if sc <= 0 {
		sc = 1
	}
	t.lastPaintW = uint32(width)
	t.lastPaintH = uint32(height)
	t.lastPaintScale = sc
	t.backend.mu.Unlock()
	fid := t.frameSeq.Add(1)
	t.ring.PaintBGRA(fid, uint32(width), uint32(height), sc, bgra, t.backend.hub)
}

func (t *cefTab) OnAcceleratedPaint(info uintptr) {
	b := t.backend
	if !t.IsAwake() || !t.accelerated || t.restartCPU || b.gpu == nil {
		return
	}
	peer := b.hub.TextureSurface(textureFormat)
	t.textures.useReader(peer.ID)
	if peer.ID != 0 && peer.ID != t.readbackBy {
		fid := t.frameSeq.Add(1)
		slot, err := b.gpu.publish(info, peer, &t.textures, fid)
		if errors.Is(err, errTextureBusy) {
			return
		}
		if err == nil {
			t.firstPaintDeadline = time.Time{}
			t.hasPainted = true
			b.mu.Lock()
			sc := t.scale
			if sc <= 0 {
				sc = 1
			}
			t.lastPaintW = slot.width
			t.lastPaintH = slot.height
			t.lastPaintScale = sc
			b.mu.Unlock()
			msg := wire.EngineMsg{
				Type: "texture_frame", TabID: t.tabID, FrameID: fid, Pool: slot.id,
				Width: slot.width, Height: slot.height, Scale: sc,
				Texture: textureFormat,
			}
			if textureFormat == "d3d11" {
				msg.Handle = uint64(slot.handle)
			}
			b.hub.SendTo(peer.ID, msg)
			return
		}
		t.readbackBy = peer.ID
		log.Printf("browser tab %d: using CPU frames after shared texture failure: %v", t.tabID, err)
	}
	if err := b.gpu.pixels(info, t.OnPaint); err != nil {
		log.Printf("browser tab %d: reopening with CPU rendering: %v", t.tabID, err)
		t.restartCPU = true
	}
}

// Recreate with CPU OSR only when both texture import and readback failed. CEF
// fixes the paint transport at browser creation. Wait for OnBeforeClose so no
// callback from the old browser can target a new tab with the same ID.
func (b *CEFBackend) recoverTextureTabs() {
	for id, msg := range b.reopen {
		if b.closing[id] == nil {
			delete(b.reopen, id)
			b.openTab(msg, false)
		}
	}
	for id, t := range b.tabs {
		if !t.restartCPU && (t.firstPaintDeadline.IsZero() || time.Now().Before(t.firstPaintDeadline)) {
			continue
		}
		if !t.restartCPU {
			log.Printf("browser tab %d: reopening with CPU rendering after no accelerated paint", id)
		}
		if t.restartCPU {
			b.gpuFailed = true
		}
		msg := wire.HostMsg{
			TabID: id, URL: t.snap.URL, WidthPt: t.widthPt, HeightPt: t.heightPt, Scale: t.scale,
			Context: &t.snap.Context, AgentDriven: t.snap.AgentDriven, Focused: id == b.focusedTab,
			Factor: t.snap.Zoom, KeepAlive: t.keepAlive,
		}
		visible, unthrottled := b.visibleTabs[id], b.unthrottledTabs[id]
		b.closeTab(id, false)
		b.visibleTabs[id], b.unthrottledTabs[id] = visible, unthrottled
		b.reopen[id] = msg
	}
}

func (t *cefTab) OnAddress(url string) {
	b := t.backend
	b.mu.Lock()
	if t.snap.URL == url {
		b.mu.Unlock()
		return
	}
	t.snap.URL = url
	t.snap.LoadError = ""
	snap := t.snap
	b.mu.Unlock()
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
}

func (t *cefTab) OnTitle(title string) {
	b := t.backend
	b.mu.Lock()
	t.snap.Title = title
	snap := t.snap
	b.mu.Unlock()
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
}

func (t *cefTab) OnCursor(cursorType int32) {
	kind := wire.CursorDefault
	switch cursorType {
	case 2: // CT_HAND
		kind = wire.CursorPointer
	case 3, 30: // CT_IBEAM / CT_VERTICALTEXT
		kind = wire.CursorText
	case 1: // CT_CROSS
		kind = wire.CursorCrosshair
	case 14, 18, 7, 13: // EW / column resize
		kind = wire.CursorResizeColumn
	case 15, 19, 8, 11: // NS / row resize
		kind = wire.CursorResizeRow
	case 38: // CT_GRAB
		kind = wire.CursorGrab
	case 39: // CT_GRABBING
		kind = wire.CursorGrabbing
	case 37: // CT_NOTALLOWED
		kind = wire.CursorNotAllowed
	case 29: // CT_MOVE
		kind = wire.CursorMove
	}
	b := t.backend
	b.mu.Lock()
	if t.snap.Cursor == kind {
		b.mu.Unlock()
		return
	}
	t.snap.Cursor = kind
	b.mu.Unlock()
	b.hub.SendFrame(wire.EngineMsg{Type: "tab_cursor", TabID: t.tabID, Cursor: kind})
}

func (t *cefTab) OnLoading(loading, canBack, canForward bool) {
	b := t.backend
	b.mu.Lock()
	if t.snap.URL == "" || strings.EqualFold(strings.TrimSpace(t.snap.URL), "about:blank") {
		loading = false
	}
	t.snap.Loading = loading
	t.snap.CanGoBack = canBack
	t.snap.CanGoForward = canForward
	snap := t.snap
	b.mu.Unlock()
	if !loading && snap.Zoom > 0 && snap.Zoom != 1 {
		t.applyZoom(snap.Zoom)
	}
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
}

func (t *cefTab) OnLoadStart() {
	t.contextMenu = wire.PageContextMenu{}
	t.answerFilePicker(t.filePicker.id, nil)
	t.answerPermission(t.permission.id, false, true)
	b := t.backend
	b.mu.Lock()
	t.snap.Document++
	t.snap.LoadError = ""
	snap := t.snap
	b.mu.Unlock()
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
}

func (t *cefTab) OnLoadError(errText string) {
	b := t.backend
	b.mu.Lock()
	t.snap.Loading = false
	t.snap.LoadError = errText
	snap := t.snap
	b.mu.Unlock()
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
}

func (t *cefTab) AllowURL(url string) bool {
	if policy.IsNavigationAllowed(url) {
		return true
	}
	t.backend.hub.SendControl(wire.EngineMsg{Type: "refused", TabID: t.tabID, Reason: "blocked_scheme"})
	return false
}

func (t *cefTab) OnCrashed() {
	b := t.backend
	b.mu.Lock()
	t.snap.Loading = false
	t.snap.LoadError = "page_crashed"
	snap := t.snap
	b.mu.Unlock()
	b.hub.SendControl(wire.EngineMsg{Type: "tab_update", Tab: &snap})
}

func (t *cefTab) OnPopupBlocked(url string) {
	if !policy.IsNavigationAllowed(url) {
		return
	}
	t.backend.hub.SendControl(wire.EngineMsg{Type: "popup_blocked", TabID: t.tabID, URL: url})
}

func (t *cefTab) OnDialog(kind int32, origin, message, defaultPrompt string, callbackPtr uintptr) bool {
	t.dialogMu.Lock()
	if t.pendingDialogCB != 0 {
		prev := t.pendingDialogCB
		t.pendingDialogCB = 0
		dlg := (*cef.JSDialogCallback)(unsafe.Pointer(prev))
		cef.Call3(dlg.Cont, prev, 0, 0)
		cef.Release(prev)
	}
	cef.AddRef(callbackPtr)
	t.nextDialogID++
	did := t.nextDialogID
	t.pendingDialogID = did
	t.pendingDialogCB = callbackPtr
	t.dialogMu.Unlock()

	k := "alert"
	switch kind {
	case 1:
		k = "confirm"
	case 2:
		k = "prompt"
	case 99:
		k = "leave"
	}
	t.backend.hub.SendControl(wire.EngineMsg{
		Type:  "dialog_opened",
		TabID: t.tabID,
		Dialog: &wire.PageDialog{
			ID:          did,
			Kind:        k,
			Origin:      origin,
			Message:     message,
			DefaultText: defaultPrompt,
		},
	})
	return true
}

func (t *cefTab) OnFindResult(count, active int32, finalUpdate bool) {
	var c, a uint32
	if count > 0 {
		c = uint32(count)
	}
	if active > 0 {
		a = uint32(active)
	}
	t.backend.hub.SendControl(wire.EngineMsg{
		Type:        "find_result",
		TabID:       t.tabID,
		Count:       c,
		ActiveMatch: a,
		FinalUpdate: finalUpdate,
	})
}

func (t *cefTab) OnCDPResult(msgID int32, ok bool, payload []byte) {
	b := t.backend
	b.mu.Lock()
	reqID, found := t.cdpPending[int(msgID)]
	delete(t.cdpPending, int(msgID))
	b.mu.Unlock()
	if !found {
		return
	}
	res := json.RawMessage(`{}`)
	if len(payload) > 0 {
		res = json.RawMessage(payload)
	}
	b.hub.SendControl(wire.EngineMsg{
		Type:      "cdp_response",
		TabID:     t.tabID,
		RequestID: reqID,
		OK:        ok,
		Result:    res,
	})
}

func (t *cefTab) OnCDPEvent(method string, payload []byte) {
	switch method {
	case "Runtime.consoleAPICalled", "Runtime.exceptionThrown", "Log.entryAdded", "Network.loadingFailed":
	default:
		return
	}
	params := json.RawMessage(`{}`)
	if len(payload) > 0 {
		params = json.RawMessage(payload)
	}
	t.backend.hub.SendControl(wire.EngineMsg{
		Type:   "cdp_event",
		TabID:  t.tabID,
		Method: method,
		Params: params,
	})
}

func (t *cefTab) OnBeforeClose() {
	b := t.backend
	b.mu.Lock()
	live := b.tabs[t.tabID] == t
	detached := b.downloadTabs[t.tabID] == t
	if detached {
		delete(b.downloadTabs, t.tabID)
	}
	if live {
		delete(b.tabs, t.tabID)
		delete(b.visibleTabs, t.tabID)
		delete(b.unthrottledTabs, t.tabID)
		if b.focusedTab == t.tabID {
			b.focusedTab = 0
		}
	}
	delete(b.closing, t.tabID)
	b.mu.Unlock()
	for key := range b.pendingPopups {
		if key.opener == t.tabID {
			b.discardPendingPopup(key)
		}
	}
	if live || detached {
		t.releaseBrowser(false)
		b.releaseUnusedPrivateContext()
	}
	if live {
		b.hub.SendControl(wire.EngineMsg{Type: "tab_closed", TabID: t.tabID})
	}
	cef.UnregisterTab(t.tabID)
	t.pinned.Unpin()
}
