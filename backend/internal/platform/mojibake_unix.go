//go:build !windows

package platform

// RepairMojibake is a no-op on non-Windows platforms where shells natively default to UTF-8.
func RepairMojibake(s string) string {
	return s
}
