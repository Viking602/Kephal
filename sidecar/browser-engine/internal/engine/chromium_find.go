package engine

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"kephal-browser-engine/internal/platform"
)

// FindChromiumExecutable locates a Chromium-based browser binary in priority order:
//  1. KEPHAL_CHROMIUM_BIN environment variable
//  2. Bundled chromium/chrome beside the sidecar binary
//  3. Standard OS installation paths & PATH (Chrome, Edge, Chromium, Brave)
func FindChromiumExecutable() (string, error) {
	if env := strings.TrimSpace(os.Getenv("KEPHAL_CHROMIUM_BIN")); env != "" {
		if st, err := os.Stat(env); err == nil && !st.IsDir() {
			return env, nil
		}
		return "", fmt.Errorf("KEPHAL_CHROMIUM_BIN %q not found", env)
	}

	var candidates []string
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		switch runtime.GOOS {
		case "windows":
			candidates = append(candidates,
				filepath.Join(dir, "chromium", "chrome-win64", "chrome.exe"),
				filepath.Join(dir, "chromium", "chrome-win32", "chrome.exe"),
				filepath.Join(dir, "chromium", "chrome.exe"),
				filepath.Join(dir, "chrome.exe"),
			)
		case "darwin":
			candidates = append(candidates,
				filepath.Join(dir, "chromium", "chrome-mac-arm64", "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing"),
				filepath.Join(dir, "chromium", "chrome-mac-x64", "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing"),
				filepath.Join(dir, "Chromium.app", "Contents", "MacOS", "Chromium"),
				filepath.Join(dir, "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing"),
			)
		default:
			candidates = append(candidates,
				filepath.Join(dir, "chromium", "chrome-linux64", "chrome"),
				filepath.Join(dir, "chromium", "chrome"),
				filepath.Join(dir, "chrome"),
			)
		}
	}

	switch runtime.GOOS {
	case "windows":
		pf := os.Getenv("ProgramFiles")
		pf86 := os.Getenv("ProgramFiles(x86)")
		local := os.Getenv("LocalAppData")
		candidates = append(candidates,
			filepath.Join(pf, "Google", "Chrome", "Application", "chrome.exe"),
			filepath.Join(pf86, "Google", "Chrome", "Application", "chrome.exe"),
			filepath.Join(local, "Google", "Chrome", "Application", "chrome.exe"),
			filepath.Join(pf, "Microsoft", "Edge", "Application", "msedge.exe"),
			filepath.Join(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
			filepath.Join(pf, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
			filepath.Join(local, "Chromium", "Application", "chrome.exe"),
		)
	case "darwin":
		candidates = append(candidates,
			"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
			"/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
			"/Applications/Chromium.app/Contents/MacOS/Chromium",
			"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
			"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
		)
	default:
		candidates = append(candidates,
			"/usr/bin/google-chrome",
			"/usr/bin/google-chrome-stable",
			"/usr/bin/chromium",
			"/usr/bin/chromium-browser",
			"/usr/bin/microsoft-edge",
			"/usr/bin/brave-browser",
		)
	}

	for _, c := range candidates {
		if c == "" {
			continue
		}
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, nil
		}
	}
	for _, name := range []string{"google-chrome", "chromium", "chromium-browser", "chrome", "msedge"} {
		if p, err := exec.LookPath(name); err == nil {
			return p, nil
		}
	}
	return "", errors.New("no Chromium/Chrome/Edge executable found (set KEPHAL_CHROMIUM_BIN or install Chrome/Edge)")
}

type chromiumProc struct {
	cmd      *exec.Cmd
	wsURL    string
	killTree func()
}

// launchHeadlessChromium starts an isolated, de-Googled Chromium headless process
// on an ephemeral loopback debugging port and reads DevToolsActivePort.
func launchHeadlessChromium(ctx context.Context, profileDir string) (*chromiumProc, error) {
	bin, err := FindChromiumExecutable()
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(profileDir, 0o700); err != nil {
		return nil, err
	}
	portFile := filepath.Join(profileDir, "DevToolsActivePort")
	_ = os.Remove(portFile)

	args := []string{
		"--headless=new",
		"--remote-debugging-port=0",
		"--remote-debugging-address=127.0.0.1",
		"--remote-allow-origins=*",
		"--user-data-dir=" + profileDir,
		"--no-first-run",
		"--no-default-browser-check",
		"--no-service-autorun",
		"--disable-default-apps",
		"--metrics-recording-only",
		"--disable-background-timer-throttling",
		"--disable-frame-rate-limit",
		"--disable-renderer-backgrounding",
		"--disable-backgrounding-occluded-windows",
		"--disable-crash-reporter",
		"--no-crash-upload",
		"--disable-extensions",
		"--disable-component-extensions-with-background-pages",
		"--disable-component-update",
		"--disable-background-networking",
		"--disable-sync",
		"--disable-popup-blocking",
		"--hide-crash-restore-bubble",
		"--noerrdialogs",
		"--disable-client-side-phishing-detection",
		"--safebrowsing-disable-auto-update",
		"--autoplay-policy=no-user-gesture-required",
		"--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
		"--disable-features=MediaRouter,DialMediaRouteProvider,CastMediaRouteProvider,WebRtcHideLocalIpsWithMdns,AutofillServerCommunication,NetworkTimeServiceQuerying,SafeBrowsingHashPrefixRealTimeLookups,Translate,OptimizationHints,OnDeviceModelService",
		"--force-device-scale-factor=2",
		"--window-size=1280,800",
		"about:blank",
	}
	if runtime.GOOS == "linux" {
		args = append(args, "--password-store=basic")
	}
	if runtime.GOOS == "darwin" {
		args = append(args, "--use-mock-keychain")
	}

	cmd := exec.Command(bin, args...)
	platform.HideCmd(cmd)
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start chromium (%s): %w", bin, err)
	}
	killTree := platform.BindChildProcessTree(cmd.Process.Pid)

	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()

	deadline := time.NewTimer(20 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()

	for {
		select {
		case werr := <-exited:
			killTree()
			return nil, fmt.Errorf("chromium exited before opening DevToolsActivePort: %v", werr)
		case <-ctx.Done():
			killTree()
			_ = cmd.Process.Kill()
			return nil, ctx.Err()
		case <-deadline.C:
			killTree()
			_ = cmd.Process.Kill()
			return nil, errors.New("timed out waiting for Chromium DevToolsActivePort")
		case <-ticker.C:
			b, rerr := os.ReadFile(portFile)
			if rerr != nil {
				continue
			}
			lines := strings.Split(strings.TrimSpace(string(b)), "\n")
			if len(lines) < 2 {
				continue
			}
			port := strings.TrimSpace(lines[0])
			wsPath := strings.TrimSpace(lines[1])
			if port == "" || wsPath == "" {
				continue
			}
			return &chromiumProc{
				cmd:      cmd,
				wsURL:    fmt.Sprintf("ws://127.0.0.1:%s%s", port, wsPath),
				killTree: killTree,
			}, nil
		}
	}
}

func (p *chromiumProc) Close() {
	if p == nil {
		return
	}
	if p.killTree != nil {
		p.killTree()
	}
	if p.cmd != nil && p.cmd.Process != nil {
		_ = p.cmd.Process.Kill()
	}
}
