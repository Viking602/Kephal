package ui

import (
	"time"

	"github.com/egoist/mygo/style"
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
func uiMotionTransition(p palette, reduceMotion bool) style.Attr {
	if reduceMotion || p.InstantTransition {
		return instantTransitionAttr
	}
	return workbenchUITransition
}

var workbenchUITransition = ui.Animate(&ui.Transition{
	Animation: ui.Animation{Duration: uiMotionDur, Ease: motion.SoftEase},
	Colors:    true,
	Opacity:   true,
	Position:  true,
	Size:      true,
	Pose:      true,
})

// liquidSegmentGeom is the fixed geometry of a two-segment liquid-glass track.
type liquidSegmentGeom struct {
	SegW, SegH, Gap, PadX float32
	// Stretch and Squeeze are the mid-flight capsule stretch (of SegW) and
	// cross-axis squeeze (of SegH) ratios.
	Stretch, Squeeze float32
}

// animateLiquidSegmentThumb glides the shared selection capsule of a fixed-width
// two-segment track before its labels paint. seedFrom preserves the thumb's
// last position when the track remounts during a transition.
func animateLiquidSegmentThumb(track ui.Element, palFn func() palette, targetFn func() float32, g liquidSegmentGeom, instantFn func() bool, seedFrom *float32) {
	pos := ui.Untrack(targetFn)
	if seedFrom != nil && !ui.Untrack(instantFn) {
		pos = *seedFrom
	}
	curve := ui.Animation{Duration: uiMotionDur, Ease: motion.SoftEase}
	anim := ui.NewAnimated(pos, curve)
	type thumbTarget struct {
		pos     float32
		instant bool
	}
	ready := ui.NewSignal(thumbTarget{pos: pos})
	var pending thumbTarget
	start := ui.OnFrame(func(ui.Frame) bool {
		ready.Set(pending)
		return false
	})
	start.Stop()
	ui.Watch(func() thumbTarget {
		return thumbTarget{targetFn(), instantFn()}
	}, func(target, _ thumbTarget) {
		if target.instant {
			start.Stop()
			ready.Set(target)
			return
		}
		if target.pos == anim.Target() {
			start.Stop()
			return
		}
		// Anchor the 200 ms curve to the first frame that presents the change.
		pending = target
		start.Start()
	})
	ui.Watch(ready.Get, func(target, _ thumbTarget) {
		if target.instant {
			anim.Jump(target.pos)
			return
		}
		anim.Animate(target.pos, curve)
	})
	ui.Effect(func() {
		pos := anim.Get()
		_ = palFn()
		if seedFrom != nil {
			*seedFrom = clamp01(pos)
		}
		track.Repaint()
	})
	track.Draw(func(pt *ui.Painter, r ui.Rect) {
		thumbPos := clamp01(anim.Peek())
		mid := 4 * thumbPos * (1 - thumbPos)
		stretchW := g.SegW * g.Stretch * mid
		h := g.SegH - g.SegH*g.Squeeze*mid
		x := r.X + g.PadX + thumbPos*(g.SegW+g.Gap) - stretchW*0.5
		y := r.Y + (r.H-h)*0.5
		paintLiquidActivePill(pt, ui.Rect{X: x, Y: y, W: g.SegW + stretchW, H: h}, h*0.5, ui.Untrack(palFn), 1)
	})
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
	rev         ui.Signal[uint64]
	scheduled   bool
	cancelTick  func()
}

type presenceFrame struct {
	progress float32
	visible  bool
}

func (a *presenceAnim) eval(c *ui.Context, wantOpen bool, dur time.Duration, reduceMotion, bypass bool) (prog float32, visible bool) {
	_ = a.rev.Get()
	target := float32(0)
	if wantOpen {
		target = 1
	}
	if reduceMotion || bypass || dur <= 0 || c == nil {
		a.initialized = true
		a.wantOpen = wantOpen
		a.from = target
		a.to = target
		a.current = target
		a.active = false
		a.stopTick()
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
			a.startedAt = time.Time{}
			a.active = true
			a.scheduleTick(c, 0)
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
		a.startedAt = time.Time{}
		a.active = absF32(a.to-a.from) > 0.001
		a.stopTick()
		if a.active {
			a.scheduleTick(c, 0)
		} else {
			a.current = target
		}
		return a.current, a.active || a.current > 0.001 || wantOpen
	}
	if !a.active {
		a.current = target
		return target, wantOpen || target > 0.001
	}
	if a.startedAt.IsZero() {
		a.scheduleTick(c, 0)
		return a.current, true
	}
	elapsed := now.Sub(a.startedAt)
	if elapsed >= dur {
		a.current = a.to
		a.active = false
		a.stopTick()
		return a.current, a.current > 0.001 || wantOpen
	}
	t := clamp01(float32(elapsed) / float32(dur))
	inv := 1 - t
	eased := 1 - inv*inv*inv
	a.current = a.from + (a.to-a.from)*eased
	a.scheduleTick(c, dur-elapsed)
	return a.current, true
}

func (a *presenceAnim) scheduleTick(c *ui.Context, remaining time.Duration) {
	if a.scheduled {
		return
	}
	a.scheduled = true
	a.cancelTick = c.After(min(16*time.Millisecond, remaining), func() {
		a.scheduled = false
		a.cancelTick = nil
		if a.active {
			if a.startedAt.IsZero() {
				// Start the duration on the first frame that shows this change.
				a.startedAt = c.Now()
			}
			a.rev.Set(a.rev.Peek() + 1)
		}
	})
}

func (a *presenceAnim) stopTick() {
	if a.cancelTick != nil {
		a.cancelTick()
		a.cancelTick = nil
	}
	a.scheduled = false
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
	rx := s.rxInit()
	if rx.composingNew.Get() {
		return "gui:new", 0, true
	}
	mode := rx.workbenchMode.Get()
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

// applyDirectionalRevealReactive applies a pure paint-only GPU 2D translation via ui.LivePose
// without allocating offscreen opacity/scale saveLayers on large containers, keeping
// GUI <-> CLI transitions at full frame rate.
func applyDirectionalRevealReactive(el ui.Element, prog func() float32, dir func() float32, horizontal func() bool, slidePx float32) {
	if prog == nil {
		return
	}
	el.Style(ui.LivePose(func() style.Transform {
		p := prog()
		if p >= 0.999 {
			return style.Transform{}
		}
		inv := 1 - p
		d := float32(1)
		if dir != nil {
			d = dir()
		}
		if d == 0 {
			d = 1
		}
		horiz := false
		if horizontal != nil {
			horiz = horizontal()
		}
		if horiz {
			return style.Transform{X: inv * slidePx * d}
		}
		return style.Transform{Y: inv * slidePx * d}
	}))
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

// cliComposeStaggerState tracks the one-shot staggered entrance when opening the CLI Launchpad.
type cliComposeStaggerState struct {
	key    string
	active bool
}

// newAnim watches keyFn and drives a deterministic 0->1 timeline via ui.NewAnimated,
// settling strictly to 1.0 (0 FPS) with zero manual AnimationFrame calls.
func (a *cliComposeStaggerState) newAnim(
	keyFn func() string,
	dur time.Duration,
	reduceMotion func() bool,
	bypass func() bool,
) *ui.Animated {
	initKey := ""
	if keyFn != nil {
		initKey = ui.Untrack(keyFn)
	}
	initRM := reduceMotion != nil && ui.Untrack(reduceMotion)
	initBP := bypass != nil && ui.Untrack(bypass)
	initVal := float32(1)
	if !initRM && !initBP && initKey != "" && a.key != initKey {
		initVal = 0
	}
	anim := ui.NewAnimated(initVal, ui.Animation{Duration: dur, Ease: ui.Linear})

	type stagKey struct {
		k  string
		rm bool
		bp bool
	}
	ui.Watch(func() stagKey {
		k := ""
		if keyFn != nil {
			k = keyFn()
		}
		rm := reduceMotion != nil && reduceMotion()
		bp := bypass != nil && bypass()
		return stagKey{k: k, rm: rm, bp: bp}
	}, func(cur, _ stagKey) {
		if cur.rm || cur.bp || cur.k == "" {
			a.key = cur.k
			a.active = false
			anim.Jump(1)
			return
		}
		if a.key != cur.k {
			a.key = cur.k
			a.active = true
			anim.Jump(0)
			anim.Animate(1, ui.Animation{Duration: dur, Ease: ui.Linear})
		}
	})

	ui.Effect(func() {
		v := anim.Get()
		if v >= 0.999 && anim.Settled() {
			a.active = false
		}
	})
	return anim
}

// headerCLIGUISwitch switches between the desktop and terminal in the top command bar.
func (s *desktop) headerCLIGUISwitch() {
	c := ui.Current()
	rx := s.rxInit()
	const (
		segH   float32 = 23
		segGap float32 = 2
		padX   float32 = 2.5
	)

	segWForLang := func(lang string) float32 {
		if lang == "en" {
			return 66
		}
		return 48
	}
	segW := func() float32 {
		return segWForLang(rx.language.Get())
	}
	inBaseMode := func() bool {
		m := rx.workbenchMode.Get()
		return m == workbenchSessions || m == workbenchCLI
	}

	initPos := float32(0)
	if rx.cliMode.Peek() {
		initPos = 1
	}
	initMode := rx.workbenchMode.Peek()
	initAlpha := float32(1)
	if initMode != workbenchSessions && initMode != workbenchCLI {
		initAlpha = 0.42
	}

	posAnim := ui.NewAnimated(initPos, ui.Animation{
		Spring: ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0.14, Precision: 0.004},
	})
	alphaAnim := ui.NewAnimated(initAlpha, ui.Animation{
		Duration:  160 * time.Millisecond,
		Ease:      motion.SoftEase,
		NonMotion: true,
	})

	track := ui.Row().Key("hdr-cli-gui-switch").Style(
		style.Height(28),
		style.Padding(2.5, padX),
		style.Gap(segGap),
		style.Radius(14),
		style.Align(style.Center),
		style.NoShrink(true),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			trackBg, trackBd := glassChoiceTrackColors(s.pal())
			return style.Of(
				style.Background(trackBg),
				style.BorderColor(trackBd),
			)
		}),
	)

	type switchWatchKey struct {
		cliMode bool
		wbMode  workbenchMode
		instant bool
	}
	initialized := false
	ui.Watch(func() switchWatchKey {
		p := s.pal()
		rm := s.reduceMotion()
		return switchWatchKey{
			cliMode: rx.cliMode.Get(),
			wbMode:  rx.workbenchMode.Get(),
			instant: rm || p.InstantTransition || s.themeWaveActive(),
		}
	}, func(cur, _ switchWatchKey) {
		targetPos := float32(0)
		if cur.cliMode {
			targetPos = 1
		}
		base := cur.wbMode == workbenchSessions || cur.wbMode == workbenchCLI
		targetAlpha := float32(1)
		if !base {
			targetAlpha = 0.42
		}
		if !initialized || cur.instant {
			initialized = true
			posAnim.Jump(targetPos)
			alphaAnim.Jump(targetAlpha)
			return
		}
		posAnim.Animate(targetPos, ui.Animation{
			Spring: ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0.14, Precision: 0.004},
		})
		alphaAnim.Animate(targetAlpha, ui.Animation{
			Duration:  160 * time.Millisecond,
			Ease:      motion.SoftEase,
			NonMotion: true,
		})
	})

	ui.Effect(func() {
		_ = posAnim.Get()
		_ = alphaAnim.Get()
		_ = s.pal()
		_ = rx.language.Get()
		track.Repaint()
	})

	track.Draw(func(pt *ui.Painter, r ui.Rect) {
		thumbAlpha := clampF32(alphaAnim.Peek(), 0, 1)
		if thumbAlpha <= 0.01 {
			return
		}
		thumbPos := clampF32(posAnim.Peek(), -0.08, 1.08)
		sw := segWForLang(rx.language.Peek())
		x := r.X + padX + thumbPos*(sw+segGap)
		y := r.Y + (r.H-segH)/2
		thumbRect := ui.Rect{X: x, Y: y, W: sw, H: segH}
		rad := segH / 2
		paintLiquidActivePill(pt, thumbRect, rad, s.palPeek(), thumbAlpha)
	})

	type cliDotState struct {
		live  bool
		color style.Color
	}
	liveDot := ui.NewMemo(func() cliDotState {
		_ = rx.workbenchRev.Get()
		p := s.pal()
		state := cliDotState{color: p.Success}
		for _, tb := range s.workbench.ternStatus.Tabs {
			if tb.Live {
				state.live = true
				if st, _ := s.cliTabProgramStatus(tb); st != nil {
					state.color = resolveProgramStatusVisual(p, *st).dot
				}
			}
		}
		return state
	})
	dotAnim := &s.workbench.cliLiveDotAnim
	ui.OnCleanup(dotAnim.stopTick)
	dot := ui.NewMemo(func() presenceFrame {
		progress, visible := dotAnim.eval(c, !rx.cliMode.Get() && liveDot.Get().live, uiMotionDur,
			s.reduceMotionIn(c), s.pal().InstantTransition || s.themeWaveActive())
		return presenceFrame{progress, visible}
	})

	track.Children(func() {
		for _, opt := range []struct {
			cli bool
			key string
			en  string
		}{
			{false, "hdr-sw-gui", "Desktop"},
			{true, "hdr-sw-cli", "Terminal"},
		} {
			o := opt
			lbl := s.trSig(o.en)
			active := func() bool {
				return rx.cliMode.Get() == o.cli && inBaseMode()
			}
			btn := ui.ButtonBase().Key(o.key).Label(lbl).
				Style(
					style.Width(segW),
					style.Height(segH),
					style.Radius(segH/2),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						if s.reduceMotion() {
							return style.Attr{}
						}
						return p.TransitionAttr
					}),
				)
			hovered := ui.NewSignal(false)
			btn.OnHover(func(in bool) { hovered.Set(in) })
			caption := func() {
				ui.Text(lbl).Style(
					style.FontSize(11.5),
					style.SingleLine(true),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						fg := p.TextMuted
						fw := style.Weight(520)
						if active() {
							fg = p.Text
							fw = 640
						} else if hovered.Get() {
							fg = p.Text
						}
						return style.Of(
							style.FontWeight(fw),
							style.TextColor(fg),
						)
					}),
				)
			}
			btn.Children(func() {
				if !o.cli {
					caption()
					return
				}
				ui.Row().Style(style.Gap(4), style.Align(style.Center)).Children(func() {
					ui.Show(func() bool { return dot.Get().visible }, func() {
						ui.Box().Key("hdr-sw-cli-live-dot").Style(
							style.Width(5.5), style.Height(5.5), style.Radius(3), style.NoShrink(true),
							style.Background(func() style.Color { return liveDot.Get().color }),
							ui.LiveOpacity(func() float32 { return dot.Get().progress }),
							ui.LivePose(func() style.Transform {
								scale := 0.6 + 0.4*dot.Get().progress
								return style.Transform{ScaleX: scale, ScaleY: scale}
							}),
						)
					})
					caption()
				})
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
// sidebar: a single floating frosted selection pill smoothly tracks the active CLI Agent tab
// via MyGo 1.0 signals/animated values and settles strictly to 0 FPS.
func (s *desktop) attachCLISidebarSelectionGlide(
	listCol ui.Element,
	tabsFn func() []app.TernTab,
	tabElFn func(blockID string) (ui.Element, bool),
	reduceMotion func() bool,
	glideActive *ui.Signal[bool],
) {
	rx := s.rxInit()
	wrx := s.wbRx()
	st := &cliSidebarGlideState{}

	glideSpring := ui.Animation{
		Spring: ui.SpringOptions{Duration: 260 * time.Millisecond, Bounce: 0.08, Precision: 0.25},
	}
	fadeAnim := ui.Animation{
		Duration:  150 * time.Millisecond,
		Ease:      motion.SoftEase,
		NonMotion: true,
	}

	animY := ui.NewAnimated(0, glideSpring)
	animH := ui.NewAnimated(0, glideSpring)
	animAlpha := ui.NewAnimated(0, fadeAnim)
	listSize := listCol.Size()

	type glideWatchKey struct {
		selectedID string
		wbRev      uint64
		size       ui.Size
		instant    bool
	}
	ui.Watch(func() glideWatchKey {
		p := s.pal()
		rm := s.reduceMotion()
		if reduceMotion != nil && reduceMotion() {
			rm = true
		}
		key := glideWatchKey{
			wbRev:   rx.workbenchRev.Get(),
			size:    listSize.Get(),
			instant: rm || p.InstantTransition || s.themeWaveActive(),
		}
		if id := wrx.activeBlockID.Get(); id != "" && rx.workbenchMode.Get() == workbenchCLI && !wrx.composingCLI.Get() && tabsFn != nil {
			for _, tb := range tabsFn() {
				if tb.BlockID == id {
					key.selectedID = id
					break
				}
			}
		}
		return key
	}, func(cur, _ glideWatchKey) {
		selectedID := cur.selectedID
		hasActiveTab := selectedID != ""

		var activeRect ui.Rect
		hasRowRect := false
		if hasActiveTab {
			if tabElFn != nil {
				if el, ok := tabElFn(selectedID); ok && el.Valid() {
					b := el.LayoutBounds()
					if b.H > 10 {
						activeRect = b
						hasRowRect = true
					}
				}
			}
			if !hasRowRect && s.workbench.cliTabRects != nil {
				if b, ok := s.workbench.cliTabRects[selectedID]; ok && b.H > 10 {
					activeRect = b
					hasRowRect = true
				}
			}
		}

		listRect := listCol.LayoutBounds()
		if listRect.W <= 40 || listRect.H <= 10 {
			listRect = s.workbench.cliListRect
		}
		hasListRect := listRect.W > 40 && listRect.H > 10
		hasTarget := hasActiveTab && hasRowRect && hasListRect && activeRect.H > 10

		if hasTarget {
			relY := activeRect.Y - listRect.Y
			relH := activeRect.H
			if cur.instant || !st.tracked {
				animY.Jump(relY)
				animH.Jump(relH)
				if cur.instant || !st.initialized {
					animAlpha.Jump(1)
				} else {
					animAlpha.Animate(1, fadeAnim)
				}
				st.tracked = true
				st.initialized = true
			} else {
				animY.Animate(relY, glideSpring)
				animH.Animate(relH, glideSpring)
				animAlpha.Animate(1, fadeAnim)
			}
			st.lastY = relY
			st.lastH = relH
		} else {
			if !hasActiveTab {
				st.initialized = true
			}
			if cur.instant || !st.tracked {
				animAlpha.Jump(0)
			} else {
				animAlpha.Animate(0, fadeAnim)
			}
			animY.Jump(st.lastY)
			animH.Jump(st.lastH)
			if animAlpha.Peek() <= 0.01 {
				st.tracked = false
			}
		}

		s.workbench.cliGlideActive = hasTarget
		if glideActive != nil && glideActive.Peek() != hasTarget {
			glideActive.Set(hasTarget)
		}
		listCol.Repaint()
	})

	ui.Effect(func() {
		_ = animY.Get()
		_ = animH.Get()
		a := animAlpha.Get()
		_ = s.pal()
		if a <= 0.01 && animAlpha.Settled() && !s.workbench.cliGlideActive {
			st.tracked = false
		}
		listCol.Repaint()
	})

	listCol.Draw(func(pt *ui.Painter, r ui.Rect) {
		s.workbench.cliListRect = r
		op := clampF32(animAlpha.Peek(), 0, 1)
		y := animY.Peek()
		h := animH.Peek()
		if op <= 0.01 || h <= 10 {
			return
		}
		if y < 0 || y+h > r.H+2 {
			return
		}
		pillW := max(float32(0), r.W-16)
		if pillW <= 20 {
			return
		}
		pillR := ui.Rect{X: r.X + 8, Y: r.Y + y, W: pillW, H: h}
		paintLiquidActivePill(pt, pillR, radiusControl, s.palPeek(), op)
	})
}
