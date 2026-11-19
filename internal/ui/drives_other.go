//go:build !windows

package ui

func logicalDriveRoots() []string {
	return []string{"/"}
}
