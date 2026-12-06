package browser

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	cefentry "kephal-browser-engine/entry"
)

type guiInProcHandle interface {
	Close()
	Done() <-chan struct{}
}

// GUIInProcessHost optionally hosts the CEF 158 browser-engine inside the
// Windows GUI process when KEPHAL_BROWSER_OUT_OF_PROCESS=0 is set.
// Listening on EngineSocketPath(dataDir) lets the detached Kephal Daemon keep
// zero CEF dependencies while transparently attaching via DialSidecar and lets
// Chromium GPU/renderer children stay 1-hop children of the foreground GUI.
type GUIInProcessHost struct {
	mu          sync.Mutex
	srv         guiInProcHandle
	shouldHost  func() bool
	startServer func(ctx context.Context, opts cefentry.InProcessOptions) (guiInProcHandle, error)
}

// ShouldHostInProcessInGUI reports whether this process should host CEF
// in-process inside the GUI (Windows + KEPHAL_BROWSER_OUT_OF_PROCESS=0).
func ShouldHostInProcessInGUI() bool {
	if runtime.GOOS != "windows" {
		return false
	}
	if strings.TrimSpace(os.Getenv("KEPHAL_BROWSER_OUT_OF_PROCESS")) != "0" {
		return false
	}
	if exe, err := os.Executable(); err == nil && isGoTestBinary(exe) {
		return false
	}
	return true
}

// Ensure starts the GUI-hosted in-process CEF server on EngineSocketPath(dataDir)
// if enabled and no browser engine is already listening on that socket.
// Errors are non-fatal: returning nil lets the Daemon fall back to spawning the
// out-of-process browser-engine sidecar.
func (h *GUIInProcessHost) Ensure(ctx context.Context, dataDir string) error {
	if h == nil || strings.TrimSpace(dataDir) == "" {
		return nil
	}
	should := h.shouldHost
	if should == nil {
		should = ShouldHostInProcessInGUI
	}
	if !should() {
		return nil
	}

	h.mu.Lock()
	defer h.mu.Unlock()

	if h.srv != nil {
		select {
		case <-h.srv.Done():
			h.srv = nil
		default:
			return nil
		}
	}

	sockPath := EngineSocketPath(dataDir)
	// If an existing sidecar (or previous engine) is already accepting connections,
	// reuse it rather than removing/replacing its socket.
	if probe, err := net.DialTimeout("unix", sockPath, 120*time.Millisecond); err == nil {
		_ = probe.Close()
		return nil
	}

	profileDir := filepath.Join(dataDir, "browser-profile")
	language := loadBrowserLanguage(dataDir)
	opts := cefentry.InProcessOptions{
		SocketPath: sockPath,
		ProfileDir: profileDir,
		Language:   language,
	}

	startFn := h.startServer
	if startFn == nil {
		eng, err := ResolveInstalledEngine(dataDir)
		if err != nil || eng.Override || eng.CEFDir == "" {
			return nil
		}
		opts.CEFDir = eng.CEFDir
		startFn = func(ctx context.Context, o cefentry.InProcessOptions) (guiInProcHandle, error) {
			return cefentry.StartInProcess(ctx, o)
		}
	}

	srv, err := startFn(ctx, opts)
	if err != nil {
		// Non-fatal: let Daemon fall back to out-of-process sidecar.
		return nil
	}
	h.srv = srv
	return nil
}

// Close shuts down the GUI-hosted in-process CEF server if one was started.
func (h *GUIInProcessHost) Close() {
	if h == nil {
		return
	}
	h.mu.Lock()
	srv := h.srv
	h.srv = nil
	h.mu.Unlock()
	if srv != nil {
		srv.Close()
	}
}
