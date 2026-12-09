package app

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

type sessionManagerStub struct {
	mu      sync.Mutex
	tokens  []string
	evicted []string
	closed  int
	onRun   func(spec agent.Spec)
}

func (s *sessionManagerStub) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (s *sessionManagerStub) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	s.mu.Lock()
	if spec.Tools != nil {
		s.tokens = append(s.tokens, spec.Tools.Token)
	}
	cb := s.onRun
	s.mu.Unlock()
	_ = sink.Bound("codex-"+spec.Thread.ID, "gpt-5.3-codex")
	_ = sink.Started("turn-" + spec.Run.ID)
	if cb != nil {
		cb(spec)
	}
	return agent.Result(domain.Completed, "")
}

func (s *sessionManagerStub) EvictThread(threadID string) {
	s.mu.Lock()
	s.evicted = append(s.evicted, threadID)
	s.mu.Unlock()
}

func (s *sessionManagerStub) Close() error {
	s.mu.Lock()
	s.closed++
	s.mu.Unlock()
	return nil
}

func TestThreadStableMCPTokenAndSessionManagerLifecycle(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	stub := &sessionManagerStub{}
	a, err := New(ctx, root, db, map[string]agent.Adapter{"codex": stub}, cancel)
	if err != nil {
		t.Fatal(err)
	}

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

	// Verify MCP tool calls succeed ONLY while a run is active, even though the
	// thread's bearer token stays stable across runs for warm Codex app-server reuse.
	var activeCallErrs []error
	stub.onRun = func(spec agent.Spec) {
		if spec.Tools == nil {
			activeCallErrs = append(activeCallErrs, errors.New("missing ToolAccess"))
			return
		}
		b, _ := json.Marshal(ToolParams{Token: spec.Tools.Token})
		_, err := a.Handle(ctx, ipc.Request{Method: "tool.thread_list", Params: b})
		activeCallErrs = append(activeCallErrs, err)
	}

	projDir := filepath.Join(root, "proj-pool")
	if err := os.MkdirAll(projDir, 0755); err != nil {
		t.Fatal(err)
	}
	var proj domain.Project
	if err := call("project.import", "imp-pool-001", ProjectParams{Path: projDir}, &proj); err != nil {
		t.Fatalf("import project: %v", err)
	}
	var thr1, thr2 domain.Thread
	if err := call("thread.create", "thr-pool-001", CreateParams{ProjectID: proj.ID, Title: "T1", Runtime: "codex"}, &thr1); err != nil {
		t.Fatalf("create thr1: %v", err)
	}
	if err := call("thread.create", "thr-pool-002", CreateParams{ProjectID: proj.ID, Title: "T2", Runtime: "codex"}, &thr2); err != nil {
		t.Fatalf("create thr2: %v", err)
	}

	waitDone := func(threadID, runID string) {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			var snap domain.Snapshot
			if err := call("snapshot", "", ThreadParams{ThreadID: threadID}, &snap); err != nil {
				t.Fatal(err)
			}
			for _, r := range snap.Runs {
				if r.ID == runID && r.State == domain.Completed {
					return
				}
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for run %s to complete", runID)
	}

	var run1 domain.Run
	if err := call("run.send", "send-pool-001", TextParams{ThreadID: thr1.ID, Text: "turn 1"}, &run1); err != nil {
		t.Fatalf("run1: %v", err)
	}
	waitDone(thr1.ID, run1.ID)

	stub.mu.Lock()
	tok1 := stub.tokens[0]
	stub.mu.Unlock()

	// Between turns, the token MUST be rejected because no run is active!
	rawTok1, _ := json.Marshal(ToolParams{Token: tok1})
	if _, err := a.Handle(ctx, ipc.Request{Method: "tool.thread_list", Params: rawTok1}); !errors.Is(err, domain.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for idle thread token between turns, got %v", err)
	}

	// Turn 2 on the same thread MUST receive the exact same stable token AND authorize during the run.
	var run2 domain.Run
	if err := call("run.send", "send-pool-002", TextParams{ThreadID: thr1.ID, Text: "turn 2"}, &run2); err != nil {
		t.Fatalf("run2: %v", err)
	}
	waitDone(thr1.ID, run2.ID)

	// A different thread MUST receive a distinct token.
	var runOther domain.Run
	if err := call("run.send", "send-pool-003", TextParams{ThreadID: thr2.ID, Text: "other"}, &runOther); err != nil {
		t.Fatalf("runOther: %v", err)
	}
	waitDone(thr2.ID, runOther.ID)

	stub.mu.Lock()
	tokens := append([]string(nil), stub.tokens...)
	stub.mu.Unlock()
	if len(tokens) != 3 {
		t.Fatalf("expected 3 recorded tokens, got %d", len(tokens))
	}
	if tokens[0] == "" || tokens[0] != tokens[1] {
		t.Fatalf("expected stable MCP token across turns of thr1, got turn1=%q turn2=%q", tokens[0], tokens[1])
	}
	if tokens[2] == tokens[0] {
		t.Fatalf("expected distinct MCP token for thr2, both got %q", tokens[0])
	}
	for i, err := range activeCallErrs {
		if err != nil {
			t.Fatalf("active MCP tool call #%d failed: %v", i, err)
		}
	}

	// Removing the project MUST evict both threads from SessionManager adapters and purge threadTokens.
	var removed bool
	if err := call("project.remove", "rm-pool-001", ProjectRemoveParams{ProjectID: proj.ID}, &removed); err != nil || !removed {
		t.Fatalf("project.remove failed: removed=%v err=%v", removed, err)
	}
	stub.mu.Lock()
	evicted := append([]string(nil), stub.evicted...)
	stub.mu.Unlock()
	evictedSet := map[string]bool{}
	for _, id := range evicted {
		evictedSet[id] = true
	}
	if !evictedSet[thr1.ID] || !evictedSet[thr2.ID] {
		t.Fatalf("expected EvictThread called for %s and %s, got %v", thr1.ID, thr2.ID, evicted)
	}
	a.tools.mu.RLock()
	_, hasT1 := a.tools.threadTokens[thr1.ID]
	_, hasT2 := a.tools.threadTokens[thr2.ID]
	a.tools.mu.RUnlock()
	if hasT1 || hasT2 {
		t.Fatalf("expected threadTokens purged on project.remove, got hasT1=%v hasT2=%v", hasT1, hasT2)
	}

	// Shutting down App MUST invoke SessionManager.Close() on adapters.
	a.RequestShutdown()
	a.Wait()
	stub.mu.Lock()
	closed := stub.closed
	stub.mu.Unlock()
	if closed != 1 {
		t.Fatalf("expected SessionManager.Close() called once on shutdown, got %d", closed)
	}
}
