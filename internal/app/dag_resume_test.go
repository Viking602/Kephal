package app

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/tern"
)

func newDAGResumeTestApp(t *testing.T) (context.Context, *App) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		cancel()
		t.Fatalf("open store: %v", err)
	}
	application, err := New(ctx, dir, db, map[string]agent.Adapter{}, cancel)
	if err != nil {
		cancel()
		_ = db.Close()
		t.Fatalf("New app: %v", err)
	}
	t.Cleanup(func() {
		cancel()
		application.Wait()
		_ = db.Close()
	})
	return ctx, application
}

// twoNodeResumeWorkflow mirrors the real-world case: n1 (expensive shell build)
// feeds n2 (agent node that failed because the model gateway was down).
func twoNodeResumeWorkflow() tern.ResolvedWorkflow {
	return tern.ResolvedWorkflow{
		Workflow: tern.DAGWorkflow{
			ID:   "resume_failed_test",
			Name: "resume failed test",
			Nodes: []tern.DAGNode{
				{ID: "n1", Title: "build", Kind: "shell", Runner: "shell", Outputs: []string{"done"}},
				{ID: "n2", Title: "review", Kind: "agent", Runner: "pi", Outputs: []string{"done"}},
			},
			Edges: []tern.DAGEdge{{From: "n1", FromPort: "done", To: "n2"}},
		},
		Nodes: []tern.ResolvedNode{
			{ID: "n1", Title: "build", Kind: "shell", Runner: "shell", RunnerKind: "exec", Outputs: []string{"done"}},
			{ID: "n2", Title: "review", Kind: "agent", Runner: "pi", RunnerKind: "exec", Outputs: []string{"done"}},
		},
	}
}

func waitDAGRunState(t *testing.T, ctx context.Context, application *App, runID string, want tern.DAGRunExecState) store.DAGRunSnapshot {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		snap, err := application.db.GetDAGRun(ctx, runID)
		if err != nil {
			t.Fatalf("GetDAGRun: %v", err)
		}
		if tern.DAGRunExecState(snap.Run.State) == want {
			// Wait for the controller goroutine to exit so ResumeRun sees no live controller.
			application.dag.mu.Lock()
			live := application.dag.controllers[runID] != nil
			application.dag.mu.Unlock()
			if !live || !want.IsTerminal() {
				return snap
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("run %s did not reach %s (state=%s error=%q)", runID, want, snap.Run.State, snap.Run.Error)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func dagNodeState(snap store.DAGRunSnapshot, nodeID string) store.DAGNodeStateRecord {
	for _, ns := range snap.Nodes {
		if ns.NodeID == nodeID {
			return ns
		}
	}
	return store.DAGNodeStateRecord{}
}

func TestDAGResumeFailedRunRetriesOnlyFailedNode(t *testing.T) {
	ctx, application := newDAGResumeTestApp(t)

	var (
		mu        sync.Mutex
		calls     = map[string]int{}
		gatewayUp bool
		n2Up      []dagUpstreamContext
	)
	application.dag.setTestRunner(nodeRunnerFunc(func(_ context.Context, at nodeAttemptSpec) ([]string, string, []string, error) {
		mu.Lock()
		defer mu.Unlock()
		calls[at.Node.ID]++
		switch at.Node.ID {
		case "n1":
			return []string{"done"}, "build ok", []string{"build/report.txt"}, nil
		default:
			if !gatewayUp {
				return nil, "", nil, errors.New("IO error: Connection refused")
			}
			n2Up = at.Upstreams
			return []string{"done"}, "review ok", nil, nil
		}
	}))

	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: twoNodeResumeWorkflow(), Cwd: t.TempDir(), Goal: "g"})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	runID := snap.Run.ID
	failed := waitDAGRunState(t, ctx, application, runID, tern.RunFailed)
	if got := dagNodeState(failed, "n2").State; got != string(tern.NodeFailed) {
		t.Fatalf("n2 state = %s, want failed", got)
	}

	// Without the flag: a clear conflict error, never a silent "resumed".
	if _, err := application.dag.ResumeRun(ctx, runID, DAGResumeOptions{}); !errors.Is(err, domain.ErrConflict) || !strings.Contains(err.Error(), "--retry-failed") {
		t.Fatalf("ResumeRun(failed, no flag) err = %v, want ErrConflict mentioning --retry-failed", err)
	}
	// --retry-interrupted alone does not reopen a failed run either.
	if _, err := application.dag.ResumeRun(ctx, runID, DAGResumeOptions{RetryInterrupted: true}); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("ResumeRun(failed, retry_interrupted) err = %v, want ErrConflict", err)
	}
	if st := waitDAGRunState(t, ctx, application, runID, tern.RunFailed); st.Run.State != string(tern.RunFailed) {
		t.Fatalf("run state changed after rejected resume: %s", st.Run.State)
	}

	mu.Lock()
	gatewayUp = true
	mu.Unlock()
	resumed, err := application.dag.ResumeRun(ctx, runID, DAGResumeOptions{RetryFailed: true})
	if err != nil {
		t.Fatalf("ResumeRun(retry_failed): %v", err)
	}
	if resumed.Run.State != string(tern.RunRunning) || resumed.Run.Error != "" || resumed.Run.EndedAt != nil {
		t.Fatalf("resumed run = state %s error %q ended %v, want running/no error/no ended_at", resumed.Run.State, resumed.Run.Error, resumed.Run.EndedAt)
	}
	n2 := dagNodeState(resumed, "n2")
	if n2.State != string(tern.NodeRunning) || n2.Attempts != 2 || n2.Iterations != 1 {
		t.Fatalf("n2 after resume = %+v, want running attempt 2 iteration 1", n2)
	}

	done := waitDAGRunState(t, ctx, application, runID, tern.RunCompleted)
	mu.Lock()
	defer mu.Unlock()
	if calls["n1"] != 1 {
		t.Fatalf("n1 executed %d times, want 1 (completed upstream must not re-run)", calls["n1"])
	}
	if calls["n2"] != 2 {
		t.Fatalf("n2 executed %d times, want 2", calls["n2"])
	}
	if len(n2Up) != 1 || n2Up[0].NodeID != "n1" || n2Up[0].Summary != "build ok" || len(n2Up[0].Artifacts) != 1 {
		t.Fatalf("n2 upstream context on retry = %+v, want n1 summary/artifacts preserved", n2Up)
	}
	if n1 := dagNodeState(done, "n1"); n1.State != string(tern.NodeDone) || n1.Attempts != 1 {
		t.Fatalf("n1 final = %+v, want done with 1 attempt", n1)
	}
	var n2Attempts []string
	for _, att := range done.Attempts {
		if att.NodeID == "n2" {
			n2Attempts = append(n2Attempts, att.State)
		}
	}
	if strings.Join(n2Attempts, ",") != "failed,done" {
		t.Fatalf("n2 attempt history = %v, want [failed done]", n2Attempts)
	}

	// A completed run stays non-resumable, even with --retry-failed.
	if _, err := application.dag.ResumeRun(ctx, runID, DAGResumeOptions{RetryFailed: true}); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("ResumeRun(completed) err = %v, want ErrConflict", err)
	}
}

// A failing node cancels its parallel siblings; --retry-failed must relaunch
// those orphaned running nodes too, or the resumed run would hang forever.
func TestDAGResumeFailedRunRelaunchesCancelledSiblings(t *testing.T) {
	ctx, application := newDAGResumeTestApp(t)
	wf := twoNodeResumeWorkflow()
	wf.Workflow.Nodes = append(wf.Workflow.Nodes, tern.DAGNode{ID: "n3", Title: "slow", Kind: "shell", Runner: "shell", Outputs: []string{"done"}})
	wf.Workflow.Edges = append(wf.Workflow.Edges, tern.DAGEdge{From: "n1", FromPort: "done", To: "n3"})
	wf.Nodes = append(wf.Nodes, tern.ResolvedNode{ID: "n3", Title: "slow", Kind: "shell", Runner: "shell", RunnerKind: "exec", Outputs: []string{"done"}})

	var (
		mu    sync.Mutex
		calls = map[string]int{}
		retry bool
	)
	application.dag.setTestRunner(nodeRunnerFunc(func(rctx context.Context, at nodeAttemptSpec) ([]string, string, []string, error) {
		mu.Lock()
		calls[at.Node.ID]++
		second := retry
		mu.Unlock()
		switch {
		case at.Node.ID == "n1":
			return []string{"done"}, "build ok", nil, nil
		case second:
			return []string{"done"}, at.Node.ID + " ok", nil, nil
		case at.Node.ID == "n3":
			<-rctx.Done() // cancelled when n2 fails the run
			return nil, "", nil, rctx.Err()
		default:
			return nil, "", nil, errors.New("IO error: Connection refused")
		}
	}))

	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: wf, Cwd: t.TempDir(), Goal: "g"})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	runID := snap.Run.ID
	failed := waitDAGRunState(t, ctx, application, runID, tern.RunFailed)
	if got := dagNodeState(failed, "n3").State; got != string(tern.NodeRunning) {
		t.Fatalf("n3 state after run failure = %s, want orphaned running", got)
	}

	mu.Lock()
	retry = true
	mu.Unlock()
	if _, err := application.dag.ResumeRun(ctx, runID, DAGResumeOptions{RetryFailed: true}); err != nil {
		t.Fatalf("ResumeRun(retry_failed): %v", err)
	}
	done := waitDAGRunState(t, ctx, application, runID, tern.RunCompleted)
	mu.Lock()
	defer mu.Unlock()
	if calls["n1"] != 1 || calls["n2"] != 2 || calls["n3"] != 2 {
		t.Fatalf("calls = %v, want n1=1 n2=2 n3=2", calls)
	}
	for _, att := range done.Attempts {
		if att.State == "running" {
			t.Fatalf("attempt %s#%d left open as running", att.NodeID, att.Attempt)
		}
		if att.NodeID == "n3" && att.Attempt == 1 && att.State != "interrupted" {
			t.Fatalf("orphaned n3 attempt 1 state = %s, want interrupted", att.State)
		}
	}
}

// dagRPC drives one daemon RPC through App.Handle and decodes its result.
func dagRPC(t *testing.T, ctx context.Context, application *App, method string, payload, out any) {
	t.Helper()
	raw, _ := json.Marshal(payload)
	res, err := application.Handle(ctx, ipc.Request{Method: method, Params: raw})
	if err != nil {
		t.Fatalf("%s: %v", method, err)
	}
	b, _ := json.Marshal(res)
	if err := json.Unmarshal(b, out); err != nil {
		t.Fatalf("decode %s: %v", method, err)
	}
}

// A session that moved to another terminal tab resumes the run from there: the
// run must follow it to the new pane instead of staying with the closed tab.
func TestDAGResumeFromAnotherPaneReattachesCaller(t *testing.T) {
	ctx, application := newDAGResumeTestApp(t)

	var (
		mu        sync.Mutex
		gatewayUp bool
	)
	application.dag.setTestRunner(nodeRunnerFunc(func(_ context.Context, at nodeAttemptSpec) ([]string, string, []string, error) {
		mu.Lock()
		defer mu.Unlock()
		if at.Node.ID == "n2" && !gatewayUp {
			return nil, "", nil, errors.New("IO error: Connection refused")
		}
		return []string{"done"}, "ok", nil, nil
	}))

	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{
		Workflow:     twoNodeResumeWorkflow(),
		Cwd:          t.TempDir(),
		Goal:         "g",
		CallerKind:   "cli",
		CallerPaneID: "cli:vpty-20:1",
		Caller:       &DAGAgentMeta{Source: "cli"},
	})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	runID := snap.Run.ID
	waitDAGRunState(t, ctx, application, runID, tern.RunFailed)

	// No session identity (a plain shell resume) keeps the original caller.
	if c := application.dagResumeCaller(ctx, DAGRunResumeParams{RunID: runID}); c != nil {
		t.Fatalf("resume without identity must not re-attach, got %+v", c)
	}

	mu.Lock()
	gatewayUp = true
	mu.Unlock()
	var resumed DAGRunSnapshotResult
	dagRPC(t, ctx, application, "dag.run.resume", DAGRunResumeParams{
		RunID:        runID,
		RetryFailed:  true,
		CallerPaneID: "cli:vpty-28:1",
		CallerAgent:  "claude",
	}, &resumed)
	if resumed.Run.CallerPaneID != "cli:vpty-28:1" {
		t.Fatalf("resumed run must follow the resuming pane, got %q", resumed.Run.CallerPaneID)
	}
	done := waitDAGRunState(t, ctx, application, runID, tern.RunCompleted)
	if done.Run.CallerPaneID != "cli:vpty-28:1" {
		t.Fatalf("scheduler steps must keep the re-attached caller, got %q", done.Run.CallerPaneID)
	}
	if meta := readDAGCallerFile(done.Run.RunDir); meta == nil || meta.Runtime != "claude" {
		t.Fatalf("caller.json must describe the resuming session, got %+v", meta)
	}

	// A resume of a live run from yet another pane only moves its caller.
	now := time.Now().Unix()
	if err := application.db.CreateDAGRun(ctx, store.DAGRunRecord{
		ID: "dag-live", Kind: "flow", WorkflowID: "wf", State: "running", SnapshotJSON: "{}", PropsJSON: "{}",
		TerminalPortsJSON: "[]", CallerKind: "cli", CallerPaneID: "cli:vpty-20:1", CreatedAt: now, UpdatedAt: now,
	}, nil); err != nil {
		t.Fatalf("CreateDAGRun: %v", err)
	}
	application.dag.mu.Lock()
	application.dag.controllers["dag-live"] = &dagRunController{}
	application.dag.mu.Unlock()
	live, err := application.dag.ResumeRun(ctx, "dag-live", DAGResumeOptions{Caller: &DAGResumeCaller{PaneID: "cli:vpty-31:1"}})
	application.dag.mu.Lock()
	delete(application.dag.controllers, "dag-live")
	application.dag.mu.Unlock()
	if err != nil || live.Run.CallerPaneID != "cli:vpty-31:1" || live.Run.State != "running" {
		t.Fatalf("live resume must only re-attach the caller, got %+v err=%v", live.Run, err)
	}
}

// A run started from inside another run's node inherits the parent's caller pane
// and records the parent; runs from before that are linked by their node thread.
func TestDAGNestedRunInheritsParentCaller(t *testing.T) {
	ctx, application := newDAGResumeTestApp(t)
	application.dag.setTestRunner(nodeRunnerFunc(func(context.Context, nodeAttemptSpec) ([]string, string, []string, error) {
		return []string{"done"}, "ok", nil, nil
	}))
	now := time.Now().Unix()
	if err := application.db.CreateDAGRun(ctx, store.DAGRunRecord{
		ID: "dag-parent", Kind: "flow", WorkflowID: "wf", State: "running", SnapshotJSON: "{}", PropsJSON: "{}",
		TerminalPortsJSON: "[]", CallerKind: "cli", CallerPaneID: "cli:vpty-29:1", RunDir: t.TempDir(), CreatedAt: now, UpdatedAt: now,
	}, []store.DAGNodeStateRecord{{DAGRunID: "dag-parent", NodeID: "n1", State: "running", Attempts: 1, Iterations: 1, LastPortsJSON: "[]", UpdatedAt: now}}); err != nil {
		t.Fatalf("CreateDAGRun parent: %v", err)
	}
	if err := application.db.AppendDAGNodeAttempt(ctx, store.DAGNodeAttemptRecord{
		DAGRunID: "dag-parent", NodeID: "n1", Attempt: 1, Iteration: 1, ThreadID: "th-node", State: "running",
		SelectedPortsJSON: "[]", ArtifactsJSON: "[]", StartedAt: now,
	}); err != nil {
		t.Fatalf("AppendDAGNodeAttempt: %v", err)
	}

	p := DAGRunStartParams{CallerKind: "cli", CallerThreadID: "th-node", ParentRunID: "dag-parent", ParentNodeID: "n1", Depth: 2}
	application.inheritDAGParentCaller(ctx, &p)
	if p.CallerPaneID != "cli:vpty-29:1" || p.ParentRunID != "dag-parent" {
		t.Fatalf("nested start must inherit the parent's pane, got %+v", p)
	}
	meta := application.buildInitialDAGCallerMeta(p)
	if meta.ParentRunID != "dag-parent" || meta.ParentNodeID != "n1" {
		t.Fatalf("caller.json must record the parent, got %+v", meta)
	}
	unknown := DAGRunStartParams{CallerPaneID: "cli:vpty-1:1", ParentRunID: "dag-missing", ParentNodeID: "n1"}
	application.inheritDAGParentCaller(ctx, &unknown)
	if unknown.CallerPaneID != "cli:vpty-1:1" || unknown.ParentRunID != "" || unknown.ParentNodeID != "" {
		t.Fatalf("an unknown parent must be dropped, got %+v", unknown)
	}

	child, err := application.dag.StartRun(ctx, dagRunStartSpec{
		Workflow: twoNodeResumeWorkflow(), Cwd: t.TempDir(), CallerKind: "cli", CallerPaneID: p.CallerPaneID, Caller: meta, Depth: p.Depth,
	})
	if err != nil {
		t.Fatalf("StartRun child: %v", err)
	}
	waitDAGRunState(t, ctx, application, child.Run.ID, tern.RunCompleted)

	// Legacy nested run: caller.json only carries the node agent's thread.
	legacyDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(legacyDir, "caller.json"), []byte(`{"runtime":"claude","thread_id":"th-node","source":"thread"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := application.db.CreateDAGRun(ctx, store.DAGRunRecord{
		ID: "dag-legacy", Kind: "flow", WorkflowID: "wf", State: "running", SnapshotJSON: "{}", PropsJSON: "{}",
		TerminalPortsJSON: "[]", CallerKind: "cli", RunDir: legacyDir, CreatedAt: now + 1, UpdatedAt: now + 1,
	}, nil); err != nil {
		t.Fatalf("CreateDAGRun legacy: %v", err)
	}

	var list DAGRunListResult
	dagRPC(t, ctx, application, "dag.run.list", DAGRunListParams{}, &list)
	byID := map[string]store.DAGRunRecord{}
	for _, r := range list.Runs {
		byID[r.ID] = r
	}
	if got := byID[child.Run.ID]; got.ParentRunID != "dag-parent" || got.CallerPaneID != "cli:vpty-29:1" {
		t.Fatalf("nested run must list its parent and inherited pane, got %+v", got)
	}
	if got := byID["dag-legacy"]; got.ParentRunID != "dag-parent" || got.CallerPaneID != "cli:vpty-29:1" || got.CallerThreadID != "th-node" {
		t.Fatalf("legacy nested run must be linked by its node thread, got %+v", got)
	}
	if got := byID["dag-parent"]; got.ParentRunID != "" {
		t.Fatalf("parent must stay top level, got %+v", got)
	}
	stored, err := application.db.GetDAGRun(ctx, "dag-legacy")
	if err != nil || stored.Run.CallerPaneID != "" {
		t.Fatalf("legacy derivation is listing-only, stored=%q err=%v", stored.Run.CallerPaneID, err)
	}
}

// A sidebar history clear deletes only the finished runs it names.
func TestDAGRunDeleteFinishedRunIDsSkipsLiveRuns(t *testing.T) {
	ctx, application := newDAGResumeTestApp(t)
	now := time.Now().Unix()
	for _, r := range []store.DAGRunRecord{
		{ID: "dag-done", State: "completed"},
		{ID: "dag-live", State: "running"},
		{ID: "dag-other", State: "failed"},
	} {
		r.Kind, r.WorkflowID, r.SnapshotJSON, r.PropsJSON, r.TerminalPortsJSON, r.CreatedAt, r.UpdatedAt = "flow", "wf", "{}", "{}", "[]", now, now
		if err := application.db.CreateDAGRun(ctx, r, nil); err != nil {
			t.Fatalf("CreateDAGRun %s: %v", r.ID, err)
		}
	}
	var res DAGRunListResult
	dagRPC(t, ctx, application, "dag.run.delete", DAGRunDeleteParams{FinishedRunIDs: []string{"dag-done", "dag-live"}}, &res)
	left := map[string]bool{}
	for _, r := range res.Runs {
		left[r.ID] = true
	}
	if left["dag-done"] || !left["dag-live"] || !left["dag-other"] {
		t.Fatalf("only the named finished run may be deleted, left=%v", left)
	}
}
