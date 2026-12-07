package ui

import (
	"errors"
	"image/color"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
)

func TestSwitchingDiffFilesClearsPreviewAndRejectsStaleResults(t *testing.T) {
	s := &desktop{}
	pv := s.panel("thread")
	oldDiff := &editor.DiffState{New: editor.NewBuffer("first preview")}
	pv.finishDiff(pv.selectDiff("first.go"), oldDiff, false, nil)

	oldRequest := pv.selectDiff("first.go")
	if pv.diff != oldDiff {
		t.Fatal("refreshing the selected file should keep its preview visible")
	}
	cancelled := false
	pv.cancelDiff = func() { cancelled = true }

	s.openDiff("thread", "second.go")
	if !cancelled || pv.diffPath != "second.go" || pv.diff != nil || pv.binaryDiff {
		t.Fatal("switching files should cancel the previous load and clear its preview immediately")
	}
	pv.finishDiff(pv.diffRequest, nil, true, nil)

	s.openDiff("thread", "first.go")
	if pv.binaryDiff {
		t.Fatal("the previous file's binary state should not carry over")
	}
	pv.finishDiff(oldRequest, oldDiff, false, nil)
	if pv.diff != nil {
		t.Fatal("an earlier request for the same path must not replace the current preview")
	}

	newDiff := &editor.DiffState{New: editor.NewBuffer("updated preview")}
	currentRequest := pv.diffRequest
	pv.finishDiff(currentRequest, newDiff, false, nil)
	if pv.diff != newDiff {
		t.Fatal("the latest result should populate the selected file's preview")
	}
	currentRequest = pv.selectDiff("first.go")
	loadErr := errors.New("load failed")
	pv.finishDiff(currentRequest, nil, false, loadErr)
	if pv.diff != nil || pv.diffErr != loadErr {
		t.Fatal("a failed refresh should expose the error state")
	}
	pv.selectDiff("")
	pv.finishDiff(currentRequest, newDiff, false, nil)
	if pv.diffPath != "" || pv.diff != nil || pv.diffErr != nil {
		t.Fatal("a completed request must not reopen a closed preview")
	}
}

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
	for elapsed := time.Duration(0); tester.FrameRequested() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tester.Advance(16 * time.Millisecond)
	}
	if tester.FrameRequested() {
		t.Fatal("turn changes card did not settle to 0 FPS at idle")
	}

	clickButton := func(label string) {
		t.Helper()
		btn, ok := tester.AccessByRole(ui.RoleButton, label)
		if !ok {
			t.Fatalf("expected button with label %q, texts=%v", label, tester.Texts())
		}
		tester.ClickAt(btn.Bounds.Center())
		for elapsed := time.Duration(0); tester.FrameRequested() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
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

	// Click "展开全部" to expand the entire folder tree.
	clickButton("展开全部")
	if !tester.HasText("chat.go") || !tester.HasText("handoff.go") {
		t.Fatalf("expected nested files 'chat.go' and 'handoff.go' after expanding all, texts=%v", tester.Texts())
	}
	if tester.FrameRequested() {
		t.Fatal("expanded turn changes card did not settle to 0 FPS")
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
	s.setShowWorkspace(false)
	s.setPage(0)
	tester.Frame()
	clickButton("打开差异")
	if !s.prefs.ShowWorkspace || s.page != 1 {
		t.Fatalf("expected Workspace Changes tab open after clicking '打开差异', got ShowWorkspace=%v page=%d", s.prefs.ShowWorkspace, s.page)
	}
	if pv := s.panel(threadID); pv.diffPath != "" {
		t.Fatalf("expected multi-file '打开差异' to open Changes overview list, got diffPath=%q", pv.diffPath)
	}
}

func TestTurnChangesFileRowColors(t *testing.T) {
	for _, mode := range []string{"light", "dark"} {
		t.Run(mode, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance = mode
			thread, _ := s.current()
			view := s.session(thread.ID)
			changes := domain.TurnChanges{Added: 40, Removed: 13, Files: []domain.ChangedFile{
				{Path: "internal/ui/chat.go", Status: "M", Added: 32, Removed: 10},
				{Path: "internal/ui/theme.go", Status: "M", Added: 8, Removed: 3},
			}}
			row := timelineRow{key: "changes", turnChanges: &changes}
			dark := mode == "dark"
			p := resolvePalette("spring-missive", dark, ui.Preferences{})
			p.Transition = uiButtonTransition
			p.Wallpaper = presetWallpaperBitmap("alpine-dusk", true)
			tt := ui.NewTester(func() {
				c := ui.Current()
				c.SetTheme(themeConfigFor("spring-missive").Theme(dark))
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(12)).Draw(func(pt *ui.Painter, r ui.Rect) {
					drawThemeBackdropRounded(pt, r, p, 0)
				}).Children(func() { s.turnChangesCard(p, thread, view, row) })
			}, 760, 164)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			bounds := func(name string) ui.Rect {
				t.Helper()
				btn, ok := tt.AccessByRole(ui.RoleButton, name)
				if !ok {
					t.Fatalf("missing row %q", name)
				}
				return btn.Bounds
			}
			checkFill := func(state string, x, y float32, backdrop color.RGBA, fill style.Color) {
				t.Helper()
				tt.Advance(250 * time.Millisecond)
				want := fill.Over(style.RGB(backdrop.R, backdrop.G, backdrop.B))
				got := tt.Image().RGBAAt(int(x), int(y))
				for _, pair := range [][2]uint8{{got.R, want.R}, {got.G, want.G}, {got.B, want.B}} {
					if max(pair[0], pair[1])-min(pair[0], pair[1]) > 2 {
						t.Fatalf("%s fill = %v, want %v over %v", state, got, fill, backdrop)
					}
				}
			}
			folder := bounds("internal/ui")
			folderCenter := folder.Center()
			idle := tt.Image().RGBAAt(int(folderCenter.X), int(folderCenter.Y))
			tt.MoveTo(folderCenter)
			checkFill("folder hover", folderCenter.X, folderCenter.Y, idle, settingsGlassHoverBg(p))
			tt.Press(folderCenter, 0)
			checkFill("folder press", folderCenter.X, folderCenter.Y, idle, settingsGlassActivePillBg(p))
			tt.Release(folderCenter)
			tt.MoveTo(ui.Point{})
			checkFill("expanded folder after pointer leaves", folderCenter.X, folderCenter.Y, idle, style.Transparent)

			file := bounds("internal/ui/chat.go")
			fx, fy := file.X+file.W/2, file.Y+file.H/2
			fileIdle := tt.Image().RGBAAt(int(fx), int(fy))
			tt.MoveTo(ui.Point{X: fx, Y: fy})
			checkFill("file hover", fx, fy, fileIdle, settingsGlassHoverBg(p))
			hoverBorder := tt.Image().RGBAAt(int(fx), int(file.Y))
			tt.MoveTo(folderCenter)
			tt.Advance(250 * time.Millisecond)
			saveShotIfRequested(t, "turn-changes-folder-"+mode, tt.Image())

			tt.MoveTo(ui.Point{})
			for i := 0; i < 6 && !tt.Focused("chat.go"); i++ {
				tt.Key(0, ui.KeyTab)
			}
			if !tt.Focused("chat.go") {
				t.Fatal("could not reach changed file by keyboard")
			}
			checkFill("keyboard-focused file", fx, fy, fileIdle, settingsGlassHoverBg(p))
			if got := tt.Image().RGBAAt(int(fx), int(file.Y)); got == hoverBorder {
				t.Fatal("keyboard focus needs a distinct outline on the file row")
			}
		})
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

func TestTurnChangesFallbackIgnoresFailedExternalAndAuthoritativeEmpty(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	threadID := s.selected
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			s.snapshot.Threads[i].Worktree = filepath.FromSlash("/repo/project")
		}
	}

	// Case 1: failed edit + external artifact path outside worktree must produce NO TurnChanges card.
	run1 := "run-failed-ext-1"
	// Case 2: authoritative empty `{"files":[]}` changes entry (e.g. reverted edit in Git repo) suppresses tool fallback.
	run2 := "run-reverted-2"
	s.snapshot.Runs = []domain.Run{
		{ID: run1, ThreadID: threadID, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-60 * time.Second), FinishedAt: now.Add(-40 * time.Second)},
		{ID: run2, ThreadID: threadID, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-30 * time.Second), FinishedAt: now.Add(-5 * time.Second)},
	}
	history := []domain.Entry{
		{Seq: 1, ID: "f1", RunID: run1, Kind: "input", Title: "User", Text: "分析方案"},
		{Seq: 2, ID: "f2", RunID: run1, Kind: "tool", Title: "edit_file", Status: "failed",
			Text: `{"Path":"/repo/project/internal/ui/chat.go","Target":"missing","Replacement":"x"}`},
		{Seq: 3, ID: "f3", RunID: run1, Kind: "tool", Title: "write_file", Status: "completed",
			Text: `{"Path":"/other/appdata/brain/plan.md","Content":"# plan\n"}`},
		{Seq: 4, ID: "f4", RunID: run1, Kind: "assistant", Title: "AGY", Text: "已完成分析。", Status: "completed"},

		{Seq: 5, ID: "r1", RunID: run2, Kind: "input", Title: "User", Text: "临时修改并撤销"},
		{Seq: 6, ID: "r2", RunID: run2, Kind: "tool", Title: "Edit", Status: "completed",
			Text: `{"file_path":"/repo/project/internal/ui/chat.go","old_string":"a\n","new_string":"b\n"}`},
		{Seq: 7, ID: "r3", RunID: run2, Kind: "assistant", Title: "Claude Code", Text: "已撤销更改。", Status: "completed"},
		{Seq: 8, ID: "r4", RunID: run2, Kind: "changes", Title: "Changed files", Text: `{"files":[]}`, Status: "completed"},
	}

	rows := s.buildTimelineRows(threadID, history)
	for _, r := range rows {
		if r.kind == timelineRowChanges {
			t.Fatalf("expected NO TurnChanges row for failed/external/reverted turns, got run=%s tc=%+v", r.runID, r.turnChanges)
		}
	}
}

func TestTurnChangesLiveCompletionSmoothReveal(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	threadID := s.selected
	runID := "run-live-changes-1"
	s.snapshot.Runs = []domain.Run{
		{
			ID:        runID,
			ThreadID:  threadID,
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-12 * time.Second),
			StartedAt: now.Add(-11 * time.Second),
		},
	}
	v := s.session(threadID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "lc-in", RunID: runID, Kind: "input", Title: "User", Text: "完成改动并运行测试"},
		{Seq: 2, ID: "lc-asst", RunID: runID, Kind: "assistant", Title: "AGY", Text: "已完成全部改动并通过全量测试。", Status: "inProgress"},
	}

	tester := ui.NewTester(s.view, 1280, 820)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tester.Frame()
	if !v.seenLiveRuns[runID] {
		t.Fatal("expected active run to be recorded in v.seenLiveRuns")
	}

	// Complete the run and emit TurnChanges (simulating task completion).
	tc := domain.TurnChanges{
		Added:   846,
		Removed: 48,
		Files: []domain.ChangedFile{
			{Path: "cmd/kephal/main.go", Status: "M", Added: 2, Removed: 0},
			{Path: "internal/ui/chat.go", Status: "M", Added: 420, Removed: 24},
			{Path: "internal/ui/turn_changes.go", Status: "M", Added: 424, Removed: 24},
		},
	}
	snap := s.snapshot
	snap.Runs = slices.Clone(snap.Runs)
	snap.Runs[0].State = domain.Completed
	snap.Runs[0].FinishedAt = now
	snap.Timeline = []domain.Entry{
		{Seq: 1, ID: "lc-in", RunID: runID, Kind: "input", Title: "User", Text: "完成改动并运行测试"},
		{Seq: 2, ID: "lc-asst", RunID: runID, Kind: "assistant", Title: "AGY", Text: "已完成全部改动并通过全量测试。", Status: "completed"},
		{Seq: 3, ID: "lc-usg", RunID: runID, Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{
			OutputTokens: 1200, TotalTokens: 18000, TokensPerSec: 95.5, DurationMs: 12500,
		})},
		{Seq: 4, ID: "lc-chg", RunID: runID, Kind: "changes", Title: "Changed files", Text: domain.FormatTurnChanges(tc), Status: "completed"},
	}
	s.useSnapshot(threadID, snap)

	// Frame right after completion: changes card waits for reveal + breathing beat instead of slamming in immediately.
	tester.Frame()
	revKey := "turn-changes/" + runID
	rev := v.turnChangesReveal[revKey]
	if rev == nil || rev.phase != changesWaitingReveal {
		t.Fatalf("expected turnChangesReveal to enter changesWaitingReveal on completion, got %+v", rev)
	}
	if tester.HasText("3 个已更改的文件") {
		t.Fatal("turn changes card should not pop onto screen prematurely during waiting/breath phase")
	}

	// Advance frame by frame and confirm smooth intermediate unfold frames (0 < progress < 1, naturalH > 0)
	// before settling cleanly to changesDone at 0 FPS.
	sawMidReveal := false
	lastProgress := float32(-1)
	for elapsed := time.Duration(0); elapsed < 3*time.Second; elapsed += 16 * time.Millisecond {
		tester.Advance(16 * time.Millisecond)
		st := v.turnChangesReveal[revKey]
		if st != nil && st.phase == changesRevealing && st.naturalH > 0 && st.progress > 0.05 && st.progress < 0.95 {
			if st.progress < lastProgress {
				t.Fatalf("turn changes reveal progress moved backwards: %v -> %v", lastProgress, st.progress)
			}
			lastProgress = st.progress
			sawMidReveal = true
		}
		if st != nil && st.phase == changesDone && !tester.FrameRequested() {
			break
		}
	}
	if !sawMidReveal {
		t.Fatalf("expected smooth intermediate reveal frames (0 < progress < 1), final state=%+v", v.turnChangesReveal[revKey])
	}
	if st := v.turnChangesReveal[revKey]; st == nil || st.phase != changesDone || st.naturalH <= 0 {
		t.Fatalf("expected turn changes reveal to finish at changesDone with measured height, got %+v", st)
	}
	if !tester.HasText("3 个已更改的文件") {
		t.Fatalf("expected turn changes card visible after reveal, texts=%v", tester.Texts())
	}
	if tester.FrameRequested() {
		t.Fatal("completed turn changes reveal must settle to 0 FPS")
	}
}
