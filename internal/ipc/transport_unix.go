//go:build darwin || linux

package ipc

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"syscall"

	"kephal/internal/domain"
	"golang.org/x/sys/unix"
)

func socketPath(dir string) string {
	return filepath.Join("/tmp", fmt.Sprintf("kephal-%d", os.Getuid()), domain.Digest([]byte(dir))[:28]+".sock")
}

type lockedListener struct {
	net.Listener
	lock *os.File
}

func (l *lockedListener) Close() error {
	err := l.Listener.Close()
	_ = l.lock.Close()
	return err
}

func Listen(dir string) (net.Listener, error) {
	path := socketPath(dir)
	parent := filepath.Dir(path)
	if err := os.Mkdir(parent, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return nil, err
	}
	info, err := os.Lstat(parent)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() || info.Mode().Perm() != 0700 || int(info.Sys().(*syscall.Stat_t).Uid) != os.Getuid() {
		return nil, errors.New("IPC socket directory must be private and owned by the current user")
	}
	lock, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		_ = lock.Close()
		return nil, fmt.Errorf("daemon already running or lock unavailable: %w", err)
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		_ = lock.Close()
		return nil, err
	}
	ln, err := net.Listen("unix", path)
	if err != nil {
		_ = lock.Close()
		return nil, err
	}
	return &lockedListener{Listener: ln, lock: lock}, nil
}

func dial(ctx context.Context, dir string) (net.Conn, error) {
	dialer := net.Dialer{}
	return dialer.DialContext(ctx, "unix", socketPath(dir))
}

// SocketDir returns the private directory holding the daemon socket for dir, so
// sandboxed agents (MCP bridge, hook shim) can be granted access to it.
func SocketDir(dir string) string { return filepath.Dir(socketPath(dir)) }
