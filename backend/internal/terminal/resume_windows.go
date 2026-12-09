//go:build windows

package terminal

import (
	"os/user"

	"golang.org/x/sys/windows"
)

func currentUserID() string {
	if u, err := user.Current(); err == nil && u != nil {
		return u.Uid
	}
	return ""
}

func validateOSC7577PID(pid int, _ uint64) bool {
	if pid <= 0 {
		return false
	}
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return false
	}
	defer windows.CloseHandle(h)
	var code uint32
	if err := windows.GetExitCodeProcess(h, &code); err != nil {
		return false
	}
	const stillActive = 259
	return code == stillActive
}
