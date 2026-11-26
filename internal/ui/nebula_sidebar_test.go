package ui

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"vortex/internal/app"
	"vortex/internal/domain"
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

	// Settle after smooth ink reveal + fold transition completes -> strictly 0 FPS.
	tt.Advance(1600 * time.Millisecond)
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

	// 1. Reasoning finishes (staying visible inline!) and rapid consecutive commands arrive (rg -> git status --short).
	//    Tool steps fold cleanly below the reasoning block and morph after the 320ms anti-strobe dwell.
	v.history[1].Status = "completed"
	v.history[1].EndedAt = tt.Now()
	v.history = append(v.history,
		domain.Entry{Seq: 3, ID: "tm-rg", RunID: runID, Kind: "tool", Title: `Shell · rg -n "traceRow" internal/ui`, Status: "completed (0)", StartedAt: tt.Now().Add(-500 * time.Millisecond), EndedAt: tt.Now(), Text: "a.go:1:x\n"},
		domain.Entry{Seq: 4, ID: "tm-g1", RunID: runID, Kind: "tool", Title: "Shell · git status --short", Status: "inProgress", StartedAt: tt.Now()},
	)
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
	dir := os.Getenv("AKIVLI_V3_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "trace-motion-1-collapsed", tt)
	}

	// 2. Complete git status -> during 100ms inter-command gap, live bar holds calmly without strobing to 思考中.
	v.history[3].Status = "completed (0)"
	v.history[3].EndedAt = tt.Now()
	tt.Frame()
	tt.Advance(100 * time.Millisecond)
	if !tt.HasText("正在查 git") || !tt.HasText("调用了 2 个工具") {
		t.Fatalf("expected live bar dwell to hold across 100ms inter-command gap, texts=%v", tt.Texts())
	}

	// 3. Start git diff 100ms later -> after 320ms dwell, bar smoothly transitions in-place to 3 tools
	//    with ZERO vertical jump across the command switch!
	v.history = append(v.history,
		domain.Entry{Seq: 5, ID: "tm-g2", RunID: runID, Kind: "tool", Title: "Shell · git diff --stat", Status: "inProgress", StartedAt: tt.Now()},
	)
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
	if dir != "" {
		saveSnapshot(t, dir, "trace-motion-2-expanded", tt)
	}
	if err := tt.Click("正在工作"); err != nil {
		t.Fatalf("collapse live work bar: %v", err)
	}
	for range 20 {
		tt.Advance(16 * time.Millisecond)
	}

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
	tt.Advance(1600 * time.Millisecond)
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
			if !tt.HasText("Vortex") {
				t.Fatalf("expected full wordmark 'Vortex', texts=%v", tt.Texts())
			}
			wordBounds, okWord := tt.Find("Vortex")
			if !okWord {
				t.Fatal("expected bounds for 'Vortex' wordmark")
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

func TestVortexEscapeOrbitBrandAssetsAndHero(t *testing.T) {
	if len(vortexMacDockIconPNG) < 1000 || string(vortexMacDockIconPNG[:8]) != "\x89PNG\r\n\x1a\n" {
		t.Fatalf("expected valid embedded macOS Dock PNG icon, got %d bytes", len(vortexMacDockIconPNG))
	}
	if len(vortexWinAppIconPNG) < 1000 || string(vortexWinAppIconPNG[:8]) != "\x89PNG\r\n\x1a\n" {
		t.Fatalf("expected valid embedded Windows/Linux PNG icon, got %d bytes", len(vortexWinAppIconPNG))
	}
	if vortexBrandIcon == nil {
		t.Fatal("expected monochrome Vortex v6 SVG brand icon to parse cleanly")
	}

	// Verify OKLCH theme-adaptive Vortex v6 derivation achieves >= 3:1 contrast, parses cleanly,
	// and dynamically renders valid theme-specific macOS Dock & Windows/Linux PNG icons across
	// every theme preset in both Light and Dark modes.
	seenDockPNG := make(map[string]string)
	for _, pr := range themePresets {
		for _, dark := range []bool{false, true} {
			p := resolvePalette(pr.ID, dark, ui.Preferences{})
			acc := frostedOpaqueFallback(paletteBrandAccent(p))
			bg := paletteBrandSurface(p)
			tk := deriveVortexMarkTokens(acc, bg, dark)
			if cr := vxContrast(vxHexToRGB(tk.Mono), vxColorToRGB(bg)); cr < 2.95 {
				t.Fatalf("theme %s (dark=%v) derived mono %s has low contrast %.2f against %+v", pr.ID, dark, tk.Mono, cr, bg)
			}
			if vortexBrandSVGForPalette(p, false) == nil || vortexBrandSVGForPalette(p, true) == nil {
				t.Fatalf("theme %s (dark=%v) returned nil brand SVG", pr.ID, dark)
			}
			macPNG := vortexAppIconPNG(p, true)
			if len(macPNG) < 2000 || string(macPNG[:8]) != "\x89PNG\r\n\x1a\n" {
				t.Fatalf("theme %s (dark=%v) returned invalid dynamic macOS Dock PNG (%d bytes)", pr.ID, dark, len(macPNG))
			}
			winPNG := vortexAppIconPNG(p, false)
			if len(winPNG) < 1000 || string(winPNG[:8]) != "\x89PNG\r\n\x1a\n" {
				t.Fatalf("theme %s (dark=%v) returned invalid dynamic Windows/Linux PNG (%d bytes)", pr.ID, dark, len(winPNG))
			}
			mode := "light"
			if dark {
				mode = "dark"
			}
			key := pr.ID + "-" + mode
			seenDockPNG[key] = string(macPNG)
			if dir := os.Getenv("AKIVLI_DOCK_ICON_SNAPSHOT_DIR"); dir != "" {
				if err := os.WriteFile(filepath.Join(dir, "dock-icon-"+key+".png"), macPNG, 0o644); err != nil {
					t.Fatalf("write dock icon preview %s: %v", key, err)
				}
			}
		}
	}
	if len(themePresets) != 2 {
		t.Fatalf("expected exactly 2 theme presets (FireFly and Nebula Glass), got %d: %+v", len(themePresets), themePresets)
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

			if !tt.HasText("Vortex") {
				t.Fatalf("expected Vortex wordmark in %s", tc.name)
			}
			if tt.HasText("已就绪") || tt.HasText("需登录") {
				t.Fatalf("home page should not display runtime readiness pills, texts=%v", tt.Texts())
			}
			if dir := os.Getenv("AKIVLI_BRAND_SNAPSHOT_DIR"); dir != "" {
				saveSnapshot(t, dir, "vortex-v6-brand-"+tc.name, tt)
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
		if rows[i].kind == timelineRowWorkHeader && rows[i].runID == runID {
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
	tt := ui.NewTester(s.view, 1280, 860)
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

	dir := os.Getenv("AKIVLI_SUBAGENT_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "sub-1-collapsed-content-first-light", tt)
	}

	// 3. Expanded state: unified trace with ZERO divider row, deduplicated names, zero /root/ noise, zero raw markdown URLs.
	v.expanded["work-hdr/"+runID] = true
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
	if dir != "" {
		saveSnapshot(t, dir, "sub-2-expanded-unified-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "sub-3-expanded-unified-dark", tt)
		s.prefs.Appearance = "light"
		tt.Frame()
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
	if dir != "" {
		saveSnapshot(t, dir, "sub-4-panel-open-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "sub-5-panel-open-dark", tt)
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

	if dir := os.Getenv("AKIVLI_INTR_SNAPSHOT_DIR"); dir != "" {
		saveSnapshot(t, dir, "intr-1-collapsed-light", tt)
		v.expanded["work-hdr/run-stop-1"] = true
		tt.Frame()
		saveSnapshot(t, dir, "intr-2-expanded-light", tt)
		s.prefs.Appearance = "dark"
		tt.Frame()
		saveSnapshot(t, dir, "intr-3-expanded-dark", tt)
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
	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	// 1. Subagent side panel smoothly animates open and closed.
	s.selectedSubagentID = "a-sub"
	s.subagentPanelOpen = true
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
	s.subagentPanelOpen = false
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
	s.selectedSubagentID = "a-sub"
	s.subagentPanelOpen = true
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = true
	s.imageViewer.open = true
	tt.Frame()
	tt.Advance(260 * time.Millisecond)
	if !tt.HasText("Feynman") {
		t.Fatal("expected Thread 1 subagent panel visible before switching threads")
	}

	// 3. Switch to Thread 2: ALL session-scoped sidebars/drawers MUST close immediately with zero ghosting,
	// while the global left navigation sidebar stays open.
	s.selectThread(th2)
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
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = true
	s.subagentPanelOpen = true
	tt.Frame()
	s.openNew()
	if s.subagentPanelOpen || s.prefs.ShowWorkspace || s.prefs.ShowChecks {
		t.Fatalf("openNew must close all session-scoped side panels: sub=%v ws=%v chk=%v",
			s.subagentPanelOpen, s.prefs.ShowWorkspace, s.prefs.ShowChecks)
	}

	// 5. Left navigation sidebar smoothly morphs between expanded card and 48px minimal icon rail via Cmd+B.
	s.composingNew = false
	s.selectThread(th2)
	tt.Frame()
	s.prefs.SidebarHidden = true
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

	tt := ui.NewTester(s.view, 1280, 820)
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
	tt.Press(cx, cy)
	tt.Move(cx+60, cy)
	tt.Release(cx+60, cy)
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
	tt.Press(cx, cy)
	tt.Move(cx-240, cy)
	tt.Release(cx-240, cy)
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
	if tt.FramePending() {
		t.Fatal("expected magnetic collapse animation to settle cleanly to 0 FPS")
	}

	// 3. Dragging rightward from 48px rail past 108px expands smoothly back to remembered width.
	cx = splitAfterSnap.Bounds.X + splitAfterSnap.Bounds.W/2
	cy = splitAfterSnap.Bounds.Y + splitAfterSnap.Bounds.H/2
	tt.Press(cx, cy)
	tt.Move(cx+90, cy)
	tt.Release(cx+90, cy)
	tt.Frame()
	tt.Advance(520 * time.Millisecond)
	if s.prefs.SidebarHidden {
		t.Fatal("expected dragging right from 48px rail past 108px to expand sidebar")
	}
	if !tt.HasText("全部项目") || !tt.HasText("仅看运行中") {
		t.Fatal("expected expanded sidebar controls restored after drag-out")
	}
	if tt.FramePending() {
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
	snapDir := os.Getenv("AKIVLI_FUSED_SNAPSHOT_DIR")
	for _, preset := range themePresets {
		for _, appearance := range []string{"light", "dark"} {
			s.prefs.Theme = preset.ID
			s.prefs.Appearance = appearance
			s.prefs.Sidebar = sidebarDefaultWidth
			s.prefs.SidebarHidden = false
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
			if snapDir != "" && (preset.ID == "spring-missive" || preset.ID == "nebula") {
				saveSnapshot(t, snapDir, fmt.Sprintf("fused-%s-expanded-%s", preset.ID, appearance), tt)
			}

			s.prefs.SidebarHidden = true
			tt.Frame()
			if _, okBtn := tt.AccessByRole(ui.RoleButton, "展开侧边栏"); !okBtn {
				t.Fatalf("preset %s (%s) collapsed 48px rail missing expand button", preset.ID, appearance)
			}
			if snapDir != "" && (preset.ID == "spring-missive" || preset.ID == "nebula") {
				saveSnapshot(t, snapDir, fmt.Sprintf("fused-%s-rail-%s", preset.ID, appearance), tt)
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

	// Mid-flight (160ms): inside circle near button is dark, far top-right corner outside circle is still light!
	tt.Advance(160 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected outward circular wave to keep animating at 160ms")
	}
	img := tt.Image()
	insidePx := img.RGBAAt(int(wantOX), int(wantOY))
	outsidePx := img.RGBAAt(1240, 28)
	if insidePx.R > 90 || insidePx.G > 90 || insidePx.B > 110 {
		t.Fatalf("expected dark theme revealed inside expanding circle near origin, got rgba=%+v", insidePx)
	}
	if outsidePx.R < 180 || outsidePx.G < 180 || outsidePx.B < 180 {
		t.Fatalf("expected old light theme still visible outside expanding circle at far corner, got rgba=%+v", outsidePx)
	}
	if snapDir := os.Getenv("AKIVLI_WAVE_SNAPSHOT_DIR"); snapDir != "" {
		saveSnapshot(t, snapDir, "theme-wave-mid-light-to-dark", tt)
	}

	// After 380ms duration finishes: wave clears cleanly and settles strictly to 0 FPS.
	tt.Advance(320 * time.Millisecond)
	if s.themeWave.active {
		t.Fatal("expected circular wave state cleared after completion")
	}
	if tt.FramePending() {
		t.Fatal("expected appearance wave to settle strictly to 0 FPS after completion")
	}
	settledFarPx := tt.Image().RGBAAt(1240, 28)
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
	dir := os.Getenv("AKIVLI_SIDEBAR_PROJ_SNAPSHOT_DIR")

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

			for _, want := range []string{"order-svc", "master", "Akivili", "main", "bc-core-h5", "lobe-workbench", "失败"} {
				if !tt.HasText(want) {
					t.Fatalf("%s sidebar/topbar missing expected project/branch/status text %q (texts=%v)", tc.name, want, tt.Texts())
				}
			}

			// Verify project names sit calmly inside the secondary metadata subline of each compact
			// 2-line card (below the primary title, never squeezed down to tiny widths even on narrow
			// sidebars or failed/live rows with long branches).
			for _, pair := range []struct {
				proj, title string
				minW        float32
				maxCardH    float32
			}{
				{proj: "order-svc", title: "排查线上支付回调延迟", minW: 44, maxCardH: 66},
				{proj: "bc-core-h5", title: "分析一下这个项目", minW: 48, maxCardH: 56},
				{proj: "lobe-workbench", title: "初始化仓库脚手架", minW: 64, maxCardH: 52},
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
					t.Fatalf("%s expected compact 2-line card %q height <= %.1f, got %.1f", tc.name, pair.title, pair.maxCardH, card.Bounds.H)
				}
				cardMidY := card.Bounds.Y + card.Bounds.H*0.45
				if pb.Y < cardMidY || pb.Y+pb.H > card.Bounds.Y+card.Bounds.H {
					t.Fatalf("%s expected quiet project label %q inside lower metadata subline of card %q (projY=%.1f..%.1f cardY=%.1f..%.1f)", tc.name, pair.proj, pair.title, pb.Y, pb.Y+pb.H, card.Bounds.Y, card.Bounds.Y+card.Bounds.H)
				}
			}

			if tc.hoverTitle != "" {
				cardIdle, okCard := tt.AccessByRole(ui.RoleButton, tc.hoverTitle)
				if !okCard {
					t.Fatalf("%s missing hover target card %q", tc.name, tc.hoverTitle)
				}
				tt.Move(cardIdle.Bounds.X+cardIdle.Bounds.W*0.5, cardIdle.Bounds.Y+cardIdle.Bounds.H*0.5)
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

			if dir != "" {
				saveSnapshot(t, dir, "sidebar-proj-"+tc.name, tt)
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
		{ID: "p-shark", Name: "shark-cmdb", Path: "/code/shark-cmdb", Branch: "master"},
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

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	// Prime initial layout + row mount animations so row bounds are captured and settle cleanly to 0 FPS.
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("initial sidebar selection should settle cleanly at 0 FPS without startup fly-in")
	}
	if !s.sidebarGlideActive {
		t.Fatal("expected sidebar selection glide to be active after row bounds are captured")
	}

	dir := os.Getenv("AKIVLI_SWITCH_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "session-switch-1-before", tt)
	}

	// 1. Click sw-1 (moving upward from sw-3 -> sw-1): must animate smoothly mid-flight!
	row1, okRow1 := tt.AccessByRole(ui.RoleButton, "查一下线上最近两个月 CPU 趋势")
	if !okRow1 {
		t.Fatal("missing target sidebar row sw-1")
	}
	tt.ClickAt(row1.Bounds.X+row1.Bounds.W*0.5, row1.Bounds.Y+row1.Bounds.H*0.5)
	tt.Frame()
	if s.selected != "sw-1" {
		t.Fatalf("expected selected=sw-1 after click, got %q", s.selected)
	}
	if s.sessionSwitchDir >= 0 {
		t.Fatalf("switching upward (sw-3 -> sw-1) should record upward direction (-1), got %.1f", s.sessionSwitchDir)
	}
	tt.Advance(65 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected sidebar highlight glide and stage cross-fade to be actively animating at 65ms")
	}
	if dir != "" {
		saveSnapshot(t, dir, "session-switch-2-mid-glide", tt)
	}

	// 2. After ~480ms, spring glide + 210ms stage transition must settle strictly to 0 FPS!
	tt.Advance(480 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("expected session switch animation to settle cleanly to 0 FPS")
	}
	if !tt.HasText("已完成最近两个月 CPU 趋势分析。") {
		t.Fatalf("expected sw-1 conversation content visible after switch, texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "session-switch-3-settled", tt)
	}

	// 3. Switch downward (sw-1 -> sw-3): records downward direction (+1) and animates smoothly.
	row3, okRow3 := tt.AccessByRole(ui.RoleButton, "分析一下这个项目")
	if !okRow3 {
		t.Fatal("missing target sidebar row sw-3")
	}
	tt.ClickAt(row3.Bounds.X+row3.Bounds.W*0.5, row3.Bounds.Y+row3.Bounds.H*0.5)
	tt.Frame()
	if s.sessionSwitchDir <= 0 {
		t.Fatalf("switching downward (sw-1 -> sw-3) should record downward direction (+1), got %.1f", s.sessionSwitchDir)
	}
	tt.Advance(60 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected downward session switch to animate smoothly at 60ms")
	}
	tt.Advance(480 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("expected downward session switch to settle cleanly to 0 FPS")
	}

	// 4. Open New Session: sidebar selection fades out smoothly and settles to 0 FPS
	// after the one-shot composer focus activation marquee finishes.
	s.openNew()
	tt.Frame()
	tt.Advance(50 * time.Millisecond)
	if !tt.FramePending() {
		t.Fatal("expected transition to New Session to animate smoothly at 50ms")
	}
	tt.Advance(composerMarqueeSweepDuration + 320*time.Millisecond)
	if tt.FramePending() {
		t.Fatal("expected New Session transition to settle cleanly to 0 FPS")
	}

	// 5. ReduceMotion=true: switching sessions completes instantaneously at 0 FPS.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	s.selectThread(s.snapshot.Threads[0])
	tt.Frame()
	if tt.FramePending() {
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

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("initial loaded thread should settle cleanly at 0 FPS")
	}

	dir := os.Getenv("AKIVLI_SWITCH_SNAPSHOT_DIR")

	// 1. Click uncached thread async-1: must NOT flash empty welcome screen; shows skeleton after 45ms grace.
	row1, okRow1 := tt.AccessByRole(ui.RoleButton, "排查线上定时任务堆积")
	if !okRow1 {
		t.Fatal("missing target sidebar row async-1")
	}
	genBeforeLoad := s.contentRevealGen
	tt.ClickAt(row1.Bounds.X+row1.Bounds.W*0.5, row1.Bounds.Y+row1.Bounds.H*0.5)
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
	if dir != "" {
		saveSnapshot(t, dir, "async-switch-1-skeleton", tt)
	}

	// 2. Daemon delivers async snapshot for async-1 -> MUST trigger content reveal animation right now!
	s.useSnapshot("async-1", domain.Snapshot{
		Projects: projects,
		Threads:  threads,
		Runs:     runs,
		Timeline: []domain.Entry{
			{Seq: 1, ID: "a1-in", RunID: "r-a1", Kind: "input", Text: "排查线上定时任务堆积"},
			{Seq: 2, ID: "a1-out", RunID: "r-a1", Kind: "assistant", Status: "completed", Text: "已定位到消费线程池阻塞导致任务堆积，并提交修复方案。"},
		},
	})
	if !s.session("async-1").timelineLoaded {
		t.Fatal("expected async-1 timelineLoaded=true after useSnapshot")
	}
	if s.contentRevealGen != genBeforeLoad+1 {
		t.Fatalf("expected useSnapshot to trigger contentRevealGen (%d -> %d)", genBeforeLoad, s.contentRevealGen)
	}

	tt.Frame()
	tt.Advance(70 * time.Millisecond)
	if !s.contentRevealAnim.active || !tt.FramePending() {
		t.Fatal("expected loaded conversation content to be actively animating at 70ms after async snapshot arrival")
	}
	if dir != "" {
		saveSnapshot(t, dir, "async-switch-2-mid-reveal", tt)
	}

	// 3. After reveal duration (260ms), animation must settle strictly to 0 FPS!
	tt.Advance(260 * time.Millisecond)
	if s.contentRevealAnim.active || tt.FramePending() {
		t.Fatal("expected async content reveal animation to settle cleanly to 0 FPS")
	}
	if !tt.HasText("已定位到消费线程池阻塞导致任务堆积，并提交修复方案。") {
		t.Fatalf("expected loaded async-1 message text visible, texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "async-switch-3-settled", tt)
	}

	// 4. Subsequent snapshot refresh for the already-loaded thread must NOT re-trigger reveal animation.
	genAfterLoad := s.contentRevealGen
	s.useSnapshot("async-1", domain.Snapshot{
		Projects: projects,
		Threads:  threads,
		Runs:     runs,
		Timeline: []domain.Entry{
			{Seq: 1, ID: "a1-in", RunID: "r-a1", Kind: "input", Text: "排查线上定时任务堆积"},
			{Seq: 2, ID: "a1-out", RunID: "r-a1", Kind: "assistant", Status: "completed", Text: "已定位到消费线程池阻塞导致任务堆积，并提交修复方案。"},
		},
	})
	if s.contentRevealGen != genAfterLoad {
		t.Fatal("subsequent snapshot updates on an already-loaded thread must not replay content reveal")
	}

	// 5. Switching back to already-loaded async-2 triggers immediate content reveal without skeleton.
	row2, okRow2 := tt.AccessByRole(ui.RoleButton, "优化页面首屏渲染性能")
	if !okRow2 {
		t.Fatal("missing target sidebar row async-2")
	}
	tt.ClickAt(row2.Bounds.X+row2.Bounds.W*0.5, row2.Bounds.Y+row2.Bounds.H*0.5)
	tt.Frame()
	if s.contentRevealGen != genAfterLoad+1 {
		t.Fatalf("expected switching to cached async-2 to bump contentRevealGen (%d -> %d)", genAfterLoad, s.contentRevealGen)
	}
	tt.Advance(60 * time.Millisecond)
	if !s.contentRevealAnim.active || !tt.FramePending() {
		t.Fatal("expected cached session switch to animate content reveal at 60ms")
	}
	tt.Advance(320 * time.Millisecond)
	if s.contentRevealAnim.active || tt.FramePending() {
		t.Fatal("expected cached session switch reveal to settle cleanly to 0 FPS")
	}

	// 6. ReduceMotion skips content reveal motion instantaneously.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	s.selectThread(threads[0])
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

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("initial load-earlier button state should settle at 0 FPS")
	}
	if !tt.HasText("加载更早消息") {
		t.Fatalf("expected '加载更早消息' button, texts=%v", tt.Texts())
	}

	dir := os.Getenv("AKIVLI_LOAD_OLDER_SNAPSHOT_DIR")
	if dir != "" {
		saveSnapshot(t, dir, "load-older-1-idle", tt)
	}

	// 1. Fetching state shows spinning loader + delayed breathing skeleton preview.
	v.fetching = true
	v.fetchingSince = time.Time{}
	tt.Frame()
	tt.Advance(140 * time.Millisecond)
	if !tt.HasText("正在加载更早消息…") {
		t.Fatalf("expected '正在加载更早消息…' while fetching, texts=%v", tt.Texts())
	}
	if !tt.FramePending() {
		t.Fatal("expected spinning loader and skeleton preview to animate while fetching")
	}
	if dir != "" {
		saveSnapshot(t, dir, "load-older-2-fetching", tt)
	}

	// 2. Deliver earlier messages -> triggers staggered cascading reveal animation!
	s.applyLoadedHistory(v, app.History{
		HasOlder: true,
		Entries: []domain.Entry{
			{Seq: 1, ID: "old-in", RunID: "run-old", Kind: "input", Text: "帮我分析线上接口慢查询"},
			{Seq: 2, ID: "old-out", RunID: "run-old", Kind: "assistant", Status: "completed", Text: "慢查询集中在订单明细表缺少联合索引，已生成迁移脚本。"},
		},
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	if !v.olderReveal.active || !tt.FramePending() {
		t.Fatal("expected newly loaded earlier messages to cascade-animate at 90ms")
	}
	if dir != "" {
		saveSnapshot(t, dir, "load-older-3-mid-cascade", tt)
	}

	// 3. After stagger + reveal completes, settles strictly to 0 FPS!
	tt.Advance(460 * time.Millisecond)
	if v.olderReveal.active || tt.FramePending() {
		t.Fatal("expected earlier messages cascade animation to settle cleanly to 0 FPS")
	}
	if !tt.HasText("慢查询集中在订单明细表缺少联合索引，已生成迁移脚本。") {
		t.Fatalf("expected earlier message text visible after load, texts=%v", tt.Texts())
	}
	if dir != "" {
		saveSnapshot(t, dir, "load-older-4-settled", tt)
	}

	// 4. ReduceMotion skips cascade animation instantaneously at 0 FPS.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	s.applyLoadedHistory(v, app.History{
		HasOlder: false,
		Entries: []domain.Entry{
			{Seq: 0, ID: "oldest-in", RunID: "run-old", Kind: "input", Text: "最早一条消息"},
		},
	})
	tt.Frame()
	if v.olderReveal.active || tt.FramePending() {
		t.Fatal("expected 0 pending frames under ReduceMotion when loading earlier messages")
	}
}
