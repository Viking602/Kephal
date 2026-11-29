package ui

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"

	"vortex/internal/domain"
)

func makeTestWallpaperPNG(t *testing.T, w, h int, fn func(x, y int) color.NRGBA) []byte {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetNRGBA(x, y, fn(x, y))
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("encode test png: %v", err)
	}
	return buf.Bytes()
}

func avgRegionRGBDiff(a, b *image.RGBA, x0, y0, x1, y1, step int) float64 {
	var sum float64
	var count int
	for y := y0; y < y1; y += step {
		for x := x0; x < x1; x += step {
			ca := a.RGBAAt(x, y)
			cb := b.RGBAAt(x, y)
			dr := math.Abs(float64(ca.R) - float64(cb.R))
			dg := math.Abs(float64(ca.G) - float64(cb.G))
			db := math.Abs(float64(ca.B) - float64(cb.B))
			sum += (dr + dg + db) / 3.0
			count++
		}
	}
	if count == 0 {
		return 0
	}
	return sum / float64(count)
}

// avgSpatialSharpness measures average pixel-to-neighbor color contrast in a region,
// which strictly decreases as Gaussian blur softens sharp checkerboard edges.
func avgSpatialSharpness(img *image.RGBA, x0, y0, x1, y1, step int) float64 {
	var sum float64
	var count int
	for y := y0; y < y1-step; y += step {
		for x := x0; x < x1-step; x += step {
			c0 := img.RGBAAt(x, y)
			cx := img.RGBAAt(x+step, y)
			cy := img.RGBAAt(x, y+step)
			dx := math.Abs(float64(c0.R)-float64(cx.R)) + math.Abs(float64(c0.G)-float64(cx.G)) + math.Abs(float64(c0.B)-float64(cx.B))
			dy := math.Abs(float64(c0.R)-float64(cy.R)) + math.Abs(float64(c0.G)-float64(cy.G)) + math.Abs(float64(c0.B)-float64(cy.B))
			sum += (dx + dy) / 6.0
			count++
		}
	}
	if count == 0 {
		return 0
	}
	return sum / float64(count)
}

func saveShotIfRequested(t *testing.T, name string, img *image.RGBA) {
	t.Helper()
	dir := os.Getenv("VORTEX_WALLPAPER_SHOT_DIR")
	if dir == "" || img == nil {
		return
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir shots: %v", err)
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("encode shot %s: %v", name, err)
	}
	if err := os.WriteFile(filepath.Join(dir, name+".png"), buf.Bytes(), 0o644); err != nil {
		t.Fatalf("write shot %s: %v", name, err)
	}
}

func TestWallpaperOpticalMathAndGradientPreservation(t *testing.T) {
	// 1. Solid glass (0%) always hides wallpaper and snaps island/wash to opaque 1.0.
	if b := wallpaperBackdropBlur(1.0, 0); b != 0 {
		t.Fatalf("wallpaperBackdropBlur(1.0, 0) = %v, want 0", b)
	}
	if a := wallpaperThemeWashAlpha(false, 0); a != 1.0 {
		t.Fatalf("wallpaperThemeWashAlpha(light, 0) = %v, want 1.0", a)
	}

	// 2. Orthogonal WallpaperBlur axis: 0% -> 0 DIPs sharp, 25% -> gentle blur, 100% -> deep bokeh,
	//    completely independent of panel opacity level (as long as glass > 0%).
	b0 := wallpaperBackdropBlur(0.0, defaultGlassLevel)
	b25 := wallpaperBackdropBlur(0.25, defaultGlassLevel)
	b100 := wallpaperBackdropBlur(1.0, defaultGlassLevel)
	if !(b0 == 0 && b25 > 0 && b100 > b25) {
		t.Fatalf("expected backdrop blur to rise strictly from 0: b0=%v b25=%v b100=%v", b0, b25, b100)
	}
	if b25At100Glass := wallpaperBackdropBlur(0.25, 1.0); b25At100Glass != b25 {
		t.Fatalf("expected wallpaper blur to be strictly orthogonal to glassLevel: %v vs %v", b25At100Glass, b25)
	}

	ib0 := wallpaperIslandBlur(0.0, defaultGlassLevel)
	ib25 := wallpaperIslandBlur(0.25, defaultGlassLevel)
	ib100 := wallpaperIslandBlur(1.0, defaultGlassLevel)
	if !(ib0 == 0 && ib25 > 0 && ib100 > ib25) {
		t.Fatalf("expected island blur to rise strictly from 0: ib0=%v ib25=%v ib100=%v", ib0, ib25, ib100)
	}

	// 3. Orthogonal GlassLevel axis: controls theme wash alpha & main island translucency,
	//    while wash alpha NEVER reaches 0 (preserving every theme's linear gradients at 100%).
	for _, dark := range []bool{false, true} {
		w0 := wallpaperThemeWashAlpha(dark, 0.0)
		w60 := wallpaperThemeWashAlpha(dark, defaultGlassLevel)
		w100 := wallpaperThemeWashAlpha(dark, 1.0)
		if !(w0 == 1.0 && w0 > w60 && w60 > w100) {
			t.Fatalf("dark=%v expected wash alpha to decrease with glassLevel: w0=%v w60=%v w100=%v", dark, w0, w60, w100)
		}
		minFloor := float32(0.18)
		if dark {
			minFloor = 0.24
		}
		if w100 < minFloor-1e-5 {
			t.Fatalf("dark=%v wash alpha at 100%% = %v dropped below theme gradient preservation floor %v", dark, w100, minFloor)
		}
	}

	for _, preset := range []string{"spring-missive", "nebula"} {
		for _, dark := range []bool{false, true} {
			p := resolvePalette(preset, dark, ui.Preferences{})
			a0 := wallpaperIslandTintAlpha(p, 0.0)
			a30 := wallpaperIslandTintAlpha(p, 0.30)
			a60 := wallpaperIslandTintAlpha(p, defaultGlassLevel)
			a100 := wallpaperIslandTintAlpha(p, 1.0)
			if !(a0 == 1.0 && a0 > a30 && a30 > a60 && a60 > a100 && a100 >= 0.15) {
				t.Fatalf("%s dark=%v island alpha not monotonic with glassLevel: 0%%=%v 30%%=%v 60%%=%v 100%%=%v",
					preset, dark, a0, a30, a60, a100)
			}
		}
	}
}

func TestWallpaperPrefsPersistenceAndCustomImport(t *testing.T) {
	// 1. Prefs defaults, clamping, deep-copy, equality, and JSON round-trip.
	var p0 prefs
	if p0.wallpaperBlur() != defaultWallpaperBlur {
		t.Fatalf("unset wallpaperBlur = %d, want %d", p0.wallpaperBlur(), defaultWallpaperBlur)
	}
	if p0.wallpaperTextClarity() != defaultWallpaperTextClarity {
		t.Fatalf("unset wallpaperTextClarity = %d, want %d", p0.wallpaperTextClarity(), defaultWallpaperTextClarity)
	}
	if p0.wallpaperFit() != "cover" {
		t.Fatalf("unset wallpaperFit = %q, want cover", p0.wallpaperFit())
	}
	p0.Wallpaper = wallpaperPresetRef("alpine-dusk")
	p0.setWallpaperBlur(-20)
	if p0.wallpaperBlur() != 0 {
		t.Fatalf("clamped negative blur = %d, want 0", p0.wallpaperBlur())
	}
	p0.setWallpaperTextClarity(-15)
	if p0.wallpaperTextClarity() != 0 {
		t.Fatalf("clamped negative text clarity = %d, want 0", p0.wallpaperTextClarity())
	}
	p0.WallpaperFit = "contain"
	p0.CustomWallpapers = []string{"/tmp/a.png"}

	pClone := clonePrefs(p0)
	if !prefsEqual(p0, pClone) {
		t.Fatal("expected clonePrefs to satisfy prefsEqual")
	}
	pClone.setWallpaperBlur(140)
	pClone.setWallpaperTextClarity(180)
	pClone.CustomWallpapers[0] = "/tmp/mutated.png"
	if pClone.wallpaperBlur() != 100 {
		t.Fatalf("clamped >100 blur = %d, want 100", pClone.wallpaperBlur())
	}
	if pClone.wallpaperTextClarity() != 100 {
		t.Fatalf("clamped >100 text clarity = %d, want 100", pClone.wallpaperTextClarity())
	}
	if p0.wallpaperBlur() != 0 || p0.wallpaperTextClarity() != 0 || p0.CustomWallpapers[0] != "/tmp/a.png" {
		t.Fatalf("mutating clone aliased original prefs: blur=%d clarity=%d custom=%v", p0.wallpaperBlur(), p0.wallpaperTextClarity(), p0.CustomWallpapers)
	}
	if prefsEqual(p0, pClone) {
		t.Fatal("expected prefsEqual to detect wallpaper changes")
	}

	tmpDir := t.TempDir()
	if err := writePrefs(tmpDir, p0); err != nil {
		t.Fatalf("writePrefs: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(tmpDir, "layout.json"))
	if err != nil {
		t.Fatalf("read layout.json: %v", err)
	}
	var reloaded prefs
	if err := json.Unmarshal(raw, &reloaded); err != nil {
		t.Fatalf("unmarshal layout.json: %v", err)
	}
	if reloaded.Wallpaper != p0.Wallpaper || reloaded.WallpaperBlur == nil || reloaded.wallpaperBlur() != 0 ||
		reloaded.WallpaperTextClarity == nil || reloaded.wallpaperTextClarity() != 0 || reloaded.wallpaperFit() != "contain" {
		t.Fatalf("wallpaper prefs lost across JSON round-trip: %+v", reloaded)
	}

	// 2. Custom PNG & SVG import, deduplication, downscaling, and safe managed removal.
	s := demoDesktop()
	s.settingsDataDir = tmpDir
	s.client.DataDir = tmpDir

	pngBytes := makeTestWallpaperPNG(t, 64, 48, func(x, y int) color.NRGBA {
		return color.NRGBA{R: uint8(x * 4), G: uint8(y * 5), B: 180, A: 255}
	})
	extPNG := filepath.Join(tmpDir, "source-photo.png")
	if err := os.WriteFile(extPNG, pngBytes, 0o600); err != nil {
		t.Fatalf("write source png: %v", err)
	}

	dest1, err := s.importCustomWallpaperFile(extPNG)
	if err != nil {
		t.Fatalf("importCustomWallpaperFile: %v", err)
	}
	if !isPathUnderDir(dest1, s.wallpapersDir()) {
		t.Fatalf("expected imported wallpaper %q under %q", dest1, s.wallpapersDir())
	}
	s.applyCustomWallpaperPath(dest1)
	dest2, err := s.importCustomWallpaperFile(extPNG)
	if err != nil {
		t.Fatalf("second importCustomWallpaperFile: %v", err)
	}
	s.applyCustomWallpaperPath(dest2)
	if dest1 != dest2 || len(s.prefs.CustomWallpapers) != 1 {
		t.Fatalf("expected content-addressed deduplication: dest1=%q dest2=%q list=%v", dest1, dest2, s.prefs.CustomWallpapers)
	}

	svgBytes := []byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><rect width="100" height="100" fill="#2563eb"/><circle cx="50" cy="50" r="32" fill="#f59e0b"/></svg>`)
	svgDest, err := s.importCustomWallpaperBytes(svgBytes, "geo.svg")
	if err != nil {
		t.Fatalf("importCustomWallpaperBytes(svg): %v", err)
	}
	if filepath.Ext(svgDest) != ".svg" {
		t.Fatalf("expected .svg extension, got %q", svgDest)
	}

	big := image.NewNRGBA(image.Rect(0, 0, 4000, 2000))
	scaled := downscaleWallpaperImage(big, maxWallpaperDimension)
	if sb := scaled.Bounds(); sb.Dx() != maxWallpaperDimension || sb.Dy() != maxWallpaperDimension/2 {
		t.Fatalf("downscaleWallpaperImage(4000x2000) = %dx%d, want %dx%d", sb.Dx(), sb.Dy(), maxWallpaperDimension, maxWallpaperDimension/2)
	}

	s.removeCustomWallpaper(dest1)
	if s.prefs.Wallpaper != "" {
		t.Fatalf("expected active wallpaper to clear after removal, got %q", s.prefs.Wallpaper)
	}
	if _, err := os.Stat(dest1); !os.IsNotExist(err) {
		t.Fatalf("expected managed wallpaper copy %q to be deleted", dest1)
	}
	if _, err := os.Stat(extPNG); err != nil {
		t.Fatalf("expected original user file %q to remain untouched: %v", extPNG, err)
	}
}

func TestWallpaperEndToEndThemesClarityAndEffects(t *testing.T) {
	now := time.Now().UTC()
	tmpDir := t.TempDir()

	// High-contrast checkerboard wallpaper so both panel translucency AND blur softness are unmistakably measurable.
	vividPNG := makeTestWallpaperPNG(t, 256, 160, func(x, y int) color.NRGBA {
		if (x/32+y/20)%2 == 0 {
			return color.NRGBA{R: 235, G: 78, B: 52, A: 255}
		}
		return color.NRGBA{R: 22, G: 196, B: 148, A: 255}
	})
	vividPath := filepath.Join(tmpDir, "vivid.png")
	if err := os.WriteFile(vividPath, vividPNG, 0o600); err != nil {
		t.Fatalf("write vivid.png: %v", err)
	}

	// Flat mid-gray wallpaper used to prove each theme's linear & radial gradients remain
	// strictly preserved and distinguishable even at 100% transparency & 0% blur.
	grayPNG := makeTestWallpaperPNG(t, 256, 160, func(x, y int) color.NRGBA {
		return color.NRGBA{R: 128, G: 128, B: 128, A: 255}
	})
	grayPath := filepath.Join(tmpDir, "gray.png")
	if err := os.WriteFile(grayPath, grayPNG, 0o600); err != nil {
		t.Fatalf("write gray.png: %v", err)
	}

	buildScene := func(themeID, appearance string) *desktop {
		s := demoDesktop()
		s.settingsDataDir = tmpDir
		s.client.DataDir = tmpDir
		s.prefs.Theme = themeID
		s.prefs.Appearance = appearance
		s.prefs.Language = "zh-Hans"
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.snapshot.Approvals = nil
		s.probes = seedHUDProbes(now)
		s.snapshot.Runs = []domain.Run{
			{ID: "r1", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-3 * time.Minute), StartedAt: now.Add(-3 * time.Minute), FinishedAt: now.Add(-2 * time.Minute)},
		}
		v := s.session(s.selected)
		v.history = []domain.Entry{
			{Seq: 1, ID: "wp-in-1", RunID: "r1", Kind: "input", Title: "User", Text: "测试自定义壁纸：面板透明度与壁纸背景模糊完全解耦，同时保留主题渐变。"},
			{Seq: 2, ID: "wp-asst-1", RunID: "r1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "上方「毛玻璃透明度」统一控制面板通透度，下方「壁纸背景模糊」单独控制壁纸虚化程度，各主题渐变完整保留。"},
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
			tt.Advance(220 * time.Millisecond)

			baseImg := tt.Image()

			imported, err := s.importCustomWallpaperFile(vividPath)
			if err != nil {
				t.Fatalf("import vivid wallpaper: %v", err)
			}
			s.applyCustomWallpaperPath(imported)
			s.prefs.setWallpaperBlur(0) // sharp wallpaper to isolate GlassTransparency axis first

			// 1. Axis A: Global GlassTransparency (0% solid -> 60% default -> 100% crystal) reveals wallpaper monotonically!
			s.prefs.setGlassTransparency(0)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("%s/%s 0%% glass must settle strictly to 0 FPS", tc.theme, tc.appearance)
			}
			imgG0 := tt.Image()

			s.prefs.setGlassTransparency(defaultGlassTransparency)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("%s/%s 60%% glass must settle strictly to 0 FPS", tc.theme, tc.appearance)
			}
			imgG60 := tt.Image()

			s.prefs.setGlassTransparency(100)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("%s/%s 100%% glass must settle strictly to 0 FPS", tc.theme, tc.appearance)
			}
			imgG100 := tt.Image()

			dG0 := avgRegionRGBDiff(baseImg, imgG0, 340, 140, 1260, 640, 12)
			dG60 := avgRegionRGBDiff(baseImg, imgG60, 340, 140, 1260, 640, 12)
			dG100 := avgRegionRGBDiff(baseImg, imgG100, 340, 140, 1260, 640, 12)
			if !(dG60 > dG0+2.0 && dG100 > dG60+2.0) {
				t.Fatalf("%s/%s expected GlassTransparency (0%%/60%%/100%%) to progressively reveal wallpaper (d0=%.2f d60=%.2f d100=%.2f)",
					tc.theme, tc.appearance, dG0, dG60, dG100)
			}

			// Verify sidebar & topbar also reveal wallpaper cleanly at high glass transparency.
			dSidebar := avgRegionRGBDiff(baseImg, imgG100, 24, 120, 240, 740, 10)
			if dSidebar < 3.0 {
				t.Fatalf("%s/%s expected frosted sidebar to reveal wallpaper at 100%% glass, got avg diff %.2f", tc.theme, tc.appearance, dSidebar)
			}

			// 2. Axis B: Independent WallpaperBlur (0% sharp -> 25% default -> 100% deep bokeh) strictly softens edges!
			s.prefs.setGlassTransparency(85)
			s.prefs.setWallpaperBlur(0)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			imgB0 := tt.Image()

			s.prefs.setWallpaperBlur(defaultWallpaperBlur)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			imgB25 := tt.Image()

			s.prefs.setWallpaperBlur(100)
			tt.Frame()
			tt.Advance(220 * time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("%s/%s 100%% blur must settle strictly to 0 FPS", tc.theme, tc.appearance)
			}
			imgB100 := tt.Image()

			sharp0 := avgSpatialSharpness(imgB0, 380, 340, 1180, 620, 8)
			sharp25 := avgSpatialSharpness(imgB25, 380, 340, 1180, 620, 8)
			sharp100 := avgSpatialSharpness(imgB100, 380, 340, 1180, 620, 8)
			if !(sharp0 > sharp25 && sharp25 > sharp100) {
				t.Fatalf("%s/%s expected WallpaperBlur (0%%/25%%/100%%) to monotonically soften wallpaper edges (s0=%.2f s25=%.2f s100=%.2f)",
					tc.theme, tc.appearance, sharp0, sharp25, sharp100)
			}

			// 3. Global GlassTransparency == 0% hides wallpaper cleanly back to solid opaque theme.
			s.prefs.setGlassTransparency(0)
			tt.Frame()
			imgSolidWP := tt.Image()
			s.prefs.Wallpaper = ""
			tt.Frame()
			imgSolidNoWP := tt.Image()
			if dSolid := avgRegionRGBDiff(imgSolidWP, imgSolidNoWP, 340, 140, 1260, 640, 12); dSolid > 0.5 {
				t.Fatalf("%s/%s expected 0%% glass transparency to hide wallpaper cleanly, got diff %.2f", tc.theme, tc.appearance, dSolid)
			}

			// 4. System ReduceTransparency also cleanly hides wallpaper (accessibility preserved).
			s.prefs.Wallpaper = imported
			s.prefs.setGlassTransparency(defaultGlassTransparency)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: true, TextScale: 1})
			tt.Frame()
			imgRedTransWP := tt.Image()
			s.prefs.Wallpaper = ""
			tt.Frame()
			imgRedTransNoWP := tt.Image()
			if dRT := avgRegionRGBDiff(imgRedTransWP, imgRedTransNoWP, 340, 140, 1260, 640, 12); dRT > 0.5 {
				t.Fatalf("%s/%s expected ReduceTransparency to fall back to opaque theme without wallpaper, got diff %.2f", tc.theme, tc.appearance, dRT)
			}

			// 5. Theme reveal circular wave works cleanly with wallpaper active and settles to 0 FPS.
			s.prefs.Wallpaper = imported
			s.prefs.ReduceMotion = false
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, ReduceTransparency: false, TextScale: 1})
			tt.Frame()
			pNow := resolvePalette(tc.theme, tc.appearance == "dark", ui.Preferences{})
			s.toggleAppearanceFrom(&ui.Context{}, pNow, ui.Rect{X: 20, Y: 800, W: 28, H: 28})
			if !s.themeWave.active {
				t.Fatalf("%s/%s expected theme reveal wave to activate", tc.theme, tc.appearance)
			}
			tt.Frame()
			tt.Advance(150 * time.Millisecond)
			tt.Advance(320 * time.Millisecond)
			if s.themeWave.active {
				t.Fatalf("%s/%s expected theme reveal wave to finish cleanly", tc.theme, tc.appearance)
			}
		})
	}

	// 6. Strict Theme Gradient Preservation Check:
	// With the EXACT SAME flat neutral gray wallpaper at 100% glass & 0% blur,
	// FireFly ("spring-missive") and Nebula Glass ("nebula") MUST still display distinct
	// theme-specific linear & radial gradient colors across the stage!
	for _, appearance := range []string{"light", "dark"} {
		t.Run("preserve-gradients-"+appearance, func(t *testing.T) {
			sFirefly := buildScene("spring-missive", appearance)
			sNebula := buildScene("nebula", appearance)

			importedGray, err := sFirefly.importCustomWallpaperFile(grayPath)
			if err != nil {
				t.Fatalf("import gray.png: %v", err)
			}
			for _, s := range []*desktop{sFirefly, sNebula} {
				s.prefs.Wallpaper = importedGray
				s.prefs.setWallpaperBlur(0)
				s.prefs.setGlassTransparency(100)
			}

			ttF := ui.NewTester(sFirefly.view, 1360, 860)
			ttF.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			ttF.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			ttF.Frame()
			ttF.Advance(220 * time.Millisecond)
			imgF := ttF.Image()

			ttN := ui.NewTester(sNebula.view, 1360, 860)
			ttN.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			ttN.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			ttN.Frame()
			ttN.Advance(220 * time.Millisecond)
			imgN := ttN.Image()

			themeDiff := avgRegionRGBDiff(imgF, imgN, 340, 140, 1260, 640, 12)
			if themeDiff < 2.5 {
				t.Fatalf("%s expected FireFly vs Nebula Glass gradients to remain distinct over identical gray wallpaper at 100%%/0%%, got diff=%.2f", appearance, themeDiff)
			}

			for name, img := range map[string]*image.RGBA{"spring-missive": imgF, "nebula": imgN} {
				tl := img.RGBAAt(360, 120)
				br := img.RGBAAt(1260, 740)
				delta := math.Abs(float64(tl.R)-float64(br.R)) + math.Abs(float64(tl.G)-float64(br.G)) + math.Abs(float64(tl.B)-float64(br.B))
				if delta < 6 {
					t.Fatalf("%s/%s expected preserved spatial gradient across uniform gray wallpaper (tl=%v br=%v delta=%.1f)",
						name, appearance, tl, br, delta)
				}
			}
		})
	}

	// 7. Settings -> General & Appearance Wallpaper UI interaction test.
	t.Run("settings-wallpaper-ui", func(t *testing.T) {
		s := buildScene("spring-missive", "light")
		s.settings = true
		s.settingsTab = 0
		tt := ui.NewTester(s.view, 1360, 860)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
		tt.Frame()
		tt.Advance(240 * time.Millisecond)

		if _, ok := tt.Find("自定义壁纸"); !ok {
			t.Fatal("expected Settings -> Appearance to render 自定义壁纸 section")
		}
		if _, ok := tt.Find("远山叠影"); !ok {
			t.Fatal("expected Settings -> Appearance to render built-in preset 远山叠影")
		}
		if err := tt.Click("远山叠影"); err != nil {
			t.Fatalf("click preset 远山叠影: %v", err)
		}
		tt.Frame()
		tt.Advance(240 * time.Millisecond)
		if s.prefs.Wallpaper != wallpaperPresetRef("alpine-dusk") {
			t.Fatalf("expected active wallpaper preset:alpine-dusk, got %q", s.prefs.Wallpaper)
		}

		// Scroll down to bring Wallpaper blur, text clarity & fit controls into full view.
		tt.Scroll(700, 500, 0, 440)
		tt.Frame()
		tt.Advance(240 * time.Millisecond)
		saveShotIfRequested(t, "settings-text-clarity-light", tt.Image())

		if _, ok := tt.Find("壁纸背景模糊"); !ok {
			t.Fatal("expected Settings -> Wallpaper to render 壁纸背景模糊 row when wallpaper is active")
		}
		if _, ok := tt.Find("25%"); !ok {
			t.Fatal("expected default wallpaper blur readout 25%")
		}
		if _, ok := tt.Find("文字清晰度"); !ok {
			t.Fatal("expected Settings -> Wallpaper to render 文字清晰度 row when wallpaper is active")
		}
		if _, ok := tt.Find("50%"); !ok {
			t.Fatal("expected default text clarity readout 50%")
		}

		// Mutate blur and click Reset button to restore default 25%.
		s.prefs.setWallpaperBlur(80)
		tt.Frame()
		if _, ok := tt.Find("80%"); !ok {
			t.Fatal("expected updated wallpaper blur readout 80%")
		}
		if err := tt.Click("恢复默认壁纸模糊度"); err != nil {
			t.Fatalf("click reset wallpaper blur: %v", err)
		}
		tt.Frame()
		if s.prefs.wallpaperBlur() != defaultWallpaperBlur {
			t.Fatalf("expected reset to restore %d%%, got %d%%", defaultWallpaperBlur, s.prefs.wallpaperBlur())
		}

		// Mutate text clarity and click Reset button to restore default 50%.
		s.prefs.setWallpaperTextClarity(90)
		tt.Frame()
		if _, ok := tt.Find("90%"); !ok {
			t.Fatal("expected updated text clarity readout 90%")
		}
		if err := tt.Click("恢复默认文字清晰度"); err != nil {
			t.Fatalf("click reset text clarity: %v", err)
		}
		tt.Frame()
		if s.prefs.wallpaperTextClarity() != defaultWallpaperTextClarity {
			t.Fatalf("expected reset to restore %d%%, got %d%%", defaultWallpaperTextClarity, s.prefs.wallpaperTextClarity())
		}

		// Verify Fit mode switch (Cover -> Contain).
		if err := tt.Click("完整适应"); err != nil {
			t.Fatalf("click Fit (Contain) segmented option: %v", err)
		}
		tt.Frame()
		if s.prefs.wallpaperFit() != "contain" {
			t.Fatalf("expected wallpaperFit=contain after click, got %q", s.prefs.wallpaperFit())
		}

		// When global glass transparency is 0%, verify the one-click "恢复 60% 毛玻璃" helper appears and works.
		s.prefs.setGlassTransparency(0)
		tt.Frame()
		if err := tt.Click("恢复 60% 毛玻璃"); err != nil {
			t.Fatalf("click restore 60%% glass helper: %v", err)
		}
		tt.Frame()
		tt.Advance(240 * time.Millisecond)
		if s.prefs.glassTransparency() != defaultGlassTransparency {
			t.Fatalf("expected helper button to restore %d%% glass transparency, got %d%%", defaultGlassTransparency, s.prefs.glassTransparency())
		}
		tt.Advance(4 * time.Second)
		if tt.FramePending() {
			t.Fatal("expected Settings wallpaper page to settle strictly to 0 FPS")
		}
	})
}

func colorLuma(c ui.Color) float64 {
	return 0.2126*float64(c.R) + 0.7152*float64(c.G) + 0.0722*float64(c.B)
}

func avgRegionLuma(img *image.RGBA, x0, y0, x1, y1, step int) float64 {
	var sum float64
	var n int
	for y := y0; y < y1; y += step {
		for x := x0; x < x1; x += step {
			c := img.RGBAAt(x, y)
			sum += 0.2126*float64(c.R) + 0.7152*float64(c.G) + 0.0722*float64(c.B)
			n++
		}
	}
	if n == 0 {
		return 0
	}
	return sum / float64(n)
}

func minRegionLuma(img *image.RGBA, x0, y0, x1, y1 int) float64 {
	best := 255.0
	for y := y0; y < y1; y++ {
		for x := x0; x < x1; x++ {
			c := img.RGBAAt(x, y)
			l := 0.2126*float64(c.R) + 0.7152*float64(c.G) + 0.0722*float64(c.B)
			if l < best {
				best = l
			}
		}
	}
	return best
}

func maxRegionLuma(img *image.RGBA, x0, y0, x1, y1 int) float64 {
	best := 0.0
	for y := y0; y < y1; y++ {
		for x := x0; x < x1; x++ {
			c := img.RGBAAt(x, y)
			l := 0.2126*float64(c.R) + 0.7152*float64(c.G) + 0.0722*float64(c.B)
			if l > best {
				best = l
			}
		}
	}
	return best
}

func TestWallpaperTextClarityOpticalAndReadability(t *testing.T) {
	// 1. Strict zero-regression check when Wallpaper == nil or GlassLevel == 0.
	for _, dark := range []bool{false, true} {
		base := resolvePalette("spring-missive", dark, ui.Preferences{})
		base.GlassLevel = 0.85
		base.WallpaperTextClarity = 1.0
		got := applyWallpaperTextContrast(base)
		if got.Text != base.Text || got.TextMuted != base.TextMuted || got.TextSubtle != base.TextSubtle || got.Accent != base.Accent {
			t.Fatalf("dark=%v expected no-op when Wallpaper==nil", dark)
		}

		// With wallpaper present, foreground ink tokens AND muted Markdown narration deepen
		// (Light) or brighten (Dark) strongly and monotonically across 0% -> 50% -> 100%.
		wp := presetWallpaperBitmap("alpine-dusk", true)
		p0 := base
		p0.Wallpaper = wp
		p0.WallpaperTextClarity = 0
		p50 := p0
		p50.WallpaperTextClarity = 0.50
		p100 := p0
		p100.WallpaperTextClarity = 1.0

		c0 := applyWallpaperTextContrast(p0)
		c50 := applyWallpaperTextContrast(p50)
		c100 := applyWallpaperTextContrast(p100)

		tk := lobeTokensFrom(base)
		mdMuted0 := chatMarkdownThemeForClarity(&tk, true, true, 14, 1.64, "", "", 0)
		mdMuted50 := chatMarkdownThemeForClarity(&tk, true, true, 14, 1.64, "", "", 0.50)
		mdMuted100 := chatMarkdownThemeForClarity(&tk, true, true, 14, 1.64, "", "", 1.0)
		mdMain0 := chatMarkdownThemeForClarity(&tk, true, false, 14, 1.64, "", "", 0)
		mdMain100 := chatMarkdownThemeForClarity(&tk, true, false, 14, 1.64, "", "", 1.0)

		if dark {
			if !(colorLuma(c50.TextMuted) > colorLuma(c0.TextMuted)+30 && colorLuma(c100.TextMuted) > colorLuma(c50.TextMuted)+18 && colorLuma(c100.TextMuted) >= 240) {
				t.Fatalf("dark mode expected TextMuted luma to brighten strongly: 0%%=%.1f 50%%=%.1f 100%%=%.1f",
					colorLuma(c0.TextMuted), colorLuma(c50.TextMuted), colorLuma(c100.TextMuted))
			}
			if !(colorLuma(c50.TextSubtle) > colorLuma(c0.TextSubtle)+45 && colorLuma(c100.TextSubtle) > colorLuma(c50.TextSubtle)+25 && colorLuma(c100.TextSubtle) >= 224) {
				t.Fatalf("dark mode expected TextSubtle luma to brighten strongly: 0%%=%.1f 50%%=%.1f 100%%=%.1f",
					colorLuma(c0.TextSubtle), colorLuma(c50.TextSubtle), colorLuma(c100.TextSubtle))
			}
			if !(colorLuma(c100.Text) >= 254.5 && colorLuma(mdMain100.Text) >= 254.5 && colorLuma(mdMain100.Text) > colorLuma(mdMain0.Text)) {
				t.Fatalf("dark mode expected 100%% primary ink to reach pure white: pal=%.1f md0=%.1f md100=%.1f",
					colorLuma(c100.Text), colorLuma(mdMain0.Text), colorLuma(mdMain100.Text))
			}
			if !(colorLuma(mdMuted50.Text) > colorLuma(mdMuted0.Text)+40 && colorLuma(mdMuted100.Text) > colorLuma(mdMuted50.Text)+25 && colorLuma(mdMuted100.Text) >= 235) {
				t.Fatalf("dark mode expected muted reasoning narration ink to brighten strongly: 0%%=%.1f 50%%=%.1f 100%%=%.1f",
					colorLuma(mdMuted0.Text), colorLuma(mdMuted50.Text), colorLuma(mdMuted100.Text))
			}
		} else {
			if !(colorLuma(c50.TextMuted) < colorLuma(c0.TextMuted)-35 && colorLuma(c100.TextMuted) < colorLuma(c50.TextMuted)-20 && colorLuma(c100.TextMuted) <= 16) {
				t.Fatalf("light mode expected TextMuted luma to darken strongly: 0%%=%.1f 50%%=%.1f 100%%=%.1f",
					colorLuma(c0.TextMuted), colorLuma(c50.TextMuted), colorLuma(c100.TextMuted))
			}
			if !(colorLuma(c50.TextSubtle) < colorLuma(c0.TextSubtle)-40 && colorLuma(c100.TextSubtle) < colorLuma(c50.TextSubtle)-22 && colorLuma(c100.TextSubtle) <= 28) {
				t.Fatalf("light mode expected TextSubtle luma to darken strongly: 0%%=%.1f 50%%=%.1f 100%%=%.1f",
					colorLuma(c0.TextSubtle), colorLuma(c50.TextSubtle), colorLuma(c100.TextSubtle))
			}
			if !(colorLuma(c100.Text) <= 0.5 && colorLuma(mdMain100.Text) <= 0.5 && colorLuma(mdMain100.Text) < colorLuma(mdMain0.Text)) {
				t.Fatalf("light mode expected 100%% primary ink to reach jet black: pal=%.1f md0=%.1f md100=%.1f",
					colorLuma(c100.Text), colorLuma(mdMain0.Text), colorLuma(mdMain100.Text))
			}
			if !(colorLuma(mdMuted50.Text) < colorLuma(mdMuted0.Text)-45 && colorLuma(mdMuted100.Text) < colorLuma(mdMuted50.Text)-25 && colorLuma(mdMuted100.Text) <= 18) {
				t.Fatalf("light mode expected muted reasoning narration ink to darken strongly: 0%%=%.1f 50%%=%.1f 100%%=%.1f",
					colorLuma(mdMuted0.Text), colorLuma(mdMuted50.Text), colorLuma(mdMuted100.Text))
			}
		}
	}

	// 2. End-to-end visual ink-depth verification over a clear mid-tone scenic wallpaper:
	//    proves foreground glyphs & reasoning narration darken (Light) / brighten (Dark)
	//    monotonically across 0% -> 50% -> 100% with ZERO glass reading background plate!
	tmpDir := t.TempDir()
	scenicPNG := makeTestWallpaperPNG(t, 680, 430, func(x, y int) color.NRGBA {
		u := float64(x) / 680.0
		v := float64(y) / 430.0
		// Mid-bright pastel sky & soft sea gradient (similar to crisp anime sky wallpapers).
		r := 142 + 44*u + 18*math.Sin(u*7.0+v*5.0)
		g := 168 + 38*(1-v) + 16*math.Cos(u*6.0-v*4.0)
		b := 208 + 26*(1-u*0.5)
		return color.NRGBA{R: uint8(r), G: uint8(g), B: uint8(b), A: 255}
	})
	scenicPath := filepath.Join(tmpDir, "scenic-sky.png")
	if err := os.WriteFile(scenicPath, scenicPNG, 0o600); err != nil {
		t.Fatalf("write scenic-sky.png: %v", err)
	}

	now := time.Now().UTC()
	for _, appearance := range []string{"light", "dark"} {
		t.Run("ink-depth-"+appearance, func(t *testing.T) {
			s := demoDesktop()
			s.settingsDataDir = tmpDir
			s.client.DataDir = tmpDir
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = appearance
			s.prefs.Language = "zh-Hans"
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.snapshot.Approvals = nil
			s.probes = seedHUDProbes(now)
			s.snapshot.Runs = []domain.Run{
				{ID: "r-clar", ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-2 * time.Minute), StartedAt: now.Add(-2 * time.Minute), FinishedAt: now.Add(-1 * time.Minute)},
			}
			v := s.session(s.selected)
			v.history = []domain.Entry{
				{Seq: 1, ID: "cl-in-1", RunID: "r-clar", Kind: "input", Title: "User", Text: "清晰壁纸下测试纯文字颜色深度调节（无玻璃背景板）"},
				{Seq: 2, ID: "cl-tool-1", RunID: "r-clar", Kind: "tool", Title: "read_file", Status: "completed", Text: "internal/ui/wallpaper.go", StartedAt: now.Add(-110 * time.Second), EndedAt: now.Add(-108 * time.Second)},
				{Seq: 3, ID: "cl-reason-1", RunID: "r-clar", Kind: "reasoning", Title: "Thinking", Status: "completed", StartedAt: now.Add(-105 * time.Second), EndedAt: now.Add(-57 * time.Second), Text: "思考过程旁白与工具摘要不再叠加额外的毛玻璃底板，而是直接通过加深前景墨色深度来提升清晰壁纸下的阅读锐度。"},
				{Seq: 4, ID: "cl-asst-1", RunID: "r-clar", Kind: "assistant", Title: "Codex", Status: "completed", Text: "### 纯字色深度调节验证\n\n- [wallpaper.go](internal/ui/wallpaper.go) — 移除正文、思考块与工具条背后的局部玻璃背景板，保持通透无遮挡的对话画布。\n- 拖动「文字清晰度」滑块（`0%` → `50%` → `100%`）仅增强前景文字、思考旁白、元信息与图标的颜色深度，浅色趋向纯黑墨色，深色趋向明亮纯白。"},
			}

			imported, err := s.importCustomWallpaperFile(scenicPath)
			if err != nil {
				t.Fatalf("import scenic wallpaper: %v", err)
			}
			s.applyCustomWallpaperPath(imported)
			s.prefs.setGlassTransparency(85)
			s.prefs.setWallpaperBlur(0)

			tt := ui.NewTester(s.view, 1360, 860)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, ReduceTransparency: false, TextScale: 1})
			tt.Frame()
			tt.Advance(240 * time.Millisecond)

			renderAt := func(clarity int) *image.RGBA {
				s.prefs.setWallpaperTextClarity(clarity)
				tt.Frame()
				tt.Advance(240 * time.Millisecond)
				tt.Advance(4 * time.Second)
				if tt.FramePending() {
					t.Fatalf("%s clarity=%d%% must settle strictly to 0 FPS", appearance, clarity)
				}
				img := tt.Image()
				saveShotIfRequested(t, "clarity-ink-"+appearance+"-"+string(rune('0'+clarity/100))+string(rune('0'+(clarity/10)%10))+string(rune('0'+clarity%10)), img)
				return img
			}

			img0 := renderAt(0)
			img50 := renderAt(50)
			img100 := renderAt(100)

			// Verify ZERO glass reading background plate was introduced:
			// empty canvas margin AND empty open strip inside the chat column must stay identical
			// between 0% and 100% (no background box behind messages or thinking blocks!).
			marginDiff := avgRegionRGBDiff(img0, img100, 300, 180, 390, 660, 6)
			openLaneDiff := avgRegionRGBDiff(img0, img100, 1020, 480, 1140, 620, 4)
			if marginDiff > 0.5 || openLaneDiff > 0.5 {
				t.Fatalf("%s expected ZERO glass reading plate (open canvas unchanged 0%%->100%%): marginDiff=%.2f openLaneDiff=%.2f",
					appearance, marginDiff, openLaneDiff)
			}

			// Verify foreground ink pixels in the chat text region genuinely deepen (Light) or brighten (Dark).
			if appearance == "light" {
				darkest0 := minRegionLuma(img0, 440, 180, 1000, 560)
				darkest50 := minRegionLuma(img50, 440, 180, 1000, 560)
				darkest100 := minRegionLuma(img100, 440, 180, 1000, 560)
				if !(darkest50 < darkest0-8 && darkest100 < darkest50-4 && darkest100 < 20) {
					t.Fatalf("light mode expected foreground glyph ink to deepen strongly (minLuma 0%%=%.1f 50%%=%.1f 100%%=%.1f)",
						darkest0, darkest50, darkest100)
				}
			} else {
				brightest0 := maxRegionLuma(img0, 440, 180, 1000, 560)
				brightest50 := maxRegionLuma(img50, 440, 180, 1000, 560)
				brightest100 := maxRegionLuma(img100, 440, 180, 1000, 560)
				if !(brightest50 > brightest0+6 && brightest100 > brightest50+4 && brightest100 > 240) {
					t.Fatalf("dark mode expected foreground glyph ink to brighten strongly (maxLuma 0%%=%.1f 50%%=%.1f 100%%=%.1f)",
						brightest0, brightest50, brightest100)
				}
			}
		})
	}
}
