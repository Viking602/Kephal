//go:build !windows

package extensions

import (
	"os"
)

func ensureSymlink(target, linkPath string) error {
	if existing, err := os.Readlink(linkPath); err == nil && existing == target {
		return nil
	}
	if err := removeStagedEntry(linkPath); err != nil {
		return err
	}
	return os.Symlink(target, linkPath)
}

func removeStagedEntry(path string) error {
	if _, err := os.Lstat(path); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	return os.RemoveAll(path)
}
