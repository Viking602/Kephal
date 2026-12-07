package ui

import (
	"context"
	"sync/atomic"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

func TestCloseCLIBuiltinTabDoesNotReattachOrToastRecordNotFound(t *testing.T) {
	sockDir := t.TempDir()
	ln, err := ipc.Listen(sockDir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var attachCalls atomic.Int32
	var closeCalls atomic.Int32
	closeGate := make(chan struct{})
	closedOnServer := atomic.Bool{}

	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			switch req.Method {
			case "tern.pty.attach":
				attachCalls.Add(1)
				if closedOnServer.Load() {
					return nil, domain.ErrNotFound
				}
				return app.TerminalAttachment{Protocol: app.NativeTerminalProtocol}, nil
			case "tern.pty.stream":
				if closedOnServer.Load() {
					return nil, domain.ErrNotFound
				}
				return ipc.Stream(func(_ context.Context, emit func(any) error) error {
					return emit(app.TerminalFrame{Sequence: 1})
				}), nil
			case "tern.close":
				closeCalls.Add(1)
				closedOnServer.Store(true)
				<-closeGate
				return true, nil
			case "tern.status":
				return app.TernStatus{Available: true}, nil
			default:
				return true, nil
			}
		})
	}()

	s := demoDesktop()
	s.ctx = ctx
	s.connected = true
	s.client = ipc.Client{DataDir: sockDir}
	s.writes = make(chan func(context.Context), 16)
	// Closing the tab persists the workspace layout from a writer goroutine
	// that flushes layout.json into sockDir when ctx ends; join it before
	// TempDir cleanup.
	defer func() {
		cancel()
		if s.layoutDone != nil {
			<-s.layoutDone
		}
	}()
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case fn := <-s.writes:
				fn(ctx)
			}
		}
	}()

	const blockID = "vpty-test-close-1"
	s.workbench.mode = workbenchCLI
	s.workbench.cliMode = true
	s.workbench.ternLoaded = true
	s.workbench.ternFetchedAt = time.Now()
	s.workbench.activeBlockID = blockID
	s.workbench.ternStatus = app.TernStatus{
		Available: true,
		Tabs: []app.TernTab{
			{
				BlockID:    blockID,
				Title:      "SHELL CLI",
				AgentKind:  "shell",
				HostKind:   domain.CLITermHostBuiltin,
				HostID:     domain.CLITermHostBuiltin,
				HostLabel:  "内置终端",
				ShellLabel: "zsh",
				Live:       true,
			},
		},
	}

	// Simulate clicking the close button while tern.close is still in flight on the server.
	s.closeTernTab(blockID)
	// Duplicate rapid click must be ignored.
	s.closeTernTab(blockID)

	// Render multiple UI frames immediately while tern.close is blocked on closeGate:
	// before the fix, cliBuiltinTerminalViewport would re-render the still-present tab
	// and call tern.pty.attach against the already-deleted backend block, flashing "record not found".
	tt := ui.NewTester(s.view, 1200, 800)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	if len(s.workbench.ternStatus.Tabs) != 0 {
		t.Fatalf("expected tab optimistically removed immediately on close, got %+v", s.workbench.ternStatus.Tabs)
	}
	if s.workbench.activeBlockID != "" {
		t.Fatalf("expected activeBlockID cleared when last tab closed, got %q", s.workbench.activeBlockID)
	}
	if got := attachCalls.Load(); got != 0 {
		t.Fatalf("expected 0 tern.pty.attach calls after closing tab, got %d", got)
	}
	if s.topToast.msg != "" || s.topToast.pendingMsg != "" || tt.HasText("record not found") {
		t.Fatalf("unexpected error toast on close: %+v", s.topToast)
	}

	// Unblock tern.close and verify it was called exactly once.
	close(closeGate)
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && closeCalls.Load() == 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if got := closeCalls.Load(); got != 1 {
		t.Fatalf("expected exactly 1 tern.close RPC despite double-click, got %d", got)
	}

	// The terminal stream can see a close between selection and subscription.
	var reported error
	stopped := false
	cCtx, cCancel := context.WithTimeout(ctx, time.Second)
	defer cCancel()
	view := &nativeTerminalView{
		client: s.client, prefix: "tern.pty.",
		ctx:    cCtx,
		cancel: cCancel,
		params: func(control app.TerminalControl) any {
			return app.CLITerminalPTYParams{BlockID: blockID, Attachment: "att-1", TerminalControl: control}
		},
		report:  func(err error) { reported = err },
		stopped: func() { stopped = true },
	}
	view.watch()
	if !stopped {
		t.Fatalf("not_found must stop the terminal stream")
	}
	if reported != nil {
		t.Fatalf("expected not_found on closed PTY frame read to NOT report error toast, got %v", reported)
	}
}
