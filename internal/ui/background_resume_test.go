package ui

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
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
		Projects: []domain.Project{{ID: "proj-1", Name: "Kephal", Path: `C:\repo`}},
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

	tt, c := newTesterWithContext(s.view, 1280, 820, ui.TesterOptions{Now: now})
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
	c.Post(func() { s.useSnapshot("th-bg", bgSnap) })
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
	c.Post(func() { s.useSnapshot("th-bg", doneSnap) })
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
	if tt.FrameRequested() {
		t.Fatal("restored completed turn must settle to 0 FPS without replaying stale animations")
	}

	// Verify unfocused occluded return-to-focus (Windows covered behind maximized window:
	// SetWindowActive(false), not minimized) also snaps cleanly without catch-up replay.
	run2Start := now.Add(20 * time.Second)
	c.Post(func() {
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
	})
	tt.Frame()
	tt.SetWindowActive(false)
	tt.Frame()
	unfocusedBody := "Start " + strings.Repeat("后台未获焦窗口被其他全屏应用遮挡期间生成的文本内容。", 40) + " UNFOCUSED_TAIL_OK"
	c.Post(func() {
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
	c.Post(func() {
		s.lastViewFrameAt = s.lastViewFrameAt.Add(-1200 * time.Millisecond)
		s.lastViewWallAt = s.lastViewWallAt.Add(-1200 * time.Millisecond)
	})
	tt.Frame()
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
	proj := domain.Project{ID: "proj-1", Name: "Kephal", Path: "/repo"}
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
	tt, c := newTesterWithContext(s.view, 1280, 840, ui.TesterOptions{Now: now})
	tt.Frame()
	tt.Advance(180 * time.Millisecond)

	// Step 2: Switch to Session B while Session A keeps running in the background.
	c.Post(func() { s.selectThread(thB) })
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
	c.Post(func() {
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
						{Seq: 2, ID: "a-t1", RunID: runA.ID, Kind: "tool", Title: "mcp__kephal__ask_user", Status: "inProgress", Text: `{"questions":[{"header":"范围","question":"需要修改哪些模块？"}]}`},
						{Seq: 3, ID: "a-m1", RunID: runA.ID, Kind: "assistant", Title: "AGY", Status: "inProgress", Text: bgText},
					},
				},
			},
			Approvals: []domain.Approval{askAppr},
		})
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
	c.Post(func() { s.selectThread(thA) })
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

func TestSessionSwitchShowsLatestAfterReadingHistory(t *testing.T) {
	s := demoDesktop()
	s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	s.snapshot.Runs, s.snapshot.Approvals = nil, nil
	a, b := s.snapshot.Threads[0], s.snapshot.Threads[1]
	for _, thread := range []domain.Thread{a, b} {
		v := s.session(thread.ID)
		v.history = nil
		for i := range 40 {
			id := fmt.Sprintf("%s message %02d", thread.ID, i)
			v.history = append(v.history, domain.Entry{Seq: int64(i + 1), ID: id, RunID: id, Kind: "input", Text: id})
		}
		v.timelineLoaded = true
		v.historyRevision++
		v.syncTimelineSignals("")
	}

	tt, c := newTesterWithContext(s.view, 1280, 840)
	assertPosition := func(thread domain.Thread, atEnd bool) {
		t.Helper()
		if s.selected != thread.ID {
			t.Fatalf("expected session %q selected, got %q", thread.ID, s.selected)
		}
		if got := !s.session(thread.ID).canScrollToBottom(); got != atEnd || tt.HasText(thread.ID+" message 39") != atEnd || tt.HasText(thread.ID+" message 00") == atEnd {
			t.Fatalf("session %q should show atEnd=%v, got %v; texts=%v", thread.ID, atEnd, got, tt.Texts())
		}
	}

	c.Post(func() { s.selectThread(a) })
	tt.Frame()
	c.Post(func() { s.session(a.ID).timelineScroll.ScrollTo(0, 0) })
	tt.Frame()
	assertPosition(a, false)

	c.Post(func() { s.selectThread(a) })
	tt.Frame()
	assertPosition(a, false)

	c.Post(func() { s.selectThread(b) })
	tt.Frame()
	assertPosition(b, true)
	c.Post(func() { s.session(b.ID).timelineScroll.ScrollTo(0, 0) })
	tt.Frame()
	assertPosition(b, false)

	c.Post(s.navBack)
	tt.Frame()
	assertPosition(a, true)
	c.Post(s.navForward)
	tt.Frame()
	assertPosition(b, true)
}

func TestMinimizeRestoreKeepsConversationScrollPosition(t *testing.T) {
	for _, tc := range []struct {
		name             string
		readHistory      bool
		queuedBefore     bool
		appendHidden     bool
		resizeBeforeHide bool
	}{
		{name: "at-latest"},
		{name: "already-queued", queuedBefore: true},
		{name: "new-output-and-queue", appendHidden: true, resizeBeforeHide: true},
		{name: "reading-history", readHistory: true, appendHidden: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
			s.sessions = nil
			snap := domain.Snapshot{Projects: s.snapshot.Projects, Threads: s.snapshot.Threads}
			for i := 0; i < 36; i++ {
				id := fmt.Sprintf("message-%02d", i)
				snap.Timeline = append(snap.Timeline, domain.Entry{Seq: int64(i + 1), ID: id, RunID: id, Kind: "input", Text: id})
			}
			queue := []domain.Run{
				{ID: "queued-1", ThreadID: s.selected, Kind: "agent", State: domain.Queued, Input: "First queued message"},
				{ID: "queued-2", ThreadID: s.selected, Kind: "agent", State: domain.Queued, Input: "Second queued message"},
			}
			if tc.queuedBefore {
				snap.Runs = queue
			}
			s.useSnapshot(s.selected, snap)
			v := s.session(s.selected)
			tt, c := newTesterWithContext(s.view, 1120, 740)
			tt.Frame()
			settleTesterFrames(tt, time.Second)
			var historyY float32
			if tc.readHistory {
				c.Post(func() { v.timelineScroll.ScrollTo(0, 0) })
				tt.Frame()
				viewport, ok := tt.Find(s.tr("Conversation"))
				if !ok {
					t.Fatal("conversation is missing before minimize")
				}
				foundHistory := false
				for i := 0; i < 30; i++ {
					if r, found := tt.Find("message-10"); found && r.Y >= viewport.Y && r.Y < viewport.Y+viewport.H/2 {
						historyY = r.Y
						foundHistory = true
						break
					}
					tt.Scroll(viewport.Center(), 0, 120)
				}
				if !foundHistory {
					t.Fatal("could not scroll to the history row before minimize")
				}
			}
			assertPosition := func(phase string, atLatest bool) {
				t.Helper()
				scroll := v.timelineScroll
				if scroll == nil || scroll.MaxY() <= 0 {
					t.Fatalf("%s: expected a scrollable conversation", phase)
				}
				if end, jump := !v.canScrollToBottom(), tt.HasText(s.tr("Scroll to bottom")); end != atLatest || jump == atLatest {
					t.Fatalf("%s: atEnd=%v jump=%v, want atEnd=%v; offset %.1f of %.1f", phase, end, jump, atLatest, scroll.Y(), scroll.MaxY())
				}
				if atLatest {
					if gap := scroll.MaxY() - scroll.Y(); gap > 1 {
						t.Fatalf("%s: %.1f pixels short of the latest message", phase, gap)
					}
					return
				}
				if r, ok := tt.Find("message-10"); !ok || absF32(r.Y-historyY) > 1 {
					t.Fatalf("%s: history row at %.1f (found %v), want %.1f", phase, r.Y, ok, historyY)
				}
			}
			assertPosition("before minimizing", !tc.readHistory)
			tt.SetWindowActive(false)
			if !tc.resizeBeforeHide {
				tt.SetWindowHidden(true)
			}
			tt.Resize(1, 1)
			if tc.resizeBeforeHide {
				tt.SetWindowHidden(true)
			}
			if tc.appendHidden {
				snap.Timeline = append(snap.Timeline, domain.Entry{Seq: 37, ID: "tail", RunID: "message-35", Kind: "assistant", Status: "completed", Text: strings.Repeat("Background output.\n\n", 40)})
				snap.Runs = queue
				c.Post(func() { s.useSnapshot(s.selected, snap) })
			}
			tt.Frame()
			tt.Advance(time.Second)
			tt.Resize(1120, 740)
			c.Post(s.onWindowRestored)
			tt.SetWindowHidden(false)
			assertPosition("first visible frame", !tc.readHistory)
			tt.SetWindowActive(true)
			for i := 0; i < 20; i++ {
				tt.Frame()
				assertPosition("restored", !tc.readHistory)
			}
			if tc.readHistory {
				if err := tt.Click(fmt.Sprintf("%s · %d %s", s.tr("Scroll to bottom"), len(queue), s.tr("queued short"))); err != nil {
					t.Fatal(err)
				}
				settleTesterFrames(tt, time.Second)
				assertPosition("jumped to latest", true)
			}
		})
	}
}

func TestFollowSkipsDraftEventsAndReadsTheNextOutput(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			var params app.EventsParams
			if err := json.Unmarshal(req.Params, &params); err != nil {
				return nil, err
			}
			if params.After == 4 {
				return []domain.Event{{Seq: 5, ThreadID: "visible", Kind: "DraftSaved"}}, nil
			}
			if params.After == 5 {
				return []domain.Event{
					{Seq: 6, ThreadID: "draft-only", Kind: "DraftSaved"},
					{Seq: 7, ThreadID: "streaming", Kind: "TextDelta"},
				}, nil
			}
			return nil, domain.ErrInvalid
		})
	}()
	s := &desktop{ctx: ctx, client: ipc.Client{DataDir: dir}, changes: make(chan struct{}, 1)}
	s.target.Store("visible")
	ok, changed, _ := s.follow("visible", 4, 4, time.Time{})
	if !ok || len(changed) != 1 || changed[0] != "streaming" {
		t.Fatalf("expected the next real timeline change after a draft save, got ok=%v threads=%v", ok, changed)
	}
}

func TestUserInputCardStepByStepNextAndFinalSubmit(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	submittedCh := make(chan app.ApprovalParams, 4)
	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method == "approval.decide" {
				var p app.ApprovalParams
				if err := json.Unmarshal(req.Params, &p); err != nil {
					return nil, err
				}
				submittedCh <- p
			}
			return map[string]any{"ok": true}, nil
		})
	}()

	now := time.Now().UTC()
	writes := make(chan func(context.Context), 8)
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case fn := <-writes:
				fn(ctx)
			}
		}
	}()

	s := &desktop{
		ctx:             ctx,
		client:          ipc.Client{DataDir: dir},
		writes:          writes,
		connected:       true,
		selected:        "th-wizard",
		project:         "proj-wizard",
		sessions:        make(map[string]*sessionView),
		panels:          make(map[string]*panelView),
		collapsed:       make(map[string]bool),
		runtimeSettings: domain.DefaultRuntimeSettings(),
		prefs: prefs{
			Language:     "zh-Hans",
			Appearance:   "dark",
			Theme:        "nebula-dark",
			Sidebar:      sidebarDefaultWidth,
			ReduceMotion: true,
		},
	}

	proj := domain.Project{ID: "proj-wizard", Name: "Kephal", Path: "/tmp/kephal"}
	th := domain.Thread{ID: "th-wizard", ProjectID: proj.ID, Title: "多题分步提问", Runtime: "agy"}
	run := domain.Run{ID: "run-w1", ThreadID: th.ID, Kind: "agent", Input: "帮我确认配置", State: domain.Running, CreatedAt: now, StartedAt: now}
	summary := `{"questions":[` +
		`{"id":"q1","header":"范围","question":"第一步：选择集成范围","options":[{"label":"完整集成","description":"SDK + Daemon + UI + CLI"},{"label":"仅 SDK","description":"只集成核心库"}]},` +
		`{"id":"q2","header":"能力","question":"第二步：需要启用哪些特性","multiSelect":true,"options":[{"label":"端到端加密","description":"P-256 + AES-256-GCM"},{"label":"扫码配对","description":"SPAKE2 短码与二维码"},{"label":"反向代理","description":"本地 HTTP 代理"}]},` +
		`{"id":"q3","header":"中继","question":"第三步：默认中继地址策略","options":[{"label":"默认留空","description":"由用户在设置中填写"},{"label":"预设自建地址","description":"内置默认地址"}]}` +
		`]}`
	appr := domain.Approval{
		ID:        "appr-wizard-1",
		ThreadID:  th.ID,
		RunID:     run.ID,
		Method:    "item/tool/requestUserInput",
		Summary:   summary,
		Digest:    "dig-wizard-1",
		State:     "pending",
		ExpiresAt: now.Add(8 * time.Minute),
	}

	s.useSnapshot(th.ID, domain.Snapshot{
		Projects: []domain.Project{proj},
		Threads:  []domain.Thread{th},
		Runs:     []domain.Run{run},
		Timeline: []domain.Entry{
			{Seq: 1, ID: "w-u1", RunID: run.ID, Kind: "user", Text: run.Input},
		},
		Approvals: []domain.Approval{appr},
	})

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Step 1: ONLY Question 1 is visible; Question 2 & 3 must NOT be rendered at once.
	if !tt.HasText("第一步：选择集成范围") || !tt.HasText("1 / 3") || !tt.HasText("下一题") {
		t.Fatalf("expected step 1 question with 1 / 3 and 下一题, texts=%v", tt.Texts())
	}
	if tt.HasText("第二步：需要启用哪些特性") || tt.HasText("第三步：默认中继地址策略") {
		t.Fatalf("must only show one question at a time, got texts=%v", tt.Texts())
	}
	if tt.HasText("提交回答") || tt.HasText("上一题") {
		t.Fatalf("step 1 must not show 提交回答 or 上一题, texts=%v", tt.Texts())
	}

	// Clicking disabled 下一题 before answering Q1 must keep us on Step 1.
	_ = tt.Click("下一题")
	tt.Frame()
	if !tt.HasText("第一步：选择集成范围") || tt.HasText("第二步：需要启用哪些特性") {
		t.Fatalf("disabled 下一题 should not advance before Q1 is answered, texts=%v", tt.Texts())
	}

	// Answer Q1 and click 下一题 -> switches cleanly to Step 2.
	if err := tt.Click("完整集成"); err != nil {
		t.Fatalf("click Q1 option failed: %v", err)
	}
	tt.Frame()
	if err := tt.Click("下一题"); err != nil {
		t.Fatalf("click 下一题 from Q1 failed: %v", err)
	}
	tt.Frame()

	if !tt.HasText("第二步：需要启用哪些特性") || !tt.HasText("2 / 3") || !tt.HasText("上一题") || !tt.HasText("下一题") {
		t.Fatalf("expected step 2 question with 2 / 3, 上一题, 下一题, texts=%v", tt.Texts())
	}
	if tt.HasText("第一步：选择集成范围") || tt.HasText("第三步：默认中继地址策略") || tt.HasText("提交回答") {
		t.Fatalf("step 2 must hide Q1, Q3, and 提交回答, texts=%v", tt.Texts())
	}

	// Answer Q2 (multi-select two options).
	if err := tt.Click("端到端加密"); err != nil {
		t.Fatalf("click Q2 option 1 failed: %v", err)
	}
	tt.Frame()
	if err := tt.Click("扫码配对"); err != nil {
		t.Fatalf("click Q2 option 2 failed: %v", err)
	}
	tt.Frame()

	// Test going back with 上一题 preserves Q1 and returning with 下一题 reaches Q2 & Q3.
	if err := tt.Click("上一题"); err != nil {
		t.Fatalf("click 上一题 failed: %v", err)
	}
	tt.Frame()
	if !tt.HasText("第一步：选择集成范围") || !tt.HasText("1 / 3") {
		t.Fatalf("expected 上一题 to return to Q1, texts=%v", tt.Texts())
	}
	if err := tt.Click("下一题"); err != nil {
		t.Fatalf("click 下一题 back to Q2 failed: %v", err)
	}
	tt.Frame()
	if err := tt.Click("下一题"); err != nil {
		t.Fatalf("click 下一题 to Q3 failed: %v", err)
	}
	tt.Frame()

	// Step 3 (final question): shows 提交回答 and 上一题, hides 下一题 and Q1/Q2.
	if !tt.HasText("第三步：默认中继地址策略") || !tt.HasText("3 / 3") || !tt.HasText("上一题") || !tt.HasText("提交回答") {
		t.Fatalf("expected step 3 final question with 3 / 3, 上一题, 提交回答, texts=%v", tt.Texts())
	}
	if tt.HasText("第一步：选择集成范围") || tt.HasText("第二步：需要启用哪些特性") || tt.HasText("下一题") {
		t.Fatalf("final step must hide Q1, Q2, and 下一题, texts=%v", tt.Texts())
	}

	// Clicking disabled 提交回答 before finishing Q3 must NOT submit!
	_ = tt.Click("提交回答")
	tt.Frame()
	select {
	case got := <-submittedCh:
		t.Fatalf("unexpected submission before final question was answered: %+v", got)
	case <-time.After(120 * time.Millisecond):
	}

	// Answer final question Q3 and click 提交回答 -> submits ALL 3 questions' answers!
	if err := tt.Click("默认留空"); err != nil {
		t.Fatalf("click Q3 option failed: %v", err)
	}
	tt.Frame()
	if err := tt.Click("提交回答"); err != nil {
		t.Fatalf("click 提交回答 failed: %v", err)
	}
	tt.Frame()

	select {
	case got := <-submittedCh:
		if got.ID != appr.ID || !strings.HasPrefix(got.Decision, "answer:") {
			t.Fatalf("unexpected approval decision: %+v", got)
		}
		var answers map[string][]string
		if err := json.Unmarshal([]byte(strings.TrimPrefix(got.Decision, "answer:")), &answers); err != nil {
			t.Fatalf("invalid answer JSON %q: %v", got.Decision, err)
		}
		if len(answers["q1"]) != 1 || answers["q1"][0] != "完整集成" {
			t.Fatalf("unexpected q1 answer: %+v", answers)
		}
		if len(answers["q2"]) != 2 || answers["q2"][0] != "端到端加密" || answers["q2"][1] != "扫码配对" {
			t.Fatalf("unexpected q2 multi-select answers: %+v", answers)
		}
		if len(answers["q3"]) != 1 || answers["q3"][0] != "默认留空" {
			t.Fatalf("unexpected q3 answer: %+v", answers)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for final approval.decide RPC submission")
	}
}
