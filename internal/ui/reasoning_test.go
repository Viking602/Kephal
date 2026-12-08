package ui

import (
	"image"
	"slices"
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

func TestReasoningLiveAutoExpandAndSettledDisclosure(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.SidebarHidden = true
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	threadID := s.selected
	runID := "run-think-live"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  threadID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-12 * time.Second),
		StartedAt: now.Add(-11 * time.Second),
	}}
	v := s.session(threadID)
	v.timelineLoaded = true
	v.history = []domain.Entry{
		{Seq: 1, ID: "th-in", RunID: runID, Kind: "input", Title: "User", Text: "排查思考过程为什么没有展示"},
		{Seq: 2, ID: "th-rs", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
			StartedAt: now.Add(-7 * time.Second)},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if _, found := tt.Find("th-rs/reasoning/toggle"); found || !tt.HasText("思考中") {
		t.Fatal("waiting for the first summary should show just the live status")
	}
	snap := s.snapshot
	snap.Timeline = slices.Clone(v.history)
	snap.Timeline[1].Text = "**检查 Codex reasoning summary 配置**\n模型默认 `default_reasoning_summary` 为 `none`，需要在 `turn/start` 显式传 `summary: detailed`。"
	s.useSnapshot(threadID, snap)
	for range 30 {
		tt.Advance(50 * time.Millisecond)
	}

	// 1. Live thinking renders directly inline with full reasoning text visible by default
	//    (FlowDown / Lakr233 transparent flow — never hidden inside a collapsed work-hdr),
	//    with exactly 1 live '思考中' header and right-side '中断' control.
	thinkCount := 0
	for _, txt := range tt.Texts() {
		if txt == "思考中" {
			thinkCount++
		}
	}
	if thinkCount != 1 || !tt.HasText("中断") {
		t.Fatalf("expected exactly 1 live '思考中' row with '中断' (got thinkCount=%d), texts=%v", thinkCount, tt.Texts())
	}
	if !tt.HasText("检查 Codex reasoning summary 配置") || !tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected live reasoning body immediately visible by default, got texts=%v", tt.Texts())
	}

	// 1b. Clicking the live thinking header lets the user optionally collapse it (showing first-line preview),
	//     and clicking again restores the full live body (which leaves v.expanded["th-rs/reasoning"]=true).
	if err := tt.Click("思考中"); err != nil {
		t.Fatalf("click live thinking header to collapse: %v", err)
	}
	tt.Frame()
	if tt.HasText("default_reasoning_summary") || !tt.HasText("检查 Codex reasoning summary 配置") {
		t.Fatalf("expected collapsing live thought to hide body while keeping first-line preview, got texts=%v", tt.Texts())
	}
	if err := tt.Click("思考中"); err != nil {
		t.Fatalf("click live thinking header to re-expand: %v", err)
	}
	tt.Frame()
	if !tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected re-expanding live thought to restore full body, got texts=%v", tt.Texts())
	}

	// 2. Once run settles with a final reply, the turn collapses its intermediate reasoning
	//    into ONE TurnSummary receipt ("已工作 11 秒") and keeps ONLY the final output visible.
	//    Clicking the receipt expands the completed work with thinking blocks COLLAPSED by default
	//    (even if the thought was toggled while running), showing "思考了 7 秒" + first-line preview.
	snap = s.snapshot
	snap.Runs = slices.Clone(snap.Runs)
	snap.Runs[0].State = domain.Completed
	snap.Runs[0].FinishedAt = now
	snap.Timeline = slices.Clone(v.history)
	snap.Timeline[1].Status = "completed"
	snap.Timeline[1].StartedAt = now.Add(-11 * time.Second)
	snap.Timeline[1].EndedAt = now.Add(-4 * time.Second)
	snap.Timeline = append(snap.Timeline, domain.Entry{
		Seq: 3, ID: "th-asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed",
		Text: "已定位原因并修复。",
	})
	s.useSnapshot(threadID, snap)
	tt.Frame()

	if !tt.HasText("已工作 11 秒") || !tt.HasText("已定位原因并修复。") || tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected settled turn to fold intermediate reasoning behind '已工作 11 秒' keeping only final reply visible, got texts=%v", tt.Texts())
	}
	if err := tt.Click("已工作 11 秒"); err != nil {
		t.Fatalf("expand settled work summary: %v", err)
	}
	tt.Frame()
	if !tt.HasText("思考了 7 秒") || !tt.HasText("检查 Codex reasoning summary 配置") || tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected expanding settled work summary to show collapsed '思考了 7 秒' + preview while hiding body, got texts=%v", tt.Texts())
	}

	// 3. Clicking the collapsed settled thought header expands its body on demand, and clicking again folds it back.
	if err := tt.Focus("思考了 7 秒"); err != nil {
		t.Fatal(err)
	}
	tt.Key(0, ui.KeyEnter)
	if info, ok := tt.AccessByRole(ui.RoleButton, "思考了 7 秒"); !ok || !info.Expanded || !tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected keyboard activation to expand the thought and reveal its body, got texts=%v", tt.Texts())
	}
	if err := tt.Click("思考了 7 秒"); err != nil {
		t.Fatalf("collapse settled thought: %v", err)
	}
	tt.Frame()
	if !tt.HasText("思考了 7 秒") || !tt.HasText("检查 Codex reasoning summary 配置") || tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected collapsed settled thought to keep '思考了 7 秒' + preview while hiding body, got texts=%v", tt.Texts())
	}
}

func TestTimingOnlyReasoningDoesNotSplitToolCalls(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language, s.prefs.Appearance = "zh-CN", "light"
	s.prefs.ShowWorkspace, s.prefs.ShowChecks, s.prefs.SidebarHidden = false, false, true
	s.snapshot.Approvals = nil
	const runID = "tool-summary"
	s.snapshot.Runs = []domain.Run{{ID: runID, ThreadID: s.selected, Kind: "agent", State: domain.Completed,
		StartedAt: now.Add(-30 * time.Second), FinishedAt: now}}
	v := s.session(s.selected)
	v.history = []domain.Entry{
		{Seq: 1, ID: "prompt", RunID: runID, Kind: "input", Text: "检查模型菜单"},
		{Seq: 2, ID: "read", RunID: runID, Kind: "tool", Title: "Shell · git status", Status: "completed"},
		{Seq: 3, ID: "timing", RunID: runID, Kind: "reasoning", Text: "\n  \n", Status: "completed", StartedAt: now.Add(-25 * time.Second), EndedAt: now.Add(-21 * time.Second)},
		{Seq: 4, ID: "diff", RunID: runID, Kind: "tool", Title: "Shell · git diff", Status: "completed"},
		{Seq: 5, ID: "summary", RunID: runID, Kind: "reasoning", Text: "**核对高亮范围**\n当前模型和鼠标位置需要分别标记。", Status: "completed", StartedAt: now.Add(-18 * time.Second), EndedAt: now.Add(-8 * time.Second)},
		{Seq: 6, ID: "empty", RunID: runID, Kind: "reasoning", Status: "completed", StartedAt: now.Add(-8 * time.Second), EndedAt: now.Add(-2 * time.Second)},
		{Seq: 7, ID: "reply", RunID: runID, Kind: "assistant", Title: "Codex", Text: "已核对模型菜单。", Status: "completed"},
	}
	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	if err := tt.Click("已工作 30 秒"); err != nil {
		t.Fatal(err)
	}
	if !tt.HasText("调用了 2 个工具") || tt.HasText("思考了 4 秒") || tt.HasText("思考了 6 秒") || tt.HasText("2 段") {
		t.Fatalf("expected one tool group and only the recorded summary, got %v", tt.Texts())
	}
	if err := tt.Click("思考了 10 秒"); err != nil || !tt.HasText("当前模型和鼠标位置需要分别标记。") {
		t.Fatalf("unable to reveal recorded summary: %v, texts=%v", err, tt.Texts())
	}
	saveShotIfRequested(t, "thinking-summary-expanded", tt.Image())
	if err := tt.Click("调用了 2 个工具"); err != nil || !tt.HasText("git status") || !tt.HasText("git diff") {
		t.Fatalf("unable to reveal both tool calls: %v, texts=%v", err, tt.Texts())
	}
}

func TestReasoningStreamFadesOnlyNewInk(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language, s.prefs.Appearance = "zh-CN", "light"
	s.prefs.SidebarHidden = true
	s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	threadID := s.selected
	runID := "run-think-fade"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  threadID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-14 * time.Second),
		StartedAt: now.Add(-13 * time.Second),
	}}
	v := s.session(threadID)
	v.timelineLoaded = true
	v.history = []domain.Entry{
		{Seq: 1, ID: "tf-in", RunID: runID, Kind: "input", Title: "User", Text: "排查流式思考浮现效果"},
		{Seq: 2, ID: "tf-rs", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "running",
			StartedAt: now.Add(-13 * time.Second),
			Text:      "Initial assumption focused on layout clipping."},
	}

	tt, c := newUITesterWithContext(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	// Let the initial paragraph finish emerging and settle completely.
	for range 45 {
		tt.Advance(20 * time.Millisecond)
	}

	inkOf := func(img *image.RGBA, label string) int {
		t.Helper()
		r, ok := tt.Find(label)
		if !ok || r.Empty() {
			t.Fatalf("missing glyph bounds for %q, texts=%v", label, tt.Texts())
		}
		// Measure ink darkness against the warm canvas background using the blue/red channels.
		bg := img.RGBAAt(max(0, int(r.X)-12), int(r.Y+r.H/2))
		total := 0
		for y := int(r.Y); y < int(r.Y+r.H); y++ {
			for x := int(r.X); x < int(r.X+r.W); x++ {
				px := img.RGBAAt(x, y)
				if d := int(bg.R) - int(px.R); d > 0 {
					total += d
				}
			}
		}
		return total
	}

	para1 := "Initial assumption focused on layout clipping."
	basePara1Ink := inkOf(tt.Image(), para1)
	if basePara1Ink <= 0 {
		t.Fatalf("expected non-zero settled ink for first reasoning paragraph, got %d", basePara1Ink)
	}

	// Stream a second paragraph in via snapshot delta (same path as live runtime deltas).
	para2 := "Examining the caching layer reveals improper invalidation."
	c.Post(func() {
		snap := s.snapshot
		snap.Timeline = slices.Clone(v.history)
		snap.Timeline[1].Text = para1 + "\n\n" + para2
		s.useSnapshot(threadID, snap)
	})
	tt.Frame()
	// Advance until the second paragraph has been released into layout while still mid-fade.
	var firstImg, midImg *image.RGBA
	for range 30 {
		if tt.HasText("Examining") {
			firstImg = tt.Image()
			break
		}
		tt.Frame()
	}
	if firstImg == nil {
		t.Fatalf("second reasoning paragraph never started revealing, texts=%v", tt.Texts())
	}
	saveShotIfRequested(t, "reasoning-stream-fade-start", firstImg)
	tt.Advance(80 * time.Millisecond)
	midImg = tt.Image()
	saveShotIfRequested(t, "reasoning-stream-fade-mid", midImg)
	// First paragraph ink must stay rock-solid opaque (never replayed or reset).
	if got := inkOf(midImg, para1); absInt(got-basePara1Ink) > basePara1Ink/20+20 {
		t.Fatalf("earlier reasoning paragraph replayed/changed ink on delta: got=%d want~%d", got, basePara1Ink)
	}

	// Stream a third paragraph while the second is still fading, then settle both.
	para3 := "Verifying smooth emergence across consecutive streaming deltas."
	c.Post(func() {
		snap := s.snapshot
		snap.Timeline = slices.Clone(v.history)
		snap.Timeline[1].Text = para1 + "\n\n" + para2 + "\n\n" + para3
		s.useSnapshot(threadID, snap)
	})
	tt.Advance(64 * time.Millisecond)
	saveShotIfRequested(t, "reasoning-stream-fade-wave", tt.Image())
	for range 60 {
		tt.Advance(20 * time.Millisecond)
	}
	settledImg := tt.Image()
	saveShotIfRequested(t, "reasoning-stream-fade-settled", settledImg)

	// Measure the same prefix ("Examining") at first reveal, +80ms mid-fade, and settled.
	inkAt := func(img *image.RGBA, bounds ui.Rect) int {
		bg := img.RGBAAt(max(0, int(bounds.X)-12), int(bounds.Y+bounds.H/2))
		total := 0
		for y := int(bounds.Y); y < int(bounds.Y+bounds.H); y++ {
			for x := int(bounds.X); x < int(bounds.X+bounds.W); x++ {
				px := img.RGBAAt(x, y)
				if d := int(bg.R) - int(px.R); d > 0 {
					total += d
				}
			}
		}
		return total
	}
	rExam, ok := tt.Find(para2)
	if !ok {
		t.Fatalf("missing settled bounds for %q, texts=%v", para2, tt.Texts())
	}
	// Sample the leading 80px ("Examining") where the paragraph first begins emerging.
	leadRect := ui.Rect{X: rExam.X, Y: rExam.Y, W: min(float32(80), rExam.W), H: rExam.H}
	startInk := inkAt(firstImg, leadRect)
	midInk := inkAt(midImg, leadRect)
	endInk := inkAt(settledImg, leadRect)
	if !(startInk < midInk && midInk < endInk && endInk > 0) {
		t.Fatalf("streaming reasoning text must fade in smoothly: start=%d mid=%d end=%d", startInk, midInk, endInk)
	}

	// Merging a second reasoning entry while active must also smoothly fade in the new segment.
	c.Post(func() {
		snap := s.snapshot
		snap.Timeline = slices.Clone(v.history)
		snap.Timeline[1].Status = "completed"
		snap.Timeline = append(snap.Timeline, domain.Entry{
			Seq: 3, ID: "tf-rs-2", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "running",
			StartedAt: now.Add(-2 * time.Second),
			Text:      "Second reasoning segment emerges smoothly as well.",
		})
		s.useSnapshot(threadID, snap)
	})
	tt.Frame()
	var seg2Start *image.RGBA
	for range 30 {
		if tt.HasText("Second") {
			seg2Start = tt.Image()
			break
		}
		tt.Frame()
	}
	if seg2Start == nil {
		t.Fatalf("second reasoning segment never started revealing, texts=%v", tt.Texts())
	}
	tt.Advance(80 * time.Millisecond)
	seg2Mid := tt.Image()
	for range 60 {
		tt.Advance(20 * time.Millisecond)
	}
	seg2End := tt.Image()
	rSeg2, ok := tt.Find("Second reasoning segment emerges smoothly as well.")
	if !ok {
		t.Fatalf("missing settled bounds for second segment, texts=%v", tt.Texts())
	}
	seg2Lead := ui.Rect{X: rSeg2.X, Y: rSeg2.Y, W: min(float32(80), rSeg2.W), H: rSeg2.H}
	s2Start, s2Mid, s2End := inkAt(seg2Start, seg2Lead), inkAt(seg2Mid, seg2Lead), inkAt(seg2End, seg2Lead)
	if !(s2Start < s2Mid && s2Mid < s2End && s2End > 0) {
		t.Fatalf("merged second reasoning segment must fade in smoothly: start=%d mid=%d end=%d", s2Start, s2Mid, s2End)
	}
}

func TestToolSwitchFluidWidthAndBurstReasoningReveal(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Language, s.prefs.Appearance = "zh-CN", "light"
	s.prefs.SidebarHidden = true
	s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	threadID := s.selected
	runID := "run-fluid-switch"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  threadID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-10 * time.Second),
		StartedAt: now.Add(-10 * time.Second),
	}}
	v := s.session(threadID)
	v.timelineLoaded = true
	v.history = []domain.Entry{
		{Seq: 1, ID: "fl-in", RunID: runID, Kind: "input", Title: "User", Text: "检查工具切换和突发思考文案浮现"},
		{Seq: 2, ID: "fl-t1", RunID: runID, Kind: "tool", Title: "read_file", Status: "completed",
			StartedAt: now.Add(-8 * time.Second), EndedAt: now.Add(-7 * time.Second)},
	}

	tt, c := newTesterWithContext(s.view, 1280, 820, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	// Let the initial live tool bar settle onto "思考中 · 调用了 1 个工具".
	for range 35 {
		tt.Advance(20 * time.Millisecond)
	}
	rMetaShort, ok := tt.Find("调用了 1 个工具")
	if !ok {
		t.Fatalf("expected '调用了 1 个工具' on live bar, texts=%v", tt.Texts())
	}

	// 1. Switch from shorter "思考中" to wider "正在查 git" (Tool 2 arrives in same segment).
	//    Verify: (a) "正在查 git" is NOT clipped to "思考中"'s old width,
	//            (b) the count chip glides smoothly across intermediate X values instead of teleporting in 1 frame.
	c.Post(func() {
		snap := s.snapshot
		snap.Timeline = slices.Clone(v.history)
		snap.Timeline = append(snap.Timeline, domain.Entry{
			Seq: 3, ID: "fl-t2", RunID: runID, Kind: "tool", Title: "Shell · git diff --stat", Status: "inProgress",
			StartedAt: c.Now(),
		})
		s.useSnapshot(threadID, snap)
	})
	tt.Frame()

	var xSamples []float32
	for range 24 {
		tt.Advance(16 * time.Millisecond)
		if r, found := tt.Find("调用了 2 个工具"); found {
			xSamples = append(xSamples, r.X)
		}
	}
	if len(xSamples) < 10 {
		t.Fatalf("expected '调用了 2 个工具' visible across frames, got %d samples, texts=%v", len(xSamples), tt.Texts())
	}
	endX := xSamples[len(xSamples)-1]
	if endX <= rMetaShort.X+4 {
		t.Fatalf("expected '调用了 2 个工具' to expand right for wider verb '正在查 git' (shortX=%.1f, endX=%.1f, samples=%v)", rMetaShort.X, endX, xSamples)
	}
	// Check that the horizontal transition visited at least one strictly intermediate X value
	// between shortX and endX rather than snapping in a single frame.
	hasIntermediate := false
	for _, x := range xSamples {
		if x > rMetaShort.X+1 && x < endX-1 {
			hasIntermediate = true
			break
		}
	}
	if !hasIntermediate {
		t.Fatalf("expected smooth horizontal width easing during verb switch, got snapped samples=%v (shortX=%.1f endX=%.1f)", xSamples, rMetaShort.X, endX)
	}
	rVerb, ok := tt.Find("正在查 git")
	if !ok || rVerb.W < 40 {
		t.Fatalf("expected unclipped '正在查 git' verb bounds, ok=%v rect=%+v", ok, rVerb)
	}

	// 2. Burst completed reasoning summary arrives right after Tool 2 finishes (exact Gemini/AGY pattern):
	//    Must stay smoothly live ("思考中", NOT premature "已思考") while text reveals,
	//    and then settle cleanly in place to "已思考" once reveal + grace completes.
	c.Post(func() {
		snap := s.snapshot
		snap.Timeline = slices.Clone(v.history)
		snap.Timeline[2].Status = "completed (0)"
		snap.Timeline[2].EndedAt = c.Now()
		snap.Timeline = append(snap.Timeline, domain.Entry{
			Seq: 4, ID: "fl-rs-burst", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
			StartedAt: c.Now(), EndedAt: c.Now(),
			Text: "Target structures distinguish plain text summaries from interactive user input schemas cleanly.",
		})
		s.useSnapshot(threadID, snap)
	})
	tt.Frame()
	tt.Advance(64 * time.Millisecond)

	if !v.seenLiveReasoning["fl-rs-burst"] {
		t.Fatal("expected burst reasoning entry to be tracked in v.seenLiveReasoning")
	}
	if tt.HasText("已思考") {
		t.Fatalf("burst reasoning must stay calmly under '思考中' while still pacing/fading in, texts=%v", tt.Texts())
	}
	// Advance until burst reasoning finishes revealing + 380ms post-reveal grace -> settles cleanly in place.
	for range 120 {
		tt.Advance(20 * time.Millisecond)
	}
	if !tt.HasText("已思考") || !tt.HasText("Target structures distinguish") {
		t.Fatalf("expected burst reasoning to finish revealing and morph cleanly to '已思考', texts=%v", tt.Texts())
	}
}
