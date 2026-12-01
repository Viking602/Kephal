package store

import (
	"bytes"
	"context"
	"errors"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func TestRecoveryQuarantinesDispatchAndDeduplicatesCommands(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	db, err := Open(ctx, dir)
	must(t, err)
	defer func() { _ = db.Close() }()
	thread := domain.Thread{ID: "thread", ProjectID: "project", Worktree: "worktree"}
	_, err = db.Command(ctx, "project", "hash", func(c *Command) (any, error) {
		return c.Import(domain.Project{ID: thread.ProjectID, Path: "project-path"}, "project-path")
	})
	must(t, err)
	_, err = db.Command(ctx, "thread", "hash", func(c *Command) (any, error) { return c.CreateThread(thread) })
	must(t, err)
	enqueue := func(key string) domain.Run {
		t.Helper()
		b, err := db.Command(ctx, key, "same-input", func(c *Command) (any, error) {
			return c.Enqueue(thread.ID, key, "agent", true)
		})
		must(t, err)
		var r domain.Run
		must(t, json.Unmarshal(b, &r))
		replay, err := db.Command(ctx, key, "same-input", func(*Command) (any, error) {
			t.Fatal("replay tried to enqueue again")
			return nil, nil
		})
		must(t, err)
		if !bytes.Equal(b, replay) {
			t.Fatal("replay returned a different receipt")
		}
		if _, err := db.Receipt(key, "other-input"); !errors.Is(err, domain.ErrConflict) {
			t.Fatalf("conflicting replay returned %v", err)
		}
		return r
	}
	first, second := enqueue("first"), enqueue("second")
	run, instance, err := db.Claim(ctx)
	must(t, err)
	if run.ID != first.ID || run.State != domain.Dispatching || instance.Epoch != run.Epoch {
		t.Fatalf("unexpected dispatch: %+v", run)
	}
	must(t, db.Bind(ctx, run, "provider-session", "model"))
	must(t, db.Started(ctx, run, "provider-turn", "test"))
	must(t, db.Updates(ctx, run, "test", []Update{
		{ID: "reply", Kind: "assistant", Text: "partial ", Append: true},
		{ID: "reply", Kind: "assistant", Text: "reply", Append: true},
	}))
	a := domain.Approval{
		ID: "approval", ThreadID: thread.ID, RunID: run.ID, InstanceID: run.InstanceID, Epoch: run.Epoch,
		State: "pending", Digest: "digest", ExpiresAt: time.Now().Add(time.Minute),
	}
	must(t, db.OpenApproval(ctx, run, a))
	before, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	must(t, db.Close())
	db, err = Open(ctx, dir)
	must(t, err)
	must(t, db.Recover(ctx))
	after, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	if after.CutoffSeq <= before.CutoffSeq || len(after.Approvals) != 0 || after.Threads[0].ProviderID != "provider-session" {
		t.Fatalf("invalid recovery snapshot: %+v", after)
	}
	r, err := db.Run(first.ID)
	must(t, err)
	if r.State != domain.Interrupted {
		t.Fatalf("abandoned work entered state %s, want interrupted", r.State)
	}
	if err := db.Finish(ctx, run, domain.Completed, "test", "", nil, Followup{}); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("late result changed recovered run: %v", err)
	}
	next, _, err := db.Claim(ctx)
	must(t, err)
	if next.ID != second.ID || next.Epoch <= run.Epoch || next.InstanceID == run.InstanceID {
		t.Fatalf("incorrect queue recovery: %+v", next)
	}
	events, err := db.Events(ctx, before.CutoffSeq)
	must(t, err)
	for i, event := range events {
		if event.Seq <= before.CutoffSeq || (i > 0 && event.Seq <= events[i-1].Seq) {
			t.Fatalf("events out of order: %+v", events)
		}
	}
}

func TestRecoveryUnblocksLegacyNeedsReconcileRuns(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	db, err := Open(ctx, dir)
	must(t, err)
	defer func() { _ = db.Close() }()
	thread := domain.Thread{ID: "thread-legacy", ProjectID: "project", Worktree: "worktree-legacy"}
	_, err = db.Command(ctx, "project", "hash", func(c *Command) (any, error) {
		return c.Import(domain.Project{ID: thread.ProjectID, Path: "project-path"}, "project-path")
	})
	must(t, err)
	_, err = db.Command(ctx, "thread", "hash", func(c *Command) (any, error) { return c.CreateThread(thread) })
	must(t, err)
	_, err = db.Command(ctx, "first", "hash", func(c *Command) (any, error) {
		return c.Enqueue(thread.ID, "first", "agent", true)
	})
	must(t, err)
	run, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Finish(ctx, run, domain.NeedsReconcile, "host", "legacy unknown", nil, Followup{}))
	leased, err := db.IsLeased(thread.ID)
	must(t, err)
	if !leased {
		t.Fatal("expected legacy needs_reconcile run to hold lease prior to recovery")
	}

	must(t, db.Recover(ctx))
	recovered, err := db.Run(run.ID)
	must(t, err)
	if recovered.State != domain.Interrupted {
		t.Fatalf("legacy needs_reconcile state=%s, want interrupted", recovered.State)
	}
	leased, err = db.IsLeased(thread.ID)
	must(t, err)
	if leased {
		t.Fatal("expected recovery to release legacy needs_reconcile lease")
	}
}

func TestCancellationInvalidatesApproval(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()
	_, err = db.Command(ctx, "init", "hash", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "p"}, "path"); err != nil {
			return nil, err
		}
		if _, err := c.CreateThread(domain.Thread{ID: "t", ProjectID: "p", Worktree: "tree"}); err != nil {
			return nil, err
		}
		return c.Enqueue("t", "work", "agent", true)
	})
	must(t, err)
	r, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.OpenApproval(ctx, r, domain.Approval{ID: "approval", RunID: r.ID, ThreadID: r.ThreadID,
		InstanceID: r.InstanceID, Epoch: r.Epoch, Digest: "digest", State: "pending", ExpiresAt: time.Now().Add(time.Minute)}))
	_, err = db.Command(ctx, "cancel", "hash", func(c *Command) (any, error) { return c.Cancel(r.ID) })
	must(t, err)
	_, err = db.Command(ctx, "approve", "hash", func(c *Command) (any, error) { return c.Decide("approval", "digest", "accept") })
	if !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("late approval should be rejected: %v", err)
	}
	active, err := db.Run(r.ID)
	must(t, err)
	if active.State != domain.Cancelling {
		t.Fatalf("actual interruption has not been observed: %s", active.State)
	}
	must(t, db.Finish(ctx, r, domain.Interrupted, "test", "observed", nil, Followup{}))
	if err := db.Finish(ctx, r, domain.Completed, "test", "late", nil, Followup{}); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("duplicate result should be rejected: %v", err)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
