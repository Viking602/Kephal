//go:build !windows

package platform

import (
	"errors"
	"os/exec"
	"syscall"
)

// WasSignaled reports whether err represents a child process terminated by a POSIX signal.
func WasSignaled(err error) bool {
	var exitErr *exec.ExitError
	if !errors.As(err, &exitErr) || exitErr.ProcessState == nil {
		return false
	}
	ws, ok := exitErr.ProcessState.Sys().(syscall.WaitStatus)
	return ok && ws.Signaled()
}
