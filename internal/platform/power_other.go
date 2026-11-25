//go:build !windows

package platform

// DisableBackgroundThrottling is a no-op on platforms that do not require an
// explicit Windows ProcessPowerThrottling opt-out.
func DisableBackgroundThrottling() error {
	return nil
}
