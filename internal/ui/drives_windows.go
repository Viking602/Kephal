//go:build windows

package ui

import "syscall"

var procGetLogicalDrives = syscall.NewLazyDLL("kernel32.dll").NewProc("GetLogicalDrives")

// logicalDriveRoots returns available Windows drive roots (e.g. "C:/", "D:/")
// via kernel32!GetLogicalDrives without touching disk or stalling on offline mounts.
func logicalDriveRoots() []string {
	mask, _, _ := procGetLogicalDrives.Call()
	if mask == 0 {
		return []string{"C:/"}
	}
	roots := make([]string, 0, 8)
	for i := uint(0); i < 26; i++ {
		if mask&(1<<i) != 0 {
			roots = append(roots, string(rune('A'+i))+":/")
		}
	}
	if len(roots) == 0 {
		return []string{"C:/"}
	}
	return roots
}
