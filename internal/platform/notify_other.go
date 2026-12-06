//go:build !linux && !darwin && !windows

package platform

import (
	"context"
	"errors"
)

func sendPlatformNotification(context.Context, NotifySpec) error {
	return errors.New("desktop notifications are unsupported on this platform")
}
