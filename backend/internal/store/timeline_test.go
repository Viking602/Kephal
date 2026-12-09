package store

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"kephal/internal/domain"
)

func TestForegroundTimelineStreamDelta(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()
	thread := domain.Thread{ID: "stream", Runtime: "codex", Worktree: "stream", ProjectID: "p"}
	_, err = db.Command(ctx, "setup", "setup", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: "stream"}, "stream"); err != nil {
			return nil, err
		}
		if _, err := c.CreateThread(thread); err != nil {
			return nil, err
		}
		return c.Enqueue(thread.ID, "Check the files", "agent", true)
	})
	must(t, err)
	run, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Bind(ctx, run, "runtime", "model"))
	must(t, db.Started(ctx, run, "turn", "codex"))
	steps := make([]Update, 156)
	for i := range steps {
		steps[i] = Update{ID: fmt.Sprintf("step-%d", i), Kind: "tool", Title: "Shell · go test", Text: strings.Repeat("test output\n", 512), Status: "completed"}
	}
	steps[155].Status = "inProgress"
	must(t, db.Updates(ctx, run, "codex", steps))
	first, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	must(t, db.Updates(ctx, run, "codex", []Update{
		{ID: "step-155", Kind: "tool", Text: "line one\n", Append: true},
		{ID: "usage", Kind: "usage", Text: "512"},
		{ID: "step-155", Kind: "tool", Text: "line two\n", Append: true},
	}))
	delta, err := db.SnapshotWithOptions(ctx, thread.ID, nil, TimelineOptions{TimelineCursors: map[string]int64{thread.ID: first.CutoffSeq}})
	must(t, err)
	if !delta.TimelineDelta || len(delta.Timeline) != 2 || delta.Timeline[0].Seq != first.Timeline[len(first.Timeline)-1].Seq ||
		!strings.HasSuffix(delta.Timeline[0].Text, "line one\nline two\n") || delta.Timeline[1].Kind != "usage" {
		t.Fatal("expected one updated command at its original position and the newly inserted usage entry")
	}
	full, err := db.Snapshot(ctx, thread.ID)
	must(t, err)
	fullWire, err := json.Marshal(full)
	must(t, err)
	deltaWire, err := json.Marshal(delta)
	must(t, err)
	t.Logf("156-step foreground snapshot: %d bytes full, %d bytes after stdout and usage", len(fullWire), len(deltaWire))
	if len(deltaWire)*50 >= len(fullWire) {
		t.Fatal("streaming refresh repeated historical output")
	}
	options := TimelineOptions{TimelineCursors: map[string]int64{thread.ID: delta.CutoffSeq}}
	idle, err := db.SnapshotWithOptions(ctx, thread.ID, nil, options)
	must(t, err)
	if !idle.TimelineDelta || len(idle.Timeline) != 0 {
		t.Fatal("an unchanged thread should have an empty delta")
	}
	must(t, db.Finish(ctx, run, domain.Completed, "codex", "", nil, Followup{}))
	settled, err := db.SnapshotWithOptions(ctx, thread.ID, nil, options)
	must(t, err)
	if settled.TimelineDelta || len(settled.Timeline) < len(full.Timeline) {
		t.Fatal("run completion must reconcile the full timeline")
	}
}

func TestSnapshotIncludesChangedBackgroundTimelinesSinceCutoff(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()

	project := domain.Project{ID: "proj-refresh", Path: "refresh"}
	_, err = db.Command(ctx, "project", "project", func(c *Command) (any, error) {
		return c.Import(project, project.Path)
	})
	must(t, err)
	start := func(id string) domain.Run {
		_, err := db.Command(ctx, id, id, func(c *Command) (any, error) {
			if _, err := c.CreateThread(domain.Thread{ID: id, ProjectID: project.ID, Runtime: "codex", Worktree: id}); err != nil {
				return nil, err
			}
			return c.Enqueue(id, "Run concurrently", "agent", true)
		})
		must(t, err)
		run, _, err := db.Claim(ctx)
		must(t, err)
		must(t, db.Bind(ctx, run, id, "gpt-6.2-sol"))
		must(t, db.Started(ctx, run, id, "codex"))
		must(t, db.Updates(ctx, run, "codex", []Update{{ID: "answer", Kind: "assistant", Text: "Initial"}}))
		return run
	}
	foreground := start("fg")
	background := start("bg")
	first, err := db.Snapshot(ctx, foreground.ThreadID)
	must(t, err)
	if _, ok := first.ExtraTimelines[background.ThreadID]; !ok {
		t.Fatal("the first snapshot must warm the other running session")
	}
	must(t, db.Updates(ctx, foreground, "codex", []Update{{ID: "answer", Kind: "assistant", Text: " more", Append: true}}))
	second, err := db.SnapshotWithOptions(ctx, foreground.ThreadID, nil, TimelineOptions{TimelineEventsAfter: first.CutoffSeq})
	must(t, err)
	if len(second.ExtraTimelines) != 0 {
		t.Fatal("foreground updates should not repeat the unchanged background timeline")
	}
	must(t, db.Updates(ctx, background, "codex", []Update{{ID: "answer", Kind: "assistant", Text: " updated", Append: true}}))
	third, err := db.SnapshotWithOptions(ctx, foreground.ThreadID, nil, TimelineOptions{TimelineEventsAfter: second.CutoffSeq})
	must(t, err)
	entries := third.ExtraTimelines[background.ThreadID].Entries
	if len(entries) == 0 || entries[len(entries)-1].Text != "Initial updated" {
		t.Fatal("an update to an existing entry must be included using the event cutoff")
	}
	partial, err := db.SnapshotWithOptions(ctx, foreground.ThreadID, nil, TimelineOptions{
		TimelineEventsAfter: second.CutoffSeq,
		TimelineCursors:     map[string]int64{foreground.ThreadID: second.CutoffSeq, background.ThreadID: first.CutoffSeq},
	})
	must(t, err)
	bg := partial.ExtraTimelines[background.ThreadID]
	if !partial.TimelineDelta || len(partial.Timeline) != 0 || !bg.Delta || len(bg.Entries) != 1 || bg.Entries[0].Text != "Initial updated" {
		t.Fatal("an active background timeline must resume from its own last delivered snapshot")
	}
}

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

func TestTimelineOptionsMaxTurnsDeltaAndCompact(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer func() { _ = db.Close() }()

	thread := domain.Thread{ID: "thr-opt", ProjectID: "proj-opt", Runtime: "codex", Worktree: "wt-opt"}
	_, err = db.Command(ctx, "setup-opt", "setup", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: "path-opt"}, "path-opt"); err != nil {
			return nil, err
		}
		return c.CreateThread(thread)
	})
	must(t, err)

	bigContent := strings.Repeat("func line() {}\n", 400) // ~6KB tool payload
	for turn := 1; turn <= 6; turn++ {
		_, err = db.Command(ctx, fmt.Sprintf("run-opt-%d", turn), fmt.Sprintf("run-opt-%d", turn), func(c *Command) (any, error) {
			return c.Enqueue(thread.ID, fmt.Sprintf("Turn %d question", turn), "agent", true)
		})
		must(t, err)
		active, _, err := db.Claim(ctx)
		must(t, err)
		must(t, db.Updates(ctx, active, "codex", []Update{
			{ID: "tool-big", Kind: "tool", Title: "write_file", Status: "completed", Text: fmt.Sprintf(`{"Path":"/repo/file_%d.go","Content":%q}`, turn, bigContent)},
			{ID: "asst-1", Kind: "assistant", Title: "Codex", Status: "completed", Text: fmt.Sprintf("Turn %d answer", turn)},
		}))
		must(t, db.Finish(ctx, active, domain.Completed, "codex", "", nil, Followup{}))
	}

	// 1. MaxTurns=2 + Compact=true returns only the last 2 turns with HasOlder=true and trimmed tool payload
	snap, err := db.SnapshotWithOptions(ctx, thread.ID, nil, TimelineOptions{MaxTurns: 2, Compact: true, SkipExtras: true})
	must(t, err)
	if !snap.HasOlder {
		t.Fatalf("expected HasOlder=true when capping 6 turns to MaxTurns=2")
	}
	var inputs []string
	var compactedToolText string
	var toolEntryID string
	for _, e := range snap.Timeline {
		if e.Kind == "input" {
			inputs = append(inputs, e.Text)
		}
		if e.Kind == "tool" {
			compactedToolText = e.Text
			toolEntryID = e.ID
		}
	}
	if len(inputs) != 2 || inputs[0] != "Turn 5 question" || inputs[1] != "Turn 6 question" {
		t.Fatalf("expected only Turn 5 & Turn 6 inputs, got %v", inputs)
	}
	if len(compactedToolText) >= len(bigContent)/2 || !strings.Contains(compactedToolText, "/repo/file_6.go") {
		t.Fatalf("expected compact tool JSON to preserve Path while shrinking huge Content (len=%d)", len(compactedToolText))
	}

	// 2. TimelineEntry fetches the full untruncated entry on demand
	fullEntry, err := db.TimelineEntry(thread.ID, toolEntryID)
	must(t, err)
	if len(fullEntry.Text) < len(bigContent) {
		t.Fatalf("expected full TimelineEntry text, got len=%d", len(fullEntry.Text))
	}

	// 3. HistoryWithOptions(before, MaxTurns=2) loads Turn 3 & Turn 4 with HasOlder=true
	older, hasOlder, err := db.HistoryWithOptions(thread.ID, snap.Timeline[0].Seq, TimelineOptions{MaxTurns: 2, Compact: true})
	must(t, err)
	if !hasOlder {
		t.Fatalf("expected HasOlder=true for turns 1-2 remaining")
	}
	var olderInputs []string
	for _, e := range older {
		if e.Kind == "input" {
			olderInputs = append(olderInputs, e.Text)
		}
	}
	if len(olderInputs) != 2 || olderInputs[0] != "Turn 3 question" || olderInputs[1] != "Turn 4 question" {
		t.Fatalf("expected Turn 3 & Turn 4 inputs, got %v", olderInputs)
	}

	// 4. AfterSeq delta sync returns 0 entries when caught up, and only the new turn after a new run
	lastSeq := snap.Timeline[len(snap.Timeline)-1].Seq
	deltaEmpty, err := db.SnapshotWithOptions(ctx, thread.ID, nil, TimelineOptions{AfterSeq: lastSeq, Compact: true, SkipExtras: true})
	must(t, err)
	if len(deltaEmpty.Timeline) != 0 {
		t.Fatalf("expected 0 delta entries when already at tail, got %d", len(deltaEmpty.Timeline))
	}

	_, err = db.Command(ctx, "run-opt-7", "run-opt-7", func(c *Command) (any, error) {
		return c.Enqueue(thread.ID, "Turn 7 question", "agent", true)
	})
	must(t, err)
	active7, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Updates(ctx, active7, "codex", []Update{
		{ID: "asst-7", Kind: "assistant", Title: "Codex", Status: "completed", Text: "Turn 7 answer"},
	}))
	must(t, db.Finish(ctx, active7, domain.Completed, "codex", "", nil, Followup{}))

	delta7, err := db.SnapshotWithOptions(ctx, thread.ID, nil, TimelineOptions{AfterSeq: lastSeq, Compact: true, SkipExtras: true})
	must(t, err)
	if len(delta7.Timeline) < 2 || delta7.Timeline[0].Text != "Turn 7 question" {
		t.Fatalf("expected only Turn 7 in delta sync, got %+v", delta7.Timeline)
	}
}
