package store

import (
	"context"
	"fmt"
	"strings"
	"testing"

	"vortex/internal/domain"
)

func TestTimelineKeepsFullTurnAndNeverHidesSmallThreads(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	thread := domain.Thread{ID: "thr-tl", ProjectID: "proj-tl", Runtime: "codex", Worktree: "wt-tl"}
	_, err = db.Command(ctx, "setup-tl", "setup", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: "path-tl"}, "path-tl"); err != nil {
			return nil, err
		}
		return c.CreateThread(thread)
	})
	must(t, err)

	_, err = db.Command(ctx, "run-1", "run-1", func(c *Command) (any, error) {
		return c.Enqueue(thread.ID, "分析一下这个项目", "agent", true)
	})
	must(t, err)
	active, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Bind(ctx, active, "codex-tl", "gpt-6.2-sol"))
	must(t, db.Started(ctx, active, "turn-1", "codex"))

	// Emit 45 tool calls + 2 assistant blocks in a single turn (previously >24 hid the user's own prompt!)
	updates := make([]Update, 0, 47)
	updates = append(updates, Update{ID: "a-1", Kind: "assistant", Title: "Codex", Text: "开始分析项目。"})
	for i := range 45 {
		updates = append(updates, Update{
			ID:     fmt.Sprintf("tool-%d", i),
			Kind:   "tool",
			Title:  fmt.Sprintf("Shell · cat file-%d.ts", i),
			Status: "completed (0)",
		})
	}
	updates = append(updates, Update{ID: "a-2", Kind: "assistant", Title: "Codex", Text: "分析完成。"})
	must(t, db.Updates(ctx, active, "codex", updates))

	snap, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	if snap.HasOlder {
		t.Fatalf("single 45-tool turn must NOT hide earlier messages behind HasOlder (got len=%d)", len(snap.Timeline))
	}
	if len(snap.Timeline) == 0 || snap.Timeline[0].Kind != "input" || snap.Timeline[0].Text != "分析一下这个项目" {
		t.Fatalf("expected user's first prompt to remain visible at start of timeline, got %+v", snap.Timeline[:min(3, len(snap.Timeline))])
	}
	if active.StartedAt.IsZero() {
		t.Fatal("expected Claim to record StartedAt")
	}
	must(t, db.Finish(ctx, active, domain.Completed, "codex", "", nil, Followup{}))
	snap2, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	if len(snap2.Runs) == 0 || snap2.Runs[0].StartedAt.IsZero() || snap2.Runs[0].FinishedAt.IsZero() {
		t.Fatalf("expected finished run to carry StartedAt and FinishedAt: %+v", snap2.Runs)
	}
}

func TestFinishSettlesInFlightToolAndReasoningEntries(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	thread := domain.Thread{ID: "thr-int", ProjectID: "proj-int", Runtime: "agy", Worktree: "wt-int"}
	_, err = db.Command(ctx, "setup-int", "setup", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: "path-int"}, "path-int"); err != nil {
			return nil, err
		}
		return c.CreateThread(thread)
	})
	must(t, err)

	_, err = db.Command(ctx, "run-int", "run-int", func(c *Command) (any, error) {
		return c.Enqueue(thread.ID, "继续分析", "agent", true)
	})
	must(t, err)
	active, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Started(ctx, active, "turn-int", "agy"))

	must(t, db.Updates(ctx, active, "agy", []Update{
		{ID: "think-1", Kind: "reasoning", Title: "Thinking", Text: "正在分析文件结构", Status: "inProgress"},
		{ID: "tool-done", Kind: "tool", Title: "read_file", Text: `{"Path":"/repo/a.go"}`, Status: "completed"},
		{ID: "tool-live", Kind: "tool", Title: "read_file", Text: `{"Path":"/repo/b.go"}`, Status: "inProgress"},
	}))

	must(t, db.Finish(ctx, active, domain.Interrupted, "agy", "The managed provider process exited after interruption.", nil, Followup{}))

	snap, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	statuses := map[string]string{}
	for _, e := range snap.Timeline {
		statuses[e.ID] = e.Status
	}
	if statuses[active.ID+"/tool-done"] != "completed" {
		t.Fatalf("already-completed tool must stay completed, got %q (all=%v)", statuses[active.ID+"/tool-done"], statuses)
	}
	if statuses[active.ID+"/tool-live"] != "interrupted" {
		t.Fatalf("in-flight tool must settle to interrupted, got %q (all=%v)", statuses[active.ID+"/tool-live"], statuses)
	}
	if statuses[active.ID+"/think-1"] != "interrupted" {
		t.Fatalf("in-flight reasoning must settle to interrupted, got %q (all=%v)", statuses[active.ID+"/think-1"], statuses)
	}
}

func TestEnqueueWithAttachmentsPersistsOnRunAndTimelineEntry(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	thread := domain.Thread{ID: "thr-att", ProjectID: "proj-att", Runtime: "codex", Worktree: "wt-att"}
	_, err = db.Command(ctx, "setup-att", "setup", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: "path-att"}, "path-att"); err != nil {
			return nil, err
		}
		return c.CreateThread(thread)
	})
	must(t, err)

	atts := []domain.Attachment{{ID: "att-1", Name: "shot.png", Path: "/tmp/shot.png", MIMEType: "image/png", SizeBytes: 1234}}
	_, err = db.Command(ctx, "run-att", "run-att", func(c *Command) (any, error) {
		return c.EnqueueWithAttachments(thread.ID, "看看这张图", "agent", true, atts)
	})
	must(t, err)

	active, _, err := db.Claim(ctx)
	must(t, err)
	if len(active.Attachments) != 1 || active.Attachments[0].Path != "/tmp/shot.png" {
		t.Fatalf("claimed run lost attachments: %+v", active.Attachments)
	}
	snap, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	if len(snap.Timeline) == 0 || len(snap.Timeline[0].Attachments) != 1 || snap.Timeline[0].Attachments[0].Name != "shot.png" {
		t.Fatalf("expected input timeline entry to carry attachments, got %+v", snap.Timeline)
	}
}

func TestToolEntryTimingExitCodeAndOutputRingBuffer(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	thread := domain.Thread{ID: "thr-ring", ProjectID: "proj-ring", Runtime: "codex", Worktree: "wt-ring"}
	_, err = db.Command(ctx, "setup-ring", "setup", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: "path-ring"}, "path-ring"); err != nil {
			return nil, err
		}
		return c.CreateThread(thread)
	})
	must(t, err)

	_, err = db.Command(ctx, "enq-ring", "enq-ring", func(c *Command) (any, error) {
		return c.Enqueue(thread.ID, "run long test", "agent", true)
	})
	must(t, err)
	active, _, err := db.Claim(ctx)
	must(t, err)

	wantID := active.ID + "/tool-1"
	// Start tool entry -> StartedAt stamped, EndedAt empty
	must(t, db.Updates(ctx, active, "codex", []Update{{
		ID: "tool-1", Kind: "tool", Title: "Shell · go test ./...", Status: "inProgress", Text: "line 1\n",
	}}))
	snap1, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	var entry1 domain.Entry
	for _, e := range snap1.Timeline {
		if e.ID == wantID {
			entry1 = e
		}
	}
	if entry1.StartedAt.IsZero() || !entry1.EndedAt.IsZero() {
		t.Fatalf("expected StartedAt set and EndedAt zero while running: %+v", entry1)
	}

	// Stream 520 lines + finish with ExitCode=1 -> ring buffer keeps head 200 & tail 200 and records OutputLines/ExitCode/EndedAt
	var big strings.Builder
	for i := 1; i <= 520; i++ {
		fmt.Fprintf(&big, "output-line-%03d\n", i)
	}
	ec := 1
	must(t, db.Updates(ctx, active, "codex", []Update{{
		ID: "tool-1", Kind: "tool", Title: "Shell · go test ./...", Status: "failed (1)",
		Text: big.String(), ExitCode: &ec,
	}}))
	snap2, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	var entry2 domain.Entry
	for _, e := range snap2.Timeline {
		if e.ID == wantID {
			entry2 = e
		}
	}
	if entry2.EndedAt.IsZero() || entry2.EndedAt.Before(entry2.StartedAt) {
		t.Fatalf("expected EndedAt >= StartedAt: %+v", entry2)
	}
	if entry2.ExitCode == nil || *entry2.ExitCode != 1 {
		t.Fatalf("expected ExitCode=1 persisted, got %+v", entry2.ExitCode)
	}
	if entry2.OutputLines < 500 || entry2.OutputBytes < 4000 {
		t.Fatalf("expected OutputLines>=500 and OutputBytes>=4000, got lines=%d bytes=%d", entry2.OutputLines, entry2.OutputBytes)
	}
	if !strings.Contains(entry2.OutputHead, "output-line-001") || !strings.Contains(entry2.OutputTail, "output-line-520") {
		t.Fatalf("expected head/tail ring buffer to retain first and last lines")
	}
}
