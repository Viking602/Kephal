//go:build windows

package cua

import (
	"context"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	modUser32            = windows.NewLazySystemDLL("user32.dll")
	modKernel32          = windows.NewLazySystemDLL("kernel32.dll")
	procGetLastInputInfo = modUser32.NewProc("GetLastInputInfo")
	procOpenInputDesktop = modUser32.NewProc("OpenInputDesktop")
	procCloseDesktop     = modUser32.NewProc("CloseDesktop")
	procGetTickCount     = modKernel32.NewProc("GetTickCount")
)

type lastInputInfo struct {
	cbSize uint32
	dwTime uint32
}

// QueryDesktopState inspects Windows user idle time and workstation lock status.
func QueryDesktopState(_ context.Context) DesktopState {
	var st DesktopState

	// 1. User idle seconds via GetLastInputInfo
	var lii lastInputInfo
	lii.cbSize = uint32(unsafe.Sizeof(lii))
	if r1, _, _ := procGetLastInputInfo.Call(uintptr(unsafe.Pointer(&lii))); r1 != 0 {
		tick, _, _ := procGetTickCount.Call()
		elapsedMs := uint32(tick) - lii.dwTime
		st.IdleSeconds = float64(elapsedMs) / 1000.0
		st.IdleKnown = true
	}

	// 2. Screen lock check: OpenInputDesktop fails when the secure desktop / lock screen is active
	hDesk, _, _ := procOpenInputDesktop.Call(0, 0, 0x0100) // DESKTOP_SWITCHDESKTOP
	if hDesk == 0 {
		st.ScreenLocked = true
	} else {
		_, _, _ = procCloseDesktop.Call(hDesk)
	}
	return st
}
