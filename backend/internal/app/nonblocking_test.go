package app

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

type panicThenOKAdapter struct {
	calls atomic.Int32
}

func (a *panicThenOKAdapter) Probe(context.Context) agent.Info {
	return agent.Info{Available: true, Models: []domain.ModelInfo{{ID: "mock-1", IsDefault: true}}}
}

func (a *panicThenOKAdapter) Execute(_ context.Context, _ agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	if a.calls.Add(1) == 1 {
		panic("simulated adapter panic")
	}
	_ = sink.Started("turn-ok")
	_ = sink.Update(agent.Update{ID: "msg", Kind: "assistant", Text: "recovered after panic", Status: "completed"})
	return agent.Result(domain.Completed, "")
}

func TestPanicInExecuteAndOrphanedCancelNeverLeakThreadLease(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db.Close() }()

	ad := &panicThenOKAdapter{}
	application, err := New(ctx, dir, db, map[string]agent.Adapter{"agy": ad}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		application.Wait()
	}()

	projDir := t.TempDir()
	callRPC := func(method string, params any, out any) {
		t.Helper()
		raw, merr := json.Marshal(params)
		if merr != nil {
			t.Fatal(merr)
		}
		res, herr := application.Handle(ctx, ipc.Request{
			Method:    method,
			CommandID: domain.ID(),
			Params:    raw,
		})
		if herr != nil {
			t.Fatalf("%s failed: %v", method, herr)
		}
		if out != nil {
			b, _ := json.Marshal(res)
			if err := json.Unmarshal(b, out); err != nil {
				t.Fatal(err)
			}
		}
	}

	var proj domain.Project
	callRPC("project.import", ProjectParams{Path: projDir}, &proj)
	var th domain.Thread
	callRPC("thread.create", CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "Resilience"}, &th)

	// 1. Adapter panic on run 1 must recover, mark run Failed, and release the thread lease.
	var r1 domain.Run
	callRPC("run.send", TextParams{ThreadID: th.ID, Text: "trigger panic"}, &r1)
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		cur, rerr := db.Run(r1.ID)
		if rerr == nil && cur.State == domain.Failed {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	cur1, err := db.Run(r1.ID)
	if err != nil || cur1.State != domain.Failed {
		t.Fatalf("expected panicked run to settle as Failed, got %+v err=%v", cur1, err)
	}
	if leased, _ := db.IsLeased(th.ID); leased {
		t.Fatal("expected thread lease released after adapter panic")
	}

	// 2. Follow-up run on the same thread must execute and complete immediately.
	var r2 domain.Run
	callRPC("run.send", TextParams{ThreadID: th.ID, Text: "normal turn"}, &r2)
	deadline = time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		cur, rerr := db.Run(r2.ID)
		if rerr == nil && cur.State == domain.Completed {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	cur2, err := db.Run(r2.ID)
	if err != nil || cur2.State != domain.Completed {
		t.Fatalf("expected second run to complete cleanly, got %+v err=%v", cur2, err)
	}

	// 3. Orphaned active run (e.g., Claimed in DB without an active worker) is immediately force-aborted by run.cancel.
	// Pause the scheduler before enqueuing so only the test claims the run. A
	// scheduler pass that read stopping=false before this point can still take
	// the first run; then wait for it to settle and enqueue again, which no
	// scheduler pass can take any more.
	application.mu.Lock()
	application.stopping = true
	application.mu.Unlock()
	var r3, orphaned domain.Run
	for attempt := 0; ; attempt++ {
		_, err = db.Command(ctx, domain.ID(), "enq-orphan", func(c *store.Command) (any, error) {
			res, cerr := c.Enqueue(th.ID, "orphan", "check", false)
			r3 = res
			return res, cerr
		})
		if err != nil {
			t.Fatal(err)
		}
		orphaned, _, err = db.Claim(ctx)
		if err == nil || attempt > 0 || !errors.Is(err, domain.ErrNotFound) {
			break
		}
		deadline = time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			cur, rerr := db.Run(r3.ID)
			leased, _ := db.IsLeased(th.ID)
			if rerr == nil && cur.State == domain.Completed && !leased {
				break
			}
			time.Sleep(20 * time.Millisecond)
		}
	}
	if err != nil {
		t.Fatal(err)
	}
	application.mu.Lock()
	application.stopping = false
	application.mu.Unlock()
	if orphaned.ID != r3.ID {
		t.Fatalf("unexpected claimed run %s, want %s", orphaned.ID, r3.ID)
	}
	callRPC("run.cancel", RunParams{RunID: r3.ID}, nil)
	if leased, _ := db.IsLeased(th.ID); leased {
		t.Fatal("expected run.cancel on orphaned run to immediately release thread lease")
	}
}

func TestConcurrentMutationsAndSettingsDoNotDeadlock(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db.Close() }()

	application, err := New(ctx, dir, db, map[string]agent.Adapter{"agy": &panicThenOKAdapter{}}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		cancel()
		application.Wait()
	}()

	projDir := t.TempDir()
	rawProj, _ := json.Marshal(ProjectParams{Path: projDir})
	res, err := application.Handle(ctx, ipc.Request{Method: "project.import", CommandID: domain.ID(), Params: rawProj})
	if err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(res)
	var proj domain.Project
	_ = json.Unmarshal(b, &proj)

	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Go(func() {
			rawCreate, _ := json.Marshal(CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "Concurrent"})
			out, cerr := application.Handle(ctx, ipc.Request{Method: "thread.create", CommandID: domain.ID(), Params: rawCreate})
			if cerr != nil {
				return
			}
			tb, _ := json.Marshal(out)
			var th domain.Thread
			_ = json.Unmarshal(tb, &th)
			_, _ = application.terminal(ctx, ipc.Request{
				Method: "terminal.status",
				Params: json.RawMessage(`{"ThreadID":"` + th.ID + `","Attachment":"att-1"}`),
			})
			rawDel, _ := json.Marshal(DeleteThreadParams{ThreadID: th.ID})
			_, _ = application.Handle(ctx, ipc.Request{Method: "thread.delete", CommandID: domain.ID(), Params: rawDel})
		})
		wg.Go(func() {
			rawSave, _ := json.Marshal(domain.DefaultRuntimeSettings())
			_, _ = application.Handle(ctx, ipc.Request{Method: "settings.save", CommandID: domain.ID(), Params: rawSave})
		})
	}
	wg.Wait()
}
