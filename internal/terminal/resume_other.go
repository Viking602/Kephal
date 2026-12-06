//go:build !linux && !darwin && !windows

package terminal

import (
	"os"
	"strconv"
)

func currentUserID() string {
	return strconv.Itoa(os.Getuid())
}

func validateOSC7577PID(pid int, _ uint64) bool {
	return pid > 0
}
