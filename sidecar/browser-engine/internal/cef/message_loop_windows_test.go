package cef

import (
	"runtime"
	"testing"
	"unsafe"

	"golang.org/x/sys/windows"
)

func TestMessageLoopWorkDispatchesNativeWindowClose(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	user32 := windows.NewLazySystemDLL("user32.dll")
	createWindow := user32.NewProc("CreateWindowExW")
	destroyWindow := user32.NewProc("DestroyWindow")
	isWindow := user32.NewProc("IsWindow")
	postMessage := user32.NewProc("PostMessageW")

	class, err := windows.UTF16PtrFromString("STATIC")
	if err != nil {
		t.Fatal(err)
	}
	const messageOnlyParent = ^uintptr(2) // HWND_MESSAGE
	hwnd, _, err := createWindow.Call(0, uintptr(unsafe.Pointer(class)), 0, 0, 0, 0, 0, 0, messageOnlyParent, 0, 0, 0)
	if hwnd == 0 {
		t.Fatalf("create test window: %v", err)
	}
	defer destroyWindow.Call(hwnd)

	const wmClose = 0x0010
	if ok, _, err := postMessage.Call(hwnd, wmClose, 0, 0); ok == 0 {
		t.Fatalf("post window close: %v", err)
	}
	ticks := 0
	lib := &Lib{doMessageLoopWork: func() { ticks++ }}
	lib.DoMessageLoopWork()
	if alive, _, _ := isWindow.Call(hwnd); alive != 0 {
		t.Fatal("the native close message is still pending after a CEF pump iteration")
	}
	if ticks != 1 {
		t.Fatalf("CEF work ran %d times, want 1", ticks)
	}
}
