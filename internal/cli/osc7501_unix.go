//go:build !windows

package cli

import (
	"io"
	"os"
)

func openControllingTTY() (io.WriteCloser, error) {
	return os.OpenFile("/dev/tty", os.O_WRONLY, 0)
}
