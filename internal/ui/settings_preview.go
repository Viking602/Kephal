package ui

import (
	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func settingsSliderPreview[P paletteValue](pal P, key string, draw func(*ui.Painter, ui.Rect), content func()) {
	frame := ui.Box().Key(key).Style(
		s.Width(68), s.Height(30), s.Radius(radiusControl),
		s.BorderWidth(1),
		s.BorderColor(func() s.Color { return readPalette(pal).Border }),
		s.NoShrink(true),
	)
	var track func()
	if palFn, ok := any(pal).(func() palette); ok && palFn != nil {
		track = func() { _ = palFn() }
	}
	roundedPreviewContentTracked(frame, track, draw, content)
}

// Composite the wallpaper, blur and tints before clipping to the frame's
// inner curve. Blending each layer separately hardens the antialiased edge.
func roundedPreviewContent(frame ui.Element, draw func(*ui.Painter, ui.Rect), content func()) ui.Element {
	return roundedPreviewContentTracked(frame, nil, draw, content)
}

func roundedPreviewContentTracked(frame ui.Element, track func(), draw func(*ui.Painter, ui.Rect), content func()) ui.Element {
	frame.Style(s.Overflow(s.Clip))
	return frame.Children(func() {
		inner := ui.Box().Key("preview-content").Style(
			s.Width(s.Fill), s.Height(s.Fill),
			s.Align(s.Center), s.Justify(s.Center),
		).Cache()
		if track != nil {
			ui.Effect(func() {
				track()
				inner.Repaint()
			})
		}
		inner.Draw(draw).Children(content)
	})
}
