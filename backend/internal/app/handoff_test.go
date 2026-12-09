package app

import (
	"context"
	"os/exec"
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

type capturedTurn struct {
	Runtime    string
	ProviderID string
	Model      string
	Input      string
}

type handoffCaptureRuntime struct {
	rt      string
	title   string
	sessID  string
	mu      *sync.Mutex
	turns   *[]capturedTurn
	failSeq int
	calls   int
}

func (handoffCaptureRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r *handoffCaptureRuntime) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	r.mu.Lock()
	r.calls++
	callNum := r.calls
	*r.turns = append(*r.turns, capturedTurn{
		Runtime:    r.rt,
		ProviderID: spec.Thread.ProviderID,
		Model:      spec.Thread.Model,
		Input:      spec.Run.Input,
	})
	failNow := r.failSeq > 0 && callNum == r.failSeq
	r.mu.Unlock()

	if failNow {
		return agent.Result(domain.Failed, "temporary auth failure")
	}
	sid := spec.Thread.ProviderID
	if sid == "" {
		sid = r.sessID
	}
	if err := sink.Bound(sid, spec.Thread.Model); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	if err := sink.Started("turn-" + spec.Run.ID); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	_ = sink.Update(agent.Update{
		ID:     "tool-1",
		Kind:   "tool",
		Title:  "Read internal/app/app.go",
		Text:   "read 42 lines",
		Status: "completed",
	})
	_ = sink.Update(agent.Update{
		ID:     "reply",
		Kind:   "assistant",
		Title:  r.title,
		Text:   r.title + " completed turn for: " + spec.Run.ID,
		Status: "completed",
	})
	return agent.Result(domain.Completed, "")
}

func TestMidSessionAgentSwitchConvertsAndBridgesSession(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("Git is required")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	var mu sync.Mutex
	var turns []capturedTurn
	codexRT := &handoffCaptureRuntime{rt: "codex", title: "Codex", sessID: "codex-sess-1", mu: &mu, turns: &turns}
	claudeRT := &handoffCaptureRuntime{rt: "claude", title: "Claude Code", sessID: "claude-sess-1", mu: &mu, turns: &turns}
	agyRT := &handoffCaptureRuntime{rt: "agy", title: "AGY", sessID: "agy-sess-1", mu: &mu, turns: &turns, failSeq: 1}

	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex":  codexRT,
		"claude": claudeRT,
		"agy":    agyRT,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) {
		t.Helper()
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			t.Fatalf("%s: %v", method, err)
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			// Reset target value before unmarshaling so omitempty fields clear cleanly.
			switch v := out.(type) {
			case *domain.Thread:
				*v = domain.Thread{}
			case *domain.Run:
				*v = domain.Run{}
			}
			if err := json.Unmarshal(raw, out); err != nil {
				t.Fatal(err)
			}
		}
	}

	waitRun := func(runID string, want domain.State) domain.Run {
		t.Helper()
		deadline := time.Now().Add(8 * time.Second)
		for time.Now().Before(deadline) {
			r, err := db.Run(runID)
			if err == nil && r.State == want {
				return r
			}
			time.Sleep(25 * time.Millisecond)
		}
		r, _ := db.Run(runID)
		t.Fatalf("run %s did not reach %s (got %s: %q)", runID, want, r.State, r.Detail)
		return domain.Run{}
	}

	repo := createGitProject(t, root, "handoff-demo")
	var proj domain.Project
	call("project.import", "imp-ho-01", ProjectParams{Path: repo}, &proj)
	var thr domain.Thread
	call("thread.create", "thr-ho-01", CreateParams{
		ProjectID:   proj.ID,
		Title:       "Switchable Session",
		Runtime:     "codex",
		Model:       "gpt-6.2-sol",
		ServiceTier: domain.TierFast,
	}, &thr)

	// Turn 1: Run on Codex -> establishes codex-sess-1.
	var r1 domain.Run
	call("run.send", "send-ho-01", TextParams{ThreadID: thr.ID, Text: "analyze the architecture"}, &r1)
	waitRun(r1.ID, domain.Completed)

	mu.Lock()
	if len(turns) != 1 || turns[0].Runtime != "codex" || turns[0].Input != "analyze the architecture" {
		mu.Unlock()
		t.Fatalf("unexpected Turn 1 capture: %+v", turns)
	}
	mu.Unlock()

	// Switch Codex -> Claude -> AGY -> back to Codex before sending:
	// should coalesce divider and remove it cleanly when returning to Codex.
	rtClaude, mOpus := "claude", "opus"
	call("thread.config", "cfg-ho-01", ThreadConfigParams{ThreadID: thr.ID, Runtime: &rtClaude, Model: &mOpus}, &thr)
	if thr.Runtime != "claude" || thr.Model != "opus" || thr.ProviderID != "" || thr.ServiceTier != "" {
		t.Fatalf("unexpected thread after switch to claude: %+v", thr)
	}
	if thr.RuntimeSessions["codex"] != "codex-sess-1" || thr.PendingHandoffFrom != "codex" {
		t.Fatalf("expected preserved codex session and pending handoff, got %+v", thr)
	}

	rtAgy, mGem := "agy", "gemini-3-pro"
	call("thread.config", "cfg-ho-02", ThreadConfigParams{ThreadID: thr.ID, Runtime: &rtAgy, Model: &mGem}, &thr)
	if thr.PendingHandoffFrom != "codex" {
		t.Fatalf("expected original handoff source preserved as codex, got %q", thr.PendingHandoffFrom)
	}
	snap, err := db.Snapshot(ctx, thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	handoffCount := 0
	for _, e := range snap.Timeline {
		if e.Kind == "handoff" {
			handoffCount++
			if e.Title != "codex->agy" || e.Status != "pending" {
				t.Fatalf("expected coalesced codex->agy pending divider, got %+v", e)
			}
		}
	}
	if handoffCount != 1 {
		t.Fatalf("expected exactly 1 coalesced handoff divider, got %d", handoffCount)
	}

	rtCodex, mSol := "codex", "gpt-6.2-sol"
	call("thread.config", "cfg-ho-03", ThreadConfigParams{ThreadID: thr.ID, Runtime: &rtCodex, Model: &mSol}, &thr)
	if thr.ProviderID != "codex-sess-1" || thr.PendingHandoffFrom != "" {
		t.Fatalf("expected clean restore to codex-sess-1 with no pending handoff, got %+v", thr)
	}
	snap, err = db.Snapshot(ctx, thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range snap.Timeline {
		if e.Kind == "handoff" {
			t.Fatalf("expected unconsumed pending handoff divider removed on switch back, found %+v", e)
		}
	}

	// Switch to Claude Code and send Turn 2 -> should convert full Codex session into Claude context!
	call("thread.config", "cfg-ho-04", ThreadConfigParams{ThreadID: thr.ID, Runtime: &rtClaude, Model: &mOpus}, &thr)
	var r2 domain.Run
	call("run.send", "send-ho-02", TextParams{ThreadID: thr.ID, Text: "now write unit tests"}, &r2)
	waitRun(r2.ID, domain.Completed)

	mu.Lock()
	if len(turns) != 2 {
		mu.Unlock()
		t.Fatalf("expected 2 captured turns, got %d", len(turns))
	}
	t2 := turns[1]
	mu.Unlock()
	if t2.Runtime != "claude" || t2.ProviderID != "" {
		t.Fatalf("expected fresh claude session on Turn 2, got %+v", t2)
	}
	if !strings.Contains(t2.Input, `<session_handoff source_agent="Codex" target_agent="Claude Code">`) ||
		!strings.Contains(t2.Input, "analyze the architecture") ||
		!strings.Contains(t2.Input, "Read internal/app/app.go") ||
		!strings.Contains(t2.Input, "<latest_user_message>\nnow write unit tests\n</latest_user_message>") {
		t.Fatalf("Turn 2 did not receive converted Codex session context:\n%s", t2.Input)
	}

	// Verify timeline user bubble remains clean (no XML wrapper) and handoff divider is now synced!
	snap, err = db.Snapshot(ctx, thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	foundCleanBubble, foundSyncedHandoff := false, false
	for _, e := range snap.Timeline {
		if e.ID == r2.ID+"/input" && e.Text == "now write unit tests" {
			foundCleanBubble = true
		}
		if e.Kind == "handoff" && e.Title == "codex->claude" && e.Status == "synced" {
			foundSyncedHandoff = true
		}
	}
	if !foundCleanBubble {
		t.Fatal("Turn 2 user bubble was missing or polluted with handoff XML")
	}
	if !foundSyncedHandoff {
		t.Fatal("expected handoff divider to transition to synced after Claude completed Turn 2")
	}

	// Turn 3: Still on Claude -> native resume claude-sess-1 with raw input (zero handoff wrapper)!
	var r3 domain.Run
	call("run.send", "send-ho-03", TextParams{ThreadID: thr.ID, Text: "run go test"}, &r3)
	waitRun(r3.ID, domain.Completed)

	mu.Lock()
	t3 := turns[2]
	mu.Unlock()
	if t3.Runtime != "claude" || t3.ProviderID != "claude-sess-1" || t3.Input != "run go test" {
		t.Fatalf("Turn 3 should resume native claude session without handoff wrapper: %+v", t3)
	}

	// Turn 4: Switch BACK to Codex -> resumes codex-sess-1 AND receives ONLY Claude's delta turns!
	call("thread.config", "cfg-ho-05", ThreadConfigParams{ThreadID: thr.ID, Runtime: &rtCodex, Model: &mSol}, &thr)
	if thr.ProviderID != "codex-sess-1" {
		t.Fatalf("expected codex native session restored, got %+v", thr)
	}
	var r4 domain.Run
	call("run.send", "send-ho-04", TextParams{ThreadID: thr.ID, Text: "summarize final state"}, &r4)
	waitRun(r4.ID, domain.Completed)

	mu.Lock()
	t4 := turns[3]
	mu.Unlock()
	if t4.Runtime != "codex" || t4.ProviderID != "codex-sess-1" {
		t.Fatalf("Turn 4 should resume codex-sess-1, got %+v", t4)
	}
	if !strings.Contains(t4.Input, `<session_handoff_update source_agent="Claude Code" target_agent="Codex">`) ||
		!strings.Contains(t4.Input, "now write unit tests") ||
		!strings.Contains(t4.Input, "run go test") ||
		strings.Contains(t4.Input, "analyze the architecture") {
		t.Fatalf("Turn 4 should receive ONLY delta turns from Claude, got:\n%s", t4.Input)
	}

	// Turn 5 -> AGY fails once; Turn 6 retry MUST still deliver full converted session context!
	call("thread.config", "cfg-ho-06", ThreadConfigParams{ThreadID: thr.ID, Runtime: &rtAgy, Model: &mGem}, &thr)
	var r5 domain.Run
	call("run.send", "send-ho-05", TextParams{ThreadID: thr.ID, Text: "polish docs"}, &r5)
	waitRun(r5.ID, domain.Failed)

	var r6 domain.Run
	call("run.send", "send-ho-06", TextParams{ThreadID: thr.ID, Text: "polish docs retry"}, &r6)
	waitRun(r6.ID, domain.Completed)

	mu.Lock()
	t6 := turns[5]
	mu.Unlock()
	if !strings.Contains(t6.Input, `<session_handoff source_agent="Codex" target_agent="AGY">`) ||
		!strings.Contains(t6.Input, "analyze the architecture") ||
		!strings.Contains(t6.Input, "summarize final state") {
		t.Fatalf("Turn 6 retry after failed handoff did not preserve full session context:\n%s", t6.Input)
	}
}

type missingSessionRuntime struct {
	mu            sync.Mutex
	missingID     string
	nextSessID    string
	transientFail bool
	turns         []capturedTurn
}

func (*missingSessionRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r *missingSessionRuntime) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	r.mu.Lock()
	r.turns = append(r.turns, capturedTurn{
		Runtime:    spec.Thread.Runtime,
		ProviderID: spec.Thread.ProviderID,
		Model:      spec.Thread.Model,
		Input:      spec.Run.Input,
	})
	missingID := r.missingID
	nextSessID := r.nextSessID
	transient := r.transientFail
	r.mu.Unlock()

	if transient {
		return agent.Result(domain.Failed, "temporary network error")
	}
	if spec.Thread.ProviderID != "" && spec.Thread.ProviderID == missingID {
		out := agent.Result(domain.Failed, "AGY could not resume conversation "+missingID+": Session not found")
		out.SessionNotFound = true
		return out
	}
	sid := spec.Thread.ProviderID
	if sid == "" {
		sid = nextSessID
	}
	if err := sink.Bound(sid, spec.Thread.Model); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	if err := sink.Started("turn-" + spec.Run.ID); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	_ = sink.Update(agent.Update{
		ID:     "tool-1",
		Kind:   "tool",
		Title:  "Read internal/extensions/materializer.go",
		Text:   "inspected symlinks",
		Status: "completed",
	})
	_ = sink.Update(agent.Update{
		ID:     "reply",
		Kind:   "assistant",
		Title:  "AGY",
		Text:   "AGY reply for " + spec.Run.ID,
		Status: "completed",
	})
	return agent.Result(domain.Completed, "")
}

func TestMissingProviderSessionRecoversWithTimelineHandoff(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("Git is required")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	agyRT := &missingSessionRuntime{nextSessID: "agy-sess-old"}
	a, err := New(ctx, root, db, map[string]agent.Adapter{"agy": agyRT}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) {
		t.Helper()
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			t.Fatalf("%s: %v", method, err)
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
	}
	waitRun := func(runID string, want domain.State) domain.Run {
		t.Helper()
		deadline := time.Now().Add(8 * time.Second)
		for time.Now().Before(deadline) {
			r, err := db.Run(runID)
			if err == nil && r.State == want {
				return r
			}
			time.Sleep(25 * time.Millisecond)
		}
		r, _ := db.Run(runID)
		t.Fatalf("run %s did not reach %s (got %s: %q)", runID, want, r.State, r.Detail)
		return domain.Run{}
	}

	repo := createGitProject(t, root, "agy-recover")
	var proj domain.Project
	call("project.import", "imp-rec-1", ProjectParams{Path: repo}, &proj)
	var thr domain.Thread
	call("thread.create", "thr-rec-1", CreateParams{
		ProjectID: proj.ID,
		Title:     "CUA Integration Analysis",
		Runtime:   "agy",
		Model:     "gemini-4-neon",
	}, &thr)

	// Turn 1 establishes agy-sess-old.
	var r1 domain.Run
	call("run.send", "send-rec-1", TextParams{ThreadID: thr.ID, Text: "analyze CUA integration"}, &r1)
	waitRun(r1.ID, domain.Completed)

	// Simulate agy-sess-old disappearing locally before Turn 2.
	agyRT.mu.Lock()
	agyRT.missingID = "agy-sess-old"
	agyRT.nextSessID = "agy-sess-fresh"
	agyRT.mu.Unlock()

	var r2 domain.Run
	call("run.send", "send-rec-2", TextParams{ThreadID: thr.ID, Text: "continue implementing the plan"}, &r2)
	waitRun(r2.ID, domain.Completed)

	agyRT.mu.Lock()
	turns := append([]capturedTurn(nil), agyRT.turns...)
	agyRT.mu.Unlock()
	if len(turns) != 3 {
		t.Fatalf("expected 3 adapter calls (Turn 1, failed resume, recovered fresh session), got %d: %+v", len(turns), turns)
	}
	if turns[1].ProviderID != "agy-sess-old" {
		t.Fatalf("expected Turn 2 first attempt to try agy-sess-old, got %+v", turns[1])
	}
	if turns[2].ProviderID != "" {
		t.Fatalf("expected Turn 2 recovery attempt to start fresh session, got %+v", turns[2])
	}
	if !strings.Contains(turns[2].Input, `<session_handoff source_agent="AGY" target_agent="AGY">`) ||
		!strings.Contains(turns[2].Input, "previous native session could not be resumed") ||
		!strings.Contains(turns[2].Input, "analyze CUA integration") ||
		!strings.Contains(turns[2].Input, "Read internal/extensions/materializer.go") ||
		!strings.Contains(turns[2].Input, "<latest_user_message>\ncontinue implementing the plan\n</latest_user_message>") {
		t.Fatalf("recovery prompt missing expected conversation history:\n%s", turns[2].Input)
	}

	gotThr, err := db.Thread(thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	if gotThr.ProviderID != "agy-sess-fresh" || gotThr.RuntimeSessions["agy"] != "agy-sess-fresh" {
		t.Fatalf("expected thread rebound to agy-sess-fresh, got %+v", gotThr)
	}

	snap, err := db.Snapshot(ctx, thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	foundNotice := false
	for _, e := range snap.Timeline {
		if e.RunID == r2.ID && e.Kind == "event" && e.Title == "status" && strings.Contains(e.Text, "agy-sess-old") {
			foundNotice = true
		}
	}
	if !foundNotice {
		t.Fatalf("expected session recovery notice in timeline, got %+v", snap.Timeline)
	}

	// Turn 3 natively resumes agy-sess-fresh without handoff XML.
	var r3 domain.Run
	call("run.send", "send-rec-3", TextParams{ThreadID: thr.ID, Text: "run final verification"}, &r3)
	waitRun(r3.ID, domain.Completed)

	agyRT.mu.Lock()
	t3 := agyRT.turns[3]
	agyRT.transientFail = true
	agyRT.mu.Unlock()
	if t3.ProviderID != "agy-sess-fresh" || strings.Contains(t3.Input, "<session_handoff") {
		t.Fatalf("expected Turn 3 native resume without handoff wrapper, got %+v", t3)
	}

	// Turn 4 transient failure (SessionNotFound=false) must NOT clear agy-sess-fresh,
	// even after automatic retries exhaust.
	a.retryBackoffs = []time.Duration{10 * time.Millisecond, 10 * time.Millisecond}
	var r4 domain.Run
	call("run.send", "send-rec-4", TextParams{ThreadID: thr.ID, Text: "ping"}, &r4)
	waitRun(r4.ID, domain.Failed)
	gotThr, err = db.Thread(thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	if gotThr.ProviderID != "agy-sess-fresh" {
		t.Fatalf("transient failure must preserve ProviderID, got %+v", gotThr)
	}
}
