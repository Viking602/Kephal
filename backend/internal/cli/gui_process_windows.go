package cli

import (
	"os"
	"os/exec"
	"runtime"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
	"kephal/internal/platform"
)

func configureGUIProcess(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NEW_PROCESS_GROUP}
}

type guiWindowSearch struct {
	pid  uint32
	hwnd windows.HWND
}

var findGUIWindowCallback = windows.NewCallback(func(hwnd windows.HWND, state *guiWindowSearch) uintptr {
	var pid uint32
	_, err := windows.GetWindowThreadProcessId(hwnd, &pid)
	if err == nil && pid == state.pid && windows.IsWindowVisible(hwnd) {
		state.hwnd = hwnd
		return 0
	}
	return 1
})

func nativeGUIWindow(pid int) windows.HWND {
	state := guiWindowSearch{pid: uint32(pid)}
	_ = windows.EnumWindows(findGUIWindowCallback, unsafe.Pointer(&state))
	runtime.KeepAlive(&state)
	return state.hwnd
}

func activateNativeGUI(pid int) { platform.BringWindowToFront(uintptr(nativeGUIWindow(pid))) }

var postGUIMessage = windows.NewLazySystemDLL("user32.dll").NewProc("PostMessageW")

func requestGUIClose(p *os.Process, _ os.Signal) error {
	if hwnd := nativeGUIWindow(p.Pid); hwnd != 0 {
		const wmClose = 0x0010
		if ok, _, _ := postGUIMessage.Call(uintptr(hwnd), wmClose, 0, 0); ok != 0 {
			return nil
		}
	}
	// A console-hosted child may receive cancellation before it creates a window.
	return windows.GenerateConsoleCtrlEvent(windows.CTRL_BREAK_EVENT, uint32(p.Pid))
}
