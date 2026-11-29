//go:build windows

package vorteximage

import (
	"os"
	"sync"
	"unsafe"

	"github.com/egoist/mygo/internal/pacing"
	"golang.org/x/sys/windows"
)

var (
	configureFramePacing            sync.Once
	modDwmapiPacing                 = windows.NewLazySystemDLL("dwmapi.dll")
	procDwmGetCompositionTimingInfo = modDwmapiPacing.NewProc("DwmGetCompositionTimingInfo")
)

// dwmCompositionRefreshRate returns DWM's actual composition refresh rate in Hz,
// or 0 when unavailable.
func dwmCompositionRefreshRate() float64 {
	if procDwmGetCompositionTimingInfo.Find() != nil {
		return 0
	}
	// DWM_TIMING_INFO is 292 bytes packed: cbSize at offset 0, followed by
	// UNSIGNED_RATIO rateRefresh (uiNumerator at 4, uiDenominator at 8).
	var info [292]byte
	*(*uint32)(unsafe.Pointer(&info[0])) = uint32(len(info))
	hr, _, _ := procDwmGetCompositionTimingInfo.Call(0, uintptr(unsafe.Pointer(&info[0])))
	if int32(hr) < 0 {
		return 0
	}
	num := *(*uint32)(unsafe.Pointer(&info[4]))
	den := *(*uint32)(unsafe.Pointer(&info[8]))
	if num == 0 || den == 0 {
		return 0
	}
	return float64(num) / float64(den)
}

// shouldUseUncappedPacing selects MyGo's uncapped (tearing/immediate) path only
// when the window sits on a high-refresh monitor (>60 Hz) while DWM itself is
// stuck composing at a substantially lower rate (e.g. mixed-refresh 60 Hz DWM
// on a 144/240 Hz secondary monitor). When DWM already composes at the
// monitor's native high refresh rate (e.g. 120/144/240/500 Hz), paced D3D11
// with DXGI waitable latency and DwmFlush avoids tearing and double-draining
// queued browser textures within a single refresh.
func shouldUseUncappedPacing(surfaceHz, dwmHz float64) bool {
	return surfaceHz > 60 && dwmHz > 0 && dwmHz < surfaceHz*0.85
}

func configurePlatformPacing(surfaceHz float64) {
	configureFramePacing.Do(func() {
		if _, explicit := os.LookupEnv("MYGO_UNCAPPED"); !explicit {
			if shouldUseUncappedPacing(surfaceHz, dwmCompositionRefreshRate()) {
				pacing.Uncapped = true
			}
		}
	})
}
