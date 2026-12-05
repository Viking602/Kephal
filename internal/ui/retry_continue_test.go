package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestFailedTurnShowsContinueAndRetryAndRetryDiagnostics(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	th := s.snapshot.Threads[0]
	now := time.Now()
	const runID = "run-net-fail"
	s.snapshot.Runs = []domain.Run{
		{
			ID:         runID,
			ThreadID:   th.ID,
			Kind:       "agent",
			State:      domain.Failed,
			Input:      "修复配额查询并构建最新版本",
			Detail:     "There was a network issue connecting to the server, please try again.",
			StartedAt:  now.Add(-12 * time.Second),
			FinishedAt: now.Add(-1 * time.Second),
		},
	}
	v := s.session(th.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: runID + "/input", RunID: runID, Kind: "input", Title: "User", Text: "修复配额查询并构建最新版本"},
		{Seq: 2, ID: runID + "/auto-retry-1", RunID: runID, Kind: "diagnostic", Title: "retry", Status: "completed", Text: `{"message":"Recovered on automatic retry (1/3)"}`},
		{Seq: 3, ID: runID + "/auto-retry-2", RunID: runID, Kind: "diagnostic", Title: "retry", Status: "failed", Text: `{"message":"Automatic retry failed (3/3): network issue"}`},
		{Seq: 4, ID: runID + "/result", RunID: runID, Kind: "result", Status: string(domain.Failed), Text: "There was a network issue connecting to the server, please try again."},
	}

	tt := ui.NewTester(s.view, 1220, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	for _, want := range []string{"连接服务器时出现网络问题，请重试", "继续", "重试", "复制诊断"} {
		if !tt.HasText(want) {
			t.Fatalf("expected failed UI to render %q, texts=%v", want, tt.Texts())
		}
	}

	// Expanding the settled failed work header reveals the retry diagnostics inside.
	if err := tt.Click("运行失败 11 秒"); err != nil {
		t.Fatalf("click failed work header failed: %v", err)
	}
	tt.Frame()
	for _, want := range []string{"重试已恢复", "自动重试失败"} {
		if !tt.HasText(want) {
			t.Fatalf("expected expanded failed turn to render %q, texts=%v", want, tt.Texts())
		}
	}

	// Clicking "继续" queues a continuation run immediately.
	if err := tt.Click("继续"); err != nil {
		t.Fatalf("click 继续 failed: %v", err)
	}
	tt.Frame()
	if len(s.snapshot.Runs) < 2 || s.snapshot.Runs[0].Input != "继续" {
		t.Fatalf("expected clicking 继续 to enqueue continuation run, runs=%+v", s.snapshot.Runs)
	}

	// Clicking "重试" re-sends the failed run's original prompt.
	if err := tt.Click("重试"); err != nil {
		t.Fatalf("click 重试 failed: %v", err)
	}
	tt.Frame()
	if len(s.snapshot.Runs) < 3 || s.snapshot.Runs[0].Input != "修复配额查询并构建最新版本" {
		t.Fatalf("expected clicking 重试 to enqueue original prompt, runs=%+v", s.snapshot.Runs)
	}
}

func TestStaleInProgressRetryShowsRecoveredAfterSubsequentProgress(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	th := s.snapshot.Threads[0]
	now := time.Now()
	const runID = "run-dim-recovered"
	s.snapshot.Runs = []domain.Run{
		{
			ID:        runID,
			ThreadID:  th.ID,
			Kind:      "agent",
			State:     domain.Running,
			Input:     "检查 hero 名称构造",
			StartedAt: now.Add(-30 * time.Second),
		},
	}
	v := s.session(th.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: runID + "/input", RunID: runID, Kind: "input", Title: "User", Text: "检查 hero 名称构造"},
		{Seq: 2, ID: runID + "/t1", RunID: runID, Kind: "tool", Title: "Read · hero.go", Status: "completed", Text: "ok", StartedAt: now.Add(-28 * time.Second), EndedAt: now.Add(-20 * time.Second)},
		// Simulates a Dim/Codex retry entry whose raw status was left as inProgress/warning even though execution resumed.
		{Seq: 3, ID: runID + "/dim-retry-req-1", RunID: runID, Kind: "event", Title: "retry", Status: "inProgress", Text: `{"attempt":1,"maxAttempts":3,"message":"invalid response data: Strict stream: the stream ended without a response.completed"}`},
		{Seq: 4, ID: runID + "/t2", RunID: runID, Kind: "tool", Title: "Read · builder.go", Status: "completed", Text: "ok", StartedAt: now.Add(-15 * time.Second), EndedAt: now.Add(-5 * time.Second)},
		{Seq: 5, ID: runID + "/think", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed", Text: "Inspecting hero name construction"},
	}

	tt := ui.NewTester(s.view, 1220, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if tt.HasText("自动重试中") {
		t.Fatalf("recovered retry entry must not stay as 自动重试中 after subsequent tool/reasoning progress: %v", tt.Texts())
	}
	if !tt.HasText("重试已恢复") {
		t.Fatalf("expected recovered retry entry to render 重试已恢复, texts=%v", tt.Texts())
	}
}
