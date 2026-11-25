package store

import (
	"context"
	"errors"
	"fmt"
	"testing"

	"vortex/internal/domain"
)

func TestReviewKeepsEvidenceAndCapsCorrections(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()
	source := domain.Thread{ID: "source", ProjectID: "front", Worktree: "source-tree"}
	target := domain.Thread{ID: "target", ProjectID: "back", Worktree: "target-tree"}
	worker := domain.Thread{ID: "worker", ProjectID: "back", Worktree: "worker-tree", TaskID: "task"}
	reviewer := domain.Thread{ID: "reviewer", ProjectID: "back", Worktree: "reviewer-dir", TaskID: "task", Role: "reviewer"}
	_, err = db.Command(ctx, "setup", "hash", func(c *Command) (any, error) {
		for _, thread := range []domain.Thread{source, target} {
			if _, err := c.Import(domain.Project{ID: thread.ProjectID}, thread.ProjectID); err != nil {
				return nil, err
			}
			if _, err := c.CreateThread(thread); err != nil {
				return nil, err
			}
		}
		if _, err := c.Enqueue(target.ID, "existing work", "agent", false); err != nil {
			return nil, err
		}
		return c.CreateTask(domain.Task{ID: "task", Title: "orders", Request: "add pagination", Check: "test",
			SourceThreadID: source.ID, TargetThreadID: target.ID, WorkerThreadID: worker.ID, WakeSource: true}, worker, reviewer, "implement")
	})
	must(t, err)

	claim := func(want string) domain.Run {
		t.Helper()
		r, _, err := db.Claim(ctx)
		must(t, err)
		if r.Kind != want {
			t.Fatalf("got %s, want %s", r.Kind, want)
		}
		return r
	}
	finish := func(r domain.Run, kind string, follow Followup) domain.Artifact {
		t.Helper()
		a := domain.Artifact{ID: kind + "-" + r.ID, RunID: r.ID, Kind: kind}
		must(t, db.Finish(ctx, r, domain.Completed, "fixture", "", &a, follow))
		if err := db.Finish(ctx, r, domain.Completed, "fixture", "", &a, follow); !errors.Is(err, domain.ErrConflict) {
			t.Fatalf("accepted duplicate completion: %v", err)
		}
		return a
	}
	busy := claim("agent")
	if busy.ThreadID != target.ID {
		t.Fatalf("existing target work was bypassed: %+v", busy)
	}
	if _, _, err := db.Claim(ctx); !errors.Is(err, domain.ErrNotFound) {
		t.Fatalf("handoff left its queue while the target was busy: %v", err)
	}
	finish(busy, "snapshot", Followup{})
	for attempt := 1; attempt <= 4; attempt++ {
		snapshot := finish(claim("agent"), "snapshot", Followup{})
		proof := finish(claim("check"), "verification", Followup{ReviewPrompt: "frozen evidence"})
		audit := claim("review")
		record := domain.Review{ID: fmt.Sprint("review-", attempt), TaskID: "task", Attempt: attempt, SnapshotID: snapshot.ID,
			EvidenceID: proof.ID, Verdict: domain.Verdict{Decision: "revision_requested",
				Findings: []domain.Finding{{File: "orders.go", Line: attempt, Issue: "fix pagination"}}}}
		finish(audit, "review", Followup{Review: &record})
		saved, err := db.Review(record.ID)
		must(t, err)
		if saved.Attempt != attempt || saved.ArtifactID == "" || saved.SnapshotID != snapshot.ID {
			t.Fatalf("review was not bound to its attempt: %+v", saved)
		}
	}
	task, err := db.Task("task")
	must(t, err)
	if task.State != domain.TaskBlocked || task.Attempt != 4 {
		t.Fatalf("revision limit not enforced: %+v", task)
	}
	if _, _, err := db.Claim(ctx); !errors.Is(err, domain.ErrNotFound) {
		t.Fatalf("unexpected new work after the review limit: %v", err)
	}
	snap, err := db.Snapshot(ctx, target.ID)
	must(t, err)
	requests := 0
	for _, item := range snap.Timeline {
		if item.Status == "task_request" {
			requests++
		}
	}
	if requests != 1 {
		t.Fatalf("durable request missing or duplicated: %+v", snap.Timeline)
	}
}
