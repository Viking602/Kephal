//go:build windows

package keys

import "vortex-browser-engine/internal/platform"

func nativeWindowsScan(vk int32) int32 {
	return platform.MapScanCode(vk)
}
