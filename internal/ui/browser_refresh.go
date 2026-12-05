package ui

import (
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/kephalimage"
)

func (h *browserSurfaceHub) windowContent(view mygo.Content) mygo.Content {
	return kephalimage.FrameContent{
		Content: view,
		OnAttach: func(host kephalimage.FrameHost) {
			h.mu.Lock()
			h.requestPaint = host.RequestPaint
			h.setNativeCursor = host.SetCursor
			h.setNativeCursorNow = host.SetCursorNow
			h.getSurfaceRefreshRate = host.RefreshRate
			h.mu.Unlock()
		},
		OnEvent: func(ev kephalimage.SurfaceEvent) bool {
			return h.handleFastSurfaceEvent(browserSurfaceInputEvent{
				kind:     browserFastEventKind(ev.Kind),
				x:        ev.X,
				y:        ev.Y,
				dx:       ev.DX,
				dy:       ev.DY,
				precise:  ev.Precise,
				momentum: ev.Momentum,
				button:   ev.Button,
				mods:     ui.Modifiers(ev.Mods),
			})
		},
	}
}

func (h *browserSurfaceHub) trackDisplay(win *mygo.Window) {
	update := func() { h.setFrameRate(h.platformDisplayRefreshRate(win)) }
	update()
	win.OnMove(update)
	off := mygo.Screen.OnDisplaysChanged(update)
	win.OnClosed(off)
}

// targetBrowserFrameRate picks an OSR frame rate matching displayHz cleanly.
// For displays up to 250 Hz it runs 1:1 with display VBlanks. For ultra-high
// refresh displays (>250 Hz, e.g. 360/480/500 Hz) it chooses the largest whole
// divisor <= 250 Hz (e.g. 500 -> 250, 480 -> 240, 360 -> 180) so frames land
// on an exact integer number of VBlanks without beat-frequency judder.
func targetBrowserFrameRate(displayHz int32) int32 {
	if displayHz < 60 {
		return 60
	}
	const maxTargetHz = 250
	if displayHz <= maxTargetHz {
		return displayHz
	}
	for div := int32(2); div <= 8; div++ {
		if rate := displayHz / div; rate <= maxTargetHz {
			if rate < 60 {
				return 60
			}
			return rate
		}
	}
	return maxTargetHz
}
