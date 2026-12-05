package app

import (
	"context"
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
)

type collabProbeRuntime struct {
	mu      sync.Mutex
	inputs  map[string]string
	tokens  map[string]string
	started chan string
	steered chan agent.Control
	release map[string]chan struct{}
}

func newCollabProbeRuntime() *collabProbeRuntime {
	return &collabProbeRuntime{
		inputs:  make(map[string]string),
		tokens:  make(map[string]string),
		started: make(chan string, 8),
		steered: make(chan agent.Control, 8),
		release: make(map[string]chan struct{}),
	}
}

func (r *collabProbeRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r *collabProbeRuntime) releaseRun(runID string) {
	r.mu.Lock()
	ch := r.release[runID]
	r.mu.Unlock()
	if ch != nil {
		select {
		case <-ch:
		default:
			close(ch)
		}
	}
}

func (r *collabProbeRuntime) releaseAll() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, ch := range r.release {
		select {
		case <-ch:
		default:
			close(ch)
		}
	}
}

func (r *collabProbeRuntime) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	_ = sink.Bound("sess-"+spec.Thread.ID, "test-model")
	_ = sink.Started("turn-" + spec.Run.ID)

	ch := make(chan struct{})
	r.mu.Lock()
	r.inputs[spec.Run.ID] = spec.Run.Input
	if spec.Tools != nil {
		r.tokens[spec.Run.ID] = spec.Tools.Token
	}
	r.release[spec.Run.ID] = ch
	r.mu.Unlock()

	r.started <- spec.Run.ID

	for {
		select {
		case <-ctx.Done():
			return agent.Result(domain.Interrupted, "cancelled")
		case <-ch:
			_ = sink.Update(agent.Update{ID: "reply", Kind: "assistant", Text: "ok"})
			return agent.Result(domain.Completed, "")
		case c := <-controls:
			switch c.Kind {
			case "cancel":
				return agent.Result(domain.Interrupted, "cancelled")
			case "steer":
				r.steered <- c
				// Mimic real runtimes (AGY / Codex / Pi): emit status-only steer acknowledgment.
				_ = sink.Update(agent.Update{ID: c.ID, Kind: "steer", Status: "acknowledged"})
			default:
				return agent.Result(domain.Completed, "")
			}
		}
	}
}

func TestAppSharedWorkspaceFileClaimsAndBilateralMessaging(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	rt := newCollabProbeRuntime()
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": rt,
		"agy":   rt,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		rt.releaseAll()
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) error {
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(raw, out); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	}

	sharedDir := filepath.Join(root, "akivili-shared")
	if err := os.MkdirAll(sharedDir, 0755); err != nil {
		t.Fatal(err)
	}
	var proj domain.Project
	if err := call("project.import", "imp-col-1", ProjectParams{Path: sharedDir}, &proj); err != nil {
		t.Fatal(err)
	}

	var t1, t2 domain.Thread
	if err := call("thread.create", "thr-col-1", CreateParams{ProjectID: proj.ID, Runtime: "codex", Title: "UI Polish"}, &t1); err != nil {
		t.Fatal(err)
	}
	if err := call("thread.create", "thr-col-2", CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "Backend API"}, &t2); err != nil {
		t.Fatal(err)
	}

	// 1. Start Session 1 alone -> solo session must NOT receive <kephal_shared_workspace> noise.
	var r1 domain.Run
	if err := call("run.send", "send-col-1", TextParams{ThreadID: t1.ID, Text: "polish chat UI"}, &r1); err != nil {
		t.Fatal(err)
	}
	if id := <-rt.started; id != r1.ID {
		t.Fatalf("expected r1, got %s", id)
	}
	rt.mu.Lock()
	tok1 := rt.tokens[r1.ID]
	in1 := rt.inputs[r1.ID]
	rt.mu.Unlock()
	if strings.Contains(in1, "<kephal_shared_workspace>") {
		t.Fatalf("solo session should not get shared workspace prompt overhead, got: %s", in1)
	}

	// 2. Session 1 claims internal/ui/chat.go before editing.
	var claim1 ClaimFilesResult
	if err := call("tool.session_claim_files", "", ToolParams{
		Token: tok1,
		Paths: []string{"internal/ui/chat.go"},
		Note:  "editing chat layout",
	}, &claim1); err != nil {
		t.Fatalf("claim1: %v", err)
	}
	if !claim1.OK || len(claim1.Claimed) != 1 || claim1.Claimed[0] != "internal/ui/chat.go" {
		t.Fatalf("unexpected claim1: %+v", claim1)
	}

	// 3. Start Session 2 concurrently in the SAME project directory -> receives <kephal_shared_workspace>
	//    listing Session 1 and its claimed files!
	var r2 domain.Run
	if err := call("run.send", "send-col-2", TextParams{ThreadID: t2.ID, Text: "work on backend"}, &r2); err != nil {
		t.Fatal(err)
	}
	if id := <-rt.started; id != r2.ID {
		t.Fatalf("expected r2, got %s", id)
	}
	rt.mu.Lock()
	tok2 := rt.tokens[r2.ID]
	in2 := rt.inputs[r2.ID]
	rt.mu.Unlock()
	if !strings.Contains(in2, "<kephal_shared_workspace>") || !strings.Contains(in2, "internal/ui/chat.go") || !strings.Contains(in2, t1.ID) {
		t.Fatalf("expected concurrent Session 2 prompt to include sibling session & claimed file, got:\n%s", in2)
	}

	// 4. thread_list returns BOTH sibling sessions with active state & claimed files.
	var threads []ToolThread
	if err := call("tool.thread_list", "", ToolParams{Token: tok2}, &threads); err != nil {
		t.Fatalf("thread_list: %v", err)
	}
	if len(threads) != 2 {
		t.Fatalf("expected 2 sibling threads in project, got %+v", threads)
	}

	// 5. Session 2 trying to claim overlapping directory "internal/ui" MUST get a clear conflict!
	var conflictRes ClaimFilesResult
	if err := call("tool.session_claim_files", "", ToolParams{
		Token: tok2,
		Paths: []string{"internal/ui"},
		Note:  "trying to touch ui",
	}, &conflictRes); err != nil {
		t.Fatalf("conflict claim: %v", err)
	}
	if conflictRes.OK || len(conflictRes.Conflicts) != 1 || conflictRes.Conflicts[0].OwnerThreadID != t1.ID {
		t.Fatalf("expected overlap conflict owned by t1, got %+v", conflictRes)
	}

	// Non-overlapping path succeeds immediately.
	var claim2 ClaimFilesResult
	if err := call("tool.session_claim_files", "", ToolParams{
		Token: tok2,
		Paths: []string{"internal/app/rpc.go"},
		Note:  "updating rpc",
	}, &claim2); err != nil {
		t.Fatalf("claim2: %v", err)
	}
	if !claim2.OK {
		t.Fatalf("non-overlapping claim should succeed: %+v", claim2)
	}

	// 6. Bilateral communication: Session 1 sends a question to Session 2, Session 2 reads & replies
	//    while Session 1 waits via session_messages(wait_seconds=5)!
	var sent1 PeerMessage
	if err := call("tool.message_send", "", ToolParams{
		Token:  tok1,
		Target: t2.ID,
		Text:   "Are you changing RPC ToolParams?",
	}, &sent1); err != nil {
		t.Fatalf("message_send 1->2: %v", err)
	}

	var inbox2 PeerMessagesResult
	if err := call("tool.session_messages", "", ToolParams{Token: tok2}, &inbox2); err != nil {
		t.Fatalf("session_messages t2: %v", err)
	}
	if len(inbox2.Messages) != 1 || inbox2.Messages[0].FromThreadID != t1.ID || !strings.Contains(inbox2.Messages[0].Text, "ToolParams") {
		t.Fatalf("unexpected inbox2: %+v", inbox2)
	}

	waitDone := make(chan PeerMessagesResult, 1)
	go func() {
		var res PeerMessagesResult
		_ = call("tool.session_messages", "", ToolParams{Token: tok1, Target: t2.ID, WaitSeconds: 5}, &res)
		waitDone <- res
	}()
	time.Sleep(40 * time.Millisecond)

	var reply2 PeerMessage
	if err := call("tool.message_send", "", ToolParams{
		Token:  tok2,
		Target: t1.ID,
		Text:   "Yes, adding Paths/Note only; existing fields unchanged.",
	}, &reply2); err != nil {
		t.Fatalf("message_send 2->1: %v", err)
	}

	select {
	case res := <-waitDone:
		if len(res.Messages) != 1 || !strings.Contains(res.Messages[0].Text, "existing fields unchanged") {
			t.Fatalf("expected live reply in Session 1 waiter, got %+v", res)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for bilateral reply in session_messages long-poll")
	}

	// 6b. Sending message with wake=true to an ACTIVE running steer-capable session
	//     must persist a non-empty peer steer entry BEFORE dispatching to controls so
	//     status-only runtime acknowledgments never leave an empty steer bubble.
	var steerWakeMsg PeerMessage
	if err := call("tool.message_send", "", ToolParams{
		Token:  tok1,
		Target: t2.ID,
		Text:   "Heads up: execute.go is clear for your edits.",
		Wake:   true,
	}, &steerWakeMsg); err != nil {
		t.Fatalf("mid-turn wake message_send 1->2: %v", err)
	}
	if !steerWakeMsg.WokeTarget {
		t.Fatalf("expected active-turn wake=true to steer sibling session, got %+v", steerWakeMsg)
	}
	select {
	case ctrl := <-rt.steered:
		if ctrl.Kind != "steer" || ctrl.ID != "peer-"+steerWakeMsg.ID {
			t.Fatalf("unexpected steer control: %+v", ctrl)
		}
		env, ok := domain.ParsePeerMessage(ctrl.Text)
		if !ok || env.SenderTitle != "UI Polish" || env.SenderRuntime != "codex" || env.SenderThreadID != t1.ID || env.Body != "Heads up: execute.go is clear for your edits." {
			t.Fatalf("unexpected steer control payload: ok=%v env=%+v raw=%q", ok, env, ctrl.Text)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for active-turn peer steer control")
	}

	wantEntryID := r2.ID + "/peer-" + steerWakeMsg.ID
	var peerEntry domain.Entry
	steerDeadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(steerDeadline) {
		snap, err := db.Snapshot(ctx, t2.ID)
		if err != nil {
			t.Fatalf("snapshot t2: %v", err)
		}
		for _, e := range snap.Timeline {
			if e.ID == wantEntryID {
				peerEntry = e
				break
			}
		}
		if peerEntry.ID == wantEntryID && peerEntry.Status == "acknowledged" {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if peerEntry.ID != wantEntryID {
		t.Fatalf("missing persisted peer steer entry %s in t2 timeline", wantEntryID)
	}
	if peerEntry.Kind != "steer" || peerEntry.Status != "acknowledged" {
		t.Fatalf("unexpected peer steer entry status/kind: %+v", peerEntry)
	}
	if peerEntry.Title != "UI Polish" {
		t.Fatalf("expected peer steer title to record sender session, got %q", peerEntry.Title)
	}
	parsedPeer, ok := domain.ParsePeerMessage(peerEntry.Text)
	if !ok || parsedPeer.SenderTitle != "UI Polish" || parsedPeer.SenderRuntime != "codex" || parsedPeer.SenderThreadID != t1.ID || parsedPeer.Body != "Heads up: execute.go is clear for your edits." {
		t.Fatalf("persisted peer steer text missing or malformed: ok=%v parsed=%+v raw=%q", ok, parsedPeer, peerEntry.Text)
	}

	// 7. Releasing Session 1's run automatically frees its file claims so Session 2 can claim internal/ui/chat.go!
	rt.releaseRun(r1.ID)
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if !a.isThreadActive(t1.ID) {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	var takeover ClaimFilesResult
	if err := call("tool.session_claim_files", "", ToolParams{
		Token: tok2,
		Paths: []string{"internal/ui/chat.go"},
		Note:  "taking over after t1 finished",
	}, &takeover); err != nil {
		t.Fatalf("takeover claim: %v", err)
	}
	if !takeover.OK {
		t.Fatalf("expected t1 claims to auto-release when r1 finished, got %+v", takeover)
	}

	// 8. Sending message with wake=true from active Session 2 to idle Session 1 wakes Session 1 cleanly!
	var wakeMsg PeerMessage
	if err := call("tool.message_send", "", ToolParams{
		Token:  tok2,
		Target: t1.ID,
		Text:   "Backend RPC is ready, please verify UI.",
		Wake:   true,
	}, &wakeMsg); err != nil {
		t.Fatalf("wake message_send: %v", err)
	}
	if !wakeMsg.WokeTarget {
		t.Fatalf("expected wake=true on idle sibling session to wake it, got %+v", wakeMsg)
	}
	select {
	case wokenRunID := <-rt.started:
		rt.mu.Lock()
		wokenInput := rt.inputs[wokenRunID]
		rt.mu.Unlock()
		if !strings.Contains(wokenInput, "Backend RPC is ready") {
			t.Fatalf("expected woken Session 1 turn to contain peer message, got: %s", wokenInput)
		}
	case <-time.After(4 * time.Second):
		t.Fatal("timed out waiting for idle sibling Session 1 to wake up")
	}
}
