package ui

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"vortex/internal/domain"
)

func TestStreamingTimelineReusesRowsUntilStructureChanges(t *testing.T) {
	s := demoDesktop()
	s.win = new(mygo.Window) // Exercise the native view's revision-based caching.
	threadID := s.selected
	view := s.session(threadID)
	view.history = nil
	now := time.Now()
	run := domain.Run{ID: "stream-cache", ThreadID: threadID, Kind: "agent", State: domain.Running, StartedAt: now}
	snap := s.snapshot
	snap.Runs = append([]domain.Run{run}, snap.Runs...)
	for i := range 8 {
		snap.Runs = append(snap.Runs, domain.Run{ID: fmt.Sprintf("cache-history-%d", i), ThreadID: threadID, State: domain.Completed})
	}
	entry := domain.Entry{Seq: 2, ID: "stream-cache/asst", RunID: run.ID, Kind: "assistant", Status: "running", Text: "Initial text."}
	snap.Timeline = []domain.Entry{{Seq: 1, ID: "stream-cache/input", RunID: run.ID, Kind: "input", Text: "Prompt"}, entry}
	s.useSnapshot(threadID, snap)
	first := s.cachedTimelineRows(threadID, view)
	rows := s.buildTimelineListRows(view, first)
	i := slices.IndexFunc(rows, func(row timelineListRow) bool {
		return row.model != nil && row.model.entry.ID == entry.ID
	})
	if i < 0 || !rows[i].model.isStreaming {
		t.Fatal("expected a streaming assistant row")
	}
	if active, ok := s.active(threadID); !ok || active.ID != run.ID || s.threadState(threadID) != domain.Running {
		t.Fatal("missing active run in the index")
	}

	entry.Text += " More text."
	snap.Timeline = slices.Clone(snap.Timeline)
	snap.Timeline[1] = entry
	s.useSnapshot(threadID, snap)
	second := s.cachedTimelineRows(threadID, view)
	list := s.buildTimelineListRows(view, second)
	if &first[0] != &second[0] || &rows[0] != &list[0] || list[i].model.entry.Text != entry.Text {
		t.Fatal("appending an assistant delta must reuse the cached rows and display the new text")
	}

	snap.Runs = slices.Clone(snap.Runs)
	snap.Runs[0].State = domain.Completed
	snap.Runs[0].FinishedAt = now.Add(time.Second)
	snap.Timeline = slices.Clone(snap.Timeline)
	snap.Timeline[1].Status = "completed"
	s.useSnapshot(threadID, snap)
	final := s.cachedTimelineRows(threadID, view)
	if &second[0] == &final[0] || s.threadState(threadID) != domain.Completed {
		t.Fatal("finishing the run must rebuild the timeline and invalidate the active-run index")
	}
	for _, row := range final {
		if row.isStreaming {
			t.Fatal("a completed run should have no streaming rows")
		}
	}
}

func TestStreamingTimelineCacheSurvivesSwitchBetweenRunningSessions(t *testing.T) {
	s := demoDesktop()
	s.win = new(mygo.Window)
	a, b := domain.Thread{ID: "active-a"}, domain.Thread{ID: "active-b"}
	runA := domain.Run{ID: "run-a", ThreadID: a.ID, State: domain.Running}
	runB := domain.Run{ID: "run-b", ThreadID: b.ID, State: domain.Running}
	olderA := domain.Run{ID: "older-a", ThreadID: a.ID, State: domain.Completed}
	snap := domain.Snapshot{Threads: []domain.Thread{a, b}, Runs: []domain.Run{runA, runB, olderA}}
	entryA := domain.Entry{Seq: 3, ID: "answer-a", RunID: runA.ID, Kind: "assistant", Status: "inProgress", Text: "Answer A"}
	entryB := domain.Entry{Seq: 4, ID: "answer-b", RunID: runB.ID, Kind: "assistant", Status: "inProgress", Text: "Answer B"}
	s.selected = a.ID
	snap.Timeline = []domain.Entry{entryA}
	s.useSnapshot(a.ID, snap)
	viewA, viewB := s.session(a.ID), s.session(b.ID)
	firstA := s.cachedTimelineRows(a.ID, viewA)
	firstList := s.buildTimelineListRows(viewA, firstA)

	s.selected = b.ID
	// The database supplies only the active and most recent run for the background session.
	snap.Runs = []domain.Run{runA, runB}
	snap.Timeline = []domain.Entry{entryB}
	snap.ExtraTimelines = make(map[string]domain.ThreadTimeline)
	for range 3 {
		entryA.Text += " more"
		snap.ExtraTimelines[a.ID] = domain.ThreadTimeline{Entries: []domain.Entry{entryA}}
		s.useSnapshot(b.ID, snap)
		s.cachedTimelineRows(b.ID, viewB)
	}

	s.selected = a.ID
	back := s.cachedTimelineRows(a.ID, viewA)
	backList := s.buildTimelineListRows(viewA, back)
	if &firstA[0] != &back[0] || &firstList[0] != &backList[0] {
		t.Fatal("switching back after text-only deltas must reuse the session's timeline and list models")
	}
	if !slices.ContainsFunc(back, func(row timelineRow) bool { return row.entry.ID == entryA.ID && row.entry.Text == entryA.Text }) {
		t.Fatal("the first frame after switching back must use the latest background text")
	}
}

func TestStreamingReasoningReusesTimelineWithMergedNotes(t *testing.T) {
	s := demoDesktop()
	s.win = new(mygo.Window)
	threadID := s.selected
	view := s.session(threadID)
	view.history = nil
	now := time.Now()
	run := domain.Run{ID: "reason-cache", ThreadID: threadID, State: domain.Running, StartedAt: now}
	snap := s.snapshot
	snap.Runs = []domain.Run{run}
	note := domain.Entry{Seq: 2, ID: "note-2", RunID: run.ID, Kind: "reasoning", Status: "running", Text: "Check the list."}
	snap.Timeline = []domain.Entry{
		{Seq: 1, ID: "note-1", RunID: run.ID, Kind: "reasoning", Status: "completed", Text: "Read the log."},
		note,
	}
	s.useSnapshot(threadID, snap)
	model := s.cachedTimelineRows(threadID, view)
	list := s.buildTimelineListRows(view, model)
	note.Text += " Compare the result."
	snap.Timeline = slices.Clone(snap.Timeline)
	snap.Timeline[1] = note
	s.useSnapshot(threadID, snap)
	updated := s.cachedTimelineRows(threadID, view)
	updatedList := s.buildTimelineListRows(view, updated)
	if &updated[0] != &model[0] || &updatedList[0] != &list[0] {
		t.Fatal("a reasoning text delta should reuse the model and grouped list rows")
	}
	for _, row := range updatedList {
		for _, item := range row.items {
			if item.entry.ID == "note-1" && reasoningRowTail(item).Text == note.Text {
				return
			}
		}
	}
	t.Fatal("the updated note was missing from the visible group")
}

func TestUnmeasuredTimelineAnimationsStopRequestingFrames(t *testing.T) {
	thread := domain.Thread{ID: "thread"}
	run := domain.Run{ID: "run", ThreadID: thread.ID, State: domain.Completed}
	s := &desktop{snapshot: domain.Snapshot{Runs: []domain.Run{run}}}
	v := &sessionView{seenLiveRuns: map[string]bool{run.ID: true}}
	rows := []timelineRow{
		{kind: timelineRowWorkHeader, key: "work", runID: run.ID, folded: []timelineRow{{kind: timelineRowToolStep}}},
		{kind: timelineRowChanges, key: "changes", runID: run.ID},
	}
	tester := ui.NewTester(func(c *ui.Context) {
		s.syncTurnSettleStates(c, thread, v, rows, false)
		s.syncTurnChangesReveal(c, v, rows, false)
		ui.Box(c).Fill()
	}, 100, 100)
	for range 40 {
		tester.Advance(20 * time.Millisecond)
	}
	if v.turnSettle[run.ID].phase != settleDone || v.turnChangesReveal["changes"].phase != changesDone || tester.FramePending() {
		t.Fatal("offscreen folding and change-card animations must settle without measuring a row")
	}
}

func TestLongLiveTraceBuildsOnlyViewportRows(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals = nil
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	v := s.session(s.selected)
	now := time.Now()
	run := domain.Run{ID: "long-trace", ThreadID: s.selected, State: domain.Running, StartedAt: now}
	s.snapshot.Runs = []domain.Run{run}
	v.history = []domain.Entry{{ID: "long-input", RunID: run.ID, Kind: "input", Text: "Inspect a long turn."}}
	const steps = 112
	for i := range steps {
		v.history = append(v.history,
			domain.Entry{
				ID: fmt.Sprintf("long-thought-%d", i), RunID: run.ID, Kind: "reasoning",
				Text:   fmt.Sprintf("Trace note %03d.\n\nCompare the tool result and report the outcome.", i),
				Status: "completed", StartedAt: now, EndedAt: now.Add(time.Second),
			},
			domain.Entry{
				ID: fmt.Sprintf("long-tool-%d", i), RunID: run.ID, Kind: "tool", Title: "Shell · dir",
				Status: "completed", StartedAt: now, EndedAt: now.Add(time.Second),
			},
		)
	}

	tt := ui.NewTester(s.view, 1440, 900)
	tt.Frame()
	assertViewport := func(want, absent string) {
		t.Helper()
		if !tt.HasText(want) || tt.HasText(absent) {
			t.Fatalf("expected %q in the viewport and %q out of the built rows", want, absent)
		}
		built := 0
		for _, label := range tt.Texts() {
			if strings.HasPrefix(label, "Trace note ") {
				built++
			}
		}
		if built >= steps/3 {
			t.Fatalf("too many reasoning blocks built for one viewport: %d/%d", built, steps)
		}
	}
	v.list.ScrollTo(0, ui.Start)
	tt.Frame()
	assertViewport("Trace note 000.", "Trace note 111.")
	v.list.ScrollToEnd()
	tt.Frame()
	assertViewport("Trace note 111.", "Trace note 000.")

	// Finishing the turn should still use the virtual list.
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = now.Add(time.Second)
	v.history = append(v.history, domain.Entry{
		ID: "long-answer", RunID: run.ID, Kind: "assistant", Status: "completed", Text: "Long turn finished.",
	})
	tt.Frame()
	for range 110 {
		tt.Advance(16 * time.Millisecond)
	}
	if answer, pending, atEnd := tt.HasText("Long turn finished."), tt.FramePending(), v.list.AtEnd(); !answer || pending || !atEnd {
		t.Fatalf("completed turn did not settle at the bottom: answer=%v pending=%v atEnd=%v settle=%+v", answer, pending, atEnd, v.turnSettle[run.ID])
	}

	model := s.cachedTimelineRows(s.selected, v)
	header := slices.IndexFunc(model, func(row timelineRow) bool {
		return row.runID == run.ID && row.kind == timelineRowWorkHeader && len(row.folded) > 0
	})
	if header < 0 {
		t.Fatal("completed turn lost its trace summary")
	}
	for i := range steps {
		v.expanded[fmt.Sprintf("long-thought-%d/reasoning", i)] = true
	}
	v.list.ScrollTo(header, ui.Start)
	tt.Frame()
	v.toggleTimelineDetails(model[header].key)
	tt.Frame()
	tt.Advance(64 * time.Millisecond)
	assertViewport("Trace note 000.", "Trace note 111.")
	for range 25 {
		tt.Advance(16 * time.Millisecond)
	}
	v.list.ScrollToEnd()
	tt.Frame()
	assertViewport("Trace note 111.", "Trace note 000.")
}

func TestTimelineLaneClipsAnimatedRowPaint(t *testing.T) {
	const width, height = 1280, 100
	moving := false
	tt := ui.NewTester(func(c *ui.Context) {
		ui.Box(c).Fill().Background(ui.RGB(240, 244, 247)).Children(func() {
			chatLane(c, func() {
				row := ui.Box(c.Key("moving-trace-row")).Size(360, 32).Background(ui.RGB(24, 103, 153))
				shift := row.AnimateWith("shift", 180*boolToF32(moving), 240*time.Millisecond, ui.EaseOut)
				row.Translate(-shift, 0)
			})
		})
	}, width, height)
	tt.Frame()
	background := tt.Image().RGBAAt(80, 16)
	ink := tt.Image().RGBAAt(300, 16)
	if background == ink {
		t.Fatal("the trace row and its gutter should have different colors")
	}
	moving = true
	tt.Frame()
	for range 16 {
		tt.Advance(16 * time.Millisecond)
		img := tt.Image()
		if got := img.RGBAAt(180, 16); got != background {
			t.Fatalf("animated trace painted in the left gutter: got %v, want %v", got, background)
		}
		if got := img.RGBAAt(300, 16); got != ink {
			t.Fatalf("animated trace should stay visible inside the lane: got %v, want %v", got, ink)
		}
	}
}

func TestSafeMarkdownStreamEndTableLinksAndHeader(t *testing.T) {
	full := strings.Join([]string{
		"| 文件 | 状态 | 新增 | 删除 | 净增 | 分类 |",
		"| --- | --- | ---: | ---: | ---: | --- |",
		"| [transcript.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/transcript.go) | 新增（未追踪） | +364 | -0 | +364 | 业务 |",
		"| [breathing_trace.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/breathing_trace.go) | 修改 | +60 | -5 | +55 | 业务 |",
	}, "\n")

	prev := 0
	for i := 1; i <= len(full); i++ {
		if i < len(full) && !utf8.RuneStart(full[i]) {
			continue
		}
		prefix := full[:i]
		end := safeMarkdownStreamEnd(prefix, true)
		if end < prev {
			t.Fatalf("safeEnd shrank at i=%d: %d < %d (prefix=%q)", i, end, prev, prefix)
		}
		prev = end
		shown := prefix[:end]
		// No frame may ever expose an unclosed table link or raw pipe header without delimiter.
		if strings.Contains(shown, "](file:///") {
			// Every exposed link must be closed with `)`.
			for rest := shown; ; {
				k := strings.Index(rest, "](")
				if k < 0 {
					break
				}
				if !strings.Contains(rest[k+2:], ")") {
					t.Fatalf("i=%d exposed unclosed link in %q", i, shown)
				}
				rest = rest[k+2:]
			}
		}
		if shown != "" && !strings.Contains(shown, "| --- |") {
			t.Fatalf("i=%d exposed table header before delimiter: %q", i, shown)
		}
	}
	// Complete final row (even without trailing newline, matching chat.go's TrimRight) is released.
	if got := safeMarkdownStreamEnd(full, true); got != len(full) {
		t.Fatalf("complete table with closed final row: got %d, want %d", got, len(full))
	}
}

func TestSafeMarkdownStreamEndInlineConstructs(t *testing.T) {
	cases := []struct {
		name     string
		prefix   string
		wantSafe string
	}{
		{"mid-link-url", "修改了 [breathing_trace.go](file:///C:/Users/19000/breathing_trace", "修改了 "},
		{"closed-bracket-before-paren", "修改了 [breathing_trace.go]", "修改了 "},
		{"unclosed-link-label", "修改了 [breathing_trace", "修改了 "},
		{"array-index-not-held", "items[0", "items[0"},
		{"image-mid-url", "见图 ![shot](C:/tmp/a", "见图 "},
		{"cjk-open-bold-1", "本次优化了*", "本次优化了"},
		{"cjk-open-bold-2", "本次优化了**", "本次优化了"},
		{"cjk-half-close-bold", "本次优化了**工具调用*", "本次优化了**工具调用"},
		{"cjk-complete-bold", "本次优化了**工具调用**", "本次优化了**工具调用**"},
		{"cjk-half-close-strike", "移除~~旧样式~", "移除~~旧样式"},
		{"snake-case-not-held", "snake_case_name", "snake_case_name"},
		{"math-mul-not-held", "2*3", "2*3"},
		{"open-code-fence-lang", "代码：\n```go", "代码：\n"},
		{"partial-closing-fence", "```go\nfmt.Println(1)\n``", "```go\nfmt.Println(1)\n"},
		{"code-inside-fence-not-held", "```go\n// [not_a_link](http://x\n", "```go\n// [not_a_link](http://x\n"},
		{"heading-markers-only", "### ", ""},
		{"setext-underline-risk", "第一段\n-", "第一段\n"},
		{"task-checkbox-partial", "- [x", ""},
		{"alert-partial", "> [!WA", ""},
		{"inline-html-partial", "第一行<br", "第一行"},
		{"inline-html-complete", "第一行<br>", "第一行<br>"},
		{"link-with-parens-complete", "见 [Go](https://en.wikipedia.org/wiki/Go_(lang)) 文档", "见 [Go](https://en.wikipedia.org/wiki/Go_(lang)) 文档"},
		{"link-with-parens-incomplete", "见 [Go](https://en.wikipedia.org/wiki/Go_(lang)", "见 "},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			end := safeMarkdownStreamEnd(tc.prefix, true)
			got := tc.prefix[:end]
			if got != tc.wantSafe {
				t.Fatalf("safeMarkdownStreamEnd(%q) = %q, want %q", tc.prefix, got, tc.wantSafe)
			}
		})
	}
}

func TestStreamPacerNeverExposesRawLinkOrBrokenTableRowAt144Hz(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)
	thID := s.selected
	runID := "stream-table-test"

	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-5 * time.Second),
		StartedAt: now.Add(-5 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "st/in", RunID: runID, Kind: "input", Title: "User", Text: "表格列出来"},
		{Seq: 2, ID: "st/asst", RunID: runID, Kind: "assistant", Title: "AGY", Status: "inProgress", Text: ""},
	}

	fullTable := strings.Join([]string{
		"| 文件 | 状态 | 新增 | 删除 | 净增 | 分类 |",
		"| --- | --- | ---: | ---: | ---: | --- |",
		"| [transcript.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/transcript.go) | 新增（未追踪） | +364 | -0 | +364 | 业务 |",
		"| [breathing_trace.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/breathing_trace.go) | 修改 | +60 | -5 | +55 | 业务 |",
		"",
		"另外修复了**[chat.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/chat.go)**的流式渲染。",
	}, "\n")

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	assertNoRawSyntax := func(step string) {
		t.Helper()
		for _, txt := range tt.Texts() {
			if strings.Contains(txt, "file:///") || strings.Contains(txt, "](") || strings.Contains(txt, "[breathing_trace") || strings.Contains(txt, "[transcript") || strings.Contains(txt, "**") {
				t.Fatalf("%s: raw Markdown syntax leaked into rendered UI: %q", step, txt)
			}
		}
	}

	// Drip the table 11 bytes at a time at 144Hz (7ms/frame) — reproduces BOTH slow network
	// mid-URL chunks and sub-16ms high-refresh monitor pacing.
	for i := 0; i < len(fullTable); i += 11 {
		end := min(i+11, len(fullTable))
		for end < len(fullTable) && !utf8.RuneStart(fullTable[end]) {
			end++
		}
		v.history[1].Text = fullTable[:end]
		s.session(s.selected).timelineCache.rows = nil
		tt.Advance(7 * time.Millisecond)
		assertNoRawSyntax("streaming")
	}

	// Finish the stream and advance through remaining pacing + 680ms bloom.
	v.history[1].Status = "completed"
	s.snapshot.Runs[0].State = domain.Completed
	s.session(s.selected).timelineCache.rows = nil
	for frame := 0; frame < 180; frame++ {
		tt.Advance(7 * time.Millisecond)
		assertNoRawSyntax("settling")
	}

	if !tt.HasText("transcript.go") || !tt.HasText("breathing_trace.go") || !tt.HasText("chat.go") {
		t.Fatalf("expected all links rendered after completion, got texts=%v", tt.Texts())
	}
}

func TestStreamPacerFlushesMalformedMarkdownWhenStreamEnds(t *testing.T) {
	var sp streamPacer
	now := time.Now()
	broken := "前缀 [unclosed](file:///never/closed"

	// While streaming, the broken link is held back cleanly.
	shown, _ := sp.step(now, broken, true, false)
	if strings.Contains(shown, "file:///") {
		t.Fatalf("while streaming, unclosed link leaked: %q", shown)
	}

	// Once streaming finishes (active=false), everything flushes so no content is lost.
	for i := 0; i < 60; i++ {
		now = now.Add(16 * time.Millisecond)
		var pacing bool
		shown, pacing = sp.step(now, broken, false, false)
		if !pacing {
			break
		}
	}
	if shown != broken {
		t.Fatalf("after stream end, got %q, want full %q", shown, broken)
	}
}

func TestStreamPacerBurstTableRevealsRowByRowWithoutRawLinks(t *testing.T) {
	fullTable := strings.Join([]string{
		"| 文件 | 状态 | 新增 | 删除 | 净增 | 分类 |",
		"| --- | --- | ---: | ---: | ---: | --- |",
		"| [transcript.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/transcript.go) | 新增 | +364 | -0 | +364 | 业务 |",
		"| [tool_activity.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/tool_activity.go) | 修改 | +317 | -7 | +310 | 业务 |",
		"| [breathing_trace.go](file:///C:/Users/19000/AppData/Roaming/akivli/worktrees/1127d440/internal/ui/breathing_trace.go) | 修改 | +60 | -5 | +55 | 业务 |",
	}, "\n")

	var sp streamPacer
	now := time.Now()
	prevLen := 0
	transitions := 0
	for frame := 0; frame < 120; frame++ {
		active := frame == 0
		shown, pacing := sp.step(now, fullTable, active, false)
		if len(shown) < prevLen {
			t.Fatalf("frame %d: displaySrc shrank from %d to %d", frame, prevLen, len(shown))
		}
		if len(shown) > prevLen {
			transitions++
			// Every single burst frame must end on a complete table line with no unclosed link.
			lines := strings.Split(strings.TrimSuffix(shown, "\n"), "\n")
			last := lines[len(lines)-1]
			if !strings.HasSuffix(strings.TrimSpace(last), "|") {
				t.Fatalf("frame %d cut mid-row: %q", frame, last)
			}
		}
		prevLen = len(shown)
		if !pacing && len(shown) == len(fullTable) {
			break
		}
		now = now.Add(16 * time.Millisecond)
	}
	if prevLen != len(fullTable) {
		t.Fatalf("pacer did not finish burst table: %d/%d", prevLen, len(fullTable))
	}
	if transitions < 3 {
		t.Fatalf("expected multi-step smooth row-by-row reveal, got only %d step(s)", transitions)
	}
}

func TestScrolledMarkdownDoesNotReplayRevealOnRemount(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	thID := s.selected
	const liveRunID = "run-scroll-no-replay"
	s.snapshot.Runs = nil
	v := s.session(thID)
	v.history = nil
	seq := int64(1)
	// Seed 22 distinct completed turns so scrolling to the top truly unmounts the bottom live row in ui.List.
	for i := range 22 {
		rid := fmt.Sprintf("run-old-%d", i)
		s.snapshot.Runs = append(s.snapshot.Runs, domain.Run{
			ID: rid, ThreadID: thID, Kind: "agent", State: domain.Completed,
			StartedAt: now.Add(-time.Duration(500-i*10) * time.Second), FinishedAt: now.Add(-time.Duration(495-i*10) * time.Second),
		})
		v.history = append(v.history,
			domain.Entry{Seq: seq, ID: fmt.Sprintf("old/in-%d", i), RunID: rid, Kind: "input", Title: "User", Text: fmt.Sprintf("历史提问第 %d 轮", i)},
			domain.Entry{Seq: seq + 1, ID: fmt.Sprintf("old/a-%d", i), RunID: rid, Kind: "assistant", Title: "Codex", Status: "completed",
				Text: fmt.Sprintf("历史回复第 %d 轮：这是一段足够长的内容用于把时间线撑开，确保滚动到顶部时底部行会被虚拟列表卸载。", i)},
		)
		seq += 2
	}
	s.snapshot.Runs = append(s.snapshot.Runs, domain.Run{
		ID: liveRunID, ThreadID: thID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-30 * time.Second),
	})
	v.history = append(v.history,
		domain.Entry{Seq: seq, ID: "live/in", RunID: liveRunID, Kind: "input", Title: "User", Text: "运行全量测试"},
		domain.Entry{Seq: seq + 1, ID: "live/tool", RunID: liveRunID, Kind: "tool", Title: "Shell · go test ./internal/ui", Status: "completed (0)",
			StartedAt: now.Add(-20 * time.Second), EndedAt: now.Add(-5 * time.Second)},
	)
	seq += 2

	tt := ui.NewTester(s.view, 1200, 720)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(100 * time.Millisecond)

	// 1. Live streaming assistant message arrives and smoothly finishes revealing.
	const initialText = "正在运行 `internal/ui` 全量回归测试以确认全部动画与布局测试通过，等待结果返回。"
	v.history = append(v.history, domain.Entry{
		Seq: seq, ID: "live/asst", RunID: liveRunID, Kind: "assistant", Title: "AGY", Status: "inProgress",
		Text: initialText,
	})
	s.session(s.selected).timelineCache.rows = nil
	tt.Frame()
	// Advance until initial reveal + 680ms ink fade settle completely.
	for range 90 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("等待结果返回。") {
		t.Fatalf("expected initial live assistant message fully revealed, texts=%v", tt.Texts())
	}
	st := s.markdownStreamState(thID, "live/asst/md")
	if !st.seenBefore || st.pacer.shown != len(initialText) {
		t.Fatalf("expected persistent stream state recorded full text (seen=%v shown=%d/%d)", st.seenBefore, st.pacer.shown, len(initialText))
	}

	// 2. Scroll far up so ui.List unmounts the bottom live assistant row!
	for range 12 {
		tt.Scroll(640, 360, 0, -900)
	}
	tt.Frame()
	if tt.HasText("等待结果返回。") {
		t.Fatal("expected scrolling to top to unmount the bottom live assistant row from ui.List viewport")
	}

	// 3. Scroll all the way back down to remount the live assistant row while the run is STILL Running.
	for range 14 {
		tt.Scroll(640, 360, 0, 900)
	}
	tt.Frame()

	// On the VERY FIRST remount frame, ALL already-shown text must appear immediately with ZERO replay/fade!
	if !tt.HasText("正在运行") || !tt.HasText("等待结果返回。") {
		t.Fatalf("remounted already-shown assistant text must render immediately without re-typing from char 0, texts=%v", tt.Texts())
	}
	if !st.fadeUntil.IsZero() {
		t.Fatalf("remounted already-shown text must NOT restart ink-fade animation (fadeUntil=%v)", st.fadeUntil)
	}
	if st.pacer.pacingPrev {
		t.Fatal("remounted already-shown text must NOT restart streamPacer pacing")
	}

	// 4. Subsequent genuinely NEW tokens arriving on the same live message must STILL animate smoothly!
	const appended = " 测试已全部通过！"
	v.history[len(v.history)-1].Text = initialText + appended
	s.session(s.selected).timelineCache.rows = nil
	tt.Frame()
	tt.Advance(16 * time.Millisecond)
	if st.fadeUntil.IsZero() {
		t.Fatal("expected genuinely new tokens arriving after remount to still animate smoothly")
	}
	for range 70 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("测试已全部通过！") {
		t.Fatalf("expected newly appended tokens to finish revealing cleanly, texts=%v", tt.Texts())
	}
}
