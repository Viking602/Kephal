//go:build !windows

package platform

// AttachParentConsole is a no-op on non-Windows platforms.
func AttachParentConsole() {}
