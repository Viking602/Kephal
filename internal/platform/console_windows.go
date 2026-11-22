//go:build windows

package platform

import (
	"os"

	"golang.org/x/sys/windows"
)

const attachParentProcess = ^uintptr(0) // ATTACH_PARENT_PROCESS ((DWORD)-1)

var procAttachConsole = windows.NewLazySystemDLL("kernel32.dll").NewProc("AttachConsole")

// AttachParentConsole attaches a GUI-subsystem Windows executable to its parent
// terminal when invoked as a CLI subcommand without redirected stdio.
func AttachParentConsole() {
	outValid := validStdHandle(windows.STD_OUTPUT_HANDLE)
	errValid := validStdHandle(windows.STD_ERROR_HANDLE)
	inValid := validStdHandle(windows.STD_INPUT_HANDLE)
	if outValid && errValid {
		return
	}
	r1, _, _ := procAttachConsole.Call(attachParentProcess)
	if r1 == 0 {
		return
	}
	if !outValid || !errValid {
		if conOut, err := os.OpenFile("CONOUT$", os.O_WRONLY, 0); err == nil {
			if !outValid {
				os.Stdout = conOut
			}
			if !errValid {
				os.Stderr = conOut
			}
		}
	}
	if !inValid {
		if conIn, err := os.OpenFile("CONIN$", os.O_RDONLY, 0); err == nil {
			os.Stdin = conIn
		}
	}
}

func validStdHandle(id uint32) bool {
	h, err := windows.GetStdHandle(id)
	if err != nil || h == 0 || h == windows.InvalidHandle {
		return false
	}
	t, err := windows.GetFileType(h)
	return err == nil && t != windows.FILE_TYPE_UNKNOWN
}
