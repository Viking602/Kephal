//go:build windows

package platform

import (
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	shell32AppIDDLL                      = windows.NewLazySystemDLL("shell32.dll")
	procSetCurrentProcessExplicitAppUMID = shell32AppIDDLL.NewProc("SetCurrentProcessExplicitAppUserModelID")
)

// SetAppUserModelID assigns an explicit Windows AppUserModelID to the current
// process. Call at startup before creating windows or spawning child processes
// so all processes belonging to the same edition share one Shell identity.
func SetAppUserModelID(id string) {
	if id == "" || procSetCurrentProcessExplicitAppUMID.Find() != nil {
		return
	}
	ptr, err := syscall.UTF16PtrFromString(id)
	if err != nil {
		return
	}
	_, _, _ = procSetCurrentProcessExplicitAppUMID.Call(uintptr(unsafe.Pointer(ptr)))
}
