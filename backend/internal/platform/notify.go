package platform

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"strings"
	"time"
)

const defaultNotifyTimeout = 3 * time.Second

// NotifySpec describes a desktop notification request. Callers MUST NEVER put
// authentication tokens or secrets into Title or Body.
type NotifySpec struct {
	AppName string
	Title   string
	Body    string
	Urgency string // "normal" | "critical"
}

type notifyRunner func(ctx context.Context, argv []string, extraEnv []string) error

var (
	runNotifyCommand notifyRunner = execNotifyCommand
	notifyGetenv                  = os.Getenv
)

func execNotifyCommand(ctx context.Context, argv []string, extraEnv []string) error {
	if len(argv) == 0 || strings.TrimSpace(argv[0]) == "" {
		return errors.New("empty notification command")
	}
	path, err := exec.LookPath(argv[0])
	if err != nil {
		return err
	}
	nctx, cancel := context.WithTimeout(ctx, defaultNotifyTimeout)
	defer cancel()
	cmd := exec.CommandContext(nctx, path, argv[1:]...)
	if len(extraEnv) > 0 {
		cmd.Env = append(os.Environ(), extraEnv...)
	}
	Hide(cmd)
	return cmd.Run()
}

// SendDesktopNotification delivers a best-effort OS desktop notification using
// native system tools without shell string interpolation. Returns an error on
// failure without blocking indefinitely.
func SendDesktopNotification(ctx context.Context, spec NotifySpec) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if strings.TrimSpace(spec.AppName) == "" {
		spec.AppName = "Kephal"
	}
	spec.Title = strings.TrimSpace(spec.Title)
	spec.Body = strings.TrimSpace(spec.Body)
	if spec.Title == "" && spec.Body == "" {
		return errors.New("notification title and body are empty")
	}
	if strings.TrimSpace(spec.Urgency) == "" {
		spec.Urgency = "normal"
	}
	return sendPlatformNotification(ctx, spec)
}
