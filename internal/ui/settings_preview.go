package ui

import "github.com/egoist/mygo/ui"

func settingsSliderPreview(c *ui.Context, p palette, key string, draw func(*ui.Painter, ui.Rect), content func()) {
	frame := ui.Box(c.Key(key)).Size(68, 30).Radius(radiusControl).Border(1, p.Border).Shrink(0)
	roundedPreviewContent(c, frame, draw, content)
}

// Composite the wallpaper, blur and tints before clipping to the frame's
// inner curve. Blending each layer separately hardens the antialiased edge.
func roundedPreviewContent(c *ui.Context, frame ui.Element, draw func(*ui.Painter, ui.Rect), content func()) ui.Element {
	return frame.Clip().Children(func() {
		ui.Box(c.Key("preview-content")).Fill().Center().Cache().Draw(draw).Children(content)
	})
}
