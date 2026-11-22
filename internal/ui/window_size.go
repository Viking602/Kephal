package ui

import (
	"math"
	"time"

	"github.com/egoist/mygo"
)

const (
	windowMinW       = 700
	windowMinH       = 540
	fallbackDefaultW = 1600
	fallbackDefaultH = 1020
	windowResizeSlop = 12
)

// adaptiveDefaultWindowSize computes a generous, aspect-ratio-aware default window
// size (in logical DIPs) from the primary display's usable work area.
// On a 2560x1392 work area it targets ~1856x1190 (~72.5% x 85.5%, ~1.56:1 ratio),
// adapting cleanly across 1080p, HiDPI laptops, 16:10, 21:9 ultrawide, 4K, and portrait screens.
func adaptiveDefaultWindowSize(workW, workH int) (int, int) {
	if workW <= 0 || workH <= 0 {
		return fallbackDefaultW, fallbackDefaultH
	}

	maxW := workW - 32
	if maxW < windowMinW {
		maxW = min(workW, windowMinW)
	}
	maxH := workH - 24
	if maxH < windowMinH {
		maxH = min(workH, windowMinH)
	}

	ratio := float64(workW) / float64(workH)

	// Portrait or near-square displays: fill most of the width with a balanced desktop height.
	if ratio < 1.35 {
		w := int(math.Round(float64(workW) * 0.88))
		h := int(math.Round(float64(workH) * 0.72))
		if maxByW := int(math.Round(float64(w) * 1.35)); h > maxByW {
			h = maxByW
		}
		return clampWindowDim(w, windowMinW, maxW, workW), clampWindowDim(h, windowMinH, maxH, workH)
	}

	h := int(math.Round(float64(workH) * 0.855))
	if h > 1400 {
		h = 1400
	}
	h = clampWindowDim(h, windowMinH, maxH, workH)

	w := int(math.Round(float64(h) * 1.56))
	if ratio > 2.1 {
		// Ultrawide: keep a comfortable focused workbench width instead of stretching edge-to-edge.
		w = int(math.Round(float64(h) * 1.58))
		if w > 2100 {
			w = 2100
		}
	} else if workW <= 1920 {
		// 1080p / HiDPI laptop screens: give extra horizontal room (~78% of work area)
		// so sidebar, chat, and 3-column settings remain spacious.
		minRoomy := int(math.Round(float64(workW) * 0.78))
		maxByAspect := int(math.Round(float64(h) * 1.72))
		if target := min(minRoomy, maxByAspect); w < target {
			w = target
		}
	}
	if capW := int(math.Round(float64(workW) * 0.90)); w > capW {
		w = capW
	}

	return clampWindowDim(w, windowMinW, maxW, workW), h
}

func clampWindowDim(val, floor, ceiling, workMax int) int {
	if ceiling < floor {
		floor = ceiling
	}
	if val < floor {
		val = floor
	}
	if val > ceiling {
		val = ceiling
	}
	if workMax > 0 && val > workMax {
		val = workMax
	}
	return val
}

// resolveInitialWindowSize returns the launch window size and maximized state.
// If the user has never explicitly resized or maximized the window, it always
// computes the adaptive default from the current display work area; once the user
// customizes the size, subsequent launches restore that saved size (clamped to screen).
func resolveInitialWindowSize(p prefs, workW, workH int) (w, h int, maximized bool) {
	defW, defH := adaptiveDefaultWindowSize(workW, workH)
	if !p.WindowCustomSize {
		return defW, defH, false
	}
	w, h = p.WindowWidth, p.WindowHeight
	if w < windowMinW || h < windowMinH {
		w, h = defW, defH
	}
	if workW > 0 && workH > 0 {
		w = clampWindowDim(w, min(windowMinW, workW), workW, workW)
		h = clampWindowDim(h, min(windowMinH, workH), workH, workH)
	}
	return w, h, p.WindowMaximized
}

func absInt(v int) int {
	if v < 0 {
		return -v
	}
	return v
}

// applyWindowResizeState updates prefs only when the user actually changed the window
// size or maximize state (ignoring startup jitter, minimized, and full-screen states).
func applyWindowResizeState(
	p *prefs,
	baseW, baseH int,
	baseMax bool,
	curW, curH int,
	curMax, minimized, fullScreen bool,
	allowInitialResize bool,
) bool {
	if p == nil || minimized || fullScreen {
		return false
	}
	validSize := curW >= windowMinW && curH >= windowMinH
	sizeChanged := !curMax && validSize && (absInt(curW-baseW) > windowResizeSlop || absInt(curH-baseH) > windowResizeSlop)
	maxChanged := curMax != baseMax

	wasCustom := p.WindowCustomSize
	if !wasCustom {
		if !maxChanged && (!allowInitialResize || !sizeChanged) {
			return false
		}
		p.WindowCustomSize = true
	}

	changed := !wasCustom
	if p.WindowMaximized != curMax {
		p.WindowMaximized = curMax
		changed = true
	}
	if !curMax && validSize {
		if p.WindowWidth != curW || p.WindowHeight != curH {
			p.WindowWidth = curW
			p.WindowHeight = curH
			changed = true
		}
	}
	return changed
}

func (s *desktop) attachWindowSizeTracking(initW, initH int, initMax bool) {
	if s.win == nil {
		return
	}
	baseW, baseH, baseMax := initW, initH, initMax
	startedAt := time.Now()
	const startupGrace = 450 * time.Millisecond

	var debounce *time.Timer

	capture := func(fromStateChange bool) {
		if s.win == nil {
			return
		}
		curW, curH := s.win.Size()
		curMax := s.win.IsMaximized()
		minimized := s.win.IsMinimized()
		fullScreen := s.win.IsFullScreen()
		allowResize := fromStateChange || time.Since(startedAt) >= startupGrace
		if applyWindowResizeState(&s.prefs, baseW, baseH, baseMax, curW, curH, curMax, minimized, fullScreen, allowResize) {
			s.persistLayout()
		}
	}

	// Calibrate baseline after initial OS frame/DPI settling so Windows DWM border
	// adjustments never falsely mark the window as user-resized.
	time.AfterFunc(380*time.Millisecond, func() {
		s.post(func() {
			if s.win == nil || s.prefs.WindowCustomSize || s.win.IsMinimized() || s.win.IsMaximized() {
				return
			}
			if w, h := s.win.Size(); w >= windowMinW && h >= windowMinH {
				baseW, baseH = w, h
			}
		})
	})

	scheduleCapture := func(fromStateChange bool) {
		if debounce != nil {
			debounce.Stop()
		}
		debounce = time.AfterFunc(260*time.Millisecond, func() {
			s.post(func() { capture(fromStateChange) })
		})
	}

	s.win.OnResize(func() { scheduleCapture(false) })
	s.win.OnMaximize(func() { scheduleCapture(true) })
	s.win.OnUnmaximize(func() { scheduleCapture(true) })
	s.win.OnClose(func(_ *mygo.CloseEvent) {
		if debounce != nil {
			debounce.Stop()
			debounce = nil
		}
		capture(false)
	})
}
