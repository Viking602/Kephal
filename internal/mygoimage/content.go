package vorteximage

import (
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/internal/platform"
	"github.com/egoist/mygo/internal/surface"
)

// SurfaceEventKind classifies native surface events inspected before MyGo's
// full UI runtime router runs.
type SurfaceEventKind uint8

const (
	EventOther SurfaceEventKind = iota
	EventPointerMove
	EventPointerDown
	EventPointerUp
	EventPointerCancel
	EventPointerLeave
	EventPointerScroll
	EventSurfaceBlur
)

// SurfaceEvent is the platform-neutral subset of platform.SurfaceEvent exposed
// to Vortex's browser surface fast path.
type SurfaceEvent struct {
	Kind     SurfaceEventKind
	X, Y     float64
	DX, DY   float64
	Precise  bool
	Momentum bool
	Button   int
	Mods     uint8
}

// FrameHost exposes retained-scene paint, native cursor, and display refresh
// hooks without triggering Window.Update (full view rebuilds).
type FrameHost struct {
	RequestPaint func()
	// SetCursor posts a native cursor update to the UI thread (goroutine-safe).
	SetCursor func(cursor uint8)
	// SetCursorNow updates the native cursor synchronously (main thread only).
	SetCursorNow func(cursor uint8)
	// RefreshRate returns the display refresh rate in Hz (main thread only).
	RefreshRate func() float64
}

// FrameContent gives a shared-texture producer a way to request a paint of
// the retained scene and intercept high-frequency pointer/scroll events before
// MyGo's runtime clears its retained-paint flag (rt.redraw).
type FrameContent struct {
	mygo.Content
	OnAttach func(host FrameHost)
	OnEvent  func(ev SurfaceEvent) bool
}

func (c FrameContent) AttachContent(conn *surface.Conn) {
	// Choose platform presentation mode before MyGo creates the first renderer.
	configurePlatformPacing(conn.Surface.RefreshRate())
	c.Content.AttachContent(conn)
	if c.OnEvent != nil && conn.Event != nil {
		origEvent := conn.Event
		conn.Event = func(ev platform.SurfaceEvent) bool {
			if mapped, interesting := mapSurfaceEvent(ev); interesting && c.OnEvent(mapped) {
				return false
			}
			return origEvent(ev)
		}
	}
	if c.OnAttach != nil {
		c.OnAttach(FrameHost{
			RequestPaint: func() { conn.Post(conn.Surface.RequestFrame) },
			SetCursor: func(cur uint8) {
				conn.Post(func() { conn.Surface.SetCursor(platform.Cursor(cur)) })
			},
			SetCursorNow: func(cur uint8) {
				conn.Surface.SetCursor(platform.Cursor(cur))
			},
			RefreshRate: conn.Surface.RefreshRate,
		})
	}
}

func mapSurfaceEvent(ev platform.SurfaceEvent) (SurfaceEvent, bool) {
	var kind SurfaceEventKind
	switch ev.Kind {
	case platform.PointerMove:
		kind = EventPointerMove
	case platform.PointerDown:
		kind = EventPointerDown
	case platform.PointerUp:
		kind = EventPointerUp
	case platform.PointerCancel:
		kind = EventPointerCancel
	case platform.PointerLeave:
		kind = EventPointerLeave
	case platform.PointerScroll:
		kind = EventPointerScroll
	case platform.SurfaceBlur:
		kind = EventSurfaceBlur
	default:
		return SurfaceEvent{}, false
	}
	return SurfaceEvent{
		Kind:     kind,
		X:        ev.X,
		Y:        ev.Y,
		DX:       ev.DX,
		DY:       ev.DY,
		Precise:  ev.Precise,
		Momentum: ev.Momentum,
		Button:   ev.Button,
		Mods:     uint8(ev.Mods),
	}, true
}
