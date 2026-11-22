package ui

import "testing"

func TestAdaptiveDefaultWindowSize(t *testing.T) {
	// 2560x1392 work area (2K 16:9 @ 100%): should closely match the ~1858x1190 reference
	w, h := adaptiveDefaultWindowSize(2560, 1392)
	if w < 1820 || w > 1900 || h < 1170 || h > 1210 {
		t.Fatalf("2K 2560x1392 expected ~1856x1190, got %dx%d", w, h)
	}

	// 1920x1032 (1080p @ 100%): roomy desktop proportions
	w, h = adaptiveDefaultWindowSize(1920, 1032)
	if w < 1420 || w > 1600 || h < 860 || h > 920 {
		t.Fatalf("1080p 1920x1032 got unexpected %dx%d", w, h)
	}

	// 1536x824 (1080p @ 125% HiDPI): comfortable width & height within work area
	w, h = adaptiveDefaultWindowSize(1536, 824)
	if w < 1160 || w > 1400 || h < 680 || h > 760 {
		t.Fatalf("1536x824 HiDPI got unexpected %dx%d", w, h)
	}

	// 1512x944 (14" 16:10 MacBook Pro)
	w, h = adaptiveDefaultWindowSize(1512, 944)
	if w < 1200 || w > 1380 || h < 780 || h > 850 {
		t.Fatalf("1512x944 16:10 got unexpected %dx%d", w, h)
	}

	// 3440x1392 (21:9 ultrawide): must stay comfortably bounded instead of stretching full width
	w, h = adaptiveDefaultWindowSize(3440, 1392)
	if w < 1800 || w > 2100 || h < 1160 || h > 1220 {
		t.Fatalf("3440x1392 ultrawide got unexpected %dx%d", w, h)
	}

	// 1080x1872 (portrait): must never exceed work area width
	w, h = adaptiveDefaultWindowSize(1080, 1872)
	if w > 1048 || w < 850 || h < 1000 || h > 1400 {
		t.Fatalf("1080x1872 portrait got unexpected %dx%d", w, h)
	}

	// Zero work area falls back safely
	w, h = adaptiveDefaultWindowSize(0, 0)
	if w != fallbackDefaultW || h != fallbackDefaultH {
		t.Fatalf("fallback size mismatch: got %dx%d", w, h)
	}
}

func TestResolveInitialWindowSizeAndUserCustomization(t *testing.T) {
	// 1. First launch (WindowCustomSize=false): adapts to current display
	p := prefs{}
	w1, h1, max1 := resolveInitialWindowSize(p, 2560, 1392)
	if max1 || w1 < 1820 || h1 < 1170 {
		t.Fatalf("first launch on 2K got %dx%d max=%v", w1, h1, max1)
	}

	// 2. Small OS frame jitter (+4px) during/after launch must NOT flip WindowCustomSize
	if changed := applyWindowResizeState(&p, w1, h1, false, w1+4, h1-4, false, false, false, true); changed || p.WindowCustomSize {
		t.Fatalf("small OS frame jitter should not mark custom size: changed=%v prefs=%+v", changed, p)
	}

	// 3. Switching to another monitor while still uncustomized continues adapting to default
	w2, h2, _ := resolveInitialWindowSize(p, 1920, 1032)
	if w2 >= w1 || h2 >= h1 {
		t.Fatalf("uncustomized window should adapt down to 1080p, got %dx%d vs 2K %dx%d", w2, h2, w1, h1)
	}

	// 4. User manually resizes window -> persisted and restored on next launch
	if changed := applyWindowResizeState(&p, w1, h1, false, 1520, 960, false, false, false, true); !changed || !p.WindowCustomSize {
		t.Fatalf("expected user resize to persist: changed=%v prefs=%+v", changed, p)
	}
	rw, rh, rmax := resolveInitialWindowSize(p, 2560, 1392)
	if rw != 1520 || rh != 960 || rmax {
		t.Fatalf("expected restored custom size 1520x960, got %dx%d max=%v", rw, rh, rmax)
	}

	// 5. Saved custom size is clamped safely if later launched on a smaller display
	cw, ch, _ := resolveInitialWindowSize(p, 1366, 728)
	if cw != 1366 || ch != 728 {
		t.Fatalf("expected saved size clamped to 1366x728, got %dx%d", cw, ch)
	}

	// 6. Minimizing never overwrites saved custom size
	if changed := applyWindowResizeState(&p, 1520, 960, false, 0, 0, false, true, false, true); changed {
		t.Fatal("minimized state must not overwrite prefs")
	}
	if p.WindowWidth != 1520 || p.WindowHeight != 960 {
		t.Fatalf("minimized state corrupted saved size: %+v", p)
	}

	// 7. Maximizing marks WindowMaximized while preserving normal restore size
	if changed := applyWindowResizeState(&p, 1520, 960, false, 2560, 1392, true, false, false, true); !changed || !p.WindowMaximized {
		t.Fatalf("expected maximize to persist: changed=%v prefs=%+v", changed, p)
	}
	if p.WindowWidth != 1520 || p.WindowHeight != 960 {
		t.Fatalf("maximizing should preserve restore dimensions 1520x960, got %dx%d", p.WindowWidth, p.WindowHeight)
	}
	rw, rh, rmax = resolveInitialWindowSize(p, 2560, 1392)
	if rw != 1520 || rh != 960 || !rmax {
		t.Fatalf("expected maximized restore with 1520x960 normal bounds, got %dx%d max=%v", rw, rh, rmax)
	}
}
