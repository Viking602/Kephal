package ui

import (
	"encoding/json"
	"math"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"kephal/internal/browser"
	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestBrowserSurfaceReconnectsWhenWorkspaceReopens(t *testing.T) {
	socket := browser.EngineSocketPath(t.TempDir())
	if err := os.MkdirAll(filepath.Dir(socket), 0700); err != nil {
		t.Fatal(err)
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	acceptSurface := func() *net.UnixConn {
		t.Helper()
		if err := listener.SetDeadline(time.Now().Add(2 * time.Second)); err != nil {
			t.Fatal(err)
		}
		peer, err := listener.AcceptUnix()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { peer.Close() })
		if err := peer.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
			t.Fatal(err)
		}
		var hello browser.HostMsg
		if err := json.NewDecoder(peer).Decode(&hello); err != nil {
			t.Fatal(err)
		}
		if hello.Type != "hello" || hello.Role != "surface" {
			t.Fatalf("expected surface hello, got %+v", hello)
		}
		return peer
	}

	hub := newBrowserSurfaceHub()
	defer hub.close()
	const tabID = 7
	hub.setVisibleTab(tabID)
	connectionEvents := make(chan struct{}, 2)
	hub.syncConnect(t.Context(), socket, true, func(func()) bool {
		connectionEvents <- struct{}{}
		return true
	})
	waitForConnectionEvent := func() {
		t.Helper()
		select {
		case <-connectionEvents:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for surface connection event")
		}
	}
	peer := acceptSurface()
	waitForConnectionEvent()
	hub.setVisibleTab(0)
	if err := peer.Close(); err != nil {
		t.Fatal(err)
	}
	waitForConnectionEvent()

	s := &desktop{connected: true, ctx: t.Context(), browserSurface: hub}
	thread := domain.Thread{ID: "thread"}
	v := &browserView{
		loaded:       true,
		lastThreadID: thread.ID,
		engine:       browser.ConnectInfo{Status: browser.EngineReady, SocketPath: socket},
	}
	s.ensureBrowserSynced(thread, v)
	acceptSurface()
}

func TestTargetBrowserFrameRate(t *testing.T) {
	cases := map[int32]int32{
		0:   60,
		59:  60,
		60:  60,
		120: 120,
		144: 144,
		165: 165,
		240: 240,
		250: 250,
		280: 140,
		300: 150,
		360: 180,
		480: 240,
		500: 250,
		540: 180,
	}
	for in, want := range cases {
		if got := targetBrowserFrameRate(in); got != want {
			t.Errorf("targetBrowserFrameRate(%d) = %d, want %d", in, got, want)
		}
	}
}

func TestBrowserFastInputAndCursorBypass(t *testing.T) {
	h := newBrowserSurfaceHub()
	h.setVisibleTab(7)
	h.setFastInputState(7)
	h.recordSurfaceBox(7, ui.Rect{X: 100, Y: 50, W: 800, H: 600})
	h.recordBuiltCursor(style.CursorDefault)

	var sent []browser.HostMsg
	h.sendHook = func(msg browser.HostMsg) { sent = append(sent, msg) }

	var asyncCursors, syncCursors []style.CursorShape
	h.setNativeCursor = func(c uint8) { asyncCursors = append(asyncCursors, style.CursorShape(c)) }
	h.setNativeCursorNow = func(c uint8) { syncCursors = append(syncCursors, style.CursorShape(c)) }

	// 1. Wheel inside unoccluded browser bypasses MyGo runtime and sends local coords.
	if !h.handleFastSurfaceEvent(browserSurfaceInputEvent{
		kind:    fastEventPointerScroll,
		x:       250,
		y:       150,
		dx:      0,
		dy:      99,
		precise: false,
	}) {
		t.Fatal("expected wheel inside browser surface to be handled on zero-rebuild fast path")
	}
	if len(sent) != 1 || sent[0].Type != "wheel" || sent[0].TabID != 7 || sent[0].X != 150 || sent[0].Y != 100 || sent[0].DY != -99 || sent[0].Precise {
		t.Fatalf("unexpected fast wheel message: %+v", sent)
	}

	// 2. Cmd+Wheel must NOT be bypassed so browser zoom shortcut runs in HandleInput.
	if h.handleFastSurfaceEvent(browserSurfaceInputEvent{
		kind: fastEventPointerScroll,
		x:    250,
		y:    150,
		dy:   -99,
		mods: ui.Cmd,
	}) {
		t.Fatal("Cmd+Wheel must pass through to MyGo zoom handler")
	}

	// 3. Cursor update while pointer is inside surface updates OS cursor without view rebuild.
	if needRebuild := h.handleCursorUpdate(7, browser.CursorPointer); needRebuild {
		t.Fatal("OnCursor inside fast surface must not request a full s.view() rebuild")
	}
	if len(asyncCursors) != 1 || asyncCursors[0] != style.CursorPointer {
		t.Fatalf("expected native cursor Pointer, got %v", asyncCursors)
	}

	// 4. Interior pointer move (already inside) bypasses MyGo and forwards mouse_move.
	if !h.handleFastSurfaceEvent(browserSurfaceInputEvent{kind: fastEventPointerMove, x: 260, y: 160}) {
		t.Fatal("expected interior PointerMove to be handled on zero-rebuild fast path")
	}
	if len(sent) != 2 || sent[1].Type != "mouse_move" || sent[1].X != 160 || sent[1].Y != 110 {
		t.Fatalf("unexpected fast mouse_move message: %+v", sent[1])
	}

	// 5. Leaving browser passes through to MyGo AND restores native cursor to match rt.cursor.
	if h.handleFastSurfaceEvent(browserSurfaceInputEvent{kind: fastEventPointerMove, x: 20, y: 20}) {
		t.Fatal("PointerMove leaving browser must pass through to MyGo")
	}
	if len(syncCursors) != 1 || syncCursors[0] != style.CursorDefault {
		t.Fatalf("expected sync cursor restore to Default on leave, got %v", syncCursors)
	}

	// 6. Entering browser passes through ONCE so MyGo clears outside hover, and syncs cached CEF cursor.
	if h.handleFastSurfaceEvent(browserSurfaceInputEvent{kind: fastEventPointerMove, x: 200, y: 120}) {
		t.Fatal("first PointerMove entering browser must pass through to MyGo once")
	}
	if len(asyncCursors) != 2 || asyncCursors[1] != style.CursorPointer {
		t.Fatalf("expected entry to re-apply cached CEF cursor Pointer, got %v", asyncCursors)
	}

	// 7. When an overlay disables fast input, wheel must pass through to MyGo.
	h.setFastInputState(0)
	if h.handleFastSurfaceEvent(browserSurfaceInputEvent{kind: fastEventPointerScroll, x: 250, y: 150, dy: 99}) {
		t.Fatal("wheel must pass through when fastInputTab is 0 (overlay open)")
	}
}

type fakePaceTimer struct {
	due      time.Time
	fn       func()
	canceled bool
}

func (f *fakePaceTimer) Stop() bool {
	if f.canceled {
		return false
	}
	f.canceled = true
	return true
}

func TestBrowserSurfacePacerSmoothsBunchedCEFDelivery(t *testing.T) {
	// Real CEF 158 RTX 5070 OnAcceleratedPaint inter-frame arrival traces (ms)
	// recorded during continuous smooth scrolling. Chromium's internal rAF is
	// clockwork (4.00ms @ 250Hz, 6.25ms @ 160Hz), while FrameSinkVideoCapturer
	// delivers frames in jittery pairs (e.g. 7.5ms gap followed by 0.5ms pair).
	cases := []struct {
		name           string
		displayHz      float64
		targetFPS      int32
		arrivalDTsMs   []float64
		maxBunched     int
		maxHitches     int
		maxDrops       int
		minLockedRatio float64
	}{
		{
			name:      "500Hz_display_250Hz_CEF",
			displayHz: 500,
			targetFPS: 250,
			arrivalDTsMs: []float64{
				7.0, 2.9, 1.5, 4.8, 7.5, 4.5, 2.0, 6.0, 0.5, 2.0,
				8.3, 3.5, 1.3, 4.6, 7.5, 3.5, 0.5, 4.0, 7.5, 3.5,
				4.5, 1.0, 3.5, 4.0, 3.5, 8.0, 0.5, 4.0, 7.5, 0.5,
				6.5, 1.0, 6.5, 0.9, 6.6, 1.0, 4.0, 4.0, 7.2, 0.8,
			},
			maxBunched:     0,
			maxHitches:     2,
			maxDrops:       0,
			minLockedRatio: 0.80,
		},
		{
			name:      "160Hz_display_160Hz_CEF",
			displayHz: 160,
			targetFPS: 160,
			arrivalDTsMs: []float64{
				5.5, 10.0, 0.5, 5.0, 9.5, 5.1, 5.0, 3.5, 8.5, 12.5,
				1.0, 5.5, 6.0, 6.5, 6.5, 9.0, 3.5, 11.5, 6.0, 6.0,
				0.5, 6.0, 7.5, 13.5, 1.0, 5.5, 6.0, 6.5, 12.0, 0.5,
			},
			maxBunched:     0,
			maxHitches:     2,
			maxDrops:       0,
			minLockedRatio: 0.85,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			oldDepth := browserFrameQueueDepth
			browserFrameQueueDepth = 0 // exercise automatic FPS-aware depth (3 for >=100 Hz)
			defer func() { browserFrameQueueDepth = oldDepth }()

			base := time.Date(2026, 11, 29, 12, 0, 0, 0, time.UTC)
			now := base
			var activeTimer *fakePaceTimer
			var nextVBlankPaint time.Time
			displayPeriod := time.Duration(float64(time.Second) / tc.displayHz)
			targetPeriod := time.Second / time.Duration(tc.targetFPS)
			paceEvery := max(1, int(tc.displayHz/float64(tc.targetFPS)+0.05))
			nextVBlankAfter := func(at time.Time) time.Time {
				elapsed := at.Sub(base)
				idx := int64(math.Ceil(float64(elapsed)/float64(displayPeriod) - 1e-9))
				return base.Add(time.Duration(idx) * displayPeriod)
			}

			h := newBrowserSurfaceHub()
			h.updateTextureFn = mockBrowserTextureUpdater
			h.nowFn = func() time.Time { return now }
			h.afterFunc = func(d time.Duration, fn func()) paceTimerHandle {
				ft := &fakePaceTimer{due: now.Add(d), fn: fn}
				activeTimer = ft
				return ft
			}
			h.setVisibleTab(7)
			h.setFrameRate(tc.targetFPS)

			// Seed initial texture so the surface is in the driven GPU fast path.
			var flushQ []func()
			post := func(fn func()) bool {
				flushQ = append(flushQ, fn)
				return true
			}
			h.requestPaint = func() {
				vb := nextVBlankAfter(now)
				if nextVBlankPaint.IsZero() || vb.Before(nextVBlankPaint) {
					nextVBlankPaint = vb
				}
			}

			var presentedAt []time.Time
			var dropped int
			presentedSet := make(map[uint64]bool)
			// Frame 0 wakes the viewport from idle (0ms start latency).
			h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
				texture: browser.TextureFrame{Handle: 1, ID: 1, Width: 10, Height: 10},
			}, post)
			if len(flushQ) != 1 {
				t.Fatalf("expected wake-up flush, got %d", len(flushQ))
			}
			flushQ[0]()
			flushQ = nil
			// Initial Draw arms the repaint burst & sets waitForFrame=true.
			runDraw := func() {
				h.mu.Lock()
				var peekID uint64
				beforeLen := len(h.pendingFrames[7])
				if beforeLen > 0 {
					peekID = h.pendingFrames[7][0].texture.ID
				}
				h.mu.Unlock()
				keep, _ := h.drainForDraw(7)
				h.mu.Lock()
				afterLen := len(h.pendingFrames[7])
				h.mu.Unlock()
				if beforeLen > 0 && afterLen < beforeLen {
					presentedSet[peekID] = true
					presentedAt = append(presentedAt, now)
				}
				if !keep {
					nextVBlankPaint = time.Time{}
					return
				}
				h.mu.Lock()
				queued := len(h.pendingFrames[7]) > 0
				held := h.heldForPace
				h.heldForPace = false
				waitOnPace := false
				if held && queued {
					elapsed := now.Sub(h.lastPresentAt)
					if elapsed < targetPeriod*2/3 {
						lead := min(500*time.Microsecond, targetPeriod/8)
						h.waitForFrame = true
						h.armPaceTimerLocked(7, targetPeriod-elapsed-lead)
						waitOnPace = true
					}
				}
				if !waitOnPace {
					h.waitForFrame = !queued
				}
				h.mu.Unlock()
				if queued && !waitOnPace {
					// Mirrors MyGo's Painter.AnimationFrameRate(fps): next beat is paceEvery VBlanks later.
					nextVBlankPaint = now.Add(time.Duration(paceEvery) * displayPeriod)
				} else {
					nextVBlankPaint = time.Time{}
				}
			}
			runDraw()

			// Build arrival schedule for frames 2..N.
			arrivals := make([]time.Time, len(tc.arrivalDTsMs))
			cur := base
			for i, dtMs := range tc.arrivalDTsMs {
				cur = cur.Add(time.Duration(dtMs * float64(time.Millisecond)))
				arrivals[i] = cur
			}
			nextArr := 0

			// Discrete-event loop advancing virtual time to the earliest of:
			// next CEF frame arrival, active paceTimer firing, or scheduled VBlank Draw.
			for nextArr < len(arrivals) || !nextVBlankPaint.IsZero() || (activeTimer != nil && !activeTimer.canceled) {
				var earliest time.Time
				kind := ""
				if nextArr < len(arrivals) {
					earliest = arrivals[nextArr]
					kind = "arrive"
				}
				if activeTimer != nil && !activeTimer.canceled && (earliest.IsZero() || activeTimer.due.Before(earliest)) {
					earliest = activeTimer.due
					kind = "timer"
				}
				if !nextVBlankPaint.IsZero() && (earliest.IsZero() || nextVBlankPaint.Before(earliest)) {
					earliest = nextVBlankPaint
					kind = "draw"
				}
				if kind == "" {
					break
				}
				now = earliest
				switch kind {
				case "arrive":
					id := uint64(nextArr + 2)
					nextArr++
					h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
						texture: browser.TextureFrame{Handle: uintptr(id), ID: id, Width: 10, Height: 10},
						recycle: func() {
							if !presentedSet[id] {
								dropped++
							}
						},
					}, func(func()) bool {
						t.Fatalf("unexpected full view rebuild during active scroll burst at frame %d", id)
						return false
					})
				case "timer":
					ft := activeTimer
					activeTimer = nil
					ft.fn()
				case "draw":
					nextVBlankPaint = time.Time{}
					runDraw()
				}
			}

			if len(presentedAt) < len(tc.arrivalDTsMs)-1 {
				t.Fatalf("expected nearly all frames presented, got %d of %d", len(presentedAt), len(tc.arrivalDTsMs))
			}

			var bunched, hitches, locked int
			var dtsMs []float64
			targetMs := float64(targetPeriod) / float64(time.Millisecond)
			for i := 1; i < len(presentedAt); i++ {
				dtMs := float64(presentedAt[i].Sub(presentedAt[i-1])) / float64(time.Millisecond)
				dtsMs = append(dtsMs, dtMs)
				if dtMs < targetMs*0.75 {
					bunched++
				}
				if dtMs > targetMs*1.75 {
					hitches++
				}
				if math.Abs(dtMs-targetMs) <= 0.15 {
					locked++
				}
			}
			lockedRatio := float64(locked) / float64(len(dtsMs))
			t.Logf("[%s] presented=%d dropped=%d bunched(<0.75x)=%d hitches(>1.75x)=%d locked=%.1f%% dtsMs=%.1v",
				tc.name, len(presentedAt), dropped, bunched, hitches, lockedRatio*100, dtsMs)

			if bunched > tc.maxBunched {
				t.Errorf("bunched early presentations = %d, want <= %d (dts=%v)", bunched, tc.maxBunched, dtsMs)
			}
			if hitches > tc.maxHitches {
				t.Errorf("hitches = %d, want <= %d (dts=%v)", hitches, tc.maxHitches, dtsMs)
			}
			if dropped > tc.maxDrops {
				t.Errorf("dropped frames = %d, want <= %d", dropped, tc.maxDrops)
			}
			if lockedRatio < tc.minLockedRatio {
				t.Errorf("locked ratio = %.1f%%, want >= %.1f%% (dts=%v)", lockedRatio*100, tc.minLockedRatio*100, dtsMs)
			}
		})
	}
}

func TestBrowserSurfacePacerHoldsEarlyRepaintAndSettlesIdle(t *testing.T) {
	base := time.Date(2026, 11, 29, 12, 0, 0, 0, time.UTC)
	now := base
	var activeTimer *fakePaceTimer
	wakes := 0

	h := newBrowserSurfaceHub()
	h.updateTextureFn = mockBrowserTextureUpdater
	h.nowFn = func() time.Time { return now }
	h.afterFunc = func(d time.Duration, fn func()) paceTimerHandle {
		ft := &fakePaceTimer{due: now.Add(d), fn: fn}
		activeTimer = ft
		return ft
	}
	h.requestPaint = func() { wakes++ }
	h.setVisibleTab(7)
	h.setFrameRate(250) // 4.0ms period

	var flushQ []func()
	post := func(fn func()) bool { flushQ = append(flushQ, fn); return true }
	var released []uint64
	enq := func(id uint64) {
		h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
			texture: browser.TextureFrame{Handle: uintptr(id), ID: id, Width: 10, Height: 10},
			recycle: func() { released = append(released, id) },
		}, post)
	}

	// Frame 1 wakes from idle immediately.
	enq(1)
	flushQ[0]()
	flushQ = nil
	if keep, _ := h.drainForDraw(7); !keep {
		t.Fatal("expected burst armed")
	}
	h.mu.Lock()
	h.waitForFrame = true
	h.mu.Unlock()

	// Frame 2 arrives bunched 0.5ms later: must NOT wake immediately; must arm paceTimer.
	now = base.Add(500 * time.Microsecond)
	enq(2)
	if wakes != 0 {
		t.Fatalf("bunched frame woke immediately (%d wakes), expected paceTimer hold", wakes)
	}
	if activeTimer == nil || activeTimer.canceled {
		t.Fatal("expected paceTimer armed for bunched arrival")
	}

	// Unrelated early Draw at +2.0ms (odd 500 Hz VBlank) must hold frame 2 rather than popping it early.
	now = base.Add(2 * time.Millisecond)
	keep, _ := h.drainForDraw(7)
	if !keep || len(released) != 0 {
		t.Fatalf("expected early Draw at +2ms to hold frame 2, keep=%v released=%v", keep, released)
	}

	// At +3.6ms (>= 2/3 * 4.0ms), Draw pops frame 2 right on cadence.
	now = base.Add(3600 * time.Microsecond)
	keep, _ = h.drainForDraw(7)
	if !keep || len(released) != 1 || released[0] != 1 {
		t.Fatalf("expected frame 2 presented on beat (frame 1 released), keep=%v released=%v", keep, released)
	}

	// After the burst window expires with empty queue, hub disarms and clears timers/phase cleanly.
	now = base.Add(browserRepaintBurstWindow + 10*time.Millisecond)
	keep, _ = h.drainForDraw(7)
	if keep || h.repaintArmed || h.paceArmed || !h.lastPresentAt.IsZero() {
		t.Fatalf("expected clean idle settle, keep=%v armed=%v paceArmed=%v lastPresent=%v",
			keep, h.repaintArmed, h.paceArmed, h.lastPresentAt)
	}
}
