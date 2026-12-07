package ui

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

func TestSidebarFilterAndSelectionScrollWithSessions(t *testing.T) {
	for _, theme := range []string{"spring-missive", "nebula"} {
		t.Run(theme, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = theme
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.snapshot.Runs = nil
			s.snapshot.Approvals = nil
			s.sidebarProjExpandedAll = map[string]bool{s.snapshot.Threads[0].ProjectID: true}
			for i := range 30 {
				thread := s.snapshot.Threads[0]
				thread.ID = fmt.Sprintf("scroll-thread-%d", i)
				s.snapshot.Threads = append(s.snapshot.Threads, thread)
			}

			tt := ui.NewTester(s.view, 1280, 820)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			filter, ok := tt.Find("仅看运行中")
			if !ok {
				t.Fatal("running filter missing at the top of the list")
			}
			selected := s.sidebarRowRects[s.selected]
			if selected.H == 0 || !s.sidebarGlideActive {
				t.Fatal("selected session highlight missing before scrolling")
			}
			tt.Scroll(ui.Point{X: filter.X + filter.W/2, Y: filter.Y + 80}, 0, 220)
			tt.Frame()
			offscreen := s.sidebarRowRects[s.selected]
			if offscreen.Y+offscreen.H >= filter.Y || selected.Y-offscreen.Y < 219 {
				t.Fatalf("highlight target did not follow the clipped row: before=%+v after=%+v", selected, offscreen)
			}
			if bounds, visible := tt.Find("仅看运行中"); visible && bounds.Y >= filter.Y {
				t.Fatal("running filter stayed at the top while the sessions scrolled")
			}
			tt.Scroll(ui.Point{X: filter.X + filter.W/2, Y: filter.Y + 80}, 0, -220)
			if bounds, visible := tt.Find("仅看运行中"); !visible || bounds.Y != filter.Y {
				t.Fatal("running filter did not return to its original position")
			}
		})
	}
}

func TestNebulaSidebarRunningToIdleTransition(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "nebula"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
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

	tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(400 * time.Millisecond)

	if !tt.HasText("进行中 · 1") {
		t.Fatalf("expected live Nebula sidebar count '进行中 · 1', texts=%v", tt.Texts())
	}

	// Transition Running -> Completed: must animate smoothly across frames (not snap in 1 frame).
	reasoning := v.history[1]
	reasoning.Status = "completed"
	viewContext.Post(func() {
		s.snapshot.Runs[0].State = domain.Completed
		s.snapshot.Runs[0].FinishedAt = now
		s.runsChanged()
		s.syncRunsSignals()
		mergeUITestHistory(v, "", reasoning, domain.Entry{
			Seq: 3, ID: "sba-asst", RunID: "sb-anim-run", Kind: "assistant", Title: "Codex", Status: "completed", Text: "扫描完成。",
		})
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)

	if !tt.FrameRequested() {
		t.Fatal("expected Nebula sidebar Running -> Idle transition to keep animating at 90ms")
	}

	// Settle after smooth ink reveal + fold transition completes -> strictly 0 FPS.
	tt.Advance(1600 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected Nebula sidebar transition to settle cleanly to 0 FPS")
	}
	if !tt.HasText("进行中 · 0") {
		t.Fatalf("expected settled Nebula sidebar count '进行中 · 0', texts=%v", tt.Texts())
	}

	// Toggling 「仅看运行中」 must also animate smoothly and settle to 0 FPS.
	if err := tt.Click("仅看运行中"); err != nil {
		t.Fatalf("click 仅看运行中: %v", err)
	}
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	if !tt.FrameRequested() {
		t.Fatal("expected toggling 仅看运行中 to animate smoothly at 90ms")
	}
	tt.Advance(600 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected 仅看运行中 toggle to settle cleanly to 0 FPS")
	}
	if err := tt.Click("仅看运行中"); err != nil {
		t.Fatalf("uncheck 仅看运行中: %v", err)
	}
	tt.Frame()
	tt.Advance(600 * time.Millisecond)

	// Transition back Idle -> Running: must also animate smoothly.
	viewContext.Post(func() {
		s.snapshot.Runs = append(s.snapshot.Runs, domain.Run{
			ID:        "sb-anim-run-2",
			ThreadID:  thID,
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now,
			StartedAt: now,
		})
		s.runsChanged()
		s.syncRunsSignals()
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	if !tt.FrameRequested() {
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
	s.snapshot.Runs = nil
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

	var viewContext *ui.Context
	tt := ui.NewTesterWith(func() {
		viewContext = ui.Current()
		s.view()
	}, 1280, 820, ui.TesterOptions{Now: now, Preferences: ui.Preferences{TextScale: 1}})
	tt.Frame()
	tt.Advance(240 * time.Millisecond)
	if !tt.HasText("思考中") || !tt.HasText("Checking current workspace") || !tt.HasText("中断") {
		t.Fatalf("expected collapsed live work bar with 思考中 + heading + 中断, texts=%v", tt.Texts())
	}
	stop0, okStop0 := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop0 {
		t.Fatal("expected [Esc] 中断 button on live work bar")
	}

	// 1. Reasoning finishes (staying visible inline!) and rapid consecutive commands arrive (rg -> git status --short).
	//    Tool steps fold cleanly below the reasoning block and morph after the 320ms anti-strobe dwell.
	reasoning := v.history[1]
	reasoning.Status = "completed"
	reasoning.EndedAt = viewContext.Now()
	viewContext.Post(func() {
		now := viewContext.Now()
		mergeUITestHistory(v, runID, reasoning,
			domain.Entry{Seq: 3, ID: "tm-rg", RunID: runID, Kind: "tool", Title: `Shell · rg -n "traceRow" internal/ui`, Status: "completed (0)", StartedAt: now.Add(-500 * time.Millisecond), EndedAt: now, Text: "a.go:1:x\n"},
			domain.Entry{Seq: 4, ID: "tm-g1", RunID: runID, Kind: "tool", Title: "Shell · git status --short", Status: "inProgress", StartedAt: now},
		)
	})
	tt.Frame()
	tt.Advance(360 * time.Millisecond)
	if !tt.HasText("Checking current workspace") {
		t.Fatalf("settled reasoning text must stay visible inline above tool bar, texts=%v", tt.Texts())
	}
	if !tt.HasText("正在查 git") || !tt.HasText("调用了 2 个工具") {
		t.Fatalf("expected collapsed live bar to morph cleanly to git summary (调用了 2 个工具), texts=%v", tt.Texts())
	}
	if tt.HasText("status --short") || tt.HasText("1 次搜索 · git 1") {
		t.Fatalf("collapsed live tool bar must hide raw commands and keep explore details folded, texts=%v", tt.Texts())
	}
	stop1, okStop1 := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop1 || stop1.Bounds.Y <= stop0.Bounds.Y {
		t.Fatalf("expected live tool bar [Esc] 中断 below visible reasoning row (y0=%.1f y1=%.1f)", stop0.Bounds.Y, stop1.Bounds.Y)
	}

	// 2. Complete git status -> during 100ms inter-command gap, live bar holds calmly without strobing to 思考中.
	status := v.history[3]
	status.Status = "completed (0)"
	status.EndedAt = viewContext.Now()
	viewContext.Post(func() { mergeUITestHistory(v, runID, status) })
	tt.Frame()
	tt.Advance(100 * time.Millisecond)
	if !tt.HasText("正在查 git") || !tt.HasText("调用了 2 个工具") {
		t.Fatalf("expected live bar dwell to hold across 100ms inter-command gap, texts=%v", tt.Texts())
	}

	// 3. Start git diff 100ms later -> after 320ms dwell, bar smoothly transitions in-place to 3 tools
	//    with ZERO vertical jump across the command switch!
	viewContext.Post(func() {
		mergeUITestHistory(v, runID, domain.Entry{
			Seq: 5, ID: "tm-g2", RunID: runID, Kind: "tool", Title: "Shell · git diff --stat", Status: "inProgress", StartedAt: viewContext.Now(),
		})
	})
	tt.Frame()
	tt.Advance(360 * time.Millisecond)
	if !tt.HasText("正在查 git") || !tt.HasText("调用了 3 个工具") || tt.HasText("diff --stat") {
		t.Fatalf("expected live bar to update cleanly to 调用了 3 个工具 without raw args, texts=%v", tt.Texts())
	}
	stop2, okStop2 := tt.AccessByRole(ui.RoleButton, "中断")
	if !okStop2 {
		t.Fatal("expected [Esc] 中断 on live tool bar after command switch")
	}
	if dy := stop2.Bounds.Y - stop1.Bounds.Y; dy < -1 || dy > 1 {
		t.Fatalf("expected zero vertical jump on live tool bar across command switch: y1=%.1f y2=%.1f", stop1.Bounds.Y, stop2.Bounds.Y)
	}

	// 4. User clicks the live bar to expand intermediate live steps smoothly on demand, then collapses back.
	if err := tt.Click("正在查 git"); err != nil {
		t.Fatalf("click live work bar to expand: %v", err)
	}
	tt.Frame()
	if len(v.disclosureAnims) == 0 {
		t.Fatal("expected clicking running live work bar to animate open via disclosureAnims")
	}
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("已对“traceRow”进行搜索") || !tt.HasText("git status --short") || !tt.HasText("git diff --stat") {
		t.Fatalf("expected expanded live trace to list all tools flat on demand, texts=%v", tt.Texts())
	}
	if err := tt.Click("正在工作"); err != nil {
		t.Fatalf("collapse live work bar: %v", err)
	}
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}

	// 5. Complete git diff: hold the tool verb during the 420ms anti-strobe dwell,
	// then flip to 思考中 in place without losing the tool count or stop control.
	diff := v.history[4]
	diff.Status = "completed (0)"
	diff.EndedAt = viewContext.Now()
	viewContext.Post(func() { mergeUITestHistory(v, runID, diff) })
	tt.Frame()
	tt.Advance(360 * time.Millisecond)
	if !tt.HasText("正在查 git") || !tt.HasText("调用了 3 个工具") {
		t.Fatalf("expected the work bar to hold its tool verb during the dwell, texts=%v", tt.Texts())
	}
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}
	if !tt.HasText("思考中") || tt.HasText("正在查 git") || !tt.HasText("调用了 3 个工具") {
		t.Fatalf("expected the work bar to flip to 思考中 and retain its tool count, texts=%v", tt.Texts())
	}
	stop3, okStop3 := tt.AccessByRole(ui.RoleButton, "中断")
	if dy := stop3.Bounds.Y - stop2.Bounds.Y; !okStop3 || dy < -1 || dy > 1 {
		t.Fatalf("expected 中断 to stay anchored after the dwell (present=%v y2=%.1f y3=%.1f)", okStop3, stop2.Bounds.Y, stop3.Bounds.Y)
	}

	// 6. Run completes -> work bar morphs in-place to settled receipt and settles strictly to 0 FPS.
	viewContext.Post(func() {
		s.snapshot.Runs[0].State = domain.Completed
		s.snapshot.Runs[0].FinishedAt = viewContext.Now()
		s.runsChanged()
		s.syncRunsSignals()
		mergeUITestHistory(v, "", domain.Entry{
			Seq: 6, ID: "tm-asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed", Text: "已核对改动。",
		})
	})
	tt.Frame()
	tt.Advance(1600 * time.Millisecond)
	if tt.FrameRequested() {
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
			if !tt.HasText("Kephal") {
				t.Fatalf("expected full wordmark 'Kephal', texts=%v", tt.Texts())
			}
			wordBounds, okWord := tt.Find("Kephal")
			if !okWord {
				t.Fatal("expected bounds for 'Kephal' wordmark")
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
			branchBtn, okBranch := tt.AccessByRole(ui.RoleButton, "切换 Git 分支")
			if !okBranch {
				t.Fatal("expected Git branch switcher capsule pill in floating topbar")
			}
			if wordBounds.X+wordBounds.W > branchBtn.Bounds.X {
				t.Fatalf("wordmark collides with Git branch switcher pill: wordRight=%.1f branchLeft=%.1f", wordBounds.X+wordBounds.W, branchBtn.Bounds.X)
			}
			branchCenterY := branchBtn.Bounds.Y + branchBtn.Bounds.H/2
			if dy := branchCenterY - axisY; dy < -2 || dy > 2 {
				t.Fatalf("branch pill off traffic-light axis: centerY=%.1f axisY=%.1f bounds=%+v", branchCenterY, axisY, branchBtn.Bounds)
			}
			// Simulate dragging the split divider further left and verify it stops cleanly at sidebarMinWidth.
			if tc.name == "min-278-light" {
				splitDiv, okDiv := tt.AccessByRole(ui.RoleSplitter, "")
				if okDiv {
					cx := splitDiv.Bounds.X + splitDiv.Bounds.W/2
					cy := splitDiv.Bounds.Y + splitDiv.Bounds.H/2
					tt.Press(ui.Point{X: cx, Y: cy}, 0)
					tt.MoveTo(ui.Point{X: cx - 120, Y: cy})
					tt.Release(ui.Point{X: cx - 120, Y: cy})
					tt.Frame()
					if s.prefs.Sidebar < sidebarMinWidth {
						t.Fatalf("dragging divider left must not shrink sidebar below %.0f, got %.1f", sidebarMinWidth, s.prefs.Sidebar)
					}
				}
			}
		})
	}
}

func TestKephalEscapeOrbitBrandAssetsAndHero(t *testing.T) {
	if len(kephalMacDockIconPNG) < 1000 || string(kephalMacDockIconPNG[:8]) != "\x89PNG\r\n\x1a\n" {
		t.Fatalf("expected valid embedded macOS Dock PNG icon, got %d bytes", len(kephalMacDockIconPNG))
	}
	if len(kephalWinAppIconPNG) < 1000 || string(kephalWinAppIconPNG[:8]) != "\x89PNG\r\n\x1a\n" {
		t.Fatalf("expected valid embedded Windows/Linux PNG icon, got %d bytes", len(kephalWinAppIconPNG))
	}
	if kephalBrandIcon == nil {
		t.Fatal("expected monochrome Kephal v6 SVG brand icon to parse cleanly")
	}

	// Verify OKLCH theme-adaptive Kephal v6 derivation achieves >= 3:1 contrast, parses cleanly,
	// and dynamically renders valid theme-specific macOS Dock & Windows/Linux PNG icons across
	// every theme preset in both Light and Dark modes.
	seenDockPNG := make(map[string]string)
	for _, pr := range themePresets {
		for _, dark := range []bool{false, true} {
			p := resolvePalette(pr.ID, dark, ui.Preferences{})
			acc := frostedOpaqueFallback(paletteBrandAccent(p))
			bg := paletteBrandSurface(p)
			tk := deriveKephalMarkTokens(acc, bg, dark)
			if cr := vxContrast(vxHexToRGB(tk.Mono), vxColorToRGB(bg)); cr < 2.95 {
				t.Fatalf("theme %s (dark=%v) derived mono %s has low contrast %.2f against %+v", pr.ID, dark, tk.Mono, cr, bg)
			}
			if kephalBrandSVGForPalette(p, false) == nil || kephalBrandSVGForPalette(p, true) == nil {
				t.Fatalf("theme %s (dark=%v) returned nil brand SVG", pr.ID, dark)
			}
			macPNG := kephalAppIconPNG(p, true)
			if len(macPNG) < 2000 || string(macPNG[:8]) != "\x89PNG\r\n\x1a\n" {
				t.Fatalf("theme %s (dark=%v) returned invalid dynamic macOS Dock PNG (%d bytes)", pr.ID, dark, len(macPNG))
			}
			winPNG := kephalAppIconPNG(p, false)
			if len(winPNG) < 1000 || string(winPNG[:8]) != "\x89PNG\r\n\x1a\n" {
				t.Fatalf("theme %s (dark=%v) returned invalid dynamic Windows/Linux PNG (%d bytes)", pr.ID, dark, len(winPNG))
			}
			mode := "light"
			if dark {
				mode = "dark"
			}
			key := pr.ID + "-" + mode
			seenDockPNG[key] = string(macPNG)
		}
	}
	if len(themePresets) != 3 {
		t.Fatalf("expected exactly 3 theme presets (FireFly, Nebula Glass, and Graphite), got %d: %+v", len(themePresets), themePresets)
	}
	if seenDockPNG["spring-missive-light"] == seenDockPNG["spring-missive-dark"] {
		t.Fatal("expected FireFly light and dark Dock icons to differ")
	}
	if seenDockPNG["spring-missive-light"] == seenDockPNG["nebula-light"] {
		t.Fatal("expected FireFly and Nebula Dock icons to differ")
	}
	if seenDockPNG["nebula-light"] == seenDockPNG["nebula-dark"] {
		t.Fatal("expected Nebula light and dark Dock icons to differ")
	}
	if seenDockPNG["graphite-light"] == seenDockPNG["graphite-dark"] {
		t.Fatal("expected Graphite light and dark Dock icons to differ")
	}
	if seenDockPNG["graphite-light"] == seenDockPNG["spring-missive-light"] {
		t.Fatal("expected Graphite and FireFly Dock icons to differ")
	}

	for _, tc := range []struct {
		name       string
		theme      string
		appearance string
	}{
		{name: "spring-light", theme: "spring-missive", appearance: "light"},
		{name: "spring-dark", theme: "spring-missive", appearance: "dark"},
		{name: "nebula-light", theme: "nebula", appearance: "light"},
		{name: "nebula-dark", theme: "nebula", appearance: "dark"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = tc.theme
			s.prefs.Appearance = tc.appearance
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

			if !tt.HasText("Kephal") {
				t.Fatalf("expected Kephal wordmark in %s", tc.name)
			}
			if tt.HasText("已就绪") || tt.HasText("需登录") {
				t.Fatalf("home page should not display runtime readiness pills, texts=%v", tt.Texts())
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

	tt := ui.NewTester(s.view, 1080, 720)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	smallEsc, okSmallEsc := tt.Find("Esc")
	smallBack, okSmallBack := tt.AccessByRole(ui.RoleButton, "返回工作台")
	if !okSmallEsc || !okSmallBack {
		t.Fatalf("expected Esc and back controls in small settings modal (esc=%v back=%v)", okSmallEsc, okSmallBack)
	}

	tt.Resize(1920, 1080)
	wideEsc, okWideEsc := tt.Find("Esc")
	wideBack, okWideBack := tt.AccessByRole(ui.RoleButton, "返回工作台")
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

	tt, viewContext := newUITesterWithContext(s.view, 1240, 800)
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

	// Clicking the compact hook badge opens the grouped Hook Inspector popover (4 stages, not 16 lines).
	tt.ClickAt(ui.Point{X: hookBtn.Bounds.X + hookBtn.Bounds.W/2, Y: hookBtn.Bounds.Y + hookBtn.Bounds.H/2})
	tt.Frame()
	for _, want := range []string{"钩子执行记录", "全部通过", "会话启动", "提交提示", "工具调用前", "工具调用后", "×3", "×5"} {
		if !tt.HasText(want) {
			t.Fatalf("hook inspector popover missing %q, texts=%v", want, tt.Texts())
		}
	}

	viewContext.Post(func() {
		mergeUITestHistory(v, "", domain.Entry{
			Seq: 20, ID: "hk-unfinished", RunID: runID, Kind: "event", Title: "hook", Status: "inProgress",
			Text: `{"eventName":"stop","status":"running"}`,
		})
	})
	tt.Frame()
	if !tt.HasText("未完成") || tt.HasText("全部通过") {
		t.Fatalf("a settled turn with an unfinished hook must report it as incomplete, texts=%v", tt.Texts())
	}

	// A hook process failure must remain visible without implying a tool denial.
	viewContext.Post(func() {
		mergeUITestHistory(v, "", domain.Entry{
			Seq: 21, ID: "hk-fail", RunID: runID, Kind: "event", Title: "hook", Status: "failed",
			Text: `{"eventName":"preToolUse","durationMs":12,"status":"failed","message":"hook exited with code 1"}`,
		})
	})
	tt.Frame()
	if !tt.HasText("钩子执行失败") || !tt.HasText("hook exited with code 1") || tt.HasText("钩子拦截") {
		t.Fatalf("expected hook failure with its exit code, texts=%v", tt.Texts())
	}

	viewContext.Post(func() {
		mergeUITestHistory(v, "", domain.Entry{
			Seq: 22, ID: "hk-blocked", RunID: runID, Kind: "event", Title: "hook", Status: "blocked",
			Text: `{"eventName":"preToolUse","durationMs":12,"message":"blocked rm -rf by guard hook"}`,
		})
	})
	tt.Frame()
	if !tt.HasText("钩子拦截") || !tt.HasText("blocked rm -rf by guard hook") {
		t.Fatalf("expected hook denial to surface inline with reason, texts=%v", tt.Texts())
	}
}

func TestSubagentContentFirstUnifiedNoDividerAndCleanPreview(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	thID := s.snapshot.Threads[0].ID
	s.selected = thID
	runID := "run-sub-redesign"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-82 * time.Second),
		StartedAt: now.Add(-82 * time.Second),
	}}

	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "sr-in", RunID: runID, Kind: "input", Title: "User", Text: "审查设置弹窗和 Hook 收纳改动，重点看焦点隔离与渲染边界。"},
		{Seq: 2, ID: "sr-r1", RunID: runID, Kind: "tool", Title: "Read", Status: "completed", StartedAt: now.Add(-80 * time.Second), EndedAt: now.Add(-79 * time.Second), Text: `{"file_path":"internal/ui/settings.go"}`},
		{Seq: 3, ID: "sr-hk1", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":14}`},
		{Seq: 4, ID: "sr-g1", RunID: runID, Kind: "tool", Title: "Grep", Status: "completed", StartedAt: now.Add(-78 * time.Second), EndedAt: now.Add(-77 * time.Second), Text: `{"pattern":"TestSettingsModal|\\.Modal\\(\\)","path":"internal/ui"}`},
		// 5 parallel Codex subagents with interleaved preToolUse/postToolUse hooks — must coalesce into ONE group!
		{
			Seq: 5, ID: "sr-sub1", RunID: runID, Kind: "tool", Title: "collab:subAgent", Status: "completed",
			StartedAt: now.Add(-77 * time.Second), EndedAt: now.Add(-2 * time.Second),
			Text: `{"provider":"codex","tool":"subAgent","agentPath":"/root/assumption_review","role":"assumption_review","nickname":"Feynman","model":"gpt-6.2-sol","reasoningEffort":"max","_stepCount":33,"output":"阻断项 Settings 改成覆盖层后，聊天区仍在后台运行，遮罩缺少 MyGo 的 .Modal()。[settings.go](/Users/viking/GolandProjects/Akivili/internal/ui/settings.go:134)"}`,
		},
		{Seq: 6, ID: "sr-hk2", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"preToolUse","durationMs":8}`},
		{
			Seq: 7, ID: "sr-sub2", RunID: runID, Kind: "tool", Title: "collab:subAgent", Status: "completed",
			StartedAt: now.Add(-65 * time.Second), EndedAt: now.Add(-3 * time.Second),
			Text: `{"provider":"codex","tool":"subAgent","agentPath":"/root/composition_review","role":"composition_review","nickname":"Russell","model":"gpt-6.2-sol","reasoningEffort":"max","_stepCount":26,"output":"Two concrete issues in the frozen candidate: modal focus scoping and backdrop corner clipping."}`,
		},
		{Seq: 8, ID: "sr-hk3", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":19}`},
		{
			Seq: 9, ID: "sr-sub3", RunID: runID, Kind: "tool", Title: "collab:subAgent", Status: "inProgress",
			StartedAt: now.Add(-55 * time.Second),
			Text:      `{"provider":"codex","tool":"subAgent","agentPath":"/root/state_review","role":"state_review","model":"gpt-6.2-sol","reasoningEffort":"max","_stepCount":14,"_steps":[{"tool":"Read","target":"internal/ui/layout.go"}]}`,
		},
		{Seq: 10, ID: "sr-hk4", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":11}`},
		{
			Seq: 11, ID: "sr-sub4", RunID: runID, Kind: "tool", Title: "collab:subAgent", Status: "inProgress",
			StartedAt: now.Add(-47 * time.Second),
			Text:      `{"provider":"codex","tool":"subAgent","agentPath":"/root/scale_review","role":"scale_review","model":"gpt-6.2-sol","reasoningEffort":"max"}`,
		},
		{Seq: 12, ID: "sr-hk5", RunID: runID, Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"postToolUse","durationMs":12}`},
		{
			Seq: 13, ID: "sr-sub5", RunID: runID, Kind: "tool", Title: "collab:subAgent", Status: "completed",
			StartedAt: now.Add(-40 * time.Second), EndedAt: now.Add(-8 * time.Second),
			Text: `{"provider":"codex","tool":"subAgent","agentPath":"/root/path_review","role":"path_review","nickname":"Arendt","model":"gpt-6.2-sol","reasoningEffort":"max","_stepCount":7,"output":"No high-severity security blocker found. [runtime_events.go](/tmp/akivili-source-check-una2v1au/source/internal/ui/runtime_ev..."}`,
		},
		{Seq: 14, ID: "sr-test", RunID: runID, Kind: "tool", Title: "Bash", Status: "inProgress", StartedAt: now.Add(-4 * time.Second), Text: `{"command":"go test ./internal/ui -run TestSettings"}`},
		{Seq: 15, ID: "sr-asst", RunID: runID, Kind: "assistant", Title: "Codex", Status: "completed", Text: "正在汇总多视角审查结论：已确认设置弹窗遮罩需要补充 `.Modal()` 焦点隔离，其余回归用例正在验证中。"},
	}

	// 1. Structural assertions: hooks did not fragment subagents, subagents stay inside work-hdr, and zero top-level subagent spam.
	rows := s.buildTimelineRows(thID, v.history)
	var hdr *timelineRow
	for i := range rows {
		if rows[i].kind == timelineRowSubagentGroup {
			t.Fatalf("subagent group must stay folded inside work-hdr, never at top level")
		}
		if rows[i].kind == timelineRowWorkHeader && rows[i].runID == runID && len(rows[i].folded) > 0 {
			hdr = &rows[i]
		}
	}
	if hdr == nil {
		t.Fatal("missing work-hdr for live subagent turn")
	}
	subGroups := 0
	for _, f := range hdr.folded {
		if f.kind == timelineRowSubagentGroup {
			subGroups++
			if len(f.tools) != 5 {
				t.Fatalf("expected all 5 hook-interleaved subagents merged into 1 group, got group size %d", len(f.tools))
			}
		}
	}
	if subGroups != 1 {
		t.Fatalf("expected exactly 1 coalesced subagent group inside folded trace, got %d", subGroups)
	}

	// 2. Content-first collapsed state: main reply (正文) is immediately visible; subagents are NOT dumped inline.
	tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if !tt.HasText("正在汇总多视角审查结论") {
		t.Fatalf("main conversation prose (正文) must be immediately visible in collapsed state, texts=%v", tt.Texts())
	}
	if !tt.HasText("5 个子智能体") {
		t.Fatalf("expected compact '5 个子智能体' chip on work bar, texts=%v", tt.Texts())
	}
	if tt.HasText("Feynman") || tt.HasText("Arendt") {
		t.Fatal("subagent rows must stay folded by default so main prose comes first")
	}

	// 3. Expanded state: unified trace with ZERO divider row, deduplicated names, zero /root/ noise, zero raw markdown URLs.
	viewContext.Post(func() { v.setExpanded(workSegmentKey(runID, 0), true) })
	tt.Frame()

	for _, lr := range s.timelineListRows(thID, v) {
		if strings.HasSuffix(lr.key, "/divider") {
			t.Fatalf("expanded work trace must not insert a dividing line row: %q", lr.key)
		}
	}
	for _, want := range []string{"5 个子智能体", "Feynman", "assumption_review", "Russell", "state_review", "scale_review", "Arendt", "settings.go", "正在汇总多视角审查结论"} {
		if !tt.HasText(want) {
			t.Fatalf("expanded subagent group missing %q, texts=%v", want, tt.Texts())
		}
	}
	for _, forbidden := range []string{"/root/assumption_review", "/root/scale_review", "/root/path_review", "(/Users/viking", "(/tmp/akivili", "查看会话"} {
		if tt.HasText(forbidden) {
			t.Fatalf("expanded subagent row must not leak noisy text %q, texts=%v", forbidden, tt.Texts())
		}
	}

	// 4. Clicking a compact subagent row opens the dedicated right-side subagentPanel with full model & markdown details.
	if err := tt.Click("Feynman"); err != nil {
		t.Fatalf("clicking Feynman row failed: %v", err)
	}
	tt.Frame()
	if !s.subagentPanelOpen || s.selectedSubagentID != "sr-sub1" {
		t.Fatalf("expected side panel open for sr-sub1, open=%v sel=%q", s.subagentPanelOpen, s.selectedSubagentID)
	}
	if !tt.HasText("gpt-6.2-sol · max") || !tt.HasText("1/5") {
		t.Fatalf("expected clean metadata & pager inside floating subagent side panel, texts=%v", tt.Texts())
	}
	for _, panelNoise := range []string{"任务提示已由运行时省略或加密", "同 agent", "由 Codex 委派 → Codex 执行"} {
		if tt.HasText(panelNoise) {
			t.Fatalf("redesigned subagent side panel must not render low-signal noise %q, texts=%v", panelNoise, tt.Texts())
		}
	}
}

func TestRepeatedInterruptContinueStopNoDuplicateDividers(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	thID := s.snapshot.Threads[0].ID
	s.selected = thID
	s.snapshot.Runs = []domain.Run{
		{ID: "run-stop-1", ThreadID: thID, Kind: "agent", State: domain.Interrupted, StartedAt: now.Add(-60 * time.Second), FinishedAt: now.Add(-18 * time.Second)},
		{ID: "run-stop-2", ThreadID: thID, Kind: "agent", State: domain.Interrupted, StartedAt: now.Add(-12 * time.Second), FinishedAt: now.Add(-8 * time.Second)},
	}

	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "st1/in", RunID: "run-stop-1", Kind: "input", Title: "User", Text: "帮我跑完测试并提交代码"},
		{Seq: 2, ID: "st1/t1", RunID: "run-stop-1", Kind: "tool", Title: "File changes", Status: "completed", Text: "internal/ui/runtime_events.go\n@@ -1,2 +1,4 @@\n-old\n+new1\n+new2\n"},
		{Seq: 3, ID: "st1/t2", RunID: "run-stop-1", Kind: "tool", Title: "Shell · go test ./...", Status: "completed (0)", StartedAt: now.Add(-45 * time.Second), EndedAt: now.Add(-22 * time.Second), Text: "ok akivli/internal/ui 23s"},
		{Seq: 4, ID: "st1/res", RunID: "run-stop-1", Kind: "result", Status: string(domain.Interrupted), Text: "Codex confirmed interruption."},
		// User clicked "继续", then interrupted again after 4s with 0 steps + 3 hooks + 1 warning
		{Seq: 5, ID: "st2/in", RunID: "run-stop-2", Kind: "input", Title: "User", Text: "继续"},
		{Seq: 6, ID: "st2/hk1", RunID: "run-stop-2", Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"sessionStart","durationMs":12}`},
		{Seq: 7, ID: "st2/hk2", RunID: "run-stop-2", Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"userPromptSubmit","durationMs":18}`},
		{Seq: 8, ID: "st2/hk3", RunID: "run-stop-2", Kind: "event", Title: "hook", Status: "completed", Text: `{"eventName":"stop","durationMs":9}`},
		{Seq: 9, ID: "st2/warn", RunID: "run-stop-2", Kind: "diagnostic", Title: "warning", Status: "completed", Text: `{"message":"turn interrupted by user"}`},
		{Seq: 10, ID: "st2/res", RunID: "run-stop-2", Kind: "result", Status: string(domain.Interrupted), Text: "Codex confirmed interruption."},
	}

	// Verify structural invariants:
	// 1. Each interrupted run emits ONE unified timelineRowInterruptedBar and ZERO duplicate timelineRowWorkHeader.
	// 2. Only the latest stopped run shows the Continue CTA; superseded historical interrupted runs omit stale Continue.
	// 3. Hooks & warnings anchor directly on the unified interrupted bar.
	rows := s.buildTimelineRows(thID, v.history)
	var stop1Bar, stop2Bar *timelineRow
	for i := range rows {
		r := &rows[i]
		if r.kind == timelineRowWorkHeader && (r.runID == "run-stop-1" || r.runID == "run-stop-2") {
			t.Fatalf("interrupted run %q must not emit a duplicate timelineRowWorkHeader", r.runID)
		}
		if r.kind == timelineRowInterruptedBar && r.runID == "run-stop-1" {
			stop1Bar = r
		}
		if r.kind == timelineRowInterruptedBar && r.runID == "run-stop-2" {
			stop2Bar = r
		}
	}
	if stop1Bar == nil || stop2Bar == nil {
		t.Fatalf("expected unified interrupted bars for both runs, got stop1=%v stop2=%v", stop1Bar != nil, stop2Bar != nil)
	}
	if stop1Bar.showContinue {
		t.Fatal("superseded earlier interrupted run must not keep a stale Continue button")
	}
	if !stop2Bar.showContinue {
		t.Fatal("latest interrupted run must show the Continue button")
	}
	if len(stop2Bar.hooks) != 3 || len(stop2Bar.warnings) != 1 {
		t.Fatalf("expected hooks (3) and warnings (1) anchored on unified interrupted bar, got hooks=%d warnings=%d", len(stop2Bar.hooks), len(stop2Bar.warnings))
	}

	tt := ui.NewTester(s.view, 1240, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Exactly ONE "继续" button (only on the latest stopped turn, not duplicated on the superseded turn).
	contBtns := 0
	for _, node := range tt.AccessAll() {
		if node.Role == ui.RoleButton && node.Name == "继续" {
			contBtns++
		}
	}
	if contBtns != 1 {
		t.Fatalf("expected exactly 1 Continue button (on latest stopped turn only), got %d", contBtns)
	}

}

func TestSidePanelAnimationsAndThreadScopedReset(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.prefs.SidebarHidden = false
	s.prefs.ReduceMotion = false
	s.snapshot.Approvals = nil

	if len(s.snapshot.Threads) < 2 {
		t.Fatalf("expected at least 2 demo threads, got %d", len(s.snapshot.Threads))
	}
	th1 := s.snapshot.Threads[0]
	th2 := s.snapshot.Threads[1]
	s.selected = th1.ID
	s.sessions[th1.ID] = &sessionView{
		history: []domain.Entry{
			{Seq: 1, ID: "a-in", RunID: "run-a", Kind: "input", Title: "User", Text: "启动子智能体分析"},
			{
				Seq: 2, ID: "a-sub", RunID: "run-a", Kind: "tool", Title: "collab:subAgent", Status: "completed",
				StartedAt: now.Add(-15 * time.Second), EndedAt: now.Add(-2 * time.Second),
				Text: `{"provider":"codex","tool":"subAgent","nickname":"Feynman","role":"audit","output":"分析完成"}`,
			},
			{Seq: 3, ID: "a-asst", RunID: "run-a", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成分析。"},
		},
		expanded: map[string]bool{},
	}

	// Render with ReduceMotion=false so panel open/close animations actively interpolate.
	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	// 1. Subagent side panel smoothly animates open and closed.
	viewContext.Post(func() {
		s.setSelectedSubagentID("a-sub")
		s.setSubagentPanelOpen(true)
	})
	tt.Frame()
	tt.Advance(80 * time.Millisecond)
	midCloseBtn, okMid := tt.AccessByRole(ui.RoleButton, "关闭")
	if !okMid {
		t.Fatal("expected subagent panel close button mid-open animation")
	}
	tt.Advance(220 * time.Millisecond)
	fullCloseBtn, okFull := tt.AccessByRole(ui.RoleButton, "关闭")
	if !okFull {
		t.Fatal("expected subagent panel settled open")
	}
	// As the right-side panel slides left into view, its close button X moves leftward (or stabilizes).
	if midCloseBtn.Bounds.X < fullCloseBtn.Bounds.X-1 {
		t.Fatalf("expected right panel to slide inward from right, midX=%.1f fullX=%.1f", midCloseBtn.Bounds.X, fullCloseBtn.Bounds.X)
	}

	// Close subagent panel: stays animating mid-flight at 70ms, then unmounts cleanly after 180ms.
	viewContext.Post(func() { s.setSubagentPanelOpen(false) })
	tt.Frame()
	tt.Advance(70 * time.Millisecond)
	if _, stillClosing := tt.AccessByRole(ui.RoleButton, "关闭"); !stillClosing {
		t.Fatal("expected subagent panel to animate out rather than disappearing instantaneously on close")
	}
	tt.Advance(180 * time.Millisecond)
	if _, stillOpen := tt.AccessByRole(ui.RoleButton, "关闭"); stillOpen {
		t.Fatal("expected subagent panel to unmount completely after close animation completes")
	}

	// 2. Open ALL session-scoped side panels on Thread 1 (Subagent + Workspace + Bottom Drawer).
	viewContext.Post(func() {
		s.setSelectedSubagentID("a-sub")
		s.setSubagentPanelOpen(true)
		s.setShowWorkspace(true)
		s.setShowChecks(true)
		s.setImageViewerOpen(true)
	})
	tt.Frame()
	tt.Advance(260 * time.Millisecond)
	if !tt.HasText("Feynman") {
		t.Fatal("expected Thread 1 subagent panel visible before switching threads")
	}

	// 3. Switch to Thread 2: ALL session-scoped sidebars/drawers MUST close immediately with zero ghosting,
	// while the global left navigation sidebar stays open.
	viewContext.Post(func() { s.selectThread(th2) })
	tt.Frame()
	if s.subagentPanelOpen || s.selectedSubagentID != "" || s.prefs.ShowWorkspace || s.prefs.ShowChecks || s.imageViewer.open {
		t.Fatalf("switching thread must close all session-scoped panels: sub=%v sel=%q ws=%v chk=%v img=%v",
			s.subagentPanelOpen, s.selectedSubagentID, s.prefs.ShowWorkspace, s.prefs.ShowChecks, s.imageViewer.open)
	}
	if s.prefs.SidebarHidden {
		t.Fatal("global left navigation sidebar must remain open when switching threads")
	}
	tt.Frame()
	if tt.HasText("Feynman") {
		t.Fatal("previous thread's subagent panel must not ghost onto the newly selected thread")
	}
	if _, hasWSClose := tt.AccessByRole(ui.RoleButton, "隐藏工作区"); hasWSClose {
		t.Fatal("previous thread's workspace panel must not ghost onto the newly selected thread")
	}

	// 4. Opening New Session also closes any open session-scoped sidebars.
	viewContext.Post(func() {
		s.setShowWorkspace(true)
		s.setShowChecks(true)
		s.setSubagentPanelOpen(true)
	})
	tt.Frame()
	viewContext.Post(func() { s.openNew() })
	tt.Frame()
	if s.subagentPanelOpen || s.prefs.ShowWorkspace || s.prefs.ShowChecks {
		t.Fatalf("openNew must close all session-scoped side panels: sub=%v ws=%v chk=%v",
			s.subagentPanelOpen, s.prefs.ShowWorkspace, s.prefs.ShowChecks)
	}

	// 5. Left navigation sidebar smoothly morphs between expanded card and 48px minimal icon rail via Cmd+B.
	viewContext.Post(func() {
		s.setComposingNew(false)
		s.selectThread(th2)
	})
	tt.Frame()
	viewContext.Post(func() { s.setSidebarHidden(true) })
	tt.Frame()
	tt.Advance(70 * time.Millisecond)
	if !tt.HasText("仅看运行中") {
		t.Fatal("expected expanded left sidebar content to animate smoothly out mid-collapse")
	}
	tt.Advance(220 * time.Millisecond)
	if tt.HasText("仅看运行中") || tt.HasText("全部项目") {
		t.Fatal("expected expanded sidebar content to unmount after morphing into 48px minimal icon rail")
	}
	if _, okExpand := tt.AccessByRole(ui.RoleButton, "展开侧边栏"); !okExpand {
		t.Fatal("expected 48px minimal icon rail expand button after collapse animation completes")
	}
}

func TestAtelierFusedShellAndMagneticRailSidebar(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.SidebarHidden = false
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)

	// 1. Free drag resize rightward increases sidebar width cleanly.
	splitDiv, okDiv := tt.AccessByRole(ui.RoleSplitter, "")
	if !okDiv {
		t.Fatal("expected sidebar resize splitter with RoleSplitter")
	}
	cx := splitDiv.Bounds.X + splitDiv.Bounds.W/2
	cy := splitDiv.Bounds.Y + splitDiv.Bounds.H/2
	tt.Press(ui.Point{X: cx, Y: cy}, 0)
	tt.MoveTo(ui.Point{X: cx + 60, Y: cy})
	tt.Release(ui.Point{X: cx + 60, Y: cy})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)
	if s.prefs.SidebarHidden || s.prefs.Sidebar < sidebarDefaultWidth+45 {
		t.Fatalf("expected rightward drag to widen sidebar cleanly, hidden=%v width=%.1f", s.prefs.SidebarHidden, s.prefs.Sidebar)
	}
	rememberedW := s.prefs.Sidebar

	// 2. Dragging left below snap threshold (< 148px) magnetically snaps into 48px minimal icon rail
	//    while preserving last valid expanded width >= sidebarMinWidth, and settles strictly to 0 FPS.
	splitDiv, okDiv = tt.AccessByRole(ui.RoleSplitter, "")
	if !okDiv {
		t.Fatal("expected sidebar splitter after resize")
	}
	cx = splitDiv.Bounds.X + splitDiv.Bounds.W/2
	cy = splitDiv.Bounds.Y + splitDiv.Bounds.H/2
	tt.Press(ui.Point{X: cx, Y: cy}, 0)
	tt.MoveTo(ui.Point{X: cx - 240, Y: cy})
	tt.Release(ui.Point{X: cx - 240, Y: cy})
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if !s.prefs.SidebarHidden {
		t.Fatal("expected dragging below 148px to magnetically snap into 48px minimal rail")
	}
	if s.prefs.Sidebar < sidebarMinWidth {
		t.Fatalf("expected remembered expanded width >= %.0f after snap, got %.1f", sidebarMinWidth, s.prefs.Sidebar)
	}
	if tt.HasText("全部项目") || tt.HasText("仅看运行中") {
		t.Fatal("expected expanded shelf controls to unmount in 48px minimal rail mode")
	}
	splitAfterSnap, okSnap := tt.AccessByRole(ui.RoleSplitter, "")
	if !okSnap || splitAfterSnap.Bounds.X > atelierRailWidth+24 {
		t.Fatalf("expected 48px minimal icon rail geometry (splitter X near %.0f), got bounds=%+v", atelierRailWidth+10, splitAfterSnap.Bounds)
	}
	if tt.FrameRequested() {
		t.Fatal("expected magnetic collapse animation to settle cleanly to 0 FPS")
	}

	// 3. Dragging rightward from 48px rail past 108px expands smoothly back to remembered width.
	cx = splitAfterSnap.Bounds.X + splitAfterSnap.Bounds.W/2
	cy = splitAfterSnap.Bounds.Y + splitAfterSnap.Bounds.H/2
	tt.Press(ui.Point{X: cx, Y: cy}, 0)
	tt.MoveTo(ui.Point{X: cx + 90, Y: cy})
	tt.Release(ui.Point{X: cx + 90, Y: cy})
	tt.Frame()
	tt.Advance(520 * time.Millisecond)
	if s.prefs.SidebarHidden {
		t.Fatal("expected dragging right from 48px rail past 108px to expand sidebar")
	}
	if !tt.HasText("全部项目") || !tt.HasText("仅看运行中") {
		t.Fatal("expected expanded sidebar controls restored after drag-out")
	}
	if tt.FrameRequested() {
		t.Fatal("expected drag-out expansion to settle cleanly to 0 FPS")
	}

	// 4. Collapse button -> 48px rail, then rail 💬 button -> restores remembered width.
	if err := tt.Click("收起侧边栏"); err != nil {
		t.Fatalf("click collapse button: %v", err)
	}
	tt.Advance(320 * time.Millisecond)
	if !s.prefs.SidebarHidden {
		t.Fatal("expected collapse button to enter 48px minimal icon rail")
	}
	if err := tt.Click("展开侧边栏"); err != nil {
		t.Fatalf("click rail sessions expand button: %v", err)
	}
	tt.Advance(320 * time.Millisecond)
	if s.prefs.SidebarHidden {
		t.Fatal("expected clicking 💬 on minimal rail to expand sidebar back")
	}
	_ = rememberedW

	// 5. Verify ALL 8 theme presets render cleanly in both Light & Dark modes (expanded & 48px rail).
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	for _, preset := range themePresets {
		for _, appearance := range []string{"light", "dark"} {
			viewContext.Post(func() {
				s.setThemePref(preset.ID)
				s.setAppearancePref(appearance)
				s.setSidebarWidth(sidebarDefaultWidth)
				s.setSidebarHidden(false)
			})
			tt.Frame()
			if !tt.HasText("Akivili") || !tt.HasText("全部项目") {
				t.Fatalf("preset %s (%s) expanded shell missing expected controls", preset.ID, appearance)
			}
			// Guard against stale Light->Dark color transition flash on topbar controls & removed mode tabs.
			if tt.HasText("对话") {
				t.Fatalf("preset %s (%s) topbar should no longer render center mode segmented tabs", preset.ID, appearance)
			}
			if appearance == "dark" {
				if quotaBtn, okQuota := tt.AccessByRole(ui.RoleButton, "配额速览"); okQuota {
					img := tt.Image()
					px := img.RGBAAt(int(quotaBtn.Bounds.X+3), int(quotaBtn.Bounds.Y+quotaBtn.Bounds.H/2))
					if px.R > 120 && px.G > 120 && px.B > 120 {
						t.Fatalf("preset %s dark mode quota pill flashed light background on switch: rgba=%+v", preset.ID, px)
					}
				}
			}

			viewContext.Post(func() { s.setSidebarHidden(true) })
			tt.Frame()
			if _, okBtn := tt.AccessByRole(ui.RoleButton, "展开侧边栏"); !okBtn {
				t.Fatalf("preset %s (%s) collapsed 48px rail missing expand button", preset.ID, appearance)
			}
		}
	}
}

func TestAppearanceCircularExpandWave(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.SidebarHidden = false
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)

	btn, okBtn := tt.AccessByRole(ui.RoleButton, "切换到深色外观")
	if !okBtn {
		t.Fatal("expected appearance toggle button in expanded sidebar footer")
	}
	wantOX := btn.Bounds.X + btn.Bounds.W/2
	wantOY := btn.Bounds.Y + btn.Bounds.H/2

	// Click moon button: starts outward circular reveal wave from exact button center.
	if err := tt.Click("切换到深色外观"); err != nil {
		t.Fatalf("click appearance toggle: %v", err)
	}
	tt.Frame()
	if s.prefs.Appearance != "dark" || !s.themeWave.active {
		t.Fatalf("expected dark mode + active reveal wave on click, appearance=%q active=%v", s.prefs.Appearance, s.themeWave.active)
	}
	if dx := s.themeWave.originX - wantOX; dx < -2 || dx > 2 {
		t.Fatalf("wave originX mismatch: got %.1f want %.1f", s.themeWave.originX, wantOX)
	}
	if dy := s.themeWave.originY - wantOY; dy < -2 || dy > 2 {
		t.Fatalf("wave originY mismatch: got %.1f want %.1f", s.themeWave.originY, wantOY)
	}

	// The live controls use the new palette while the wallpaper reveals underneath.
	// Sample the uncovered strip to the right of the workbench island.
	tt.Advance(160 * time.Millisecond)
	if !s.themeWave.active {
		t.Fatal("expected outward circular wave to keep animating at 160ms")
	}
	img := tt.Image()
	insidePx := img.RGBAAt(int(wantOX), int(wantOY))
	outsidePx := img.RGBAAt(1277, 72)
	if insidePx.R > 90 || insidePx.G > 90 || insidePx.B > 110 {
		t.Fatalf("expected dark theme revealed inside expanding circle near origin, got rgba=%+v", insidePx)
	}
	if outsidePx.R < 180 || outsidePx.G < 180 || outsidePx.B < 180 {
		t.Fatalf("expected the old light backdrop outside the circle, got rgba=%+v", outsidePx)
	}

	// After 380ms duration finishes: wave clears cleanly and settles strictly to 0 FPS.
	tt.Advance(320 * time.Millisecond)
	if s.themeWave.active {
		t.Fatal("expected circular wave state cleared after completion")
	}
	if tt.FrameRequested() {
		t.Fatal("expected appearance wave to settle strictly to 0 FPS after completion")
	}
	settledFarPx := tt.Image().RGBAAt(1277, 72)
	if settledFarPx.R > 90 || settledFarPx.G > 90 || settledFarPx.B > 110 {
		t.Fatalf("expected far corner settled into dark theme after wave completion, got rgba=%+v", settledFarPx)
	}

	// ReduceMotion=true skips wave and switches instantaneously.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	if err := tt.Click("切换到浅色外观"); err != nil {
		t.Fatalf("click light mode toggle under ReduceMotion: %v", err)
	}
	tt.Frame()
	if s.prefs.Appearance != "light" || s.themeWave.active {
		t.Fatalf("expected instant switch with no wave under ReduceMotion, appearance=%q active=%v", s.prefs.Appearance, s.themeWave.active)
	}
}

func TestSidebarShowsProjectNamesAcrossMultiProjectSessions(t *testing.T) {
	now := time.Now()

	cases := []struct {
		name       string
		theme      string
		appearance string
		sidebarW   float32
		hoverTitle string
	}{
		{name: "light", theme: "spring-missive", appearance: "light", sidebarW: sidebarDefaultWidth},
		{name: "dark", theme: "spring-missive", appearance: "dark", sidebarW: sidebarDefaultWidth},
		{name: "narrow-light", theme: "spring-missive", appearance: "light", sidebarW: sidebarMinWidth, hoverTitle: "分析一下这个项目"},
		{name: "nebula-dark", theme: "nebula", appearance: "dark", sidebarW: sidebarDefaultWidth},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = tc.theme
			s.prefs.Appearance = tc.appearance
			s.prefs.Language = "zh-Hans"
			s.prefs.Sidebar = tc.sidebarW
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.prefs.SettledCollapsed = false
			s.snapshot.Approvals = nil
			s.probes = seedHUDProbes(now)

			s.snapshot.Projects = []domain.Project{
				{ID: "p-order", Name: "order-svc", Path: "/code/order-svc", Branch: "master", Icon: &domain.ProjectIcon{Kind: "lucide", Name: "rocket", Color: "blue"}},
				{ID: "p-akivili", Name: "Akivili", Path: "/code/Akivili", Branch: "main"},
				{ID: "p-h5", Name: "bc-core-h5", Path: "/code/bc-core-h5", Branch: "spring_bc-core-h5_S280411_release"},
				{ID: "p-lobe", Name: "lobe-workbench", Path: "/code/lobe-workbench", Branch: "feat/glass"},
			}
			s.snapshot.Threads = []domain.Thread{
				{ID: "t-live", ProjectID: "p-order", Title: "排查线上支付回调延迟", Runtime: "codex", Branch: "master", TaskID: "task-live"},
				{ID: "t-1", ProjectID: "p-order", Title: "查一下线上最近两天的异常日志", Runtime: "codex", Branch: "master"},
				{ID: "t-2", ProjectID: "p-akivili", Title: "分析当前有多少代码没有提交", Runtime: "codex", Branch: "main"},
				{ID: "t-3", ProjectID: "p-h5", Title: "分析一下这个项目", Runtime: "agy", Branch: "spring_bc-core-h5_S280411_release"},
				{ID: "t-4", ProjectID: "p-lobe", Title: "初始化仓库脚手架", Runtime: "codex", Branch: "feat/glass"},
			}
			s.selected = "t-2"
			s.project = "p-akivili"
			s.prefs.Settled = map[string]bool{"t-4": true}
			s.snapshot.Runs = []domain.Run{
				{ID: "r-live", ThreadID: "t-live", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-12 * time.Second), StartedAt: now.Add(-12 * time.Second)},
				{ID: "r-1", ThreadID: "t-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-15 * time.Minute), StartedAt: now.Add(-15 * time.Minute), FinishedAt: now.Add(-14 * time.Minute)},
				{ID: "r-2", ThreadID: "t-2", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-30 * time.Minute), StartedAt: now.Add(-30 * time.Minute), FinishedAt: now.Add(-29 * time.Minute)},
				{ID: "r-3", ThreadID: "t-3", Kind: "agent", State: domain.Failed, CreatedAt: now.Add(-96 * time.Hour), StartedAt: now.Add(-96 * time.Hour), FinishedAt: now.Add(-95 * time.Hour)},
				{ID: "r-4", ThreadID: "t-4", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-120 * time.Hour), StartedAt: now.Add(-120 * time.Hour), FinishedAt: now.Add(-119 * time.Hour)},
			}
			s.session("t-live").history = []domain.Entry{
				{Seq: 1, ID: "lv-1", RunID: "r-live", Kind: "input", Text: "排查线上支付回调延迟"},
				{Seq: 2, ID: "lv-2", RunID: "r-live", Kind: "reasoning", Status: "inProgress", Text: "Checking webhook latency"},
			}

			tt := ui.NewTester(s.view, 1280, 820)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			for _, want := range []string{"order-svc", "master", "Akivili", "main", "bc-core-h5", "失败"} {
				if !tt.HasText(want) {
					t.Fatalf("%s sidebar/topbar missing expected project/branch/status text %q (texts=%v)", tc.name, want, tt.Texts())
				}
			}
			if tt.HasText("初始化仓库脚手架") || tt.HasText("已收尾") {
				t.Fatalf("%s archived session must not appear in home sidebar (texts=%v)", tc.name, tt.Texts())
			}

			// Verify project names sit cleanly inside collapsible Project Group headers (and live cards)
			// while every stopped session row maintains spacious, uniform height.
			for _, pair := range []struct {
				proj, title string
				minW        float32
				maxCardH    float32
			}{
				{proj: "order-svc", title: "排查线上支付回调延迟", minW: 44, maxCardH: 72},
				{proj: "bc-core-h5", title: "分析一下这个项目", minW: 48, maxCardH: 58},
			} {
				pb, okP := tt.Find(pair.proj)
				card, okC := tt.AccessByRole(ui.RoleButton, pair.title)
				if !okP || !okC {
					t.Fatalf("%s missing bounds for project=%q (%v) or card=%q (%v)", tc.name, pair.proj, okP, pair.title, okC)
				}
				if pb.W < pair.minW {
					t.Fatalf("%s project label %q looks squeezed: width=%.1f < %.1f (bounds=%+v)", tc.name, pair.proj, pb.W, pair.minW, pb)
				}
				if card.Bounds.H > pair.maxCardH {
					t.Fatalf("%s expected compact card %q height <= %.1f, got %.1f", tc.name, pair.title, pair.maxCardH, card.Bounds.H)
				}
			}

			if tc.hoverTitle != "" {
				cardIdle, okCard := tt.AccessByRole(ui.RoleButton, tc.hoverTitle)
				if !okCard {
					t.Fatalf("%s missing hover target card %q", tc.name, tc.hoverTitle)
				}
				tt.MoveTo(ui.Point{X: cardIdle.Bounds.X + cardIdle.Bounds.W*0.5, Y: cardIdle.Bounds.Y + cardIdle.Bounds.H*0.5})
				tt.Frame()
				cardHover, okCardH := tt.AccessByRole(ui.RoleButton, tc.hoverTitle)
				if !okCardH {
					t.Fatalf("%s missing card %q after hover", tc.name, tc.hoverTitle)
				}
				if dy := cardHover.Bounds.H - cardIdle.Bounds.H; dy < -0.1 || dy > 0.1 {
					t.Fatalf("%s hovered card height jumped: idle=%.2f hover=%.2f", tc.name, cardIdle.Bounds.H, cardHover.Bounds.H)
				}
				if !tt.HasText("bc-core-h5") {
					t.Fatalf("%s project pill disappeared on hover at narrow sidebar", tc.name)
				}
			}

		})
	}
}

func TestSessionSwitchGlideAndStageTransition(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.probes = seedHUDProbes(now)

	s.snapshot.Projects = []domain.Project{
		{ID: "p-shark", Name: "shark-cmdb", Path: "/code/shark-cmdb", Branch: "master", Pinned: true},
		{ID: "p-akivili", Name: "Akivili", Path: "/code/Akivili", Branch: "main"},
		{ID: "p-h5", Name: "bc-core-h5", Path: "/code/bc-core-h5", Branch: "spring_bc-core-h5_release"},
	}
	s.snapshot.Threads = []domain.Thread{
		{ID: "sw-1", ProjectID: "p-shark", Title: "查一下线上最近两个月 CPU 趋势", Runtime: "codex", Branch: "master"},
		{ID: "sw-2", ProjectID: "p-akivili", Title: "分析当前有多少代码没有提交", Runtime: "codex", Branch: "main"},
		{ID: "sw-3", ProjectID: "p-h5", Title: "分析一下这个项目", Runtime: "agy", Branch: "spring_bc-core-h5_release"},
	}
	s.snapshot.Runs = []domain.Run{
		{ID: "r-sw-1", ThreadID: "sw-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-10 * time.Minute), StartedAt: now.Add(-10 * time.Minute), FinishedAt: now.Add(-9 * time.Minute)},
		{ID: "r-sw-2", ThreadID: "sw-2", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-20 * time.Minute), StartedAt: now.Add(-20 * time.Minute), FinishedAt: now.Add(-19 * time.Minute)},
		{ID: "r-sw-3", ThreadID: "sw-3", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-72 * time.Hour), StartedAt: now.Add(-72 * time.Hour), FinishedAt: now.Add(-71 * time.Hour)},
	}
	s.selected = "sw-3"
	s.project = "p-h5"
	s.session("sw-1").history = []domain.Entry{
		{Seq: 1, ID: "sw1-in", RunID: "r-sw-1", Kind: "input", Text: "查一下线上最近两个月 CPU 趋势"},
		{Seq: 2, ID: "sw1-out", RunID: "r-sw-1", Kind: "assistant", Status: "completed", Text: "已完成最近两个月 CPU 趋势分析。"},
	}
	s.session("sw-3").history = []domain.Entry{
		{Seq: 1, ID: "sw3-in", RunID: "r-sw-3", Kind: "input", Text: "分析一下这个项目"},
		{Seq: 2, ID: "sw3-out", RunID: "r-sw-3", Kind: "assistant", Status: "completed", Text: "这是一个前端核心项目。"},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	// Prime initial layout + row mount animations so row bounds are captured and settle cleanly to 0 FPS.
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("initial sidebar selection should settle cleanly at 0 FPS without startup fly-in")
	}
	if !s.sidebarGlideActive {
		t.Fatal("expected sidebar selection glide to be active after row bounds are captured")
	}

	// 1. Click sw-1 (moving upward from sw-3 -> sw-1): must animate smoothly mid-flight!
	row1, okRow1 := tt.AccessByRole(ui.RoleButton, "查一下线上最近两个月 CPU 趋势")
	if !okRow1 {
		t.Fatal("missing target sidebar row sw-1")
	}
	tt.ClickAt(ui.Point{X: row1.Bounds.X + row1.Bounds.W*0.5, Y: row1.Bounds.Y + row1.Bounds.H*0.5})
	tt.Frame()
	if s.selected != "sw-1" {
		t.Fatalf("expected selected=sw-1 after click, got %q", s.selected)
	}
	if s.sessionSwitchDir >= 0 {
		t.Fatalf("switching upward (sw-3 -> sw-1) should record upward direction (-1), got %.1f", s.sessionSwitchDir)
	}
	tt.Advance(65 * time.Millisecond)
	if !tt.FrameRequested() {
		t.Fatal("expected sidebar highlight glide and stage cross-fade to be actively animating at 65ms")
	}

	// 2. After ~480ms, spring glide + 210ms stage transition must settle strictly to 0 FPS!
	tt.Advance(480 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected session switch animation to settle cleanly to 0 FPS")
	}
	if !tt.HasText("已完成最近两个月 CPU 趋势分析。") {
		t.Fatalf("expected sw-1 conversation content visible after switch, texts=%v", tt.Texts())
	}

	// 3. Switch downward (sw-1 -> sw-3): records downward direction (+1) and animates smoothly.
	row3, okRow3 := tt.AccessByRole(ui.RoleButton, "分析一下这个项目")
	if !okRow3 {
		t.Fatal("missing target sidebar row sw-3")
	}
	tt.ClickAt(ui.Point{X: row3.Bounds.X + row3.Bounds.W*0.5, Y: row3.Bounds.Y + row3.Bounds.H*0.5})
	tt.Frame()
	if s.sessionSwitchDir <= 0 {
		t.Fatalf("switching downward (sw-1 -> sw-3) should record downward direction (+1), got %.1f", s.sessionSwitchDir)
	}
	tt.Advance(60 * time.Millisecond)
	if !tt.FrameRequested() {
		t.Fatal("expected downward session switch to animate smoothly at 60ms")
	}
	tt.Advance(480 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected downward session switch to settle cleanly to 0 FPS")
	}

	// 4. Open New Session: sidebar selection fades out smoothly and settles to 0 FPS
	// after the one-shot composer focus activation marquee finishes.
	viewContext.Post(func() { s.openNew() })
	tt.Frame()
	tt.Advance(50 * time.Millisecond)
	if !tt.FrameRequested() {
		t.Fatal("expected transition to New Session to animate smoothly at 50ms")
	}
	tt.Advance(composerMarqueeSweepDuration + 320*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected New Session transition to settle cleanly to 0 FPS")
	}

	// 5. ReduceMotion=true: switching sessions completes instantaneously at 0 FPS.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	viewContext.Post(func() { s.selectThread(s.snapshot.Threads[0]) })
	tt.Frame()
	if tt.FrameRequested() {
		t.Fatal("expected instant session switch with 0 pending frames under ReduceMotion")
	}
}

func TestSessionSwitchAsyncLoadRevealAnimation(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.writes = make(chan func(context.Context), 4) // simulate live daemon mode
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	projects := []domain.Project{
		{ID: "p-shark", Name: "shark-cmdb", Path: "/code/shark-cmdb", Branch: "master"},
		{ID: "p-h5", Name: "bc-core-h5", Path: "/code/bc-core-h5", Branch: "main"},
	}
	threads := []domain.Thread{
		{ID: "async-1", ProjectID: "p-shark", Title: "排查线上定时任务堆积", Runtime: "codex", Branch: "master"},
		{ID: "async-2", ProjectID: "p-h5", Title: "优化页面首屏渲染性能", Runtime: "agy", Branch: "main"},
	}
	runs := []domain.Run{
		{ID: "r-a1", ThreadID: "async-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-15 * time.Minute), StartedAt: now.Add(-15 * time.Minute), FinishedAt: now.Add(-14 * time.Minute)},
		{ID: "r-a2", ThreadID: "async-2", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-5 * time.Minute), StartedAt: now.Add(-5 * time.Minute), FinishedAt: now.Add(-4 * time.Minute)},
	}
	s.snapshot.Projects = projects
	s.snapshot.Threads = threads
	s.snapshot.Runs = runs
	s.selected = "async-2"
	s.project = "p-h5"
	// async-2 is already loaded; async-1 has NOT been loaded from daemon yet.
	v2 := s.session("async-2")
	v2.timelineLoaded = true
	v2.history = []domain.Entry{
		{Seq: 1, ID: "a2-in", RunID: "r-a2", Kind: "input", Text: "优化页面首屏渲染性能"},
		{Seq: 2, ID: "a2-out", RunID: "r-a2", Kind: "assistant", Status: "completed", Text: "已完成首屏资源拆包与预加载优化。"},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("initial loaded thread should settle cleanly at 0 FPS")
	}

	// 1. Click uncached thread async-1: must NOT flash empty welcome screen; shows skeleton after 45ms grace.
	row1, okRow1 := tt.AccessByRole(ui.RoleButton, "排查线上定时任务堆积")
	if !okRow1 {
		t.Fatal("missing target sidebar row async-1")
	}
	genBeforeLoad := s.contentRevealGen
	tt.ClickAt(ui.Point{X: row1.Bounds.X + row1.Bounds.W*0.5, Y: row1.Bounds.Y + row1.Bounds.H*0.5})
	tt.Frame()
	if s.selected != "async-1" {
		t.Fatalf("expected selected=async-1, got %q", s.selected)
	}
	if s.contentRevealGen != genBeforeLoad {
		t.Fatal("contentRevealGen must wait until async snapshot arrives instead of firing on empty loading screen")
	}
	if tt.HasText("我们在做什么？") || tt.HasText("What are we working on?") {
		t.Fatal("uncached session must NOT flash welcomeCanvas while loading snapshot")
	}

	// Wait 400ms (past both graceDelay AND sidebar glide settle) to prove late async arrival still animates!
	tt.Advance(400 * time.Millisecond)
	if tt.HasText("我们在做什么？") {
		t.Fatal("uncached session must continue showing skeleton rather than welcomeCanvas while loading")
	}

	// 2. Daemon delivers async snapshot for async-1 -> MUST trigger content reveal animation right now!
	viewContext.Post(func() {
		s.useSnapshot("async-1", domain.Snapshot{
			Projects: projects,
			Threads:  threads,
			Runs:     runs,
			Timeline: []domain.Entry{
				{Seq: 1, ID: "a1-in", RunID: "r-a1", Kind: "input", Text: "排查线上定时任务堆积"},
				{Seq: 2, ID: "a1-out", RunID: "r-a1", Kind: "assistant", Status: "completed", Text: "已定位到消费线程池阻塞导致任务堆积，并提交修复方案。"},
			},
		})
	})
	tt.Frame()
	if !s.session("async-1").timelineLoaded {
		t.Fatal("expected async-1 timelineLoaded=true after useSnapshot")
	}
	if s.contentRevealGen != genBeforeLoad+1 {
		t.Fatalf("expected useSnapshot to trigger contentRevealGen (%d -> %d)", genBeforeLoad, s.contentRevealGen)
	}

	tt.Advance(70 * time.Millisecond)
	if !s.contentRevealAnim.active || !tt.FrameRequested() {
		t.Fatal("expected loaded conversation content to be actively animating at 70ms after async snapshot arrival")
	}

	// 3. After reveal duration (260ms), animation must settle strictly to 0 FPS!
	tt.Advance(260 * time.Millisecond)
	if s.contentRevealAnim.active || tt.FrameRequested() {
		t.Fatal("expected async content reveal animation to settle cleanly to 0 FPS")
	}
	if !tt.HasText("已定位到消费线程池阻塞导致任务堆积，并提交修复方案。") {
		t.Fatalf("expected loaded async-1 message text visible, texts=%v", tt.Texts())
	}

	// 4. Subsequent snapshot refresh for the already-loaded thread must NOT re-trigger reveal animation.
	genAfterLoad := s.contentRevealGen
	viewContext.Post(func() {
		s.useSnapshot("async-1", domain.Snapshot{
			Projects: projects,
			Threads:  threads,
			Runs:     runs,
			Timeline: []domain.Entry{
				{Seq: 1, ID: "a1-in", RunID: "r-a1", Kind: "input", Text: "排查线上定时任务堆积"},
				{Seq: 2, ID: "a1-out", RunID: "r-a1", Kind: "assistant", Status: "completed", Text: "已定位到消费线程池阻塞导致任务堆积，并提交修复方案。"},
			},
		})
	})
	tt.Frame()
	if s.contentRevealGen != genAfterLoad {
		t.Fatal("subsequent snapshot updates on an already-loaded thread must not replay content reveal")
	}

	// 5. Switching back to already-loaded async-2 triggers immediate content reveal without skeleton.
	row2, okRow2 := tt.AccessByRole(ui.RoleButton, "优化页面首屏渲染性能")
	if !okRow2 {
		t.Fatal("missing target sidebar row async-2")
	}
	tt.ClickAt(ui.Point{X: row2.Bounds.X + row2.Bounds.W*0.5, Y: row2.Bounds.Y + row2.Bounds.H*0.5})
	tt.Frame()
	if s.contentRevealGen != genAfterLoad+1 {
		t.Fatalf("expected switching to cached async-2 to bump contentRevealGen (%d -> %d)", genAfterLoad, s.contentRevealGen)
	}
	tt.Advance(60 * time.Millisecond)
	if !s.contentRevealAnim.active || !tt.FrameRequested() {
		t.Fatal("expected cached session switch to animate content reveal at 60ms")
	}
	tt.Advance(320 * time.Millisecond)
	if s.contentRevealAnim.active || tt.FrameRequested() {
		t.Fatal("expected cached session switch reveal to settle cleanly to 0 FPS")
	}

	// 6. ReduceMotion skips content reveal motion instantaneously.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	viewContext.Post(func() { s.selectThread(threads[0]) })
	tt.Frame()
	if s.contentRevealAnim.active {
		t.Fatal("expected contentRevealAnim to skip immediately under ReduceMotion")
	}
}

func TestLoadEarlierMessagesAnimation(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	thID := s.selected
	v := s.session(thID)
	v.older = true
	v.history = []domain.Entry{
		{Seq: 10, ID: "cur-in", RunID: "run-cur", Kind: "input", Text: "继续检查后面的性能瓶颈"},
		{Seq: 11, ID: "cur-out", RunID: "run-cur", Kind: "assistant", Status: "completed", Text: "已经定位到缓存穿透问题。"},
	}
	s.snapshot.Runs = []domain.Run{
		{ID: "run-old", ThreadID: thID, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-30 * time.Minute), StartedAt: now.Add(-30 * time.Minute), FinishedAt: now.Add(-29 * time.Minute)},
		{ID: "run-cur", ThreadID: thID, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-10 * time.Minute), StartedAt: now.Add(-10 * time.Minute), FinishedAt: now.Add(-9 * time.Minute)},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("initial load-earlier button state should settle at 0 FPS")
	}
	if !tt.HasText("加载更早消息") {
		t.Fatalf("expected '加载更早消息' button, texts=%v", tt.Texts())
	}

	// 1. Fetching state shows spinning loader + delayed breathing skeleton preview.
	viewContext.Post(func() {
		v.fetching = true
		v.fetchingSince = time.Time{}
		v.rxInit().fetching.Set(true)
	})
	tt.Frame()
	tt.Advance(140 * time.Millisecond)
	if !tt.HasText("正在加载更早消息…") {
		t.Fatalf("expected '正在加载更早消息…' while fetching, texts=%v", tt.Texts())
	}
	if !tt.FrameRequested() {
		t.Fatal("expected spinning loader and skeleton preview to animate while fetching")
	}

	// 2. Deliver earlier messages -> triggers staggered cascading reveal animation!
	viewContext.Post(func() {
		s.applyLoadedHistory(v, app.History{
			HasOlder: true,
			Entries: []domain.Entry{
				{Seq: 1, ID: "old-in", RunID: "run-old", Kind: "input", Text: "帮我分析线上接口慢查询"},
				{Seq: 2, ID: "old-out", RunID: "run-old", Kind: "assistant", Status: "completed", Text: "慢查询集中在订单明细表缺少联合索引，已生成迁移脚本。"},
			},
		})
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	if !v.olderReveal.active || !tt.FrameRequested() {
		t.Fatal("expected newly loaded earlier messages to cascade-animate at 90ms")
	}

	// 3. After stagger + reveal completes, settles strictly to 0 FPS!
	tt.Advance(460 * time.Millisecond)
	if v.olderReveal.active || tt.FrameRequested() {
		t.Fatal("expected earlier messages cascade animation to settle cleanly to 0 FPS")
	}
	if !tt.HasText("慢查询集中在订单明细表缺少联合索引，已生成迁移脚本。") {
		t.Fatalf("expected earlier message text visible after load, texts=%v", tt.Texts())
	}

	// 4. ReduceMotion skips cascade animation instantaneously at 0 FPS.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	viewContext.Post(func() {
		s.applyLoadedHistory(v, app.History{
			HasOlder: false,
			Entries: []domain.Entry{
				{Seq: 0, ID: "oldest-in", RunID: "run-old", Kind: "input", Text: "最早一条消息"},
			},
		})
	})
	tt.Frame()
	if v.olderReveal.active || tt.FrameRequested() {
		t.Fatal("expected 0 pending frames under ReduceMotion when loading earlier messages")
	}
}

func TestRedesignedSidebarTwinNavAndAdaptiveDensity(t *testing.T) {
	now := time.Now()
	for _, tc := range []struct {
		name       string
		theme      string
		appearance string
	}{
		{name: "light-firefly", theme: "spring-missive", appearance: "light"},
		{name: "dark-nebula", theme: "nebula", appearance: "dark"},
		{name: "light-graphite", theme: "graphite", appearance: "light"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = tc.theme
			s.prefs.Appearance = tc.appearance
			s.prefs.Language = "zh-Hans"
			s.prefs.Sidebar = sidebarDefaultWidth
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.prefs.SettledCollapsed = true
			s.snapshot.Approvals = nil
			s.probes = seedHUDProbes(now)

			// Replicate the exact user single-project workspace: 1 project (Akivili / main),
			// mix of normal completed sessions, interrupted sessions, a feature branch session,
			// and settled history.
			s.snapshot.Projects = []domain.Project{
				{ID: "p-akivili", Name: "Akivili", Path: `D:\code\Akivili`, Branch: "main"},
			}
			s.project = "p-akivili"
			s.snapshot.Threads = []domain.Thread{
				{ID: "th-1", ProjectID: "p-akivili", Title: "模型供应商扩展与能力卡片展示", Runtime: "agy", Branch: "main"},
				{ID: "th-2", ProjectID: "p-akivili", Title: "排查任务无进度原因", Runtime: "agy", Branch: "main"},
				{ID: "th-3", ProjectID: "p-akivili", Title: "构建最新 ZIP 压缩包", Runtime: "agy", Branch: "main"},
				{ID: "th-4", ProjectID: "p-akivili", Title: "拉取最新代码并构建ZIP包", Runtime: "codex", Branch: "main"},
				{ID: "th-5", ProjectID: "p-akivili", Title: "查下为啥这个任务没有进度", Runtime: "codex", Branch: "main"},
				{ID: "th-6", ProjectID: "p-akivili", Title: "重构侧边栏视觉层级与自适应密度", Runtime: "codex", Branch: "feat/sidebar-v2"},
				{ID: "th-7", ProjectID: "p-akivili", Title: "排查默认标准触发ultrafast报错", Runtime: "codex", Branch: "main"},
				{ID: "th-8", ProjectID: "p-akivili", Title: "Codex终端黑色对话外观修改", Runtime: "codex", Branch: "main"},
				{ID: "th-9", ProjectID: "p-akivili", Title: "重构模型供应商与多协议支持", Runtime: "agy", Branch: "main"},
				{ID: "th-10", ProjectID: "p-akivili", Title: "优化内置浏览器打开Google涂鸦性能", Runtime: "agy", Branch: "main"},
				{ID: "th-s1", ProjectID: "p-akivili", Title: "历史归档会话", Runtime: "codex", Branch: "main"},
			}
			s.selected = "th-1"
			s.prefs.Settled = map[string]bool{"th-s1": true}
			s.sidebarProjExpandedAll = map[string]bool{"p-akivili": true}
			s.snapshot.Runs = []domain.Run{
				{ID: "r-1", ThreadID: "th-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-5 * time.Minute), FinishedAt: now.Add(-4 * time.Minute)},
				{ID: "r-2", ThreadID: "th-2", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-26 * time.Hour), FinishedAt: now.Add(-25 * time.Hour)},
				{ID: "r-3", ThreadID: "th-3", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-50 * time.Hour), FinishedAt: now.Add(-49 * time.Hour)},
				{ID: "r-4", ThreadID: "th-4", Kind: "agent", State: domain.Interrupted, CreatedAt: now.Add(-52 * time.Hour), FinishedAt: now.Add(-51 * time.Hour)},
				{ID: "r-5", ThreadID: "th-5", Kind: "agent", State: domain.Interrupted, CreatedAt: now.Add(-54 * time.Hour), FinishedAt: now.Add(-53 * time.Hour)},
				{ID: "r-6", ThreadID: "th-6", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-56 * time.Hour), FinishedAt: now.Add(-55 * time.Hour)},
				{ID: "r-7", ThreadID: "th-7", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-58 * time.Hour), FinishedAt: now.Add(-57 * time.Hour)},
				{ID: "r-8", ThreadID: "th-8", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-60 * time.Hour), FinishedAt: now.Add(-59 * time.Hour)},
				{ID: "r-9", ThreadID: "th-9", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-90 * time.Hour), FinishedAt: now.Add(-89 * time.Hour)},
				{ID: "r-10", ThreadID: "th-10", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-96 * time.Hour), FinishedAt: now.Add(-95 * time.Hour)},
			}

			// Add 4 subagent entries on th-8 so we verify inline stacked subagent badges (+2) NEVER break row height!
			s.session("th-8").history = []domain.Entry{
				{Seq: 1, ID: "sub-1", RunID: "r-8", Kind: "tool", Title: "collab:subAgent", Status: "completed", Text: `{"provider":"codex","tool":"subAgent","role":"a"}`},
				{Seq: 2, ID: "sub-2", RunID: "r-8", Kind: "tool", Title: "collab:subAgent", Status: "completed", Text: `{"provider":"codex","tool":"subAgent","role":"b"}`},
				{Seq: 3, ID: "sub-3", RunID: "r-8", Kind: "tool", Title: "collab:subAgent", Status: "completed", Text: `{"provider":"codex","tool":"subAgent","role":"c"}`},
				{Seq: 4, ID: "sub-4", RunID: "r-8", Kind: "tool", Title: "collab:subAgent", Status: "completed", Text: `{"provider":"codex","tool":"subAgent","role":"d"}`},
			}

			tt := ui.NewTester(s.view, 1360, 880)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
			tt.Frame()

			// 1. Classic Codex App flat top nav list: 新建会话, 任务看板, DAG 编排 stacked cleanly.
			newBtn, okN := tt.AccessByRole(ui.RoleButton, "新建会话")
			boardBtn, okB := tt.AccessByRole(ui.RoleButton, "任务看板")
			dagBtn, okD := tt.AccessByRole(ui.RoleButton, "DAG 编排")
			if !okN || !okB || !okD {
				t.Fatalf("expected classic Codex App top nav items, got new=%v board=%v dag=%v", okN, okB, okD)
			}
			if !(newBtn.Bounds.Y < boardBtn.Bounds.Y && boardBtn.Bounds.Y < dagBtn.Bounds.Y) {
				t.Fatalf("expected vertical Codex App nav order 新建会话 < 任务看板 < DAG 编排, got y=%.1f/%.1f/%.1f",
					newBtn.Bounds.Y, boardBtn.Bounds.Y, dagBtn.Bounds.Y)
			}

			// 2. Classic Codex App collapsible project folder row is clearly visible.
			projHdr, okProj := tt.AccessByRole(ui.RoleButton, "Akivili")
			if !okProj {
				t.Fatalf("expected collapsible Project Folder header 'Akivili', texts=%v", tt.Texts())
			}

			// 3. Strictly UNIFORM 36px height AND identical width across EVERY stopped thread row.
			titles := []string{
				"模型供应商扩展与能力卡片展示",
				"拉取最新代码并构建ZIP包",
				"重构侧边栏视觉层级与自适应密度",
				"Codex终端黑色对话外观修改",
			}
			var refW, refH float32
			for i, title := range titles {
				r, ok := tt.AccessByRole(ui.RoleButton, title)
				if !ok {
					t.Fatalf("missing session row %q", title)
				}
				if r.Bounds.H < 35 || r.Bounds.H > 37 {
					t.Fatalf("session row %q expected strictly uniform 36px height, got %.1f", title, r.Bounds.H)
				}
				if i == 0 {
					refW, refH = r.Bounds.W, r.Bounds.H
				} else if absF32(r.Bounds.W-refW) > 0.5 || absF32(r.Bounds.H-refH) > 0.5 {
					t.Fatalf("session row %q geometry mismatch vs %q: got %.1fx%.1f want %.1fx%.1f",
						title, titles[0], r.Bounds.W, r.Bounds.H, refW, refH)
				}
			}

			// 4. Classic Codex App bottom-left labeled Settings button.
			if !tt.HasText("设置") {
				t.Fatalf("expected classic Codex App labeled '设置' footer button, texts=%v", tt.Texts())
			}

			saveShotIfRequested(t, "sidebar-codex-classic-"+tc.name, tt.Image())

			// 5. Collapsing the project header hides its sessions AND clears the selection glide pill
			//    (zero ghost white bar left behind below the collapsed project row!).
			tt.ClickAt(ui.Point{X: projHdr.Bounds.X + projHdr.Bounds.W/2, Y: projHdr.Bounds.Y + projHdr.Bounds.H/2})
			tt.Frame()
			if tt.HasText("构建最新 ZIP 压缩包") {
				t.Fatal("expected collapsing project group header to hide its session rows")
			}
			if s.sidebarGlideActive {
				t.Fatal("expected selection glide pill cleared when selected session's project folder is collapsed")
			}
			if _, stillCached := s.sidebarRowRects["th-1"]; stillCached {
				t.Fatal("expected collapsed project's session rects removed from sidebarRowRects")
			}
			if tc.name == "light-firefly" {
				saveShotIfRequested(t, "sidebar-codex-collapsed-light", tt.Image())
			}
			tt.ClickAt(ui.Point{X: projHdr.Bounds.X + projHdr.Bounds.W/2, Y: projHdr.Bounds.Y + projHdr.Bounds.H/2})
			tt.Frame()
			if !tt.HasText("构建最新 ZIP 压缩包") {
				t.Fatal("expected expanding project group header to restore its session rows")
			}
		})
	}
}

func TestSidebarCollapseClearsSelectionGlideWithMotion(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("light")
	s.prefs.Theme = "firefly"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.prefs.SettledCollapsed = true
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	s.snapshot.Projects = []domain.Project{
		{ID: "p-a", Name: "Akivili", Path: `D:\code\Akivili`, Branch: "main"},
		{ID: "p-b", Name: "NebulaCore", Path: `D:\code\NebulaCore`, Branch: "dev"},
	}
	s.project = "p-a"
	s.snapshot.Threads = []domain.Thread{
		{ID: "th-a1", ProjectID: "p-a", Title: "首个项目选中会话", Runtime: "agy", Branch: "main"},
		{ID: "th-b1", ProjectID: "p-b", Title: "第二个项目会话", Runtime: "codex", Branch: "dev"},
	}
	s.selected = "th-a1"
	s.snapshot.Runs = []domain.Run{
		{ID: "r-a1", ThreadID: "th-a1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-5 * time.Minute), FinishedAt: now.Add(-4 * time.Minute)},
		{ID: "r-b1", ThreadID: "th-b1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-10 * time.Minute), FinishedAt: now.Add(-9 * time.Minute)},
	}

	tt := ui.NewTester(s.view, 1360, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
	tt.Frame()
	tt.Frame() // capture sidebarRowRects so glide pill is active

	if !s.sidebarGlideActive {
		t.Fatal("expected selection glide pill active before collapsing project")
	}

	projHdr, ok := tt.AccessByRole(ui.RoleButton, "Akivili")
	if !ok {
		t.Fatalf("missing Akivili folder header, texts=%v", tt.Texts())
	}

	// Collapse Akivili while its thread is selected and NebulaCore sits directly below it.
	tt.ClickAt(ui.Point{X: projHdr.Bounds.X + projHdr.Bounds.W/2, Y: projHdr.Bounds.Y + projHdr.Bounds.H/2})
	tt.Frame()
	if s.sidebarGlideActive {
		t.Fatal("expected selection glide pill cleared immediately on folder collapse")
	}
	if _, cached := s.sidebarRowRects["th-a1"]; cached {
		t.Fatal("expected collapsed thread rect evicted from sidebarRowRects")
	}

	// Advance past exit animation (250ms) and ensure no ghost pill remains and NebulaCore is intact.
	tt.Advance(250 * time.Millisecond)
	tt.Frame()
	if s.sidebarGlideActive {
		t.Fatal("expected selection glide pill to stay cleared after exit animation settles")
	}
	if !tt.HasText("NebulaCore") || !tt.HasText("第二个项目会话") {
		t.Fatalf("expected sibling project to remain visible, texts=%v", tt.Texts())
	}
	saveShotIfRequested(t, "sidebar-codex-collapsed-motion-multi", tt.Image())

	// Re-expand Akivili and verify glide pill smoothly re-acquires th-a1.
	projHdr, ok = tt.AccessByRole(ui.RoleButton, "Akivili")
	if !ok {
		t.Fatal("missing Akivili folder header after collapse")
	}
	tt.ClickAt(ui.Point{X: projHdr.Bounds.X + projHdr.Bounds.W/2, Y: projHdr.Bounds.Y + projHdr.Bounds.H/2})
	tt.Frame()
	tt.Advance(260 * time.Millisecond)
	tt.Frame()
	if !tt.HasText("首个项目选中会话") {
		t.Fatal("expected re-expanding Akivili to restore its thread")
	}
	if !s.sidebarGlideActive {
		t.Fatal("expected selection glide pill to re-activate after re-expanding Akivili")
	}
}

func TestSidebarCodexRunningSessionsVisualAndParity(t *testing.T) {
	now := time.Now().UTC()
	cases := []struct {
		name       string
		theme      string
		appearance string
	}{
		{name: "light-firefly", theme: "firefly", appearance: "light"},
		{name: "dark-nebula", theme: "nebula", appearance: "dark"},
		{name: "light-graphite", theme: "graphite", appearance: "light"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := nebulaDemoDesktop(tc.appearance)
			s.prefs.Theme = tc.theme
			s.prefs.Appearance = tc.appearance
			s.prefs.Language = "zh-Hans"
			s.prefs.Sidebar = sidebarDefaultWidth
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.prefs.SettledCollapsed = true
			s.probes = seedHUDProbes(now)

			s.snapshot.Projects = []domain.Project{
				{ID: "p-akivili", Name: "Akivili", Path: `D:\code\Akivili`, Branch: "main"},
				{ID: "p-order", Name: "order-svc", Path: `D:\code\order-svc`, Branch: "master"},
			}
			s.project = "p-akivili"
			s.snapshot.Threads = []domain.Thread{
				{ID: "th-run", ProjectID: "p-akivili", Title: "模型供应商扩展与能力卡片展示", Runtime: "agy", Branch: "main"},
				{ID: "th-wait", ProjectID: "p-akivili", Title: "排查线上支付回调延迟", Runtime: "codex", Branch: "main"},
				{ID: "th-idle-1", ProjectID: "p-akivili", Title: "拉取最新代码并构建ZIP包", Runtime: "codex", Branch: "main"},
				{ID: "th-idle-2", ProjectID: "p-akivili", Title: "重构侧边栏视觉层级与自适应密度", Runtime: "agy", Branch: "main"},
				{ID: "th-o1", ProjectID: "p-order", Title: "优化支付订单回调重试机制", Runtime: "codex", Branch: "master"},
			}
			s.selected = "th-run"
			s.snapshot.Runs = []domain.Run{
				{ID: "r-run", ThreadID: "th-run", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-28 * time.Second), StartedAt: now.Add(-28 * time.Second)},
				{ID: "r-wait", ThreadID: "th-wait", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-45 * time.Second), StartedAt: now.Add(-45 * time.Second)},
				{ID: "r-idle-1", ThreadID: "th-idle-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-30 * time.Minute), FinishedAt: now.Add(-29 * time.Minute)},
				{ID: "r-idle-2", ThreadID: "th-idle-2", Kind: "agent", State: domain.Interrupted, CreatedAt: now.Add(-3 * time.Hour), FinishedAt: now.Add(-3 * time.Hour)},
				{ID: "r-o1", ThreadID: "th-o1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-26 * time.Hour), FinishedAt: now.Add(-25 * time.Hour)},
			}
			s.snapshot.Approvals = []domain.Approval{
				{ID: "ap-1", ThreadID: "th-wait", RunID: "r-wait", State: "pending", Summary: "Run npm test"},
			}

			tt := ui.NewTester(s.view, 1360, 880)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
			tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
			tt.Frame()
			tt.Advance(180 * time.Millisecond)
			tt.Frame()

			// 1. Live count strip reflects 2 active sessions cleanly.
			if !tt.HasText("进行中 · 2") {
				t.Fatalf("expected '进行中 · 2', texts=%v", tt.Texts())
			}

			// 2. Running and waiting sessions MUST stay IN-PLACE inside their Akivili folder
			//    (below the Akivili folder header, NEVER pulled above it as giant orphan cards!).
			projHdr, okP := tt.AccessByRole(ui.RoleButton, "Akivili")
			runRow, okR := tt.AccessByRole(ui.RoleButton, "模型供应商扩展与能力卡片展示")
			waitRow, okW := tt.AccessByRole(ui.RoleButton, "排查线上支付回调延迟")
			idleRow, okI := tt.AccessByRole(ui.RoleButton, "拉取最新代码并构建ZIP包")
			if !okP || !okR || !okW || !okI {
				t.Fatalf("missing expected rows: proj=%v run=%v wait=%v idle=%v", okP, okR, okW, okI)
			}
			if runRow.Bounds.Y <= projHdr.Bounds.Y {
				t.Fatalf("running session must stay inside Akivili folder (below header %.1f), got y=%.1f", projHdr.Bounds.Y, runRow.Bounds.Y)
			}

			// 3. Strictly UNIFORM 36px height and identical width across running, waiting, and idle rows!
			for _, pair := range []struct {
				name string
				b    ui.Rect
			}{
				{"running", runRow.Bounds},
				{"waiting", waitRow.Bounds},
				{"idle", idleRow.Bounds},
			} {
				if pair.b.H < 35 || pair.b.H > 37 {
					t.Fatalf("%s row must keep uniform 36px height, got %.1f", pair.name, pair.b.H)
				}
				if absF32(pair.b.W-idleRow.Bounds.W) > 0.5 || absF32(pair.b.X-idleRow.Bounds.X) > 0.5 {
					t.Fatalf("%s row geometry mismatch vs idle row: got %.1f/%.1f want %.1f/%.1f",
						pair.name, pair.b.X, pair.b.W, idleRow.Bounds.X, idleRow.Bounds.W)
				}
			}

			// 4. Selection glide pill works seamlessly on selected running sessions too!
			if !s.sidebarGlideActive {
				t.Fatal("expected Liquid Glass selection glide active on selected running session")
			}

			saveShotIfRequested(t, "sidebar-codex-running-"+tc.name, tt.Image())

			// 5. Collapsing Akivili while it has running sessions hides rows, clears glide pill,
			//    and keeps a subtle inline spinner indicator on the collapsed folder header.
			if tc.name == "light-firefly" {
				tt.ClickAt(ui.Point{X: projHdr.Bounds.X + projHdr.Bounds.W/2, Y: projHdr.Bounds.Y + projHdr.Bounds.H/2})
				tt.Frame()
				tt.Advance(260 * time.Millisecond)
				tt.Frame()
				if s.sidebarGlideActive {
					t.Fatal("expected selection glide pill cleared when collapsing folder with selected running session")
				}
				saveShotIfRequested(t, "sidebar-codex-running-collapsed-light", tt.Image())
			}
		})
	}
}

func TestSidebarProjectOrderSpacingAndFiveSessionCap(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("light")
	s.prefs.Theme = "firefly"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.prefs.SettledCollapsed = true
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	// Projects in stable order: Akivili (#1) then shark-cmdb (#2).
	// Give shark-cmdb a brand-new running session (most recent!) and give Akivili 8 sessions.
	s.snapshot.Projects = []domain.Project{
		{ID: "p-akivili", Name: "Akivili", Path: `D:\code\Akivili`, Branch: "main"},
		{ID: "p-shark", Name: "shark-cmdb", Path: `D:\code\shark-cmdb`, Branch: "master"},
	}
	s.project = "p-akivili"
	s.snapshot.Threads = []domain.Thread{
		{ID: "th-shark-new", ProjectID: "p-shark", Title: "新启动的 CMDB 同步任务", Runtime: "codex", Branch: "master"},
		{ID: "th-ak-1", ProjectID: "p-akivili", Title: "会话 1 · 顶部架构", Runtime: "agy", Branch: "main"},
		{ID: "th-ak-2", ProjectID: "p-akivili", Title: "会话 2 · 排查无响应", Runtime: "codex", Branch: "main"},
		{ID: "th-ak-3", ProjectID: "p-akivili", Title: "会话 3 · 静默重试逻辑", Runtime: "agy", Branch: "main"},
		{ID: "th-ak-4", ProjectID: "p-akivili", Title: "会话 4 · 侧边栏密度", Runtime: "claude", Branch: "main"},
		{ID: "th-ak-5", ProjectID: "p-akivili", Title: "会话 5 · 分支切换菜单", Runtime: "codex", Branch: "main"},
		{ID: "th-ak-6", ProjectID: "p-akivili", Title: "会话 6 · 应默认折叠", Runtime: "codex", Branch: "main"},
		{ID: "th-ak-7", ProjectID: "p-akivili", Title: "会话 7 · 应默认折叠", Runtime: "agy", Branch: "main"},
		{ID: "th-ak-8", ProjectID: "p-akivili", Title: "会话 8 · 应默认折叠", Runtime: "claude", Branch: "main"},
	}
	s.selected = "th-ak-1"
	s.snapshot.Runs = []domain.Run{
		{ID: "r-shark-new", ThreadID: "th-shark-new", Kind: "agent", State: domain.Running, CreatedAt: now, StartedAt: now},
		{ID: "r-ak-1", ThreadID: "th-ak-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-1 * time.Minute), FinishedAt: now.Add(-30 * time.Second)},
		{ID: "r-ak-2", ThreadID: "th-ak-2", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-2 * time.Minute), FinishedAt: now.Add(-90 * time.Second)},
		{ID: "r-ak-3", ThreadID: "th-ak-3", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-3 * time.Minute), FinishedAt: now.Add(-150 * time.Second)},
		{ID: "r-ak-4", ThreadID: "th-ak-4", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-4 * time.Minute), FinishedAt: now.Add(-210 * time.Second)},
		{ID: "r-ak-5", ThreadID: "th-ak-5", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-5 * time.Minute), FinishedAt: now.Add(-270 * time.Second)},
		{ID: "r-ak-6", ThreadID: "th-ak-6", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-6 * time.Minute), FinishedAt: now.Add(-330 * time.Second)},
		{ID: "r-ak-7", ThreadID: "th-ak-7", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-7 * time.Minute), FinishedAt: now.Add(-390 * time.Second)},
		{ID: "r-ak-8", ThreadID: "th-ak-8", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-8 * time.Minute), FinishedAt: now.Add(-450 * time.Second)},
	}

	tt := ui.NewTester(s.view, 1360, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
	tt.Frame()
	tt.Frame()

	// 1. Stable project order: Akivili MUST remain above shark-cmdb even though shark-cmdb has a newer running session!
	akHdr, okAk := tt.AccessByRole(ui.RoleButton, "Akivili")
	shHdr, okSh := tt.AccessByRole(ui.RoleButton, "shark-cmdb")
	if !okAk || !okSh {
		t.Fatalf("missing project headers: ak=%v sh=%v", okAk, okSh)
	}
	if akHdr.Bounds.Y >= shHdr.Bounds.Y {
		t.Fatalf("shark-cmdb jumped above Akivili! Akivili.Y=%.1f shark-cmdb.Y=%.1f", akHdr.Bounds.Y, shHdr.Bounds.Y)
	}

	// 2. Default 5-session cap: sessions 1..5 visible, 6..8 hidden behind "展开更多 (3)".
	for _, vis := range []string{"会话 1 · 顶部架构", "会话 5 · 分支切换菜单", "展开更多 (3)"} {
		if !tt.HasText(vis) {
			t.Fatalf("expected %q visible under default 5-session cap, texts=%v", vis, tt.Texts())
		}
	}
	for _, hidden := range []string{"会话 6 · 应默认折叠", "会话 7 · 应默认折叠", "会话 8 · 应默认折叠"} {
		if tt.HasText(hidden) {
			t.Fatalf("session %q should be folded behind '展开更多 (3)' by default", hidden)
		}
	}

	// 3. Expanded -> next project spacing is clean (10px gap between last child and next project header).
	moreBtn, okMore := tt.AccessByRole(ui.RoleButton, "展开更多 (3)")
	if !okMore {
		t.Fatal("missing '展开更多 (3)' button")
	}
	expGap := shHdr.Bounds.Y - (moreBtn.Bounds.Y + moreBtn.Bounds.H)
	if expGap < 8 || expGap > 12 {
		t.Fatalf("expected clean ~10px section gap after expanded project, got %.1f", expGap)
	}

	saveShotIfRequested(t, "sidebar-stable-order-5cap-light", tt.Image())

	// 4. Clicking "展开更多 (3)" reveals sessions 6..8 and flips label to "收起更多".
	if err := tt.Click("展开更多 (3)"); err != nil {
		t.Fatalf("click 展开更多 (3): %v", err)
	}
	tt.Frame()
	if !tt.HasText("会话 6 · 应默认折叠") || !tt.HasText("会话 8 · 应默认折叠") || !tt.HasText("收起更多") {
		t.Fatalf("expected all sessions expanded after clicking 展开更多 (3), texts=%v", tt.Texts())
	}

	// Clicking "收起更多" folds back to 5 sessions cleanly.
	if err := tt.Click("收起更多"); err != nil {
		t.Fatalf("click 收起更多: %v", err)
	}
	tt.Frame()
	if tt.HasText("会话 6 · 应默认折叠") || !tt.HasText("展开更多 (3)") {
		t.Fatalf("expected sessions folded back to 5 after clicking 收起更多")
	}

	// 5. Collapse Akivili -> consecutive collapsed/adjacent project header gap must be tight & even (~4px, NOT 14px!).
	tt.ClickAt(ui.Point{X: akHdr.Bounds.X + akHdr.Bounds.W/2, Y: akHdr.Bounds.Y + akHdr.Bounds.H/2})
	tt.Frame()
	akHdr2, _ := tt.AccessByRole(ui.RoleButton, "Akivili")
	shHdr2, _ := tt.AccessByRole(ui.RoleButton, "shark-cmdb")
	collapsedGap := shHdr2.Bounds.Y - (akHdr2.Bounds.Y + akHdr2.Bounds.H)
	if collapsedGap < 2 || collapsedGap > 6 {
		t.Fatalf("expected tight ~4px gap between collapsed project header and next project, got %.1f", collapsedGap)
	}
	saveShotIfRequested(t, "sidebar-collapsed-tight-gap-light", tt.Image())
}

func TestCollapsedRailGlassThemeProjectsAndSessionSwitch(t *testing.T) {
	for _, tc := range []struct {
		name       string
		theme      string
		appearance string
		wallpaper  string
	}{
		{name: "firefly-light", theme: "spring-missive", appearance: "light", wallpaper: wallpaperPresetRef("alpine-dusk")},
		{name: "graphite-light", theme: "graphite", appearance: "light", wallpaper: ""},
		{name: "nebula-dark", theme: "nebula-glass", appearance: "dark", wallpaper: ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.ctx = nil
			s.connected = true
			s.writes = nil
			s.snapshot.Runs = nil
			s.snapshot.Approvals = nil
			s.prefs.Theme = tc.theme
			s.prefs.Appearance = tc.appearance
			s.prefs.Wallpaper = tc.wallpaper
			s.prefs.Language = "zh-Hans"
			s.prefs.SidebarHidden = true
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.prefs.ReduceMotion = true

			tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)

			img := tt.Image()
			saveShotIfRequested(t, "rail-glass-"+tc.name, img)

			// 1. Light themes must NEVER render the old black obsidian monolith pill or black settings box!
			if tc.appearance == "light" {
				if boardBtn, ok := tt.AccessByRole(ui.RoleButton, "Task Board"); ok {
					// Sample background corner inside top nav glass well right beside Task Board icon.
					px := img.RGBAAt(int(boardBtn.Bounds.X+2), int(boardBtn.Bounds.Y+2))
					if px.R < 155 || px.G < 155 || px.B < 155 {
						t.Fatalf("%s: collapsed rail top nav pill must be light frosted glass, not dark/black (rgba=%+v)", tc.name, px)
					}
				} else {
					t.Fatalf("%s: missing Task Board button in collapsed rail", tc.name)
				}
				if setBtn, ok := tt.AccessByRole(ui.RoleButton, "设置"); ok {
					px := img.RGBAAt(int(setBtn.Bounds.X+2), int(setBtn.Bounds.Y+2))
					if px.R < 155 || px.G < 155 || px.B < 155 {
						t.Fatalf("%s: collapsed rail settings button must be light frosted glass, not dark/black (rgba=%+v)", tc.name, px)
					}
				} else {
					t.Fatalf("%s: missing Settings button in collapsed rail", tc.name)
				}
			}

			// 2. Projects are visible on the collapsed rail in stable order.
			akBtn, okAk := tt.AccessByRole(ui.RoleButton, "Akivili")
			lwBtn, okLW := tt.AccessByRole(ui.RoleButton, "lobe-workbench")
			if !okAk || !okLW {
				t.Fatalf("%s: expected project badges on collapsed rail: Akivili=%v lobe-workbench=%v", tc.name, okAk, okLW)
			}
			if !(akBtn.Bounds.Y < lwBtn.Bounds.Y) {
				t.Fatalf("%s: expected Akivili above lobe-workbench on collapsed rail: %.1f vs %.1f", tc.name, akBtn.Bounds.Y, lwBtn.Bounds.Y)
			}

			// 3. Idle sessions must NOT clutter the collapsed rail inline — only project badges show when idle!
			if _, okIdle := tt.AccessByRole(ui.RoleButton, "修复 IPC 分片消息超时"); okIdle {
				t.Fatalf("%s: idle session '修复 IPC 分片消息超时' must not be shown inline in collapsed rail", tc.name)
			}

			// 4. An actively working session DOES appear inline under its project for live visibility & 1-click switch!
			var targetLiveID string
			for _, th := range s.snapshot.Threads {
				if th.Title == "修复 IPC 分片消息超时" {
					targetLiveID = th.ID
					break
				}
			}
			if targetLiveID == "" {
				t.Fatalf("%s: missing demo thread '修复 IPC 分片消息超时'", tc.name)
			}
			viewContext.Post(func() {
				s.snapshot.Runs = []domain.Run{{
					ID:        "run-rail-live",
					ThreadID:  targetLiveID,
					State:     domain.Running,
					StartedAt: time.Now().Add(-15 * time.Second),
				}}
				s.runsChanged()
				s.syncRunsSignals()
			})
			tt.Frame()
			saveShotIfRequested(t, "rail-glass-live-"+tc.name, tt.Image())
			if err := tt.Click("修复 IPC 分片消息超时"); err != nil {
				t.Fatalf("%s: expected live working session shown inline and directly clickable: %v", tc.name, err)
			}
			tt.Frame()
			settleTesterFrames(tt, 250*time.Millisecond)
			curTh, okCur := s.current()
			if !okCur || curTh.Title != "修复 IPC 分片消息超时" {
				t.Fatalf("%s: expected direct switch to live session '修复 IPC 分片消息超时', got %q", tc.name, curTh.Title)
			}
			// Clear running state so idle behavior returns cleanly (0 FPS).
			viewContext.Post(func() {
				s.snapshot.Runs = nil
				s.runsChanged()
				s.syncRunsSignals()
			})
			tt.Frame()
			if _, okIdle := tt.AccessByRole(ui.RoleButton, "修复 IPC 分片消息超时"); okIdle {
				t.Fatalf("%s: finished session must disappear from inline rail when no longer live", tc.name)
			}

			// 5. Click another project badge ('lobe-workbench') -> opens right-side Liquid Glass Session Flyout.
			if err := tt.Click("lobe-workbench"); err != nil {
				t.Fatalf("%s: click lobe-workbench project badge failed: %v", tc.name, err)
			}
			tt.Frame()
			settleTesterFrames(tt, 250*time.Millisecond)
			if s.railProjectFlyoutID == "" || !tt.HasText("AGY 流式输出协议接入") {
				t.Fatalf("%s: expected Liquid Glass session flyout for lobe-workbench showing 'AGY 流式输出协议接入', flyoutID=%q texts=%v",
					tc.name, s.railProjectFlyoutID, tt.Texts())
			}
			saveShotIfRequested(t, "rail-glass-flyout-"+tc.name, tt.Image())

			// 5. Click session inside flyout -> switches directly to that project & session, closes flyout!
			if err := tt.Click("AGY 流式输出协议接入"); err != nil {
				t.Fatalf("%s: click session in flyout failed: %v", tc.name, err)
			}
			tt.Frame()
			settleTesterFrames(tt, 250*time.Millisecond)
			curTh, okCur = s.current()
			if !okCur || curTh.Title != "AGY 流式输出协议接入" || s.railProjectFlyoutID != "" {
				t.Fatalf("%s: expected switched to 'AGY 流式输出协议接入' and flyout closed, got title=%q flyout=%q",
					tc.name, curTh.Title, s.railProjectFlyoutID)
			}

			// 6. Open Akivili flyout and dismiss with Escape -> closes cleanly at 0 FPS.
			if err := tt.Click("Akivili"); err != nil {
				t.Fatalf("%s: click Akivili badge failed: %v", tc.name, err)
			}
			tt.Frame()
			if s.railProjectFlyoutID == "" {
				t.Fatalf("%s: expected Akivili flyout open", tc.name)
			}
			tt.Key(0, ui.KeyEscape)
			tt.Frame()
			settleTesterFrames(tt, 250*time.Millisecond)
			if s.railProjectFlyoutID != "" || tt.FrameRequested() {
				t.Fatalf("%s: expected Escape to close flyout at 0 FPS, flyout=%q pending=%v",
					tc.name, s.railProjectFlyoutID, tt.FrameRequested())
			}
		})
	}
}
