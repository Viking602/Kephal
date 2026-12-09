//go:build !linux && !darwin && !windows

package cli

import (
	"errors"
	"os"
)

func historyTermSize(_ *os.File) (int, int) {
	return 80, 24
}

func makeHistoryRawTTY(_, _ *os.File) (func(), error) {
	return nil, errors.New("interactive TTY history viewer is not supported on this platform")
}

func watchHistoryResize(_ chan os.Signal) func() {
	return func() {}
}
