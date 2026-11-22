package ui

import (
	"os"
	"testing"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
)

func TestNebulaSidebarRunningToIdleTransition(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "nebula"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	thID := s.selected
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == thID {
			s.snapshot.Threads[i].Title = "扫描一下当前项目"
			s.snapshot.Threads[i].Branch = "main"
		}
	}
	s.snapshot.Runs = []domain.Run{{
		ID:        "sb-anim-run",
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-15 * time.Second),
		StartedAt: now.Add(-14 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "sba-in", RunID: "sb-anim-run", Kind: "input", Title: "User", Text: "扫描一下当前项目"},
		{Seq: 2, ID: "sba-rs", RunID: "sb-anim-run", Kind: "reasoning", Title: "Thinking", Status: "inProgress", Text: "正在扫描工作区目录结构"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(400 * time.Millisecond)

	if !tt.HasText("进行中 · 1") {
		t.Fatalf("expected live Nebula sidebar count '进行中 · 1', texts=%v", tt.Texts())
	}
	dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "nebula-sb-1-running", tt)
	}

	// Transition Running -> Completed: must animate smoothly across frames (not snap in 1 frame).
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = now
	v.history[1].Status = "completed"
	v.history = append(v.history, domain.Entry{
		Seq: 3, ID: "sba-asst", RunID: "sb-anim-run", Kind: "assistant", Title: "Codex", Status: "completed", Text: "扫描完成。",
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)

	if !tt.FramePending() {
		t.Fatal("expected Nebula sidebar Running -> Idle transition to keep animating at 90ms")
	}
	if dir != "" {
		saveSnapshot(t, dir, "nebula-sb-2-mid", tt)
	}

	// Settle after transition completes -> strictly 0 FPS.
	tt.Advance(600 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("expected Nebula sidebar transition to settle cleanly to 0 FPS")
	}
	if !tt.HasText("进行中 · 0") {
		t.Fatalf("expected settled Nebula sidebar count '进行中 · 0', texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "nebula-sb-3-settled", tt)
	}

	// Toggling 「仅看运行中」 must also animate smoothly and settle to 0 FPS.
	if err := tt.Click("仅看运行中"); err != nil {
		t.Fatalf("click 仅看运行中: %v", err)
	}
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected toggling 仅看运行中 to animate smoothly at 90ms")
	}
	tt.Advance(600 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("expected 仅看运行中 toggle to settle cleanly to 0 FPS")
	}
	if err := tt.Click("仅看运行中"); err != nil {
		t.Fatalf("uncheck 仅看运行中: %v", err)
	}
	tt.Frame()
	tt.Advance(600 * time.Millisecond)

	// Transition back Idle -> Running: must also animate smoothly.
	s.snapshot.Runs = append(s.snapshot.Runs, domain.Run{
		ID:        "sb-anim-run-2",
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now,
		StartedAt: now,
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected Nebula sidebar Idle -> Running transition to animate at 90ms")
	}
}

func TestLiveTraceCommandSwitchingSmoothMotion(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "nebula"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	thID := s.selected
	runID := "trace-motion-run"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-5 * time.Second),
		StartedAt: now.Add(-4 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "tm-in", RunID: runID, Kind: "input", Title: "User", Text: "提交并推送代码"},
		{Seq: 2, ID: "tm-rs", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress", StartedAt: now.Add(-3 * time.Second), Text: "Checking current workspace"},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(240 * time.Millisecond)
	if !tt.HasText("思考中") || !tt.HasText("Checking current workspace") || !tt.HasText("中断") {
		t.Fatalf("expected collapsed live work bar with 思考中 + heading + 中断, texts=%v", tt.Texts())
	}
	stop0, okStop0 := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop0 {
		t.Fatal("expected [Esc] 中断 button on live work bar")
	}

	// 1. Reasoning finishes and rapid consecutive commands arrive (rg -> git status --short).
	//    The live work bar stays collapsed (zero height jump, [Esc] 中断 never moves vertically)
	//    and morphs cleanly after its 320ms anti-strobe dwell.
	v.history[1].Status = "completed"
	v.history[1].EndedAt = tt.Now()
	v.history = append(v.history,
		domain.Entry{Seq: 3, ID: "tm-rg", RunID: runID, Kind: "tool", Title: `Shell · rg -n "traceRow" internal/ui`, Status: "completed (0)", StartedAt: tt.Now().Add(-500 * time.Millisecond), EndedAt: tt.Now(), Text: "a.go:1:x\n"},
		domain.Entry{Seq: 4, ID: "tm-g1", RunID: runID, Kind: "tool", Title: "Shell · git status --short", Status: "inProgress", StartedAt: tt.Now()},
	)
	tt.Frame()
	tt.Advance(360 * time.Millisecond)
	if !tt.HasText("正在查 git") || !tt.HasText("status --short") || !tt.HasText("2 步") {
		t.Fatalf("expected collapsed live bar to morph cleanly to git status --short (2 步), texts=%v", tt.Texts())
	}
	if tt.HasText("1 次搜索 · git 1") {
		t.Fatalf("intermediate explore group must remain collapsed by default during live run, texts=%v", tt.Texts())
	}
	stop1, _ := tt.AccessByRole(ui.RoleButton, "中断")
	if dy := stop1.Bounds.Y - stop0.Bounds.Y; dy < -1 || dy > 1 {
		t.Fatalf("expected zero vertical jump on live work bar across command switch: y0=%.1f y1=%.1f", stop0.Bounds.Y, stop1.Bounds.Y)
	}
	dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "trace-motion-1-collapsed", tt)
	}

	// 2. Complete git status -> during 100ms inter-command gap, live bar holds calmly without strobing to 思考中.
	v.history[3].Status = "completed (0)"
	v.history[3].EndedAt = tt.Now()
	tt.Frame()
	tt.Advance(100 * time.Millisecond)
	if !tt.HasText("status --short") {
		t.Fatalf("expected live bar dwell to hold status --short across 100ms inter-command gap, texts=%v", tt.Texts())
	}

	// 3. Start git diff 100ms later -> after 320ms dwell, bar smoothly transitions in-place to git diff --stat (3 步).
	v.history = append(v.history,
		domain.Entry{Seq: 5, ID: "tm-g2", RunID: runID, Kind: "tool", Title: "Shell · git diff --stat", Status: "inProgress", StartedAt: tt.Now()},
	)
	tt.Frame()
	tt.Advance(360 * time.Millisecond)
	if !tt.HasText("diff --stat") || !tt.HasText("3 步") {
		t.Fatalf("expected live bar to transition cleanly to git diff --stat (3 步), texts=%v", tt.Texts())
	}

	// 4. User clicks the live bar to expand intermediate live steps on demand, then collapses back.
	if err := tt.Click("正在查 git"); err != nil {
		t.Fatalf("click live work bar to expand: %v", err)
	}
	tt.Advance(240 * time.Millisecond)
	if !tt.HasText("1 次搜索 · git 2") {
		t.Fatalf("expected expanded live trace to reveal explore group on demand, texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "trace-motion-2-expanded", tt)
	}
	if err := tt.Click("正在工作"); err != nil {
		t.Fatalf("collapse live work bar: %v", err)
	}
	tt.Advance(240 * time.Millisecond)

	// 5. Complete git diff and wait > 320ms -> calm 思考中 + 中断 remains anchored.
	v.history[4].Status = "completed (0)"
	v.history[4].EndedAt = tt.Now()
	tt.Frame()
	tt.Advance(360 * time.Millisecond)
	if !tt.HasText("思考中") || !tt.HasText("中断") {
		t.Fatalf("expected calm 思考中 + 中断 after dwell elapses, texts=%v", tt.Texts())
	}

	// 6. Run completes -> work bar morphs in-place to settled receipt and settles strictly to 0 FPS.
	s.snapshot.Runs[0].State = domain.Completed
	s.snapshot.Runs[0].FinishedAt = tt.Now()
	v.history = append(v.history, domain.Entry{
		Seq: 6, ID: "tm-asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed", Text: "已核对改动。",
	})
	tt.Frame()
	tt.Advance(500 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("expected completed trace to settle strictly to 0 FPS")
	}
}
