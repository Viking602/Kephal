//go:build darwin

package platform

import "context"

func sendPlatformNotification(ctx context.Context, spec NotifySpec) error {
	argv := []string{
		"osascript",
		"-e", "on run argv",
		"-e", "display notification (item 2 of argv) with title (item 1 of argv)",
		"-e", "end run",
		"--", spec.Title, spec.Body,
	}
	return runNotifyCommand(ctx, argv, nil)
}
