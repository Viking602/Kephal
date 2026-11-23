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

func TestNebulaSidebarMacOSWordmarkFullyVisible(t *testing.T) {
	for _, tc := range []struct {
		name       string
		appearance string
		sidebarW   float32
		barLeft    float32
		barHeight  float32
	}{
		{name: "min-278-light", appearance: "light", sidebarW: sidebarMinWidth, barLeft: 70, barHeight: 42},
		{name: "min-278-dark", appearance: "dark", sidebarW: sidebarMinWidth, barLeft: 70, barHeight: 42},
		{name: "clamped-below-min", appearance: "light", sidebarW: 200, barLeft: 76, barHeight: 44},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = "nebula"
			s.prefs.Appearance = tc.appearance
			s.prefs.Language = "zh-CN"
			s.prefs.Sidebar = tc.sidebarW
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.snapshot.Approvals = nil

			tt := ui.NewTester(s.view, 1280, 820)
			tt.SetTitleBar(ui.TitleBar{Height: tc.barHeight, Left: tc.barLeft})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			if s.prefs.Sidebar < sidebarMinWidth {
				t.Fatalf("expected sidebar width to clamp to >= %.0f, got %.1f", sidebarMinWidth, s.prefs.Sidebar)
			}
			if !tt.HasText("Akivili") {
				t.Fatalf("expected full wordmark 'Akivili', texts=%v", tt.Texts())
			}
			wordBounds, okWord := tt.Find("Akivili")
			if !okWord {
				t.Fatal("expected bounds for 'Akivili' wordmark")
			}
			// Keep compact single-row header optically centered on macOS traffic-light axis (barHeight / 2).
			if wordBounds.X < tc.barLeft+24 {
				t.Fatalf("wordmark overlaps icon or traffic lights: x=%.1f barLeft=%.1f", wordBounds.X, tc.barLeft)
			}
			wordCenterY := wordBounds.Y + wordBounds.H/2
			axisY := tc.barHeight / 2
			if dy := wordCenterY - axisY; dy < -3 || dy > 3 {
				t.Fatalf("wordmark off traffic-light axis: centerY=%.1f axisY=%.1f bounds=%+v", wordCenterY, axisY, wordBounds)
			}
			if wordBounds.W < 36 {
				t.Fatalf("wordmark looks truncated: width=%.1f bounds=%+v", wordBounds.W, wordBounds)
			}
			backBtn, okBack := tt.AccessByRole(ui.RoleButton, "返回")
			if !okBack {
				t.Fatal("expected back nav button in sidebar card header")
			}
			if wordBounds.X+wordBounds.W > backBtn.Bounds.X {
				t.Fatalf("wordmark collides with nav back button: wordRight=%.1f backLeft=%.1f", wordBounds.X+wordBounds.W, backBtn.Bounds.X)
			}
			navCenterY := backBtn.Bounds.Y + backBtn.Bounds.H/2
			if dy := navCenterY - axisY; dy < -2 || dy > 2 {
				t.Fatalf("nav button off traffic-light axis: centerY=%.1f axisY=%.1f bounds=%+v", navCenterY, axisY, backBtn.Bounds)
			}
			// Simulate dragging the split divider further left and verify it stops cleanly at sidebarMinWidth.
			if tc.name == "min-278-light" {
				splitDiv, okDiv := tt.AccessByRole(ui.RoleSplitter, "")
				if okDiv {
					cx := splitDiv.Bounds.X + splitDiv.Bounds.W/2
					cy := splitDiv.Bounds.Y + splitDiv.Bounds.H/2
					tt.Press(cx, cy)
					tt.Move(cx-120, cy)
					tt.Release(cx-120, cy)
					tt.Frame()
					if s.prefs.Sidebar < sidebarMinWidth {
						t.Fatalf("dragging divider left must not shrink sidebar below %.0f, got %.1f", sidebarMinWidth, s.prefs.Sidebar)
					}
				}
			}
			if dir := os.Getenv("AKIVLI_MACOS_SIDEBAR_SNAPSHOT_DIR"); dir != "" {
				saveSnapshot(t, dir, "nebula-macos-v3-"+tc.name, tt)
			}
		})
	}
}

func TestAkiviliEscapeOrbitBrandAssetsAndHero(t *testing.T) {
	if len(akiviliMacDockIconPNG) < 1000 || string(akiviliMacDockIconPNG[:8]) != "\x89PNG\r\n\x1a\n" {
		t.Fatalf("expected valid embedded macOS Dock PNG icon, got %d bytes", len(akiviliMacDockIconPNG))
	}
	if len(akiviliWinAppIconPNG) < 1000 || string(akiviliWinAppIconPNG[:8]) != "\x89PNG\r\n\x1a\n" {
		t.Fatalf("expected valid embedded Windows/Linux PNG icon, got %d bytes", len(akiviliWinAppIconPNG))
	}
	if akivliBrandIcon == nil || akiviliSmallMarkDark == nil || akiviliSmallMarkLight == nil || akiviliMarkDark == nil || akiviliMarkLight == nil || akiviliMarkOnVivid == nil {
		t.Fatal("expected all Escape Orbit SVG brand marks to parse cleanly")
	}

	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = "nebula"
			s.prefs.Appearance = appearance
			s.prefs.Language = "zh-CN"
			s.composingNew = true
			s.probes = seedHUDProbes(time.Now())
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.snapshot.Approvals = nil

			tt := ui.NewTester(s.view, 1280, 820)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 76})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			if !tt.HasText("Akivili") {
				t.Fatalf("expected Akivili wordmark in %s mode", appearance)
			}
			if tt.HasText("已就绪") || tt.HasText("需登录") {
				t.Fatalf("home page should not display runtime readiness pills, texts=%v", tt.Texts())
			}
			if dir := os.Getenv("AKIVLI_BRAND_SNAPSHOT_DIR"); dir != "" {
				saveSnapshot(t, dir, "brand-hero-"+appearance, tt)
			}
		})
	}
}

func TestSettingsModalScalesWithWindowSize(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "nebula"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.openSettings(0, "")

	small := ui.NewTester(s.view, 1080, 720)
	small.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	small.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	small.Frame()
	smallEsc, okSmallEsc := small.Find("Esc")
	smallBack, okSmallBack := small.AccessByRole(ui.RoleButton, "返回工作台")
	if !okSmallEsc || !okSmallBack {
		t.Fatalf("expected Esc and back controls in small settings modal (esc=%v back=%v)", okSmallEsc, okSmallBack)
	}

	wide := ui.NewTester(s.view, 1920, 1080)
	wide.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	wide.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	wide.Frame()
	wideEsc, okWideEsc := wide.Find("Esc")
	wideBack, okWideBack := wide.AccessByRole(ui.RoleButton, "返回工作台")
	if !okWideEsc || !okWideBack {
		t.Fatalf("expected Esc and back controls in wide settings modal (esc=%v back=%v)", okWideEsc, okWideBack)
	}

	// Fluid modal expands smoothly with both window width and height (far past the old 1100x920 cap).
	if wideEsc.X <= smallEsc.X+700 {
		t.Fatalf("expected settings modal width to expand with window: smallEscX=%.1f wideEscX=%.1f", smallEsc.X, wideEsc.X)
	}
	if wideBack.Bounds.Y <= smallBack.Bounds.Y+280 {
		t.Fatalf("expected settings modal height to expand with window: smallBackY=%.1f wideBackY=%.1f", smallBack.Bounds.Y, wideBack.Bounds.Y)
	}
}

func TestHookEventsGroupedQuietlyWithInspectorPopover(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "nebula"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	thID := s.selected
	const runID = "hook-spam-run"
	s.snapshot.Runs = []domain.Run{{
		ID:         runID,
		ThreadID:   thID,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-6 * time.Second),
		StartedAt:  now.Add(-6 * time.Second),
		FinishedAt: now.Add(-1 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "hk-in", RunID: runID, Kind: "input", Title: "User", Text: "检查一下当前项目配置"},
		{Seq: 2, ID: "hk-1", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"sessionStart","durationMs":151}`},
		{Seq: 3, ID: "hk-2", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"sessionStart","durationMs":11}`},
		{Seq: 4, ID: "hk-3", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"sessionStart","durationMs":213}`},
		{Seq: 5, ID: "hk-4", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"userPromptSubmit","durationMs":60}`},
		{Seq: 6, ID: "hk-5", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"userPromptSubmit","durationMs":7}`},
		{Seq: 7, ID: "hk-6", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"userPromptSubmit","durationMs":99}`},
		{Seq: 8, ID: "hk-7", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"preToolUse","durationMs":9}`},
		{Seq: 9, ID: "hk-8", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"preToolUse","durationMs":9}`},
		{Seq: 10, ID: "hk-9", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"preToolUse","durationMs":8}`},
		{Seq: 11, ID: "hk-10", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"preToolUse","durationMs":8}`},
		{Seq: 12, ID: "hk-11", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"preToolUse","durationMs":8}`},
		{Seq: 13, ID: "hk-tool", RunID: runID, Kind: "tool", Title: "Shell · git status --short", Status: "completed (0)", StartedAt: now.Add(-4 * time.Second), EndedAt: now.Add(-3 * time.Second), Text: "M internal/ui/chat.go\n"},
		{Seq: 14, ID: "hk-12", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":25}`},
		{Seq: 15, ID: "hk-13", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":25}`},
		{Seq: 16, ID: "hk-14", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":27}`},
		{Seq: 17, ID: "hk-15", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":27}`},
		{Seq: 18, ID: "hk-16", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":27}`},
		{Seq: 19, ID: "hk-asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed", Text: "配置已核对完成，一切正常。"},
	}

	tt := ui.NewTester(s.view, 1240, 800)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Main timeline must NOT show raw spammy "Hook · preToolUse" rows.
	for _, forbidden := range []string{"Hook · sessionStart", "Hook · userPromptSubmit", "Hook · preToolUse", "Hook · postToolUse"} {
		if tt.HasText(forbidden) {
			t.Fatalf("main timeline must not spam raw hook row %q, texts=%v", forbidden, tt.Texts())
		}
	}
	hookBtn, okBtn := tt.AccessByRole(ui.RoleButton, "钩子 (16)")
	if !okBtn {
		t.Fatalf("expected compact turn hook inspector badge '钩子 (16)', texts=%v", tt.Texts())
	}

	dir := os.Getenv("AKIVLI_HOOK_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "hooks-1-collapsed-light", tt)
	}

	// Clicking the compact hook badge opens the grouped Hook Inspector popover (4 stages, not 16 lines).
	tt.ClickAt(hookBtn.Bounds.X+hookBtn.Bounds.W/2, hookBtn.Bounds.Y+hookBtn.Bounds.H/2)
	tt.Frame()
	for _, want := range []string{"钩子执行记录", "全部通过", "会话启动", "提交提示", "工具调用前", "工具调用后", "×3", "×5"} {
		if !tt.HasText(want) {
			t.Fatalf("hook inspector popover missing %q, texts=%v", want, tt.Texts())
		}
	}
	if dir != "" {
		saveSnapshot(t, dir, "hooks-2-popover-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "hooks-3-popover-dark", tt)
		s.prefs.Appearance = "light"
	}

	v.history = append(v.history, domain.Entry{
		Seq: 20, ID: "hk-unfinished", RunID: runID, Kind: "event", Title: "hook", Status: "inProgress",
		Text: `{"eventName":"stop","status":"running"}`,
	})
	tt.Frame()
	if !tt.HasText("未完成") || tt.HasText("全部通过") {
		t.Fatalf("a settled turn with an unfinished hook must report it as incomplete, texts=%v", tt.Texts())
	}

	// A failed/blocked hook must remain surfaced inline with clear error context.
	v.history = append(v.history, domain.Entry{
		Seq: 21, ID: "hk-fail", RunID: runID, Kind: "event", Title: "hook", Status: "failed",
		Text: `{"eventName":"preToolUse","durationMs":12,"message":"blocked rm -rf by guard hook"}`,
	})
	tt.Frame()
	if !tt.HasText("钩子拦截") || !tt.HasText("blocked rm -rf by guard hook") {
		t.Fatalf("expected failed hook to surface inline with reason, texts=%v", tt.Texts())
	}
}
