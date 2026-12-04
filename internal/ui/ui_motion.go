package ui

import (
	"math"
	"sync"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"kephal/internal/ui/kubai"
)

const (
	disclosureOpenDur  = 240 * time.Millisecond
	disclosureCloseDur = 190 * time.Millisecond
	quotaRevealDur     = 280 * time.Millisecond

	// Shared elastic tab / segmented-control pill timings (desktop = 2/3 of mobile 400-450ms;
	// keyboard triggers are shorter; ReduceMotion replaces displacement/scale with a 150ms fade).
	elasticPillLeadDur       = 180 * time.Millisecond
	elasticPillTrailDelay    = 16 * time.Millisecond
	elasticPillTrailDur      = 274 * time.Millisecond // Delay + Dur = 290ms total
	elasticPillMidDur        = 230 * time.Millisecond
	elasticPillKeyLeadDur    = 125 * time.Millisecond
	elasticPillKeyTrailDelay = 12 * time.Millisecond
	elasticPillKeyTrailDur   = 188 * time.Millisecond // Delay + Dur = 200ms total
	elasticPillKeyMidDur     = 160 * time.Millisecond
	reduceMotionFadeDur      = 150 * time.Millisecond

	// Desktop popover / menu panel continuity timings (spec §2f, §3: desktop = 2/3 of
	// mobile 350-500ms; internal items stagger 25ms after panel expands >50%; highlight glides
	// with ease-in-out).
	menuPanelOpenDur      = 240 * time.Millisecond
	menuPanelCloseDur     = 175 * time.Millisecond
	menuStaggerBaseDelay  = 65 * time.Millisecond
	menuStaggerStep       = 25 * time.Millisecond
	menuStaggerItemDur    = 110 * time.Millisecond
	menuStaggerMaxItems   = 8
	menuHighlightGlideDur = 140 * time.Millisecond
	menuHighlightKeyDur   = 110 * time.Millisecond
	menuHighlightFadeDur  = 120 * time.Millisecond
	menuRowReflowDur      = 180 * time.Millisecond

	// Desktop page-navigation continuity timings (spec §2a, §3: desktop = 2/3 of
	// mobile 420-450ms; keyboard triggers are shorter; ReduceMotion = 150ms fade).
	paneNavDur    = 280 * time.Millisecond
	paneNavKeyDur = 200 * time.Millisecond

	// Desktop search & filter continuity timings (spec §2d, §3: command palette /
	// top-bar reveal uses SoftEase, shorter on keyboard; matched items slide into
	// result slots with EaseInOut while non-matching items fade out in first ~35%).
	searchModalOpenDur    = 220 * time.Millisecond
	searchModalKeyOpenDur = 170 * time.Millisecond
	searchModalCloseDur   = 150 * time.Millisecond
	searchRowSlideDur     = 180 * time.Millisecond
	searchRowExitDur      = 65 * time.Millisecond
	searchControlSwapDur  = 140 * time.Millisecond

	// Desktop data-summary & chart continuity timings (spec §2e, §2c, §3).
	hudNumberAnimDur = 220 * time.Millisecond
	hudChartAnimDur  = 260 * time.Millisecond
	hudDotAnimDur    = 220 * time.Millisecond

	// Desktop card-expand continuity timings (spec §2b, §3: desktop = 2/3 of
	// mobile 450ms; keyboard triggers are shorter; ReduceMotion = 150ms fade).
	cardExpandDur    = 260 * time.Millisecond
	cardExpandKeyDur = 190 * time.Millisecond

	// Desktop layout-reflow continuity timings (spec §2h, §3: same-screen internal shifts
	// use ease-in-out; cross-row moves exit the old row edge and enter the new row edge
	// without crossing the grid diagonally; ReduceMotion = 150ms pure opacity fade).
	kanbanCardMoveDur    = 240 * time.Millisecond
	kanbanCardExitDur    = 110 * time.Millisecond
	gridReflowSameRowDur = 220 * time.Millisecond
	gridReflowCrossDur   = 260 * time.Millisecond
	gridReflowEnterDur   = 180 * time.Millisecond

	// Desktop composited drawer continuity timings (spec §2c, §3: desktop = 2/3 of
	// mobile 350-500ms; keyboard triggers shorter; ReduceMotion = 150ms pure opacity fade).
	drawerOpenDur    = 220 * time.Millisecond
	drawerKeyOpenDur = 175 * time.Millisecond
	drawerCloseDur   = 175 * time.Millisecond
)

var disclosureOpenEase = ui.CubicBezier(0.22, 1.0, 0.36, 1.0)

// testElasticPillObserver is nil in production and hooked only by unit tests
// to inspect live pill geometry, stretch, compression, and settle state per frame.
var testElasticPillObserver func(key string, snap elasticPillSnapshot)

// testMenuHighlightObserver and testMenuStaggerObserver are nil in production
// and hooked only by unit tests to inspect sliding highlight & stagger timing.
var (
	testMenuHighlightObserver func(key string, snap menuHighlightSnapshot)
	testMenuStaggerObserver   func(key string, itemIdx int, opacity float32)
	testPaneNavObserver       func(key string, snap paneNavSnapshot)
	testSearchFilterObserver  func(key string, snap searchFilterSnapshot)
	testHUDContinuityObserver func(key string, snap hudContinuitySnapshot)
	testCardExpandObserver    func(key string, snap cardExpandSnapshot)
	testKanbanCardObserver    func(itemID string, snap kanbanCardReflowSnapshot)
	testGridReflowObserver    func(gridKey string, snap gridReflowSnapshot)
	testDrawerRevealObserver  func(key string, snap drawerRevealSnapshot)
	testModalA11yObserver     func(key string, snap modalA11ySnapshot)
)

func (s *desktop) reduceMotion(c *ui.Context) bool {
	return c.Preferences().ReduceMotion || s.prefs.ReduceMotion
}

// reduceMotionFadeTransition returns a 150ms pure opacity fade with zero displacement
// or scaling, used for enter/exit surfaces when ReduceMotion is enabled.
func reduceMotionFadeTransition() ui.ElementTransition {
	return ui.ElementTransition{
		Enter:    &ui.Motion{Opacity: 0},
		Exit:     &ui.Motion{Opacity: 0},
		Duration: reduceMotionFadeDur,
		Ease:     ui.EaseOut,
	}
}

type elasticPillAxis uint8

const (
	elasticPillHorizontal elasticPillAxis = iota
	elasticPillVertical
)

type elasticPillItem struct {
	Key string
	El  ui.Element
}

type elasticPillOpts struct {
	Axis              elasticPillAxis
	MaxCrossSqueeze   float32 // 0.15 for horizontal pills, ~0.05 for vertical nav, 0 for thin underlines
	UnderlineHeight   float32 // horizontal only: pins indicator to bottom strip of this height
	ReduceMotion      bool
	Instant           bool // skips all motion (e.g. theme snap / theme wave)
	KeyboardTriggered bool
}

// elasticPillSnapshot describes the live geometry and opacity of a shared elastic pill.
type elasticPillSnapshot struct {
	Active       bool    // true once track + target geometry is valid and track.Draw owns painting
	Rect         ui.Rect // track-local rect after stretch & cross-axis compression
	RestLength   float32 // unstretched main-axis length at the current frame
	CrossSize    float32 // uncompressed cross-axis size
	SqueezeRatio float32 // current cross-axis compression in [0, MaxCrossSqueeze]
	Alpha        float32 // 0..1 opacity (animates 0->1 over 150ms on switch under ReduceMotion)
	InFlight     bool    // true while pill edges or fade are moving
}

type elasticPillState struct {
	tracked        bool
	lastActiveKey  string
	lastTrackW     float32
	lastTrackH     float32
	curStart       float32
	curEnd         float32
	travelDist     float32
	movingForward  bool
	keyboardFlight bool
	lastSnap       elasticPillSnapshot
}

func extractElasticPillCoords(r ui.Rect, opts elasticPillOpts) (start, end, crossPos, crossSize float32) {
	if opts.Axis == elasticPillVertical {
		return r.Y, r.Y + r.H, r.X, r.W
	}
	if opts.UnderlineHeight > 0 {
		return r.X, r.X + r.W, r.Y + r.H - opts.UnderlineHeight, opts.UnderlineHeight
	}
	return r.X, r.X + r.W, r.Y, r.H
}

// attachElasticPill coordinates a single shared selection capsule across tab or segmented
// control items inside track. Coordinates are measured relative to track.LayoutBounds(),
// so containers inside ui.Scroll / ui.ScrollHorizontal never drift on scroll.
//
// During flight the leading edge advances ahead of the trailing edge along motion.SoftEase
// (cubic-bezier(.32, .72, 0, 1)), stretching the capsule and compressing its cross-axis by
// up to opts.MaxCrossSqueeze (~15% for horizontal pills) before restoring cleanly at rest.
// Hitboxes stay completely stationary, mid-flight retargeting takes over smoothly, window
// resize snaps immediately (static exemption), and ReduceMotion snaps position with a 150ms
// opacity fade.
func attachElasticPill(
	track ui.Element,
	key string,
	activeKey string,
	items []elasticPillItem,
	opts elasticPillOpts,
	paint func(pt *ui.Painter, pillRect ui.Rect, alpha float32),
) elasticPillSnapshot {
	st := ui.Local(track, "ep:"+key, func() elasticPillState { return elasticPillState{} })

	emit := func(snap elasticPillSnapshot) elasticPillSnapshot {
		st.lastSnap = snap
		if testElasticPillObserver != nil {
			testElasticPillObserver(key, snap)
		}
		return snap
	}

	trackRect := track.LayoutBounds()
	hasTrack := trackRect.W > 1 && trackRect.H > 1

	anyFocusVisible := opts.KeyboardTriggered
	var activeEl, prevEl ui.Element
	var hasActiveEl, hasPrevEl bool
	for _, it := range items {
		if it.El.FocusVisible() {
			anyFocusVisible = true
		}
		if it.Key == activeKey {
			activeEl = it.El
			hasActiveEl = true
		}
		if st.lastActiveKey != "" && st.lastActiveKey != activeKey && it.Key == st.lastActiveKey {
			prevEl = it.El
			hasPrevEl = true
		}
	}

	relRect := func(el ui.Element) (ui.Rect, bool) {
		b := el.LayoutBounds()
		if b.W <= 0.5 || b.H <= 0.5 {
			return ui.Rect{}, false
		}
		return ui.Rect{
			X: b.X - trackRect.X,
			Y: b.Y - trackRect.Y,
			W: b.W,
			H: b.H,
		}, true
	}

	if !hasTrack || !hasActiveEl {
		st.lastActiveKey = activeKey
		st.tracked = false
		return emit(elasticPillSnapshot{Active: false, Alpha: 1})
	}
	targetR, ok := relRect(activeEl)
	if !ok {
		st.lastActiveKey = activeKey
		st.tracked = false
		return emit(elasticPillSnapshot{Active: false, Alpha: 1})
	}

	kS := "ep-s:" + key
	kE := "ep-e:" + key
	kNat := "ep-n:" + key
	kCP := "ep-cp:" + key
	kCS := "ep-cs:" + key
	kAlpha := "ep-a:" + key

	tStart, tEnd, tCP, tCS := extractElasticPillCoords(targetR, opts)
	tLen := max(float32(0), tEnd-tStart)

	jumpAll := func(sVal, eVal, natVal, cpVal, csVal, alphaVal float32) (float32, float32, float32, float32, float32, float32) {
		return track.Jump(kS, sVal),
			track.Jump(kE, eVal),
			track.Jump(kNat, natVal),
			track.Jump(kCP, cpVal),
			track.Jump(kCS, csVal),
			track.Jump(kAlpha, alphaVal)
	}

	// On the first layout pass after mount, if the user already switched away from the
	// mount-frame selection, seed the motion channels at the previous item so the very
	// first click glides seamlessly from A -> B instead of snapping.
	if !st.tracked {
		st.lastTrackW = trackRect.W
		st.lastTrackH = trackRect.H
		if hasPrevEl && !opts.Instant && !opts.ReduceMotion {
			if prevR, prevOK := relRect(prevEl); prevOK {
				pStart, pEnd, pCP, pCS := extractElasticPillCoords(prevR, opts)
				pLen := max(float32(0), pEnd-pStart)
				jumpAll(pStart, pEnd, pLen, pCP, pCS, 1)
				st.curStart = pStart
				st.curEnd = pEnd
				st.tracked = true
			}
		}
		if !st.tracked {
			animS, animE, animNat, animCP, animCS, animA := jumpAll(tStart, tEnd, tLen, tCP, tCS, 1)
			st.curStart = animS
			st.curEnd = animE
			st.travelDist = 0
			st.tracked = true
			if opts.ReduceMotion && st.lastActiveKey != "" && st.lastActiveKey != activeKey && !opts.Instant {
				track.Jump(kAlpha, 0)
				animA = track.AnimateTo(kAlpha, 1, ui.Animation{
					Duration:  reduceMotionFadeDur,
					Ease:      ui.EaseOut,
					NonMotion: true,
				})
			}
			st.lastActiveKey = activeKey
			pillR := buildElasticPillRect(opts.Axis, animS, animE, animCP, animCS, 0)
			if paint != nil {
				localR, localA := pillR, animA
				track.Draw(func(pt *ui.Painter, r ui.Rect) {
					paint(pt, ui.Rect{X: r.X + localR.X, Y: r.Y + localR.Y, W: localR.W, H: localR.H}, localA)
				})
			}
			return emit(elasticPillSnapshot{
				Active:     true,
				Rect:       pillR,
				RestLength: animNat,
				CrossSize:  animCS,
				Alpha:      animA,
				InFlight:   !track.Settled(kAlpha),
			})
		}
	}

	trackResized := absF32(trackRect.W-st.lastTrackW) > 1.0 || absF32(trackRect.H-st.lastTrackH) > 1.0
	st.lastTrackW = trackRect.W
	st.lastTrackH = trackRect.H
	selectionChanged := activeKey != st.lastActiveKey
	wasInFlight := st.lastSnap.InFlight

	var animS, animE, animNat, animCP, animCS, animA float32
	var squeeze float32

	fadeAnim := ui.Animation{
		Duration:  reduceMotionFadeDur,
		Ease:      ui.EaseOut,
		NonMotion: true,
	}

	switch {
	case opts.Instant || trackResized:
		// Static exemption: theme waves and window/breakpoint resizes snap cleanly with zero travel.
		animS, animE, animNat, animCP, animCS, animA = jumpAll(tStart, tEnd, tLen, tCP, tCS, 1)
		st.lastActiveKey = activeKey
		st.travelDist = 0

	case opts.ReduceMotion:
		// Section 5 ReduceMotion: zero displacement/scale, preserve state switch + 150ms fade.
		animS = track.Jump(kS, tStart)
		animE = track.Jump(kE, tEnd)
		animNat = track.Jump(kNat, tLen)
		animCP = track.Jump(kCP, tCP)
		animCS = track.Jump(kCS, tCS)
		st.travelDist = 0
		if selectionChanged {
			st.lastActiveKey = activeKey
			track.Jump(kAlpha, 0)
			animA = track.AnimateTo(kAlpha, 1, fadeAnim)
		} else {
			animA = track.AnimateTo(kAlpha, 1, fadeAnim)
		}

	case !selectionChanged && !wasInFlight:
		// At rest on the same active tab: track micro layout shifts (e.g. badge counts) without wiggle.
		animS, animE, animNat, animCP, animCS, animA = jumpAll(tStart, tEnd, tLen, tCP, tCS, 1)
		st.travelDist = 0

	default:
		if selectionChanged {
			curCenter := (st.curStart + st.curEnd) * 0.5
			targetCenter := (tStart + tEnd) * 0.5
			st.movingForward = targetCenter >= curCenter
			st.travelDist = absF32(targetCenter - curCenter)
			st.keyboardFlight = anyFocusVisible
			st.lastActiveKey = activeKey
		}
		leadDur := elasticPillLeadDur
		trailDelay := elasticPillTrailDelay
		trailDur := elasticPillTrailDur
		midDur := elasticPillMidDur
		if st.keyboardFlight {
			leadDur = elasticPillKeyLeadDur
			trailDelay = elasticPillKeyTrailDelay
			trailDur = elasticPillKeyTrailDur
			midDur = elasticPillKeyMidDur
		}
		if selectionChanged && wasInFlight {
			// Mid-flight rapid retargeting reacts immediately from the live frame with no delay hitch.
			trailDelay = 0
		}
		leadAnim := ui.Animation{Duration: leadDur, Ease: motion.SoftEase}
		trailAnim := ui.Animation{Duration: trailDur, Delay: trailDelay, Ease: motion.SoftEase}
		midAnim := ui.Animation{Duration: midDur, Ease: motion.SoftEase}

		if st.movingForward {
			animS = track.AnimateTo(kS, tStart, trailAnim)
			animE = track.AnimateTo(kE, tEnd, leadAnim)
		} else {
			animS = track.AnimateTo(kS, tStart, leadAnim)
			animE = track.AnimateTo(kE, tEnd, trailAnim)
		}
		animNat = track.AnimateTo(kNat, tLen, midAnim)
		animCP = track.AnimateTo(kCP, tCP, midAnim)
		animCS = track.AnimateTo(kCS, tCS, midAnim)
		animA = track.AnimateTo(kAlpha, 1, fadeAnim)

		if animE < animS {
			animS, animE = animE, animS
		}
		curLen := animE - animS
		excess := max(float32(0), curLen-animNat)
		if opts.MaxCrossSqueeze > 0 && excess > 0.25 {
			refStretch := max(float32(14), st.travelDist*0.38)
			squeeze = opts.MaxCrossSqueeze * clamp01(excess/refStretch)
		}
	}

	st.curStart = animS
	st.curEnd = animE
	inFlight := !track.Settled(kS) || !track.Settled(kE) || !track.Settled(kNat) ||
		!track.Settled(kCP) || !track.Settled(kCS) || !track.Settled(kAlpha)
	if !inFlight {
		squeeze = 0
		st.travelDist = 0
	}

	pillR := buildElasticPillRect(opts.Axis, animS, animE, animCP, animCS, squeeze)
	if paint != nil {
		localR, localA := pillR, clamp01(animA)
		track.Draw(func(pt *ui.Painter, r ui.Rect) {
			paint(pt, ui.Rect{X: r.X + localR.X, Y: r.Y + localR.Y, W: localR.W, H: localR.H}, localA)
		})
	}

	return emit(elasticPillSnapshot{
		Active:       true,
		Rect:         pillR,
		RestLength:   animNat,
		CrossSize:    animCS,
		SqueezeRatio: squeeze,
		Alpha:        clamp01(animA),
		InFlight:     inFlight,
	})
}

func buildElasticPillRect(axis elasticPillAxis, start, end, crossPos, crossSize, squeeze float32) ui.Rect {
	if end < start {
		start, end = end, start
	}
	mainLen := max(float32(0), end-start)
	cs := max(float32(0), crossSize*(1-clampF32(squeeze, 0, 0.45)))
	cp := crossPos + (crossSize-cs)*0.5
	if axis == elasticPillVertical {
		return ui.Rect{X: cp, Y: start, W: cs, H: mainLen}
	}
	return ui.Rect{X: start, Y: cp, W: mainLen, H: cs}
}

// paintElasticPillFallback paints the resting indicator on the active button ONLY during
// mount frame 0 before track.LayoutBounds() is available, preventing any 1-frame flash.
func paintElasticPillFallback(
	btn ui.Element,
	glideActive *bool,
	underlineH float32,
	paint func(pt *ui.Painter, pr ui.Rect, alpha float32),
) {
	if paint == nil {
		return
	}
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		if glideActive != nil && *glideActive {
			return
		}
		pr := r
		if underlineH > 0 {
			pr = ui.Rect{X: r.X, Y: r.Y + r.H - underlineH, W: r.W, H: underlineH}
		}
		paint(pt, pr, 1)
	})
}

// paintLiquidElasticPill paints a Liquid Glass active pill inside track.Draw or a frame-0
// button fallback with 1:1 visual parity to liquidPillMaterial, fading cleanly under ReduceMotion.
func paintLiquidElasticPill(
	pt *ui.Painter,
	p palette,
	pr ui.Rect,
	radius float32,
	borderCol, shadowCol ui.Color,
	shadowBlur float32,
	bypass bool,
	alpha float32,
) {
	if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
		return
	}
	rad := min(radius, min(pr.W, pr.H)*0.5)
	if shadowCol.A > 0 && shadowBlur > 0 {
		pt.Shadow(pr, rad, 0, 1, shadowBlur, 0, scaleColorAlpha(shadowCol, alpha))
	}
	radii := [4]float32{rad, rad, rad, rad}
	if alpha >= 0.99 {
		mat := liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceRaised, false, bypass)
		mat.PaintMaterial(pt, pr, radii)
	} else {
		fill := floatingDockGlassTint(p, true)
		if bypass || glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
			fill = p.SurfaceRaised
		} else {
			fill = p.SurfaceRaised.Mix(fill, 0.55)
		}
		pt.FillRadii(pr, radii, scaleColorAlpha(fill, alpha))
	}
	if borderCol.A > 0 {
		pt.Stroke(pr, scaleColorAlpha(borderCol, alpha), rad, 1)
	}
}

type tabContentFadeState struct {
	key string
}

// applyTabContentReveal slides tab body content smoothly from the selected tab's side in
// normal motion, and falls back to a pure 150ms opacity fade (zero displacement/scale)
// under ReduceMotion.
func (s *desktop) applyTabContentReveal(
	c *ui.Context,
	host, stage ui.Element,
	key, activeKey string,
	order int,
	dur time.Duration,
	slidePx float32,
	horizontal, reduceMotion bool,
) {
	if s.themeWave.active {
		return
	}
	if reduceMotion {
		st := ui.Local(host, key+"-rm-fade", func() tabContentFadeState { return tabContentFadeState{key: activeKey} })
		fadeKey := key + "-rm-op"
		fadeAnim := ui.Animation{Duration: reduceMotionFadeDur, Ease: ui.EaseOut, NonMotion: true}
		var op float32
		if st.key != activeKey {
			st.key = activeKey
			host.Jump(fadeKey, 0)
			op = host.AnimateTo(fadeKey, 1, fadeAnim)
		} else {
			op = host.AnimateTo(fadeKey, 1, fadeAnim)
		}
		if op < 0.999 {
			stage.Opacity(clamp01(op))
		}
		return
	}
	prog, dir := s.localRevealAnim(c, host, key, activeKey, order, dur, false)
	if prog < 0.999 {
		if dir == 0 {
			dir = 1
		}
		if horizontal {
			stage.Translate((1-prog)*slidePx*dir, 0).Opacity(0.2 + 0.8*prog)
		} else {
			stage.Translate(0, (1-prog)*slidePx*dir).Opacity(0.2 + 0.8*prog)
		}
	}
}

// panelCornerOpenTransition returns a crisp directional glide + opacity transition for
// desktop menus, popovers, and inline pickers (spec §2f & §3: 240ms SoftEase; under
// ReduceMotion falls back to a 150ms pure opacity fade). Uses pure translation + opacity
// (no Scale) so mygo's TranslationFolder keeps nested scroll/list clips on the GPU fast
// path instead of triggering per-frame CPU raster.(*clipMasker) mask rasterization.
func panelCornerOpenTransition(dir motion.Side, reduceMotion, instant bool) ui.ElementTransition {
	if instant {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	enter := ui.Motion{Opacity: 0, Flip: true}
	exit := ui.Motion{Opacity: 0, Flip: true}
	switch dir {
	case motion.Top:
		enter.Y = 7
		exit.Y = 5
	case motion.Left:
		enter.X = 7
		exit.X = 5
	case motion.Right:
		enter.X = -7
		exit.X = -5
	default: // motion.Bottom
		enter.Y = -7
		exit.Y = -5
	}
	return ui.ElementTransition{
		Duration:     menuPanelOpenDur,
		Ease:         motion.SoftEase,
		ExitDuration: menuPanelCloseDur,
		ExitEase:     ui.EaseInOut,
		Enter:        &enter,
		Exit:         &exit,
	}
}

func (s *desktop) upwardPopupTransition(c *ui.Context) ui.ElementTransition {
	if s.themeWave.active {
		return ui.ElementTransition{Duration: -1}
	}
	if s.reduceMotion(c) {
		return reduceMotionFadeTransition()
	}
	tr := panelCornerOpenTransition(motion.Top, false, false)
	tr.Position = true
	return tr
}

// menuRowReflowTransition animates sibling menu/picker rows smoothly into their new
// vertical slots when items are filtered, pinned, inserted, or removed (no jump).
func menuRowReflowTransition(p palette, reduceMotion, instant bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return ui.ElementTransition{
			Duration: reduceMotionFadeDur,
			Ease:     ui.EaseOut,
			Colors:   true,
		}
	}
	return ui.ElementTransition{
		Duration: menuRowReflowDur,
		Ease:     ui.EaseInOut,
		Position: true,
		Colors:   true,
	}
}

type menuStaggerState struct {
	openedAt time.Time
}

// menuStaggerTracker sequences menu item fade-ins at 25ms intervals after the hosting
// panel has expanded past halfway, settling strictly to 0 FPS once complete.
type menuStaggerTracker struct {
	key     string
	elapsed time.Duration
	active  bool
}

func beginMenuStagger(c *ui.Context, host ui.Element, key string, itemCount int, reduceMotion, instant bool) menuStaggerTracker {
	if reduceMotion || instant || itemCount <= 0 {
		return menuStaggerTracker{key: key, active: false}
	}
	st := ui.Local(host, "ms:"+key, func() menuStaggerState {
		return menuStaggerState{openedAt: c.Now()}
	})
	elapsed := c.Now().Sub(st.openedAt)
	if elapsed < 0 {
		elapsed = 0
	}
	capped := min(itemCount, menuStaggerMaxItems)
	maxEnd := menuStaggerBaseDelay + time.Duration(capped-1)*menuStaggerStep + menuStaggerItemDur
	if elapsed >= maxEnd {
		return menuStaggerTracker{key: key, elapsed: elapsed, active: false}
	}
	c.AnimationFrame()
	return menuStaggerTracker{key: key, elapsed: elapsed, active: true}
}

func (m menuStaggerTracker) Multiplier(idx int) float32 {
	if !m.active {
		if testMenuStaggerObserver != nil && idx >= 0 && idx < menuStaggerMaxItems {
			testMenuStaggerObserver(m.key, idx, 1)
		}
		return 1
	}
	slot := min(max(idx, 0), menuStaggerMaxItems-1)
	start := menuStaggerBaseDelay + time.Duration(slot)*menuStaggerStep
	var op float32
	switch {
	case m.elapsed <= start:
		op = 0
	case m.elapsed >= start+menuStaggerItemDur:
		op = 1
	default:
		u := clamp01(float32(m.elapsed-start) / float32(menuStaggerItemDur))
		inv := 1 - u
		op = 1 - inv*inv
	}
	if testMenuStaggerObserver != nil && idx >= 0 && idx < menuStaggerMaxItems {
		testMenuStaggerObserver(m.key, idx, op)
	}
	return op
}

func (m menuStaggerTracker) Apply(row ui.Element, idx int, baseOpacity float32) float32 {
	mult := m.Multiplier(idx)
	if mult < 0.999 {
		row.Opacity(clamp01(baseOpacity * mult))
	}
	return mult
}

type menuHighlightItem struct {
	Key      string
	El       ui.Element
	Danger   bool
	Selected bool // distinguishes keyboard-selected accent tint from subtle pointer hover tint
}

type menuHighlightOpts struct {
	Radius            float32
	KeyboardTriggered bool
	ReduceMotion      bool
	Instant           bool
}

// menuHighlightSnapshot exposes the live geometry and opacity of a sliding menu highlight capsule.
type menuHighlightSnapshot struct {
	Active    bool    // true once host bounds are known and host.Draw owns painting
	Visible   bool    // true when an item is currently targeted
	Rect      ui.Rect // host-local rect of the gliding highlight capsule
	Alpha     float32 // 0..1 visibility opacity
	InFlight  bool    // true while gliding or fading
	ActiveKey string
}

type menuHighlightState struct {
	tracked       bool
	hasLastRect   bool
	lastRect      ui.Rect
	lastActiveKey string
	lastHostW     float32
	lastHostH     float32
	lastSnap      menuHighlightSnapshot
}

// attachSlidingMenuHighlight renders a single highlight capsule that glides smoothly
// (140ms ease-in-out for pointer, 110ms for keyboard) across hovered or keyboard-selected
// menu items inside host. Coordinates are relative to host.LayoutBounds() so scrolled
// menus stay locked in place, hitboxes never move, resize snaps immediately, and
// ReduceMotion snaps position with a 150ms fade.
func attachSlidingMenuHighlight(
	host ui.Element,
	key string,
	activeKey string,
	items []menuHighlightItem,
	opts menuHighlightOpts,
	paint func(pt *ui.Painter, pr ui.Rect, dangerMix, selectedMix, alpha float32),
) menuHighlightSnapshot {
	st := ui.Local(host, "mh:"+key, func() menuHighlightState { return menuHighlightState{} })

	emit := func(snap menuHighlightSnapshot) menuHighlightSnapshot {
		st.lastSnap = snap
		if testMenuHighlightObserver != nil {
			testMenuHighlightObserver(key, snap)
		}
		return snap
	}

	hostRect := host.LayoutBounds()
	hasHost := hostRect.W > 1 && hostRect.H > 1

	var activeItem, prevItem menuHighlightItem
	var hasActive, hasPrev bool
	anyFocusVisible := opts.KeyboardTriggered
	for _, it := range items {
		if it.El.FocusVisible() {
			anyFocusVisible = true
		}
		if activeKey != "" && it.Key == activeKey {
			activeItem = it
			hasActive = true
		}
		if st.lastActiveKey != "" && st.lastActiveKey != activeKey && it.Key == st.lastActiveKey {
			prevItem = it
			hasPrev = true
		}
	}

	relRect := func(el ui.Element) (ui.Rect, bool) {
		b := el.LayoutBounds()
		if b.W <= 0.5 || b.H <= 0.5 {
			return ui.Rect{}, false
		}
		return ui.Rect{
			X: b.X - hostRect.X,
			Y: b.Y - hostRect.Y,
			W: b.W,
			H: b.H,
		}, true
	}

	if !hasHost {
		st.lastActiveKey = activeKey
		st.tracked = false
		return emit(menuHighlightSnapshot{Active: false, Visible: activeKey != "", Alpha: 1, ActiveKey: activeKey})
	}

	kX := "mh-x:" + key
	kY := "mh-y:" + key
	kW := "mh-w:" + key
	kH := "mh-h:" + key
	kA := "mh-a:" + key
	kDanger := "mh-d:" + key
	kSel := "mh-s:" + key

	fadeAnim := ui.Animation{Duration: menuHighlightFadeDur, Ease: ui.EaseOut, NonMotion: true}
	rmFadeAnim := ui.Animation{Duration: reduceMotionFadeDur, Ease: ui.EaseOut, NonMotion: true}
	colorAnim := ui.Animation{Duration: menuHighlightGlideDur, Ease: ui.EaseInOut, NonMotion: true}

	// No active item: fade highlight out cleanly in place, and reset tracking once invisible
	// so the next hover fades in freshly at the new item instead of jumping from an old spot.
	if !hasActive {
		st.lastHostW = hostRect.W
		st.lastHostH = hostRect.H
		if !st.hasLastRect {
			host.Jump(kA, 0)
			st.lastActiveKey = ""
			st.tracked = false
			return emit(menuHighlightSnapshot{Active: true, Visible: false, Alpha: 0})
		}
		var animA float32
		if opts.Instant {
			animA = host.Jump(kA, 0)
		} else {
			animA = host.AnimateTo(kA, 0, fadeAnim)
		}
		animDanger := host.AnimateTo(kDanger, 0, colorAnim)
		animSel := host.AnimateTo(kSel, 0, colorAnim)
		inFlight := !host.Settled(kA)
		if animA <= 0.005 {
			st.tracked = false
			st.lastActiveKey = ""
			animA = 0
		}
		rLocal := st.lastRect
		if paint != nil && animA > 0.005 {
			localR, dMix, sMix, aVal := rLocal, clamp01(animDanger), clamp01(animSel), clamp01(animA)
			host.Draw(func(pt *ui.Painter, r ui.Rect) {
				paint(pt, ui.Rect{X: r.X + localR.X, Y: r.Y + localR.Y, W: localR.W, H: localR.H}, dMix, sMix, aVal)
			})
		}
		return emit(menuHighlightSnapshot{
			Active:   true,
			Visible:  false,
			Rect:     rLocal,
			Alpha:    clamp01(animA),
			InFlight: inFlight,
		})
	}

	targetR, ok := relRect(activeItem.El)
	if !ok {
		st.lastActiveKey = activeKey
		return emit(menuHighlightSnapshot{Active: false, Visible: true, Alpha: 1, ActiveKey: activeKey})
	}

	targetDanger := boolToF32(activeItem.Danger)
	targetSel := boolToF32(activeItem.Selected)

	hostResized := st.tracked && (absF32(hostRect.W-st.lastHostW) > 1.0 || absF32(hostRect.H-st.lastHostH) > 1.0)
	st.lastHostW = hostRect.W
	st.lastHostH = hostRect.H

	var animX, animY, animW, animH, animA, animDanger, animSel float32
	selectionChanged := activeKey != st.lastActiveKey

	if !st.tracked {
		// Seed from previous item if user already moved on frame 1 right after mount.
		if hasPrev && !opts.Instant && !opts.ReduceMotion {
			if prevR, prevOK := relRect(prevItem.El); prevOK {
				host.Jump(kX, prevR.X)
				host.Jump(kY, prevR.Y)
				host.Jump(kW, prevR.W)
				host.Jump(kH, prevR.H)
				host.Jump(kA, 1)
				host.Jump(kDanger, boolToF32(prevItem.Danger))
				host.Jump(kSel, boolToF32(prevItem.Selected))
				st.tracked = true
			}
		}
		if !st.tracked {
			animX = host.Jump(kX, targetR.X)
			animY = host.Jump(kY, targetR.Y)
			animW = host.Jump(kW, targetR.W)
			animH = host.Jump(kH, targetR.H)
			animDanger = host.Jump(kDanger, targetDanger)
			animSel = host.Jump(kSel, targetSel)
			if opts.Instant || st.lastActiveKey == activeKey {
				animA = host.Jump(kA, 1)
			} else {
				host.Jump(kA, 0)
				if opts.ReduceMotion {
					animA = host.AnimateTo(kA, 1, rmFadeAnim)
				} else {
					animA = host.AnimateTo(kA, 1, fadeAnim)
				}
			}
			st.tracked = true
			st.lastActiveKey = activeKey
			curR := ui.Rect{X: animX, Y: animY, W: animW, H: animH}
			st.lastRect = curR
			st.hasLastRect = true
			if paint != nil && animA > 0.005 {
				localR, dMix, sMix, aVal := curR, clamp01(animDanger), clamp01(animSel), clamp01(animA)
				host.Draw(func(pt *ui.Painter, r ui.Rect) {
					paint(pt, ui.Rect{X: r.X + localR.X, Y: r.Y + localR.Y, W: localR.W, H: localR.H}, dMix, sMix, aVal)
				})
			}
			return emit(menuHighlightSnapshot{
				Active:    true,
				Visible:   true,
				Rect:      curR,
				Alpha:     clamp01(animA),
				InFlight:  !host.Settled(kA),
				ActiveKey: activeKey,
			})
		}
	}

	switch {
	case opts.Instant || hostResized:
		animX = host.Jump(kX, targetR.X)
		animY = host.Jump(kY, targetR.Y)
		animW = host.Jump(kW, targetR.W)
		animH = host.Jump(kH, targetR.H)
		animDanger = host.Jump(kDanger, targetDanger)
		animSel = host.Jump(kSel, targetSel)
		animA = host.Jump(kA, 1)
		st.lastActiveKey = activeKey

	case opts.ReduceMotion:
		animX = host.Jump(kX, targetR.X)
		animY = host.Jump(kY, targetR.Y)
		animW = host.Jump(kW, targetR.W)
		animH = host.Jump(kH, targetR.H)
		animDanger = host.Jump(kDanger, targetDanger)
		animSel = host.Jump(kSel, targetSel)
		if selectionChanged {
			st.lastActiveKey = activeKey
			host.Jump(kA, 0)
			animA = host.AnimateTo(kA, 1, rmFadeAnim)
		} else {
			animA = host.AnimateTo(kA, 1, rmFadeAnim)
		}

	default:
		glideDur := menuHighlightGlideDur
		if anyFocusVisible {
			glideDur = menuHighlightKeyDur
		}
		glideAnim := ui.Animation{Duration: glideDur, Ease: ui.EaseInOut}
		animX = host.AnimateTo(kX, targetR.X, glideAnim)
		animY = host.AnimateTo(kY, targetR.Y, glideAnim)
		animW = host.AnimateTo(kW, targetR.W, glideAnim)
		animH = host.AnimateTo(kH, targetR.H, glideAnim)
		animDanger = host.AnimateTo(kDanger, targetDanger, colorAnim)
		animSel = host.AnimateTo(kSel, targetSel, colorAnim)
		animA = host.AnimateTo(kA, 1, fadeAnim)
		st.lastActiveKey = activeKey
	}

	curR := ui.Rect{X: animX, Y: animY, W: animW, H: animH}
	st.lastRect = curR
	st.hasLastRect = true
	inFlight := !host.Settled(kX) || !host.Settled(kY) || !host.Settled(kW) || !host.Settled(kH) ||
		!host.Settled(kA) || !host.Settled(kDanger) || !host.Settled(kSel)

	if paint != nil && animA > 0.005 {
		localR, dMix, sMix, aVal := curR, clamp01(animDanger), clamp01(animSel), clamp01(animA)
		host.Draw(func(pt *ui.Painter, r ui.Rect) {
			paint(pt, ui.Rect{X: r.X + localR.X, Y: r.Y + localR.Y, W: localR.W, H: localR.H}, dMix, sMix, aVal)
		})
	}

	return emit(menuHighlightSnapshot{
		Active:    true,
		Visible:   true,
		Rect:      curR,
		Alpha:     clamp01(animA),
		InFlight:  inFlight,
		ActiveKey: activeKey,
	})
}

// paintGlassHoverHighlight paints the crystalline Liquid Glass hover capsule (matching
// styleGlassOptionRow hover state 1:1) inside host.Draw or a frame-0 fallback.
func paintGlassHoverHighlight(pt *ui.Painter, p palette, pr ui.Rect, radius, alpha float32) {
	if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
		return
	}
	rad := min(radius, min(pr.W, pr.H)*0.5)
	if !glassIsSolid(p.GlassLevel) {
		sh := p.Shadow.Alpha(0.18)
		if p.Dark {
			sh = ui.RGBA(0, 0, 0, 0.24)
		}
		pt.Shadow(pr, rad, 0, 1, 6, 0, scaleColorAlpha(sh, alpha))
	}
	pt.Fill(pr, scaleColorAlpha(settingsGlassHoverBg(p), alpha), rad)
	pt.Stroke(pr, scaleColorAlpha(settingsGlassHoverBorder(p), alpha), rad, 1)
}

// paintGlassRowHighlight paints a unified selected/hover capsule (for slash & @ mention menus),
// blending smoothly between hover and keyboard-selected states.
func paintGlassRowHighlight(pt *ui.Painter, p palette, pr ui.Rect, radius, selectedMix, alpha float32) {
	if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
		return
	}
	rad := min(radius, min(pr.W, pr.H)*0.5)
	hoverBg := settingsGlassHoverBg(p)
	selBg := settingsGlassActivePillBg(p)
	bg := hoverBg.Mix(selBg, clamp01(selectedMix))

	hoverBd := settingsGlassHoverBorder(p)
	selBd := p.Accent.Alpha(0.32)
	bd := hoverBd.Mix(selBd, clamp01(selectedMix))

	if !glassIsSolid(p.GlassLevel) {
		var sh ui.Color
		if selectedMix >= 0.5 {
			if !p.Dark {
				sh = p.PrimaryFill.Alpha(0.10)
			}
		} else {
			sh = p.Shadow.Alpha(0.18)
			if p.Dark {
				sh = ui.RGBA(0, 0, 0, 0.24)
			}
		}
		if sh.A > 0 {
			pt.Shadow(pr, rad, 0, 1, 5+1*(1-clamp01(selectedMix)), 0, scaleColorAlpha(sh, alpha))
		}
	}
	pt.Fill(pr, scaleColorAlpha(bg, alpha), rad)
	pt.Stroke(pr, scaleColorAlpha(bd, alpha), rad, 1)
}

func liquidMenuHighlightColors(p palette) (bg, border ui.Color) {
	return settingsGlassHoverBg(p).Mix(p.Accent, 0.12), settingsGlassHoverBorder(p).Mix(p.Accent, 0.24)
}

// paintLiquidMenuHighlight paints the active row highlight for Liquid Glass dropdown and
// context menus, blending smoothly between standard accent glass and danger tint.
func paintLiquidMenuHighlight(pt *ui.Painter, p palette, pr ui.Rect, radius, dangerMix, alpha float32) {
	if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
		return
	}
	rad := min(radius, min(pr.W, pr.H)*0.5)
	dm := clamp01(dangerMix)
	normBg, normBd := liquidMenuHighlightColors(p)
	bg := normBg.Mix(p.DangerSurface, dm)
	bd := normBd.Mix(p.Danger.Alpha(0.28), dm)
	if !glassIsSolid(p.GlassLevel) && dm < 0.95 {
		sh := p.Shadow.Alpha(0.18)
		if p.Dark {
			sh = ui.RGBA(0, 0, 0, 0.24)
		}
		pt.Shadow(pr, rad, 0, 1, 6, 0, scaleColorAlpha(sh, alpha*(1-dm)))
	}
	pt.Fill(pr, scaleColorAlpha(bg, alpha), rad)
	pt.Stroke(pr, scaleColorAlpha(bd, alpha), rad, 1)
}

type menuPointerKbdState struct {
	lastSelectedKey string
	lastHoveredKey  string
	preferHover     bool
}

// resolveMenuActiveHighlight arbitrates between pointer hover and keyboard ↑/↓ selection:
// moving the pointer to a new row follows the pointer, while changing keyboard selection
// yields immediately back to the keyboard cursor even if the pointer rests over another row.
func resolveMenuActiveHighlight(host ui.Element, key, selectedKey, hoveredKey string) (activeKey string, fromKeyboard bool) {
	st := ui.Local(host, "mpk:"+key, func() menuPointerKbdState {
		return menuPointerKbdState{lastSelectedKey: selectedKey}
	})
	if selectedKey != st.lastSelectedKey {
		st.preferHover = false
		st.lastSelectedKey = selectedKey
		st.lastHoveredKey = hoveredKey
	} else if hoveredKey != st.lastHoveredKey {
		st.preferHover = hoveredKey != ""
		st.lastHoveredKey = hoveredKey
	}
	if st.preferHover && hoveredKey != "" {
		return hoveredKey, false
	}
	if selectedKey != "" {
		return selectedKey, true
	}
	return hoveredKey, false
}

type popoverFocusState struct {
	wasOpen          bool
	hadFocusChild    bool
	kbdOpened        bool
	dismissedOutside bool
}

// syncPopoverFocus tracks popover open/close transitions on anchor so closing via Escape
// or keyboard selection returns focus cleanly to anchor without stealing focus when the
// user clicks an outside control.
func syncPopoverFocus(anchor ui.Element, key string, isOpen, panelFocusWithin, pressedOutside bool) (justOpenedByKbd bool) {
	st := ui.Local(anchor, "pf:"+key, func() popoverFocusState { return popoverFocusState{} })
	if isOpen {
		if !st.wasOpen {
			st.kbdOpened = anchor.FocusVisible() || anchor.Focused()
			st.hadFocusChild = false
			st.dismissedOutside = false
			justOpenedByKbd = st.kbdOpened
		}
		if panelFocusWithin {
			st.hadFocusChild = true
		}
		if pressedOutside {
			st.dismissedOutside = true
		}
		st.wasOpen = true
		return justOpenedByKbd
	}
	if st.wasOpen {
		if !pressedOutside && !st.dismissedOutside && (st.hadFocusChild || st.kbdOpened) {
			anchor.Focus()
		}
		st.wasOpen = false
		st.hadFocusChild = false
		st.kbdOpened = false
		st.dismissedOutside = false
	}
	return false
}

// animatedDisclosureProgress evaluates a smooth 0..1 progress curve on host for
// collapsible panels and rotating chevrons. Settles strictly to 0 FPS at rest and
// snaps immediately under ReduceMotion or active theme-wave transitions.
func (s *desktop) animatedDisclosureProgress(host ui.Element, key string, open, reduceMotion bool) float32 {
	target := boolToF32(open)
	if reduceMotion || s.themeWave.active {
		return host.Jump(key, target)
	}
	dur := disclosureCloseDur
	ease := ui.EaseInOut
	if open {
		dur = disclosureOpenDur
		ease = disclosureOpenEase
	}
	return host.AnimateWith(key, target, dur, ease)
}

// animatedDisclosureBody renders a zero-flash height + opacity + Y-glide disclosure
// body controlled by a progress value previously evaluated on host.
// Using host's cached natural height prevents the classic 1-frame open height flash.
func (s *desktop) animatedDisclosureBody(c *ui.Context, host ui.Element, key string, open bool, prog float32, content func()) {
	if !open && prog <= 0.001 {
		return
	}
	clip := ui.Column(c.Key(key + "-clip")).FillWidth().Shrink(0)
	var inner ui.Element
	clip.Children(func() {
		inner = ui.Column(c.Key(key + "-inner")).FillWidth().Shrink(0)
		if prog < 0.999 {
			inner.Opacity(clamp01(prog * 1.45)).Translate(0, -(1-prog)*8)
		}
		inner.Children(content)
	})
	measuredH := ui.Local(host, key+"-h", func() *float32 { h := float32(0); return &h })
	if bh := inner.Bounds().H; bh > 0 {
		**measuredH = bh
	}
	if prog < 0.999 {
		clip.ClipY().Height(prog * **measuredH)
	}
}

// animatedDisclosureOn mounts a zero-gap smooth height/opacity disclosure anchored
// on an always-mounted parent host element. When closed and settled, it mounts no
// child element at all so parent flexbox Gap is never inflated.
func (s *desktop) animatedDisclosureOn(c *ui.Context, host ui.Element, key string, open, reduceMotion bool, content func()) float32 {
	prog := s.animatedDisclosureProgress(host, key+"-prog", open, reduceMotion)
	s.animatedDisclosureBody(c, host, key, open, prog, content)
	return prog
}

// animatedDisclosure renders a self-hosted disclosure (suitable inside zero-gap
// containers such as settingsFlatGroup).
func (s *desktop) animatedDisclosure(c *ui.Context, key string, open, reduceMotion bool, content func()) float32 {
	host := ui.Column(c.Key(key + "-host")).FillWidth().Shrink(0)
	prog := s.animatedDisclosureProgress(host, key+"-prog", open, reduceMotion)
	if open || prog > 0.001 {
		host.Children(func() {
			s.animatedDisclosureBody(c, host, key, open, prog, content)
		})
	}
	return prog
}

// localRevealAnim evaluates a deterministic directional slide+fade transition stored
// locally on host via ui.Local. First render initializes cleanly to settled state
// (0 extra frames); switching activeKey triggers a smooth ease-out glide.
func (s *desktop) localRevealAnim(c *ui.Context, host ui.Element, key, activeKey string, order int, dur time.Duration, reduceMotion bool) (float32, float32) {
	anim := ui.Local(host, key, func() *settingsRevealAnim {
		return &settingsRevealAnim{
			key:       activeKey,
			lastOrder: order,
		}
	})
	prog, dir, _ := (*anim).eval(c, activeKey, order, dur, reduceMotion, s.themeWave.active)
	return prog, dir
}

// paneNavSnapshot describes the per-frame continuity state of a single-pane
// list <-> detail navigation transition (spec §2a, §3, §4, §5).
type paneNavSnapshot struct {
	ViewKey      string
	Depth        int
	Direction    float32 // +1 forward (list->detail), -1 backward (detail->list), 0 settled
	Progress     float32 // 0..1 eased progress
	BackOffsetX  float32 // subtle left slide-in for detail back button
	BackAlpha    float32 // 0..1 opacity for detail back button
	BodyOffsetX  float32 // subtle settle offset for destination-only body
	BodyAlpha    float32 // 0..1 opacity for destination-only body (enters after 45% progress)
	ListAlpha    float32 // 0..1 opacity for returning list view (rows stay stationary)
	StageAlpha   float32 // 0..1 pure opacity fade used under ReduceMotion
	Duration     time.Duration
	InFlight     bool
	KeyboardRun  bool
	ReduceMotion bool
}

type paneNavState struct {
	initialized        bool
	viewKey            string
	depth              int
	dir                float32
	startedAt          time.Time
	dur                time.Duration
	active             bool
	reduceMotionRun    bool
	lastHostW          float32
	lastHostH          float32
	hasHostSize        bool
	pendingKbd         bool
	kbdRun             bool
	lastTriggerKey     string
	wantFocusBack      bool
	wantRestoreTrigger bool
}

// sharedNavElementTransition builds a GPU transform-only Magic-Move transition
// (Match + Fly + ScaleContent) for shared icons/containers navigating between a
// list row and its detail header. Disabled under ReduceMotion or instant frames.
func sharedNavElementTransition(matchKey any, reduceMotion, instant, byKeyboard bool) ui.ElementTransition {
	if matchKey == nil || reduceMotion || instant {
		return ui.ElementTransition{Duration: -1}
	}
	dur := paneNavDur
	if byKeyboard {
		dur = paneNavKeyDur
	}
	return ui.ElementTransition{
		Match:        matchKey,
		Fly:          true,
		ScaleContent: true,
		Duration:     dur,
		Ease:         motion.SoftEase,
	}
}

// applySharedNavText attaches shared-element Match+Fly together with single-element
// glyph Morph (ContentTransition{Morph: true}) so titles changing size between a list
// row and detail header scale directly without node duplication or cross-fade.
func applySharedNavText(el ui.Element, matchKey any, reduceMotion, instant, byKeyboard bool) ui.Element {
	if matchKey == nil || reduceMotion || instant {
		return el
	}
	dur := paneNavDur
	if byKeyboard {
		dur = paneNavKeyDur
	}
	el.Transition(ui.ElementTransition{
		Match:    matchKey,
		Fly:      true,
		Duration: dur,
		Ease:     motion.SoftEase,
	}).ContentTransition(ui.ContentTransition{
		Morph:     true,
		Animation: &ui.Animation{Duration: dur, Ease: motion.SoftEase},
	})
	return el
}

// markPaneNavDrill records the list row that initiated a forward drill-in navigation.
// Keyboard-triggered drill-ins use the shorter keyboard duration and move focus onto
// the detail back button.
func markPaneNavDrill(host ui.Element, key, rowKey string, byKeyboard bool) {
	st := ui.Local(host, "pn:"+key, func() paneNavState { return paneNavState{} })
	st.lastTriggerKey = rowKey
	st.pendingKbd = byKeyboard
	st.wantFocusBack = byKeyboard
	st.wantRestoreTrigger = false
}

// markPaneNavBack records a back navigation from detail -> list. Keyboard-triggered
// backs use the shorter duration and restore focus to the triggering list row.
func markPaneNavBack(host ui.Element, key string, byKeyboard bool) {
	st := ui.Local(host, "pn:"+key, func() paneNavState { return paneNavState{} })
	st.pendingKbd = byKeyboard
	st.wantFocusBack = false
	if byKeyboard && st.lastTriggerKey != "" {
		st.wantRestoreTrigger = true
	}
}

// paneNavKeyboardFlight reports whether the active or pending navigation on host was
// keyboard-triggered so shared-element transitions match the shorter 200ms curve.
func paneNavKeyboardFlight(host ui.Element, key string) bool {
	st := ui.Local(host, "pn:"+key, func() paneNavState { return paneNavState{} })
	return st.kbdRun || st.pendingKbd
}

// consumePaneNavFocusBack focuses backBtn once when a detail page is opened by keyboard.
func consumePaneNavFocusBack(host ui.Element, key string, backBtn ui.Element) {
	st := ui.Local(host, "pn:"+key, func() paneNavState { return paneNavState{} })
	if st.wantFocusBack {
		st.wantFocusBack = false
		backBtn.Focus()
	}
}

// consumePaneNavRestoreRow restores keyboard focus to the originating list row when
// returning from detail via keyboard.
func consumePaneNavRestoreRow(host ui.Element, key, rowKey string, rowEl ui.Element) {
	st := ui.Local(host, "pn:"+key, func() paneNavState { return paneNavState{} })
	if st.wantRestoreTrigger && st.lastTriggerKey == rowKey {
		st.wantRestoreTrigger = false
		rowEl.Focus()
	}
}

// clearPaneNavPendingRestore drops any unsatisfied restore request after the list view
// renders so a deleted or filtered-out row cannot steal focus later.
func clearPaneNavPendingRestore(host ui.Element, key string) {
	st := ui.Local(host, "pn:"+key, func() paneNavState { return paneNavState{} })
	st.wantRestoreTrigger = false
}

// evalPaneNavTransition drives deterministic single-pane list <-> detail navigation
// along motion.SoftEase (280ms pointer, 200ms keyboard), gating destination-only detail
// body fade-in until >=45% displacement, keeping returning list rows stationary for
// unbroken hit targets, snapping immediately on pane/window resize (static exemption),
// and falling back to a 150ms pure opacity fade under ReduceMotion.
func (s *desktop) evalPaneNavTransition(
	c *ui.Context,
	host ui.Element,
	key, viewKey string,
	depth int,
	reduceMotion bool,
) paneNavSnapshot {
	st := ui.Local(host, "pn:"+key, func() paneNavState { return paneNavState{} })
	emit := func(snap paneNavSnapshot) paneNavSnapshot {
		if testPaneNavObserver != nil {
			testPaneNavObserver(key, snap)
		}
		return snap
	}

	hb := host.LayoutBounds()
	hostResized := st.hasHostSize && hb.W > 1 && hb.H > 1 &&
		(absF32(hb.W-st.lastHostW) > 1.0 || absF32(hb.H-st.lastHostH) > 1.0)
	if hb.W > 1 && hb.H > 1 {
		st.lastHostW, st.lastHostH, st.hasHostSize = hb.W, hb.H, true
	}

	settled := func() paneNavSnapshot {
		return emit(paneNavSnapshot{
			ViewKey:      viewKey,
			Depth:        depth,
			Direction:    0,
			Progress:     1,
			BackOffsetX:  0,
			BackAlpha:    1,
			BodyOffsetX:  0,
			BodyAlpha:    1,
			ListAlpha:    1,
			StageAlpha:   1,
			Duration:     0,
			InFlight:     false,
			KeyboardRun:  false,
			ReduceMotion: reduceMotion,
		})
	}

	if !st.initialized {
		st.initialized = true
		st.viewKey = viewKey
		st.depth = depth
		st.active = false
		st.pendingKbd = false
		st.kbdRun = false
		return settled()
	}

	viewChanged := viewKey != st.viewKey
	if viewChanged {
		switch {
		case depth > st.depth:
			st.dir = 1
		case depth < st.depth:
			st.dir = -1
		default:
			st.dir = 1
		}
		st.viewKey = viewKey
		st.depth = depth
		st.kbdRun = st.pendingKbd
		st.pendingKbd = false

		if s.themeWave.active {
			st.active = false
			return settled()
		}
		st.startedAt = c.Now()
		st.active = true
		if reduceMotion {
			st.reduceMotionRun = true
			st.dur = reduceMotionFadeDur
		} else {
			st.reduceMotionRun = false
			st.dur = paneNavDur
			if st.kbdRun {
				st.dur = paneNavKeyDur
			}
		}
	} else if hostResized && st.active {
		// Static exemption: resizing the window or dragging the pane splitter snaps immediately.
		st.active = false
		st.kbdRun = false
		return settled()
	} else if s.themeWave.active && st.active {
		st.active = false
		st.kbdRun = false
		return settled()
	}

	if !st.active {
		return settled()
	}

	elapsed := c.Now().Sub(st.startedAt)
	if elapsed < 0 {
		elapsed = 0
	}
	if st.dur <= 0 || elapsed >= st.dur {
		st.active = false
		st.kbdRun = false
		return settled()
	}

	raw := clamp01(float32(elapsed) / float32(st.dur))
	c.AnimationFrame()

	if st.reduceMotionRun || reduceMotion {
		k := ui.EaseOut(raw)
		return emit(paneNavSnapshot{
			ViewKey:      viewKey,
			Depth:        depth,
			Direction:    st.dir,
			Progress:     k,
			BackOffsetX:  0,
			BackAlpha:    1,
			BodyOffsetX:  0,
			BodyAlpha:    1,
			ListAlpha:    1,
			StageAlpha:   k,
			Duration:     st.dur,
			InFlight:     true,
			KeyboardRun:  st.kbdRun,
			ReduceMotion: true,
		})
	}

	k := motion.SoftEase(raw)
	if st.dir >= 0 {
		return emit(paneNavSnapshot{
			ViewKey:      viewKey,
			Depth:        depth,
			Direction:    1,
			Progress:     k,
			BackOffsetX:  -(1 - k) * 10,
			BackAlpha:    clamp01(k * 1.65),
			BodyOffsetX:  (1 - k) * 10,
			BodyAlpha:    clamp01((k - 0.45) / 0.55),
			ListAlpha:    1,
			StageAlpha:   1,
			Duration:     st.dur,
			InFlight:     true,
			KeyboardRun:  st.kbdRun,
			ReduceMotion: false,
		})
	}

	return emit(paneNavSnapshot{
		ViewKey:      viewKey,
		Depth:        depth,
		Direction:    -1,
		Progress:     k,
		BackOffsetX:  0,
		BackAlpha:    1,
		BodyOffsetX:  0,
		BodyAlpha:    1,
		ListAlpha:    0.22 + 0.78*k,
		StageAlpha:   1,
		Duration:     st.dur,
		InFlight:     true,
		KeyboardRun:  st.kbdRun,
		ReduceMotion: false,
	})
}

// searchFilterSnapshot exposes search/filter list transition parameters to unit tests.
type searchFilterSnapshot struct {
	Query         string
	ResultCount   int
	RowTransition ui.ElementTransition
	ModalOpenDur  time.Duration
	ReduceMotion  bool
}

func emitSearchFilterSnapshot(key string, snap searchFilterSnapshot) {
	if testSearchFilterObserver != nil {
		testSearchFilterObserver(key, snap)
	}
}

// searchModalScrimTransition animates the scrim behind search overlays (command palette,
// Spotlight project picker), preserving a 150ms pure opacity fade under ReduceMotion.
func searchModalScrimTransition(p palette, reduceMotion, instant bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return ui.ElementTransition{
		Duration:     160 * time.Millisecond,
		Ease:         ui.EaseOut,
		ExitDuration: 120 * time.Millisecond,
		ExitEase:     ui.EaseIn,
		Enter:        &ui.Motion{Opacity: 0},
		Exit:         &ui.Motion{Opacity: 0},
	}
}

// searchModalSurfaceTransition animates the command palette / project picker card into
// the top-center search slot along motion.SoftEase (shorter on keyboard triggers). Under
// ReduceMotion, displacement and scale are removed in favor of a 150ms pure opacity fade.
func searchModalSurfaceTransition(p palette, reduceMotion, instant, byKeyboard bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	dur := searchModalOpenDur
	if byKeyboard {
		dur = searchModalKeyOpenDur
	}
	return ui.ElementTransition{
		Duration:     dur,
		Ease:         motion.SoftEase,
		ExitDuration: searchModalCloseDur,
		ExitEase:     ui.EaseInOut,
		Position:     true,
		Enter:        &ui.Motion{Opacity: 0, Y: -10, Scale: 0.975},
		Exit:         &ui.Motion{Opacity: 0, Y: -6, Scale: 0.985},
	}
}

// searchResultRowTransition moves matched rows smoothly from their previous coordinates into
// filtered result slots (180ms EaseInOut, GPU transform Position) while fading out non-matching
// rows within the first ~35% (65ms). Under ReduceMotion, only a 150ms pure opacity fade runs.
func searchResultRowTransition(p palette, reduceMotion, instant bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return ui.ElementTransition{
			Duration:     reduceMotionFadeDur,
			Ease:         ui.EaseOut,
			ExitDuration: reduceMotionFadeDur,
			ExitEase:     ui.EaseOut,
			Colors:       true,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     searchRowSlideDur,
		Ease:         ui.EaseInOut,
		ExitDuration: searchRowExitDur,
		ExitEase:     ui.EaseOut,
		Position:     true,
		Colors:       true,
		Enter:        &ui.Motion{Opacity: 0, Y: -4},
		Exit:         &ui.Motion{Opacity: 0, Scale: 0.98},
	}
}

// searchGroupHeaderTransition keeps section headings aligned with filtering rows via Position
// glide and fast exit fade, falling back to a 150ms opacity fade under ReduceMotion.
func searchGroupHeaderTransition(p palette, reduceMotion, instant bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return ui.ElementTransition{
			Duration:     reduceMotionFadeDur,
			Ease:         ui.EaseOut,
			ExitDuration: reduceMotionFadeDur,
			ExitEase:     ui.EaseOut,
			Colors:       true,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     searchRowSlideDur,
		Ease:         ui.EaseInOut,
		ExitDuration: searchRowExitDur,
		ExitEase:     ui.EaseOut,
		Position:     true,
		Colors:       true,
		Enter:        &ui.Motion{Opacity: 0, Y: -3},
		Exit:         &ui.Motion{Opacity: 0},
	}
}

// searchControlSwapTransition slides in/out inline clear/cancel buttons and hotkey hints at the
// trailing edge of a search input, or fades smoothly over 150ms under ReduceMotion.
func searchControlSwapTransition(p palette, reduceMotion, instant bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return ui.ElementTransition{
		Duration:     searchControlSwapDur,
		Ease:         motion.SoftEase,
		ExitDuration: 100 * time.Millisecond,
		ExitEase:     ui.EaseOut,
		Enter:        &ui.Motion{Opacity: 0, X: 6, Scale: 0.92},
		Exit:         &ui.Motion{Opacity: 0, X: 4, Scale: 0.92},
	}
}

// searchEmptyStateTransition fades empty search results smoothly in/out when filtering empties
// or repopulates a list.
func searchEmptyStateTransition(p palette, reduceMotion, instant bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return ui.ElementTransition{
		Duration:     180 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 90 * time.Millisecond,
		ExitEase:     ui.EaseOut,
		Enter:        &ui.Motion{Opacity: 0, Y: 4},
		Exit:         &ui.Motion{Opacity: 0},
	}
}

// searchBarRevealTransition smoothly reveals a search panel or inline search header.
func searchBarRevealTransition(p palette, reduceMotion, instant bool) ui.ElementTransition {
	if instant || p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return ui.ElementTransition{
		Duration:     200 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 140 * time.Millisecond,
		ExitEase:     ui.EaseInOut,
		Enter:        &ui.Motion{Opacity: 0, Y: -6},
		Exit:         &ui.Motion{Opacity: 0, Y: -4},
	}
}

// paintSearchHighlight paints a single sliding selection/hover highlight capsule inside
// search result lists (command palette, project picker) matching the resting row visuals 1:1.
func paintSearchHighlight(pt *ui.Painter, pr ui.Rect, radius float32, hoverBg, selBg, selBorder ui.Color, selectedMix, alpha float32) {
	if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
		return
	}
	rad := min(radius, min(pr.W, pr.H)*0.5)
	sm := clamp01(selectedMix)
	bg := hoverBg.Mix(selBg, sm)
	pt.Fill(pr, scaleColorAlpha(bg, alpha), rad)
	if selBorder.A > 0 && sm > 0.01 {
		pt.Stroke(pr, scaleColorAlpha(selBorder, alpha*sm), rad, 1)
	}
}

type modalTriggerFocusState struct {
	wasOpen bool
	armed   bool
}

// armModalTriggerFocus marks trigger as the keyboard focus-return target right before
// opening a modal (only armed when activated via keyboard / FocusVisible).
func armModalTriggerFocus(trigger ui.Element, key string, byKeyboard bool) {
	if !byKeyboard {
		return
	}
	st := ui.Local(trigger, "mtf:"+key, func() modalTriggerFocusState { return modalTriggerFocusState{} })
	st.armed = true
}

// syncModalTriggerFocus returns keyboard focus to trigger once a modal closes, unless
// suppressRestore is true (e.g. a chosen command opened another surface intentionally).
func syncModalTriggerFocus(trigger ui.Element, key string, isOpen, suppressRestore bool) {
	st := ui.Local(trigger, "mtf:"+key, func() modalTriggerFocusState { return modalTriggerFocusState{} })
	if isOpen {
		if !st.wasOpen && trigger.FocusVisible() {
			st.armed = true
		}
		st.wasOpen = true
		return
	}
	if st.wasOpen {
		if st.armed && !suppressRestore {
			trigger.Focus()
		}
		st.wasOpen = false
		st.armed = false
	}
}

// hudContinuitySnapshot reports live interpolation state for HUD gauges,
// multi-group pagination indicators, stacked proportion bars, and summary popovers.
type hudContinuitySnapshot struct {
	Value        float32
	Target       float32
	Values       []float32
	PopoverDur   time.Duration
	InFlight     bool
	ReduceMotion bool
}

func emitHUDContinuity(key string, snap hudContinuitySnapshot) {
	if testHUDContinuityObserver != nil {
		testHUDContinuityObserver(key, snap)
	}
}

// applyNumericContentTransition attaches rolling numeric ContentTransition to data
// summary readouts (percentages, token counts, speeds, counters) so values interpolate
// cleanly instead of popping. Under ReduceMotion, falls back to a 150ms fade in place.
func applyNumericContentTransition(el ui.Element, reduceMotion, instant bool) ui.Element {
	if instant {
		return el
	}
	if reduceMotion {
		el.ContentTransition(ui.ContentTransition{
			Animation: &ui.Animation{Duration: reduceMotionFadeDur, Ease: ui.EaseOut, NonMotion: true},
		})
		return el
	}
	el.ContentTransition(ui.ContentTransition{
		Numeric:   true,
		Animation: &ui.Animation{Duration: hudNumberAnimDur, Ease: motion.SoftEase},
	})
	return el
}

// applySummaryTextTransition attaches a calm cross-transition for short data summary
// labels (e.g. quota group name or bucket window label) that change in place.
func applySummaryTextTransition(el ui.Element, reduceMotion, instant bool) ui.Element {
	if instant {
		return el
	}
	dur := 180 * time.Millisecond
	if reduceMotion {
		dur = reduceMotionFadeDur
	}
	el.ContentTransition(ui.ContentTransition{
		Animation: &ui.Animation{Duration: dur, Ease: ui.EaseOut, NonMotion: true},
	})
	return el
}

type summaryLaunchState struct {
	startedAt time.Time
	fromRect  ui.Rect
	active    bool
}

// applySummaryOriginGlide smoothly glides a summary glyph (such as a ring gauge) from its
// anchor capsule rect into its resting position inside an opening popover along motion.SoftEase.
// Zero reflow (GPU Transform only), disabled under ReduceMotion or instant frames, and settles at 0 FPS.
func applySummaryOriginGlide(c *ui.Context, host, target ui.Element, key string, fromRect ui.Rect, reduceMotion, instant bool) float32 {
	if reduceMotion || instant || fromRect.W <= 0.5 || fromRect.H <= 0.5 {
		return 1
	}
	st := ui.Local(host, "sog:"+key, func() summaryLaunchState {
		return summaryLaunchState{
			startedAt: c.Now(),
			fromRect:  fromRect,
			active:    true,
		}
	})
	if !st.active {
		return 1
	}
	elapsed := c.Now().Sub(st.startedAt)
	if elapsed < 0 {
		elapsed = 0
	}
	if elapsed >= menuPanelOpenDur {
		st.active = false
		return 1
	}
	raw := clamp01(float32(elapsed) / float32(menuPanelOpenDur))
	k := motion.SoftEase(raw)
	c.AnimationFrame()

	tb := target.Bounds()
	if tb.W > 0.5 && tb.H > 0.5 {
		fromCX := st.fromRect.X + st.fromRect.W*0.5
		fromCY := st.fromRect.Y + st.fromRect.H*0.5
		toCX := tb.X + tb.W*0.5
		toCY := tb.Y + tb.H*0.5
		dx := (fromCX - toCX) * (1 - k)
		dy := (fromCY - toCY) * (1 - k)
		srcScale := clampF32(st.fromRect.W/tb.W, 0.5, 1.5)
		sc := srcScale + (1-srcScale)*k
		if absF32(dx) > 0.25 || absF32(dy) > 0.25 || absF32(sc-1) > 0.005 {
			target.Scale(sc, sc).Translate(dx, dy)
		}
	}
	return k
}

// cardExpandSnapshot exposes per-frame card-expansion continuity telemetry (subagent
// chat row -> right Hero card, and workspace right island expand <-> restore) for tests.
type cardExpandSnapshot struct {
	ItemID       string
	Mode         string // "subagent-hero", "ws-expand", "ws-restore"
	Progress     float32
	TranslateX   float32
	TranslateY   float32
	ScaleX       float32
	ScaleY       float32
	BodyAlpha    float32
	StageAlpha   float32
	Duration     time.Duration
	InFlight     bool
	KeyboardRun  bool
	ReduceMotion bool
}

func emitCardExpandSnapshot(key string, snap cardExpandSnapshot) {
	if testCardExpandObserver != nil {
		testCardExpandObserver(key, snap)
	}
}

type subagentCardOrigin struct {
	itemID      string
	rowRect     ui.Rect
	avatarRect  ui.Rect
	titleRect   ui.Rect
	byKeyboard  bool
	seq         uint64
}

type subagentCardExpandStore struct {
	origin            subagentCardOrigin
	wasPanelOpen      bool
	openedByKeyboard  bool
	lastTriggerItemID string
	wantFocusClose    bool
	wantRestoreRow    bool
}

var (
	subagentExpandMu     sync.Mutex
	subagentExpandStores = map[*desktop]*subagentCardExpandStore{}
)

func (s *desktop) subagentExpandStore() *subagentCardExpandStore {
	subagentExpandMu.Lock()
	defer subagentExpandMu.Unlock()
	st := subagentExpandStores[s]
	if st == nil {
		st = &subagentCardExpandStore{}
		subagentExpandStores[s] = st
	}
	return st
}

// recordSubagentCardOrigin captures the clicked chat-row bounds (card, avatar, title)
// right before opening or focusing the right-side subagent detail panel.
func (s *desktop) recordSubagentCardOrigin(itemID string, rowRect, avatarRect, titleRect ui.Rect, byKeyboard bool) {
	st := s.subagentExpandStore()
	st.origin.seq++
	st.origin = subagentCardOrigin{
		itemID:     itemID,
		rowRect:    rowRect,
		avatarRect: avatarRect,
		titleRect:  titleRect,
		byKeyboard: byKeyboard,
		seq:        st.origin.seq,
	}
	st.lastTriggerItemID = itemID
	if byKeyboard {
		st.openedByKeyboard = true
		st.wantFocusClose = true
		st.wantRestoreRow = false
	} else {
		st.openedByKeyboard = false
		st.wantFocusClose = false
	}
}

// syncSubagentPanelOpenState tracks open -> close transitions (whether closed via button
// or Escape) so keyboard-triggered sessions automatically restore focus to the source row.
func (s *desktop) syncSubagentPanelOpenState(isOpen bool) {
	st := s.subagentExpandStore()
	if isOpen {
		st.wasPanelOpen = true
		return
	}
	if st.wasPanelOpen {
		st.wasPanelOpen = false
		if st.openedByKeyboard && st.lastTriggerItemID != "" {
			st.wantRestoreRow = true
		}
		st.openedByKeyboard = false
		st.wantFocusClose = false
	}
}

func (s *desktop) markSubagentPanelClosedByKeyboard(byKeyboard bool) {
	st := s.subagentExpandStore()
	if byKeyboard && st.lastTriggerItemID != "" {
		st.openedByKeyboard = true
		st.wantRestoreRow = true
		st.wantFocusClose = false
	}
}

func (s *desktop) consumeSubagentFocusClose(closeBtn ui.Element) {
	st := s.subagentExpandStore()
	if st.wantFocusClose {
		st.wantFocusClose = false
		closeBtn.Focus()
	}
}

func (s *desktop) consumeSubagentRestoreRow(itemID string, rowBtn ui.Element) {
	st := s.subagentExpandStore()
	if st.wantRestoreRow && st.lastTriggerItemID == itemID {
		st.wantRestoreRow = false
		rowBtn.Focus()
	}
}

type subagentHeroExpandLocal struct {
	seenSeq         uint64
	active          bool
	startedAt       time.Time
	dur             time.Duration
	byKeyboard      bool
	reduceMotionRun bool
	itemID          string
	origin          subagentCardOrigin
	lastHostW       float32
	lastHostH       float32
	hasHostSize     bool
}

// evalSubagentHeroExpand drives GPU-transform card expansion from a clicked subagent
// chat row into the right subagentPanel Hero identity card: card outer bounds morph
// along motion.SoftEase (260ms pointer / 190ms keyboard), avatar & title scale directly
// with zero crossfade duplication, destination-only badges & body fade in after >=45%
// progress, resize snaps immediately (static exemption), and ReduceMotion uses 150ms fade.
func (s *desktop) evalSubagentHeroExpand(
	c *ui.Context,
	host, heroCard, avatarEl, titleEl ui.Element,
	itemID string,
	reduceMotion bool,
) cardExpandSnapshot {
	st := ui.Local(host, "sub-hero-exp", func() subagentHeroExpandLocal { return subagentHeroExpandLocal{} })
	store := s.subagentExpandStore()

	hb := host.LayoutBounds()
	hostResized := st.hasHostSize && hb.W > 1 && hb.H > 1 &&
		(absF32(hb.W-st.lastHostW) > 1.0 || absF32(hb.H-st.lastHostH) > 1.0)
	if hb.W > 1 && hb.H > 1 {
		st.lastHostW, st.lastHostH, st.hasHostSize = hb.W, hb.H, true
	}

	settled := func() cardExpandSnapshot {
		snap := cardExpandSnapshot{
			ItemID:       itemID,
			Mode:         "subagent-hero",
			Progress:     1,
			ScaleX:       1,
			ScaleY:       1,
			BodyAlpha:    1,
			StageAlpha:   1,
			InFlight:     false,
			ReduceMotion: reduceMotion,
		}
		emitCardExpandSnapshot("subagent-hero", snap)
		return snap
	}

	if store.origin.seq != 0 && store.origin.seq != st.seenSeq && store.origin.itemID == itemID {
		st.seenSeq = store.origin.seq
		st.itemID = itemID
		st.origin = store.origin
		st.byKeyboard = store.origin.byKeyboard
		if s.themeWave.active {
			st.active = false
			return settled()
		}
		st.startedAt = c.Now()
		st.active = true
		if reduceMotion {
			st.reduceMotionRun = true
			st.dur = reduceMotionFadeDur
		} else {
			st.reduceMotionRun = false
			st.dur = cardExpandDur
			if st.byKeyboard {
				st.dur = cardExpandKeyDur
			}
		}
	} else if st.active && (st.itemID != itemID || hostResized || s.themeWave.active) {
		st.active = false
		return settled()
	}

	if !st.active {
		return settled()
	}

	elapsed := c.Now().Sub(st.startedAt)
	if elapsed < 0 {
		elapsed = 0
	}
	if st.dur <= 0 || elapsed >= st.dur {
		st.active = false
		return settled()
	}

	raw := clamp01(float32(elapsed) / float32(st.dur))
	c.AnimationFrame()

	if st.reduceMotionRun || reduceMotion {
		k := ui.EaseOut(raw)
		snap := cardExpandSnapshot{
			ItemID:       itemID,
			Mode:         "subagent-hero",
			Progress:     k,
			ScaleX:       1,
			ScaleY:       1,
			BodyAlpha:    1,
			StageAlpha:   k,
			Duration:     st.dur,
			InFlight:     true,
			KeyboardRun:  st.byKeyboard,
			ReduceMotion: true,
		}
		emitCardExpandSnapshot("subagent-hero", snap)
		return snap
	}

	k := motion.SoftEase(raw)
	bodyAlpha := clamp01((k - 0.45) / 0.55)
	tx, ty := float32(0), float32(0)
	sx, sy := float32(1), float32(1)

	heroB := heroCard.Bounds()
	srcB := st.origin.rowRect
	if heroB.W > 1 && heroB.H > 1 && srcB.W > 1 && srcB.H > 1 {
		srcCX, srcCY := srcB.X+srcB.W*0.5, srcB.Y+srcB.H*0.5
		dstCX, dstCY := heroB.X+heroB.W*0.5, heroB.Y+heroB.H*0.5
		// Clamp travel span gently so cross-pane flight feels crisp inside desktop bounds.
		dx := clampF32(srcCX-dstCX, -360, 360)
		dy := clampF32(srcCY-dstCY, -280, 280)
		tx = dx * (1 - k)
		ty = dy * (1 - k)
		initSX := clampF32(srcB.W/heroB.W, 0.72, 1.08)
		initSY := clampF32(srcB.H/heroB.H, 0.48, 1.0)
		sx = initSX + (1-initSX)*k
		sy = initSY + (1-initSY)*k
		heroCard.ZIndex(2).Scale(sx, sy).Translate(tx, ty)
	} else {
		// Frame-0 mount before Hero bounds are known: subtle anchored lift from left-side chat column.
		tx = -22 * (1 - k)
		sx = 0.94 + 0.06*k
		sy = 0.94 + 0.06*k
		heroCard.ZIndex(2).Scale(sx, sy).Translate(tx, ty)
	}

	// Direct single-element scale on avatar (19->34) & title (12.5->14.5) with zero crossfade duplication.
	if avatarEl != (ui.Element{}) {
		avScale := float32(19.0/34.0) + float32(1.0-19.0/34.0)*k
		if absF32(avScale-1) > 0.005 {
			avatarEl.Scale(avScale, avScale)
		}
	}
	if titleEl != (ui.Element{}) {
		tScale := float32(12.5/14.5) + float32(1.0-12.5/14.5)*k
		if absF32(tScale-1) > 0.005 {
			titleEl.TransformOrigin(0, 0.5).Scale(tScale, tScale)
		}
	}

	snap := cardExpandSnapshot{
		ItemID:       itemID,
		Mode:         "subagent-hero",
		Progress:     k,
		TranslateX:   tx,
		TranslateY:   ty,
		ScaleX:       sx,
		ScaleY:       sy,
		BodyAlpha:    bodyAlpha,
		StageAlpha:   1,
		Duration:     st.dur,
		InFlight:     true,
		KeyboardRun:  st.byKeyboard,
		ReduceMotion: false,
	}
	emitCardExpandSnapshot("subagent-hero", snap)
	return snap
}

// wsBoardCardMatch identifies a task board card across columns so MyGo's Match+Fly
// lifts and flies the card smoothly from its old column into its new column while
// sibling cards in both columns glide cleanly via Position transitions.
type wsBoardCardMatch struct{ id string }

// kanbanCardReflowSnapshot reports kanban card transition parameters to unit tests.
type kanbanCardReflowSnapshot struct {
	ItemID         string
	Column         string
	ColumnCount    int
	MatchActive    bool
	PositionActive bool
	Duration       time.Duration
	ReduceMotion   bool
	StaticExempt   bool
}

func emitKanbanCardReflow(itemID string, snap kanbanCardReflowSnapshot) {
	if testKanbanCardObserver != nil {
		testKanbanCardObserver(itemID, snap)
	}
}

type hostBoundsResizeLocal struct {
	hasPrev bool
	lastW   float32
	lastH   float32
}

// detectHostBoundsResized returns true on frames where host's laid-out width or height
// changed (window resize / split drag), enforcing the static exemption in spec §4.
func detectHostBoundsResized(host ui.Element, key string) bool {
	st := ui.Local(host, "hbr:"+key, func() hostBoundsResizeLocal { return hostBoundsResizeLocal{} })
	b := host.Bounds()
	if b.W <= 1 && b.H <= 1 {
		return false
	}
	if !st.hasPrev {
		st.lastW, st.lastH, st.hasPrev = b.W, b.H, true
		return false
	}
	resized := absF32(b.W-st.lastW) > 1.5 || absF32(b.H-st.lastH) > 1.5
	st.lastW, st.lastH = b.W, b.H
	return resized
}

// kanbanCardTransition configures cross-column flight (Match+Fly) and same-column
// sibling reflow (Position) for task board cards. Under ReduceMotion, falls back to
// a 150ms pure opacity fade; under window resize / instant frames, snaps immediately.
func kanbanCardTransition(matchKey any, reduceMotion, instant bool) ui.ElementTransition {
	if instant {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return ui.ElementTransition{
		Match:        matchKey,
		Fly:          true,
		ScaleContent: true,
		Position:     true,
		Duration:     kanbanCardMoveDur,
		Ease:         motion.SoftEase,
		ExitDuration: kanbanCardExitDur,
		ExitEase:     ui.EaseOut,
		Enter:        &ui.Motion{Opacity: 0, Y: -6, Scale: 0.98},
		Exit:         &ui.Motion{Opacity: 0, Scale: 0.96},
	}
}

// gridReflowPhase identifies the active stage of a grid card's layout reflow.
type gridReflowPhase int

const (
	gridReflowIdle gridReflowPhase = iota
	gridReflowSameRow
	gridReflowCrossExit
	gridReflowCrossEnter
	gridReflowEnterNew
	gridReflowReduceFade
)

// gridReflowSnapshot exposes per-frame GPU transform & phase telemetry for grid
// cards so tests can verify same-row horizontal glide, strict non-diagonal cross-row
// routing (exit old row edge -> enter new row edge), static exemption, and ReduceMotion.
type gridReflowSnapshot struct {
	ItemID       string
	OldRow       int
	OldCol       int
	NewRow       int
	NewCol       int
	Phase        gridReflowPhase
	Progress     float32
	TranslateX   float32
	TranslateY   float32
	OldRowDeltaY float32
	Opacity      float32
	ZIndex       int
	Duration     time.Duration
	InFlight     bool
	ReduceMotion bool
	StaticExempt bool
}

func emitGridReflowSnapshot(gridKey string, snap gridReflowSnapshot) {
	if testGridReflowObserver != nil {
		testGridReflowObserver(gridKey, snap)
	}
}

type gridSlotPos struct {
	row   int
	col   int
	cols  int
	x     float32
	y     float32
	w     float32
	hasXY bool
}

type gridItemAnim struct {
	active          bool
	startedAt       time.Time
	dur             time.Duration
	kind            gridReflowPhase
	oldRow, oldCol  int
	newRow, newCol  int
	oldX, oldY      float32
	oldW            float32
	newX, newY      float32
	newW            float32
	reduceMotionRun bool
	fromEmpty       bool
}

type gridReflowLocal struct {
	initialized bool
	lastHostW   float32
	lastNarrow  bool
	lastCols    int
	prevOrder   []string
	prevSlots   map[string]gridSlotPos
	anims       map[string]*gridItemAnim
}

type gridReflowFrame struct {
	c              *ui.Context
	gridKey        string
	st             *gridReflowLocal
	hostW          float32
	now            time.Time
	reduceMotion   bool
	staticExempt   bool
	hasMovingItems bool
}

func computeGridSlotXY(row, col, cols int, hostW, cardH, gap float32) (x, y, w float32) {
	if cols < 1 {
		cols = 1
	}
	w = (hostW - float32(cols-1)*gap) / float32(cols)
	if w < 1 {
		w = 1
	}
	x = float32(col) * (w + gap)
	y = float32(row) * (cardH + gap)
	return x, y, w
}

func gridOrderEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func gridCrossRowBounds(anim *gridItemAnim, hostW float32) (exitX, enterStartX float32) {
	overshoot := min(max(anim.oldW, anim.newW)*0.32, 36)
	if anim.newRow > anim.oldRow {
		// Moving to a later row: exit trailing edge of oldRow, enter leading edge of newRow.
		exitX = max(hostW-anim.oldW, anim.oldX) + overshoot
		enterStartX = min(float32(0), anim.newX) - overshoot
		return exitX, enterStartX
	}
	// Moving to an earlier row: exit leading edge of oldRow, enter trailing edge of newRow.
	exitX = min(float32(0), anim.oldX) - overshoot
	enterStartX = max(hostW-anim.newW, anim.newX) + overshoot
	return exitX, enterStartX
}

func evalGridItemLiveOrigin(anim *gridItemAnim, now time.Time, hostW float32) (visRow int, visX, visY float32) {
	if anim == nil || !anim.active || anim.dur <= 0 {
		return anim.newRow, anim.newX, anim.newY
	}
	elapsed := now.Sub(anim.startedAt)
	if elapsed <= 0 {
		return anim.oldRow, anim.oldX, anim.oldY
	}
	if elapsed >= anim.dur {
		return anim.newRow, anim.newX, anim.newY
	}
	raw := clamp01(float32(elapsed) / float32(anim.dur))
	switch anim.kind {
	case gridReflowSameRow:
		k := ui.EaseInOut(raw)
		return anim.newRow, anim.newX + (anim.oldX-anim.newX)*(1-k), anim.newY
	case gridReflowCrossExit:
		const split = float32(0.44)
		exitX, enterStartX := gridCrossRowBounds(anim, hostW)
		if raw < split {
			u := ui.EaseIn(clamp01(raw / split))
			return anim.oldRow, anim.oldX + (exitX-anim.oldX)*u, anim.oldY
		}
		u := motion.SoftEase(clamp01((raw - split) / (1 - split)))
		return anim.newRow, enterStartX + (anim.newX-enterStartX)*u, anim.newY
	default:
		return anim.newRow, anim.newX, anim.newY
	}
}

// beginGridReflow snapshots regular grid card coordinates on a persistent host and starts
// GPU-only reflow animations whenever item membership or order changes (filtering, sorting,
// inserting, deleting). Window resize and responsive breakpoint changes are statically exempt.
// Cross-row items strictly exit along their old row edge and enter along their new row edge,
// never traversing the grid diagonally (spec §2h).
func beginGridReflow(
	c *ui.Context,
	host ui.Element,
	gridKey string,
	itemIDs []string,
	cols int,
	cardH, gap float32,
	narrow, reduceMotion, instant bool,
) *gridReflowFrame {
	st := ui.Local(host, "grid-reflow:"+gridKey, func() gridReflowLocal {
		return gridReflowLocal{
			prevSlots: make(map[string]gridSlotPos),
			anims:     make(map[string]*gridItemAnim),
		}
	})
	now := c.Now()
	hostW := host.Bounds().W
	if hostW <= 1 && st.lastHostW > 1 {
		hostW = st.lastHostW
	}

	buildSlots := func(ids []string, colCount int, w float32) map[string]gridSlotPos {
		m := make(map[string]gridSlotPos, len(ids))
		if colCount < 1 {
			colCount = 1
		}
		for i, id := range ids {
			r, col := i/colCount, i%colCount
			slot := gridSlotPos{row: r, col: col, cols: colCount}
			if w > 1 {
				slot.x, slot.y, slot.w = computeGridSlotXY(r, col, colCount, w, cardH, gap)
				slot.hasXY = true
			}
			m[id] = slot
		}
		return m
	}

	if !st.initialized {
		st.initialized = true
		st.lastHostW = hostW
		st.lastNarrow = narrow
		st.lastCols = cols
		st.prevOrder = append([]string(nil), itemIDs...)
		st.prevSlots = buildSlots(itemIDs, cols, hostW)
		return &gridReflowFrame{
			c:            c,
			gridKey:      gridKey,
			st:           st,
			hostW:        hostW,
			now:          now,
			reduceMotion: reduceMotion,
		}
	}

	widthChanged := st.lastHostW > 1 && hostW > 1 && absF32(hostW-st.lastHostW) > 1.5
	breakpointChanged := narrow != st.lastNarrow
	staticExempt := widthChanged || breakpointChanged || instant

	if staticExempt {
		st.lastHostW = hostW
		st.lastNarrow = narrow
		st.lastCols = cols
		st.prevOrder = append([]string(nil), itemIDs...)
		st.prevSlots = buildSlots(itemIDs, cols, hostW)
		clear(st.anims)
		return &gridReflowFrame{
			c:            c,
			gridKey:      gridKey,
			st:           st,
			hostW:        hostW,
			now:          now,
			reduceMotion: reduceMotion,
			staticExempt: true,
		}
	}

	if st.lastHostW <= 1 && hostW > 1 {
		st.lastHostW = hostW
		// Backfill exact coordinates for frame-0 slots captured before initial layout.
		for id, prev := range st.prevSlots {
			if !prev.hasXY {
				prev.x, prev.y, prev.w = computeGridSlotXY(prev.row, prev.col, prev.cols, hostW, cardH, gap)
				prev.hasXY = true
				st.prevSlots[id] = prev
			}
		}
	}

	curSlots := buildSlots(itemIDs, cols, hostW)
	orderChanged := !gridOrderEqual(st.prevOrder, itemIDs) || (len(itemIDs) > 0 && st.lastCols != cols)

	if orderChanged {
		hadPrevItems := len(st.prevOrder) > 0
		nextAnims := make(map[string]*gridItemAnim, len(itemIDs))
		for _, id := range itemIDs {
			cur := curSlots[id]
			prev, existed := st.prevSlots[id]
			if existed && cur.hasXY {
				if !prev.hasXY && hostW > 1 {
					prev.x, prev.y, prev.w = computeGridSlotXY(prev.row, prev.col, prev.cols, hostW, cardH, gap)
					prev.hasXY = true
				}
				startRow, startCol := prev.row, prev.col
				startX, startY, startW := prev.x, prev.y, prev.w
				if existing := st.anims[id]; existing != nil && existing.active {
					startRow, startX, startY = evalGridItemLiveOrigin(existing, now, hostW)
					startW = existing.newW
				}
				moved := startRow != cur.row || startCol != cur.col || absF32(startX-cur.x) > 0.5 || absF32(startY-cur.y) > 0.5
				if moved {
					if reduceMotion {
						nextAnims[id] = &gridItemAnim{
							active:          true,
							startedAt:       now,
							dur:             reduceMotionFadeDur,
							kind:            gridReflowReduceFade,
							oldRow:          startRow,
							oldCol:          startCol,
							newRow:          cur.row,
							newCol:          cur.col,
							oldX:            startX,
							oldY:            startY,
							oldW:            startW,
							newX:            cur.x,
							newY:            cur.y,
							newW:            cur.w,
							reduceMotionRun: true,
						}
					} else if startRow == cur.row {
						nextAnims[id] = &gridItemAnim{
							active:    true,
							startedAt: now,
							dur:       gridReflowSameRowDur,
							kind:      gridReflowSameRow,
							oldRow:    startRow,
							oldCol:    startCol,
							newRow:    cur.row,
							newCol:    cur.col,
							oldX:      startX,
							oldY:      startY,
							oldW:      startW,
							newX:      cur.x,
							newY:      cur.y,
							newW:      cur.w,
						}
					} else {
						nextAnims[id] = &gridItemAnim{
							active:    true,
							startedAt: now,
							dur:       gridReflowCrossDur,
							kind:      gridReflowCrossExit,
							oldRow:    startRow,
							oldCol:    startCol,
							newRow:    cur.row,
							newCol:    cur.col,
							oldX:      startX,
							oldY:      startY,
							oldW:      startW,
							newX:      cur.x,
							newY:      cur.y,
							newW:      cur.w,
						}
					}
				}
			} else if !existed {
				kind := gridReflowEnterNew
				dur := gridReflowEnterDur
				if reduceMotion {
					kind = gridReflowReduceFade
					dur = reduceMotionFadeDur
				}
				nextAnims[id] = &gridItemAnim{
					active:          true,
					startedAt:       now,
					dur:             dur,
					kind:            kind,
					oldRow:          cur.row,
					oldCol:          cur.col,
					newRow:          cur.row,
					newCol:          cur.col,
					oldX:            cur.x,
					oldY:            cur.y,
					oldW:            cur.w,
					newX:            cur.x,
					newY:            cur.y,
					newW:            cur.w,
					reduceMotionRun: reduceMotion,
					fromEmpty:       !hadPrevItems,
				}
			}
		}
		st.anims = nextAnims
		st.prevOrder = append([]string(nil), itemIDs...)
		st.prevSlots = curSlots
		st.lastCols = cols
	}

	hasMoving := false
	for _, anim := range st.anims {
		if anim.active && (anim.kind == gridReflowSameRow || anim.kind == gridReflowCrossExit) {
			hasMoving = true
			break
		}
	}

	return &gridReflowFrame{
		c:              c,
		gridKey:        gridKey,
		st:             st,
		hostW:          hostW,
		now:            now,
		reduceMotion:   reduceMotion,
		staticExempt:   false,
		hasMovingItems: hasMoving,
	}
}

// apply evaluates and attaches GPU-only reflow transforms (Translate/Opacity/ZIndex) to card.
func (f *gridReflowFrame) apply(card ui.Element, itemID string, rowIdx, colIdx int) {
	if f == nil || f.st == nil {
		return
	}
	anim := f.st.anims[itemID]
	if anim == nil || !anim.active || f.staticExempt {
		emitGridReflowSnapshot(f.gridKey, gridReflowSnapshot{
			ItemID:       itemID,
			OldRow:       rowIdx,
			OldCol:       colIdx,
			NewRow:       rowIdx,
			NewCol:       colIdx,
			Phase:        gridReflowIdle,
			Progress:     1,
			Opacity:      1,
			InFlight:     false,
			ReduceMotion: f.reduceMotion,
			StaticExempt: f.staticExempt,
		})
		return
	}

	elapsed := f.now.Sub(anim.startedAt)
	if elapsed < 0 {
		elapsed = 0
	}
	if anim.dur <= 0 || elapsed >= anim.dur {
		anim.active = false
		emitGridReflowSnapshot(f.gridKey, gridReflowSnapshot{
			ItemID:       itemID,
			OldRow:       anim.oldRow,
			OldCol:       anim.oldCol,
			NewRow:       rowIdx,
			NewCol:       colIdx,
			Phase:        gridReflowIdle,
			Progress:     1,
			Opacity:      1,
			Duration:     anim.dur,
			InFlight:     false,
			ReduceMotion: f.reduceMotion || anim.reduceMotionRun,
		})
		return
	}

	raw := clamp01(float32(elapsed) / float32(anim.dur))
	f.c.AnimationFrame()

	if anim.reduceMotionRun || f.reduceMotion {
		k := ui.EaseOut(raw)
		alpha := k
		if anim.oldRow != anim.newRow || anim.oldCol != anim.newCol {
			alpha = 0.2 + 0.8*k
		}
		card.Opacity(alpha)
		emitGridReflowSnapshot(f.gridKey, gridReflowSnapshot{
			ItemID:       itemID,
			OldRow:       anim.oldRow,
			OldCol:       anim.oldCol,
			NewRow:       rowIdx,
			NewCol:       colIdx,
			Phase:        gridReflowReduceFade,
			Progress:     k,
			TranslateX:   0,
			TranslateY:   0,
			Opacity:      alpha,
			ZIndex:       0,
			Duration:     reduceMotionFadeDur,
			InFlight:     true,
			ReduceMotion: true,
		})
		return
	}

	switch anim.kind {
	case gridReflowSameRow:
		k := ui.EaseInOut(raw)
		tx := (anim.oldX - anim.newX) * (1 - k)
		card.Translate(tx, 0).ZIndex(2)
		emitGridReflowSnapshot(f.gridKey, gridReflowSnapshot{
			ItemID:     itemID,
			OldRow:     anim.oldRow,
			OldCol:     anim.oldCol,
			NewRow:     rowIdx,
			NewCol:     colIdx,
			Phase:      gridReflowSameRow,
			Progress:   k,
			TranslateX: tx,
			TranslateY: 0,
			Opacity:    1,
			ZIndex:     2,
			Duration:   anim.dur,
			InFlight:   true,
		})

	case gridReflowCrossExit:
		const split = float32(0.44)
		oldRowDeltaY := anim.oldY - anim.newY
		exitX, enterStartX := gridCrossRowBounds(anim, f.hostW)
		if raw < split {
			u := ui.EaseIn(clamp01(raw / split))
			curX := anim.oldX + (exitX-anim.oldX)*u
			tx := curX - anim.newX
			ty := oldRowDeltaY
			alpha := clamp01(1 - u)
			card.Translate(tx, ty).Opacity(alpha).ZIndex(2)
			emitGridReflowSnapshot(f.gridKey, gridReflowSnapshot{
				ItemID:       itemID,
				OldRow:       anim.oldRow,
				OldCol:       anim.oldCol,
				NewRow:       rowIdx,
				NewCol:       colIdx,
				Phase:        gridReflowCrossExit,
				Progress:     raw,
				TranslateX:   tx,
				TranslateY:   ty,
				OldRowDeltaY: oldRowDeltaY,
				Opacity:      alpha,
				ZIndex:       2,
				Duration:     anim.dur,
				InFlight:     true,
			})
			return
		}
		u := motion.SoftEase(clamp01((raw - split) / (1 - split)))
		curX := enterStartX + (anim.newX-enterStartX)*u
		tx := curX - anim.newX
		alpha := clamp01(u * 1.45)
		card.Translate(tx, 0).Opacity(alpha).ZIndex(2)
		emitGridReflowSnapshot(f.gridKey, gridReflowSnapshot{
			ItemID:       itemID,
			OldRow:       anim.oldRow,
			OldCol:       anim.oldCol,
			NewRow:       rowIdx,
			NewCol:       colIdx,
			Phase:        gridReflowCrossEnter,
			Progress:     raw,
			TranslateX:   tx,
			TranslateY:   0,
			OldRowDeltaY: oldRowDeltaY,
			Opacity:      alpha,
			ZIndex:       2,
			Duration:     anim.dur,
			InFlight:     true,
		})

	case gridReflowEnterNew:
		k := motion.SoftEase(raw)
		alpha := k
		if f.hasMovingItems && !anim.fromEmpty {
			// Spec §3: destination-only items fade in after surrounding displacement passes ~45%.
			alpha = clamp01((raw - 0.35) / 0.65)
		}
		sc := 0.97 + 0.03*k
		card.Opacity(alpha).Scale(sc, sc)
		emitGridReflowSnapshot(f.gridKey, gridReflowSnapshot{
			ItemID:   itemID,
			OldRow:   anim.oldRow,
			OldCol:   anim.oldCol,
			NewRow:   rowIdx,
			NewCol:   colIdx,
			Phase:    gridReflowEnterNew,
			Progress: k,
			Opacity:  alpha,
			ZIndex:   0,
			Duration: anim.dur,
			InFlight: true,
		})
	}
}

// drawerRevealSnapshot exposes per-frame GPU-composited drawer state to unit tests.
type drawerRevealSnapshot struct {
	Key          string
	Open         bool
	Progress     float32
	TranslateX   float32
	TranslateY   float32
	Opacity      float32
	ScrimAlpha   float32
	Mounted      bool
	SettledOpen  bool
	InFlight     bool
	Duration     time.Duration
	KeyboardRun  bool
	ReduceMotion bool
	StaticExempt bool
}

func emitDrawerRevealSnapshot(key string, snap drawerRevealSnapshot) {
	if testDrawerRevealObserver != nil {
		testDrawerRevealObserver(key, snap)
	}
}

type breakpointFlagLocal struct {
	hasPrev  bool
	lastFlag bool
}

// detectBreakpointChanged returns true on the single frame where a responsive
// breakpoint boolean flips (e.g. dock <-> overlay), enforcing spec §4 static exemption.
func detectBreakpointChanged(host ui.Element, key string, flag bool) bool {
	st := ui.Local(host, "bpc:"+key, func() breakpointFlagLocal { return breakpointFlagLocal{} })
	if !st.hasPrev {
		st.hasPrev, st.lastFlag = true, flag
		return false
	}
	changed := st.lastFlag != flag
	st.lastFlag = flag
	return changed
}

type drawerRevealLocal struct {
	initialized     bool
	wasOpen         bool
	active          bool
	startedAt       time.Time
	dur             time.Duration
	fromProg        float32
	toProg          float32
	curProg         float32
	byKeyboard      bool
	reduceMotionRun bool
}

// evalDrawerReveal drives GPU-only composited slide/fade transitions for bottom and
// narrow overlay drawers without animating layout width/height:
//   - Normal motion: slides along motion.SoftEase at full Opacity=1.0 (opaque panel, no
//     underlying text bleed-through), shorter on keyboard triggers, mid-flight reversals
//     take over seamlessly from the live progress frame.
//   - ReduceMotion: removes all displacement (TranslateX/Y == 0) and performs a 150ms pure
//     opacity fade (0 <-> 1).
//   - Static exemption (window resize / breakpoint change) & resetNow: snaps immediately.
func evalDrawerReveal(
	c *ui.Context,
	host ui.Element,
	key string,
	open, byKeyboard, reduceMotion, resetNow, staticExempt bool,
	slideX, slideY float32,
) drawerRevealSnapshot {
	st := ui.Local(host, "drawer-reveal:"+key, func() drawerRevealLocal { return drawerRevealLocal{} })
	now := c.Now()

	emit := func(snap drawerRevealSnapshot) drawerRevealSnapshot {
		emitDrawerRevealSnapshot(key, snap)
		return snap
	}

	if !st.initialized {
		st.initialized = true
		st.wasOpen = open
		st.curProg = boolToF32(open)
		st.fromProg = st.curProg
		st.toProg = st.curProg
		st.active = false
	} else if resetNow || staticExempt {
		st.wasOpen = open
		st.active = false
		st.curProg = boolToF32(open)
		st.fromProg = st.curProg
		st.toProg = st.curProg
		st.byKeyboard = false
		st.reduceMotionRun = reduceMotion
		return emit(drawerRevealSnapshot{
			Key:          key,
			Open:         open,
			Progress:     st.curProg,
			Opacity:      st.curProg,
			ScrimAlpha:   st.curProg,
			Mounted:      open,
			SettledOpen:  open,
			InFlight:     false,
			ReduceMotion: reduceMotion,
			StaticExempt: staticExempt,
		})
	} else if open != st.wasOpen {
		// Capture live progress before reversing mid-flight.
		if st.active && st.dur > 0 {
			el := now.Sub(st.startedAt)
			if el < 0 {
				el = 0
			}
			if el >= st.dur {
				st.curProg = st.toProg
			} else {
				raw := clamp01(float32(el) / float32(st.dur))
				ease := motion.SoftEase(raw)
				if st.reduceMotionRun || reduceMotion {
					ease = ui.EaseOut(raw)
				}
				st.curProg = clamp01(st.fromProg + (st.toProg-st.fromProg)*ease)
			}
		}
		st.wasOpen = open
		st.fromProg = st.curProg
		st.toProg = boolToF32(open)
		st.startedAt = now
		st.active = true
		st.byKeyboard = byKeyboard
		st.reduceMotionRun = reduceMotion

		baseDur := drawerOpenDur
		switch {
		case reduceMotion:
			baseDur = reduceMotionFadeDur
		case open && byKeyboard:
			baseDur = drawerKeyOpenDur
		case !open:
			baseDur = drawerCloseDur
		}
		span := absF32(st.toProg - st.fromProg)
		if span < 0.01 {
			st.active = false
			st.curProg = st.toProg
			st.dur = 0
		} else if span < 0.99 {
			scaled := time.Duration(float64(baseDur) * float64(span))
			if scaled < 60*time.Millisecond {
				scaled = 60 * time.Millisecond
			}
			st.dur = scaled
		} else {
			st.dur = baseDur
		}
	}

	if st.active {
		el := now.Sub(st.startedAt)
		if el < 0 {
			el = 0
		}
		if st.dur <= 0 || el >= st.dur {
			st.curProg = st.toProg
			st.active = false
		} else {
			raw := clamp01(float32(el) / float32(st.dur))
			ease := motion.SoftEase(raw)
			if st.reduceMotionRun || reduceMotion {
				ease = ui.EaseOut(raw)
			}
			st.curProg = clamp01(st.fromProg + (st.toProg-st.fromProg)*ease)
			c.AnimationFrame()
		}
	}

	prog := st.curProg
	mounted := open || st.active || prog > 0.005
	settledOpen := open && !st.active && prog >= 0.995
	rm := st.reduceMotionRun || reduceMotion

	if !mounted {
		return emit(drawerRevealSnapshot{
			Key:          key,
			Open:         open,
			Progress:     0,
			Opacity:      0,
			ScrimAlpha:   0,
			Mounted:      false,
			SettledOpen:  false,
			InFlight:     false,
			Duration:     st.dur,
			KeyboardRun:  st.byKeyboard,
			ReduceMotion: rm,
		})
	}
	if settledOpen {
		return emit(drawerRevealSnapshot{
			Key:          key,
			Open:         open,
			Progress:     1,
			TranslateX:   0,
			TranslateY:   0,
			Opacity:      1,
			ScrimAlpha:   1,
			Mounted:      true,
			SettledOpen:  true,
			InFlight:     false,
			Duration:     st.dur,
			KeyboardRun:  st.byKeyboard,
			ReduceMotion: rm,
		})
	}
	if rm {
		return emit(drawerRevealSnapshot{
			Key:          key,
			Open:         open,
			Progress:     prog,
			TranslateX:   0,
			TranslateY:   0,
			Opacity:      prog,
			ScrimAlpha:   prog,
			Mounted:      true,
			SettledOpen:  false,
			InFlight:     st.active,
			Duration:     reduceMotionFadeDur,
			KeyboardRun:  st.byKeyboard,
			ReduceMotion: true,
		})
	}

	// Normal composited slide: keep expanded drawer surface fully opaque (Opacity=1)
	// so underlying conversation text never bleeds through during travel.
	return emit(drawerRevealSnapshot{
		Key:          key,
		Open:         open,
		Progress:     prog,
		TranslateX:   (1 - prog) * slideX,
		TranslateY:   (1 - prog) * slideY,
		Opacity:      1,
		ScrimAlpha:   prog,
		Mounted:      true,
		SettledOpen:  false,
		InFlight:     st.active,
		Duration:     st.dur,
		KeyboardRun:  st.byKeyboard,
		ReduceMotion: false,
	})
}

type drawerFocusStore struct {
	bottomWasOpen         bool
	bottomWasSettled      bool
	bottomPendingKbd      bool
	bottomPendingToggle   bool
	bottomPendingCloseKbd bool
	bottomOpenedByKbd     bool
	bottomRestoreEligible bool
	bottomWantFocusIn     bool
	bottomWantRestoreTrig bool

	sbWasOpen         bool
	sbPendingKbd      bool
	sbOpenedByKbd     bool
	sbWantRestoreTrig bool
}

var (
	drawerFocusMu     sync.Mutex
	drawerFocusStores = map[*desktop]*drawerFocusStore{}
)

func (s *desktop) drawerFocus() *drawerFocusStore {
	drawerFocusMu.Lock()
	defer drawerFocusMu.Unlock()
	st := drawerFocusStores[s]
	if st == nil {
		st = &drawerFocusStore{}
		drawerFocusStores[s] = st
	}
	return st
}

func (s *desktop) markBottomDrawerTriggered(byKeyboard, fromToggleBtn bool) {
	st := s.drawerFocus()
	st.bottomPendingKbd = byKeyboard
	st.bottomPendingToggle = fromToggleBtn
}

func (s *desktop) markBottomDrawerClosedByKeyboard(byKeyboard bool) {
	if !byKeyboard {
		return
	}
	st := s.drawerFocus()
	st.bottomPendingCloseKbd = true
}

func (s *desktop) syncBottomDrawerOpenState(isOpen bool) bool {
	st := s.drawerFocus()
	if isOpen && !st.bottomWasOpen {
		st.bottomWasOpen = true
		st.bottomOpenedByKbd = st.bottomPendingKbd
		st.bottomRestoreEligible = st.bottomPendingKbd && st.bottomPendingToggle
		if st.bottomOpenedByKbd {
			st.bottomWantFocusIn = true
		}
		st.bottomWantRestoreTrig = false
		st.bottomPendingKbd = false
		st.bottomPendingToggle = false
		st.bottomPendingCloseKbd = false
		return st.bottomOpenedByKbd
	}
	if !isOpen && st.bottomWasOpen {
		st.bottomWasOpen = false
		if st.bottomRestoreEligible || st.bottomPendingCloseKbd {
			st.bottomWantRestoreTrig = true
		}
		st.bottomOpenedByKbd = false
		st.bottomRestoreEligible = false
		st.bottomWantFocusIn = false
		st.bottomPendingKbd = false
		st.bottomPendingToggle = false
		st.bottomPendingCloseKbd = false
		return false
	}
	return st.bottomOpenedByKbd
}

func (s *desktop) consumeBottomDrawerFocusInside(el ui.Element) {
	st := s.drawerFocus()
	if st.bottomWantFocusIn {
		st.bottomWantFocusIn = false
		el.Focus()
	}
}

// syncBottomDrawerSettledState re-arms keyboard focus once when the bottom drawer
// hands off from the composited sheet into SplitVerticalPercent so keyboard focus
// survives the container handoff cleanly.
func (s *desktop) syncBottomDrawerSettledState(settledOpen bool) {
	st := s.drawerFocus()
	if settledOpen && !st.bottomWasSettled {
		st.bottomWasSettled = true
		if st.bottomOpenedByKbd {
			st.bottomWantFocusIn = true
		}
		return
	}
	if !settledOpen {
		st.bottomWasSettled = false
	}
}

func (s *desktop) consumeBottomDrawerRestoreTrigger(el ui.Element) {
	st := s.drawerFocus()
	if st.bottomWantRestoreTrig {
		st.bottomWantRestoreTrig = false
		el.Focus()
	}
}

func (s *desktop) markNarrowSidebarTriggered(byKeyboard bool) {
	st := s.drawerFocus()
	st.sbPendingKbd = byKeyboard
}

func (s *desktop) syncNarrowSidebarOpenState(isOpen bool) bool {
	st := s.drawerFocus()
	if isOpen && !st.sbWasOpen {
		st.sbWasOpen = true
		st.sbOpenedByKbd = st.sbPendingKbd
		st.sbPendingKbd = false
		st.sbWantRestoreTrig = false
		return st.sbOpenedByKbd
	}
	if !isOpen && st.sbWasOpen {
		st.sbWasOpen = false
		if st.sbOpenedByKbd || st.sbPendingKbd {
			st.sbWantRestoreTrig = true
		}
		st.sbOpenedByKbd = false
		st.sbPendingKbd = false
		return false
	}
	return st.sbOpenedByKbd
}

func (s *desktop) consumeNarrowSidebarRestoreTrigger(el ui.Element) {
	st := s.drawerFocus()
	if st.sbWantRestoreTrig {
		st.sbWantRestoreTrig = false
		el.Focus()
	}
}

// modalA11ySnapshot exposes modal/dialog transition properties to Section 5 audit tests.
type modalA11ySnapshot struct {
	Key             string
	Duration        time.Duration
	HasDisplacement bool
	ReduceMotion    bool
}

func emitModalA11ySnapshot(key string, tr ui.ElementTransition, reduceMotion bool) {
	if testModalA11yObserver == nil {
		return
	}
	hasDisp := tr.Position || tr.Width || tr.Height
	if tr.Enter != nil && (tr.Enter.X != 0 || tr.Enter.Y != 0 || (tr.Enter.Scale != 0 && tr.Enter.Scale != 1)) {
		hasDisp = true
	}
	if tr.Exit != nil && (tr.Exit.X != 0 || tr.Exit.Y != 0 || (tr.Exit.Scale != 0 && tr.Exit.Scale != 1)) {
		hasDisp = true
	}
	testModalA11yObserver(key, modalA11ySnapshot{
		Key:             key,
		Duration:        tr.Duration,
		HasDisplacement: hasDisp,
		ReduceMotion:    reduceMotion,
	})
}

// liquidModalPanelTransition returns motion.Modal() normally, or a 150ms pure opacity
// fade with zero scale/Y displacement under ReduceMotion (spec §5).
func liquidModalPanelTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return ui.ElementTransition{Duration: -1}
	}
	if reduceMotion {
		return reduceMotionFadeTransition()
	}
	return motion.Modal()
}

// quotaSpinnerIcon renders a smoothly rotating LoaderCircle while active and
// switches cleanly back to a static idleIcon (0 FPS) once settled.
func (s *desktop) quotaSpinnerIcon(c *ui.Context, host ui.Element, key string, size float32, col ui.Color, active bool, idleIcon *ui.SVG, reduceMotion bool) {
	start := ui.Local(host, key+"-spin", func() *time.Time { t := time.Time{}; return &t })
	if !active {
		**start = time.Time{}
		ui.Icon(c, idleIcon).FontSize(size).TextColor(col).Shrink(0)
		return
	}
	ic := ui.Icon(c, kubai.LoaderCircle()).FontSize(size).TextColor(col).Shrink(0)
	if reduceMotion || s.themeWave.active {
		return
	}
	now := c.Now()
	if (**start).IsZero() {
		**start = now
	}
	elapsedMs := float64(now.Sub(**start).Milliseconds())
	if elapsedMs < 0 {
		elapsedMs = 0
	}
	angle := float32(math.Mod(elapsedMs, 900.0) / 900.0 * 360.0)
	ic.Rotate(angle)
	c.AnimationFrame()
}

// quotaQueryShimmerBarOn renders a compact 3px indeterminate sweeping accent bar
// wrapped in a smooth height disclosure while a provider quota query is in flight.
// Runs paint-only at 30 FPS while active and settles strictly to 0 FPS when done.
func (s *desktop) quotaQueryShimmerBarOn(c *ui.Context, host ui.Element, p palette, key string, active, reduceMotion bool, topPad, bottomPad float32) {
	start := ui.Local(host, key+"-shimmer-start", func() *time.Time { t := time.Time{}; return &t })
	if active {
		if (**start).IsZero() {
			**start = c.Now()
		}
	} else {
		**start = time.Time{}
	}
	s.animatedDisclosureOn(c, host, key+"-shimmer-fold", active, reduceMotion, func() {
		wrap := ui.Box(c).FillWidth().Padding(topPad, 0, bottomPad, 0).Shrink(0)
		wrap.Children(func() {
			track := ui.Box(c.Key(key + "-shimmer-track")).FillWidth().Height(3).Shrink(0)
			startAt := **start
			isActive := active
			rm := reduceMotion || s.themeWave.active
			accent := p.Accent
			trackCol := p.Accent.Alpha(0.14)
			if p.Dark {
				trackCol = p.Accent.Alpha(0.18)
			}
			track.Draw(func(pt *ui.Painter, r ui.Rect) {
				if r.W <= 1 || r.H <= 0.5 {
					return
				}
				rad := r.H / 2
				pt.Fill(r, trackCol, rad)
				if rm {
					bw := r.W * 0.44
					pt.Fill(ui.Rect{X: r.X + (r.W-bw)*0.5, Y: r.Y, W: bw, H: r.H}, accent.Alpha(0.55), rad)
					return
				}
				if !isActive {
					return
				}
				elapsedMs := float64(pt.Now().Sub(startAt).Milliseconds())
				if elapsedMs < 0 {
					elapsedMs = 0
				}
				u := float32(math.Mod(elapsedMs, 1150.0) / 1150.0)
				eased := u * u * (3 - 2*u)
				barW := max(r.W*0.36, 28)
				rawX := r.X - barW + (r.W+barW)*eased
				x0 := max(rawX, r.X)
				x1 := min(rawX+barW, r.X+r.W)
				if x1 > x0+0.5 {
					pt.Fill(ui.Rect{X: x0, Y: r.Y, W: x1 - x0, H: r.H}, accent.Alpha(0.88), rad)
				}
				pt.AnimationFrameRate(30)
			})
		})
	})
}

type quotaRevealLocal struct {
	hadBuckets bool
	wasProbing bool
	revealAt   time.Time
}

// trackQuotaReveal observes per-runtime bucket arrival (!hadBuckets -> hasBuckets)
// and probe completion (wasProbing -> !probing && hasBuckets) on host using the
// deterministic UI clock c.Now(), returning:
//   - enterAt: timestamp passed to animatedFluidFuelBar / cockpitArcGauge so gauges
//     sweep smoothly from 0% when quota arrives or refreshes
//   - revealProg: 0..1 ease-out entrance progress for fading/gliding newly arrived
//     quota content into place (settles cleanly to 1.0 at 0 FPS).
func (s *desktop) trackQuotaReveal(
	c *ui.Context,
	host ui.Element,
	key string,
	hasBuckets, probing, reduceMotion bool,
	fallbackEnterAt time.Time,
) (time.Time, float32) {
	st := ui.Local(host, key, func() *quotaRevealLocal {
		return &quotaRevealLocal{
			hadBuckets: hasBuckets,
			wasProbing: probing,
		}
	})
	now := c.Now()
	justArrived := !(*st).hadBuckets && hasBuckets
	justFinishedProbe := (*st).wasProbing && !probing && hasBuckets
	if justArrived || justFinishedProbe {
		if !reduceMotion && !s.themeWave.active {
			(*st).revealAt = now
		}
	}
	(*st).hadBuckets = hasBuckets
	(*st).wasProbing = probing

	if reduceMotion || s.themeWave.active {
		return time.Time{}, 1
	}

	enterAt := fallbackEnterAt
	if !(*st).revealAt.IsZero() && (*st).revealAt.After(enterAt) {
		enterAt = (*st).revealAt
	}

	revealProg := float32(1)
	if !(*st).revealAt.IsZero() {
		elapsed := now.Sub((*st).revealAt)
		if elapsed < 0 {
			revealProg = 0
			c.AnimationFrame()
		} else if elapsed < quotaRevealDur {
			frac := clamp01(float32(elapsed) / float32(quotaRevealDur))
			inv := 1 - frac
			revealProg = 1 - inv*inv*inv
			c.AnimationFrame()
		}
	}
	return enterAt, revealProg
}

// quotaCardEnterTransition returns a refined entrance transition for dynamically
// appearing quota cards and chips (skipped under ReduceMotion / theme wave).
func (s *desktop) quotaCardEnterTransition(reduceMotion bool) ui.ElementTransition {
	if reduceMotion || s.themeWave.active {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Enter: &ui.Motion{
			Opacity: 0,
			Scale:   0.975,
			Y:       6,
		},
		Duration: 260 * time.Millisecond,
		Ease:     disclosureOpenEase,
	}
}

// withEnterMotion clones base and attaches a smooth mount-entrance motion unless
// ReduceMotion or a theme wave is active.
func (s *desktop) withEnterMotion(base ui.ElementTransition, reduceMotion bool, enter ui.Motion) ui.ElementTransition {
	if reduceMotion || s.themeWave.active || base.Duration < 0 {
		return base
	}
	t := base
	if t.Duration == 0 {
		t.Duration = 220 * time.Millisecond
	}
	if t.Ease == nil {
		t.Ease = disclosureOpenEase
	}
	m := enter
	t.Enter = &m
	return t
}

// settingsStatusLabel returns a localized short status string for querying states.
func (s *desktop) queryingQuotaLabel() string {
	if s.isZH() {
		return "正在查询配额…"
	}
	return "Checking quota…"
}

func (s *desktop) queryingShortLabel() string {
	if s.isZH() {
		return "查询中…"
	}
	return "Checking…"
}
