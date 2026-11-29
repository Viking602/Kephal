//go:build darwin || linux

package platform

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

func instanceActivateSocketPath(dataDir string) string {
	// Keep AF_UNIX paths well under the 104-byte macOS sun_path limit.
	sum := sha256.Sum256([]byte(filepath.Clean(dataDir)))
	return filepath.Join("/tmp", fmt.Sprintf("vortex-%d", os.Getuid()), "gui-"+hex.EncodeToString(sum[:12])+".sock")
}

func listenInstanceActivate(dataDir string) (net.Listener, func(), error) {
	sockPath := instanceActivateSocketPath(dataDir)
	if err := os.MkdirAll(filepath.Dir(sockPath), 0700); err != nil {
		return nil, nil, err
	}
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return nil, nil, err
	}
	return ln, func() { _ = os.Remove(sockPath) }, nil
}

func dialInstanceActivate(dataDir string, timeout time.Duration) (net.Conn, error) {
	return net.DialTimeout("unix", instanceActivateSocketPath(dataDir), timeout)
}

func isLockHeldError(err error) bool {
	return errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN)
}

func allowForegroundActivation(_ uint32) {}

// BringWindowToFront is handled by MyGo's Window.Restore/Show/Focus on Unix.
func BringWindowToFront(_ uintptr) {}
