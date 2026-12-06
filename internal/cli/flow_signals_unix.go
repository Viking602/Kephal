//go:build darwin || linux

package cli

import (
	"os"
	"syscall"
)

func flowInterruptSignals() []os.Signal {
	return []os.Signal{os.Interrupt, syscall.SIGTERM, syscall.SIGHUP}
}
