//go:build windows

package platform

// WasSignaled reports whether err represents a child process terminated by a signal.
// Windows does not use POSIX signals for exit statuses.
func WasSignaled(error) bool {
	return false
}
