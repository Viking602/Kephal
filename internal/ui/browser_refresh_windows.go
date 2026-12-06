//go:build windows

package ui

import (
	"sync"
	"time"
	"unsafe"

	"github.com/egoist/mygo"
	"golang.org/x/sys/windows"
)

var (
	uiUser32DLL                = windows.NewLazySystemDLL("user32.dll")
	uiProcMonitorFromWindow    = uiUser32DLL.NewProc("MonitorFromWindow")
	uiProcGetMonitorInfoW      = uiUser32DLL.NewProc("GetMonitorInfoW")
	uiProcEnumDisplaySettingsW = uiUser32DLL.NewProc("EnumDisplaySettingsW")
)

const (
	uiMonitorDefaultToNearest = 2
	uiEnumCurrentSettings     = 0xFFFFFFFF
)

type uiMonitorInfoExW struct {
	cbSize    uint32
	rcMonitor [4]int32
	rcWork    [4]int32
	dwFlags   uint32
	szDevice  [32]uint16
}

type uiDevModeW struct {
	deviceName       [32]uint16
	specVersion      uint16
	driverVersion    uint16
	size             uint16
	driverExtra      uint16
	fields           uint32
	positionOrOrient [16]byte
	color            int16
	duplex           int16
	yResolution      int16
	ttOption         int16
	collate          int16
	formName         [32]uint16
	logPixels        uint16
	bitsPerPel       uint32
	pelsWidth        uint32
	pelsHeight       uint32
	displayFlags     uint32
	displayFrequency uint32
	icmMethod        uint32
	icmIntent        uint32
	mediaType        uint32
	ditherType       uint32
	reserved1        uint32
	reserved2        uint32
	panningWidth     uint32
	panningHeight    uint32
}

func (h *browserSurfaceHub) platformDisplayRefreshRate(win *mygo.Window) int32 {
	return browserDisplayRefreshRate(win.NativeHandle())
}

var (
	uiRefreshCacheMu  sync.Mutex
	uiLastMonitor     uintptr
	uiLastRefreshRate int32
	uiLastRefreshAt   time.Time
)

func browserDisplayRefreshRate(hwnd uintptr) int32 {
	if uiProcEnumDisplaySettingsW.Find() != nil {
		return 60
	}
	var (
		devName *uint16
		mon     uintptr
	)
	if hwnd != 0 && uiProcMonitorFromWindow.Find() == nil && uiProcGetMonitorInfoW.Find() == nil {
		mon, _, _ = uiProcMonitorFromWindow.Call(hwnd, uiMonitorDefaultToNearest)
		if mon != 0 {
			uiRefreshCacheMu.Lock()
			if mon == uiLastMonitor && uiLastRefreshRate >= 60 && time.Since(uiLastRefreshAt) < 5*time.Second {
				cached := uiLastRefreshRate
				uiRefreshCacheMu.Unlock()
				return cached
			}
			uiRefreshCacheMu.Unlock()
			var mi uiMonitorInfoExW
			mi.cbSize = uint32(unsafe.Sizeof(mi))
			r, _, _ := uiProcGetMonitorInfoW.Call(mon, uintptr(unsafe.Pointer(&mi)))
			if r != 0 && mi.szDevice[0] != 0 {
				devName = &mi.szDevice[0]
			}
		}
	}
	var dm uiDevModeW
	dm.size = uint16(unsafe.Sizeof(dm))
	r, _, _ := uiProcEnumDisplaySettingsW.Call(uintptr(unsafe.Pointer(devName)), uiEnumCurrentSettings, uintptr(unsafe.Pointer(&dm)))
	if (r == 0 || dm.displayFrequency < 60) && devName != nil {
		dm = uiDevModeW{size: uint16(unsafe.Sizeof(dm))}
		r, _, _ = uiProcEnumDisplaySettingsW.Call(0, uiEnumCurrentSettings, uintptr(unsafe.Pointer(&dm)))
	}
	if r == 0 || dm.displayFrequency < 60 {
		return 60
	}
	hz := targetBrowserFrameRate(int32(dm.displayFrequency))
	if mon != 0 {
		uiRefreshCacheMu.Lock()
		uiLastMonitor = mon
		uiLastRefreshRate = hz
		uiLastRefreshAt = time.Now()
		uiRefreshCacheMu.Unlock()
	}
	return hz
}
