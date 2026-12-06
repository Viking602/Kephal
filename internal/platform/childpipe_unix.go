//go:build !windows

package platform

import (
	"io"
	"os"
)

func OpenChildOutputPipe() (io.ReadCloser, *os.File, error) {
	return os.Pipe()
}

func OpenChildInputPipe() (io.WriteCloser, *os.File, error) {
	child, parent, err := os.Pipe()
	return parent, child, err
}
