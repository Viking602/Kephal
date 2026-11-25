package store

import (
	"context"
	"encoding/json"
	"testing"

	"vortex/internal/domain"
)

func TestQueueEditCancelAndPromoteToSteer(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	thread := domain.Thread{ID: "thr-q", ProjectID: "proj-q", Runtime: "codex", Worktree: "wt-q"}
	_, err = db.Command(ctx, "setup-q", "setup", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: "path-q"}, "path-q"); err != nil {
			return nil, err
		}
		return c.CreateThread(thread)
	})
	must(t, err)

	enqueue := func(cmdID, text string) domain.Run {
		t.Helper()
		b, err := db.Command(ctx, cmdID, cmdID, func(c *Command) (any, error) {
			return c.Enqueue(thread.ID, text, "agent", true)
		})
		must(t, err)
		var r domain.Run
		must(t, json.Unmarshal(b, &r))
		return r
	}

	r1 := enqueue("q-1", "first task")
	r2 := enqueue("q-2", "second task")
	r3 := enqueue("q-3", "urgent steer")

	// Before Claim, queued agent runs keep Input in Snapshot and do not pollute Timeline prematurely.
	snap, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	if len(snap.Timeline) != 0 {
		t.Fatalf("queued agent messages should not pollute timeline before claim: %+v", snap.Timeline)
	}
	foundInputs := map[string]string{}
	for _, r := range snap.Runs {
		if r.State == domain.Queued {
			foundInputs[r.ID] = r.Input
		}
	}
	if foundInputs[r1.ID] != "first task" || foundInputs[r2.ID] != "second task" || foundInputs[r3.ID] != "urgent steer" {
		t.Fatalf("snapshot missing queued run inputs: %+v", foundInputs)
	}

	// Claim r1 and start it so it is actively Running.
	active, _, err := db.Claim(ctx)
	must(t, err)
	if active.ID != r1.ID {
		t.Fatalf("expected claim %s, got %s", r1.ID, active.ID)
	}
	must(t, db.Bind(ctx, active, "codex-thread-1", "gpt-5.3-codex"))
	must(t, db.Started(ctx, active, "turn-1", "codex"))

	// Edit queued r2.
	_, err = db.Command(ctx, "edit-r2", "edit-r2", func(c *Command) (any, error) {
		return c.EditQueued(r2.ID, "second task (edited)")
	})
	must(t, err)
	edited, err := db.Run(r2.ID)
	must(t, err)
	if edited.Input != "second task (edited)" {
		t.Fatalf("expected edited input, got %q", edited.Input)
	}

	// Promote r3 into live steer on active Codex run r1.
	b, err := db.Command(ctx, "promote-r3", "promote-r3", func(c *Command) (any, error) {
		return c.PromoteToSteer(r3.ID, active.ID, "steer-1")
	})
	must(t, err)
	var promo PromoteResult
	must(t, json.Unmarshal(b, &promo))
	if promo.Mode != "steer" || promo.Text != "urgent steer" {
		t.Fatalf("unexpected promote result: %+v", promo)
	}
	gotR3, err := db.Run(r3.ID)
	must(t, err)
	if gotR3.State != domain.Cancelled {
		t.Fatalf("promoted queued run should be cancelled, got %s", gotR3.State)
	}

	// Cancel queued r2 cleanly (no cancelled alert result entry in timeline).
	_, err = db.Command(ctx, "cancel-r2", "cancel-r2", func(c *Command) (any, error) {
		return c.Cancel(r2.ID)
	})
	must(t, err)

	snap, err = db.Snapshot(ctx, thread.ID)
	must(t, err)
	var hasInput, hasSteer, hasCancelledResult bool
	for _, e := range snap.Timeline {
		switch e.Kind {
		case "input":
			if e.RunID == r1.ID && e.Text == "first task" {
				hasInput = true
			}
		case "steer":
			if e.RunID == r1.ID && e.Text == "urgent steer" && e.Status == "dispatching" {
				hasSteer = true
			}
		case "result":
			if e.Status == string(domain.Cancelled) {
				hasCancelledResult = true
			}
		}
	}
	if !hasInput || !hasSteer || hasCancelledResult {
		t.Fatalf("unexpected timeline state: input=%v steer=%v cancelledResult=%v timeline=%+v",
			hasInput, hasSteer, hasCancelledResult, snap.Timeline)
	}

	// Test PromoteToFront reordering + interrupting active run.
	r4 := enqueue("q-4", "fourth task")
	r5 := enqueue("q-5", "fifth priority task")
	b, err = db.Command(ctx, "promote-r5", "promote-r5", func(c *Command) (any, error) {
		return c.PromoteToFront(r5.ID)
	})
	must(t, err)
	var front PromoAlias
	must(t, json.Unmarshal(b, &front))
	if front.Mode != "interrupt_and_run" || front.InterruptedRunID != active.ID {
		t.Fatalf("expected interrupt_and_run for %s, got %+v", active.ID, front)
	}
	// Finish active run as interrupted, then Claim must pick r5 ahead of r4.
	must(t, db.Finish(ctx, active, domain.Interrupted, "codex", "interrupted", nil, Followup{}))
	next, _, err := db.Claim(ctx)
	must(t, err)
	if next.ID != r5.ID {
		t.Fatalf("expected promoted %s ahead of %s, got %s", r5.ID, r4.ID, next.ID)
	}
}

type PromoAlias = PromoteResult
