package ui

import (
	"context"
	"fmt"
	"image"
	"math"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"kephal/internal/browser"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type pendingSurfaceFrame struct {
	img     *image.RGBA
	texture browser.TextureFrame
	scale   float32
	recycle func()
	version uint64
}

// browserSurfaceHub maintains the direct GUI <-> Sidecar AF_UNIX connection
// ("surface" role) so high-frequency SHM frames and user pointer/keyboard/wheel
// events bypass the Kephal Daemon RPC hop completely.
type browserSurfaceHub struct {
	mu                sync.Mutex
	sockPath          string
	connecting        bool
	connectCancel     context.CancelFunc
	connectionVersion uint64
	conn              *browser.SidecarConn
	lastResize        map[uint64][3]int32
	lastResizeAt      map[uint64]time.Time
	retryCount        map[uint64]int
	viewportW         float32
	viewportH         float32
	viewportScale     float32

	// Mailbox from background socket reader -> UI thread. Outside a repaint
	// burst it is latest-wins so rapid frames coalesce instead of flooding
	// Window.Update closures; during a burst GPU texture frames queue up to
	// queueDepthLocked() deep and present on a phase-locked cadence so CEF
	// delivery jitter does not produce bunched 2ms jumps or dropped frames.
	pendingFrames map[uint64][]pendingSurfaceFrame
	flushQueued   bool
	visibleTab    uint64
	trackVisible  bool
	repaintArmed  bool
	repaintUntil  time.Time
	lastDrawAt    time.Time
	lastPresentAt time.Time
	heldForPace   bool
	paceTimer     paceTimerHandle
	paceArmed     bool
	paceSeq       uint64
	requestPaint  func()
	waitForFrame  bool
	frameRate     int32 // Target FPS sent to CEF for this window (guarded by mu).
	nowFn         func() time.Time
	afterFunc     func(time.Duration, func()) paceTimerHandle

	// Main-thread owned bitmap cache (tabID -> reusable GPU-backed *ui.Bitmap +
	// frame scale + recycle hook for the currently displayed Go-heap buffer).
	bitmaps           map[uint64]*ui.Bitmap
	textures          map[uint64]ui.ImageSource
	frameScales       map[uint64]float32
	displayedRecycles map[uint64]func()
	displayedTexSize  map[uint64][2]int // last GPU texture (W, H) mirrored under mu
	displayedHasTex   map[uint64]bool   // whether ui.Image is mounted for tabID (mirrored under mu)
	buildGen          map[uint64]uint64 // monotonic renderBrowserSurface generation per tabID (main thread)
	updateTextureFn   func(ui.ImageSource, browser.TextureFrame) (ui.ImageSource, bool)
	cursors           map[uint64]browser.CursorKind
	imeCarets         map[uint64]ui.Rect
	imeComposing      map[uint64]bool
	keysDown          map[uint64]map[browserKeyID]browser.HostMsg

	// Zero-rebuild input & cursor fast path (protected by mu where accessed
	// across the socket reader goroutine and the main UI thread).
	surfaceTabID           uint64
	surfaceRect            ui.Rect
	fastInputTab           uint64
	pointerInSurface       bool
	buttonsDown            uint32
	setNativeCursor        func(uint8)
	setNativeCursorNow     func(uint8)
	getSurfaceRefreshRate  func() float64
	lastBuiltCursor        style.CursorShape
	nativeCursorOverridden bool
	sendHook               func(browser.HostMsg)

	// Main-thread reactive signals for retained MyGo 1.0 updates (never written inside Draw).
	frameRev  *ui.Signal[uint64]
	cursorRev *ui.Signal[uint64]
}

func (h *browserSurfaceHub) frameRevSig() *ui.Signal[uint64] {
	if h.frameRev == nil {
		h.frameRev = ui.NewSignal[uint64](0)
	}
	return h.frameRev
}

func (h *browserSurfaceHub) cursorRevSig() *ui.Signal[uint64] {
	if h.cursorRev == nil {
		h.cursorRev = ui.NewSignal[uint64](0)
	}
	return h.cursorRev
}

func (h *browserSurfaceHub) bumpFrameRev() {
	if h == nil {
		return
	}
	bumpU64(h.frameRevSig())
}

func (h *browserSurfaceHub) bumpCursorRev() {
	if h == nil {
		return
	}
	bumpU64(h.cursorRevSig())
}

type browserFastEventKind uint8

const (
	fastEventOther browserFastEventKind = iota
	fastEventPointerMove
	fastEventPointerDown
	fastEventPointerUp
	fastEventPointerCancel
	fastEventPointerLeave
	fastEventPointerScroll
	fastEventSurfaceBlur
)

type browserSurfaceInputEvent struct {
	kind     browserFastEventKind
	x, y     float64
	dx, dy   float64
	precise  bool
	momentum bool
	button   int
	mods     ui.Modifiers
}

const (
	browserRepaintBurstWindow = 350 * time.Millisecond
	browserRepaintWatchdog    = 200 * time.Millisecond
	browserResizeRetry        = 250 * time.Millisecond
)

type paceTimerHandle interface {
	Stop() bool
}

// browserFrameQueueDepth overrides the automatic GPU texture dejitter queue
// depth when > 0 (via KEPHAL_BROWSER_FRAME_QUEUE=1..4 or tests). When 0
// (default), queueDepthLocked uses 3 frames for high-refresh streams (>=100 Hz,
// absorbing Chromium FrameSinkVideoCapturer 8-12 ms arrival jitter without
// dropping valid bunched frames) and 2 frames for 60 Hz streams.
// KEPHAL_BROWSER_FRAME_QUEUE=1 restores latest-wins.
var browserFrameQueueDepth = func() int {
	if n, err := strconv.Atoi(strings.TrimSpace(os.Getenv("KEPHAL_BROWSER_FRAME_QUEUE"))); err == nil {
		return min(max(n, 1), 4)
	}
	return 0
}()

func (h *browserSurfaceHub) now() time.Time {
	if h != nil && h.nowFn != nil {
		return h.nowFn()
	}
	return time.Now()
}

func (h *browserSurfaceHub) queueDepthLocked() int {
	if browserFrameQueueDepth > 0 {
		return browserFrameQueueDepth
	}
	if h.frameRate >= 100 {
		return 3
	}
	return 2
}

func (h *browserSurfaceHub) targetFramePeriodLocked() time.Duration {
	if h.frameRate <= 0 {
		return 0
	}
	return time.Second / time.Duration(h.frameRate)
}

func (h *browserSurfaceHub) advancePresentPhaseLocked(now time.Time, period time.Duration) {
	if period <= 0 || h.lastPresentAt.IsZero() {
		h.lastPresentAt = now
		return
	}
	nextBeat := h.lastPresentAt.Add(period)
	if !now.Before(nextBeat.Add(-period/3)) && !now.After(nextBeat.Add(period/4)) {
		// Phase-lock to the ideal beat (matching MyGo's rt.pacedNext) when Draw
		// lands within timer lead/jitter of nextBeat, without pulling phase
		// backwards if presentation actually slipped to a later VBlank.
		h.lastPresentAt = nextBeat
		return
	}
	h.lastPresentAt = now
}

func (h *browserSurfaceHub) cancelPaceTimerLocked() {
	h.paceSeq++
	h.paceArmed = false
	if h.paceTimer != nil {
		h.paceTimer.Stop()
		h.paceTimer = nil
	}
}

func (h *browserSurfaceHub) armPaceTimerLocked(tabID uint64, wait time.Duration) {
	if h.paceArmed || h.requestPaint == nil {
		return
	}
	if wait < 500*time.Microsecond {
		wait = 500 * time.Microsecond
	}
	h.paceSeq++
	seq := h.paceSeq
	h.paceArmed = true
	fire := func() {
		var wake func()
		h.mu.Lock()
		if h.paceSeq == seq {
			h.paceArmed = false
			h.paceTimer = nil
			if h.waitForFrame && h.repaintArmed && (!h.trackVisible || h.visibleTab == tabID) && len(h.pendingFrames[tabID]) > 0 {
				wake = h.requestPaint
				h.waitForFrame = false
			}
		}
		h.mu.Unlock()
		if wake != nil {
			wake()
		}
	}
	if h.afterFunc != nil {
		h.paceTimer = h.afterFunc(wait, fire)
	} else {
		h.paceTimer = time.AfterFunc(wait, fire)
	}
}

func newBrowserSurfaceHub() *browserSurfaceHub {
	return &browserSurfaceHub{
		frameRate:         60,
		lastResize:        make(map[uint64][3]int32),
		lastResizeAt:      make(map[uint64]time.Time),
		retryCount:        make(map[uint64]int),
		pendingFrames:     make(map[uint64][]pendingSurfaceFrame),
		bitmaps:           make(map[uint64]*ui.Bitmap),
		textures:          make(map[uint64]ui.ImageSource),
		frameScales:       make(map[uint64]float32),
		displayedRecycles: make(map[uint64]func()),
		displayedTexSize:  make(map[uint64][2]int),
		displayedHasTex:   make(map[uint64]bool),
		buildGen:          make(map[uint64]uint64),
		cursors:           make(map[uint64]browser.CursorKind),
		imeCarets:         make(map[uint64]ui.Rect),
		imeComposing:      make(map[uint64]bool),
		keysDown:          make(map[uint64]map[browserKeyID]browser.HostMsg),
	}
}

func (s *desktop) postSafe(fn func()) bool {
	return s != nil && s.post(fn)
}

func (h *browserSurfaceHub) syncConnect(ctx context.Context, sockPath string, ready bool, postSafe func(func()) bool) {
	if h == nil {
		return
	}
	h.mu.Lock()
	if !ready || sockPath == "" {
		old := h.conn
		if h.connectCancel != nil {
			h.connectCancel()
			h.connectCancel = nil
		}
		if h.sockPath != "" {
			h.connectionVersion++
		}
		h.conn = nil
		h.sockPath = ""
		h.connecting = false
		h.mu.Unlock()
		if old != nil {
			go old.Close(false)
		}
		return
	}
	if h.sockPath == sockPath && (h.conn != nil || h.connecting) {
		h.mu.Unlock()
		return
	}
	old := h.conn
	if h.connectCancel != nil {
		h.connectCancel()
	}
	dialCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	h.connectCancel = cancel
	h.connectionVersion++
	version := h.connectionVersion
	h.conn = nil
	h.sockPath = sockPath
	h.connecting = true
	h.lastResize = make(map[uint64][3]int32)
	h.lastResizeAt = make(map[uint64]time.Time)
	h.retryCount = make(map[uint64]int)
	h.mu.Unlock()

	if old != nil {
		go old.Close(false)
	}

	go func() {
		defer cancel()

		var sc *browser.SidecarConn
		var err error
		sc, err = browser.DialSidecar(dialCtx, sockPath, "surface", browser.SidecarCallbacks{
			OnFrameScaled: func(tabID, frameID uint64, frameScale float32, img *image.RGBA, release func()) {
				h.enqueueSurfaceFrame(tabID, version, pendingSurfaceFrame{img: img, scale: frameScale, recycle: release}, postSafe)
			},
			OnTexture: func(tabID uint64, frameScale float32, frame browser.TextureFrame, release func()) {
				h.enqueueSurfaceFrame(tabID, version, pendingSurfaceFrame{texture: frame, scale: frameScale, recycle: release}, postSafe)
			},
			OnCursor: func(tabID uint64, cursor browser.CursorKind) {
				if h.handleCursorUpdate(tabID, cursor) && postSafe != nil {
					postSafe(func() { h.bumpCursorRev() })
				}
			},
			OnDisconnect: func(error) {
				h.mu.Lock()
				if h.connectionVersion == version {
					h.connectionVersion++
					h.connectCancel = nil
					h.conn = nil
					h.connecting = false
					h.repaintArmed = false
					h.waitForFrame = false
					h.heldForPace = false
					h.repaintUntil = time.Time{}
					h.lastPresentAt = time.Time{}
					h.cancelPaceTimerLocked()
					h.lastResize = make(map[uint64][3]int32)
					h.lastResizeAt = make(map[uint64]time.Time)
					h.retryCount = make(map[uint64]int)
					h.cursors = make(map[uint64]browser.CursorKind)
				} else {
					h.mu.Unlock()
					return
				}
				h.mu.Unlock()
				if postSafe != nil {
					postSafe(func() {})
				}
			},
		})

		h.mu.Lock()
		if h.connectionVersion != version {
			h.mu.Unlock()
			if sc != nil {
				sc.Close(false)
			}
			return
		}
		h.connecting = false
		h.connectCancel = nil
		if err != nil {
			if h.sockPath == sockPath {
				h.sockPath = ""
			}
			h.mu.Unlock()
			return
		}
		if h.sockPath != sockPath {
			h.mu.Unlock()
			sc.Close(false)
			return
		}
		h.conn = sc
		h.cursors = make(map[uint64]browser.CursorKind)
		h.mu.Unlock()
		if postSafe != nil {
			postSafe(func() {
				// Read the current window rate on the same thread as monitor
				// changes, including changes made while the dial was pending.
				h.mu.Lock()
				fps := h.frameRate
				h.mu.Unlock()
				h.send(browser.HostMsg{Type: "set_frame_rate", FPS: uint32(fps)})
			})
		}
	}()
}

// enqueueFrame stores the latest decoded Go-heap frame for tabID and schedules a
// single coalesced UI-thread flush, recycling any superseded un-drawn frame immediately.
func (h *browserSurfaceHub) enqueueFrame(tabID uint64, frameScale float32, img *image.RGBA, recycle func(), postSafe func(func()) bool) {
	h.enqueueSurfaceFrame(tabID, 0, pendingSurfaceFrame{img: img, scale: frameScale, recycle: recycle}, postSafe)
}

func (h *browserSurfaceHub) enqueueSurfaceFrame(tabID, version uint64, frame pendingSurfaceFrame, postSafe func(func()) bool) {
	if h == nil || (frame.img == nil && frame.texture.Handle == 0) || postSafe == nil {
		if frame.recycle != nil {
			frame.recycle()
		}
		return
	}
	needSchedule := false
	h.mu.Lock()
	if (version != 0 && h.connectionVersion != version) || (h.trackVisible && h.visibleTab != tabID) {
		h.mu.Unlock()
		if frame.recycle != nil {
			frame.recycle()
		}
		return
	}
	if h.pendingFrames == nil {
		h.pendingFrames = make(map[uint64][]pendingSurfaceFrame)
	}
	// Extend active repaint window. When box.Draw is actively armed inside
	// MyGo's repaintParts loop, drain same-size frames directly in Draw without
	// queuing a full s.view() rebuild on every frame.
	now := h.now()
	h.repaintUntil = now.Add(browserRepaintBurstWindow)
	needsSceneRebuild := h.frameNeedsSceneRebuildLocked(tabID, frame)
	fastRepaint := !needsSceneRebuild && h.repaintArmed && !h.lastDrawAt.IsZero() && now.Sub(h.lastDrawAt) < browserRepaintWatchdog
	// Draw pops one queued frame per cadence beat; keep at most one more
	// than it trims to. Outside a burst, on geometry/mode changes, and for
	// CPU frames (large Go-heap copies), only the newest frame matters.
	depth := h.queueDepthLocked()
	keep := 1
	queue := h.pendingFrames[tabID]
	if fastRepaint && frame.texture.Handle != 0 {
		keep = depth + 1
		if len(queue) > 0 {
			prev := queue[len(queue)-1]
			if prev.texture.Width != frame.texture.Width || prev.texture.Height != frame.texture.Height || prev.scale != frame.scale {
				// Present the latest geometry as soon as a resized frame arrives.
				keep = 1
			}
		}
	}
	frame.version = version
	queue, dropped := trimSurfaceFrames(append(queue, frame), keep)
	h.pendingFrames[tabID] = queue
	var wake func()
	if needsSceneRebuild {
		// Force a full view rebuild via flushPendingFramesMain so SharedIOSurface /
		// SharedBGRA dimensions and child ui.Image's OpImage.Src always update
		// atomically in the same frame (preventing 1-frame UV stretch/smear flicker
		// inside MyGo's repaintParts fast path).
		h.cancelPaceTimerLocked()
		h.waitForFrame = false
		h.heldForPace = false
	} else if fastRepaint && h.waitForFrame && h.requestPaint != nil {
		period := h.targetFramePeriodLocked()
		minGap := period * 2 / 3
		elapsed := now.Sub(h.lastPresentAt)
		if frame.texture.Handle == 0 || h.lastPresentAt.IsZero() || period <= 0 || elapsed >= minGap || len(queue) >= depth {
			h.cancelPaceTimerLocked()
			wake = h.requestPaint
			h.waitForFrame = false
		} else {
			// Bunched arrival right after the last presented frame: wait for
			// the next target cadence beat instead of painting early on an odd
			// 500 Hz VBlank (which would turn [8ms, 0.5ms] jitter into visible
			// [8ms freeze -> 2ms jump] stutter).
			lead := min(500*time.Microsecond, period/8)
			h.armPaceTimerLocked(tabID, period-elapsed-lead)
		}
	}
	if !fastRepaint && !h.flushQueued {
		h.flushQueued = true
		needSchedule = true
	}
	h.mu.Unlock()
	recycleSurfaceFrames(dropped)
	if wake != nil {
		wake()
	}
	if needSchedule {
		if !postSafe(h.flushPendingFramesMain) {
			h.drainPendingFrames()
		}
	}
}

// trimSurfaceFrames drops the oldest frames of queue beyond keep, returning
// the kept frames (newest last) and the dropped ones for recycling outside
// the hub lock.
func trimSurfaceFrames(queue []pendingSurfaceFrame, keep int) (kept, dropped []pendingSurfaceFrame) {
	if n := len(queue) - keep; n > 0 {
		dropped = append(dropped, queue[:n]...)
		rest := copy(queue, queue[n:])
		clear(queue[rest:])
		queue = queue[:rest]
	}
	return queue, dropped
}

func recycleSurfaceFrames(frames []pendingSurfaceFrame) {
	for _, fr := range frames {
		if fr.recycle != nil {
			fr.recycle()
		}
	}
}

func (h *browserSurfaceHub) setVisibleTab(tabID uint64) {
	h.mu.Lock()
	old := h.visibleTab
	h.visibleTab, h.trackVisible = tabID, true
	var dropped []pendingSurfaceFrame
	var keys map[browserKeyID]browser.HostMsg
	if old != tabID {
		h.repaintArmed = false
		h.waitForFrame = false
		h.heldForPace = false
		h.repaintUntil = time.Time{}
		h.lastPresentAt = time.Time{}
		h.cancelPaceTimerLocked()
		dropped = h.pendingFrames[old]
		delete(h.pendingFrames, old)
		delete(h.imeComposing, old)
		keys = h.keysDown[old]
		delete(h.keysDown, old)
	}
	h.mu.Unlock()
	h.releaseKeys(keys)
	recycleSurfaceFrames(dropped)
}

func (h *browserSurfaceHub) setCursor(tabID uint64, cur browser.CursorKind) bool {
	if h == nil || tabID == 0 || cur == "" {
		return false
	}
	h.mu.Lock()
	if h.cursors == nil {
		h.cursors = make(map[uint64]browser.CursorKind)
	}
	if h.cursors[tabID] == cur {
		h.mu.Unlock()
		return false
	}
	h.cursors[tabID] = cur
	visible := !h.trackVisible || h.visibleTab == tabID
	h.mu.Unlock()
	return visible
}

// handleCursorUpdate records cur and, when the native cursor hook is attached
// on the active unoccluded browser tab, updates the OS cursor directly without
// requesting a full s.view() rebuild. Returns true only when callers should
// fall back to postSafe(func(){}).
func (h *browserSurfaceHub) handleCursorUpdate(tabID uint64, cur browser.CursorKind) bool {
	if h == nil || tabID == 0 || cur == "" {
		return false
	}
	h.mu.Lock()
	if h.cursors == nil {
		h.cursors = make(map[uint64]browser.CursorKind)
	}
	if h.cursors[tabID] == cur {
		h.mu.Unlock()
		return false
	}
	h.cursors[tabID] = cur
	visible := !h.trackVisible || h.visibleTab == tabID
	if !visible {
		h.mu.Unlock()
		return false
	}
	if h.setNativeCursor != nil && h.fastInputTab == tabID {
		var apply func(uint8)
		var mapped uint8
		if h.pointerInSurface {
			h.nativeCursorOverridden = true
			apply = h.setNativeCursor
			mapped = uint8(mapBrowserCursor(cur))
		}
		h.mu.Unlock()
		if apply != nil {
			apply(mapped)
		}
		return false
	}
	h.mu.Unlock()
	return true
}

func (h *browserSurfaceHub) recordSurfaceBox(tabID uint64, r ui.Rect) {
	if h == nil || tabID == 0 || r.W < 1 || r.H < 1 {
		return
	}
	h.mu.Lock()
	h.surfaceTabID = tabID
	h.surfaceRect = r
	h.mu.Unlock()
}

func (h *browserSurfaceHub) recordBuiltCursor(cur style.CursorShape) {
	if h == nil {
		return
	}
	h.mu.Lock()
	h.lastBuiltCursor = cur
	h.nativeCursorOverridden = false
	h.mu.Unlock()
}

func (h *browserSurfaceHub) setFastInputState(tabID uint64) {
	if h == nil {
		return
	}
	var restore func(uint8)
	var restoreCur uint8
	h.mu.Lock()
	h.fastInputTab = tabID
	if tabID == 0 {
		h.pointerInSurface = false
		if h.nativeCursorOverridden && h.setNativeCursorNow != nil {
			h.nativeCursorOverridden = false
			restore = h.setNativeCursorNow
			restoreCur = uint8(h.lastBuiltCursor)
		}
	}
	h.mu.Unlock()
	if restore != nil {
		restore(restoreCur)
	}
}

func (s *desktop) syncBrowserFastInput() {
	if s == nil || s.browserSurface == nil {
		return
	}
	tabID := uint64(0)
	if s.browserFastInputAllowed() {
		tabID = s.browserFastInputTab
	}
	s.browserSurface.setFastInputState(tabID)
}

func (s *desktop) browserFastInputAllowed() bool {
	if s == nil || s.browserFastInputTab == 0 || s.windowHidden || !s.prefs.ShowWorkspace {
		return false
	}
	if s.settings || s.paletteOpen || s.picker.open || s.needsConfirm ||
		s.handoff.open || s.reviewOpen || s.imageViewer.open ||
		s.narrowSidebarDrawerOpen || s.subagentPanelOpen || s.railProjectFlyoutID != "" ||
		s.primaryPointerDown || s.sidebarDragActive || s.wsDragActive || s.termSplitActive ||
		s.filterMenuOpen || s.quotaPopOpen || s.statsPopOpen || s.contextPopOpen ||
		s.contextWindowOptionsOpen || s.modelPopOpen || s.effortPopOpen || s.speedPopOpen ||
		s.composerPermMenuOpen || s.composerSpeedMenuOpen || s.quickSpeedMenuOpen ||
		s.modeMenuOpen || s.modelPermMenuOpen || s.newModelPopOpen || s.newEffortPopOpen ||
		s.newSpeedPopOpen || s.newProjectMenuOpen || s.newWorkspaceMenuOpen ||
		s.newPermMenuOpen || s.themeWave.active {
		return false
	}
	if t, ok := s.current(); ok {
		if sv := s.sessions[t.ID]; sv != nil {
			if sv.annotationsPopOpen || sv.activeAnnotationPinID != "" ||
				sv.planCapsuleOpen || sv.slashMenu.manualOpen ||
				sv.agentMentionMenu.hasOpenChipPopover() {
				return false
			}
		}
	}
	return true
}

func surfaceRectContains(r ui.Rect, x, y float64) bool {
	if r.W < 1 || r.H < 1 {
		return false
	}
	fx, fy := float32(x), float32(y)
	return fx >= r.X && fy >= r.Y && fx < r.X+r.W && fy < r.Y+r.H
}

// handleFastSurfaceEvent runs on the UI thread ahead of MyGo's runtime router.
// For wheel and interior pointer moves over an unoccluded browser surface it
// forwards input straight to CEF and returns true so MyGo keeps its retained
// repaint state (rt.redraw) instead of triggering a full s.view() rebuild.
func (h *browserSurfaceHub) handleFastSurfaceEvent(ev browserSurfaceInputEvent) bool {
	if h == nil {
		return false
	}
	var restore func(uint8)
	var restoreCur uint8
	var entryApply func(uint8)
	var entryCur uint8
	var msg *browser.HostMsg
	var keys map[browserKeyID]browser.HostMsg
	consumed := false

	h.mu.Lock()
	tabID := h.fastInputTab
	active := tabID != 0 && h.surfaceTabID == tabID && h.surfaceRect.W >= 1 && h.surfaceRect.H >= 1
	rect := h.surfaceRect
	inNow := active && surfaceRectContains(rect, ev.x, ev.y)

	switch ev.kind {
	case fastEventPointerDown:
		if ev.button >= 0 && ev.button < 32 {
			h.buttonsDown |= 1 << uint(ev.button)
		}
		h.pointerInSurface = inNow
		if !inNow {
			if tabID != 0 && h.imeComposing[tabID] {
				delete(h.imeComposing, tabID)
				m := browser.HostMsg{Type: "ime", TabID: tabID}
				msg = &m
			}
			keys = h.keysDown[tabID]
			delete(h.keysDown, tabID)
		}
		if !inNow && h.nativeCursorOverridden && h.setNativeCursorNow != nil {
			h.nativeCursorOverridden = false
			restore = h.setNativeCursorNow
			restoreCur = uint8(h.lastBuiltCursor)
		}

	case fastEventPointerUp:
		if ev.button >= 0 && ev.button < 32 {
			h.buttonsDown &^= 1 << uint(ev.button)
		}
		h.pointerInSurface = inNow

	case fastEventPointerCancel, fastEventPointerLeave, fastEventSurfaceBlur:
		h.buttonsDown = 0
		h.pointerInSurface = false
		if ev.kind == fastEventSurfaceBlur {
			if tabID == 0 {
				tabID = h.visibleTab
			}
			if h.imeComposing[tabID] {
				delete(h.imeComposing, tabID)
				m := browser.HostMsg{Type: "ime", TabID: tabID}
				msg = &m
			}
			keys = h.keysDown[tabID]
			delete(h.keysDown, tabID)
		}
		if h.nativeCursorOverridden && h.setNativeCursorNow != nil {
			h.nativeCursorOverridden = false
			restore = h.setNativeCursorNow
			restoreCur = uint8(h.lastBuiltCursor)
		}

	case fastEventPointerScroll:
		if inNow && ev.mods&ui.Cmd == 0 {
			h.pointerInSurface = true
			m := browser.HostMsg{
				Type:    "wheel",
				TabID:   tabID,
				X:       float32(ev.x) - rect.X,
				Y:       float32(ev.y) - rect.Y,
				DX:      float32(-ev.dx),
				DY:      float32(-ev.dy),
				Precise: ev.precise,
				Mods:    mapBrowserMods(ev.mods),
			}
			msg = &m
			consumed = true
		}

	case fastEventPointerMove:
		wasIn := h.pointerInSurface
		h.pointerInSurface = inNow
		if wasIn && !inNow {
			if h.nativeCursorOverridden && h.setNativeCursorNow != nil {
				h.nativeCursorOverridden = false
				restore = h.setNativeCursorNow
				restoreCur = uint8(h.lastBuiltCursor)
			}
		} else if h.buttonsDown == 0 && wasIn && inNow {
			m := browser.HostMsg{
				Type:  "mouse_move",
				TabID: tabID,
				X:     float32(ev.x) - rect.X,
				Y:     float32(ev.y) - rect.Y,
				Mods:  mapBrowserMods(ev.mods),
			}
			msg = &m
			consumed = true
		} else if !wasIn && inNow && h.setNativeCursor != nil {
			if cur := h.cursors[tabID]; cur != "" {
				if want := mapBrowserCursor(cur); want != h.lastBuiltCursor {
					h.nativeCursorOverridden = true
					entryApply = h.setNativeCursor
					entryCur = uint8(want)
				}
			}
		}
	}
	h.mu.Unlock()

	if restore != nil {
		restore(restoreCur)
	}
	if entryApply != nil {
		entryApply(entryCur)
	}
	if msg != nil {
		h.send(*msg)
	}
	h.releaseKeys(keys)
	return consumed
}

func (h *browserSurfaceHub) cursorFor(tabID uint64, fallback browser.CursorKind) browser.CursorKind {
	if h == nil || tabID == 0 {
		return fallback
	}
	h.mu.Lock()
	cur := h.cursors[tabID]
	h.mu.Unlock()
	if cur != "" {
		return cur
	}
	return fallback
}

func (h *browserSurfaceHub) drainPendingFrames() {
	h.mu.Lock()
	pending := h.pendingFrames
	h.pendingFrames = make(map[uint64][]pendingSurfaceFrame)
	h.flushQueued = false
	h.repaintArmed = false
	h.waitForFrame = false
	h.heldForPace = false
	h.repaintUntil = time.Time{}
	h.lastPresentAt = time.Time{}
	h.cancelPaceTimerLocked()
	h.mu.Unlock()
	for _, queue := range pending {
		recycleSurfaceFrames(queue)
	}
}

// frameNeedsSceneRebuildLocked reports whether presenting fr changes the
// mounted ui.Image child (mounting, unmounting, or changing texture dimensions)
// and therefore requires a full view rebuild rather than an in-place repaintParts.
func (h *browserSurfaceHub) frameNeedsSceneRebuildLocked(tabID uint64, fr pendingSurfaceFrame) bool {
	hasTex := h.displayedHasTex[tabID]
	if fr.texture.Handle != 0 {
		if !hasTex {
			return true
		}
		sz := h.displayedTexSize[tabID]
		return sz[0] != fr.texture.Width || sz[1] != fr.texture.Height
	}
	return hasTex
}

func (h *browserSurfaceHub) nextBuildGen(tabID uint64) uint64 {
	if h == nil || tabID == 0 {
		return 0
	}
	if h.buildGen == nil {
		h.buildGen = make(map[uint64]uint64)
	}
	gen := h.buildGen[tabID] + 1
	h.buildGen[tabID] = gen
	return gen
}

func (h *browserSurfaceHub) isCurrentBuildGen(tabID, gen uint64) bool {
	if h == nil || tabID == 0 {
		return true
	}
	return h.buildGen[tabID] == gen
}

func (h *browserSurfaceHub) drainForDraw(tabID uint64) (keepAnimating bool, needViewRebuild bool) {
	return h.drainForDrawMode(tabID, true, false)
}

func (h *browserSurfaceHub) drainForDrawMode(tabID uint64, inFullBuild, canDeferRebuild bool) (keepAnimating bool, needViewRebuild bool) {
	if h == nil || tabID == 0 {
		return false, false
	}
	now := h.now()
	h.mu.Lock()
	h.lastDrawAt = now
	h.heldForPace = false
	// Show the oldest queued frame, after trimming the queue so latency stays
	// bounded when frames come faster than the display refreshes.
	depth := h.queueDepthLocked()
	queue, dropped := trimSurfaceFrames(h.pendingFrames[tabID], depth)
	var fr pendingSurfaceFrame
	hasFrame := len(queue) > 0
	if hasFrame && canDeferRebuild {
		// Never mutate GPU texture dimensions inside repaintParts() (where
		// child ui.Image does not re-emit OpImage.Src), and never swap between
		// GPU texture and CPU bitmap while the current build's child tree is
		// already fixed. Defer to flushPendingFramesMain before the next s.view().
		first, latest := queue[0], queue[len(queue)-1]
		deferFrame := false
		if !inFullBuild && (h.frameNeedsSceneRebuildLocked(tabID, first) || h.frameNeedsSceneRebuildLocked(tabID, latest)) {
			deferFrame = true
		} else if (first.texture.Handle == 0 || latest.texture.Handle == 0) && h.displayedHasTex[tabID] {
			deferFrame = true
		} else if (first.texture.Handle != 0 || latest.texture.Handle != 0) && !h.displayedHasTex[tabID] {
			deferFrame = true
		}
		if deferFrame {
			var extra []pendingSurfaceFrame
			queue, extra = trimSurfaceFrames(queue, 1)
			dropped = append(dropped, extra...)
			h.pendingFrames[tabID] = queue
			h.cancelPaceTimerLocked()
			h.repaintArmed = false
			h.waitForFrame = false
			h.heldForPace = false
			scheduleFlush := !h.flushQueued
			h.flushQueued = true
			h.mu.Unlock()
			recycleSurfaceFrames(dropped)
			return false, scheduleFlush
		}
	}
	period := h.targetFramePeriodLocked()
	if hasFrame && h.requestPaint != nil && queue[0].texture.Handle != 0 && len(queue) < depth && period > 0 && !h.lastPresentAt.IsZero() {
		// Hold a bunched frame if an unrelated early repaint (or odd 500 Hz
		// VBlank) fires before the target cadence beat; schedulePaint arms
		// paceTimer atomically under mu so it wakes right on beat.
		if now.Sub(h.lastPresentAt) < period*2/3 {
			hasFrame = false
			h.heldForPace = true
		}
	}
	if hasFrame {
		h.cancelPaceTimerLocked()
		fr = queue[0]
		rest := copy(queue, queue[1:])
		clear(queue[rest:])
		queue = queue[:rest]
		if fr.texture.Handle != 0 {
			h.advancePresentPhaseLocked(now, period)
		}
	}
	if len(queue) > 0 {
		h.pendingFrames[tabID] = queue
	} else {
		delete(h.pendingFrames, tabID)
	}
	version, visible, tracking := h.connectionVersion, h.visibleTab, h.trackVisible
	keepAnimating = (now.Before(h.repaintUntil) || len(queue) > 0) && (!tracking || visible == tabID)
	h.repaintArmed = keepAnimating
	if !keepAnimating {
		h.cancelPaceTimerLocked()
		h.lastPresentAt = time.Time{}
		h.heldForPace = false
	}
	h.mu.Unlock()
	recycleSurfaceFrames(dropped)

	if hasFrame {
		if (fr.version != 0 && fr.version != version) || (tracking && tabID != visible) {
			if fr.recycle != nil {
				fr.recycle()
			}
		} else if fr.texture.Handle != 0 {
			needViewRebuild = h.updateTextureMain(tabID, fr)
		} else {
			needViewRebuild = h.updateBitmapMainWithRecycle(tabID, fr.scale, fr.img, fr.recycle)
		}
	}
	return keepAnimating, needViewRebuild
}

func (h *browserSurfaceHub) flushPendingFramesMain() {
	now := h.now()
	h.mu.Lock()
	pending := h.pendingFrames
	h.pendingFrames = make(map[uint64][]pendingSurfaceFrame)
	h.flushQueued = false
	h.cancelPaceTimerLocked()
	h.heldForPace = false
	version, visible, tracking := h.connectionVersion, h.visibleTab, h.trackVisible
	h.mu.Unlock()

	presentedTex := false
	for tabID, queue := range pending {
		if len(queue) == 0 {
			continue
		}
		// A wake-up flush shows the newest frame at once.
		recycleSurfaceFrames(queue[:len(queue)-1])
		fr := queue[len(queue)-1]
		if (fr.version != 0 && fr.version != version) || (tracking && tabID != visible) {
			if fr.recycle != nil {
				fr.recycle()
			}
			continue
		}
		if fr.texture.Handle != 0 {
			h.updateTextureMain(tabID, fr)
			presentedTex = true
		} else {
			h.updateBitmapMainWithRecycle(tabID, fr.scale, fr.img, fr.recycle)
		}
	}
	if presentedTex {
		h.mu.Lock()
		h.lastPresentAt = now
		h.mu.Unlock()
	}
	if len(pending) > 0 {
		h.bumpFrameRev()
	}
}

func (h *browserSurfaceHub) updateTextureMain(tabID uint64, fr pendingSurfaceFrame) bool {
	if h.textures == nil {
		h.textures = make(map[uint64]ui.ImageSource)
	}
	if h.frameScales == nil {
		h.frameScales = make(map[uint64]float32)
	}
	if h.displayedRecycles == nil {
		h.displayedRecycles = make(map[uint64]func())
	}
	updateFn := h.updateTextureFn
	if updateFn == nil {
		updateFn = updateBrowserTexture
	}
	img, inPlace := updateFn(h.textures[tabID], fr.texture)
	if img == nil {
		if fr.texture.Fallback != nil {
			fr.texture.Fallback()
		}
		if fr.recycle != nil {
			fr.recycle()
		}
		return false
	}
	prev := h.displayedRecycles[tabID]
	h.textures[tabID] = img
	delete(h.bitmaps, tabID)
	h.frameScales[tabID] = fr.scale
	h.displayedRecycles[tabID] = fr.recycle
	tw, th := fr.texture.Width, fr.texture.Height
	if iw, ih := ui.ImageSize(img); iw > 0 && ih > 0 {
		tw, th = int(iw), int(ih)
	}
	h.mu.Lock()
	if h.displayedTexSize == nil {
		h.displayedTexSize = make(map[uint64][2]int)
	}
	if h.displayedHasTex == nil {
		h.displayedHasTex = make(map[uint64]bool)
	}
	h.displayedTexSize[tabID] = [2]int{tw, th}
	h.displayedHasTex[tabID] = true
	h.mu.Unlock()
	if prev != nil {
		prev()
	}
	return !inPlace
}

// updateBitmapMain runs strictly on the MyGo UI thread, updating the tab's
// persistent GPU texture in-place.
func (h *browserSurfaceHub) updateBitmapMain(tabID uint64, img *image.RGBA) {
	h.updateBitmapMainWithRecycle(tabID, 0, img, nil)
	h.bumpFrameRev()
}

func (h *browserSurfaceHub) updateBitmapMainScaled(tabID uint64, frameScale float32, img *image.RGBA) {
	h.updateBitmapMainWithRecycle(tabID, frameScale, img, nil)
	h.bumpFrameRev()
}

func (h *browserSurfaceHub) updateBitmapMainWithRecycle(tabID uint64, frameScale float32, img *image.RGBA, recycle func()) bool {
	if h == nil || img == nil {
		if recycle != nil {
			recycle()
		}
		return false
	}
	if h.bitmaps == nil {
		h.bitmaps = make(map[uint64]*ui.Bitmap)
	}
	if h.frameScales == nil {
		h.frameScales = make(map[uint64]float32)
	}
	if h.displayedRecycles == nil {
		h.displayedRecycles = make(map[uint64]func())
	}
	prevRecycle := h.displayedRecycles[tabID]
	_, hadTex := h.textures[tabID]
	delete(h.textures, tabID)
	h.mu.Lock()
	delete(h.displayedHasTex, tabID)
	delete(h.displayedTexSize, tabID)
	h.mu.Unlock()
	h.frameScales[tabID] = frameScale
	if bm := h.bitmaps[tabID]; bm != nil {
		bm.Update(img)
	} else {
		h.bitmaps[tabID] = ui.NewBitmap(img)
	}
	h.displayedRecycles[tabID] = recycle
	// Only recycle the previous Go-heap frame buffer AFTER bm.Update has switched
	// bm.img.Pix to the new buffer so mygo never sees mutated pixels.
	if prevRecycle != nil {
		prevRecycle()
	}
	return hadTex
}

func (h *browserSurfaceHub) bitmap(tabID uint64) *ui.Bitmap {
	if h == nil {
		return nil
	}
	return h.bitmaps[tabID]
}

func (h *browserSurfaceHub) bitmapWithScale(tabID uint64) (*ui.Bitmap, float32) {
	if h == nil {
		return nil, 0
	}
	return h.bitmaps[tabID], h.frameScales[tabID]
}

func (h *browserSurfaceHub) dropTab(tabID uint64) {
	if h == nil {
		return
	}
	delete(h.bitmaps, tabID)
	delete(h.textures, tabID)
	delete(h.frameScales, tabID)
	delete(h.buildGen, tabID)
	if prev := h.displayedRecycles[tabID]; prev != nil {
		delete(h.displayedRecycles, tabID)
		prev()
	}
	var dropped []pendingSurfaceFrame
	h.mu.Lock()
	delete(h.displayedHasTex, tabID)
	delete(h.displayedTexSize, tabID)
	if pending, ok := h.pendingFrames[tabID]; ok {
		dropped = pending
		delete(h.pendingFrames, tabID)
	}
	delete(h.lastResize, tabID)
	delete(h.lastResizeAt, tabID)
	delete(h.retryCount, tabID)
	delete(h.cursors, tabID)
	delete(h.imeCarets, tabID)
	delete(h.imeComposing, tabID)
	delete(h.keysDown, tabID)
	if h.visibleTab == tabID {
		h.repaintArmed = false
		h.waitForFrame = false
		h.heldForPace = false
		h.repaintUntil = time.Time{}
		h.lastPresentAt = time.Time{}
		h.cancelPaceTimerLocked()
	}
	h.mu.Unlock()
	recycleSurfaceFrames(dropped)
	h.bumpFrameRev()
}

func (h *browserSurfaceHub) clearLastResize(tabID uint64) {
	if h == nil || tabID == 0 {
		return
	}
	h.mu.Lock()
	delete(h.lastResize, tabID)
	delete(h.lastResizeAt, tabID)
	delete(h.retryCount, tabID)
	h.mu.Unlock()
}

func (h *browserSurfaceHub) recordViewport(wPt, hPt, scale float32) {
	if h == nil || wPt < 1 || hPt < 1 {
		return
	}
	if scale <= 0 {
		scale = 1
	}
	h.mu.Lock()
	h.viewportW = float32(math.Round(float64(wPt)))
	h.viewportH = float32(math.Round(float64(hPt)))
	h.viewportScale = scale
	h.mu.Unlock()
}

func (h *browserSurfaceHub) preferredViewport() (wPt, hPt, scale float32) {
	if h != nil {
		h.mu.Lock()
		wPt, hPt, scale = h.viewportW, h.viewportH, h.viewportScale
		h.mu.Unlock()
	}
	if wPt < 100 {
		wPt = 960
	}
	if hPt < 100 {
		hPt = 640
	}
	if scale <= 0 {
		scale = 1
	}
	return wPt, hPt, scale
}

func (h *browserSurfaceHub) send(msg browser.HostMsg) {
	if h == nil {
		return
	}
	h.mu.Lock()
	conn := h.conn
	hook := h.sendHook
	h.mu.Unlock()
	if hook != nil {
		hook(msg)
	}
	if conn != nil {
		_ = conn.Send(msg)
	}
}

func (h *browserSurfaceHub) setFrameRate(hz int32) {
	h.mu.Lock()
	changed := h.frameRate != hz
	if changed {
		h.frameRate = hz
	}
	h.mu.Unlock()
	if changed {
		h.send(browser.HostMsg{Type: "set_frame_rate", FPS: uint32(hz)})
	}
}

func (h *browserSurfaceHub) surfaceRefreshRate() float64 {
	if h == nil {
		return 0
	}
	h.mu.Lock()
	fn := h.getSurfaceRefreshRate
	h.mu.Unlock()
	if fn == nil {
		return 0
	}
	return fn()
}

func (h *browserSurfaceHub) sendResize(tabID uint64, wPt, hPt, scale float32) (retry bool) {
	if h == nil || tabID == 0 || wPt < 1 || hPt < 1 {
		return false
	}
	if scale <= 0 {
		scale = 1
	}
	key := [3]int32{
		int32(math.Round(float64(wPt))),
		int32(math.Round(float64(hPt))),
		int32(math.Round(float64(scale * 100))),
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	h.viewportW = float32(key[0])
	h.viewportH = float32(key[1])
	h.viewportScale = scale
	conn := h.conn
	if conn == nil {
		return false
	}
	if prev, ok := h.lastResize[tabID]; ok && prev == key {
		return false
	}
	if err := conn.Send(browser.HostMsg{
		Type:     "resize",
		TabID:    tabID,
		WidthPt:  float32(key[0]),
		HeightPt: float32(key[1]),
		Scale:    scale,
	}); err != nil {
		return true
	}
	h.lastResize[tabID] = key
	h.lastResizeAt[tabID] = h.now()
	h.retryCount[tabID] = 0
	return false
}

// retryResizeIfStale re-dispatches a resize when a rendered frame's dimensions
// still do not match the live viewport after 250ms (e.g. tab wake, reconnect,
// or dropped frame). It returns the remaining delay until the next retry check
// so callers can arm painter.After on static pages.
func (h *browserSurfaceHub) retryResizeIfStale(tabID uint64, wPt, hPt, scale float32) time.Duration {
	if h == nil || tabID == 0 || wPt < 1 || hPt < 1 {
		return 0
	}
	if scale <= 0 {
		scale = 1
	}
	const maxRetries = 6
	now := h.now()
	h.mu.Lock()
	conn := h.conn
	if conn == nil {
		h.mu.Unlock()
		return 0
	}
	if h.retryCount[tabID] >= maxRetries {
		h.mu.Unlock()
		return 0
	}
	if lastAt, ok := h.lastResizeAt[tabID]; ok {
		if rem := browserResizeRetry - now.Sub(lastAt); rem > 0 {
			h.mu.Unlock()
			return rem
		}
	}
	key := [3]int32{
		int32(math.Round(float64(wPt))),
		int32(math.Round(float64(hPt))),
		int32(math.Round(float64(scale * 100))),
	}
	h.lastResize[tabID] = key
	h.lastResizeAt[tabID] = now
	h.retryCount[tabID]++
	more := h.retryCount[tabID] < maxRetries
	h.mu.Unlock()

	err := conn.Send(browser.HostMsg{
		Type:     "resize",
		TabID:    tabID,
		WidthPt:  float32(key[0]),
		HeightPt: float32(key[1]),
		Scale:    scale,
	})
	if err != nil {
		// A full outbox did not consume a resize attempt.
		h.mu.Lock()
		if h.conn == conn && h.lastResize[tabID] == key && h.lastResizeAt[tabID] == now {
			h.retryCount[tabID]--
		}
		h.mu.Unlock()
	}
	if more || err != nil {
		return browserResizeRetry
	}
	return 0
}

// computeBrowserSurfacePaint determines the source/destination rects for painting a
// browser bitmap into a logical viewport rect (rW x rH at display scale paintScale).
// matched reports whether the frame has caught up to the requested viewport.
func computeBrowserSurfacePaint(bw, bh int, frameScale, rW, rH, paintScale float32) (src, dst ui.Rect, matched bool) {
	if bw <= 0 || bh <= 0 || rW < 1 || rH < 1 {
		return ui.Rect{}, ui.Rect{}, false
	}
	if paintScale <= 0 {
		paintScale = 1
	}
	fbw, fbh := float32(bw), float32(bh)
	// Keep the last frame filling the viewport while CEF lays out the new size.
	src, dst = ui.Rect{W: fbw, H: fbh}, ui.Rect{W: rW, H: rH}
	effScale := frameScale
	if effScale <= 0 {
		// Compatibility fallback for engines that do not report frame scale:
		// if the bitmap matches logical CSS points rather than physical pixels
		// (e.g. 1x CDP screencast on a 1.5x/2x HiDPI monitor), treat scale as 1.0
		// so the page fills the full viewport instead of shrinking by 1/paintScale.
		physDiff := math.Abs(float64(fbw-rW*paintScale)) + math.Abs(float64(fbh-rH*paintScale))
		cssDiff := math.Abs(float64(fbw-rW)) + math.Abs(float64(fbh-rH))
		if paintScale > 1.01 && cssDiff <= 8 && cssDiff < physDiff {
			effScale = 1.0
		} else {
			effScale = paintScale
		}
	}
	logicalW := fbw / effScale
	logicalH := fbh / effScale

	// 1. Steady-state logical match (within ±4pt rounding): fill full viewport edge-to-edge.
	if math.Abs(float64(logicalW-rW)) <= 4 && math.Abs(float64(logicalH-rH)) <= 4 {
		return src, dst, true
	}

	// 2. Same aspect ratio (within 2.5%) when display scale exceeds engine HiDPI cap (e.g. 2x on 2.5x/3x display).
	frameAspect := float64(fbw) / float64(fbh)
	viewAspect := float64(rW) / float64(rH)
	if viewAspect > 0 && math.Abs(frameAspect-viewAspect)/viewAspect <= 0.025 && fbw >= rW*0.85 && fbh >= rH*0.85 {
		return src, dst, true
	}

	return src, dst, false
}

func (h *browserSurfaceHub) close() {
	if h == nil {
		return
	}
	h.mu.Lock()
	conn := h.conn
	h.connectionVersion++
	if h.connectCancel != nil {
		h.connectCancel()
		h.connectCancel = nil
	}
	h.conn = nil
	h.sockPath = ""
	h.connecting = false
	h.mu.Unlock()
	h.drainPendingFrames()
	for tabID := range h.displayedRecycles {
		h.dropTab(tabID)
	}
	if conn != nil {
		go conn.Close(false)
	}
}

type browserSurfaceHooks struct {
	onFullscreen    func()
	onDevTools      func()
	onPrint         func()
	onReopenTab     func()
	onBookmark      func()
	onLibrary       func(string)
	onZoom          func(dir int)
	onNewTab        func()
	onNewPrivateTab func()
	onCloseTab      func()
	onReload        func(ignoreCache bool)
	onBack          func()
	onForward       func()
	onToggleFind    func()
	onEscape        func() bool
}

func (h *browserSurfaceHub) imeCaretFor(tabID uint64) ui.Rect {
	def := ui.Rect{X: 24, Y: 24, W: 1, H: 20}
	if h == nil || tabID == 0 {
		return def
	}
	h.mu.Lock()
	r, ok := h.imeCarets[tabID]
	h.mu.Unlock()
	if !ok || r.H <= 0 {
		return def
	}
	return r
}

func (h *browserSurfaceHub) setIMECaret(tabID uint64, x, y float32) {
	if h == nil || tabID == 0 {
		return
	}
	h.mu.Lock()
	if h.imeCarets == nil {
		h.imeCarets = make(map[uint64]ui.Rect)
	}
	cx := max(x, 0)
	cy := max(y-10, 0)
	if h.surfaceTabID == tabID && h.surfaceRect.W > 2 && h.surfaceRect.H > 20 {
		cx = min(cx, h.surfaceRect.W-2)
		cy = min(cy, h.surfaceRect.H-20)
	}
	h.imeCarets[tabID] = ui.Rect{X: cx, Y: cy, W: 1, H: 20}
	h.mu.Unlock()
}

func (h *browserSurfaceHub) setIMEComposing(tabID uint64, composing bool) {
	if h == nil || tabID == 0 {
		return
	}
	h.mu.Lock()
	if composing {
		if h.imeComposing == nil {
			h.imeComposing = make(map[uint64]bool)
		}
		h.imeComposing[tabID] = true
	} else {
		delete(h.imeComposing, tabID)
	}
	h.mu.Unlock()
}

func (h *browserSurfaceHub) isIMEComposing(tabID uint64) bool {
	if h == nil || tabID == 0 {
		return false
	}
	h.mu.Lock()
	v := h.imeComposing[tabID]
	h.mu.Unlock()
	return v
}

func (h *browserSurfaceHub) consumeIMEComposing(tabID uint64) bool {
	if h == nil || tabID == 0 {
		return false
	}
	h.mu.Lock()
	v := h.imeComposing[tabID]
	delete(h.imeComposing, tabID)
	h.mu.Unlock()
	return v
}

type browserKeyID struct {
	code ui.KeyCode
	key  ui.Key
}

func browserKeyForEvent(ev ui.KeyEvent) browserKeyID {
	if ev.Code != ui.CodeUnknown {
		return browserKeyID{code: ev.Code}
	}
	return browserKeyID{key: ev.Key}
}

func (h *browserSurfaceHub) sendKeyDown(tabID uint64, ev ui.KeyEvent, msg browser.HostMsg) {
	h.mu.Lock()
	keys := h.keysDown[tabID]
	if keys == nil {
		keys = make(map[browserKeyID]browser.HostMsg)
		h.keysDown[tabID] = keys
	}
	keys[browserKeyForEvent(ev)] = msg
	h.mu.Unlock()
	h.send(msg)
}

func (h *browserSurfaceHub) sendKeyUp(tabID uint64, ev ui.KeyEvent) bool {
	h.mu.Lock()
	keys := h.keysDown[tabID]
	key := browserKeyForEvent(ev)
	msg, ok := keys[key]
	delete(keys, key)
	h.mu.Unlock()
	if ok {
		msg.Down, msg.Repeat = false, false
		msg.Mods = mapBrowserMods(ev.Mods)
		h.send(msg)
	}
	return ok
}

func (h *browserSurfaceHub) releaseKeys(keys map[browserKeyID]browser.HostMsg) {
	for _, msg := range keys {
		msg.Down, msg.Repeat, msg.Mods = false, false, 0
		h.send(msg)
	}
}

type browserSurfaceTextClient struct {
	hub   *browserSurfaceHub
	tabID uint64
	box   *ui.Element
	c     *ui.Context
}

func (tc *browserSurfaceTextClient) InsertText(text string, _ bool, _, _ int) {
	if tc.hub == nil || tc.tabID == 0 || text == "" {
		return
	}
	wasComposing := tc.hub.consumeIMEComposing(tc.tabID)
	if wasComposing || utf8.RuneCountInString(text) > 1 || text[0] >= 0x80 {
		tc.hub.send(browser.HostMsg{
			Type:   "ime",
			TabID:  tc.tabID,
			Commit: text,
		})
	} else {
		tc.hub.send(browser.HostMsg{
			Type:  "key_char",
			TabID: tc.tabID,
			Text:  text,
			Mods:  mapBrowserMods(tc.c.Modifiers()),
		})
	}
}

func (tc *browserSurfaceTextClient) Compose(text string, caret int, _ bool, _, _ int) {
	if tc.hub == nil || tc.tabID == 0 {
		return
	}
	if text == "" {
		if tc.hub.consumeIMEComposing(tc.tabID) {
			tc.hub.send(browser.HostMsg{
				Type:  "ime",
				TabID: tc.tabID,
			})
		}
		return
	}
	tc.hub.setIMEComposing(tc.tabID, true)
	caretVal := caret
	tc.hub.send(browser.HostMsg{
		Type:    "ime",
		TabID:   tc.tabID,
		Preedit: text,
		Caret:   &caretVal,
	})
}

func (tc *browserSurfaceTextClient) EndComposition() {
	if tc.hub == nil || tc.tabID == 0 {
		return
	}
	if tc.hub.consumeIMEComposing(tc.tabID) {
		tc.hub.send(browser.HostMsg{
			Type:  "ime",
			TabID: tc.tabID,
		})
	}
}

func (tc *browserSurfaceTextClient) TextInputState() ui.TextInputState {
	r := tc.hub.imeCaretFor(tc.tabID)
	if tc.box != nil {
		b := tc.box.Bounds()
		r.X += b.X
		r.Y += b.Y
	}
	return ui.TextInputState{Caret: r}
}

func (tc *browserSurfaceTextClient) Command(name string, run bool) bool {
	switch name {
	case "copy", "cut", "paste", "selectAll", "undo", "redo":
		if run && tc.hub != nil && tc.tabID != 0 {
			tc.hub.send(browser.HostMsg{
				Type:  "edit_cmd",
				TabID: tc.tabID,
				Cmd:   name,
			})
		}
		return true
	}
	return false
}

func (tc *browserSurfaceTextClient) KeyReleased(ev ui.KeyEvent) bool {
	if tc.hub == nil || tc.tabID == 0 {
		return false
	}
	return tc.hub.sendKeyUp(tc.tabID, ev)
}

func renderBrowserSurface(p palette, s *desktop, tab browser.TabRecord, hooks browserSurfaceHooks) {
	c := ui.Current()
	tabID := tab.Snapshot.TabID
	hub := s.browserSurface
	pal := func() palette {
		if s != nil && s.rx != nil && s.rx.viewBound {
			return s.pal()
		}
		return p
	}

	var box ui.Element
	tc := &browserSurfaceTextClient{hub: hub, tabID: tabID, box: &box, c: c}
	box = ui.Box().Key(fmt.Sprintf("browser-surface-%d", tabID)).
		Style(
			style.Width(style.Fill),
			style.Height(style.Fill),
			style.Grow(1),
			style.MinWidth(0),
			style.MinHeight(0),
			style.Overflow(style.Clip),
			style.Dynamic(func() style.Attr {
				curP := pal()
				if hub != nil {
					_ = hub.cursorRevSig().Get()
				}
				builtCursor := mapBrowserCursor(hub.cursorFor(tabID, tab.Snapshot.Cursor))
				hub.recordBuiltCursor(builtCursor)
				return style.Of(style.Background(curP.Surface), style.Cursor(builtCursor))
			}),
		).TextClient(tc).FocusRing(false)

	box.OnPointer(func(ev ui.PointerEvent) {
		if hub == nil || tabID == 0 {
			return
		}
		mods := mapBrowserMods(ev.Mods)
		switch ev.Kind {
		case ui.PointerPress:
			box.Focus()
			hub.setIMECaret(tabID, ev.X, ev.Y)
			if hub.consumeIMEComposing(tabID) {
				hub.send(browser.HostMsg{
					Type:  "ime",
					TabID: tabID,
				})
			}
			clicks := uint32(max(ev.Clicks, 1))
			hub.send(browser.HostMsg{
				Type:   "mouse_button",
				TabID:  tabID,
				X:      ev.X,
				Y:      ev.Y,
				Button: mapPointerButton(ev.Button),
				Up:     false,
				Clicks: clicks,
				Mods:   mods,
			})
		case ui.PointerMove:
			hub.send(browser.HostMsg{
				Type:  "mouse_move",
				TabID: tabID,
				X:     ev.X,
				Y:     ev.Y,
				Mods:  mods,
			})
		case ui.PointerRelease, ui.PointerCancel:
			clicks := uint32(max(ev.Clicks, 1))
			hub.send(browser.HostMsg{
				Type:   "mouse_button",
				TabID:  tabID,
				X:      ev.X,
				Y:      ev.Y,
				Button: mapPointerButton(ev.Button),
				Up:     true,
				Clicks: clicks,
				Mods:   mods,
			})
		}
	})

	box.OnPointerMove(func(x, y float32) {
		if hub == nil || tabID == 0 {
			return
		}
		hub.send(browser.HostMsg{
			Type:  "mouse_move",
			TabID: tabID,
			X:     x,
			Y:     y,
			Mods:  mapBrowserMods(c.Modifiers()),
		})
	})

	box.OnScroll(func(ev ui.ScrollEvent) bool {
		if hub == nil || tabID == 0 {
			return false
		}
		if ev.Mods&ui.Cmd != 0 && ev.DY != 0 {
			if hooks.onZoom != nil {
				if ev.DY < 0 {
					hooks.onZoom(1)
				} else {
					hooks.onZoom(-1)
				}
			}
			return true
		}
		hub.send(browser.HostMsg{
			Type:    "wheel",
			TabID:   tabID,
			X:       ev.X,
			Y:       ev.Y,
			DX:      -ev.DX,
			DY:      -ev.DY,
			Precise: ev.Precise,
			Mods:    mapBrowserMods(ev.Mods),
		})
		return true
	})

	box.OnPinch(func(ev ui.Pinch) {
		if hooks.onZoom != nil {
			if ev.Scale > 1.01 {
				hooks.onZoom(1)
			} else if ev.Scale < 0.99 {
				hooks.onZoom(-1)
			}
		}
	})

	box.OnKey(func(ev ui.KeyEvent) bool {
		if hub == nil || tabID == 0 {
			return false
		}
		if hub.isIMEComposing(tabID) && ev.Mods&(ui.Cmd|ui.Ctrl) == 0 {
			// While the OS IME is actively composing, keep plain keys (e.g.
			// Enter/Backspace/Escape/Arrows) out of CEF and Kephal global
			// shortcuts so the IME owns candidate navigation & cancellation.
			return true
		}
		mods := mapBrowserMods(ev.Mods)
		primary := ev.Mods&(ui.Cmd|ui.Ctrl) != 0 && ev.Mods&ui.Alt == 0
		switch {
		case ev.Key == ui.KeyF5:
			if hooks.onReload != nil {
				hooks.onReload(ev.Mods&(ui.Ctrl|ui.Shift) != 0)
				return true
			}
		case ev.Key == ui.KeyBack || (ev.Mods&ui.Alt != 0 && ev.Key == ui.KeyLeft):
			if hooks.onBack != nil {
				hooks.onBack()
				return true
			}
		case ev.Key == ui.KeyForward || (ev.Mods&ui.Alt != 0 && ev.Key == ui.KeyRight):
			if hooks.onForward != nil {
				hooks.onForward()
				return true
			}
		case ev.Key == ui.KeyEscape && hooks.onEscape != nil && hooks.onEscape():
			return true
		case ev.Key == ui.KeyF11 && hooks.onFullscreen != nil:
			hooks.onFullscreen()
			return true
		case ev.Key == ui.KeyF12 && hooks.onDevTools != nil:
			hooks.onDevTools()
			return true
		case primary && ev.Key == ui.KeyP && hooks.onPrint != nil:
			hooks.onPrint()
			return true
		case primary && ev.Mods&ui.Shift != 0 && ev.Key == ui.KeyT && hooks.onReopenTab != nil:
			hooks.onReopenTab()
			return true
		case primary && ev.Key == ui.KeyD && hooks.onBookmark != nil:
			hooks.onBookmark()
			return true
		case primary && ev.Key == ui.KeyH && hooks.onLibrary != nil:
			hooks.onLibrary("history")
			return true
		case primary && ev.Key == ui.KeyJ && hooks.onLibrary != nil:
			hooks.onLibrary("downloads")
			return true
		case primary && ev.Mods&ui.Shift != 0 && ev.Key == ui.KeyN:
			if hooks.onNewPrivateTab != nil {
				hooks.onNewPrivateTab()
				return true
			}
		case primary && ev.Key == ui.KeyT:
			if hooks.onNewTab != nil {
				hooks.onNewTab()
				return true
			}
		case primary && ev.Key == ui.KeyW:
			if hooks.onCloseTab != nil {
				hooks.onCloseTab()
				return true
			}
		case primary && ev.Key == ui.KeyR:
			if hooks.onReload != nil {
				hooks.onReload(ev.Mods&ui.Shift != 0)
				return true
			}
		case primary && ev.Key == ui.KeyF:
			if hooks.onToggleFind != nil {
				hooks.onToggleFind()
				return true
			}
		case primary && ev.Key == ui.Key0:
			if hooks.onZoom != nil {
				hooks.onZoom(0)
				return true
			}
		case primary && ev.Key == ui.KeyEqual:
			if hooks.onZoom != nil {
				hooks.onZoom(1)
				return true
			}
		case primary && ev.Key == ui.KeyMinus:
			if hooks.onZoom != nil {
				hooks.onZoom(-1)
				return true
			}
		}
		msg := browser.HostMsg{Type: "key", TabID: tabID, Down: true, Repeat: ev.Repeat, Mods: mods}
		msg.Named = mapBrowserNamedKey(ev.Key)
		if msg.Named == "" {
			msg.Named = mapBrowserModifierKey(ev.Code)
		}
		if msg.Named == "" {
			msg.Text = keyASCIIHint(ev.Key)
			msg.Physical = keyASCIIHint(ev.Physical)
			if msg.Text == "" {
				msg.Text = msg.Physical
			}
			if msg.Text == "" {
				return false
			}
			// The OS delivers the layout's text separately via TextClient.InsertText.
			msg.Raw = true
		}
		hub.sendKeyDown(tabID, ev, msg)
		return true
	})

	buildGen := hub.nextBuildGen(tabID)
	freshBuild := true
	box.Draw(func(painter *ui.Painter, r ui.Rect) {
		if hub == nil {
			return
		}
		// Ignore draw callbacks invoked on MyGo transition exit ghosts from an
		// earlier frame so a leaving copy can never overwrite surfaceRect or
		// send stale viewport dimensions back to CEF.
		if !hub.isCurrentBuildGen(tabID, buildGen) {
			return
		}
		inFullBuild := freshBuild
		freshBuild = false
		canDeferRebuild := s != nil && s.win != nil
		hub.recordSurfaceBox(tabID, r)
		keepAnimating, needViewRebuild := hub.drainForDrawMode(tabID, inFullBuild, canDeferRebuild)
		if keepAnimating {
			hub.schedulePaint(painter, tabID)
		}
		if needViewRebuild && s != nil {
			if !s.postSafe(hub.flushPendingFramesMain) {
				hub.drainPendingFrames()
			}
		}
		scale := painter.Scale()
		if scale <= 0 {
			scale = 1
		}
		if hub.sendResize(tabID, r.W, r.H, scale) {
			painter.RepaintAfter(browserResizeRetry)
		}
		if tex := hub.textures[tabID]; tex != nil {
			w, h := ui.ImageSize(tex)
			if _, _, matched := computeBrowserSurfacePaint(int(w), int(h), hub.frameScales[tabID], r.W, r.H, scale); !matched {
				if nextRetry := hub.retryResizeIfStale(tabID, r.W, r.H, scale); nextRetry > 0 {
					painter.RepaintAfter(nextRetry)
				}
			}
			return
		}
		bmp, frameScale := hub.bitmapWithScale(tabID)
		if bmp == nil {
			return
		}
		bw, bh := bmp.Size()
		if bw <= 0 || bh <= 0 {
			return
		}
		src, dst, matched := computeBrowserSurfacePaint(bw, bh, frameScale, r.W, r.H, scale)
		if !matched {
			if nextRetry := hub.retryResizeIfStale(tabID, r.W, r.H, scale); nextRetry > 0 {
				painter.RepaintAfter(nextRetry)
			}
		}
		if src.W <= 0 || src.H <= 0 || dst.W <= 0 || dst.H <= 0 {
			return
		}
		painter.ImageRegion(
			bmp,
			src,
			ui.Rect{X: r.X + dst.X, Y: r.Y + dst.Y, W: dst.W, H: dst.H},
			ui.ImageOptions{},
		)
	})

	if hub != nil {
		ui.Effect(func() {
			_ = hub.frameRevSig().Get()
			box.Repaint()
		})
	}

	box.Children(func() {
		ui.Show(func() bool {
			if hub == nil {
				return false
			}
			_ = hub.frameRevSig().Get()
			return hub.textures[tabID] != nil
		}, func() {
			ui.Image(func() ui.ImageSource {
				if hub == nil {
					return nil
				}
				_ = hub.frameRevSig().Get()
				return hub.textures[tabID]
			}).Fit(ui.FillBox).Key("browser-gpu-frame").
				Style(style.Position(style.Absolute), style.Left(0), style.Top(0), style.Right(0), style.Bottom(0)).
				IgnoreInput(true)
		})
	})
}

func (h *browserSurfaceHub) schedulePaint(painter *ui.Painter, tabID uint64) {
	now := h.now()
	h.mu.Lock()
	driven := h.requestPaint != nil && h.textures[tabID] != nil
	queued := len(h.pendingFrames[tabID]) > 0
	held := h.heldForPace
	h.heldForPace = false
	fps := h.frameRate
	waitOnPace := false
	if driven && held && queued {
		period := h.targetFramePeriodLocked()
		elapsed := now.Sub(h.lastPresentAt)
		if period > 0 && !h.lastPresentAt.IsZero() && elapsed < period*2/3 {
			lead := min(500*time.Microsecond, period/8)
			h.waitForFrame = true
			h.armPaceTimerLocked(tabID, period-elapsed-lead)
			waitOnPace = true
		}
	}
	if !waitOnPace {
		h.waitForFrame = driven && !queued
	}
	h.mu.Unlock()
	if !driven || (queued && !waitOnPace) {
		// A queued texture is already ready. Pace presentation to the target
		// CEF frame rate so ultra-high refresh displays (e.g. 500 Hz) drain
		// 250 Hz frames on every 2nd VBlank instead of 2 ms apart followed by
		// a 6 ms gap. When fps == displayHz, AnimationFrameRate draws 1:1.
		if fps > 0 {
			painter.AnimationFrameRate(float32(fps))
		} else {
			painter.AnimationFrame()
		}
		return
	}
	// Either the queue is empty (waiting for CEF) or a bunched frame is held
	// until its paceTimer fires at the next target beat. Only arm an idle
	// deadline here. An empty D3D11 repaint can defer the next real frame by a
	// 60 Hz interval, even on a much faster display.
	painter.RepaintAfter(browserRepaintBurstWindow)
}

func mapBrowserMods(m ui.Modifiers) uint8 {
	var out uint8
	if m&ui.Shift != 0 {
		out |= browser.ModShift
	}
	if m&ui.Ctrl != 0 {
		out |= browser.ModCtrl
	}
	if m&ui.Alt != 0 {
		out |= browser.ModAlt
	}
	if m&ui.Super != 0 {
		out |= browser.ModCmd
	}
	return out
}

func mapPointerButton(btn int) browser.PointerBtn {
	switch btn {
	case 1:
		return browser.PointerSecondary
	case 2:
		return browser.PointerMiddle
	default:
		return browser.PointerPrimary
	}
}

func mapBrowserCursor(cur browser.CursorKind) style.CursorShape {
	switch cur {
	case browser.CursorPointer:
		return style.CursorPointer
	case browser.CursorText:
		return style.CursorText
	case browser.CursorCrosshair:
		return style.CursorCrosshair
	case browser.CursorResizeColumn:
		return style.CursorResizeColumn
	case browser.CursorResizeRow:
		return style.CursorResizeRow
	case browser.CursorGrab:
		return style.CursorGrab
	case browser.CursorGrabbing:
		return style.CursorGrabbing
	case browser.CursorNotAllowed:
		return style.CursorNotAllowed
	case browser.CursorMove:
		return style.CursorMove
	default:
		return style.CursorDefault
	}
}

func mapBrowserNamedKey(k ui.Key) string {
	switch k {
	case ui.KeyEnter:
		return "Enter"
	case ui.KeyBackspace:
		return "Backspace"
	case ui.KeyDelete:
		return "Delete"
	case ui.KeyTab:
		return "Tab"
	case ui.KeyEscape:
		return "Escape"
	case ui.KeyLeft:
		return "ArrowLeft"
	case ui.KeyRight:
		return "ArrowRight"
	case ui.KeyUp:
		return "ArrowUp"
	case ui.KeyDown:
		return "ArrowDown"
	case ui.KeyHome:
		return "Home"
	case ui.KeyEnd:
		return "End"
	case ui.KeyPageUp:
		return "PageUp"
	case ui.KeyPageDown:
		return "PageDown"
	case ui.KeyF1:
		return "F1"
	case ui.KeyF2:
		return "F2"
	case ui.KeyF3:
		return "F3"
	case ui.KeyF4:
		return "F4"
	case ui.KeyF5:
		return "F5"
	case ui.KeyF6:
		return "F6"
	case ui.KeyF7:
		return "F7"
	case ui.KeyF8:
		return "F8"
	case ui.KeyF9:
		return "F9"
	case ui.KeyF10:
		return "F10"
	case ui.KeyF11:
		return "F11"
	case ui.KeyF12:
		return "F12"
	default:
		return ""
	}
}

func keyASCIIHint(k ui.Key) string {
	if k >= ui.KeyA && k <= ui.KeyZ {
		return string(rune('a' + (k - ui.KeyA)))
	}
	if k >= ui.Key0 && k <= ui.Key9 {
		return string(rune('0' + (k - ui.Key0)))
	}
	switch k {
	case ui.KeySpace:
		return " "
	case ui.KeyMinus:
		return "-"
	case ui.KeyEqual:
		return "="
	case ui.KeyBracketLeft:
		return "["
	case ui.KeyBracketRight:
		return "]"
	case ui.KeyBackslash:
		return "\\"
	case ui.KeySemicolon:
		return ";"
	case ui.KeyQuote:
		return "'"
	case ui.KeyBackquote:
		return "`"
	case ui.KeyComma:
		return ","
	case ui.KeyPeriod:
		return "."
	case ui.KeySlash:
		return "/"
	}
	return ""
}

func mapBrowserModifierKey(code ui.KeyCode) string {
	switch code {
	case ui.CodeShiftLeft:
		return "ShiftLeft"
	case ui.CodeShiftRight:
		return "ShiftRight"
	case ui.CodeControlLeft:
		return "ControlLeft"
	case ui.CodeControlRight:
		return "ControlRight"
	case ui.CodeAltLeft:
		return "AltLeft"
	case ui.CodeAltRight:
		return "AltRight"
	case ui.CodeSuperLeft:
		return "MetaLeft"
	case ui.CodeSuperRight:
		return "MetaRight"
	}
	return ""
}
