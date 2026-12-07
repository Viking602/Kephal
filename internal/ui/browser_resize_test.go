package ui

import (
	"encoding/json"
	"image"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"kephal/internal/browser"

	"github.com/egoist/mygo/ui"
)

func mockBrowserTextureUpdater(old ui.ImageSource, frame browser.TextureFrame) (ui.ImageSource, bool) {
	inPlace := false
	if bm, ok := old.(*ui.Bitmap); ok && bm != nil {
		w, h := bm.Size()
		inPlace = w == frame.Width && h == frame.Height
	}
	return ui.NewBitmap(image.NewRGBA(image.Rect(0, 0, max(frame.Width, 1), max(frame.Height, 1)))), inPlace
}

func TestBrowserSurfaceResizeBypassesRepaintPartsAndDefersAtomicRebuild(t *testing.T) {
	now := time.Date(2026, 11, 29, 12, 0, 0, 0, time.UTC)
	h := newBrowserSurfaceHub()
	h.nowFn = func() time.Time { return now }
	h.updateTextureFn = mockBrowserTextureUpdater
	h.setVisibleTab(7)
	h.setFrameRate(120)

	paintWakes := 0
	h.requestPaint = func() { paintWakes++ }

	var flushes []func()
	post := func(fn func()) bool {
		flushes = append(flushes, fn)
		return true
	}

	// 1. Initial 1000x800 frame schedules an atomic flush before view build.
	h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
		texture: browser.TextureFrame{Handle: 1, ID: 1, Width: 1000, Height: 800},
		scale:   2,
	}, post)
	if len(flushes) != 1 {
		t.Fatalf("expected 1 wake-up flush, got %d", len(flushes))
	}
	flushes[0]()
	flushes = nil

	// Arm fast repaint burst via a full build Draw.
	keep, needRebuild := h.drainForDrawMode(7, true, true)
	if !keep || needRebuild {
		t.Fatalf("expected burst armed without rebuild, keep=%v needRebuild=%v", keep, needRebuild)
	}
	h.mu.Lock()
	h.waitForFrame = true
	h.mu.Unlock()

	// 2. Same-size frame (1000x800) stays on zero-rebuild fastRepaint path.
	now = now.Add(9 * time.Millisecond)
	h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
		texture: browser.TextureFrame{Handle: 2, ID: 2, Width: 1000, Height: 800},
		scale:   2,
	}, post)
	if len(flushes) != 0 || paintWakes != 1 {
		t.Fatalf("same-size frame should wake requestPaint without view rebuild: flushes=%d wakes=%d", len(flushes), paintWakes)
	}
	// Drain same-size frame inside repaintParts (inFullBuild=false).
	keep, needRebuild = h.drainForDrawMode(7, false, true)
	if !keep || needRebuild {
		t.Fatalf("same-size frame inside repaintParts should update in-place: keep=%v needRebuild=%v", keep, needRebuild)
	}
	h.mu.Lock()
	h.waitForFrame = true
	h.mu.Unlock()

	// 3. Resized frame (600x800) during active burst MUST bypass requestPaint
	//    and schedule an atomic postSafe(flushPendingFramesMain) so OpImage.Src
	//    never diverges from texture dimensions for 1 frame.
	now = now.Add(9 * time.Millisecond)
	h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
		texture: browser.TextureFrame{Handle: 3, ID: 3, Width: 600, Height: 800},
		scale:   2,
	}, post)
	if paintWakes != 1 {
		t.Fatalf("resized frame must not wake repaintParts directly, wakes=%d", paintWakes)
	}
	if len(flushes) != 1 {
		t.Fatalf("resized frame must schedule atomic view rebuild flush, got %d", len(flushes))
	}

	// 4. Even if an unrelated repaintParts Draw runs before flushPendingFramesMain,
	//    drainForDrawMode(inFullBuild=false) MUST NOT mutate the mounted 1000x800 texture.
	keep, needRebuild = h.drainForDrawMode(7, false, true)
	if keep {
		t.Fatalf("deferred resize inside repaintParts should pause fast loop until view rebuild")
	}
	if w, ht := ui.ImageSize(h.textures[7]); int(w) != 1000 || int(ht) != 800 {
		t.Fatalf("repaintParts mutated mounted texture size prematurely to %dx%d (want 1000x800)", int(w), int(ht))
	}
	// Flush was already queued by enqueueSurfaceFrame, so no duplicate rebuild is needed.
	if needRebuild {
		t.Fatal("expected already-queued flush not to schedule a duplicate rebuild")
	}

	// 5. Running flushPendingFramesMain applies the 600x800 texture atomically before s.view().
	flushes[0]()
	flushes = nil
	if w, ht := ui.ImageSize(h.textures[7]); int(w) != 600 || int(ht) != 800 {
		t.Fatalf("after flush expected 600x800 texture, got %dx%d", int(w), int(ht))
	}

	// 6. Switching from GPU texture to CPU bitmap during an active burst also forces atomic rebuild.
	keep, _ = h.drainForDrawMode(7, true, true)
	if !keep {
		t.Fatal("expected burst active after resize flush")
	}
	now = now.Add(9 * time.Millisecond)
	h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
		img:   image.NewRGBA(image.Rect(0, 0, 600, 800)),
		scale: 2,
	}, post)
	if len(flushes) != 1 {
		t.Fatalf("texture->bitmap switch must schedule atomic rebuild flush, got %d", len(flushes))
	}
	// RepaintParts must keep mounted texture intact until flush runs.
	h.drainForDrawMode(7, false, true)
	if h.textures[7] == nil {
		t.Fatal("repaintParts must not delete mounted GPU texture before view rebuild")
	}
	flushes[0]()
	if h.textures[7] != nil || h.bitmaps[7] == nil {
		t.Fatalf("expected atomic switch to CPU bitmap after flush: tex=%v bmp=%v", h.textures[7], h.bitmaps[7])
	}
}

func TestBrowserSurfaceRetryResizeSchedulesWakeupAndCapsRetries(t *testing.T) {
	sock := browser.EngineSocketPath(t.TempDir())
	if err := os.MkdirAll(filepath.Dir(sock), 0o700); err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(sock)
	t.Cleanup(func() { _ = os.Remove(sock) })
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: sock, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	resizes := make(chan browser.HostMsg, 16)
	go func() {
		conn, err := ln.AcceptUnix()
		if err != nil {
			return
		}
		defer conn.Close()
		dec := json.NewDecoder(conn)
		for {
			var msg browser.HostMsg
			if err := dec.Decode(&msg); err != nil {
				return
			}
			if msg.Type == "resize" {
				resizes <- msg
			}
		}
	}()

	now := time.Date(2026, 11, 29, 12, 0, 0, 0, time.UTC)
	h := newBrowserSurfaceHub()
	defer h.close()
	h.nowFn = func() time.Time { return now }

	if delay := h.retryResizeIfStale(7, 528, 1070, 2); delay != 0 {
		t.Fatalf("expected 0 delay when disconnected, got %v", delay)
	}

	sc, err := browser.DialSidecar(t.Context(), sock, "surface", browser.SidecarCallbacks{})
	if err != nil {
		t.Fatalf("DialSidecar: %v", err)
	}
	h.mu.Lock()
	h.conn = sc
	h.mu.Unlock()

	// Initial resize sends immediately.
	h.sendResize(7, 528, 1070, 2)
	select {
	case msg := <-resizes:
		if msg.WidthPt != 528 || msg.HeightPt != 1070 || msg.Scale != 2 {
			t.Fatalf("unexpected initial resize %+v", msg)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for initial resize")
	}

	// Before 250ms elapses, retryResizeIfStale returns remaining wait delay (for painter.After).
	now = now.Add(100 * time.Millisecond)
	if delay := h.retryResizeIfStale(7, 528, 1070, 2); delay != 150*time.Millisecond {
		t.Fatalf("expected 150ms remaining retry delay, got %v", delay)
	}

	// After 250ms, retryResizeIfStale re-sends resize up to 6 times and then caps at 0.
	for attempt := 1; attempt <= 6; attempt++ {
		now = now.Add(250 * time.Millisecond)
		delay := h.retryResizeIfStale(7, 528, 1070, 2)
		wantDelay := 250 * time.Millisecond
		if attempt == 6 {
			wantDelay = 0
		}
		if delay != wantDelay {
			t.Fatalf("attempt %d: delay = %v, want %v", attempt, delay, wantDelay)
		}
		select {
		case msg := <-resizes:
			if msg.WidthPt != 528 || msg.HeightPt != 1070 {
				t.Fatalf("attempt %d: unexpected retry resize %+v", attempt, msg)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("attempt %d: timed out waiting for retry resize", attempt)
		}
	}
	now = now.Add(500 * time.Millisecond)
	if delay := h.retryResizeIfStale(7, 528, 1070, 2); delay != 0 {
		t.Fatalf("expected 0 delay after retry cap, got %v", delay)
	}
}

func TestBrowserWorkspaceExpandCollapseDoesNotSpawnResizeClobberingGhost(t *testing.T) {
	s := demoDesktop()
	s.prefs.ShowWorkspace = true
	s.prefs.Main = 68
	s.prefs.Sidebar = 290
	s.prefs.ReduceMotion = false
	s.page = wsPageBrowser
	s.wsOpenTabs = []int{wsPageBrowser}
	s.browserSurface = newBrowserSurfaceHub()
	s.browserSurface.updateTextureFn = mockBrowserTextureUpdater

	th, ok := s.current()
	if !ok {
		t.Fatal("expected demo thread")
	}
	pv := s.panel(th.ID)
	pv.browser.loaded = true
	pv.browser.lastThreadID = th.ID
	pv.browser.engine = browser.ConnectInfo{Status: browser.EngineReady}
	pv.browser.activeTabID = 1
	pv.browser.tabs = []browser.TabRecord{{
		Snapshot:  browser.TabSnapshot{TabID: 1, URL: "https://example.com/", Title: "Example"},
		Residency: browser.ResidencyState{Phase: browser.PhaseActive},
	}}

	var post func(func())
	rec := ui.NewRecorder(func() {
		post = ui.Current().Post
		s.view()
	}, ui.RecorderOptions{
		Width: 1981 * 2, Height: 1225 * 2, Scale: 2, Preferences: ui.Preferences{TextScale: 1},
	})
	defer rec.Close()
	var elapsed time.Duration
	rec.Frame(elapsed, nil)
	advance := func() {
		elapsed += 16 * time.Millisecond
		rec.Frame(elapsed, nil)
	}
	for range 30 {
		advance()
	}
	dockedW := s.browserSurface.surfaceRect.W
	if dockedW < 400 || dockedW > 700 {
		t.Fatalf("unexpected initial docked browser width %.1f", dockedW)
	}

	// Expand workspace to full stage width.
	post(func() { s.setWsExpanded(true) })
	rec.Frame(elapsed, nil)
	for range 25 {
		advance()
	}
	expandedW := s.browserSurface.surfaceRect.W
	if expandedW < 1400 {
		t.Fatalf("expected expanded browser width >= 1400, got %.1f", expandedW)
	}

	// Collapse back to docked: NO exit ghost may overwrite surfaceRect back to expandedW!
	post(func() { s.setWsExpanded(false) })
	rec.Frame(elapsed, nil)
	for step := range 25 {
		advance()
		gotW := s.browserSurface.surfaceRect.W
		if gotW > dockedW+40 {
			t.Fatalf("collapse frame %d: stale exit ghost clobbered browser surface width to %.1f (want ~%.1f)",
				step, gotW, dockedW)
		}
	}
}
