//go:build !darwin && !windows

package cua

import "context"

// QueryDesktopState returns a best-effort neutral desktop state on platforms
// where native idle/lock probes are not available.
func QueryDesktopState(_ context.Context) DesktopState {
	return DesktopState{}
}
