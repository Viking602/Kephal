package ui

import (
	"os"
	"testing"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
)

func TestReasoningLiveAutoExpandAndSettledDisclosure(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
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
	v.history = []domain.Entry{
		{Seq: 1, ID: "th-in", RunID: runID, Kind: "input", Title: "User", Text: "排查思考过程为什么没有展示"},
		{Seq: 2, ID: "th-rs", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
			Text: "**检查 Codex reasoning summary 配置**\n模型默认 `default_reasoning_summary` 为 `none`，需要在 `turn/start` 显式传 `summary: detailed`。"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	for range 30 {
		tt.Advance(50 * time.Millisecond)
	}

	// 1. Live thinking must render collapsed by default into ONE unified live bar (no duplicate row,
	//    no duration on thinking, and no unasked auto-expanded body).
	thinkCount := 0
	headingCount := 0
	for _, txt := range tt.Texts() {
		if txt == "思考中" {
			thinkCount++
		}
		if txt == "检查 Codex reasoning summary 配置" {
			headingCount++
		}
	}
	if thinkCount != 1 || !tt.HasText("中断") {
		t.Fatalf("expected exactly 1 live '思考中' row with '中断' (got thinkCount=%d), texts=%v", thinkCount, tt.Texts())
	}
	if headingCount != 1 {
		t.Fatalf("expected live reasoning heading rendered once on live bar, got %d, texts=%v", headingCount, tt.Texts())
	}
	if tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected live reasoning body collapsed by default until user expands, got texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
		saveSnapshot(t, dir, "reasoning-live-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "reasoning-live-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
	}

	// 1b. Clicking the live work bar reveals the 1-line thought row STILL collapsed by default;
	//     user clicks the thought row itself to expand its body.
	if err := tt.Click("思考中"); err != nil {
		t.Fatalf("click live work bar to expand: %v", err)
	}
	tt.Frame()
	if !tt.HasText("正在工作") || !tt.HasText("检查 Codex reasoning summary 配置") {
		t.Fatalf("expected clicking live work bar to switch bar to '正在工作' and show collapsed thought row, got texts=%v", tt.Texts())
	}
	if tt.HasText("default_reasoning_summary") {
		t.Fatalf("live thought body must NOT auto-expand when opening the turn bar, got texts=%v", tt.Texts())
	}
	if err := tt.Click("检查 Codex reasoning summary 配置"); err != nil {
		t.Fatalf("click live thought row to expand body: %v", err)
	}
	tt.Frame()
	if !tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected clicking live thought row to reveal full thought body, got texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
		saveSnapshot(t, dir, "reasoning-live-expanded-light", tt)
	}
	// Collapse back before settling to verify settled default-collapsed state.
	if err := tt.Click("正在工作"); err != nil {
		t.Fatalf("collapse live work bar: %v", err)
	}
	delete(v.expanded, "th-rs/reasoning")
	tt.Frame()

	// 2. Once run settles with a final reply, work header indicates "思考", expanding the header
	//    reveals the 1-line collapsed thought (first line directly, no "已思考", no duration),
	//    and clicking the thought itself opens "已思考" + full body.
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = now
	v.history[1].Status = "completed"
	v.history[1].StartedAt = now.Add(-11 * time.Second)
	v.history[1].EndedAt = now.Add(-4 * time.Second)
	v.history = append(v.history, domain.Entry{
		Seq: 3, ID: "th-asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed",
		Text: "已定位原因并修复。",
	})
	tt.Frame()

	if !tt.HasText("思考") {
		t.Fatalf("expected settled work header to display '思考', got texts=%v", tt.Texts())
	}
	if tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected settled reasoning folded by default inside work header, got texts=%v", tt.Texts())
	}

	if err := tt.Click("已工作 11 秒"); err != nil {
		t.Fatalf("click settled work header: %v", err)
	}
	tt.Frame()
	if !tt.HasText("检查 Codex reasoning summary 配置") || tt.HasText("已思考") || tt.HasText("default_reasoning_summary") || tt.HasText("7.0s") {
		t.Fatalf("expected settled thought row to stay collapsed (first line only, no '已思考'/body/duration) when opening work header, got texts=%v", tt.Texts())
	}
	if err := tt.Click("检查 Codex reasoning summary 配置"); err != nil {
		t.Fatalf("click settled thought row to expand: %v", err)
	}
	tt.Frame()
	if !tt.HasText("已思考") || !tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected expanded settled thought to display '已思考' header + full body, got texts=%v", tt.Texts())
	}
	if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
		saveSnapshot(t, dir, "reasoning-settled-expanded-light", tt)
	}

	// 3. Collapsing the settled thought returns to first line directly (no "已思考", no duration).
	if err := tt.Click("已思考"); err != nil {
		t.Fatalf("collapse settled thought: %v", err)
	}
	tt.Frame()
	if !tt.HasText("检查 Codex reasoning summary 配置") || tt.HasText("已思考") || tt.HasText("7.0s") {
		t.Fatalf("expected collapsed settled thought to show first line directly without '已思考' or duration, got texts=%v", tt.Texts())
	}
}
