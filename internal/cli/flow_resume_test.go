package cli

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

// fakeResumeDaemon records dag.run.resume params; it rejects requests without
// retry_failed the way the daemon rejects a terminal failed run.
func fakeResumeDaemon(t *testing.T) (ipc.Client, func() []app.DAGRunResumeParams) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		cancel()
		t.Fatalf("listen: %v", err)
	}
	var (
		mu   sync.Mutex
		seen []app.DAGRunResumeParams
	)
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method != "dag.run.resume" {
				return nil, fmt.Errorf("unexpected method %s", req.Method)
			}
			var p app.DAGRunResumeParams
			if err := json.Unmarshal(req.Params, &p); err != nil {
				return nil, err
			}
			mu.Lock()
			seen = append(seen, p)
			mu.Unlock()
			if !p.RetryFailed {
				return nil, fmt.Errorf("%w: run %s is failed (terminal); pass retry_failed=true (`kephal flow resume %s --retry-failed`) to re-run only its failed nodes", domain.ErrConflict, p.RunID, p.RunID)
			}
			var snap app.DAGRunSnapshotResult
			snap.Run.ID = p.RunID
			snap.Run.State = "running"
			return snap, nil
		})
	}()
	t.Cleanup(func() {
		cancel()
		_ = ln.Close()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
		}
	})
	return ipc.Client{DataDir: dir}, func() []app.DAGRunResumeParams {
		mu.Lock()
		defer mu.Unlock()
		return append([]app.DAGRunResumeParams(nil), seen...)
	}
}

func TestFlowResumeRetryFailedFlagIsForwarded(t *testing.T) {
	client, seen := fakeResumeDaemon(t)
	var stdout bytes.Buffer
	ioCfg := flowIO{Stdout: &stdout, Stderr: &bytes.Buffer{}}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	if err := runFlowResume(ctx, client, ioCfg, []string{"dag-1", "--retry-failed"}); err != nil {
		t.Fatalf("runFlowResume --retry-failed: %v", err)
	}
	if want := "status: resumed\nrun_id: dag-1\n"; stdout.String() != want {
		t.Fatalf("stdout = %q, want %q", stdout.String(), want)
	}
	if got := seen(); len(got) != 1 || got[0].RunID != "dag-1" || !got[0].RetryFailed {
		t.Fatalf("params = %+v, want run dag-1 with retry_failed", got)
	}
}

// End-to-end through the real daemon handler: a persisted failed run must not
// be reported as resumed.
func TestFlowResumeFailedRunAgainstRealDaemon(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer db.Close()
	application, err := app.New(ctx, dir, db, map[string]agent.Adapter{}, cancel)
	if err != nil {
		t.Fatalf("New app: %v", err)
	}
	defer func() {
		cancel()
		application.Wait()
	}()
	now := time.Now().Unix()
	ended := now
	if err := db.CreateDAGRun(ctx, store.DAGRunRecord{
		ID: "dag-failed", Kind: "flow", WorkflowID: "wf", State: "failed",
		SnapshotJSON: "{}", PropsJSON: "{}", TerminalPortsJSON: "[]",
		Error: "node_failed: IO error: Connection refused", CreatedAt: now, UpdatedAt: now, EndedAt: &ended,
	}, []store.DAGNodeStateRecord{
		{DAGRunID: "dag-failed", NodeID: "n1", State: "done", Attempts: 1, Iterations: 1, LastPortsJSON: `["done"]`, UpdatedAt: now},
		{DAGRunID: "dag-failed", NodeID: "n2", State: "failed", Attempts: 1, Iterations: 1, LastPortsJSON: "[]", UpdatedAt: now},
	}); err != nil {
		t.Fatalf("CreateDAGRun: %v", err)
	}

	sockDir := t.TempDir()
	ln, err := ipc.Listen(sockDir)
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer ln.Close()
	go func() { _ = ipc.Serve(ctx, ln, application.Handle) }()

	var stdout bytes.Buffer
	callCtx, stop := context.WithTimeout(ctx, 10*time.Second)
	defer stop()
	err = runFlowResume(callCtx, ipc.Client{DataDir: sockDir}, flowIO{Stdout: &stdout, Stderr: &bytes.Buffer{}}, []string{"dag-failed", "--retry-interrupted"})
	if err == nil || ExitCode(err) != ExitCodeError {
		t.Fatalf("err = %v (exit %d), want exit %d", err, ExitCode(err), ExitCodeError)
	}
	if !strings.Contains(err.Error(), "terminal") || !strings.Contains(err.Error(), "--retry-failed") {
		t.Fatalf("error %q should say the run is terminal and how to retry", err)
	}
	if stdout.Len() != 0 {
		t.Fatalf("stdout must stay empty on failure, got %q", stdout.String())
	}
	snap, err := db.GetDAGRun(ctx, "dag-failed")
	if err != nil || snap.Run.State != "failed" {
		t.Fatalf("run state after rejected resume = %q (err %v), want failed", snap.Run.State, err)
	}
}

func flowTestEnv(vars map[string]string) func(string) string {
	return func(k string) string { return vars[k] }
}

func noControllingTTY() (io.WriteCloser, error) { return nil, errors.New("no tty") }

// A resume from an agent in another terminal tab (no controlling TTY) sends that
// tab's pane, so the daemon re-attaches the run to it.
func TestFlowResumeFromAgentPaneForwardsCaller(t *testing.T) {
	client, seen := fakeResumeDaemon(t)
	ioCfg := flowIO{
		Stdout:  &bytes.Buffer{},
		Stderr:  &bytes.Buffer{},
		OpenTTY: noControllingTTY,
		GetEnv: flowTestEnv(map[string]string{
			"KEPHAL_PANE_ID":   "cli:vpty-28:1",
			agent.ThreadIDEnv:  "th-28",
			"CLAUDECODE":       "1",
			agent.DAGRunIDEnv:  "",
			agent.DAGNodeIDEnv: "n9",
		}),
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := runFlowResume(ctx, client, ioCfg, []string{"dag-b5ffa506", "--retry-failed"}); err != nil {
		t.Fatalf("runFlowResume: %v", err)
	}
	got := seen()
	if len(got) != 1 || got[0].CallerPaneID != "cli:vpty-28:1" || got[0].CallerThreadID != "th-28" {
		t.Fatalf("resume must forward the resuming pane and thread, got %+v", got)
	}
	if got[0].ParentRunID != "" || got[0].ParentNodeID != "" {
		t.Fatalf("outside a DAG node no parent may be sent, got %+v", got[0])
	}
}

func TestFlowCallerFromEnv(t *testing.T) {
	env := map[string]string{
		"KEPHAL_PANE_ID":   "cli:vpty-29:1",
		agent.DAGRunIDEnv:  "dag-f9ed6555",
		agent.DAGNodeIDEnv: "n1",
	}
	// An agent pane (no TTY) inside a DAG node: pane and parent are both sent.
	c := flowCallerFromEnv(flowIO{GetEnv: flowTestEnv(env), OpenTTY: noControllingTTY})
	if c.paneID != "cli:vpty-29:1" || c.parentRunID != "dag-f9ed6555" || c.parentNodeID != "n1" {
		t.Fatalf("agent caller inside a node = %+v", c)
	}
	// A human at a terminal (controlling TTY) never claims the pane.
	c = flowCallerFromEnv(flowIO{GetEnv: flowTestEnv(env), OpenTTY: func() (io.WriteCloser, error) { return nopWriteCloser{}, nil }})
	if c.paneID != "" || c.parentRunID != "dag-f9ed6555" {
		t.Fatalf("TTY caller = %+v", c)
	}
}

type nopWriteCloser struct{}

func (nopWriteCloser) Write(b []byte) (int, error) { return len(b), nil }
func (nopWriteCloser) Close() error                { return nil }
