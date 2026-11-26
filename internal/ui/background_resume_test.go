package ui

import (
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"vortex/internal/domain"
)

func TestStreamPacerBackgroundStallAndResumeSnapsWithoutCatchUp(t *testing.T) {
	t0 := time.Date(2026, 11, 25, 10, 0, 0, 0, time.UTC)
	longText := strings.Repeat("后台持续生成内容并且保持流畅体验。", 80) // >3KB

	// 1. Mid-pace 1-FPS occluded stall (dt >= 400ms while pacingPrev is true) must snap immediately.
	var sp streamPacer
	shown1, pacing1, snapped1 := sp.stepWithOpts(t0, longText, true, false, false)
	if !pacing1 || snapped1 || len(shown1) >= len(longText) {
		t.Fatalf("first foreground frame should begin smooth pacing, got len=%d/%d pacing=%v snapped=%v",
			len(shown1), len(longText), pacing1, snapped1)
	}
	// Simulate 1-second Windows DWM occluded frame gap while backlog is pending.
	shown2, pacing2, snapped2 := sp.stepWithOpts(t0.Add(1*time.Second), longText, true, false, false)
	if pacing2 || !snapped2 || shown2 != longText {
		t.Fatalf("expected 1s occluded stall to snap cleanly without catch-up burst: len=%d/%d pacing=%v snapped=%v",
			len(shown2), len(longText), pacing2, snapped2)
	}

	// 2. After snapping, new foreground tokens still glide smoothly at 60Hz.
	more := longText + "新增的前台流式文本段落，应该继续柔和浮现。"
	shown3, pacing3, snapped3 := sp.stepWithOpts(t0.Add(1016*time.Millisecond), more, true, false, false)
	if !pacing3 || snapped3 || len(shown3) >= len(more) {
		t.Fatalf("expected subsequent foreground chunk to resume silky pacing, got len=%d/%d pacing=%v snapped=%v",
			len(shown3), len(more), pacing3, snapped3)
	}

	// 3. Moderate frame drop (120ms, e.g. unfocused second monitor) advances proportionally
	// to real elapsed wall time instead of clamping down to 16ms.
	var spSlow, spFast streamPacer
	src := strings.Repeat("abcdef ", 80)
	spSlow.stepWithOpts(t0, src, true, false, false)
	spFast.stepWithOpts(t0, src, true, false, false)
	slowOut, _, _ := spSlow.stepWithOpts(t0.Add(120*time.Millisecond), src, true, false, false)
	fastOut, _, _ := spFast.stepWithOpts(t0.Add(16*time.Millisecond), src, true, false, false)
	if len(slowOut) <= len(fastOut)*2 {
		t.Fatalf("120ms frame should advance proportionally to real dt (slow=%d vs fast=%d)", len(slowOut), len(fastOut))
	}

	// 4. Foreground idle wait between chunks (caught up: pacingPrev=false) must NOT snap on next token.
	var spIdle streamPacer
	part1 := "第一段内容。"
	sA, pA, _ := spIdle.stepWithOpts(t0, part1, true, false, false)
	for i := 1; pA && i < 30; i++ {
		sA, pA, _ = spIdle.stepWithOpts(t0.Add(time.Duration(i)*16*time.Millisecond), part1, true, false, false)
	}
	if sA != part1 || pA {
		t.Fatalf("expected part1 to catch up cleanly, got %q pacing=%v", sA, pA)
	}
	// 2 seconds of quiet foreground thinking before part2 arrives.
	part2 := part1 + strings.Repeat("第二段前台回复内容继续平滑展开。", 12)
	sB, pB, snapB := spIdle.stepWithOpts(t0.Add(3*time.Second), part2, true, false, false)
	if !pB || snapB || len(sB) >= len(part2) {
		t.Fatalf("caught-up foreground network pause should glide smoothly on next token, got len=%d/%d pacing=%v snapped=%v",
			len(sB), len(part2), pB, snapB)
	}
}

func TestBackgroundHiddenAndRestoreNoCatchUpExplosion(t *testing.T) {
	now := time.Now().UTC()
	s := &desktop{
		connected:       true,
		selected:        "th-bg",
		project:         "proj-1",
		sessions:        make(map[string]*sessionView),
		panels:          make(map[string]*panelView),
		collapsed:       make(map[string]bool),
		runtimeSettings: domain.DefaultRuntimeSettings(),
		prefs: prefs{
			Language:   "zh-Hans",
			Appearance: "light",
			Theme:      "spring-missive",
			Sidebar:    sidebarDefaultWidth,
		},
	}

	baseThread := domain.Thread{
		ID:        "th-bg",
		ProjectID: "proj-1",
		Title:     "Background streaming check",
		Runtime:   "codex",
		Model:     "gpt-5.4",
	}
	runStart := now.Add(-15 * time.Second)
	initialSnap := domain.Snapshot{
		Projects: []domain.Project{{ID: "proj-1", Name: "Vortex", Path: `C:\repo`}},
		Threads:  []domain.Thread{baseThread},
		Runs: []domain.Run{{
			ID:        "run-1",
			ThreadID:  "th-bg",
			Kind:      "agent",
			State:     domain.Running,
			Input:     "Check background execution",
			StartedAt: runStart,
		}},
		Timeline: []domain.Entry{
			{Seq: 1, ID: "e-u1", RunID: "run-1", Kind: "user", Text: "Check background execution"},
			{Seq: 2, ID: "e-a1", RunID: "run-1", Kind: "assistant", Title: "Codex", Status: "inProgress", Text: "Initial foreground text."},
			{Seq: 3, ID: "e-usg1", RunID: "run-1", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{
				OutputTokens: 120, TotalTokens: 4200, TokensPerSec: 45.0, DurationMs: 2600,
			})},
		},
	}
	s.useSnapshot("th-bg", initialSnap)

	tt := ui.NewTester(s.view, 1280, 820)
	tt.Frame()
	if !tt.HasText("Initial") {
		t.Fatalf("expected foreground streaming to begin pacing initial text, got %v", tt.Texts())
	}
	tt.Advance(250 * time.Millisecond)
	if !tt.HasText("Initial foreground text.") {
		t.Fatalf("expected initial foreground text visible after foreground pacing, got %v", tt.Texts())
	}

	// Minimize / hide the window.
	tt.SetWindowHidden(true)
	tt.Frame()
	if !s.windowHidden {
		t.Fatal("expected s.windowHidden=true after SetWindowHidden(true)")
	}

	// While hidden, stream 3KB of assistant output + updated tok/s + a background tool entry via useSnapshot.
	bgBody := "Initial foreground text.\n\n" + strings.Repeat("后台持续生成的长段落内容用于验证切回前台时不触发快速追赶动画。", 45) + " BACKGROUND_TAIL_OK"
	bgSnap := initialSnap
	bgSnap.Timeline = []domain.Entry{
		{Seq: 1, ID: "e-u1", RunID: "run-1", Kind: "user", Text: "Check background execution"},
		{Seq: 2, ID: "e-t1", RunID: "run-1", Kind: "tool", Title: "exec_command", Status: "completed", Text: `{"cmd":"go test ./..."}`},
		{Seq: 3, ID: "e-a1", RunID: "run-1", Kind: "assistant", Title: "Codex", Status: "inProgress", Text: bgBody},
		{Seq: 4, ID: "e-usg1", RunID: "run-1", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{
			OutputTokens: 1850, TotalTokens: 16850, TokensPerSec: 92.4, DurationMs: 20000,
		})},
	}
	s.useSnapshot("th-bg", bgSnap)
	tt.Advance(10 * time.Second)

	v := s.session("th-bg")
	if v.liveArrived["e-t1"] {
		t.Fatal("tool entry arriving while hidden must not be queued in v.liveArrived")
	}

	// Restore the window: on the VERY FIRST visible frame, full background text and
	// live tok/s must appear immediately with ZERO sudden catch-up replay.
	tt.SetWindowHidden(false)
	tt.Frame()
	if !tt.HasText("BACKGROUND_TAIL_OK") {
		t.Fatalf("expected full background-streamed text on first restored frame (no catch-up replay), got %v", tt.Texts())
	}
	if !tt.HasText("92.4 tok/s") {
		t.Fatalf("expected live-tps to jump immediately to 92.4 tok/s on restore, got %v", tt.Texts())
	}

	// Now hide again and complete the run in the background.
	tt.SetWindowHidden(true)
	tt.Frame()
	doneSnap := bgSnap
	doneSnap.Runs = []domain.Run{{
		ID:         "run-1",
		ThreadID:   "th-bg",
		Kind:       "agent",
		State:      domain.Completed,
		Input:      "Check background execution",
		StartedAt:  runStart,
		FinishedAt: now.Add(-1 * time.Second),
	}}
	doneSnap.Timeline = []domain.Entry{
		{Seq: 1, ID: "e-u1", RunID: "run-1", Kind: "user", Text: "Check background execution"},
		{Seq: 2, ID: "e-t1", RunID: "run-1", Kind: "tool", Title: "exec_command", Status: "completed", Text: `{"cmd":"go test ./..."}`},
		{Seq: 3, ID: "e-a1", RunID: "run-1", Kind: "assistant", Title: "Codex", Status: "completed", Text: bgBody + " FINAL_DONE_MARKER"},
		{Seq: 4, ID: "e-usg1", RunID: "run-1", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{
			OutputTokens: 2100, TotalTokens: 17100, TokensPerSec: 94.0, DurationMs: 22300,
		})},
	}
	s.useSnapshot("th-bg", doneSnap)
	tt.Advance(5 * time.Second)

	// Restore after run completed in background: must already be settled (settleDone),
	// immediately display final text, and settle cleanly to 0 FPS.
	tt.SetWindowHidden(false)
	tt.Frame()
	if !tt.HasText("FINAL_DONE_MARKER") {
		t.Fatalf("expected final completed reply immediately on restore, got %v", tt.Texts())
	}
	if st := v.turnSettle["run-1"]; st == nil || st.phase != settleDone {
		t.Fatalf("expected run completed in background to be settleDone immediately on restore, got %+v", st)
	}
	if v.entryRevealing["e-a1"] {
		t.Fatal("completed background entry must not remain in v.entryRevealing after restore")
	}
	tt.Advance(350 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("restored completed turn must settle to 0 FPS without replaying stale animations")
	}

	// Verify unfocused occluded return-to-focus (Windows covered behind maximized window:
	// SetWindowActive(false), not minimized) also snaps cleanly without catch-up replay.
	run2Start := now.Add(20 * time.Second)
	s.useSnapshot("th-bg", domain.Snapshot{
		Projects: initialSnap.Projects,
		Threads:  initialSnap.Threads,
		Runs: []domain.Run{
			doneSnap.Runs[0],
			{ID: "run-2", ThreadID: "th-bg", Kind: "agent", State: domain.Running, Input: "Unfocused test", StartedAt: run2Start},
		},
		Timeline: append(append([]domain.Entry(nil), doneSnap.Timeline...),
			domain.Entry{Seq: 5, ID: "e-u2", RunID: "run-2", Kind: "user", Text: "Unfocused test"},
			domain.Entry{Seq: 6, ID: "e-a2", RunID: "run-2", Kind: "assistant", Title: "Codex", Status: "inProgress", Text: "Start"},
		),
	})
	tt.Frame()
	tt.SetWindowActive(false)
	tt.Frame()
	unfocusedBody := "Start " + strings.Repeat("后台未获焦窗口被其他全屏应用遮挡期间生成的文本内容。", 40) + " UNFOCUSED_TAIL_OK"
	s.useSnapshot("th-bg", domain.Snapshot{
		Projects: initialSnap.Projects,
		Threads:  initialSnap.Threads,
		Runs: []domain.Run{
			doneSnap.Runs[0],
			{ID: "run-2", ThreadID: "th-bg", Kind: "agent", State: domain.Running, Input: "Unfocused test", StartedAt: run2Start},
		},
		Timeline: append(append([]domain.Entry(nil), doneSnap.Timeline...),
			domain.Entry{Seq: 5, ID: "e-u2", RunID: "run-2", Kind: "user", Text: "Unfocused test"},
			domain.Entry{Seq: 6, ID: "e-a2", RunID: "run-2", Kind: "assistant", Title: "Codex", Status: "inProgress", Text: unfocusedBody},
		),
	})
	// 1. Unfocused on a visible monitor (SetWindowActive(false), not hidden, normal 60Hz frames):
	// streaming MUST continue making smooth progress in the background (never frozen).
	tt.Advance(240 * time.Millisecond)
	if !tt.HasText("后台未获焦窗口") {
		t.Fatalf("expected visible unfocused window to keep streaming smoothly in background, got %v", tt.Texts())
	}
	if tt.HasText("UNFOCUSED_TAIL_OK") {
		t.Fatal("visible 60Hz unfocused window should still pace smoothly rather than hard-snapping")
	}

	// 2. Unfocused & DWM-occluded behind a maximized window (frame loop stalled >= 1s):
	// returning focus must snap cleanly to the full text with zero catch-up burst.
	s.lastViewFrameAt = s.lastViewFrameAt.Add(-1200 * time.Millisecond)
	s.lastViewWallAt = s.lastViewWallAt.Add(-1200 * time.Millisecond)
	tt.SetWindowActive(true)
	tt.Frame()
	if !tt.HasText("UNFOCUSED_TAIL_OK") {
		t.Fatalf("expected full unfocused-occluded text immediately on focus return, got %v", tt.Texts())
	}
}

func TestBackgroundSessionStreamsContinuouslyAndSwitchesBackWithoutBulkDump(t *testing.T) {
	now := time.Now().UTC()
	thA := domain.Thread{
		ID:        "th-a",
		ProjectID: "proj-1",
		Title:     "Session A (AGY)",
		Runtime:   "agy",
		Model:     "gemini-2.5-pro",
	}
	thB := domain.Thread{
		ID:        "th-b",
		ProjectID: "proj-1",
		Title:     "Session B (Codex)",
		Runtime:   "codex",
		Model:     "gpt-5.4",
	}
	proj := domain.Project{ID: "proj-1", Name: "Vortex", Path: "/repo"}
	s := &desktop{
		connected:       true,
		selected:        thA.ID,
		project:         proj.ID,
		sessions:        make(map[string]*sessionView),
		panels:          make(map[string]*panelView),
		collapsed:       make(map[string]bool),
		runtimeSettings: domain.DefaultRuntimeSettings(),
		prefs: prefs{
			Language:   "zh-Hans",
			Appearance: "light",
			Theme:      "spring-missive",
			Sidebar:    sidebarDefaultWidth,
		},
	}
	s.target.Store(thA.ID)

	runA := domain.Run{
		ID:        "run-a1",
		ThreadID:  thA.ID,
		Kind:      "agent",
		State:     domain.Running,
		Input:     "Analyze repo and ask clarifying questions",
		StartedAt: now.Add(-10 * time.Second),
	}

	// Step 1: Start on Session A while it begins streaming.
	s.useSnapshot(thA.ID, domain.Snapshot{
		Projects: []domain.Project{proj},
		Threads:  []domain.Thread{thA, thB},
		Runs:     []domain.Run{runA},
		Timeline: []domain.Entry{
			{Seq: 1, ID: "a-u1", RunID: runA.ID, Kind: "user", Text: runA.Input},
			{Seq: 2, ID: "a-m1", RunID: runA.ID, Kind: "assistant", Title: "AGY", Status: "inProgress", Text: "正在分析项目结构…"},
		},
	})
	tt := ui.NewTester(s.view, 1280, 840)
	tt.Frame()
	tt.Advance(180 * time.Millisecond)

	// Step 2: Switch to Session B while Session A keeps running in the background.
	s.selectThread(thB)
	bgText := "正在分析项目结构…\n\n" + strings.Repeat("后台会话持续流式输出的消息内容，切换回来时应立即呈现在最新位置。", 18) + " BG_STREAM_LIVE_TAIL"
	askAppr := domain.Approval{
		ID:        "appr-ask-a1",
		ThreadID:  thA.ID,
		RunID:     runA.ID,
		Method:    "item/tool/requestUserInput",
		Summary:   `{"questions":[{"id":"q1","header":"范围","question":"需要修改哪些模块？","multiSelect":true,"isOther":true,"options":[{"label":"同步循环","description":"保持后台流式更新"},{"label":"提问工具","description":"注册 ask_user MCP"}]}]}`,
		Digest:    "dig-ask-a1",
		State:     "pending",
		ExpiresAt: now.Add(8 * time.Minute),
	}
	s.useSnapshot(thB.ID, domain.Snapshot{
		Projects: []domain.Project{proj},
		Threads:  []domain.Thread{thA, thB},
		Runs:     []domain.Run{runA},
		Timeline: []domain.Entry{
			{Seq: 1, ID: "b-u1", RunID: "run-b1", Kind: "user", Text: "Session B hello"},
			{Seq: 2, ID: "b-m1", RunID: "run-b1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "Session B reply"},
		},
		ExtraTimelines: map[string]domain.ThreadTimeline{
			thA.ID: {
				Entries: []domain.Entry{
					{Seq: 1, ID: "a-u1", RunID: runA.ID, Kind: "user", Text: runA.Input},
					{Seq: 2, ID: "a-t1", RunID: runA.ID, Kind: "tool", Title: "mcp__vortex__ask_user", Status: "inProgress", Text: `{"questions":[{"header":"范围","question":"需要修改哪些模块？"}]}`},
					{Seq: 3, ID: "a-m1", RunID: runA.ID, Kind: "assistant", Title: "AGY", Status: "inProgress", Text: bgText},
				},
			},
		},
		Approvals: []domain.Approval{askAppr},
	})
	tt.Frame()

	// While viewing Session B:
	// - Session A's history is ALREADY updated continuously in memory.
	// - Session A's pending approval is tracked for sidebar/badge indicators.
	// - Session B's chat view must NOT show Session A's ask card.
	vA := s.session(thA.ID)
	if !vA.timelineLoaded || len(vA.history) != 3 {
		t.Fatalf("expected background Session A timeline continuously synced (len=3), got loaded=%v len=%d", vA.timelineLoaded, len(vA.history))
	}
	if !s.threadHasPendingApproval(thA.ID) {
		t.Fatal("expected sidebar/status to know background Session A has a pending ask approval")
	}
	if len(s.threadApprovals(thB.ID)) != 0 || tt.HasText("需要修改哪些模块？") {
		t.Fatal("Session A's pending question card must not render inside Session B")
	}

	// Step 3: Switch BACK to Session A (WITHOUT waiting for another snapshot RPC!).
	// On the VERY FIRST FRAME, the background-streamed tail and interactive multi-select
	// question card must already be visible immediately (zero bulk-dump wait).
	s.selectThread(thA)
	tt.Frame()
	if !tt.HasText("BG_STREAM_LIVE_TAIL") {
		t.Fatalf("expected background-streamed text immediately on frame 0 after switching back to Session A, texts=%v", tt.Texts())
	}
	if !tt.HasText("需要修改哪些模块？") || !tt.HasText("多选") || !tt.HasText("同步循环") || !tt.HasText("提问工具") {
		t.Fatalf("expected multi-select interactive ask card immediately on switching back to Session A, texts=%v", tt.Texts())
	}
	if vA.snapStreamOnEnter {
		t.Fatal("expected snapStreamOnEnter to clear after first rendered frame so future tokens glide smoothly")
	}
	// Verify clicking BOTH multi-select options works cleanly.
	if err := tt.Click("同步循环"); err != nil {
		t.Fatalf("click first multi-select option failed: %v", err)
	}
	tt.Frame()
	if err := tt.Click("提问工具"); err != nil {
		t.Fatalf("click second multi-select option failed: %v", err)
	}
	tt.Frame()
}
