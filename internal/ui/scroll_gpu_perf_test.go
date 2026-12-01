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

	"github.com/egoist/mygo/ui"
	vorteximage "github.com/egoist/mygo/vorteximage"

	"kephal/internal/browser"
	"kephal/internal/domain"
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
				Text: fmt.Sprintf("## 第 %d 轮分析结论\n\n- 检查 `workbench-backdrop.Cache()` 是否在滚动帧零重绘\n- 核查 `OpEffect{Backdrop: true}` 的 `down` 降采样倍数与每帧纹理采样次数\n- 确认 `Differ.AddBackdrops` 不会因背景静态模糊触发全屏级联\n\n```go\nfunc renderScrollFrame(w, h int) float64 {\n\t// 2560x1440 @ 500Hz => 2.0 ms budget per frame\n\treturn float64(w*h) / 1e6\n}\n```\n", i),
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
	v.list.FollowEnd = false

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
		browserScroll bool
	}{
		{"SplitWorkspace_Wallpaper", true, true, false, true, false},
		{"SinglePane_Wallpaper", false, true, false, true, false},
		{"SplitWorkspace_NoWallpaper", true, false, false, true, false},
		{"ActiveSpinnerIdle_Wallpaper", true, true, true, false, false},
		{"BrowserScroll_Wallpaper", true, true, false, false, true},
	}

	for _, sc := range scenarios {
		t.Run(sc.name, func(t *testing.T) {
			s, _ := buildScrollGPUBenchDesktop(t, sc.showWorkspace, sc.withWallpaper, sc.activeRun)
			v := s.session(s.selected)
			var benchBrowserFrame *image.RGBA
			if sc.browserScroll {
				s.browserSurface = newBrowserSurfaceHub()
				s.page = wsPageBrowser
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

			probe, err := vorteximage.NewGPUProbe(s.view, vorteximage.GPUProbeOptions{
				Width:     winW,
				Height:    winH,
				Scale:     1,
				FrameRate: winHz,
				Preferences: ui.Preferences{
					ReduceMotion:       false,
					ReduceTransparency: false,
					TextScale:          1,
				},
				EnableGPU: runtime.GOOS == "windows",
			})
			if err != nil {
				t.Fatalf("NewGPUProbe: %v", err)
			}
			defer probe.Close()

			// Warm up past initial panel/stage reveal animations (~1.5s) so we measure a settled
			// production window, then prime the list at row 2 so jump-latest pill is visible.
			const stepDT = 2 * time.Millisecond // 500 Hz display pacing
			var at time.Duration
			for i := 0; i < 30; i++ {
				if sc.scroll && i == 25 {
					v.list.ScrollTo(2, ui.Start)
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

			// Measure 20 frames (either scrolling the list across rows, or idling with active spinner).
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
				lastRep         vorteximage.FrameGPUReport
			)
			rows := []int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 2}
			for i := 0; i < measureFrames; i++ {
				if sc.scroll {
					v.list.ScrollTo(rows[i%len(rows)], ui.Start)
					at += stepDT
				} else if sc.browserScroll {
					// Simulate a new browser frame arriving at 250Hz (4ms) during scrolling.
					benchBrowserFrame.Pix[0] = uint8(i * 11)
					s.browserSurface.updateBitmapMainScaled(77, 1, benchBrowserFrame)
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
			if !sc.scroll && !sc.browserScroll {
				if avgFinal := finalDamageSum / measureFrames; avgFinal > 10.0 {
					t.Fatalf("[%s] active spinner idle damage = %.1f%%, expected <= 10.0%% (must not cascade to whole frame)", sc.name, avgFinal)
				}
				if lastRep.ActiveBackdropCount > 1 {
					t.Fatalf("[%s] active spinner idle should not trigger >1 backdrop pass, got %d", sc.name, lastRep.ActiveBackdropCount)
				}
			}
			if sc.browserScroll {
				if lastRep.ActiveBackdropCount != 0 {
					t.Fatalf("[%s] browser frame update must trigger 0 backdrop passes, got %d", sc.name, lastRep.ActiveBackdropCount)
				}
			}
		})
	}
}
