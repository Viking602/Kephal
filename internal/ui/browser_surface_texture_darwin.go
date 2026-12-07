package ui

import (
	"kephal/internal/browser"

	"github.com/egoist/mygo/kephalimage"
	"github.com/egoist/mygo/ui"
)

func updateBrowserTexture(old ui.ImageSource, frame browser.TextureFrame) (ui.ImageSource, bool) {
	img, _ := old.(*kephalimage.SharedIOSurface)
	inPlace := img != nil && img.SizeMatches(frame.Width, frame.Height)
	if img == nil {
		img = kephalimage.NewSharedIOSurface()
	}
	if !img.Update(frame.Handle, frame.Width, frame.Height) {
		return nil, false
	}
	return img, inPlace
}
