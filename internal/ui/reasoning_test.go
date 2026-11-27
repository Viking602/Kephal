package ui

import (
	"os"
	"testing"
	"time"

	"vortex/internal/domain"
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
	if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
		saveSnapshot(t, dir, "reasoning-live-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "reasoning-live-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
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
	if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
		saveSnapshot(t, dir, "reasoning-settled-expanded-light", tt)
	}

	// 3. Clicking the collapsed settled thought header expands its body on demand, and clicking again folds it back.
	if err := tt.Click("思考了 7 秒"); err != nil {
		t.Fatalf("expand settled thought: %v", err)
	}
	tt.Frame()
	if !tt.HasText("思考了 7 秒") || !tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected clicking collapsed settled thought to reveal full body, got texts=%v", tt.Texts())
	}
	if err := tt.Click("思考了 7 秒"); err != nil {
		t.Fatalf("collapse settled thought: %v", err)
	}
	tt.Frame()
	if !tt.HasText("思考了 7 秒") || !tt.HasText("检查 Codex reasoning summary 配置") || tt.HasText("default_reasoning_summary") {
		t.Fatalf("expected collapsed settled thought to keep '思考了 7 秒' + preview while hiding body, got texts=%v", tt.Texts())
	}
}
