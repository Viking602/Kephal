package ui

import (
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"kephal/internal/app"
)

const (
	uiMotionDur         = 200 * time.Millisecond
	wbStageRevealDur    = 190 * time.Millisecond
	wbSidebarRevealDur  = 180 * time.Millisecond
	cliSubViewRevealDur = 200 * time.Millisecond
	cliAgentPopDur      = 200 * time.Millisecond
	cliComposeStagDur   = 240 * time.Millisecond
)

// uiMotionTransition is the shared 200 ms element transition (motion.SoftEase)
// for changed UI; it snaps under reduce motion and during theme snaps.
func uiMotionTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if reduceMotion || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration: uiMotionDur,
		Ease:     motion.SoftEase,
	}
}

// liquidSegmentGeom is the fixed geometry of a two-segment liquid-glass track.
type liquidSegmentGeom struct {
	SegW, SegH, Gap, PadX float32
	// Stretch and Squeeze are the mid-flight capsule stretch (of SegW) and
	// cross-axis squeeze (of SegH) ratios.
	Stretch, Squeeze float32
}

// animateLiquidSegmentThumb glides the shared selection capsule of a fixed-width
// two-segment track to targetPos (0 = first segment, 1 = second) over uiMotionDur
// and paints it in track.Draw; it returns the current position. instant snaps
// (reduce motion, theme snap). seedFrom, when non-nil, restores that position on
// the first frame after the track remounts so the glide continues across views.
func animateLiquidSegmentThumb(track ui.Element, p palette, key string, targetPos float32, g liquidSegmentGeom, instant bool, seedFrom *float32) float32 {
	var thumbPos float32
	if seedFrom != nil {
		seeded := ui.Local(track, key+"-seeded", func() bool { return false })
		if instant {
			*seeded = true
		} else if !*seeded {
			*seeded = true
			track.Jump(key, *seedFrom)
		}
	}
	if instant {
		thumbPos = track.Jump(key, targetPos)
	} else {
		thumbPos = clampF32(track.AnimateTo(key, targetPos, ui.Animation{
			Duration: uiMotionDur,
			Ease:     motion.SoftEase,
		}), 0, 1)
	}
	track.Draw(func(pt *ui.Painter, r ui.Rect) {
		mid := 4 * thumbPos * (1 - thumbPos)
		stretchW := g.SegW * g.Stretch * mid
		h := g.SegH - g.SegH*g.Squeeze*mid
		x := r.X + g.PadX + thumbPos*(g.SegW+g.Gap) - stretchW*0.5
		y := r.Y + (r.H-h)*0.5
		paintLiquidActivePill(pt, ui.Rect{X: x, Y: y, W: g.SegW + stretchW, H: h}, h*0.5, p, 1)
	})
	return thumbPos
}

// presenceAnim drives deterministic 0<->1 cubic ease-out mount/unmount transitions
// without 0-frame pops, settling strictly to 0 FPS once complete or under ReduceMotion.
type presenceAnim struct {
	initialized bool
	wantOpen    bool
	from        float32
	to          float32
	current     float32
	startedAt   time.Time
	active      bool
}

func (a *presenceAnim) eval(c *ui.Context, wantOpen bool, dur time.Duration, reduceMotion, bypass bool) (prog float32, visible bool) {
	target := float32(0)
	if wantOpen {
		target = 1
	}
	if reduceMotion || bypass || dur <= 0 {
		a.initialized = true
		a.wantOpen = wantOpen
		a.from = target
		a.to = target
		a.current = target
		a.active = false
		return target, wantOpen
	}
	now := c.Now()
	if !a.initialized {
		a.initialized = true
		a.wantOpen = wantOpen
		if wantOpen {
			// Never start at 1.0 on frame 0: ease smoothly 0 -> 1 over dur.
			a.from = 0
			a.to = 1
			a.current = 0
			a.startedAt = now
			a.active = true
			c.AnimationFrame()
			return 0, true
		}
		a.from = 0
		a.to = 0
		a.current = 0
		a.active = false
		return 0, false
	}
	if a.wantOpen != wantOpen {
		a.wantOpen = wantOpen
		a.from = a.current
		a.to = target
		a.startedAt = now
		a.active = absF32(a.to-a.from) > 0.001
		if a.active {
			c.AnimationFrame()
		}
		return a.current, a.active || a.current > 0.001 || wantOpen
	}
	if !a.active {
		a.current = target
		return target, wantOpen || target > 0.001
	}
	elapsed := now.Sub(a.startedAt)
	if elapsed >= dur {
		a.current = a.to
		a.active = false
		return a.current, a.current > 0.001 || wantOpen
	}
	t := clamp01(float32(elapsed) / float32(dur))
	inv := 1 - t
	eased := 1 - inv*inv*inv
	a.current = a.from + (a.to-a.from)*eased
	c.AnimationFrame()
	return a.current, true
}

type dagCameraAnim struct {
	active    bool
	pending   bool
	startedAt time.Time
	fromPanX  float32
	fromPanY  float32
	fromScale float32
	toPanX    float32
	toPanY    float32
	toScale   float32
}

type dagNodePos struct {
	x float32
	y float32
}

type dagLayoutAnim struct {
	active    bool
	pending   bool
	startedAt time.Time
	from      map[string]dagNodePos
	to        map[string]dagNodePos
}

// workbenchModeOrder assigns a deterministic left-to-right / top-to-bottom visual order
// so directional stage transitions glide naturally between GUI, CLI, Board, and DAG views.
func workbenchModeOrder(mode string) int {
	switch mode {
	case workbenchSessions:
		return 0
	case workbenchCLI:
		return 1
	case workbenchBoard:
		return 2
	case workbenchDAG:
		return 3
	default:
		return 0
	}
}

func (s *desktop) workbenchStageKey(tID string) (key string, order int, horizontal bool) {
	if s.composingNew {
		return "gui:new", 0, true
	}
	mode := s.workbench.mode
	order = workbenchModeOrder(mode)
	// GUI (0) <-> CLI (1) glides horizontally like switching primary workbench workspaces;
	// Task Board (2) / DAG Studio (3) glide vertically as overlay workspace stages.
	horizontal = (mode == workbenchSessions || mode == workbenchCLI) &&
		(s.workbench.lastStageOrder == 0 || s.workbench.lastStageOrder == 1)
	if mode == workbenchSessions {
		return "gui:sessions", order, horizontal
	}
	return "wb:" + mode, order, horizontal
}

// applyDirectionalReveal applies a pure GPU 2D translation without allocating offscreen
// opacity/scale saveLayers on large containers, keeping GUI <-> CLI transitions at full frame rate.
func applyDirectionalReveal(el ui.Element, prog, dir float32, horizontal bool, slidePx, _ float32) {
	if prog >= 0.999 {
		return
	}
	inv := 1 - prog
	if dir == 0 {
		dir = 1
	}
	if horizontal {
		el.Translate(inv*slidePx*dir, 0)
	} else {
		el.Translate(0, inv*slidePx*dir)
	}
}

// staggerBandProgress slices a deterministic 0->1 timeline into an eased sub-window
// for staggered entrance choreography while strictly settling to 1.0 (0 FPS).
func staggerBandProgress(rawFrac, startFrac, endFrac float32) float32 {
	if rawFrac >= endFrac {
		return 1
	}
	if rawFrac <= startFrac || endFrac <= startFrac {
		return 0
	}
	t := clamp01((rawFrac - startFrac) / (endFrac - startFrac))
	inv := 1 - t
	return 1 - inv*inv*inv
}

// cliComposeStaggerState drives a one-shot 320ms staggered entrance when opening the CLI Launchpad.
type cliComposeStaggerState struct {
	key       string
	startedAt time.Time
	active    bool
}

func (a *cliComposeStaggerState) evalRaw(c *ui.Context, key string, dur time.Duration, reduceMotion, bypass bool) float32 {
	if reduceMotion || bypass {
		a.key = key
		a.active = false
		return 1
	}
	now := c.Now()
	if a.key != key {
		a.key = key
		a.startedAt = now
		a.active = true
		c.AnimationFrame()
		return 0
	}
	if !a.active {
		return 1
	}
	elapsed := now.Sub(a.startedAt)
	if elapsed >= dur {
		a.active = false
		return 1
	}
	c.AnimationFrame()
	return clamp01(float32(elapsed) / float32(dur))
}

// headerCLIGUISwitch switches between the desktop and terminal in the top command bar.
func (s *desktop) headerCLIGUISwitch(c *ui.Context, p palette) {
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	const (
		segH   float32 = 23
		segGap float32 = 2
		padX   float32 = 2.5
	)
	segW := float32(48)
	if !s.isZH() {
		segW = 66
	}
	inBaseMode := s.workbench.mode == workbenchSessions || s.workbench.mode == workbenchCLI
	targetPos := float32(0)
	if s.workbench.cliMode {
		targetPos = 1
	}
	targetAlpha := float32(1)
	if !inBaseMode {
		targetAlpha = 0.42
	}

	trackBg, trackBd := glassChoiceTrackColors(p)
	track := ui.Row(c.Key("hdr-cli-gui-switch")).Height(28).Padding(2.5, padX).Gap(segGap).Radius(14).
		AlignItems(ui.Center).Shrink(0).Background(trackBg).Border(1, trackBd)

	var thumbPos, thumbAlpha float32
	if reduceMotion || p.Transition.Duration < 0 || s.themeWave.active {
		thumbPos = track.Jump("cli-gui-pos", targetPos)
		thumbAlpha = track.Jump("cli-gui-alpha", targetAlpha)
	} else {
		thumbPos = clampF32(track.AnimateTo("cli-gui-pos", targetPos, ui.Animation{
			Spring: ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0.14, Precision: 0.004},
		}), -0.08, 1.08)
		thumbAlpha = clampF32(track.AnimateTo("cli-gui-alpha", targetAlpha, ui.Animation{
			Duration:  160 * time.Millisecond,
			Ease:      motion.SoftEase,
			NonMotion: true,
		}), 0, 1)
	}

	track.Draw(func(pt *ui.Painter, r ui.Rect) {
		if thumbAlpha <= 0.01 {
			return
		}
		x := r.X + padX + thumbPos*(segW+segGap)
		y := r.Y + (r.H-segH)/2
		thumbRect := ui.Rect{X: x, Y: y, W: segW, H: segH}
		rad := segH / 2
		paintLiquidActivePill(pt, thumbRect, rad, p, thumbAlpha)
	})

	liveCLICount := 0
	liveCLIDotCol := p.Success
	for _, tb := range s.workbench.ternStatus.Tabs {
		if !tb.Live {
			continue
		}
		liveCLICount++
		if st, _ := s.cliTabProgramStatus(tb); st != nil {
			liveCLIDotCol = resolveProgramStatusVisual(p, *st).dot
		}
	}
	dotProg, dotVis := s.workbench.cliLiveDotAnim.eval(
		c,
		!s.workbench.cliMode && liveCLICount > 0,
		uiMotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)

	track.Children(func() {
		for _, opt := range []struct {
			cli   bool
			key   string
			label string
		}{
			{false, "hdr-sw-gui", s.tr("Desktop")},
			{true, "hdr-sw-cli", s.tr("Terminal")},
		} {
			o := opt
			active := s.workbench.cliMode == o.cli && inBaseMode
			btn := ui.ButtonBase(c.Key(o.key)).Label(o.label).
				Width(segW).Height(segH).Radius(segH / 2).Center().
				Cursor(ui.CursorPointer)
			if !reduceMotion {
				btn.Transition(p.Transition)
			}
			fg := p.TextMuted
			fw := 520
			switch {
			case active:
				fg = p.Text
				fw = 640
			case btn.Hovered():
				fg = p.Text
			}
			btn.Children(func() {
				if o.cli && dotVis {
					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						dot := ui.Box(c.Key("hdr-sw-cli-live-dot")).Size(5.5, 5.5).Radius(3).Background(liveCLIDotCol).Shrink(0)
						if dotProg < 0.999 {
							dot.Scale(0.6+0.4*dotProg, 0.6+0.4*dotProg).Opacity(dotProg)
						}
						ui.Text(c, o.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
					})
				} else {
					ui.Text(c, o.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
				}
			}).OnClick(func() {
				s.setCLIMode(o.cli)
			})
		}
	})
}

type cliSidebarGlideState struct {
	initialized bool
	tracked     bool
	lastY       float32
	lastH       float32
}

// attachCLISidebarSelectionGlide provides 1:1 spring selection glide parity with GUI mode's
// sidebar: a single floating frosted selection pill and vertical gradient accent ribbon
// smoothly track the active CLI Agent tab and settle strictly to 0 FPS.
func (s *desktop) attachCLISidebarSelectionGlide(listCol ui.Element, p palette, chrome atelierChrome, tabs []app.TernTab, reduceMotion bool) bool {
	if s.workbench.cliTabRects == nil {
		s.workbench.cliTabRects = make(map[string]ui.Rect, len(tabs)+2)
	}
	st := ui.Local(listCol, "cli-sel-glide", func() cliSidebarGlideState { return cliSidebarGlideState{} })

	selectedID := ""
	hasActiveTab := false
	if s.workbench.mode == workbenchCLI && !s.workbench.composingCLI && s.workbench.activeBlockID != "" {
		selectedID = s.workbench.activeBlockID
		for _, tb := range tabs {
			if tb.BlockID == selectedID {
				hasActiveTab = true
				break
			}
		}
	}

	activeRect, hasRowRect := s.workbench.cliTabRects[selectedID]
	listRect := listCol.LayoutBounds()
	if listRect.W <= 40 || listRect.H <= 10 {
		listRect = s.workbench.cliListRect
	}
	hasListRect := listRect.W > 40 && listRect.H > 10
	hasTarget := hasActiveTab && hasRowRect && hasListRect && activeRect.H > 10
	instant := reduceMotion || p.Transition.Duration < 0 || s.themeWave.active

	glideSpring := ui.Animation{
		Spring: ui.SpringOptions{Duration: 260 * time.Millisecond, Bounce: 0.08, Precision: 0.25},
	}
	fadeAnim := ui.Animation{
		Duration:  150 * time.Millisecond,
		Ease:      motion.SoftEase,
		NonMotion: true,
	}

	var animY, animH, animAlpha float32
	if hasTarget {
		relY := activeRect.Y - listRect.Y
		relH := activeRect.H
		if instant || !st.tracked {
			animY = listCol.Jump("cli-sel-y", relY)
			animH = listCol.Jump("cli-sel-h", relH)
			if instant || !st.initialized {
				animAlpha = listCol.Jump("cli-sel-a", 1)
			} else {
				animAlpha = listCol.AnimateTo("cli-sel-a", 1, fadeAnim)
			}
			st.tracked = true
			st.initialized = true
		} else {
			animY = listCol.AnimateTo("cli-sel-y", relY, glideSpring)
			animH = listCol.AnimateTo("cli-sel-h", relH, glideSpring)
			animAlpha = listCol.AnimateTo("cli-sel-a", 1, fadeAnim)
		}
		st.lastY = animY
		st.lastH = animH
	} else {
		if !hasActiveTab {
			st.initialized = true
		}
		if instant || !st.tracked {
			animAlpha = listCol.Jump("cli-sel-a", 0)
		} else {
			animAlpha = listCol.AnimateTo("cli-sel-a", 0, fadeAnim)
		}
		animY = listCol.Jump("cli-sel-y", st.lastY)
		animH = listCol.Jump("cli-sel-h", st.lastH)
		if animAlpha <= 0.01 {
			st.tracked = false
		}
	}

	selBdAlpha := float32(0.32)
	if p.Dark {
		selBdAlpha = 0.40
	}
	selBd := p.AccentFill.Alpha(selBdAlpha)

	listCol.Draw(func(pt *ui.Painter, r ui.Rect) {
		s.workbench.cliListRect = r
		op := clampF32(animAlpha, 0, 1)
		if op <= 0.01 || animH <= 10 {
			return
		}
		if animY < 0 || animY+animH > r.H+2 {
			return
		}
		pillW := max(float32(0), r.W-16)
		if pillW <= 20 {
			return
		}
		pillR := ui.Rect{X: r.X + 8, Y: r.Y + animY, W: pillW, H: animH}
		paintLiquidActivePill(pt, pillR, radiusControl, p, op)
	})

	_ = chrome
	_ = selBd

	return hasTarget
}
