//go:build !windows && !darwin

package ui

import (
	"kephal/internal/browser"

	"github.com/egoist/mygo/ui"
)

func updateBrowserTexture(ui.ImageSource, browser.TextureFrame) (ui.ImageSource, bool) {
	return nil, false
}
