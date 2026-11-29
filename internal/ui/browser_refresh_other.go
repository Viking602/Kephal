//go:build !windows

package ui

import (
	"math"

	"github.com/egoist/mygo"
)

func (h *browserSurfaceHub) platformDisplayRefreshRate(*mygo.Window) int32 {
	hz := h.surfaceRefreshRate()
	if hz < 60 {
		return 60
	}
	return targetBrowserFrameRate(int32(math.Round(hz)))
}
