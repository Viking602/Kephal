package ui

import (
	"math"
	"time"

	"github.com/egoist/mygo"
)

const (
	// Layout protection floors so shrinking the window or dragging any splitter
	// to its extreme minimum can never crowd, clip, or ellipsize the composer
	// toolbar ([Attach] [Speed] [Perm] — Spacer — [Context%] [Model Capsule] [Send])
	// or the floating session sub-header in both Chinese and English locales.
	minConversationPaneWidth  float32 = 652
	minWorkspacePaneWidth     float32 = 252
	minSubagentPaneWidth      float32 = 340
	subagentPreferredWidth    float32 = 412
	minConversationPaneHeight float32 = 280
	minTerminalPaneHeight     float32 = 150

	// Atelier body horizontal chrome: 10px left + 10px right padding + 10px sidebar gutter.
	atelierBodyChromeWidth float32 = 30
	atelierStageGapWidth   float32 = 10

	// Below atelierCompactShellThreshold, fall back to the single-column compact tab shell.
	// At windowMinW (740), Atelier shell renders its 48px icon rail + 30px chrome + 662px main island.
	atelierCompactShellThreshold float32 = 660

	windowMinW       = 740
	windowMinH       = 560
	fallbackDefaultW = 1600
	fallbackDefaultH = 1020
	windowResizeSlop = 12
)

// atelierSidebarBudget computes the maximum docked sidebar width that still reserves
// at least minConversationPaneWidth for the main conversation stage.
// When the window cannot fit both sidebarMinWidth and minConversationPaneWidth side by side,
// canDockExpanded is false and the shell folds cleanly into its 48px icon rail.
func atelierSidebarBudget(winW float32) (maxSideW float32, canDockExpanded bool) {
	availSide := winW - atelierBodyChromeWidth - minConversationPaneWidth
	if availSide < sidebarMinWidth {
		return atelierRailWidth, false
	}
	propMax := clampF32(winW*0.38, sidebarMinWidth, sidebarMaxWidth)
	return clampF32(min(propMax, availSide), sidebarMinWidth, sidebarMaxWidth), true
}

// atelierWorkspaceSplitBounds computes the safe [minMainPct, maxMainPct] drag bounds for
// the horizontal Conversation | Workspace split inside a stage of width stageW.
// Bounds are derived purely from the pixel floors (minConversationPaneWidth & minWorkspacePaneWidth)
// so wide/2K/ultrawide displays (especially with the left sidebar collapsed) can freely drag
// Conversation all the way down to minConversationPaneWidth and Workspace down to minWorkspacePaneWidth
// without snapping back to legacy percentage clamps.
// Returns canDock=false when stageW cannot fit both panes side by side (Workspace opens as an overlay drawer).
func atelierWorkspaceSplitBounds(stageW float32) (canDock bool, minMainPct, maxMainPct float32) {
	// Interactive 10px resize gutter matches the left sidebar gutter channel.
	usable := stageW - atelierStageGapWidth
	if usable < minConversationPaneWidth+minWorkspacePaneWidth {
		return false, 100, 100
	}
	minMainPct = clampF32(minConversationPaneWidth/usable*100, 10, 95)
	maxMainPct = clampF32((usable-minWorkspacePaneWidth)/usable*100, minMainPct, 95)
	return true, minMainPct, maxMainPct
}

// atelierSubagentDockWidth decides whether the Subagent inspector can dock on the right
// of the main stage without squeezing Conversation below minConversationPaneWidth
// (or Workspace below minWorkspacePaneWidth when wsDocked is true).
func atelierSubagentDockWidth(stageW float32, wsDocked bool) (dockRight bool, panelW float32) {
	needLeft := minConversationPaneWidth
	if wsDocked {
		needLeft = minConversationPaneWidth + minWorkspacePaneWidth + atelierStageGapWidth
	}
	availSub := stageW - needLeft - atelierStageGapWidth
	if availSub < minSubagentPaneWidth {
		return false, 0
	}
	return true, min(subagentPreferredWidth, availSub)
}

// atelierTerminalSplitBounds computes the safe [minTopPct, maxTopPct] drag bounds for
// the vertical Conversation / Terminal split so dragging upward never crushes the composer.
func atelierTerminalSplitBounds(islandH float32) (minTopPct, maxTopPct float32) {
	const splitDividerH float32 = 1
	if islandH <= minConversationPaneHeight+minTerminalPaneHeight+splitDividerH {
		return 60, 74
	}
	usable := islandH - splitDividerH
	minTopPct = clampF32(minConversationPaneHeight/usable*100, 40, 84)
	maxTopPct = clampF32((usable-minTerminalPaneHeight)/usable*100, minTopPct, 84)
	return minTopPct, maxTopPct
}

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
