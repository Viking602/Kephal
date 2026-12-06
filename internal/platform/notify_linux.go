//go:build linux

package platform

import (
	"context"
	"errors"
	"fmt"
	"strings"
)

func sendPlatformNotification(ctx context.Context, spec NotifySpec) error {
	if strings.TrimSpace(notifyGetenv("DBUS_SESSION_BUS_ADDRESS")) == "" {
		return errors.New("desktop notifications unavailable: DBUS_SESSION_BUS_ADDRESS is not set")
	}
	urgencyByte := "1"
	notifyUrgency := "normal"
	if strings.EqualFold(spec.Urgency, "critical") {
		urgencyByte = "2"
		notifyUrgency = "critical"
	}
	hints := fmt.Sprintf("{'urgency': <byte %s>}", urgencyByte)
	gdbusArgv := []string{
		"gdbus", "call", "--session",
		"--dest", "org.freedesktop.Notifications",
		"--object-path", "/org/freedesktop/Notifications",
		"--method", "org.freedesktop.Notifications.Notify",
		spec.AppName, "0", "", spec.Title, spec.Body, "[]", hints, "0",
	}
	if err := runNotifyCommand(ctx, gdbusArgv, nil); err == nil {
		return nil
	} else {
		notifySendArgv := []string{
			"notify-send", "-a", spec.AppName, "-u", notifyUrgency, spec.Title, spec.Body,
		}
		if err2 := runNotifyCommand(ctx, notifySendArgv, nil); err2 == nil {
			return nil
		} else {
			return fmt.Errorf("gdbus (%v) and notify-send (%v) failed", err, err2)
		}
	}
}
