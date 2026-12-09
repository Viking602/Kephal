//go:build !windows

package platform

import "os"

// LinkDirectory creates a symlink to a directory.
func LinkDirectory(target, linkPath string) error {
	return os.Symlink(target, linkPath)
}
