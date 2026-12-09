//go:build !darwin && !linux

package cli

import (
	"os"

	"kephal/internal/platform"
)

func flowInterruptSignals() []os.Signal {
	return platform.ShutdownSignals()
}
