package ui

import (
	"vortex/internal/browser"

	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/vorteximage"
)

func updateBrowserTexture(old ui.ImageSource, frame browser.TextureFrame) (ui.ImageSource, bool) {
	img, _ := old.(*vorteximage.SharedBGRA)
	inPlace := img != nil && img.SizeMatches(frame.Width, frame.Height)
	if img == nil {
		img = &vorteximage.SharedBGRA{}
	}
	img.Update(frame.Handle, frame.ID, frame.Width, frame.Height, frame.Fallback)
	return img, inPlace
}
