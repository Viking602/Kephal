package webcheck

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"vortex/internal/domain"
	"vortex/internal/platform"
	"github.com/chromedp/cdproto/network"
	cdpruntime "github.com/chromedp/cdproto/runtime"
	"github.com/chromedp/chromedp"
)

type Spec struct {
	URL, Ready, Assert, Expected string
	Fill, Value, Click           string
	Service                      string
}

type Evidence struct {
	URL, TargetID, Selector, Expected, Observed, Detail string
	Passed                                              bool
	CapturedAt                                          time.Time
	Screenshot                                          []byte
	Logs                                                []string
}

func (s Spec) Validate() error {
	if len(s.URL) > 2048 || len(s.Expected) > 4096 || len(s.Value) > 4096 || len(s.Service) > 4096 ||
		strings.TrimSpace(s.Assert) == "" || strings.TrimSpace(s.Expected) == "" || !localURL(s.URL) {
		return fmt.Errorf("%w: enter a loopback HTTP URL, a CSS selector, and expected text", domain.ErrInvalid)
	}
	for _, value := range []string{s.Ready, s.Assert, s.Fill, s.Click} {
		if len(value) > 512 {
			return domain.ErrInvalid
		}
	}
	return nil
}

func localURL(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil {
		return false
	}
	ip := net.ParseIP(u.Hostname())
	return strings.EqualFold(u.Hostname(), "localhost") || (ip != nil && ip.IsLoopback())
}

func FindChrome() (string, error) {
	if path := os.Getenv("VORTEX_CHROME"); path != "" {
		return platform.FindExecutable(path)
	}
	var paths []string
	switch runtime.GOOS {
	case "windows":
		for _, key := range []string{"ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"} {
			if root := os.Getenv(key); root != "" {
				paths = append(paths, filepath.Join(root, "Google", "Chrome", "Application", "chrome.exe"))
			}
		}
	case "darwin":
		paths = []string{"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "/Applications/Chromium.app/Contents/MacOS/Chromium"}
	}
	paths = append(paths, "google-chrome", "chromium", "chromium-browser")
	for _, p := range paths {
		if exe, err := platform.FindExecutable(p); err == nil {
			return exe, nil
		}
	}
	return "", errors.New("Chrome or Chromium was not found. Configure VORTEX_CHROME with its executable path.")
}

func Check(ctx context.Context, dir string, s Spec) (Evidence, error) {
	e := Evidence{URL: s.URL, Selector: s.Assert, Expected: s.Expected}
	if err := s.Validate(); err != nil {
		return e, err
	}
	chrome, err := FindChrome()
	if err != nil {
		return e, err
	}
	root := filepath.Join(dir, "browser-profiles")
	if err := os.MkdirAll(root, 0700); err != nil {
		return e, err
	}
	profile, err := os.MkdirTemp(root, "verification-")
	if err != nil {
		return e, err
	}
	defer os.RemoveAll(profile)
	args := []string{"--user-data-dir=" + profile, "--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0",
		"--no-first-run", "--no-default-browser-check", "--disable-background-networking", "--disable-default-apps",
		"--window-size=1180,760", "--new-window", "about:blank"}
	child, err := platform.Start(exec.Command(chrome, args...))
	if err != nil {
		return e, err
	}
	exited := make(chan struct{})
	go func() {
		_ = child.Wait()
		close(exited)
	}()
	defer func() { child.Stop(); <-exited }()
	port, err := waitPort(ctx, profile, exited)
	if err != nil {
		return e, err
	}
	allocator, cancel := chromedp.NewRemoteAllocator(ctx, "http://127.0.0.1:"+port)
	defer cancel()
	tab, closeTab := chromedp.NewContext(allocator)
	defer closeTab()
	events := newDiagnostics(tab)
	if err := chromedp.Run(tab); err != nil {
		return e, err
	}
	action, stop := context.WithTimeout(tab, 18*time.Second)
	err = execute(action, s, &e)
	stop()
	if tabState := chromedp.FromContext(tab); tabState != nil && tabState.Target != nil {
		e.TargetID = string(tabState.Target.TargetID)
		picture, done := context.WithTimeout(tab, 4*time.Second)
		var location string
		if pictureErr := chromedp.Run(picture, chromedp.Location(&location)); pictureErr == nil && localURL(location) {
			var screenshot []byte
			if chromedp.Run(picture, chromedp.CaptureScreenshot(&screenshot)) == nil && len(screenshot) <= 5<<20 {
				e.Screenshot = screenshot
				e.CapturedAt = time.Now().UTC()
			}
		}
		done()
	}
	e.Logs = events.Messages()
	e.Passed = err == nil && e.TargetID != "" && len(e.Screenshot) > 0
	if err != nil {
		e.Detail = err.Error()
	} else if !e.Passed {
		e.Detail = "The assertion passed but the browser screenshot was unavailable."
	}
	return e, nil
}

func execute(ctx context.Context, s Spec, e *Evidence) error {
	if err := chromedp.Run(ctx, network.Enable(), chromedp.Navigate(s.URL)); err != nil {
		return err
	}
	var location string
	if err := chromedp.Run(ctx, chromedp.Location(&location)); err != nil {
		return err
	}
	origin, _ := url.Parse(s.URL)
	current, _ := url.Parse(location)
	if !localURL(location) || !strings.EqualFold(current.Host, origin.Host) {
		return errors.New("the page navigated outside the selected local service")
	}
	actions := make([]chromedp.Action, 0, 5)
	if s.Ready != "" {
		actions = append(actions, chromedp.WaitVisible(s.Ready, chromedp.ByQuery))
	}
	if s.Fill != "" {
		actions = append(actions, chromedp.SendKeys(s.Fill, s.Value, chromedp.ByQuery))
	}
	if s.Click != "" {
		actions = append(actions, chromedp.Click(s.Click, chromedp.ByQuery))
	}
	if err := chromedp.Run(ctx, actions...); err != nil {
		return err
	}
	// Read the text after asynchronous page handlers have had time to update it.
	ticker := time.NewTicker(110 * time.Millisecond)
	defer ticker.Stop()
	for {
		if err := chromedp.Run(ctx, chromedp.Text(s.Assert, &e.Observed, chromedp.ByQuery)); err != nil {
			return err
		}
		if strings.Contains(e.Observed, s.Expected) {
			if err := chromedp.Run(ctx, chromedp.Location(&location)); err != nil {
				return err
			}
			current, _ := url.Parse(location)
			if !localURL(location) || !strings.EqualFold(current.Host, origin.Host) {
				return errors.New("the assertion appeared outside the selected local service")
			}
			e.URL = location
			return nil
		}
		select {
		case <-ticker.C:
		case <-ctx.Done():
			return errors.New("the asserted element did not contain the expected text")
		}
	}
}

func waitPort(ctx context.Context, profile string, exited <-chan struct{}) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	tick := time.NewTicker(80 * time.Millisecond)
	defer tick.Stop()
	for {
		data, err := os.ReadFile(filepath.Join(profile, "DevToolsActivePort"))
		if err == nil {
			first, _, found := bytes.Cut(data, []byte{'\n'})
			port := strings.TrimSpace(string(first))
			if n, err := strconv.Atoi(port); found && err == nil && n > 0 && n < 65536 {
				return port, nil
			}
		}
		select {
		case <-tick.C:
		case <-exited:
			return "", errors.New("Chrome exited before its debug connection was ready")
		case <-ctx.Done():
			return "", errors.New("Chrome did not initialize its isolated profile")
		}
	}
}

type diagnostics struct {
	mu  sync.Mutex
	msg []string
}

func newDiagnostics(ctx context.Context) *diagnostics {
	d := &diagnostics{}
	chromedp.ListenTarget(ctx, func(event any) {
		switch e := event.(type) {
		case *network.EventLoadingFailed:
			d.add("Network: " + e.ErrorText)
		case *cdpruntime.EventExceptionThrown:
			d.add("JavaScript: " + e.ExceptionDetails.Text)
		case *cdpruntime.EventConsoleAPICalled:
			if e.Type == cdpruntime.APITypeError {
				d.add("Console error")
			}
		}
	})
	return d
}

func (d *diagnostics) add(s string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.msg) < 30 {
		d.msg = append(d.msg, s)
	}
}

func (d *diagnostics) Messages() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]string(nil), d.msg...)
}
