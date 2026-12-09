//go:build !windows

package extensions

import (
	"os"
	"path/filepath"
)

func ensureSymlink(target, linkPath string) error {
	absTarget, err := filepath.Abs(target)
	if err != nil {
		absTarget = filepath.Clean(target)
	}
	if isSameLinkedTarget(absTarget, linkPath) {
		return nil
	}
	if err := removeStagedEntry(linkPath); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(linkPath), 0o700); err != nil {
		return err
	}
	return os.Symlink(absTarget, linkPath)
}

func isSameLinkedTarget(absTarget, linkPath string) bool {
	existing, err := os.Readlink(linkPath)
	if err != nil {
		return false
	}
	cleanExisting := existing
	if !filepath.IsAbs(cleanExisting) {
		cleanExisting = filepath.Join(filepath.Dir(linkPath), cleanExisting)
	}
	if abs, err := filepath.Abs(cleanExisting); err == nil {
		cleanExisting = abs
	}
	return filepath.Clean(cleanExisting) == filepath.Clean(absTarget)
}

func isReparseOrSymlink(path string) (bool, os.FileInfo, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return false, nil, err
	}
	return info.Mode()&os.ModeSymlink != 0, info, nil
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
