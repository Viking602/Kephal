package cef

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	windowMessageDLL = windows.NewLazySystemDLL("user32.dll")
	peekMessage      = windowMessageDLL.NewProc("PeekMessageW")
	translateMessage = windowMessageDLL.NewProc("TranslateMessage")
	dispatchMessage  = windowMessageDLL.NewProc("DispatchMessageW")
)

// windowMessage matches Win32 MSG.
type windowMessage struct {
	hwnd           uintptr
	message        uint32
	wParam, lParam uintptr
	time           uint32
	x, y           int32
	private        uint32
}

// CEF's external pump runs Chromium tasks. The embedding thread also owns
// native windows such as DevTools, whose Win32 messages it must dispatch.
func pumpNativeWindowMessages() {
	const pmRemove = 1
	const maxMessagesPerPump = 64
	var msg windowMessage
	for range maxMessagesPerPump {
		available, _, _ := peekMessage.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0, pmRemove)
		if available == 0 {
			return
		}
		translateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		dispatchMessage.Call(uintptr(unsafe.Pointer(&msg)))
	}
}
