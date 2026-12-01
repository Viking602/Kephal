package ui

import (
	"kephal/internal/browser"

	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/vorteximage"
)

func updateBrowserTexture(old ui.ImageSource, frame browser.TextureFrame) (ui.ImageSource, bool) {
	img, _ := old.(*vorteximage.SharedIOSurface)
	inPlace := img != nil && img.SizeMatches(frame.Width, frame.Height)
	if img == nil {
		img = vorteximage.NewSharedIOSurface()
	}
	if !img.Update(frame.Handle, frame.Width, frame.Height) {
		return nil, false
	}
	return img, inPlace
}
