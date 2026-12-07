//go:build !linux

package sandbox

import (
	"fmt"
	"io"
)

func landlockABI() int { return 0 }

// RunLandlockHelper is only available on Linux.
func RunLandlockHelper(args []string, stderr io.Writer) int {
	fmt.Fprintln(stderr, "sandbox-landlock: Landlock is only available on Linux")
	return 126
}
