package app

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

type askHoldRuntime struct {
	started chan agent.Spec
	release chan struct{}
}

func (r *askHoldRuntime) Probe(context.Context) agent.Info {
	return agent.Info{Name: "FakeAGY", Available: true}
}

func (r *askHoldRuntime) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	_ = sink.Bound("agy-sess-"+spec.Thread.ID, "gemini-2.5-pro")
	_ = sink.Started("turn-" + spec.Run.ID)
	_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "streaming background output", Status: "inProgress"})
	select {
	case r.started <- spec:
	default:
	}
	select {
	case <-r.release:
		_ = sink.Update(agent.Update{ID: "msg-1", Kind: "assistant", Title: "AGY", Text: "streaming background output — done", Status: "completed"})
		return agent.Result(domain.Completed, "done")
	case c := <-controls:
		if c.Kind == "cancel" {
			return agent.Result(domain.Cancelled, "cancelled")
		}
		return agent.Result(domain.Completed, "done")
	case <-ctx.Done():
		return agent.Result(domain.Interrupted, "stopped")
	}
}

func TestAppAskUserToolInteractiveRoundTripAndBackgroundSnapshot(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	dir := t.TempDir()
	projDir := filepath.Join(dir, "workspace")
	if err := os.MkdirAll(projDir, 0o755); err != nil {
		t.Fatal(err)
	}
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	rt := &askHoldRuntime{
		started: make(chan agent.Spec, 4),
		release: make(chan struct{}),
	}
	a, err := New(ctx, dir, db, map[string]agent.Adapter{
		"agy":   rt,
		"codex": rt,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		close(rt.release)
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, params any, out any) error {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		res, err := a.Handle(ctx, ipc.Request{Version: ipc.Version, RequestID: domain.ID(), CommandID: cmdID, Method: method, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				return err
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	var proj domain.Project
	if err := call("project.import", "proj-ask-001", ProjectParams{Path: projDir}, &proj); err != nil {
		t.Fatal(err)
	}
	var t1, t2 domain.Thread
	if err := call("thread.create", "thr-ask-001", CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "AGY Session"}, &t1); err != nil {
		t.Fatal(err)
	}
	if err := call("thread.create", "thr-ask-002", CreateParams{ProjectID: proj.ID, Runtime: "codex", Title: "Codex Session"}, &t2); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-ask-001", TextParams{ThreadID: t1.ID, Text: "Please plan this"}, nil); err != nil {
		t.Fatal(err)
	}

	var spec agent.Spec
	select {
	case spec = <-rt.started:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for AGY run to start")
	}
	if spec.Tools == nil || spec.Tools.Token == "" {
		t.Fatal("expected live tool grant on running AGY session")
	}
	if !strings.Contains(spec.Run.Input, "<vortex_interactive_ask>") {
		t.Fatalf("expected first AGY turn to receive one-time interactive ask guidance, got %q", spec.Run.Input)
	}
	// Second check on same thread should NOT inject duplicate hint.
	if second := a.appendInteractiveAskContext(t1, true, "next turn"); second != "next turn" {
		t.Fatalf("expected second turn on same thread to omit hint, got %q", second)
	}
	// Codex must never receive the headless fallback hint.
	if codexIn := a.appendInteractiveAskContext(t2, true, "codex turn"); codexIn != "codex turn" {
		t.Fatalf("expected codex to omit hint, got %q", codexIn)
	}

	// Invoke tool.ask_user with mixed structured + string options (AGY/Claude/Codex compatible).
	rawQuestions := json.RawMessage(`[
		{"id":"env","header":"Deploy","question":"Target environment?","options":[{"label":"Staging","description":"Pre-prod"},{"label":"Prod","description":"Live"}]},
		{"header":"Checks","question":"Which checks to run?","is_multi_select":true,"options":["vet","unit","e2e"]}
	]`)
	var openRes AskUserResult
	if err := call("tool.ask_user", "", ToolParams{
		Token:       spec.Tools.Token,
		Questions:   rawQuestions,
		WaitSeconds: 1,
	}, &openRes); err != nil {
		t.Fatalf("tool.ask_user failed: %v", err)
	}
	if openRes.Status != "pending" || openRes.ApprovalID == "" {
		t.Fatalf("expected pending approval from initial short wait, got %+v", openRes)
	}

	// Verify Snapshot for OTHER thread t2 STILL returns t1's live ExtraTimelines AND t1's pending approval!
	var snap domain.Snapshot
	if err := call("snapshot", "", ThreadParams{ThreadID: t2.ID}, &snap); err != nil {
		t.Fatalf("snapshot failed: %v", err)
	}
	bgTL, hasBG := snap.ExtraTimelines[t1.ID]
	if !hasBG || len(bgTL.Entries) == 0 {
		t.Fatalf("expected Snapshot(t2) to include live background timeline for running t1, got %+v", snap.ExtraTimelines)
	}
	var foundAppr *domain.Approval
	for i := range snap.Approvals {
		if snap.Approvals[i].ID == openRes.ApprovalID {
			foundAppr = &snap.Approvals[i]
			break
		}
	}
	if foundAppr == nil {
		t.Fatalf("expected Snapshot(t2) to include pending ask_user approval from t1, got %+v", snap.Approvals)
	}
	if foundAppr.Method != "item/tool/requestUserInput" || foundAppr.ThreadID != t1.ID {
		t.Fatalf("unexpected approval metadata: %+v", foundAppr)
	}
	if !strings.Contains(foundAppr.Summary, `"multiSelect":true`) || !strings.Contains(foundAppr.Summary, `"label":"vet"`) {
		t.Fatalf("expected normalized multiSelect & string options in approval summary, got %s", foundAppr.Summary)
	}

	// Start long-poll wait in background goroutine, then submit answer via approval.decide.
	waitDone := make(chan AskUserResult, 1)
	waitErr := make(chan error, 1)
	go func() {
		var res AskUserResult
		err := call("tool.ask_user_wait", "", ToolParams{
			Token:       spec.Tools.Token,
			ID:          openRes.ApprovalID,
			WaitSeconds: 15,
		}, &res)
		if err != nil {
			waitErr <- err
			return
		}
		waitDone <- res
	}()

	time.Sleep(40 * time.Millisecond)
	answerDecision := `answer:{"env":["Staging"],"q2":["vet","e2e"]}`
	if err := call("approval.decide", "decide-ask-001", ApprovalParams{
		ID:       foundAppr.ID,
		Digest:   foundAppr.Digest,
		Decision: answerDecision,
	}, nil); err != nil {
		t.Fatalf("approval.decide failed: %v", err)
	}

	select {
	case err := <-waitErr:
		t.Fatalf("tool.ask_user_wait returned error: %v", err)
	case ans := <-waitDone:
		if ans.Status != "answered" || ans.Declined {
			t.Fatalf("expected answered status, got %+v", ans)
		}
		if len(ans.Answers["env"]) != 1 || ans.Answers["env"][0] != "Staging" {
			t.Fatalf("unexpected env answer: %+v", ans.Answers)
		}
		if len(ans.Answers["q2"]) != 2 || ans.Answers["q2"][0] != "vet" || ans.Answers["q2"][1] != "e2e" {
			t.Fatalf("unexpected multi-select answer: %+v", ans.Answers)
		}
		if len(ans.Details) != 2 || !strings.Contains(ans.Summary, "Staging") {
			t.Fatalf("expected rich details and summary, got %+v", ans)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for tool.ask_user_wait to wake after approval.decide")
	}

	// Pending approval must be cleared after resolution.
	var snapAfter domain.Snapshot
	if err := call("snapshot", "", ThreadParams{ThreadID: t2.ID}, &snapAfter); err != nil {
		t.Fatal(err)
	}
	if len(snapAfter.Approvals) != 0 {
		t.Fatalf("expected 0 pending approvals after resolution, got %+v", snapAfter.Approvals)
	}

	// Verify run cancellation immediately unblocks a waiting ask_user call.
	var openRes2 AskUserResult
	if err := call("tool.ask_user", "", ToolParams{
		Token:       spec.Tools.Token,
		Questions:   json.RawMessage(`[{"question":"Continue?"}]`),
		WaitSeconds: 1,
	}, &openRes2); err != nil {
		t.Fatalf("second tool.ask_user failed: %v", err)
	}
	waitDone2 := make(chan AskUserResult, 1)
	go func() {
		var res AskUserResult
		_ = call("tool.ask_user_wait", "", ToolParams{
			Token:       spec.Tools.Token,
			ID:          openRes2.ApprovalID,
			WaitSeconds: 15,
		}, &res)
		waitDone2 <- res
	}()
	time.Sleep(40 * time.Millisecond)
	if err := call("run.cancel", "cancel-ask-001", RunParams{RunID: spec.Run.ID}, nil); err != nil {
		t.Fatalf("run.cancel failed: %v", err)
	}
	select {
	case res := <-waitDone2:
		if res.Status != "cancelled" || !res.Declined {
			t.Fatalf("expected cancelled ask_user result on run.cancel, got %+v", res)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for cancelled ask_user to unblock")
	}
}
