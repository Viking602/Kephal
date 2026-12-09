//go:build darwin

package terminal

import (
	"os"
	"strconv"
	"syscall"
)

func currentUserID() string {
	return strconv.Itoa(os.Getuid())
}

func validateOSC7577PID(pid int, _ uint64) bool {
	if pid <= 0 {
		return false
	}
	return syscall.Kill(pid, 0) == nil
}
