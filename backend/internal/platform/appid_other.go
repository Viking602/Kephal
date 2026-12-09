//go:build !windows

package platform

// SetAppUserModelID is a Windows-only Shell identity hint; no-op on other OSes.
func SetAppUserModelID(_ string) {}
