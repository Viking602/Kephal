package store

import (
	"context"
	"database/sql"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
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
		return c.PromoteToFront(r5.ID, active.ID)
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

func TestStorePromoteToSteerSupportsAGYAndRejectsClaude(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	agyThread := domain.Thread{ID: "thr-agy-steer", ProjectID: "proj-steer", Runtime: "agy", Worktree: "wt-agy"}
	claudeThread := domain.Thread{ID: "thr-claude-steer", ProjectID: "proj-steer", Runtime: "claude", Worktree: "wt-claude"}
	_, err = db.Command(ctx, "setup-steer", "setup-steer", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "proj-steer", Path: "path-steer"}, "path-steer"); err != nil {
			return nil, err
		}
		if _, err := c.CreateThread(agyThread); err != nil {
			return nil, err
		}
		return c.CreateThread(claudeThread)
	})
	must(t, err)

	enqueue := func(cmdID, threadID, text string) domain.Run {
		t.Helper()
		b, err := db.Command(ctx, cmdID, cmdID, func(c *Command) (any, error) {
			return c.Enqueue(threadID, text, "agent", true)
		})
		must(t, err)
		var r domain.Run
		must(t, json.Unmarshal(b, &r))
		return r
	}

	_ = enqueue("agy-q1", agyThread.ID, "first agy task")
	agyQueued := enqueue("agy-q2", agyThread.ID, "steer agy mid-turn")
	activeAGY, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Bind(ctx, activeAGY, "agy-sess-1", "gemini-4-neon"))
	must(t, db.Started(ctx, activeAGY, "agy-sess-1", "agy"))

	b, err := db.Command(ctx, "agy-prom", "agy-prom", func(c *Command) (any, error) {
		return c.PromoteToSteer(agyQueued.ID, activeAGY.ID, "agy-steer-1")
	})
	must(t, err)
	var promo PromoteResult
	must(t, json.Unmarshal(b, &promo))
	if promo.Mode != "steer" || promo.Text != "steer agy mid-turn" {
		t.Fatalf("expected AGY promote-to-steer to succeed, got %+v", promo)
	}

	_ = enqueue("cl-q1", claudeThread.ID, "first claude task")
	claudeQueued := enqueue("cl-q2", claudeThread.ID, "try steer claude")
	activeClaude, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Bind(ctx, activeClaude, "claude-sess-1", "claude-sonnet"))
	must(t, db.Started(ctx, activeClaude, "claude-turn-1", "claude"))

	if _, err := db.Command(ctx, "cl-prom", "cl-prom", func(c *Command) (any, error) {
		return c.PromoteToSteer(claudeQueued.ID, activeClaude.ID, "cl-steer-1")
	}); err == nil {
		t.Fatal("expected Claude PromoteToSteer to be rejected")
	}
}

func TestClaimAllowsConcurrentSessionsInSameWorktree(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()

	sharedDir := "/tmp/shared-akivili-main"
	t1 := domain.Thread{ID: "thr-codex", ProjectID: "proj-1", Worktree: sharedDir, Runtime: "codex"}
	t2 := domain.Thread{ID: "thr-agy", ProjectID: "proj-1", Worktree: sharedDir, Runtime: "agy"}
	_, err = db.Command(ctx, "setup-conc", "hash", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "proj-1", Path: sharedDir}, sharedDir); err != nil {
			return nil, err
		}
		if _, err := c.CreateThread(t1); err != nil {
			return nil, err
		}
		return c.CreateThread(t2)
	})
	must(t, err)

	enqueue := func(cmdID, threadID, text string) domain.Run {
		t.Helper()
		b, err := db.Command(ctx, cmdID, cmdID, func(c *Command) (any, error) {
			return c.Enqueue(threadID, text, "agent", true)
		})
		must(t, err)
		var r domain.Run
		must(t, json.Unmarshal(b, &r))
		return r
	}

	r1a := enqueue("c-1a", t1.ID, "session 1 first")
	r1b := enqueue("c-1b", t1.ID, "session 1 second")
	r2a := enqueue("c-2a", t2.ID, "session 2 first")

	// First claim picks r1a on thread 1.
	c1, _, err := db.Claim(ctx)
	must(t, err)
	if c1.ID != r1a.ID {
		t.Fatalf("first claim got %s, want %s", c1.ID, r1a.ID)
	}

	// Second claim MUST immediately pick r2a on thread 2 even though both threads share the exact same Worktree!
	c2, _, err := db.Claim(ctx)
	must(t, err)
	if c2.ID != r2a.ID {
		t.Fatalf("second claim got %s, want %s (same-directory concurrent session)", c2.ID, r2a.ID)
	}

	// Third claim must wait because r1b belongs to already-busy thread 1.
	if _, _, err := db.Claim(ctx); err != domain.ErrNotFound {
		t.Fatalf("expected ErrNotFound while thread 1 is still active, got %v", err)
	}

	// Finishing thread 1 unblocks r1b while thread 2 remains independently leased.
	must(t, db.Finish(ctx, c1, domain.Completed, "codex", "done", nil, Followup{}))
	if leased2, err := db.IsLeased(t2.ID); err != nil || !leased2 {
		t.Fatalf("expected thread 2 to remain leased, leased=%v err=%v", leased2, err)
	}
	c3, _, err := db.Claim(ctx)
	must(t, err)
	if c3.ID != r1b.ID {
		t.Fatalf("third claim got %s, want %s", c3.ID, r1b.ID)
	}
}

func TestMigrationV5ToV6ThreadLeases(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	// Build a schema v5 database with an active worktree-keyed lease, then reopen via Open()
	// to verify 006_thread_leases.sql upgrades cleanly without data loss or FK violations.
	db, err := Open(ctx, dir)
	must(t, err)
	_, err = db.Command(ctx, "mig-setup", "hash", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "p-mig", Path: "/repo/mig"}, "/repo/mig"); err != nil {
			return nil, err
		}
		if _, err := c.CreateThread(domain.Thread{ID: "t-mig", ProjectID: "p-mig", Worktree: "/repo/mig"}); err != nil {
			return nil, err
		}
		return c.Enqueue("t-mig", "hello", "agent", true)
	})
	must(t, err)
	r, _, err := db.Claim(ctx)
	must(t, err)
	// Revert leases table back to v5 layout and user_version=5 to test the real upgrade path.
	must(t, db.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec(`DROP INDEX timeline_by_thread_run`); err != nil {
			return err
		}
		if _, err := tx.Exec(`ALTER TABLE timeline DROP COLUMN run_id`); err != nil {
			return err
		}
		if _, err := tx.Exec(`DROP INDEX events_by_run_timing`); err != nil {
			return err
		}
		if _, err := tx.Exec(`ALTER TABLE events DROP COLUMN entry_seq`); err != nil {
			return err
		}
		if _, err := tx.Exec(`DROP TABLE leases`); err != nil {
			return err
		}
		if _, err := tx.Exec(`CREATE TABLE leases (worktree TEXT PRIMARY KEY, run_id TEXT NOT NULL UNIQUE REFERENCES runs(id))`); err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO leases(worktree, run_id) VALUES(?, ?)`, "/repo/mig", r.ID); err != nil {
			return err
		}
		_, err := tx.Exec(`PRAGMA user_version=5`)
		return err
	}))
	must(t, db.Close())

	upgraded, err := Open(ctx, dir)
	must(t, err)
	defer upgraded.Close()

	var inputID string
	must(t, upgraded.db.QueryRow(`SELECT id FROM timeline WHERE thread_id=? AND
		coalesce(run_id,json_extract(data,'$.RunID'))=? AND run_id IS NULL`, "t-mig", r.ID).Scan(&inputID))
	if inputID != r.ID+"/input" {
		t.Fatalf("expected the legacy input in the run index, got %q", inputID)
	}

	leased, err := upgraded.IsLeased("t-mig")
	must(t, err)
	if !leased {
		t.Fatal("expected v5 worktree lease to migrate cleanly to v6 thread_id lease")
	}
}

type PromoAlias = PromoteResult
