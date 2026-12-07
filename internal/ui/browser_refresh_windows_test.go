//go:build windows

package ui

import (
	"image"
	"testing"
	"time"
	"unsafe"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/browser"
)

func TestWindowsMonitorStructsAndInPlaceTexture(t *testing.T) {
	if got := unsafe.Sizeof(uiMonitorInfoExW{}); got != 104 {
		t.Fatalf("expected MONITORINFOEXW size 104, got %d", got)
	}
	if got := unsafe.Sizeof(uiDevModeW{}); got != 220 {
		t.Fatalf("expected DEVMODEW size 220, got %d", got)
	}
	if hz := browserDisplayRefreshRate(0); hz < 60 || hz > 250 {
		t.Fatalf("unexpected monitor refresh rate: %d", hz)
	}

	src1, inPlace := updateBrowserTexture(nil, browser.TextureFrame{Handle: 1, ID: 10, Width: 800, Height: 600})
	if src1 == nil || inPlace {
		t.Fatalf("expected initial texture update inPlace=false, got src=%v inPlace=%v", src1 != nil, inPlace)
	}
	src2, inPlace := updateBrowserTexture(src1, browser.TextureFrame{Handle: 2, ID: 11, Width: 800, Height: 600})
	if src2 != src1 || !inPlace {
		t.Fatalf("expected same-size texture update inPlace=true reusing SharedBGRA, got same=%v inPlace=%v", src2 == src1, inPlace)
	}
	src3, inPlace := updateBrowserTexture(src2, browser.TextureFrame{Handle: 3, ID: 12, Width: 1024, Height: 768})
	if src3 != src2 || inPlace {
		t.Fatalf("expected resized texture update inPlace=false, got same=%v inPlace=%v", src3 == src2, inPlace)
	}
}

func TestBrowserTextureArrivalWakesParkedPaint(t *testing.T) {
	h := newBrowserSurfaceHub()
	h.setVisibleTab(7)
	wakes := 0
	h.requestPaint = func() { wakes++ }
	texture := browser.TextureFrame{Handle: 1, ID: 1, Width: 10, Height: 10}
	h.updateTextureMain(7, pendingSurfaceFrame{texture: texture})
	h.repaintUntil = time.Now().Add(browserRepaintBurstWindow)
	view := ui.NewTester(func() {
		ui.Box().Style(s.Width(s.Fill), s.Height(s.Fill)).Draw(func(p *ui.Painter, _ ui.Rect) {
			if active, _ := h.drainForDraw(7); active {
				h.schedulePaint(p, 7)
			}
		})
	}, 40, 40)
	view.Frame()
	post := func(func()) bool {
		t.Fatal("frame arrival scheduled a full view rebuild")
		return false
	}
	h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{texture: texture}, post)
	h.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{texture: texture}, post)
	if wakes != 1 {
		t.Fatalf("two arrivals before paint requested %d paints, want 1", wakes)
	}
	view.Frame()
	view.Frame()
	// Switching to software changes the scene's image source. Wake the
	// parked texture with one full rebuild before drawing the bitmap.
	var flush func()
	h.enqueueFrame(7, 1, image.NewRGBA(image.Rect(0, 0, 10, 10)), nil, func(fn func()) bool {
		flush = fn
		return true
	})
	if flush == nil || wakes != 1 {
		t.Fatalf("the first software frame did not schedule an atomic rebuild (wakes=%d)", wakes)
	}
	flush()
	view.Frame()
	if h.bitmap(7) == nil || h.waitForFrame {
		t.Fatal("software frames did not resume normal bitmap repainting")
	}
}
