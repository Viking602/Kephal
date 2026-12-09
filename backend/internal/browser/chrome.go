package browser

import (
	"errors"
	"os"
	"os/exec"
	"runtime"

	"kephal/internal/browser/policy"
)

// OpenChrome opens a desktop Chrome window on an explicit user action. Passing
// URLs on the command line leaves Chrome's normal profile and sandbox in use.
func OpenChrome(urls []string, private bool) error {
	for _, raw := range urls {
		if _, ok := policy.DestinationOrigin(raw); !ok || policy.CheckNavigation(raw, true, false) != policy.RefusalNone {
			return errors.New("select a web page to open in Google Chrome")
		}
	}
	binary, err := chromeExecutable()
	if err != nil {
		return err
	}
	args := []string{"--new-window"}
	if private {
		args = append(args, "--incognito")
	}
	args = append(args, urls...)
	cmd := exec.Command(binary, args...)
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}

func chromeExecutable() (string, error) {
	for _, candidate := range chromePaths() {
		if info, err := os.Stat(candidate); err == nil && info.Mode().IsRegular() {
			return candidate, nil
		}
	}
	if runtime.GOOS == "linux" {
		for _, name := range []string{"google-chrome-stable", "google-chrome"} {
			if path, err := exec.LookPath(name); err == nil {
				return path, nil
			}
		}
	}
	return "", errors.New("Google Chrome is not installed")
}
