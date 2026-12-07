package ui

import (
	"fmt"
	"image"
	"image/color"
	"math"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

func TestFrostedGlassHierarchyAndReduceTransparency(t *testing.T) {
	now := time.Now().UTC()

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
			scroll := s.session(s.selected).timelineScroll
			scroll.ScrollTo(0, scroll.MaxY()/2)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)

			if tt.FrameRequested() {
				t.Fatalf("%s/%s idle frosted workbench must settle strictly to 0 FPS", tc.theme, tc.appearance)
			}
			glassImg := tt.Image()

			// Verify ReduceTransparency cleanly switches frosted panes to crisp opaque fallbacks.
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: true, TextScale: 1})
			tt.Frame()
			if tt.FrameRequested() {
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
			tt.Scroll(ui.Point{X: 760, Y: 420}, 0, 120)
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
			tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			tt.Frame()
			scroll := s.session(s.selected).timelineScroll
			viewContext.Post(func() { scroll.ScrollTo(0, scroll.MaxY()/2) })
			tt.Frame()
			tt.Advance(220 * time.Millisecond)

			// Capture 60% (default)
			img60 := tt.Image()

			// Capture 0% (solid opaque)
			viewContext.Post(func() { s.setGlassTransparencyPref(0) })
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("%s 0%% glass must settle strictly to 0 FPS", appearance)
			}
			img0 := tt.Image()

			// Capture 100% (crystal clear)
			viewContext.Post(func() { s.setGlassTransparencyPref(100) })
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("%s 100%% glass must settle strictly to 0 FPS", appearance)
			}
			img100 := tt.Image()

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
			viewContext.Post(func() {
				s.setSettingsTab(0)
				s.setSettingsOpen(true)
			})
			tt.Frame()
			tt.Advance(240 * time.Millisecond)

			if _, ok := tt.Find("毛玻璃透明度"); !ok {
				t.Fatalf("%s expected Settings -> Appearance to render 毛玻璃透明度 row", appearance)
			}
			if _, ok := tt.Find("100%"); !ok {
				t.Fatalf("%s expected Settings slider readout to show full 100%%", appearance)
			}
			settingsImg100 := tt.Image()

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
			if tt.FrameRequested() {
				t.Fatalf("%s settings page after reset must settle strictly to 0 FPS", appearance)
			}
			settingsImg60 := tt.Image()

			// Switch Settings sheet to 0% solid and verify Settings modal sheet + nav rail visibly change.
			viewContext.Post(func() { s.setGlassTransparencyPref(0) })
			tt.Frame()
			tt.Advance(240 * time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("%s settings page at 0%% must settle strictly to 0 FPS", appearance)
			}
			settingsImg0 := tt.Image()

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

func TestNewSessionReturnPreservesHeaderTransparency(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.prefs.setGlassTransparency(defaultGlassTransparency)
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	// Install a vivid deep-blue custom wallpaper so any accidental opaque #FCFBF8
	// fallback on atelier-island-hdr is immediately distinguishable by RGB.
	tmpDir := t.TempDir()
	s.settingsDataDir = tmpDir
	s.client.DataDir = tmpDir
	vividPath := filepath.Join(tmpDir, "vivid-wallpaper.png")
	pngData := makeTestWallpaperPNG(t, 256, 160, func(x, y int) color.NRGBA {
		return color.NRGBA{R: 28, G: 96, B: 196, A: 255}
	})
	if err := os.WriteFile(vividPath, pngData, 0o600); err != nil {
		t.Fatalf("write vivid wallpaper: %v", err)
	}
	imported, err := s.importCustomWallpaperFile(vividPath)
	if err != nil {
		t.Fatalf("import vivid wallpaper: %v", err)
	}
	s.applyCustomWallpaperPath(imported)
	s.topToast = topToastState{} // clear transient wallpaper toast so its drop shadow doesn't overlap top of header
	s.setWallpaperBlurPref(defaultWallpaperBlur)

	th1 := s.snapshot.Threads[0]
	th2 := s.snapshot.Threads[1]
	s.setSelected(th1.ID)
	s.session(th1.ID).history = []domain.Entry{
		{Seq: 1, ID: "n-1", RunID: "r-1", Kind: "input", Text: "检查顶部透明状态"},
		{Seq: 2, ID: "n-2", RunID: "r-1", Kind: "assistant", Status: "completed", Text: "返回会话时标题栏应保持透明玻璃态，不应闪烁为实心白色。"},
	}
	s.session(th2.ID).history = []domain.Entry{
		{Seq: 1, ID: "n-3", RunID: "r-2", Kind: "input", Text: "第二个会话"},
		{Seq: 2, ID: "n-4", RunID: "r-2", Kind: "assistant", Status: "completed", Text: "第二个会话内容。"},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, ReduceTransparency: false, TextScale: 1})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)

	// Capture settled translucent header color on th1.
	hdrBefore := tt.Image()
	assertHeaderTranslucent := func(phase string, img *image.RGBA) {
		t.Helper()
		// Sample empty background space inside the 40px atelier-island-hdr (y ≈ 84, right of title).
		for _, x := range []int{620, 780, 960} {
			c := img.RGBAAt(x, 84)
			// Opaque #FCFBF8 fallback is RGB(252, 251, 248); with deep-blue wallpaper showing through,
			// the red channel must stay well below 245 and blue must exceed red.
			if c.R >= 245 && c.G >= 245 && c.B >= 242 {
				t.Fatalf("%s: atelier-island-hdr rendered opaque white fallback at x=%d: rgba=%+v", phase, x, c)
			}
			if c.B <= c.R {
				t.Fatalf("%s: atelier-island-hdr lost blue wallpaper translucency at x=%d: rgba=%+v", phase, x, c)
			}
		}
	}
	assertHeaderTranslucent("initial-settled", hdrBefore)

	// 1. Switch to New Session (新建会话), let it settle, then switch back to th1 AND th2.
	viewContext.Post(func() { s.openNew() })
	tt.Frame()
	tt.Advance(300 * time.Millisecond)
	if !s.composingNew {
		t.Fatal("expected composingNew=true after openNew")
	}

	// Switch from New Session back to th1: Frame 1 MUST keep settled translucent header (stageAnim inactive).
	viewContext.Post(func() { s.selectThread(th1) })
	tt.Frame()
	if s.workbench.stageAnim.active {
		t.Fatal("returning from New Session to an existing session must not activate stageAnim and bypass header glass")
	}
	frame1Img := tt.Image()
	assertHeaderTranslucent("return-from-new-session-frame1", frame1Img)
	saveShotIfRequested(t, "header-return-from-new-session-frame1", frame1Img)

	// Mid-reveal frame (60ms) must also stay translucent.
	tt.Advance(60 * time.Millisecond)
	assertHeaderTranslucent("return-from-new-session-60ms", tt.Image())

	// Also verify New Session -> a DIFFERENT session (th2) stays translucent on Frame 1.
	viewContext.Post(func() { s.openNew() })
	tt.Frame()
	tt.Advance(260 * time.Millisecond)
	viewContext.Post(func() { s.selectThread(th2) })
	tt.Frame()
	if s.workbench.stageAnim.active {
		t.Fatal("switching from New Session to another session must not activate stageAnim")
	}
	assertHeaderTranslucent("return-from-new-session-to-th2-frame1", tt.Image())

	// 2. Also verify returning from Task Board -> Session stays translucent on Frame 1.
	viewContext.Post(func() { s.setWorkbenchMode(workbenchBoard) })
	tt.Frame()
	tt.Advance(260 * time.Millisecond)
	viewContext.Post(func() { s.selectThread(th1) })
	tt.Frame()
	if s.workbench.stageAnim.active {
		t.Fatal("returning from Task Board to a session must not activate stageAnim")
	}
	assertHeaderTranslucent("return-from-board-frame1", tt.Image())
}

// TestAppearanceTogglePreservesHeaderGlassWithoutOpaqueFlash guards against
// atelier-island-hdr flashing to a solid opaque fallback during the 380ms Light <-> Dark
// theme reveal wave and then popping/re-rendering back to frosted glass once the wave ends.
func TestAppearanceTogglePreservesHeaderGlassWithoutOpaqueFlash(t *testing.T) {
	now := time.Now().UTC()

	setupScene := func(withWallpaper bool) (*desktop, *ui.Tester) {
		t.Helper()
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "dark"
		s.prefs.Language = "zh-Hans"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.prefs.setGlassTransparency(defaultGlassTransparency)
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)

		if withWallpaper {
			tmpDir := t.TempDir()
			s.settingsDataDir = tmpDir
			s.client.DataDir = tmpDir
			vividPath := filepath.Join(tmpDir, "vivid-wallpaper.png")
			pngData := makeTestWallpaperPNG(t, 256, 160, func(x, y int) color.NRGBA {
				return color.NRGBA{R: 28, G: 96, B: 196, A: 255}
			})
			if err := os.WriteFile(vividPath, pngData, 0o600); err != nil {
				t.Fatalf("write vivid wallpaper: %v", err)
			}
			imported, err := s.importCustomWallpaperFile(vividPath)
			if err != nil {
				t.Fatalf("import vivid wallpaper: %v", err)
			}
			s.applyCustomWallpaperPath(imported)
			s.setWallpaperBlurPref(defaultWallpaperBlur)
		}

		// Populate enough conversation content that text sits directly behind the
		// floating 40px atelier-island-hdr so both translucency and live blur are exercised.
		var entries []domain.Entry
		for i := 1; i <= 8; i++ {
			entries = append(entries,
				domain.Entry{Seq: int64(i*2 - 1), ID: fmt.Sprintf("in-%d", i), RunID: fmt.Sprintf("r-%d", i), Kind: "input", Text: "检查亮暗切换时标题栏磨砂玻璃的连续性"},
				domain.Entry{Seq: int64(i * 2), ID: fmt.Sprintf("as-%d", i), RunID: fmt.Sprintf("r-%d", i), Kind: "assistant", Status: "completed", Text: "切换暗色和亮色外观时，标题栏应保持实时磨砂透明玻璃态，不应在 380ms 波纹期间闪烁为实心色块再二次重绘。"},
			)
		}
		v := s.session(s.selected)
		v.history = entries

		tt := ui.NewTester(s.view, 1360, 860)
		tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, ReduceTransparency: false, TextScale: 1})
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		return s, tt
	}

	for _, tc := range []struct {
		name          string
		withWallpaper bool
	}{
		{name: "default-firefly", withWallpaper: false},
		{name: "vivid-wallpaper", withWallpaper: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, tt := setupScene(tc.withWallpaper)

			for _, target := range []struct {
				appearance string
				btnLabel   string
			}{
				{appearance: "light", btnLabel: "切换到浅色外观"},
				{appearance: "dark", btnLabel: "切换到深色外观"},
			} {
				if err := tt.Click(target.btnLabel); err != nil {
					t.Fatalf("click %s: %v", target.btnLabel, err)
				}
				tt.Frame()
				if s.prefs.Appearance != target.appearance || !s.themeWave.active {
					t.Fatalf("expected %s themeWave active, got appearance=%q active=%v", target.appearance, s.prefs.Appearance, s.themeWave.active)
				}

				// Capture mid-wave (90ms) for visual inspection and late-wave (330ms, still active
				// while the radial wavefront has fully passed the header) vs settled (460ms, wave ended).
				tt.Advance(90 * time.Millisecond)
				if !s.themeWave.active {
					t.Fatalf("%s/%s: expected themeWave still active at 90ms", tc.name, target.appearance)
				}
				saveShotIfRequested(t, fmt.Sprintf("header-theme-wave-%s-%s-90ms", tc.name, target.appearance), tt.Image())

				tt.Advance(240 * time.Millisecond) // t = 330ms (< 380ms themeWaveDuration)
				if !s.themeWave.active {
					t.Fatalf("%s/%s: expected themeWave still active at 330ms", tc.name, target.appearance)
				}
				lateWaveImg := tt.Image()

				tt.Advance(130 * time.Millisecond) // t = 460ms (wave finished)
				if s.themeWave.active {
					t.Fatalf("%s/%s: expected themeWave settled by 460ms", tc.name, target.appearance)
				}
				settledImg := tt.Image()
				saveShotIfRequested(t, fmt.Sprintf("header-theme-wave-%s-%s-settled", tc.name, target.appearance), settledImg)

				// Compare the full 40px atelier-island-hdr strip (y=68..104, x=320..1240):
				// if the header had bypassed blur or flashed an opaque fallback during themeWave,
				// lateWaveImg (t=330ms) and settledImg (t=460ms) would diverge sharply once wave clears.
				diff := avgRegionRGBDiff(lateWaveImg, settledImg, 320, 68, 1240, 104, 4)
				if diff > 1.5 {
					t.Fatalf("%s/%s: atelier-island-hdr popped/re-rendered when themeWave ended (avg RGB diff=%.2f between 330ms and 460ms)", tc.name, target.appearance, diff)
				}

				if tc.withWallpaper && target.appearance == "light" {
					for _, x := range []int{620, 780, 960} {
						c := lateWaveImg.RGBAAt(x, 84)
						if c.R >= 245 && c.G >= 245 && c.B >= 242 {
							t.Fatalf("%s/light: atelier-island-hdr flashed opaque white fallback at x=%d during themeWave: rgba=%+v", tc.name, x, c)
						}
						if c.B <= c.R {
							t.Fatalf("%s/light: atelier-island-hdr lost blue wallpaper translucency at x=%d during themeWave: rgba=%+v", tc.name, x, c)
						}
					}
				}
			}
		})
	}
}

// TestHeaderGlassUniformAcrossWidthWithoutScopedBlurSeam guards against partial-width
// backdrop blur seams (the old 804px box) and upward dark-gap smear inside atelier-island-hdr
// on wide single-pane viewports with dark wallpapers.
func TestHeaderGlassUniformAcrossWidthWithoutScopedBlurSeam(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.prefs.setGlassTransparency(defaultGlassTransparency)
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	// Dark uniform wallpaper matching high-contrast dark-gap scenarios.
	tmpDir := t.TempDir()
	s.settingsDataDir = tmpDir
	s.client.DataDir = tmpDir
	darkWP := filepath.Join(tmpDir, "dark-wallpaper.png")
	pngData := makeTestWallpaperPNG(t, 256, 160, func(x, y int) color.NRGBA {
		return color.NRGBA{R: 18, G: 22, B: 28, A: 255}
	})
	if err := os.WriteFile(darkWP, pngData, 0o600); err != nil {
		t.Fatalf("write dark wallpaper: %v", err)
	}
	imported, err := s.importCustomWallpaperFile(darkWP)
	if err != nil {
		t.Fatalf("import dark wallpaper: %v", err)
	}
	s.applyCustomWallpaperPath(imported)
	s.topToast = topToastState{} // clear transient wallpaper toast so its drop shadow doesn't overlap top of header
	s.setWallpaperBlurPref(defaultWallpaperBlur)

	var entries []domain.Entry
	for i := 1; i <= 10; i++ {
		entries = append(entries,
			domain.Entry{Seq: int64(i*2 - 1), ID: fmt.Sprintf("u-in-%d", i), RunID: fmt.Sprintf("u-r-%d", i), Kind: "input", Text: "检查宽屏暗色壁纸下会话标题栏的横向均匀性"},
			domain.Entry{Seq: int64(i * 2), ID: fmt.Sprintf("u-as-%d", i), RunID: fmt.Sprintf("u-r-%d", i), Kind: "assistant", Status: "completed", Text: "标题栏应当左右完全连贯一致，中间不出现 804px 模糊切块或顶部暗缝渗色。"},
		)
	}
	v := s.session(s.selected)
	v.history = entries

	tt := ui.NewTester(s.view, 1600, 900)
	tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
	tt.Frame()
	tt.Advance(250 * time.Millisecond)

	img := tt.Image()
	saveShotIfRequested(t, "header-wide-dark-wallpaper-uniform", img)

	// Main island spans roughly x=[306, 1590] (center ≈ 948, old 804px blur box edges ≈ 546 & 1350).
	// Scan empty header space in 16px steps across both old ±402px seam positions:
	// smooth radial theme corner gradients vary gently (< 4 RGB per 16px), whereas a scoped blur
	// seam or dark-gap bleed produces a sharp step discontinuity.
	for _, y := range []int{68, 82} {
		for x := 500; x <= 1340; x += 16 {
			a := img.RGBAAt(x, y)
			b := img.RGBAAt(x+16, y)
			d := math.Abs(float64(a.R)-float64(b.R)) + math.Abs(float64(a.G)-float64(b.G)) + math.Abs(float64(a.B)-float64(b.B))
			if d > 8 {
				t.Fatalf("header seam discontinuity at y=%d between x=%d (%+v) and x=%d (%+v): sumDiff=%.1f", y, x, a, x+16, b, d)
			}
		}
	}
	// Top of header (y=68) must not have a dark smudge pulled down from the dark gap above the island.
	for _, x := range []int{560, 948, 1280} {
		topPx := img.RGBAAt(x, 68)
		midPx := img.RGBAAt(x, 82)
		vertDiff := math.Abs(float64(topPx.R)-float64(midPx.R)) + math.Abs(float64(topPx.G)-float64(midPx.G)) + math.Abs(float64(topPx.B)-float64(midPx.B))
		if vertDiff > 12 {
			t.Fatalf("header top edge bled dark gap smear at x=%d: y=68 %+v vs y=82 %+v (sumDiff=%.1f)", x, topPx, midPx, vertDiff)
		}
	}
}

// TestAppearanceToggleZeroDoubleRenderAcrossChromeAndComposer guards against
// visible second-render pops when the 380ms Light <-> Dark theme reveal wave finishes
// across the floating composer card, the hanging task/plan bar (both handle and open sheet),
// the top command bar, and the session header.
func TestAppearanceToggleZeroDoubleRenderAcrossChromeAndComposer(t *testing.T) {
	now := time.Now().UTC()

	setupScene := func(withWallpaper, openPlanSheet bool) (*desktop, *ui.Tester) {
		t.Helper()
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "dark"
		s.prefs.Language = "zh-Hans"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.prefs.setGlassTransparency(defaultGlassTransparency)
		s.forceCustomWinControls = true
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)

		if withWallpaper {
			tmpDir := t.TempDir()
			s.settingsDataDir = tmpDir
			s.client.DataDir = tmpDir
			vividPath := filepath.Join(tmpDir, "vivid-wallpaper.png")
			pngData := makeTestWallpaperPNG(t, 256, 160, func(x, y int) color.NRGBA {
				r := uint8(24 + (x*48)/256)
				g := uint8(42 + (y*64)/160)
				b := uint8(98 + ((x+y)*72)/416)
				return color.NRGBA{R: r, G: g, B: b, A: 255}
			})
			if err := os.WriteFile(vividPath, pngData, 0o600); err != nil {
				t.Fatalf("write vivid wallpaper: %v", err)
			}
			imported, err := s.importCustomWallpaperFile(vividPath)
			if err != nil {
				t.Fatalf("import vivid wallpaper: %v", err)
			}
			s.applyCustomWallpaperPath(imported)
			s.topToast = topToastState{}
			s.setWallpaperBlurPref(defaultWallpaperBlur)
		}

		var entries []domain.Entry
		for i := 1; i <= 8; i++ {
			entries = append(entries,
				domain.Entry{Seq: int64(i*2 - 1), ID: fmt.Sprintf("in-%d", i), RunID: fmt.Sprintf("r-%d", i), Kind: "input", Text: "检查亮暗切换时输入框与任务栏是否存在额外二次渲染"},
				domain.Entry{Seq: int64(i * 2), ID: fmt.Sprintf("as-%d", i), RunID: fmt.Sprintf("r-%d", i), Kind: "assistant", Status: "completed", Text: "切换浅色与深色外观时，顶部命令栏、任务进度拉帘以及底部输入框应当在波纹期间与波纹结束后保持完全一致的材质渲染，不应在 380ms 结束时突然闪烁或二次重绘。"},
			)
		}
		entries = append(entries, domain.Entry{
			Seq:   100,
			ID:    "plan-1",
			RunID: "r-8",
			Kind:  "plan",
			Text:  `{"explanation":"Verify smooth Light/Dark transition","steps":[{"step":"Inspect top command bar","status":"completed"},{"step":"Inspect hanging task bar","status":"inProgress"},{"step":"Inspect composer glass","status":"pending"}]}`,
		})
		v := s.session(s.selected)
		v.history = entries
		v.planCapsuleOpen = openPlanSheet

		tt := ui.NewTester(s.view, 1360, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, ReduceTransparency: false, TextScale: 1})
		tt.Frame()
		tt.Advance(350 * time.Millisecond)
		return s, tt
	}

	type region struct {
		name           string
		x0, y0, x1, y1 int
	}

	for _, sc := range []struct {
		name          string
		withWallpaper bool
		openPlanSheet bool
	}{
		{name: "vivid-wallpaper-closed-plan", withWallpaper: true, openPlanSheet: false},
		{name: "vivid-wallpaper-open-plan", withWallpaper: true, openPlanSheet: true},
		{name: "default-firefly-closed-plan", withWallpaper: false, openPlanSheet: false},
	} {
		t.Run(sc.name, func(t *testing.T) {
			s, tt := setupScene(sc.withWallpaper, sc.openPlanSheet)
			for _, target := range []struct {
				appearance string
				btnLabel   string
			}{
				{appearance: "light", btnLabel: "切换到浅色外观"},
				{appearance: "dark", btnLabel: "切换到深色外观"},
			} {
				if err := tt.Click(target.btnLabel); err != nil {
					t.Fatalf("click %s: %v", target.btnLabel, err)
				}
				tt.Frame()
				frame0Img := tt.Image()
				if s.prefs.Appearance != target.appearance || !s.themeWave.active {
					t.Fatalf("expected %s themeWave active, got appearance=%q active=%v", target.appearance, s.prefs.Appearance, s.themeWave.active)
				}

				tt.Advance(16 * time.Millisecond)
				frame1Img := tt.Image()

				tt.Advance(314 * time.Millisecond) // t = 330ms (< 380ms)
				if !s.themeWave.active {
					t.Fatalf("%s/%s: expected themeWave active at 330ms", sc.name, target.appearance)
				}
				lateWaveImg := tt.Image()

				tt.Advance(130 * time.Millisecond) // t = 460ms (settled)
				if s.themeWave.active {
					t.Fatalf("%s/%s: expected themeWave settled by 460ms", sc.name, target.appearance)
				}
				settledImg := tt.Image()

				// Locate actual bounds or known window geometry (1360x860):
				// Top command bar: y=10..50, x=14..1346
				// Session header: y=62..100, x=300..1340
				// Plan trigger (closed): centered in main island (~x=760..870, y=102..126)
				// Plan sheet (open): centered (~x=560..1070, y=104..260)
				// Composer card: centered (~x=440..1190, y=718..832)
				regions := []region{
					{name: "topbar", x0: 14, y0: 12, x1: 1346, y1: 48},
					{name: "session-hdr", x0: 300, y0: 64, x1: 1340, y1: 98},
					{name: "composer-top-half", x0: 450, y0: 720, x1: 1180, y1: 775},
					{name: "composer-bot-half", x0: 450, y0: 775, x1: 1180, y1: 830},
				}
				if sc.openPlanSheet {
					regions = append(regions, region{name: "plan-sheet", x0: 560, y0: 108, x1: 1060, y1: 250})
				} else {
					regions = append(regions, region{name: "plan-trigger", x0: 770, y0: 103, x1: 860, y1: 124})
				}

				for _, rg := range regions {
					lateVsSettled := avgRegionRGBDiff(lateWaveImg, settledImg, rg.x0, rg.y0, rg.x1, rg.y1, 2)
					f0VsF1 := avgRegionRGBDiff(frame0Img, frame1Img, rg.x0, rg.y0, rg.x1, rg.y1, 2)
					t.Logf("[%s/%s] %-18s late(330ms)->settled(460ms) avgDiff=%.2f | f0->f1 avgDiff=%.2f",
						sc.name, target.appearance, rg.name, lateVsSettled, f0VsF1)
					if lateVsSettled > 1.5 {
						t.Errorf("%s/%s: %s visibly popped/re-rendered when themeWave ended (avg RGB diff=%.2f between 330ms and 460ms)",
							sc.name, target.appearance, rg.name, lateVsSettled)
					}
				}
			}
		})
	}
}
