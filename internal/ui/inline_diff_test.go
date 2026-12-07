package ui

import (
	"fmt"
	"image/color"
	"slices"
	"strings"
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

func TestAGYWritePreviewShowsFullCountAndOnlyKnownFilenames(t *testing.T) {
	s := demoDesktop()
	entry := domain.Entry{ID: "agy-preview", Kind: "tool", Title: "write_file", Status: "completed",
		Text: `{"Content":"first\nsecond\n","Path":"C:/repo/theme.go","_kephal_write_lines":1969}`}
	pt := s.classifyToolEntry(entry)
	diff := getCachedInlineDiff([]domain.Entry{entry}, pt.FileKey)
	if pt.Object != "theme.go" || pt.Added != 1969 || len(diff) != 1 || diff[0].FileName != "theme.go" || diff[0].Added != 1969 || len(diff[0].Lines) != 2 {
		t.Fatalf("write summary %q +%d, diff %+v", pt.Object, pt.Added, diff)
	}
	summary := ui.NewSignalFunc(pt, nil)
	tt := ui.NewTester(func() {
		c := ui.Current()
		p := resolvePalette("system", false, c.Preferences())
		ui.Dynamic(func() { s.renderCodexStepSummary(p, "write", summary.Get(), 1, false, 0, true) })
	}, 420, 50)
	tt.Frame()
	if !tt.HasText("已编辑 theme.go") || !tt.HasText("+1969") {
		t.Fatalf("write row: %v", tt.Texts())
	}
	entry.Text = `{"Content":"first\nsecond` + domain.TruncatedOutputSuffix
	pt = s.classifyToolEntry(entry)
	summary.Set(pt)
	tt.Frame()
	if !tt.HasText("已编辑（文件名未记录）") || tt.HasText("已编辑 文件") || singleEditRowFileKey(pt) != "" || pt.Added != 0 {
		t.Fatalf("unidentified write has a filename or partial line count: %v", tt.Texts())
	}
	if path := retainedEditPath(`{"nested":{"Path":"another.go"},"Path":"unfinished` + domain.TruncatedOutputSuffix); path != "" {
		t.Fatalf("incomplete filename reported as %q", path)
	}
}

func TestMultiFileEditUsesIndependentFileRows(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	s.prefs.ReduceMotion = true
	s.snapshot.Approvals = nil
	thread := s.snapshot.Threads[0]
	s.selected = thread.ID
	now := time.Now().UTC()
	const runID = "run-multi-file-edit"
	s.snapshot.Runs = []domain.Run{{
		ID: runID, ThreadID: thread.ID, Kind: "agent", State: domain.Completed,
		CreatedAt: now.Add(-30 * time.Second), StartedAt: now.Add(-30 * time.Second), FinishedAt: now.Add(-8 * time.Second),
	}}
	patch := strings.Join([]string{
		"C:/repo/server/conf.go\ndiff --git a/server/conf.go b/server/conf.go\n--- a/server/conf.go\n+++ b/server/conf.go\n@@ -1 +1,2 @@\n-old_server\n+server_only_new\n+second_line",
		"C:/repo/client/conf.go\n@@ -1,2 +1 @@\n-old_client_1\n-old_client_2\n+client_only_new",
		"main.go\n@@ -0,0 +1,3 @@\n+first\n+second\n+third",
		"docs/notes.md",
	}, "\n\n")
	v := s.session(thread.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "multi-in", RunID: runID, Kind: "input", Title: "User", Text: "Edit the configuration"},
		{Seq: 2, ID: "multi-edit", RunID: runID, Kind: "tool", Title: "File changes", Status: "completed", Text: patch},
		{Seq: 3, ID: "multi-reply", RunID: runID, Kind: "assistant", Status: "completed", Text: "Done."},
	}
	v.setExpanded("work-hdr/"+runID, true)
	v.setExpanded(settledSegmentKey(runID, 0), true)
	tt := ui.NewTester(s.view, 1360, 950)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Advance(200 * time.Millisecond)

	fileRows := 0
	for _, row := range s.timelineListRows(thread.ID, v) {
		if row.editFile != nil && row.model.tools[0].ID == "multi-edit" {
			fileRows++
		}
	}
	if fileRows != 4 {
		t.Fatalf("expected four individual virtual rows, got %d", fileRows)
	}
	if !tt.HasText("调用了 1 个工具") || tt.HasText("已编辑 4 个文件") {
		t.Fatalf("expected the original tool count with separate edited files, texts=%v", tt.Texts())
	}
	labels := []string{"已编辑 C:/repo/server/conf.go", "已编辑 C:/repo/client/conf.go", "已编辑 main.go", "已编辑 notes.md"}
	var previousY float32
	for i, label := range labels {
		r, found := tt.Find(label)
		if !found || (i > 0 && r.Y <= previousY) {
			t.Fatalf("expected %q on its own row, texts=%v", label, tt.Texts())
		}
		previousY = r.Y
	}
	for label, count := range map[string]string{labels[0]: "+2", labels[1]: "-2", labels[2]: "+3"} {
		file, _ := tt.Find(label)
		stat, ok := tt.Find(count)
		if !ok || stat.Y < file.Y-4 || stat.Y > file.Y+4 {
			t.Fatalf("expected %q on the row for %q, texts=%v", count, label, tt.Texts())
		}
	}

	if err := tt.Click(labels[0]); err != nil {
		t.Fatal(err)
	}
	tt.Advance(200 * time.Millisecond)
	if !tt.HasText("server_only_new") || tt.HasText("client_only_new") {
		t.Fatalf("expanding the server file must show only its diff, texts=%v", tt.Texts())
	}
	if err := tt.Click(labels[1]); err != nil {
		t.Fatal(err)
	}
	tt.Advance(200 * time.Millisecond)
	if !tt.HasText("server_only_new") || !tt.HasText("client_only_new") {
		t.Fatalf("the second file should expand independently, texts=%v", tt.Texts())
	}
}

func TestGitEditStatsMatchInlineDiffFiles(t *testing.T) {
	patch := "diff --git a/file with space.go b/file with space.go\n--- a/file with space.go\n+++ b/file with space.go\t\n@@ -1 +1,2 @@\n-old\n+new one\n+new two\n" +
		"diff --git a/deleted.go b/deleted.go\n--- a/deleted.go\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-first\n-second\n"
	stats, added, removed := parseUnifiedDiffEditStats(patch)
	files := parseUnifiedDiffIntoFiles(patch, "")
	if len(stats) != 2 || len(files) != 2 || added != 2 || removed != 3 {
		t.Fatalf("expected two files at +2 -3, got stats=%+v files=%+v +%d -%d", stats, files, added, removed)
	}
	for i, want := range []fileEditStat{{Path: "file with space.go", Added: 2, Removed: 1}, {Path: "deleted.go", Removed: 2}} {
		if stats[i] != want || files[i].FilePath != want.Path || files[i].Added != want.Added || files[i].Removed != want.Removed {
			t.Fatalf("file %d mismatch: stats=%+v diff=%+v want=%+v", i, stats[i], files[i], want)
		}
	}
}

func TestCodexInlineDiffParsingAndIntraLineHighlights(t *testing.T) {
	// 1. Structured JSON edit (Claude/AGY style) with StartLine & intra-line regex token diff
	jsonEntry := domain.Entry{
		ID:     "diff-json-1",
		Kind:   "tool",
		Title:  "edit_file",
		Status: "completed",
		Text:   `{"Path":"packages/parser/expr.ts","StartLine":8,"Target":"const numRe = /[0-9]*\\.?[0-9]+/;\nreturn numRe;","Replacement":"const numRe = /[+-]?[0-9]*\\.?[0-9]+/;\nreturn numRe;"}`,
	}
	files := getCachedInlineDiff([]domain.Entry{jsonEntry}, "")
	if len(files) != 1 {
		t.Fatalf("expected 1 diff file, got %d", len(files))
	}
	f := files[0]
	if f.FileName != "expr.ts" || f.Added != 1 || f.Removed != 1 {
		t.Fatalf("unexpected diff metadata: %+v", f)
	}
	var delLine, addLine *inlineDiffLine
	for i := range f.Lines {
		if f.Lines[i].Kind == diffLineDel {
			delLine = &f.Lines[i]
		}
		if f.Lines[i].Kind == diffLineAdd {
			addLine = &f.Lines[i]
		}
	}
	if delLine == nil || addLine == nil {
		t.Fatalf("expected both del and add lines, got %+v", f.Lines)
	}
	if delLine.LineNo != 8 || addLine.LineNo != 8 {
		t.Fatalf("expected real line number 8 from StartLine, got del=%d add=%d", delLine.LineNo, addLine.LineNo)
	}
	if addLine.HlEnd <= addLine.HlStart || addLine.Text[addLine.HlStart:addLine.HlEnd] != "[+-]?" {
		t.Fatalf("expected exact intra-line highlight '[+-]?', got [%d:%d]=%q",
			addLine.HlStart, addLine.HlEnd, addLine.Text[addLine.HlStart:addLine.HlEnd])
	}

	// 2. Multi-file bare-header Codex `File changes` payload splits into separate per-file diff cards.
	multiEntry := domain.Entry{
		ID:     "diff-multi-1",
		Kind:   "tool",
		Title:  "File changes",
		Status: "completed",
		Text: strings.Join([]string{
			"internal/ui/tool_activity.go",
			"@@ -10,2 +10,4 @@",
			" package ui",
			"-oldA := 1",
			"+newA := 2",
			"+newB := 3",
			"",
			"internal/ui/chat.go",
			"@@ -40,1 +40,2 @@",
			" func draw() {",
			"+    trace()",
		}, "\n"),
	}
	mFiles := getCachedInlineDiff([]domain.Entry{multiEntry}, "")
	if len(mFiles) != 2 {
		t.Fatalf("expected 2 split diff cards for multi-file Codex File changes, got %d: %+v", len(mFiles), mFiles)
	}
	if mFiles[0].FileName != "tool_activity.go" || mFiles[0].Added != 2 || mFiles[0].Removed != 1 {
		t.Fatalf("file[0] mismatch: %+v", mFiles[0])
	}
	if mFiles[1].FileName != "chat.go" || mFiles[1].Added != 1 || mFiles[1].Removed != 0 {
		t.Fatalf("file[1] mismatch: %+v", mFiles[1])
	}
	if mFiles[0].Lines[0].LineNo != 10 || mFiles[1].Lines[0].LineNo != 40 {
		t.Fatalf("expected @@ hunk line numbers preserved (10 and 40), got %d and %d",
			mFiles[0].Lines[0].LineNo, mFiles[1].Lines[0].LineNo)
	}

	// 3. Cache hit returns the exact same parsed slice without recomputation.
	mFilesCached := getCachedInlineDiff([]domain.Entry{multiEntry}, "")
	if len(mFilesCached) != 2 || &mFilesCached[0] != &mFiles[0] {
		t.Fatal("expected getCachedInlineDiff to return cached slice pointer on identical input")
	}
}

func TestLiveToolExpandAnimatesAndVirtualizesLargeList(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	thID := s.selected
	const runID = "run-live-virtual"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-30 * time.Second),
		StartedAt: now.Add(-30 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "lv/in", RunID: runID, Kind: "input", Title: "User", Text: "扫描 60 个源码文件"},
	}
	for i := range 60 {
		st := "completed"
		if i == 59 {
			st = "inProgress"
		}
		v.history = append(v.history, domain.Entry{
			Seq:       int64(i + 2),
			ID:        fmt.Sprintf("lv/f-%03d", i),
			RunID:     runID,
			Kind:      "tool",
			Title:     "read_file",
			Status:    st,
			StartedAt: now.Add(-time.Duration(60-i) * time.Second),
			Text:      fmt.Sprintf(`{"Path":"internal/pkg/file_%03d.go"}`, i),
		})
	}

	tt := ui.NewTester(s.view, 1200, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(260 * time.Millisecond)

	if !tt.HasText("调用了 60 个工具") {
		t.Fatalf("expected collapsed live work bar for 60 tools, texts=%v", tt.Texts())
	}

	// Click running work bar -> MUST smoothly animate open via disclosureAnims across multiple frames.
	if err := tt.Click("调用了 60 个工具"); err != nil {
		t.Fatalf("click live 60-tool bar: %v", err)
	}
	tt.Frame()
	hdrKey := workSegmentKey(runID, 0)
	if a := v.disclosureAnims[hdrKey]; a == nil || !a.opening {
		t.Fatalf("expected active opening disclosureAnim on live 60-tool expand, anims=%v", v.disclosureAnims)
	}
	midFrames := 0
	for range 24 {
		tt.Advance(16 * time.Millisecond)
		if a := v.disclosureAnims[hdrKey]; a != nil && a.progress > 0.05 && a.progress < 0.95 {
			midFrames++
		}
	}
	if midFrames < 4 {
		t.Fatalf("expected smooth multi-frame live expand glide, got midFrames=%d", midFrames)
	}
	if len(v.disclosureAnims) != 0 {
		t.Fatalf("expected disclosureAnim to complete and hand off to virtualized ui.List rows, remaining=%v", v.disclosureAnims)
	}

	// Virtualization check: after handoff, ui.List must NOT materialize all 60 live tool rows at once!
	if tt.HasText("file_000.go") && tt.HasText("file_059.go") {
		t.Fatal("expanded live 60-tool list must be virtualized by ui.List rather than mounting all 60 rows in one monolithic block")
	}
}

func TestParsedToolCacheInvalidatesOnRunStateChange(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.snapshot.Runs = []domain.Run{
		{ID: "r-cache", ThreadID: s.selected, Kind: "agent", State: domain.Running},
	}
	e := domain.Entry{
		ID:     "cache-e1",
		RunID:  "r-cache",
		Kind:   "tool",
		Title:  "read_file",
		Status: "inProgress",
		Text:   `{"Path":"internal/ui/chat.go"}`,
	}
	pt1 := s.classifyToolEntry(e)
	if !pt1.IsRunning || pt1.IsInterrupted {
		t.Fatalf("expected running tool on Running run, got %+v", pt1)
	}
	if _, ok := s.parsedToolCache[e.ID]; !ok {
		t.Fatal("expected parsedToolCache entry populated")
	}

	// Transition run state: Running -> Interrupted -> Completed must invalidate cache immediately.
	s.snapshot.Runs[0].State = domain.Interrupted
	pt2 := s.classifyToolEntry(e)
	if pt2.IsRunning || !pt2.IsInterrupted {
		t.Fatalf("expected interrupted tool after run Interrupted, got %+v", pt2)
	}

	s.snapshot.Runs[0].State = domain.Completed
	pt3 := s.classifyToolEntry(e)
	if pt3.IsRunning || pt3.IsInterrupted {
		t.Fatalf("expected settled tool after run Completed, got %+v", pt3)
	}
}

func TestQueuePromotionToConversationAnimation(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	thID := s.selected
	s.snapshot.Threads[0].Runtime = "codex"
	s.snapshot.Runs = []domain.Run{
		{ID: "run-q-promo-2", ThreadID: thID, Kind: "agent", State: domain.Queued, Input: "第二条排队消息（将通过立即发送引导）", CreatedAt: now.Add(-1 * time.Second)},
		{ID: "run-q-promo-1", ThreadID: thID, Kind: "agent", State: domain.Queued, Input: "第一条排队消息（自动进入会话）", CreatedAt: now.Add(-2 * time.Second)},
		{ID: "run-active-0", ThreadID: thID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-10 * time.Second)},
	}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "qp/in0", RunID: "run-active-0", Kind: "input", Title: "User", Text: "先分析当前模块结构"},
		{Seq: 2, ID: "qp/a0", RunID: "run-active-0", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成模块梳理。"},
	}

	var c *ui.Context
	tt := ui.NewTester(func() {
		c = ui.Current()
		s.view()
	}, 1200, 780)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(80 * time.Millisecond)

	if _, ok := v.seenQueuedRuns["run-q-promo-1"]; !ok {
		t.Fatalf("expected queued run-q-promo-1 tracked in seenQueuedRuns, got %+v", v.seenQueuedRuns)
	}

	// 1. Turn 0 completes and run-q-promo-1 automatically transitions from Queued -> Dispatching
	//    and enters v.history as a real user input bubble.
	snap := s.snapshot
	snap.Runs = slices.Clone(snap.Runs)
	snap.Runs[2].State = domain.Completed
	snap.Runs[2].FinishedAt = c.Now()
	snap.Runs[1].State = domain.Dispatching
	snap.Runs[1].StartedAt = c.Now()
	snap.TimelineDelta = true
	snap.Timeline = []domain.Entry{{
		Seq: 3, ID: "qp/in1", RunID: "run-q-promo-1", Kind: "input", Title: "User", Text: "第一条排队消息（自动进入会话）",
	}}
	s.useSnapshot(thID, snap)
	tt.Frame()

	if v.queuePromotions["run-q-promo-1"] == nil {
		t.Fatalf("expected automatic queue -> conversation promotion to start queuePromotions anim, map=%+v", v.queuePromotions)
	}
	rAnchor0, okA0 := tt.Find("先分析当前模块结构")
	rStart, okStart := tt.Find("第一条排队消息（自动进入会话）")
	if !okStart || !okA0 {
		t.Fatal("promoted user message or anchor missing on frame 0")
	}
	prevRelY := rStart.Y - rAnchor0.Y
	upSteps := 0
	for range 26 {
		tt.Advance(16 * time.Millisecond)
		rA, okA := tt.Find("先分析当前模块结构")
		if r, ok := tt.Find("第一条排队消息（自动进入会话）"); ok && okA {
			relY := r.Y - rA.Y
			if relY < prevRelY-0.5 {
				upSteps++
			}
			prevRelY = relY
		}
	}
	if upSteps < 4 {
		t.Fatalf("expected promoted queued message to glide smoothly upward across >=4 frames (steps=%d relStart=%.1f relEnd=%.1f)", upSteps, rStart.Y-rAnchor0.Y, prevRelY)
	}
	if v.queuePromotions["run-q-promo-1"] != nil {
		t.Fatalf("expected queue promotion animation to finish cleanly, remaining=%+v", v.queuePromotions)
	}

	// 2. While run-q-promo-1 is running, clicking "立即发送" on run-q-promo-2 (Codex live steer)
	//    must also trigger a smooth queuePromotions entrance animation on the steer bubble!
	snap = s.snapshot
	snap.Runs = slices.Clone(snap.Runs)
	snap.Runs[1].State = domain.Running
	s.useSnapshot(thID, snap)
	tt.Frame()
	if err := tt.Click("立即发送"); err != nil {
		t.Fatalf("click Send now on second queued item: %v", err)
	}
	tt.Frame()
	if len(v.queuePromotions) == 0 {
		t.Fatal("expected promoting queued message into Codex steer to start queuePromotions animation")
	}
	rAnchorS0, okAS0 := tt.Find("先分析当前模块结构")
	rSteer0, okS0 := tt.Find("第二条排队消息（将通过立即发送引导）")
	if !okS0 || !okAS0 {
		t.Fatal("promoted steer message or anchor missing on frame 0")
	}
	prevRelY = rSteer0.Y - rAnchorS0.Y
	steerSteps := 0
	for range 26 {
		tt.Advance(16 * time.Millisecond)
		rA, okA := tt.Find("先分析当前模块结构")
		if r, ok := tt.Find("第二条排队消息（将通过立即发送引导）"); ok && okA {
			relY := r.Y - rA.Y
			if relY < prevRelY-0.5 {
				steerSteps++
			}
			prevRelY = relY
		}
	}
	if steerSteps < 4 {
		t.Fatalf("expected promoted steer bubble to glide smoothly upward across >=4 frames (steps=%d)", steerSteps)
	}
	if len(v.queuePromotions) != 0 {
		t.Fatalf("expected steer promotion animation to finish cleanly, remaining=%+v", v.queuePromotions)
	}
}

func TestMediaMessageSendSmoothTransition(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.settingsDataDir = t.TempDir()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language = "zh-Hans"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	// Stage two realistic PNG images into the composer.
	img1Bytes := makeSamplePNG(600, 380, color.RGBA{36, 179, 162, 255}, color.RGBA{79, 70, 229, 255})
	img2Bytes := makeSamplePNG(380, 600, color.RGBA{236, 72, 153, 255}, color.RGBA{99, 102, 241, 255})
	att1, err := s.saveAttachmentBytes(img1Bytes, "ui-shot-1.png")
	if err != nil {
		t.Fatalf("save att1: %v", err)
	}
	att2, err := s.saveAttachmentBytes(img2Bytes, "ui-shot-2.png")
	if err != nil {
		t.Fatalf("save att2: %v", err)
	}

	v := s.session(s.selected)
	v.attachments = []domain.Attachment{att1}
	s.syncAttachmentsSignal(&v.attachments)
	v.setDraft("看看这张图的发送过渡是否自然")

	tt := ui.NewTester(s.view, 1200, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	// Capture composer attachment strip height while image is staged.
	stStrip := s.attStripState("sess-" + s.selected)
	if openH := stStrip.hAnim.Peek(); openH < attStripOpenHeight-1 {
		t.Fatalf("expected staged attachment strip open at %.0fpx, got %.1f", attStripOpenHeight, openH)
	}

	// Send image + text message!
	if err := tt.Click(s.tr("Send")); err != nil {
		t.Fatalf("click Send: %v", err)
	}
	// Click already rendered the first frame. Sample the next frame of the collapse.
	tt.Frame()

	if !v.sentMessage.hasMedia {
		t.Fatal("expected sentMessage.hasMedia=true when sending with an image")
	}
	if v.sentMessage.lift != 0 {
		t.Fatalf("media bubble should not apply extra lift (got %.1f), keeping natural Codex gap", v.sentMessage.lift)
	}
	// 1. Composer attachment strip must collapse smoothly over multiple frames (NOT snap to 0 in 1 frame!).
	midStripH := stStrip.hAnim.Peek()
	if midStripH <= 4 || midStripH >= attStripOpenHeight-1 {
		t.Fatalf("expected composer attachment strip to glide smoothly mid-collapse, got %.1f (open=%.0f)", midStripH, attStripOpenHeight)
	}

	// Track sent text vertical trajectory: must glide smoothly upward with ZERO downward sink-back or overshoot!
	r0, okR0 := tt.Find("看看这张图的发送过渡是否自然")
	if !okR0 {
		t.Fatal("sent media message missing mid-flight")
	}
	minY := r0.Y
	for range 28 {
		tt.Frame()
		if r, ok := tt.Find("看看这张图的发送过渡是否自然"); ok {
			if r.Y < minY {
				minY = r.Y
			}
		}
	}
	rSettled, okRS := tt.Find("看看这张图的发送过渡是否自然")
	if !okRS {
		t.Fatal("sent media message missing after settle")
	}
	// Must have glided cleanly upward from r0 -> rSettled with zero downward sink-back / overshoot.
	if r0.Y <= rSettled.Y+8 {
		t.Fatalf("expected media bubble to glide smoothly upward into place: startY=%.1f settledY=%.1f", r0.Y, rSettled.Y)
	}
	if rSettled.Y-minY > 1.5 {
		t.Fatalf("media bubble overshot or sank back downward: minY=%.1f settledY=%.1f", minY, rSettled.Y)
	}
	if closedH := stStrip.hAnim.Peek(); closedH != 0 || !v.sentMessage.acceptedAt.IsZero() {
		t.Fatalf("expected strip collapse & media send animation to finish cleanly, stripH=%.1f launch=%+v", closedH, v.sentMessage)
	}

	// 2. Verify multi-image uniform grid renders cleanly with equal tile heights and 0 FPS at idle.
	v.merge([]domain.Entry{{
		Seq: 99, ID: "multi-img-entry", RunID: "run-multi-img", Kind: "input", Title: "User",
		Text:        "两张不同比例的截图",
		Attachments: []domain.Attachment{att1, att2},
	}}, v.older)
	active, _ := s.active(s.selected)
	v.syncTimelineSignals(active.ID)
	tt.Frame()
	for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 600*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Advance(16 * time.Millisecond)
	}
	if tt.FrameRequested() {
		t.Fatal("expected 0 FPS at idle after media message settles")
	}
	b1, ok1 := tt.AccessByRole(ui.RoleButton, "ui-shot-1.png")
	b2, ok2 := tt.AccessByRole(ui.RoleButton, "ui-shot-2.png")
	if !ok1 || !ok2 {
		t.Fatalf("expected both multi-image thumbnails rendered: ok1=%v ok2=%v", ok1, ok2)
	}
	if b1.Bounds.H != b2.Bounds.H || b1.Bounds.W != b2.Bounds.W {
		t.Fatalf("expected uniform square tiles in multi-image grid, got %.0fx%.0f vs %.0fx%.0f", b1.Bounds.W, b1.Bounds.H, b2.Bounds.W, b2.Bounds.H)
	}
}
