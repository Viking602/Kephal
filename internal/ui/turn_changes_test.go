package ui

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"vortex/internal/domain"
	"github.com/egoist/mygo/ui"
)

func TestBuildChangeTreeCompressionAndAggregation(t *testing.T) {
	// 1. Branching under internal/ keeps "internal" as the single top-level collapsed row.
	files := []domain.ChangedFile{
		{Path: "internal/app/app.go", Status: "M", Added: 80, Removed: 12},
		{Path: "internal/domain/model.go", Status: "M", Added: 24, Removed: 4},
		{Path: "internal/runtime/codex/codex.go", Status: "M", Added: 91, Removed: 30},
		{Path: "internal/ui/attachments.go", Status: "M", Added: 48, Removed: 19},
		{Path: "internal/ui/chat.go", Status: "M", Added: 182, Removed: 176},
	}
	tree := buildChangeTree(files)
	if len(tree) != 1 || !tree[0].IsDir || tree[0].Name != "internal" {
		t.Fatalf("expected single top-level dir 'internal', got %+v", tree)
	}
	if tree[0].Added != 425 || tree[0].Removed != 241 {
		t.Fatalf("expected aggregated +425 -241 on internal, got +%d -%d", tree[0].Added, tree[0].Removed)
	}
	// Single-child nested chain internal/runtime/codex compresses into "runtime/codex".
	foundCompressed := false
	for _, ch := range tree[0].Children {
		if ch.IsDir && ch.Name == "runtime/codex" {
			foundCompressed = true
			if ch.Added != 91 || ch.Removed != 30 {
				t.Fatalf("unexpected compressed dir stats: %+v", ch)
			}
		}
	}
	if !foundCompressed {
		t.Fatalf("expected compressed child dir 'runtime/codex' under internal, got %+v", tree[0].Children)
	}

	// 2. Single-child chain at top level compresses directly to "internal/ui".
	singleChain := buildChangeTree([]domain.ChangedFile{
		{Path: "internal/ui/chat.go", Status: "M", Added: 10, Removed: 2},
		{Path: "internal/ui/ui.go", Status: "M", Added: 5, Removed: 1},
	})
	if len(singleChain) != 1 || singleChain[0].Name != "internal/ui" || len(singleChain[0].Children) != 2 {
		t.Fatalf("expected compressed top-level 'internal/ui' with 2 files, got %+v", singleChain)
	}
}

func TestTurnChangesCardRenderAndInteractions(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	tc := domain.TurnChanges{
		Added:   425,
		Removed: 241,
		Files: []domain.ChangedFile{
			{Path: "internal/app/app.go", Status: "M", Added: 42, Removed: 11},
			{Path: "internal/app/handoff.go", Status: "A", Added: 55, Removed: 0},
			{Path: "internal/domain/model.go", Status: "M", Added: 18, Removed: 6},
			{Path: "internal/runtime/agy/agy.go", Status: "M", Added: 21, Removed: 9},
			{Path: "internal/runtime/agy/agy_test.go", Status: "M", Added: 15, Removed: 4},
			{Path: "internal/runtime/claude/claude.go", Status: "M", Added: 19, Removed: 7},
			{Path: "internal/runtime/claude/claude_test.go", Status: "M", Added: 14, Removed: 5},
			{Path: "internal/runtime/codex/codex.go", Status: "M", Added: 26, Removed: 14},
			{Path: "internal/runtime/codex/codex_test.go", Status: "M", Added: 17, Removed: 8},
			{Path: "internal/runtime/runtime.go", Status: "M", Added: 12, Removed: 3},
			{Path: "internal/ui/attachments.go", Status: "M", Added: 31, Removed: 18},
			{Path: "internal/ui/catalog.go", Status: "M", Added: 16, Removed: 2},
			{Path: "internal/ui/chat.go", Status: "M", Added: 44, Removed: 39},
			{Path: "internal/ui/image_viewer.go", Status: "A", Added: 38, Removed: 0},
			{Path: "internal/ui/image_viewer_test.go", Status: "A", Added: 22, Removed: 0},
			{Path: "internal/ui/ui.go", Status: "M", Added: 20, Removed: 68},
			{Path: "internal/ui/ui_test.go", Status: "M", Added: 15, Removed: 47},
		},
	}

	threadID := s.selected
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			s.snapshot.Threads[i].BaseCommit = "deadbeef"
		}
	}
	runID := "run-changes-1"
	s.snapshot.Runs = []domain.Run{
		{
			ID:         runID,
			ThreadID:   threadID,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-90 * time.Second),
			StartedAt:  now.Add(-88 * time.Second),
			FinishedAt: now.Add(-10 * time.Second),
		},
	}
	v := s.session(threadID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "e-in", RunID: runID, Kind: "input", Title: "User", Text: "优化图片预览和文件变更展示"},
		{Seq: 2, ID: "e-asst", RunID: runID, Kind: "assistant", Title: "Codex", Text: "已完成全部 17 个文件的修改并通过测试。", Status: "completed"},
		{Seq: 3, ID: "e-chg", RunID: runID, Kind: "changes", Title: "Changed files", Text: domain.FormatTurnChanges(tc), Status: "completed"},
	}

	tester := ui.NewTester(s.view, 1280, 820)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tester.Frame()
	for elapsed := time.Duration(0); tester.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tester.Advance(16 * time.Millisecond)
	}
	if tester.FramePending() {
		t.Fatal("turn changes card did not settle to 0 FPS at idle")
	}

	clickButton := func(label string) {
		t.Helper()
		btn, ok := tester.AccessByRole(ui.RoleButton, label)
		if !ok {
			t.Fatalf("expected button with label %q, texts=%v", label, tester.Texts())
		}
		tester.ClickAt(btn.Bounds.X+btn.Bounds.W/2, btn.Bounds.Y+btn.Bounds.H/2)
		for elapsed := time.Duration(0); tester.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
			tester.Advance(16 * time.Millisecond)
		}
	}

	// Verify collapsed default view matches target layout.
	for _, want := range []string{"17 个已更改的文件", "+425", "-241", "打开差异", "internal"} {
		if !tester.HasText(want) {
			t.Fatalf("expected %q in collapsed turn changes card, got texts=%v", want, tester.Texts())
		}
	}
	if tester.HasText("chat.go") {
		t.Fatal("expected nested file 'chat.go' to be hidden while 'internal' is collapsed")
	}

	// Optional visual capture when AKIVLI_CAPTURE_DIR is set.
	if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
		saveSnapshot(t, dir, "turn-changes-collapsed-light", tester)
	}

	// Click "展开全部" to expand the entire folder tree.
	clickButton("展开全部")
	if !tester.HasText("chat.go") || !tester.HasText("handoff.go") {
		t.Fatalf("expected nested files 'chat.go' and 'handoff.go' after expanding all, texts=%v", tester.Texts())
	}
	if tester.FramePending() {
		t.Fatal("expanded turn changes card did not settle to 0 FPS")
	}
	if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
		saveSnapshot(t, dir, "turn-changes-expanded-light", tester)
		s.prefs.Appearance = "dark"
		tester.Frame()
		saveSnapshot(t, dir, "turn-changes-expanded-dark", tester)
		s.prefs.Appearance = "light"
		tester.Frame()
	}

	// Click a specific visible file row -> opens right-side Workspace Changes diff for that file.
	clickButton("internal/app/app.go")
	if !s.prefs.ShowWorkspace || s.page != 1 {
		t.Fatalf("expected Workspace Changes tab open after clicking file, got ShowWorkspace=%v page=%d", s.prefs.ShowWorkspace, s.page)
	}
	if pv := s.panel(threadID); pv.diffPath != "internal/app/app.go" {
		t.Fatalf("expected diffPath='internal/app/app.go', got %q", pv.diffPath)
	}

	// Click "收起全部" -> collapses back cleanly.
	clickButton("收起全部")
	if tester.HasText("chat.go") {
		t.Fatal("expected 'chat.go' hidden after collapsing all")
	}

	// Click "打开差异" -> opens Changes tab list (clearing single-file diff when >1 files).
	s.prefs.ShowWorkspace = false
	s.page = 0
	tester.Frame()
	clickButton("打开差异")
	if !s.prefs.ShowWorkspace || s.page != 1 {
		t.Fatalf("expected Workspace Changes tab open after clicking '打开差异', got ShowWorkspace=%v page=%d", s.prefs.ShowWorkspace, s.page)
	}
	if pv := s.panel(threadID); pv.diffPath != "" {
		t.Fatalf("expected multi-file '打开差异' to open Changes overview list, got diffPath=%q", pv.diffPath)
	}
}

func TestTurnChangesFallbackFromToolEdits(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	threadID := s.selected
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			s.snapshot.Threads[i].Worktree = filepath.FromSlash("/repo/project")
		}
	}
	runID := "run-legacy-1"
	s.snapshot.Runs = []domain.Run{
		{
			ID:         runID,
			ThreadID:   threadID,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-30 * time.Second),
			FinishedAt: now.Add(-5 * time.Second),
		},
	}
	history := []domain.Entry{
		{Seq: 1, ID: "e1", RunID: runID, Kind: "input", Title: "User", Text: "改两个文件"},
		{Seq: 2, ID: "e2", RunID: runID, Kind: "tool", Title: "Edit", Status: "completed",
			Text: `{"file_path":"/repo/project/internal/ui/chat.go","old_string":"a\n","new_string":"a\nb\nc\n"}`},
		{Seq: 3, ID: "e3", RunID: runID, Kind: "tool", Title: "Write", Status: "completed",
			Text: `{"file_path":"/repo/project/internal/ui/new.go","content":"package ui\n\nfunc X() {}\n"}`},
		{Seq: 4, ID: "e4", RunID: runID, Kind: "assistant", Title: "Claude Code", Text: "已修改完成。", Status: "completed"},
	}

	rows := s.buildTimelineRows(threadID, history)
	var found *domain.TurnChanges
	for _, r := range rows {
		if r.kind == timelineRowChanges {
			found = r.turnChanges
		}
	}
	if found == nil {
		t.Fatal("expected fallback TurnChanges row synthesized from Edit/Write tool entries")
	}
	if len(found.Files) != 2 || found.Added != 5 || found.Removed != 0 {
		t.Fatalf("expected 2 files +5 -0 from tool fallback, got %+v", found)
	}
	if found.Files[0].Path != "internal/ui/chat.go" || found.Files[1].Path != "internal/ui/new.go" {
		t.Fatalf("expected worktree-relative normalized paths, got %+v", found.Files)
	}
}
