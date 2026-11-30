package entry

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"vortex-browser-engine/internal/cef"
	"vortex-browser-engine/internal/engine"
	"vortex-browser-engine/internal/server"
)

// InProcessOptions configures an in-process CEF 158 browser-engine server
// running on a dedicated OS thread inside the main Vortex GUI process so all
// Chromium subprocesses (--type=gpu-process, --type=renderer, --type=utility)
// are direct 1-hop children of the main GUI window process.
type InProcessOptions struct {
	SocketPath     string
	ProfileDir     string
	CEFDir         string
	Language       string
	BackendFactory engine.Factory
}

// InProcessServer manages the lifetime of the single in-process CEF server.
type InProcessServer struct {
	stopOnce sync.Once
	stopCh   chan struct{}
	done     chan struct{}
	mu       sync.Mutex
	err      error
}

var (
	inProcMu     sync.Mutex
	inProcActive *InProcessServer
	inProcUsed   bool
)

// StartInProcess starts (or returns the active) in-process CEF browser-engine
// server listening on opts.SocketPath. Because Chromium/CEF allows only one
// cef_initialize/cef_shutdown cycle per OS process, calling StartInProcess
// after Close returns an error so callers can fall back if needed.
func StartInProcess(ctx context.Context, opts InProcessOptions) (*InProcessServer, error) {
	inProcMu.Lock()
	if inProcActive != nil {
		srv := inProcActive
		inProcMu.Unlock()
		return srv, nil
	}
	// Only enforce single-init guard for the real CEF backend (custom test factories may re-run).
	if opts.BackendFactory == nil && inProcUsed {
		inProcMu.Unlock()
		return nil, errors.New("in-process CEF engine was already shut down in this process")
	}
	if opts.CEFDir != "" {
		_ = os.Setenv("CEF_PATH", opts.CEFDir)
	}
	if opts.ProfileDir != "" {
		_ = os.Setenv("VORTEX_BROWSER_PROFILE", opts.ProfileDir)
	}
	srv := &InProcessServer{
		stopCh: make(chan struct{}),
		done:   make(chan struct{}),
	}
	ready := make(chan struct{})
	var readyOnce sync.Once
	inProcActive = srv
	if opts.BackendFactory == nil {
		inProcUsed = true
	}
	inProcMu.Unlock()

	go func() {
		err := server.Run(server.Options{
			SocketPath:     opts.SocketPath,
			ProfileDir:     opts.ProfileDir,
			Language:       opts.Language,
			BackendFactory: opts.BackendFactory,
			InProcess:      true,
			StopCh:         srv.stopCh,
			OnListening: func() {
				readyOnce.Do(func() { close(ready) })
			},
		})
		srv.mu.Lock()
		srv.err = err
		srv.mu.Unlock()
		inProcMu.Lock()
		if inProcActive == srv {
			inProcActive = nil
		}
		inProcMu.Unlock()
		close(srv.done)
	}()

	select {
	case <-ready:
		return srv, nil
	case <-srv.done:
		srv.mu.Lock()
		err := srv.err
		srv.mu.Unlock()
		if err != nil {
			return nil, err
		}
		return nil, errors.New("in-process browser engine exited before listening")
	case <-ctx.Done():
		srv.Close()
		return nil, ctx.Err()
	}
}

// Close requests clean CEF shutdown (closing tabs and calling cef_shutdown)
// and waits briefly for the dedicated CEF thread to finish.
func (s *InProcessServer) Close() {
	if s == nil {
		return
	}
	s.stopOnce.Do(func() { close(s.stopCh) })
	select {
	case <-s.done:
	case <-time.After(3 * time.Second):
	}
}

// Done closes when the in-process server goroutine has exited.
func (s *InProcessServer) Done() <-chan struct{} { return s.done }

// MaybeExecuteSubprocess checks whether this process was spawned by CEF as a
// renderer/GPU/utility child process (`--type=...`). If so, it locks the OS
// thread, enters cef_execute_process, and returns (true, exitCode).
// Call at the very top of main() before initializing GUI/CLI state.
func MaybeExecuteSubprocess() (bool, int) {
	hasType := false
	for _, a := range os.Args[1:] {
		if strings.HasPrefix(a, "--type=") {
			hasType = true
			break
		}
	}
	if !hasType {
		return false, 0
	}
	runtime.LockOSThread()
	return cef.MaybeExecuteSubprocess()
}

// RunCLI runs the pure-Go CEF 158 / CDP browser-engine server (`vortex browser-engine`).
func RunCLI(args []string) error {
	runtime.LockOSThread()
	fs := flag.NewFlagSet("browser-engine", flag.ContinueOnError)
	sock := fs.String("socket", filepath.Join(os.TempDir(), "vortex-browser-engine.sock"), "private AF_UNIX socket path")
	profile := fs.String("profile", "", "browser profile directory")
	printCefDir := fs.Bool("print-cef-dir", false, "print resolved CEF runtime directory and exit")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *printCefDir {
		fmt.Println(cef.ResolveCEFDir())
		return nil
	}
	profDir := *profile
	if profDir == "" {
		profDir = os.Getenv("VORTEX_BROWSER_PROFILE")
	}
	if profDir == "" {
		profDir = filepath.Join(os.TempDir(), "vortex-browser-profile")
	}
	return server.Run(server.Options{
		SocketPath: *sock,
		ProfileDir: profDir,
		OnListening: func() {
			_, _ = os.Stdout.WriteString("listening\n")
			_ = os.Stdout.Sync()
		},
	})
}
