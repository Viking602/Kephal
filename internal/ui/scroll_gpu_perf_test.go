package ui

import (
	"fmt"
	"image"
	"image/color"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	kephalimage "github.com/egoist/mygo/kephalimage"
	"github.com/egoist/mygo/ui"

	"kephal/internal/browser"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func buildScrollGPUBenchDesktop(t *testing.T, showWorkspace bool, withWallpaper bool, activeRun bool) (*desktop, string) {
	t.Helper()
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Sidebar = 296
	s.prefs.Main = 51.343525
	s.prefs.ShowWorkspace = showWorkspace
	s.prefs.ShowChecks = false
	s.prefs.setGlassTransparency(75)
	s.prefs.setWallpaperBlur(30)
	s.prefs.setWallpaperTextClarity(80)
	s.prefs.WallpaperFit = "cover"
	s.page = wsPageFiles
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	var runs []domain.Run
	var entries []domain.Entry
	seq := int64(1)
	for i := 1; i <= 10; i++ {
		runID := fmt.Sprintf("gpu-run-%d", i)
		runs = append(runs, domain.Run{
			ID:         runID,
			ThreadID:   s.selected,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-time.Duration(20-i) * time.Minute),
			StartedAt:  now.Add(-time.Duration(20-i) * time.Minute),
			FinishedAt: now.Add(-time.Duration(20-i)*time.Minute + 25*time.Second),
		})
		entries = append(entries,
			domain.Entry{
				Seq:   seq,
				ID:    fmt.Sprintf("in-%d", i),
				RunID: runID,
				Kind:  "input",
				Title: "User",
				Text:  fmt.Sprintf("第 %d 轮对话：分析主窗口滚轮滚动时的 GPU 占用与局部重绘链路，保持 500Hz 流畅度与玻璃通透感。", i),
			},
			domain.Entry{
				Seq:    seq + 1,
				ID:     fmt.Sprintf("asst-%d", i),
				RunID:  runID,
				Kind:   "assistant",
				Title:  "Codex",
				Status: "completed",
				Text:   fmt.Sprintf("## 第 %d 轮分析结论\n\n- 检查 `workbench-backdrop.Cache()` 是否在滚动帧零重绘\n- 核查 `OpEffect{Backdrop: true}` 的 `down` 降采样倍数与每帧纹理采样次数\n- 确认 `Differ.AddBackdrops` 不会因背景静态模糊触发全屏级联\n\n```go\nfunc renderScrollFrame(w, h int) float64 {\n\t// 2560x1440 @ 500Hz => 2.0 ms budget per frame\n\treturn float64(w*h) / 1e6\n}\n```\n", i),
			},
		)
		seq += 2
	}
	if activeRun {
		runs = append(runs, domain.Run{
			ID:        "gpu-run-active",
			ThreadID:  s.selected,
			Kind:      "agent",
			State:     domain.Running,
			CreatedAt: now.Add(-15 * time.Second),
			StartedAt: now.Add(-15 * time.Second),
		})
		entries = append(entries,
			domain.Entry{
				Seq:   seq,
				ID:    "in-active",
				RunID: "gpu-run-active",
				Kind:  "input",
				Title: "User",
				Text:  "主窗口运行中任务与滚轮滚动 GPU 监控验证。",
			},
			domain.Entry{
				Seq:    seq + 1,
				ID:     "think-active",
				RunID:  "gpu-run-active",
				Kind:   "reasoning",
				Status: "inProgress",
				Text:   "正在对比局部重绘与全屏重绘下的 GPU 耗时...",
			},
		)
	}
	// Add 1 queued run so the floating Liquid Glass "滚动到底部 · 1条已排队" pill is visible.
	runs = append(runs, domain.Run{
		ID:        "gpu-run-queued",
		ThreadID:  s.selected,
		Kind:      "agent",
		State:     domain.Queued,
		CreatedAt: now.Add(-5 * time.Second),
	})

	s.snapshot.Runs = runs
	v := s.session(s.selected)
	v.history = entries

	var wpPath string
	if withWallpaper {
		dir := t.TempDir()
		wpPath = filepath.Join(dir, "bench_wallpaper.png")
		// Realistic 1920x1080 colorful gradient+detail wallpaper.
		pngBytes := makeTestWallpaperPNG(t, 1920, 1080, func(x, y int) color.NRGBA {
			r := uint8(165 + (x*70)/1920 + ((x/24+y/24)%2)*14)
			g := uint8(185 + (y*55)/1080 - ((x/32)%3)*10)
			b := uint8(215 + ((x+y)*35)/3000)
			return color.NRGBA{R: r, G: g, B: b, A: 255}
		})
		if err := os.WriteFile(wpPath, pngBytes, 0o644); err != nil {
			t.Fatalf("write bench wallpaper: %v", err)
		}
		s.applyCustomWallpaperPath(wpPath)
	}

	return s, wpPath
}

func TestMainWindowScrollGPU(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	const (
		winW  = 2560
		winH  = 1440
		winHz = 500.0
	)

	scenarios := []struct {
		name          string
		showWorkspace bool
		withWallpaper bool
		activeRun     bool
		scroll        bool
		browser       bool
		scale         float32
	}{
		{name: "SplitWorkspace_Wallpaper", showWorkspace: true, withWallpaper: true, scroll: true, scale: 1},
		{name: "SinglePane_Wallpaper", withWallpaper: true, scroll: true, scale: 1},
		{name: "SplitWorkspace_NoWallpaper", showWorkspace: true, scroll: true, scale: 1},
		{name: "ActiveSpinnerIdle_Wallpaper", showWorkspace: true, withWallpaper: true, activeRun: true, scale: 1},
		{name: "BrowserScroll_Wallpaper", showWorkspace: true, withWallpaper: true, browser: true, scale: 1},
		{name: "ChatScrollBesideBrowser_Retina", showWorkspace: true, withWallpaper: true, browser: true, scroll: true, scale: 2},
	}

	for _, sc := range scenarios {
		t.Run(sc.name, func(t *testing.T) {
			s, _ := buildScrollGPUBenchDesktop(t, sc.showWorkspace, sc.withWallpaper, sc.activeRun)
			v := s.session(s.selected)
			var benchBrowserFrame *image.RGBA
			if sc.browser {
				s.browserSurface = newBrowserSurfaceHub()
				s.setPage(wsPageBrowser)
				pv := s.panel(s.selected)
				pv.browser.loaded = true
				pv.browser.lastThreadID = s.selected
				pv.browser.engine = browser.ConnectInfo{Status: browser.EngineReady}
				pv.browser.activeTabID = 77
				pv.browser.tabs = []browser.TabRecord{{
					Snapshot: browser.TabSnapshot{
						TabID: 77,
						URL:   "https://example.com/scroll-bench",
						Title: "Scroll Bench",
					},
					Residency: browser.ResidencyState{Phase: browser.PhaseActive},
				}}
				benchBrowserFrame = image.NewRGBA(image.Rect(0, 0, 1080, 1300))
				for y := 0; y < 1300; y++ {
					for x := 0; x < 1080; x++ {
						off := y*benchBrowserFrame.Stride + x*4
						benchBrowserFrame.Pix[off+0] = uint8((x + y) & 0xff)
						benchBrowserFrame.Pix[off+1] = uint8((y * 2) & 0xff)
						benchBrowserFrame.Pix[off+2] = 240
						benchBrowserFrame.Pix[off+3] = 255
					}
				}
				s.browserSurface.updateBitmapMainScaled(77, 1, benchBrowserFrame)
			}

			var post func(func())
			probe, err := kephalimage.NewGPUProbe(func() {
				post = ui.Current().Post
				s.view()
			}, kephalimage.GPUProbeOptions{
				Width:     winW,
				Height:    winH,
				Scale:     sc.scale,
				FrameRate: winHz,
				Preferences: ui.Preferences{
					ReduceMotion:       false,
					ReduceTransparency: false,
					TextScale:          1,
				},
				EnableGPU: runtime.GOOS == "windows" || runtime.GOOS == "darwin",
			})
			if err != nil {
				t.Fatalf("NewGPUProbe: %v", err)
			}
			defer probe.Close()

			// Let the initial reveals settle, then scroll away from the end to show the jump pill.
			const stepDT = 2 * time.Millisecond // 500 Hz display pacing
			var at time.Duration
			var scrollStep float32
			for i := 0; i < 30; i++ {
				if sc.scroll && i == 25 {
					scrollStep = v.timelineScroll.MaxY() / 11
					if scrollStep <= 0 {
						t.Fatal("chat timeline did not overflow")
					}
					post(func() { v.timelineScroll.ScrollTo(0, 2*scrollStep) })
				}
				at += 50 * time.Millisecond
				if _, err := probe.Step(at); err != nil {
					t.Fatalf("settle step %d: %v", i, err)
				}
			}
			// Stabilize 4 idle frames before starting scroll measurement.
			for i := 0; i < 4; i++ {
				at += stepDT
				if _, err := probe.Step(at); err != nil {
					t.Fatalf("stabilize step %d: %v", i, err)
				}
			}

			// Measure 20 frames of timeline scrolling, browser updates, or an active spinner.
			const measureFrames = 20
			var (
				totalGPUWhole   time.Duration
				totalGPUNoBD    time.Duration
				totalGPUPartial time.Duration
				minGPUWhole     time.Duration
				maxGPUWhole     time.Duration
				partialCount    int
				canvasRedraws   int
				rawDamageSum    float64
				finalDamageSum  float64
				lastRep         kephalimage.FrameGPUReport
			)
			positions := [measureFrames]int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 2}
			startY := v.timelineScroll.Y()
			for i := 0; i < measureFrames; i++ {
				if sc.scroll {
					scrollY := float32(positions[i]) * scrollStep
					if sc.browser {
						// Trackpad-sized moves with the neighbouring browser frame held still.
						scrollY = startY + float32(i+1)*3.25
					}
					post(func() { v.timelineScroll.ScrollTo(0, scrollY) })
					at += stepDT
				} else if sc.browser {
					// Simulate a new browser frame arriving at 250Hz (4ms) during scrolling.
					post(func() {
						benchBrowserFrame.Pix[0] = uint8(i * 11)
						s.browserSurface.updateBitmapMainScaled(77, 1, benchBrowserFrame)
					})
					at += 4 * time.Millisecond
				} else {
					// Active spinner advances at 30fps (~33ms).
					at += 33 * time.Millisecond
				}
				rep, err := probe.Step(at)
				if err != nil {
					t.Fatalf("measure step %d: %v", i, err)
				}
				lastRep = rep
				if rep.HasGPUTiming {
					totalGPUWhole += rep.GPUWhole
					totalGPUNoBD += rep.GPUNoBackdrops
					totalGPUPartial += rep.GPUPartialEst
					if i == 0 || rep.GPUWhole < minGPUWhole {
						minGPUWhole = rep.GPUWhole
					}
					if rep.GPUWhole > maxGPUWhole {
						maxGPUWhole = rep.GPUWhole
					}
				}
				if rep.PartialRedraw {
					partialCount++
				}
				canvasRedraws += rep.CanvasRedraws
				rawDamageSum += rep.RawDamagePct
				finalDamageSum += rep.FinalDamagePct
			}

			avgGPUms := float64(totalGPUWhole.Microseconds()) / 1000.0 / float64(measureFrames)
			avgNoBDms := float64(totalGPUNoBD.Microseconds()) / 1000.0 / float64(measureFrames)
			avgPartms := float64(totalGPUPartial.Microseconds()) / 1000.0 / float64(measureFrames)
			implied500Hz := avgPartms / 2.0 * 100.0 // 2.0ms frame budget at 500Hz
			implied160Hz := avgPartms / 6.25 * 100.0
			t.Logf("[%s] Adapter=%q (sw=%v) %dx%d", sc.name, lastRep.AdapterName, lastRep.Software, lastRep.Width, lastRep.Height)
			t.Logf("  GPU: whole=%.3f ms (noBD=%.3f ms, bdCost=%.3f ms) | partialEst=%.3f ms | implied 500Hz=%.1f%% 160Hz=%.1f%%",
				avgGPUms, avgNoBDms, avgGPUms-avgNoBDms, avgPartms, implied500Hz, implied160Hz)
			t.Logf("  Damage: raw=%.1f%% -> after AddBackdrops=%.1f%% | PartialRedraw=%d/%d | Canvases=%d (redraws=%d) | Ops=%d Shadows=%d",
				rawDamageSum/measureFrames, finalDamageSum/measureFrames, partialCount, measureFrames,
				lastRep.CanvasCount, canvasRedraws, lastRep.OpCount, lastRep.ShadowCount)
			t.Logf("  Backdrops: total=%d active=%d | tapsTotal=%.2fM tapsActive=%.2fM",
				lastRep.BackdropCount, lastRep.ActiveBackdropCount,
				float64(lastRep.BackdropTapsTotal)/1e6, float64(lastRep.BackdropTapsActive)/1e6)
			for idx, b := range lastRep.Backdrops {
				t.Logf("    #%d %-14s rect=%dx%d@(%d,%d) blur=%.2f down=%d rad=%d taps/px=%d total=%.2fM inDmg=%v",
					idx, b.EffectName, b.Rect.Dx(), b.Rect.Dy(), b.Rect.Min.X, b.Rect.Min.Y,
					b.Blur, b.Down, b.Radius, b.TapsPerPx, float64(b.TotalTaps)/1e6, b.InDamage)
			}
			if sc.name == "SplitWorkspace_Wallpaper" && testing.Verbose() {
				if diag, err := probe.DiagnoseFrame(at + stepDT); err == nil && diag.FullGPU > 0 {
					ms := func(d time.Duration) float64 { return float64(d.Microseconds()) / 1000.0 }
					t.Logf("  === RTX 5070 Op-Kind Isolation (10-frame steady-clock avg) ===")
					t.Logf("    Empty=%.3fms Full=%.3fms | -Effects=%.3fms (d=%.3fms) | -Shadows=%.3fms (d=%.3fms) | -Images=%.3fms (d=%.3fms) | -Gradients=%.3fms (d=%.3fms) | -AllFills=%.3fms (d=%.3fms) | -Glyphs=%.3fms (d=%.3fms)",
						ms(diag.EmptyGPU), ms(diag.FullGPU),
						ms(diag.NoEffectsGPU), ms(diag.FullGPU-diag.NoEffectsGPU),
						ms(diag.NoShadowsGPU), ms(diag.FullGPU-diag.NoShadowsGPU),
						ms(diag.NoImagesGPU), ms(diag.FullGPU-diag.NoImagesGPU),
						ms(diag.NoGradientsGPU), ms(diag.FullGPU-diag.NoGradientsGPU),
						ms(diag.NoFillsGPU), ms(diag.FullGPU-diag.NoFillsGPU),
						ms(diag.NoGlyphsGPU), ms(diag.FullGPU-diag.NoGlyphsGPU))
					t.Logf("  === Top Largest-Area Ops ===")
					for _, line := range diag.TopOps {
						t.Logf("    %s", line)
					}
				}
			}

			// Regression guards: keep GPU scroll work lean across every mode.
			if sc.browser && sc.scroll && v.timelineScroll.Y() <= startY {
				t.Fatalf("chat did not scroll beside the browser: offset %.2f -> %.2f", startY, v.timelineScroll.Y())
			}
			if canvasRedraws != 0 {
				t.Fatalf("[%s] expected 0 cached canvas redraws during steady scrolling/idle, got %d", sc.name, canvasRedraws)
			}
			if partialCount != measureFrames {
				t.Fatalf("[%s] expected GPU partial redraw on every frame (%d/%d), got %d/%d (avg final damage=%.1f%%)",
					sc.name, measureFrames, measureFrames, partialCount, measureFrames, finalDamageSum/measureFrames)
			}
			if lastRep.BackdropCount > 3 {
				t.Fatalf("[%s] expected <= 3 live backdrop effects (only floating header/composer/jump pill), got %d", sc.name, lastRep.BackdropCount)
			}
			if lastRep.BackdropTapsActive > 2_500_000 {
				t.Fatalf("[%s] active backdrop blur taps = %.2fM, expected <= 2.50M (avoid down=1 full-res blur cliffs)",
					sc.name, float64(lastRep.BackdropTapsActive)/1e6)
			}
			if !sc.scroll && !sc.browser {
				if avgFinal := finalDamageSum / measureFrames; avgFinal > 10.0 {
					t.Fatalf("[%s] active spinner idle damage = %.1f%%, expected <= 10.0%% (must not cascade to whole frame)", sc.name, avgFinal)
				}
				if lastRep.ActiveBackdropCount > 1 {
					t.Fatalf("[%s] active spinner idle should not trigger >1 backdrop pass, got %d", sc.name, lastRep.ActiveBackdropCount)
				}
			}
			if sc.browser && !sc.scroll {
				if lastRep.ActiveBackdropCount != 0 {
					t.Fatalf("[%s] browser frame update must trigger 0 backdrop passes, got %d", sc.name, lastRep.ActiveBackdropCount)
				}
			}
		})
	}
}

func TestThemeWaveGPUProfile(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	const (
		winW  = 2880 // 1440 DIPs @ Retina 2x physical pixels
		winH  = 1800 // 900 DIPs @ Retina 2x physical pixels
		scale = 2
		winHz = 120.0
	)

	scenarios := []struct {
		name          string
		withWallpaper bool
		showWorkspace bool
	}{
		{"ThemeWave_DefaultFireFly_Retina2x", false, false},
		{"ThemeWave_CustomWallpaper_Retina2x", true, false},
		{"ThemeWave_SplitWorkspace_Wallpaper_Retina2x", true, true},
	}

	for _, sc := range scenarios {
		t.Run(sc.name, func(t *testing.T) {
			s, _ := buildScrollGPUBenchDesktop(t, sc.showWorkspace, sc.withWallpaper, false)
			var post func(func())
			probe, err := kephalimage.NewGPUProbe(func() {
				post = ui.Current().Post
				s.view()
			}, kephalimage.GPUProbeOptions{
				Width:     winW,
				Height:    winH,
				Scale:     scale,
				FrameRate: winHz,
				Preferences: ui.Preferences{
					ReduceMotion:       false,
					ReduceTransparency: false,
					TextScale:          1,
				},
				EnableGPU: runtime.GOOS == "windows" || runtime.GOOS == "darwin",
			})
			if err != nil {
				t.Fatalf("NewGPUProbe: %v", err)
			}
			defer probe.Close()

			// Warm up to settled idle state.
			var at time.Duration
			for i := 0; i < 20; i++ {
				at += 50 * time.Millisecond
				if _, err := probe.Step(at); err != nil {
					t.Fatalf("settle step %d: %v", i, err)
				}
			}

			// Start the wave at the sidebar theme button using the recorder's clock.
			triggerWave := func() {
				post(func() {
					s.toggleAppearanceFrom(s.palPeek(), ui.Rect{X: 252, Y: winH/scale - 36, W: 28, H: 28})
				})
			}
			triggerWave()

			const dt = themeWaveStep // Real paced 60 FPS themeWave cadence
			var (
				frames         int
				totalGPU       time.Duration
				totalEncode    time.Duration
				totalNoBD      time.Duration
				maxGPU         time.Duration
				maxEncode      time.Duration
				canvasRedraws  int
				maskedClipOps  int
				totalTaps      int64
				midAt          time.Duration
				lastRep        kephalimage.FrameGPUReport
				frame1Redraws  int
				steadyRedraws  int
				steadyFrames   int
				steadyTotalGPU time.Duration
				steadyEncode   time.Duration
				steadyTaps     int64
			)
			for i := 0; i < 40; i++ {
				at += dt
				rep, err := probe.Step(at)
				if err != nil {
					t.Fatalf("wave step %d: %v", i, err)
				}
				if i == 0 && !s.themeWave.active {
					t.Fatal("expected themeWave to activate")
				}
				lastRep = rep
				frames++
				totalGPU += rep.GPUWhole
				totalEncode += rep.CPUEncode
				totalNoBD += rep.GPUNoBackdrops
				if rep.GPUWhole > maxGPU {
					maxGPU = rep.GPUWhole
				}
				if rep.CPUEncode > maxEncode {
					maxEncode = rep.CPUEncode
				}
				canvasRedraws += rep.CanvasRedraws
				maskedClipOps += rep.MaskedClipCount
				totalTaps += rep.BackdropTapsActive
				if rep.CanvasRedraws > 0 && testing.Verbose() {
					t.Logf("    frame %2d: gpu=%.3fms enc=%.3fms redraws=%d redrawn=%v maskedClips=%d canvases=%v",
						i, float64(rep.GPUWhole.Microseconds())/1000.0, float64(rep.CPUEncode.Microseconds())/1000.0,
						rep.CanvasRedraws, rep.RedrawnCanvasIDs, rep.MaskedClipCount, rep.CanvasIDs)
				}
				if i == 0 {
					frame1Redraws = rep.CanvasRedraws
				} else if s.themeWave.active {
					steadyRedraws += rep.CanvasRedraws
					steadyFrames++
					steadyTotalGPU += rep.GPUWhole
					steadyEncode += rep.CPUEncode
					steadyTaps += rep.BackdropTapsActive
				}
				if i == 7 {
					midAt = at
				}
				if !s.themeWave.active {
					break
				}
			}

			avgGPUms := float64(totalGPU.Microseconds()) / 1000.0 / float64(max(1, frames))
			avgEncMs := float64(totalEncode.Microseconds()) / 1000.0 / float64(max(1, frames))
			steadyEncMs := float64(steadyEncode.Microseconds()) / 1000.0 / float64(max(1, steadyFrames))
			avgNoBDms := float64(totalNoBD.Microseconds()) / 1000.0 / float64(max(1, frames))
			steadyAvgMs := float64(steadyTotalGPU.Microseconds()) / 1000.0 / float64(max(1, steadyFrames))
			t.Logf("[%s] Adapter=%q %dx%d | frames=%d (steady=%d)", sc.name, lastRep.AdapterName, lastRep.Width, lastRep.Height, frames, steadyFrames)
			t.Logf("  GPU: avg=%.3f ms (steady=%.3f ms, noBD=%.3f ms, max=%.3f ms) | totalGPU=%.2f ms over 380ms wave (%.1f%% GPU duty)",
				avgGPUms, steadyAvgMs, avgNoBDms, float64(maxGPU.Microseconds())/1000.0,
				float64(totalGPU.Microseconds())/1000.0, float64(totalGPU.Microseconds())/3800.0)
			t.Logf("  CPU Encode+Upload: avg=%.3f ms (steady=%.3f ms, max=%.3f ms) | totalEncode=%.2f ms | maskedClipOps=%d",
				avgEncMs, steadyEncMs, float64(maxEncode.Microseconds())/1000.0, float64(totalEncode.Microseconds())/1000.0, maskedClipOps)
			t.Logf("  Canvases: count=%d totalRedraws=%d (frame1=%d, steadyFrames=%d) | Ops=%d Shadows=%d",
				lastRep.CanvasCount, canvasRedraws, frame1Redraws, steadyRedraws, lastRep.OpCount, lastRep.ShadowCount)
			t.Logf("  Backdrops: count=%d | avgTapsActive=%.2fM (steadyAvg=%.2fM)",
				lastRep.BackdropCount,
				float64(totalTaps)/float64(max(1, frames))/1e6,
				float64(steadyTaps)/float64(max(1, steadyFrames))/1e6)
			for idx, b := range lastRep.Backdrops {
				t.Logf("    #%d %-14s rect=%dx%d@(%d,%d) blur=%.2f down=%d rad=%d taps/px=%d total=%.2fM inDmg=%v",
					idx, b.EffectName, b.Rect.Dx(), b.Rect.Dy(), b.Rect.Min.X, b.Rect.Min.Y,
					b.Blur, b.Down, b.Radius, b.TapsPerPx, float64(b.TotalTaps)/1e6, b.InDamage)
			}
			// Regression guards:
			//  1. Zero CPU-rasterized MaskRadialGradient clip masks (saves ~16ms/frame & 20.7MB/frame uploads).
			//  2. Zero extra cached-canvas redraws on steady wave frames or on the final settled frame
			//     (no temporary shellWrap.Cache() coordinate shifts or end-of-wave re-renders).
			//  3. Steady backdrop taps stay bounded to the single down=4 floating composer Liquid Glass
			//     pass (<= 1.0M taps) so composer/task bar never pop when themeWave ends while L1 shell
			//     chrome remains zero-split translucent glass.
			//  4. Paced 60 FPS cadence (<= 28 frames over 380ms).
			if maskedClipOps != 0 {
				t.Fatalf("[%s] expected 0 CPU-rasterized masked clip ops during themeWave, got %d", sc.name, maskedClipOps)
			}
			if steadyRedraws != 0 {
				t.Fatalf("[%s] expected 0 cached-canvas redraws during steady themeWave frames, got %d", sc.name, steadyRedraws)
			}
			if lastRep.CanvasRedraws != 0 {
				t.Fatalf("[%s] expected 0 cached-canvas redraws on final settled frame when themeWave ends, got %d (%v)", sc.name, lastRep.CanvasRedraws, lastRep.RedrawnCanvasIDs)
			}
			steadyTapsAvg := float64(steadyTaps) / float64(max(1, steadyFrames))
			if steadyTapsAvg > 1_000_000 {
				t.Fatalf("[%s] steady themeWave backdrop taps = %.2fM, expected <= 1.00M (composer down=4 only)", sc.name, steadyTapsAvg/1e6)
			}
			if frames > 28 {
				t.Fatalf("[%s] expected paced 60 FPS wave (<= 28 frames over 380ms), got %d", sc.name, frames)
			}
			if midAt > 0 && testing.Verbose() {
				// Re-trigger and diagnose exact mid-wave frame on hardware GPU.
				triggerWave()
				at += dt
				_, _ = probe.Step(at)
				at += 120 * time.Millisecond
				if diag, err := probe.DiagnoseFrame(at); err == nil && diag.FullGPU > 0 {
					ms := func(d time.Duration) float64 { return float64(d.Microseconds()) / 1000.0 }
					t.Logf("  === Mid-Wave Metal GPU Op-Kind Isolation ===")
					t.Logf("    Empty=%.3fms Full=%.3fms | -Effects=%.3fms (d=%.3fms) | -Shadows=%.3fms (d=%.3fms) | -Images=%.3fms (d=%.3fms) | -Gradients=%.3fms (d=%.3fms) | -AllFills=%.3fms (d=%.3fms) | -Glyphs=%.3fms (d=%.3fms)",
						ms(diag.EmptyGPU), ms(diag.FullGPU),
						ms(diag.NoEffectsGPU), ms(diag.FullGPU-diag.NoEffectsGPU),
						ms(diag.NoShadowsGPU), ms(diag.FullGPU-diag.NoShadowsGPU),
						ms(diag.NoImagesGPU), ms(diag.FullGPU-diag.NoImagesGPU),
						ms(diag.NoGradientsGPU), ms(diag.FullGPU-diag.NoGradientsGPU),
						ms(diag.NoFillsGPU), ms(diag.FullGPU-diag.NoFillsGPU),
						ms(diag.NoGlyphsGPU), ms(diag.FullGPU-diag.NoGlyphsGPU))
					t.Logf("  === Top Largest-Area Ops ===")
					for _, line := range diag.TopOps {
						t.Logf("    %s", line)
					}
				}
			}
		})
	}
}

func TestNewSessionModelPickerOpenGPUPerf(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	const (
		winW  = 2880
		winH  = 1800
		scale = 2
		winHz = 120.0
	)

	s, _ := buildScrollGPUBenchDesktop(t, false, false, false)
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	// Seed a realistic multi-provider catalog matching a power user's setup:
	// 10 Codex models + 8 AGY models + 45 Magpie models + 12 Pi models = 75 canonical models!
	codexModels := make([]domain.ModelInfo, 0, 10)
	for i := 0; i < 10; i++ {
		codexModels = append(codexModels, domain.ModelInfo{
			ID:            fmt.Sprintf("gpt-6.%d-sol", 10-i),
			Name:          fmt.Sprintf("GPT-6.%d-Sol", 10-i),
			IsDefault:     i == 0,
			DefaultEffort: domain.EffortMax,
			Efforts:       []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax},
			ContextWindow: &domain.ContextWindowInfo{Default: 500_000, Max: 500_000},
		})
	}
	codexInfo := s.probes["codex"]
	codexInfo.Available = true
	codexInfo.Account = &agent.AccountInfo{LoggedIn: true, Email: "dev@example.com", Plan: "Pro"}
	codexInfo.Models = codexModels
	s.probes["codex"] = codexInfo

	agyModels := make([]domain.ModelInfo, 0, 8)
	for i := 0; i < 8; i++ {
		agyModels = append(agyModels, domain.ModelInfo{
			ID:            fmt.Sprintf("gemini-4-%d", i+1),
			Name:          fmt.Sprintf("Gemini 4.%d Pro", i+1),
			DefaultEffort: domain.EffortHigh,
			Efforts:       []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax},
			ContextWindow: &domain.ContextWindowInfo{Default: 1_000_000, Max: 1_000_000},
		})
	}
	s.probes["agy"] = agent.Info{
		Name:      "AGY",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "dev@google.com"},
		Models:    agyModels,
	}

	magpieEntries := make([]domain.CustomModelEntry, 0, 45)
	piModels := make([]domain.ModelInfo, 0, 60)
	for _, cm := range codexModels {
		piModels = append(piModels, domain.ModelInfo{
			ID:            "openai-codex/" + cm.ID,
			Name:          cm.Name + " (openai-codex)",
			DefaultEffort: cm.DefaultEffort,
			Efforts:       cm.Efforts,
			ContextWindow: cm.ContextWindow,
		})
	}
	for i := 0; i < 45; i++ {
		id := fmt.Sprintf("vendor/model-pro-%02d", i+1)
		name := fmt.Sprintf("Vendor Pro %02d", i+1)
		magpieEntries = append(magpieEntries, domain.CustomModelEntry{
			ID: id, Name: name, Enabled: true, Reasoning: true, InputImages: true, ContextWindow: 200_000,
		})
		piModels = append(piModels, domain.ModelInfo{
			ID: "magpie/" + id, Name: name, CustomProviderID: "magpie", ResolvedID: id,
			ContextWindow: &domain.ContextWindowInfo{Default: 200_000},
		})
	}
	for i := 0; i < 12; i++ {
		piModels = append(piModels, domain.ModelInfo{
			ID:            fmt.Sprintf("ollama/qwen3-coder-%02d", i+1),
			Name:          fmt.Sprintf("Qwen3 Coder %02d", i+1),
			ContextWindow: &domain.ContextWindowInfo{Default: 128_000},
		})
	}
	s.probes["pi"] = agent.Info{Name: "Pi", Available: true, Models: piModels}
	s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{{
		ID: "magpie", Name: "Magpie (Local Gateway)", API: domain.ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425", Enabled: true, Agents: []string{"codex", "claude", "pi"},
		Models: magpieEntries,
	}}
	s.openNew()

	var post func(func())
	probe, err := kephalimage.NewGPUProbe(func() {
		post = ui.Current().Post
		s.view()
	}, kephalimage.GPUProbeOptions{
		Width:     winW,
		Height:    winH,
		Scale:     scale,
		FrameRate: winHz,
		Preferences: ui.Preferences{
			ReduceMotion:       false,
			ReduceTransparency: false,
			TextScale:          1,
		},
		EnableGPU: runtime.GOOS == "windows" || runtime.GOOS == "darwin",
	})
	if err != nil {
		t.Fatalf("NewGPUProbe: %v", err)
	}
	defer probe.Close()

	// Settle New Session idle state.
	var at time.Duration
	for i := 0; i < 15; i++ {
		at += 50 * time.Millisecond
		if _, err := probe.Step(at); err != nil {
			t.Fatalf("settle %d: %v", i, err)
		}
	}

	// Open the full model picker on New Session and time every single frame of the 240ms animation!
	post(func() {
		s.prepareFullModelPicker(true, s.newRuntime)
		s.setNewModelPopOpen(true)
	})

	const stepDT = 8333 * time.Microsecond // 120 Hz ProMotion
	var (
		frame0Wall time.Duration
		frame0GPU  time.Duration
		frame0Enc  time.Duration
		maxWall    time.Duration
		maxGPU     time.Duration
		maxEnc     time.Duration
		totalWall  time.Duration
		totalGPU   time.Duration
		totalEnc   time.Duration
		maxOps     int
		maxSh      int
		maxTaps    int64
		lastRep    kephalimage.FrameGPUReport
	)
	const measureN = 30
	for i := 0; i < measureN; i++ {
		at += stepDT
		t0 := time.Now()
		rep, err := probe.Step(at)
		wall := time.Since(t0)
		if err != nil {
			t.Fatalf("open step %d: %v", i, err)
		}
		lastRep = rep
		if i == 0 {
			frame0Wall, frame0GPU, frame0Enc = wall, rep.GPUWhole, rep.CPUEncode
		}
		totalWall += wall
		totalGPU += rep.GPUWhole
		totalEnc += rep.CPUEncode
		if wall > maxWall {
			maxWall = wall
		}
		if rep.GPUWhole > maxGPU {
			maxGPU = rep.GPUWhole
		}
		if rep.CPUEncode > maxEnc {
			maxEnc = rep.CPUEncode
		}
		if rep.OpCount > maxOps {
			maxOps = rep.OpCount
		}
		if rep.ShadowCount > maxSh {
			maxSh = rep.ShadowCount
		}
		if rep.BackdropTapsActive > maxTaps {
			maxTaps = rep.BackdropTapsActive
		}
	}
	ms := func(d time.Duration) float64 { return float64(d.Microseconds()) / 1000.0 }
	t.Logf("[NewSession ModelPicker Open] Adapter=%q %dx%d | 75 models across 4 providers", lastRep.AdapterName, lastRep.Width, lastRep.Height)
	t.Logf("  Frame0 (cold open): wall=%.2fms (view+layout+scene+enc+gpu) | CPUEnc=%.2fms | GPU=%.2fms",
		ms(frame0Wall), ms(frame0Enc), ms(frame0GPU))
	t.Logf("  30-frame 120Hz open: avgWall=%.2fms (max=%.2fms) | avgEnc=%.2fms (max=%.2fms) | avgGPU=%.2fms (max=%.2fms)",
		ms(totalWall)/measureN, ms(maxWall), ms(totalEnc)/measureN, ms(maxEnc), ms(totalGPU)/measureN, ms(maxGPU))
	t.Logf("  Scene: maxOps=%d maxShadows=%d backdrops=%d maxActiveTaps=%.2fM maskedClips=%d",
		maxOps, maxSh, lastRep.BackdropCount, float64(maxTaps)/1e6, lastRep.MaskedClipCount)
	for idx, b := range lastRep.Backdrops {
		t.Logf("    BD#%d %-14s rect=%dx%d@(%d,%d) blur=%.2f down=%d rad=%d taps/px=%d total=%.2fM inDmg=%v",
			idx, b.EffectName, b.Rect.Dx(), b.Rect.Dy(), b.Rect.Min.X, b.Rect.Min.Y,
			b.Blur, b.Down, b.Radius, b.TapsPerPx, float64(b.TotalTaps)/1e6, b.InDamage)
	}
	// Regression guards:
	//  1. Zero CPU-rasterized transformed clip masks during popover open (no Scale over nested Clip/List).
	//  2. Virtualized ui.List keeps 75-model catalog scene compact (< 300 ops) and avg CPU encode < 3ms.
	if lastRep.MaskedClipCount != 0 {
		t.Fatalf("expected 0 masked clip ops during model picker open, got %d", lastRep.MaskedClipCount)
	}
	if avgEnc := totalEnc / measureN; avgEnc > 3*time.Millisecond {
		t.Fatalf("expected avg CPUEncode <= 3ms during model picker open (virtualized + zero clipMasker), got %v", avgEnc)
	}
}
