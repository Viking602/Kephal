//go:build !windows

package shm

import (
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

func createRegion(shmDir string, poolID uint64, totalBytes int) (*region, error) {
	if totalBytes <= 0 {
		return nil, fmt.Errorf("invalid shm size %d", totalBytes)
	}
	if err := os.MkdirAll(shmDir, 0o700); err != nil {
		return nil, err
	}
	path := filepath.Join(shmDir, fmt.Sprintf("kephal-cef-%d-%d.shm", os.Getpid(), poolID))
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0o600)
	if err != nil {
		return nil, err
	}
	if err := f.Truncate(int64(totalBytes)); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return nil, err
	}
	data, err := unix.Mmap(int(f.Fd()), 0, totalBytes, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	_ = f.Close()
	if err != nil {
		_ = os.Remove(path)
		return nil, err
	}
	return &region{
		name: path,
		data: data,
		close: func() error {
			e1 := unix.Munmap(data)
			e2 := os.Remove(path)
			if e1 != nil {
				return e1
			}
			return e2
		},
	}, nil
}
