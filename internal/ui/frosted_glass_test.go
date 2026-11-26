package ui

import (
	"image"
	"math"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"

	"vortex/internal/domain"
)

func TestFrostedGlassHierarchyAndReduceTransparency(t *testing.T) {
	now := time.Now().UTC()
	dir := os.Getenv("AKIVLI_GLASS_SNAPSHOT_DIR")

	buildScene := func(themeID, appearance string) *desktop {
		s := demoDesktop()
		s.prefs.Theme = themeID
		s.prefs.Appearance = appearance
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)
		s.snapshot.Runs = []domain.Run{
			{ID: "r1", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-5 * time.Minute), StartedAt: now.Add(-5 * time.Minute), FinishedAt: now.Add(-4 * time.Minute)},
			{ID: "r2", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-3 * time.Minute), StartedAt: now.Add(-3 * time.Minute), FinishedAt: now.Add(-2 * time.Minute)},
			{ID: "r3", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-1 * time.Minute), StartedAt: now.Add(-1 * time.Minute), FinishedAt: now.Add(-20 * time.Second)},
		}
		v := s.session(s.selected)
		v.history = []domain.Entry{
			{Seq: 1, ID: "g-in-1", RunID: "r1", Kind: "input", Title: "User", Text: "适当增加一些毛玻璃特效看看，保持文字高可读性与零空闲 GPU 占用。"},
			{Seq: 2, ID: "g-asst-1", RunID: "r1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已构建三层磨砂玻璃材质系统：\n\n- **Tier 1 外壳层**：顶部命令栏、左侧可缩放悬浮侧边栏 / 48px 图标轨、右侧工作区浮岛、悬浮会话标题栏\n- **Tier 2 悬浮对话层**：悬浮输入栏、执行轨道舱、回到底部胶囊（滚动内容透过磨砂玻璃柔和弥散）\n- **Tier 3 浮层与指令面板**：配额速览、会话遥测、上下文窗口、模型选择、⌘K 命令面板\n\n```go\ntype frostedMaterial struct {\n    Radius   float32\n    Tint     ui.Color\n    Fallback ui.Color\n}\n```"},
			{Seq: 3, ID: "g-in-2", RunID: "r2", Kind: "input", Title: "User", Text: "再核查一下滚动内容穿过顶部会话栏与底部悬浮输入框时的毛玻璃弥散效果。"},
			{Seq: 4, ID: "g-asst-2", RunID: "r2", Kind: "assistant", Title: "Claude Code", Status: "completed", Text: "对话时间线在顶部和底部均预留了安全内边距：\n\n1. 顶部 `atelier-island-hdr` 悬浮于时间线之上，滚动时气泡与代码块柔和渗入磨砂顶栏。\n2. 底部悬浮输入栏与回到底部胶囊采用 `Radius: 18` 高斯模糊与顶部柔光镜面边缘。\n\n```ts\nexport const glassTiers = {\n  shell: { radius: 16, lightAlpha: 0.68, darkAlpha: 0.66 },\n  dock:  { radius: 18, lightAlpha: 0.68, darkAlpha: 0.66 },\n  popup: { radius: 20, lightAlpha: 0.78, darkAlpha: 0.76 },\n};\n```"},
			{Seq: 5, ID: "g-in-3", RunID: "r3", Kind: "input", Title: "User", Text: "确认开启系统「降低透明度」时的无障碍回落与 0 FPS 空闲保障。"},
			{Seq: 6, ID: "g-asst-3", RunID: "r3", Kind: "assistant", Title: "Codex", Status: "completed", Text: "全部材质统一通过 `frostedMaterial` 渲染：开启系统「降低透明度」时自动切换至实心 `Fallback`，静止后严格保持 0 FPS，不额外消耗 GPU。"},
		}
		return s
	}

	for _, tc := range []struct {
		theme      string
		appearance string
	}{
		{"spring-missive", "light"},
		{"spring-missive", "dark"},
		{"nebula", "light"},
		{"nebula", "dark"},
	} {
		t.Run(tc.theme+"-"+tc.appearance, func(t *testing.T) {
			s := buildScene(tc.theme, tc.appearance)
			tt := ui.NewTester(s.view, 1360, 860)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			tt.Frame()
			// Scroll to middle so messages & code blocks sit underneath BOTH the top frosted
			// session header AND the bottom frosted composer + jump pill!
			s.session(s.selected).list.ScrollTo(1, ui.Start)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)

			if tt.FramePending() {
				t.Fatalf("%s/%s idle frosted workbench must settle strictly to 0 FPS", tc.theme, tc.appearance)
			}
			glassImg := tt.Image()

			if dir != "" {
				saveSnapshot(t, dir, "glass-"+tc.theme+"-"+tc.appearance+"-main", tt)
			}

			// Verify ReduceTransparency cleanly switches frosted panes to crisp opaque fallbacks.
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: true, TextScale: 1})
			tt.Frame()
			if tt.FramePending() {
				t.Fatalf("%s/%s ReduceTransparency workbench must settle to 0 FPS", tc.theme, tc.appearance)
			}
			opaqueImg := tt.Image()

			// Sample across the frosted composer & top session header regions: blur+translucent glass
			// over scrolled content should differ visibly from the solid ReduceTransparency fallback.
			diffPixels := 0
			for y := 690; y < 810; y += 4 {
				for x := 460; x < 1120; x += 8 {
					a := glassImg.RGBAAt(x, y)
					b := opaqueImg.RGBAAt(x, y)
					if a != b {
						diffPixels++
					}
				}
			}
			if diffPixels == 0 {
				t.Fatalf("%s/%s expected frosted glass composer to differ visibly from ReduceTransparency opaque fallback", tc.theme, tc.appearance)
			}

			// Verify glass stays LIVE during active scrolling (never snaps opaque while moving!).
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			tt.Scroll(760, 420, 0, 120)
			v := s.session(s.selected)
			if v.scrollUntil.IsZero() {
				t.Fatalf("%s/%s expected scroll tracking to register active scroll", tc.theme, tc.appearance)
			}
			midScrollGlassImg := tt.Image()
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: true, TextScale: 1})
			tt.Frame()
			midScrollOpaqueImg := tt.Image()
			hdrDiff, cmpDiff := 0, 0
			for y := 58; y < 92; y += 2 {
				for x := 340; x < 1260; x += 6 {
					if midScrollGlassImg.RGBAAt(x, y) != midScrollOpaqueImg.RGBAAt(x, y) {
						hdrDiff++
					}
				}
			}
			for y := 690; y < 810; y += 4 {
				for x := 460; x < 1120; x += 8 {
					if midScrollGlassImg.RGBAAt(x, y) != midScrollOpaqueImg.RGBAAt(x, y) {
						cmpDiff++
					}
				}
			}
			if hdrDiff == 0 || cmpDiff == 0 {
				t.Fatalf("%s/%s glass must stay live while actively scrolling (hdrDiff=%d cmpDiff=%d)", tc.theme, tc.appearance, hdrDiff, cmpDiff)
			}
			// Let the 150ms scroll tracking timer settle cleanly to 0 FPS.
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			tt.Advance(220 * time.Millisecond)

			// Restore glass and snapshot Quota Popover, Permission Dropdown, and Command Palette in Spring Light & Dark.
			if dir != "" && tc.theme == "spring-missive" {
				tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
				tt.Frame()
				if err := tt.Click("配额速览"); err != nil {
					t.Fatalf("click quota pill: %v", err)
				}
				tt.Advance(240 * time.Millisecond)
				saveSnapshot(t, dir, "glass-"+tc.theme+"-"+tc.appearance+"-quota", tt)
				s.quotaPopOpen = false
				s.composerPermMenuOpen = true
				tt.Frame()
				tt.Advance(240 * time.Millisecond)
				saveSnapshot(t, dir, "glass-"+tc.theme+"-"+tc.appearance+"-dropdown", tt)
				s.composerPermMenuOpen = false
				tt.Advance(260 * time.Millisecond)
				s.paletteOpen = true
				tt.Frame()
				saveSnapshot(t, dir, "glass-"+tc.theme+"-"+tc.appearance+"-palette", tt)
				s.paletteOpen = false
				s.picker.open = true
				tt.Frame()
				saveSnapshot(t, dir, "glass-"+tc.theme+"-"+tc.appearance+"-dialog", tt)
				s.picker.open = false
			}
		})
	}
}

func TestGlassTransparencySliderAndScaling(t *testing.T) {
	// 1. Optical scaling math invariants (0% solid, 60% exact default identity, 100% crystal).
	for _, base := range []float32{0.16, 0.24, 0.38, 0.56, 0.80} {
		if got := scaleGlassTint(base, 0); got != 1.0 {
			t.Fatalf("scaleGlassTint(%v, 0) = %v, want 1.0", base, got)
		}
		if got := scaleGlassTint(base, defaultGlassLevel); math.Abs(float64(got-base)) > 1e-5 {
			t.Fatalf("scaleGlassTint(%v, default) = %v, want %v", base, got, base)
		}
		high := scaleGlassTint(base, 1.0)
		if high >= base || high < 0.04-1e-5 {
			t.Fatalf("scaleGlassTint(%v, 1.0) = %v, want in [0.04, %v)", base, high, base)
		}
	}
	for _, baseC := range []float32{0.38, 0.44, 0.46, 0.52} {
		if got := scaleGlassClarity(baseC, 0); got != 0 {
			t.Fatalf("scaleGlassClarity(%v, 0) = %v, want 0", baseC, got)
		}
		if got := scaleGlassClarity(baseC, defaultGlassLevel); math.Abs(float64(got-baseC)) > 1e-5 {
			t.Fatalf("scaleGlassClarity(%v, default) = %v, want %v", baseC, got, baseC)
		}
		if got := scaleGlassClarity(baseC, 1.0); got <= baseC || got > 0.80+1e-5 {
			t.Fatalf("scaleGlassClarity(%v, 1.0) = %v, want in (%v, 0.80]", baseC, got, baseC)
		}
	}
	if got := scaleGlassBlurRadius(12, 0); got != 0 {
		t.Fatalf("scaleGlassBlurRadius(12, 0) = %v, want 0", got)
	}
	if got := scaleGlassBlurRadius(12, defaultGlassLevel); math.Abs(float64(got-12)) > 1e-5 {
		t.Fatalf("scaleGlassBlurRadius(12, default) = %v, want 12", got)
	}

	// 2. Prefs default backwards compatibility, pointer deep copy, equality, and JSON round-trip.
	var p0 prefs
	if p0.glassTransparency() != defaultGlassTransparency {
		t.Fatalf("unset prefs glassTransparency = %d, want %d", p0.glassTransparency(), defaultGlassTransparency)
	}
	p0.setGlassTransparency(-15)
	if p0.glassTransparency() != 0 {
		t.Fatalf("clamped negative glassTransparency = %d, want 0", p0.glassTransparency())
	}
	pClone := clonePrefs(p0)
	if !prefsEqual(p0, pClone) {
		t.Fatalf("expected clonePrefs to preserve prefsEqual")
	}
	pClone.setGlassTransparency(135)
	if pClone.glassTransparency() != 100 {
		t.Fatalf("clamped >100 glassTransparency = %d, want 100", pClone.glassTransparency())
	}
	if p0.glassTransparency() != 0 {
		t.Fatalf("mutating cloned prefs aliased original GlassTransparency: got %d, want 0", p0.glassTransparency())
	}
	if prefsEqual(p0, pClone) {
		t.Fatalf("expected prefsEqual to detect GlassTransparency 0 vs 100")
	}
	tmpDir := t.TempDir()
	if err := writePrefs(tmpDir, p0); err != nil {
		t.Fatalf("writePrefs(0%%): %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(tmpDir, "layout.json"))
	if err != nil {
		t.Fatalf("read layout.json: %v", err)
	}
	var reloaded prefs
	if err := json.Unmarshal(raw, &reloaded); err != nil {
		t.Fatalf("unmarshal layout.json: %v", err)
	}
	if reloaded.GlassTransparency == nil || reloaded.glassTransparency() != 0 {
		t.Fatalf("expected explicit 0%% to survive JSON round-trip, got ptr=%v val=%d", reloaded.GlassTransparency, reloaded.glassTransparency())
	}

	// 3. End-to-end rendered visual differences across 0% / 60% / 100% + Settings slider & reset.
	now := time.Now().UTC()
	dir := os.Getenv("AKIVLI_GLASS_SLIDER_SNAPSHOT_DIR")

	buildScene := func(appearance string) *desktop {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = appearance
		s.prefs.Language = "zh-Hans"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)
		s.snapshot.Runs = []domain.Run{
			{ID: "r1", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-5 * time.Minute), StartedAt: now.Add(-5 * time.Minute), FinishedAt: now.Add(-4 * time.Minute)},
			{ID: "r2", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-3 * time.Minute), StartedAt: now.Add(-3 * time.Minute), FinishedAt: now.Add(-2 * time.Minute)},
			{ID: "r3", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-1 * time.Minute), StartedAt: now.Add(-1 * time.Minute), FinishedAt: now.Add(-20 * time.Second)},
		}
		v := s.session(s.selected)
		v.history = []domain.Entry{
			{Seq: 1, ID: "gt-in-1", RunID: "r1", Kind: "input", Title: "User", Text: "毛玻璃透明度支持从 0% 实心到 100% 通透自由调节。"},
			{Seq: 2, ID: "gt-asst-1", RunID: "r1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已接入全局可调毛玻璃透明度滑块：\n\n- **0%（纯实心）**：完全关闭模糊与折射，回退至清晰实心卡片\n- **60%（默认平衡）**：与既有视觉校准完全一致\n- **100%（极光通透）**：轻薄底色与高清晰度液态玻璃折射边\n\n```go\np.GlassLevel = float32(s.prefs.glassTransparency()) / 100.0\n```"},
			{Seq: 3, ID: "gt-in-2", RunID: "r2", Kind: "input", Title: "User", Text: "验证悬浮输入框、顶栏以及设置页滑块实时预览是否都能同步变化。"},
			{Seq: 4, ID: "gt-asst-2", RunID: "r2", Kind: "assistant", Title: "Claude Code", Status: "completed", Text: "所有磨砂与液态玻璃材质均通过统一工厂读取 `palette.GlassLevel`，拖动滑块即可实时刷新整个工作台与实时预览卡片。"},
		}
		return s
	}

	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := buildScene(appearance)
			tt := ui.NewTester(s.view, 1360, 860)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			tt.Frame()
			s.session(s.selected).list.ScrollTo(1, ui.Start)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)

			// Capture 60% (default)
			img60 := tt.Image()
			if dir != "" {
				s.composerPermMenuOpen = true
				tt.Frame()
				tt.Advance(240 * time.Millisecond)
				saveSnapshot(t, dir, "slider-"+appearance+"-60pct", tt)
				s.composerPermMenuOpen = false
				tt.Advance(240 * time.Millisecond)
			}

			// Capture 0% (solid opaque)
			s.prefs.setGlassTransparency(0)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("%s 0%% glass must settle strictly to 0 FPS", appearance)
			}
			img0 := tt.Image()
			if dir != "" {
				s.composerPermMenuOpen = true
				tt.Frame()
				tt.Advance(240 * time.Millisecond)
				saveSnapshot(t, dir, "slider-"+appearance+"-0pct", tt)
				s.composerPermMenuOpen = false
				tt.Advance(240 * time.Millisecond)
			}

			// Capture 100% (crystal clear)
			s.prefs.setGlassTransparency(100)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("%s 100%% glass must settle strictly to 0 FPS", appearance)
			}
			img100 := tt.Image()
			if dir != "" {
				s.composerPermMenuOpen = true
				tt.Frame()
				tt.Advance(240 * time.Millisecond)
				saveSnapshot(t, dir, "slider-"+appearance+"-100pct", tt)
				s.composerPermMenuOpen = false
				tt.Advance(240 * time.Millisecond)
			}

			// Verify 0% vs 60% AND 60% vs 100% both produce visible pixel changes in composer & header.
			diff0vs60, diff60vs100 := 0, 0
			for y := 690; y < 810; y += 4 {
				for x := 460; x < 1120; x += 8 {
					a := img0.RGBAAt(x, y)
					b := img60.RGBAAt(x, y)
					c := img100.RGBAAt(x, y)
					if a != b {
						diff0vs60++
					}
					if b != c {
						diff60vs100++
					}
				}
			}
			if diff0vs60 == 0 {
				t.Fatalf("%s expected 0%% vs 60%% glass to differ visibly on composer", appearance)
			}
			if diff60vs100 == 0 {
				t.Fatalf("%s expected 60%% vs 100%% glass to differ visibly on composer", appearance)
			}

			// 4. Open Settings -> General & Appearance, inspect slider, 100% readout, Reset button,
			// AND verify the Settings modal sheet itself responds live to GlassLevel (0% vs 60% vs 100%).
			s.settings = true
			s.settingsTab = 0
			tt.Frame()
			tt.Advance(240 * time.Millisecond)

			if _, ok := tt.Find("毛玻璃透明度"); !ok {
				t.Fatalf("%s expected Settings -> Appearance to render 毛玻璃透明度 row", appearance)
			}
			if _, ok := tt.Find("100%"); !ok {
				t.Fatalf("%s expected Settings slider readout to show full 100%%", appearance)
			}
			settingsImg100 := tt.Image()
			if dir != "" {
				saveSnapshot(t, dir, "settings-"+appearance+"-100pct", tt)
			}

			// Click Reset button -> restores default 60%.
			if err := tt.Click("恢复默认毛玻璃透明度"); err != nil {
				t.Fatalf("%s click reset glass transparency: %v", appearance, err)
			}
			tt.Frame()
			tt.Advance(240 * time.Millisecond)
			if s.prefs.glassTransparency() != defaultGlassTransparency {
				t.Fatalf("%s reset button should restore %d%%, got %d%%", appearance, defaultGlassTransparency, s.prefs.glassTransparency())
			}
			if _, ok := tt.Find("60%"); !ok {
				t.Fatalf("%s expected readout to update back to 60%% after reset", appearance)
			}
			if tt.FramePending() {
				t.Fatalf("%s settings page after reset must settle strictly to 0 FPS", appearance)
			}
			settingsImg60 := tt.Image()
			if dir != "" {
				saveSnapshot(t, dir, "settings-"+appearance+"-60pct", tt)
			}

			// Switch Settings sheet to 0% solid and verify Settings modal sheet + nav rail visibly change.
			s.prefs.setGlassTransparency(0)
			tt.Frame()
			tt.Advance(240 * time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("%s settings page at 0%% must settle strictly to 0 FPS", appearance)
			}
			settingsImg0 := tt.Image()
			if dir != "" {
				saveSnapshot(t, dir, "settings-"+appearance+"-0pct", tt)
			}

			sheetDiff0vs60, sheetDiff60vs100 := 0, 0
			for y := 120; y < 760; y += 8 {
				for x := 100; x < 1200; x += 12 {
					a := settingsImg0.RGBAAt(x, y)
					b := settingsImg60.RGBAAt(x, y)
					c := settingsImg100.RGBAAt(x, y)
					if a != b {
						sheetDiff0vs60++
					}
					if b != c {
						sheetDiff60vs100++
					}
				}
			}
			if sheetDiff0vs60 == 0 || sheetDiff60vs100 == 0 {
				t.Fatalf("%s expected Settings glass sheet to visibly respond across 0%%/60%%/100%% (0vs60=%d 60vs100=%d)", appearance, sheetDiff0vs60, sheetDiff60vs100)
			}

			// Regression guard: Dark settings group cards must stay dark (never wash out to white at 0% or 60%).
			if appearance == "dark" {
				for label, img := range map[string]*image.RGBA{"0%": settingsImg0, "60%": settingsImg60} {
					c := img.RGBAAt(640, 440)
					luma := (int(c.R) + int(c.G) + int(c.B)) / 3
					if luma > 95 {
						t.Fatalf("dark settings card at %s washed out too bright: rgba=%v luma=%d", label, c, luma)
					}
				}
			}
		})
	}
}
