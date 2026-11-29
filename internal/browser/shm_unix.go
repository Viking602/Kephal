//go:build darwin || linux

package browser

import (
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// OpenShmPool opens a file-backed shared memory mapping created by the sidecar on
// macOS or Linux. Using file-backed mmap avoids macOS's 31-character shm_open limit
// and works identically across Darwin and Linux with zero CGO.
func OpenShmPool(id uint64, name string, width, height, stride, slots, slotBytes int, pixelFmt string) (*ShmPool, error) {
	total := slots * slotBytes
	if total <= 0 {
		return nil, fmt.Errorf("invalid shm size %d", total)
	}
	f, err := os.Open(name)
	if err != nil {
		return nil, fmt.Errorf("open shm %q: %w", name, err)
	}
	data, err := unix.Mmap(int(f.Fd()), 0, total, unix.PROT_READ, unix.MAP_SHARED)
	_ = f.Close()
	if err != nil {
		return nil, fmt.Errorf("mmap shm %q: %w", name, err)
	}
	closer := func() error {
		return unix.Munmap(data)
	}
	return initShmPool(id, name, width, height, stride, slots, slotBytes, pixelFmt, data, closer)
}

// CreateShmPool creates a read/write file-backed shared memory pool on Unix (used by
// tests and Go-side producers).
func CreateShmPool(id uint64, name string, width, height, stride, slots, slotBytes int, pixelFmt string) (*ShmPool, error) {
	total := slots * slotBytes
	if total <= 0 {
		return nil, fmt.Errorf("invalid shm size %d", total)
	}
	if err := os.MkdirAll(filepath.Dir(name), 0700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(name, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0600)
	if err != nil {
		return nil, fmt.Errorf("create shm %q: %w", name, err)
	}
	if err := f.Truncate(int64(total)); err != nil {
		_ = f.Close()
		_ = os.Remove(name)
		return nil, err
	}
	data, err := unix.Mmap(int(f.Fd()), 0, total, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	_ = f.Close()
	if err != nil {
		_ = os.Remove(name)
		return nil, fmt.Errorf("mmap rw shm %q: %w", name, err)
	}
	closer := func() error {
		e1 := unix.Munmap(data)
		e2 := os.Remove(name)
		if e1 != nil {
			return e1
		}
		return e2
	}
	return initShmPool(id, name, width, height, stride, slots, slotBytes, pixelFmt, data, closer)
}
