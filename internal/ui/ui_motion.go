package ui

import (
	"math"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo/style"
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
	// with fast-attack ease-out so pointer sweeps stay tightly glued to the cursor).
	menuPanelOpenDur      = 240 * time.Millisecond
	menuPanelCloseDur     = 175 * time.Millisecond
	menuStaggerBaseDelay  = 65 * time.Millisecond
	menuStaggerStep       = 25 * time.Millisecond
	menuStaggerItemDur    = 110 * time.Millisecond
	menuStaggerMaxItems   = 8
	menuHighlightGlideDur = 130 * time.Millisecond
	menuHighlightKeyDur   = 100 * time.Millisecond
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

var (
	disclosureOpenEase     = ui.CubicBezier(0.22, 1.0, 0.36, 1.0)
	menuHighlightGlideEase = func(t float32) float32 {
		d := 1 - clamp01(t)
		return 1 - d*d
	}
)

// testElasticPillObserver is nil in production and hooked only by unit tests
// to inspect live pill geometry, stretch, compression, and settle state per frame.
var testElasticPillObserver func(key string, snap elasticPillSnapshot)

// test*Observer hooks are nil in production and attached only by unit tests to
// inspect continuity curves, stagger timing, reflow routing, and a11y invariants.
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

// reduceMotion reports whether reduced motion is enabled by either OS preferences
// or the app preference signal (tracked).
func (s *desktop) reduceMotion() bool {
	return s.reduceMotionIn(s.currentViewCtx())
}

func (s *desktop) reduceMotionIn(c *ui.Context) bool {
	return (c != nil && c.Preferences().ReduceMotion) || s.rxInit().reduceMotion.Get()
}

// reduceMotionPeek reads reduced-motion state without subscribing to reactive signals
// (for Draw callbacks, handlers, and Watch apply functions).
func (s *desktop) reduceMotionPeek() bool {
	return ui.Untrack(s.reduceMotion)
}

func (s *desktop) themeWaveActive() bool {
	return s.rxInit().themeWaveActive.Get() || s.themeWave.active
}

func (s *desktop) themeWaveActivePeek() bool {
	return s.rxInit().themeWaveActive.Peek() || s.themeWave.active
}

// transitionMeta records duration and displacement metadata for cached preset
// style.Attr transition bundles so a11y and continuity tests can inspect them.
type transitionMeta struct {
	Duration        time.Duration
	ExitDuration    time.Duration
	Position        bool
	HasDisplacement bool
}

var (
	instantTransitionAttr = style.Of(
		ui.Animate(nil),
		style.Enter(),
		style.Exit(),
	)

	reduceMotionFadeAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: reduceMotionFadeDur, Ease: ui.EaseOut},
			ExitDuration: reduceMotionFadeDur,
			ExitEase:     ui.EaseOut,
			Opacity:      true,
		}),
		style.Enter(style.Opacity(0)),
		style.Exit(style.Opacity(0)),
	)

	panelCornerTopAttr    = buildPanelCornerOpenAttr(motion.Top, false)
	panelCornerBottomAttr = buildPanelCornerOpenAttr(motion.Bottom, false)
	panelCornerLeftAttr   = buildPanelCornerOpenAttr(motion.Left, false)
	panelCornerRightAttr  = buildPanelCornerOpenAttr(motion.Right, false)
	upwardPopupAttr       = buildPanelCornerOpenAttr(motion.Top, true)

	menuRowReflowRMAttr = ui.Animate(&ui.Transition{
		Animation: ui.Animation{Duration: reduceMotionFadeDur, Ease: ui.EaseOut},
		Colors:    true,
	})
	menuRowReflowAttr = ui.Animate(&ui.Transition{
		Animation: ui.Animation{Duration: menuRowReflowDur, Ease: ui.EaseInOut},
		Position:  true,
		Colors:    true,
	})

	overlayFadeAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 160 * time.Millisecond, Ease: ui.EaseOut},
			ExitDuration: 120 * time.Millisecond,
			ExitEase:     ui.EaseIn,
			Opacity:      true,
		}),
		style.Enter(style.Opacity(0)),
		style.Exit(style.Opacity(0)),
	)

	liquidModalPanelAttr = motion.Modal()

	searchModalSurfacePtrAttr = buildSearchModalSurfaceAttr(searchModalOpenDur)
	searchModalSurfaceKbdAttr = buildSearchModalSurfaceAttr(searchModalKeyOpenDur)

	searchResultRowRMAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: reduceMotionFadeDur, Ease: ui.EaseOut},
			ExitDuration: reduceMotionFadeDur,
			ExitEase:     ui.EaseOut,
			Colors:       true,
			Opacity:      true,
		}),
		style.Enter(style.Opacity(0)),
		style.Exit(style.Opacity(0)),
	)
	searchResultRowAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: searchRowSlideDur, Ease: ui.EaseInOut},
			ExitDuration: searchRowExitDur,
			ExitEase:     ui.EaseOut,
			Position:     true,
			Colors:       true,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Y(-4)),
		style.Exit(style.Opacity(0), style.Scale(0.98)),
	)

	searchGroupHeaderAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: searchRowSlideDur, Ease: ui.EaseInOut},
			ExitDuration: searchRowExitDur,
			ExitEase:     ui.EaseOut,
			Position:     true,
			Colors:       true,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Y(-3)),
		style.Exit(style.Opacity(0)),
	)

	searchControlSwapAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: searchControlSwapDur, Ease: motion.SoftEase},
			ExitDuration: 100 * time.Millisecond,
			ExitEase:     ui.EaseOut,
		}),
		style.Enter(style.Opacity(0), style.X(6), style.Scale(0.92)),
		style.Exit(style.Opacity(0), style.X(4), style.Scale(0.92)),
	)

	searchEmptyStateAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 180 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 90 * time.Millisecond,
			ExitEase:     ui.EaseOut,
		}),
		style.Enter(style.Opacity(0), style.Y(4)),
		style.Exit(style.Opacity(0)),
	)

	searchBarRevealAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 200 * time.Millisecond, Ease: motion.SoftEase},
			ExitDuration: 140 * time.Millisecond,
			ExitEase:     ui.EaseInOut,
		}),
		style.Enter(style.Opacity(0), style.Y(-6)),
		style.Exit(style.Opacity(0), style.Y(-4)),
	)

	cardExpandPtrAttr = buildCardExpandAttr(cardExpandDur)
	cardExpandKbdAttr = buildCardExpandAttr(cardExpandKeyDur)

	drawerRevealTopPtrAttr    = buildDrawerRevealAttr(motion.Top, drawerOpenDur)
	drawerRevealTopKbdAttr    = buildDrawerRevealAttr(motion.Top, drawerKeyOpenDur)
	drawerRevealBottomPtrAttr = buildDrawerRevealAttr(motion.Bottom, drawerOpenDur)
	drawerRevealBottomKbdAttr = buildDrawerRevealAttr(motion.Bottom, drawerKeyOpenDur)
	drawerRevealLeftPtrAttr   = buildDrawerRevealAttr(motion.Left, drawerOpenDur)
	drawerRevealLeftKbdAttr   = buildDrawerRevealAttr(motion.Left, drawerKeyOpenDur)
	drawerRevealRightPtrAttr  = buildDrawerRevealAttr(motion.Right, drawerOpenDur)
	drawerRevealRightKbdAttr  = buildDrawerRevealAttr(motion.Right, drawerKeyOpenDur)

	gridReflowTransitionAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: gridReflowSameRowDur, Ease: ui.EaseInOut},
			ExitDuration: searchRowExitDur,
			ExitEase:     ui.EaseOut,
			Position:     true,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Scale(0.97)),
		style.Exit(style.Opacity(0), style.Scale(0.97)),
	)

	quotaCardEnterAttr = style.Of(
		ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 260 * time.Millisecond, Ease: disclosureOpenEase},
		}),
		style.Enter(style.Opacity(0), style.Scale(0.975), style.Y(6)),
	)

	transitionMetaMap = map[style.Attr]transitionMeta{
		instantTransitionAttr:     {Duration: -1, ExitDuration: -1, Position: false, HasDisplacement: false},
		reduceMotionFadeAttr:      {Duration: reduceMotionFadeDur, ExitDuration: reduceMotionFadeDur, Position: false, HasDisplacement: false},
		panelCornerTopAttr:        {Duration: menuPanelOpenDur, ExitDuration: menuPanelCloseDur, HasDisplacement: true},
		panelCornerBottomAttr:     {Duration: menuPanelOpenDur, ExitDuration: menuPanelCloseDur, HasDisplacement: true},
		panelCornerLeftAttr:       {Duration: menuPanelOpenDur, ExitDuration: menuPanelCloseDur, HasDisplacement: true},
		panelCornerRightAttr:      {Duration: menuPanelOpenDur, ExitDuration: menuPanelCloseDur, HasDisplacement: true},
		upwardPopupAttr:           {Duration: menuPanelOpenDur, ExitDuration: menuPanelCloseDur, Position: true, HasDisplacement: true},
		menuRowReflowRMAttr:       {Duration: reduceMotionFadeDur, ExitDuration: reduceMotionFadeDur, Position: false, HasDisplacement: false},
		menuRowReflowAttr:         {Duration: menuRowReflowDur, ExitDuration: menuRowReflowDur, Position: true, HasDisplacement: true},
		overlayFadeAttr:           {Duration: 160 * time.Millisecond, ExitDuration: 120 * time.Millisecond, HasDisplacement: false},
		liquidModalPanelAttr:      {Duration: 220 * time.Millisecond, ExitDuration: 120 * time.Millisecond, HasDisplacement: true},
		settingsModalPanelAttr:    {Duration: 180 * time.Millisecond, ExitDuration: 130 * time.Millisecond, Position: true, HasDisplacement: true},
		searchModalSurfacePtrAttr: {Duration: searchModalOpenDur, ExitDuration: searchModalCloseDur, Position: true, HasDisplacement: true},
		searchModalSurfaceKbdAttr: {Duration: searchModalKeyOpenDur, ExitDuration: searchModalCloseDur, Position: true, HasDisplacement: true},
		searchResultRowRMAttr:     {Duration: reduceMotionFadeDur, ExitDuration: reduceMotionFadeDur, Position: false, HasDisplacement: false},
		searchResultRowAttr:       {Duration: searchRowSlideDur, ExitDuration: searchRowExitDur, Position: true, HasDisplacement: true},
		searchGroupHeaderAttr:     {Duration: searchRowSlideDur, ExitDuration: searchRowExitDur, Position: true, HasDisplacement: true},
		searchControlSwapAttr:     {Duration: searchControlSwapDur, ExitDuration: 100 * time.Millisecond, HasDisplacement: true},
		searchEmptyStateAttr:      {Duration: 180 * time.Millisecond, ExitDuration: 90 * time.Millisecond, HasDisplacement: true},
		searchBarRevealAttr:       {Duration: 200 * time.Millisecond, ExitDuration: 140 * time.Millisecond, HasDisplacement: true},
		cardExpandPtrAttr:         {Duration: cardExpandDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		cardExpandKbdAttr:         {Duration: cardExpandKeyDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealTopPtrAttr:    {Duration: drawerOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealTopKbdAttr:    {Duration: drawerKeyOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealBottomPtrAttr: {Duration: drawerOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealBottomKbdAttr: {Duration: drawerKeyOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealLeftPtrAttr:   {Duration: drawerOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealLeftKbdAttr:   {Duration: drawerKeyOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealRightPtrAttr:  {Duration: drawerOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		drawerRevealRightKbdAttr:  {Duration: drawerKeyOpenDur, ExitDuration: drawerCloseDur, HasDisplacement: true},
		gridReflowTransitionAttr:  {Duration: gridReflowSameRowDur, ExitDuration: searchRowExitDur, Position: true, HasDisplacement: true},
		quotaCardEnterAttr:        {Duration: 260 * time.Millisecond, HasDisplacement: true},
	}
)

func buildPanelCornerOpenAttr(dir motion.Side, withPosition bool) style.Attr {
	var enterOffset, exitOffset style.Attr
	switch dir {
	case motion.Top:
		enterOffset = style.Y(7)
		exitOffset = style.Y(5)
	case motion.Left:
		enterOffset = style.X(7)
		exitOffset = style.X(5)
	case motion.Right:
		enterOffset = style.X(-7)
		exitOffset = style.X(-5)
	default: // motion.Bottom
		enterOffset = style.Y(-7)
		exitOffset = style.Y(-5)
	}
	tr := &ui.Transition{
		Animation:    ui.Animation{Duration: menuPanelOpenDur, Ease: motion.SoftEase},
		ExitDuration: menuPanelCloseDur,
		ExitEase:     ui.EaseInOut,
		Flip:         true,
	}
	if withPosition {
		tr.Position = true
		tr.Opacity = true
		tr.Pose = true
	}
	return style.Of(
		ui.Animate(tr),
		style.Enter(style.Opacity(0), enterOffset),
		style.Exit(style.Opacity(0), exitOffset),
	)
}

func buildSearchModalSurfaceAttr(dur time.Duration) style.Attr {
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: dur, Ease: motion.SoftEase},
			ExitDuration: searchModalCloseDur,
			ExitEase:     ui.EaseInOut,
			Position:     true,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Y(-10), style.Scale(0.975)),
		style.Exit(style.Opacity(0), style.Y(-6), style.Scale(0.985)),
	)
}

func buildCardExpandAttr(dur time.Duration) style.Attr {
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: dur, Ease: motion.SoftEase},
			ExitDuration: drawerCloseDur,
			ExitEase:     ui.EaseInOut,
		}),
		style.Enter(style.Opacity(0), style.Scale(0.96), style.Y(6)),
		style.Exit(style.Opacity(0), style.Scale(0.97), style.Y(4)),
	)
}

func buildDrawerRevealAttr(from motion.Side, dur time.Duration) style.Attr {
	var pos style.Attr
	switch from {
	case motion.Right:
		pos = style.TranslatePercent(100, 0)
	case motion.Left:
		pos = style.TranslatePercent(-100, 0)
	case motion.Top:
		pos = style.TranslatePercent(0, -100)
	default: // motion.Bottom
		pos = style.TranslatePercent(0, 100)
	}
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: dur, Ease: motion.SoftEase},
			ExitDuration: drawerCloseDur,
			ExitEase:     motion.SoftEase,
		}),
		style.Enter(pos),
		style.Exit(pos),
	)
}

func lookupTransitionMeta(tr style.Attr, reduceMotion bool) transitionMeta {
	if m, ok := transitionMetaMap[tr]; ok {
		return m
	}
	if tr == (style.Attr{}) {
		return transitionMeta{Duration: -1, ExitDuration: -1}
	}
	if reduceMotion {
		return transitionMeta{
			Duration:        reduceMotionFadeDur,
			ExitDuration:    reduceMotionFadeDur,
			HasDisplacement: false,
		}
	}
	return transitionMeta{
		Duration:        180 * time.Millisecond,
		ExitDuration:    130 * time.Millisecond,
		HasDisplacement: true,
	}
}

func transitionDuration(tr style.Attr, reduceMotion bool) time.Duration {
	return lookupTransitionMeta(tr, reduceMotion).Duration
}

// reduceMotionFadeTransition returns a 150ms pure opacity fade with zero displacement
// or scaling, used for enter/exit surfaces when ReduceMotion is enabled.
func reduceMotionFadeTransition() style.Attr {
	return reduceMotionFadeAttr
}

// panelCornerOpenTransition returns a crisp directional glide + opacity transition for
// desktop menus, popovers, and inline pickers (spec §2f & §3: 240ms SoftEase; under
// ReduceMotion falls back to a 150ms pure opacity fade). Uses pure translation + opacity
// (no Scale) so mygo's TranslationFolder keeps nested scroll/list clips on the GPU fast
// path instead of triggering per-frame CPU clip-mask rasterization.
func panelCornerOpenTransition(dir motion.Side, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	switch dir {
	case motion.Top:
		return panelCornerTopAttr
	case motion.Left:
		return panelCornerLeftAttr
	case motion.Right:
		return panelCornerRightAttr
	default:
		return panelCornerBottomAttr
	}
}

func (s *desktop) upwardPopupTransition() style.Attr {
	if s.themeWaveActive() {
		return instantTransitionAttr
	}
	if s.reduceMotion() {
		return reduceMotionFadeAttr
	}
	return upwardPopupAttr
}

// menuRowReflowTransition animates sibling menu/picker rows smoothly into their new
// vertical slots when items are filtered, pinned, inserted, or removed (no jump).
func menuRowReflowTransition(p palette, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return menuRowReflowRMAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return menuRowReflowAttr
}

// overlayFadeTransition animates modal and sheet backdrops with a smooth opacity fade,
// falling back to a 150ms pure fade under ReduceMotion.
func overlayFadeTransition(p palette, reduceMotion bool) style.Attr {
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return overlayFadeAttr
}

// liquidModalPanelTransition returns motion.Modal() normally, or a 150ms pure opacity
// fade with zero scale/Y displacement under ReduceMotion (spec §5).
func liquidModalPanelTransition(p palette, reduceMotion bool) style.Attr {
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return liquidModalPanelAttr
}

// searchModalScrimTransition animates the scrim behind search overlays (command palette,
// Spotlight project picker), preserving a 150ms pure opacity fade under ReduceMotion.
func searchModalScrimTransition(p palette, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return overlayFadeAttr
}

// searchModalSurfaceTransition animates the command palette / project picker card into
// the top-center search slot along motion.SoftEase (shorter on keyboard triggers). Under
// ReduceMotion, displacement and scale are removed in favor of a 150ms pure opacity fade.
func searchModalSurfaceTransition(p palette, reduceMotion, instant, byKeyboard bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	if byKeyboard {
		return searchModalSurfaceKbdAttr
	}
	return searchModalSurfacePtrAttr
}

// searchResultRowTransition moves matched rows smoothly from their previous coordinates into
// filtered result slots (180ms EaseInOut, GPU transform Position) while fading out non-matching
// rows within the first ~35% (65ms). Under ReduceMotion, only a 150ms pure opacity fade runs.
func searchResultRowTransition(p palette, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return searchResultRowRMAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return searchResultRowAttr
}

// searchGroupHeaderTransition keeps section headings aligned with filtering rows via Position
// glide and fast exit fade, falling back to a 150ms opacity fade under ReduceMotion.
func searchGroupHeaderTransition(p palette, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return searchResultRowRMAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return searchGroupHeaderAttr
}

// searchControlSwapTransition slides in/out inline clear/cancel buttons and hotkey hints at the
// trailing edge of a search input, or fades smoothly over 150ms under ReduceMotion.
func searchControlSwapTransition(p palette, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return searchControlSwapAttr
}

// searchEmptyStateTransition fades empty search results smoothly in/out when filtering empties
// or repopulates a list.
func searchEmptyStateTransition(p palette, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return searchEmptyStateAttr
}

// searchBarRevealTransition smoothly reveals a search panel or inline search header.
func searchBarRevealTransition(p palette, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if p.InstantTransition {
		return instantTransitionAttr
	}
	return searchBarRevealAttr
}

// sharedPaneTransition builds a GPU transform-only Magic-Move transition
// (Match + Fly + ScaleContent) for shared icons/containers navigating between a
// list row and its detail header. Disabled under ReduceMotion or instant frames.
func sharedPaneTransition(matchKey any, reduceMotion, instant, byKeyboard bool) style.Attr {
	if matchKey == nil || reduceMotion || instant {
		return instantTransitionAttr
	}
	dur := paneNavDur
	if byKeyboard {
		dur = paneNavKeyDur
	}
	return ui.Animate(&ui.Transition{
		Animation:    ui.Animation{Duration: dur, Ease: motion.SoftEase},
		Match:        matchKey,
		Fly:          true,
		ScaleContent: true,
	})
}

// sharedNavElementTransition is an alias for sharedPaneTransition preserved for
// workspace navigation callers.
func sharedNavElementTransition(matchKey any, reduceMotion, instant, byKeyboard bool) style.Attr {
	return sharedPaneTransition(matchKey, reduceMotion, instant, byKeyboard)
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
	el.Style(ui.Animate(&ui.Transition{
		Animation: ui.Animation{Duration: dur, Ease: motion.SoftEase},
		Match:     matchKey,
		Fly:       true,
	})).ContentTransition(ui.ContentTransition{
		Morph:     true,
		Animation: ui.Animation{Duration: dur, Ease: motion.SoftEase},
	})
	return el
}

// cardExpandTransition returns a soft card-expansion enter/exit transition (shorter on
// keyboard triggers; 150ms pure opacity fade under ReduceMotion).
func cardExpandTransition(reduceMotion, instant, byKeyboard bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	if byKeyboard {
		return cardExpandKbdAttr
	}
	return cardExpandPtrAttr
}

// drawerRevealTransition returns a composited opaque edge-slide transition for drawers
// (shorter on keyboard triggers; 150ms pure opacity fade under ReduceMotion).
func drawerRevealTransition(from motion.Side, reduceMotion, instant, byKeyboard bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	switch from {
	case motion.Top:
		if byKeyboard {
			return drawerRevealTopKbdAttr
		}
		return drawerRevealTopPtrAttr
	case motion.Left:
		if byKeyboard {
			return drawerRevealLeftKbdAttr
		}
		return drawerRevealLeftPtrAttr
	case motion.Right:
		if byKeyboard {
			return drawerRevealRightKbdAttr
		}
		return drawerRevealRightPtrAttr
	default:
		if byKeyboard {
			return drawerRevealBottomKbdAttr
		}
		return drawerRevealBottomPtrAttr
	}
}

// kanbanCardTransition configures cross-column flight (Match+Fly) and same-column
// sibling reflow (Position) for task board cards. Under ReduceMotion, falls back to
// a 150ms pure opacity fade; under window resize / instant frames, snaps immediately.
func kanbanCardTransition(matchKey any, reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	return style.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: kanbanCardMoveDur, Ease: motion.SoftEase},
			ExitDuration: kanbanCardExitDur,
			ExitEase:     ui.EaseOut,
			Match:        matchKey,
			Fly:          true,
			ScaleContent: true,
			Position:     true,
			Opacity:      true,
			Pose:         true,
		}),
		style.Enter(style.Opacity(0), style.Y(-6), style.Scale(0.98)),
		style.Exit(style.Opacity(0), style.Scale(0.96)),
	)
}

// gridReflowTransition configures smooth GPU position reflow and enter/exit fades for
// regular grid cards, falling back to a 150ms pure opacity fade under ReduceMotion.
func gridReflowTransition(reduceMotion, instant bool) style.Attr {
	if instant {
		return instantTransitionAttr
	}
	if reduceMotion {
		return reduceMotionFadeAttr
	}
	return gridReflowTransitionAttr
}

// quotaCardEnterTransition returns a refined entrance transition for dynamically
// appearing quota cards and chips (skipped under ReduceMotion / theme wave).
func (s *desktop) quotaCardEnterTransition(reduceMotion bool) style.Attr {
	if reduceMotion || s.themeWaveActive() {
		return instantTransitionAttr
	}
	return quotaCardEnterAttr
}

// withEnterMotion composes base with a smooth mount-entrance motion unless
// ReduceMotion, a theme wave, or instant transitions are active.
func (s *desktop) withEnterMotion(base style.Attr, reduceMotion bool, enter ...style.Attr) style.Attr {
	if reduceMotion || s.themeWaveActive() || base == instantTransitionAttr || len(enter) == 0 {
		return base
	}
	return style.Of(
		base,
		ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 220 * time.Millisecond, Ease: disclosureOpenEase},
		}),
		style.Enter(enter...),
	)
}

// --- Shared Elastic Pill (Fine-Grained MyGo 1.0 Reactive) ---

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

func computeElasticPillSqueeze(st *elasticPillState, opts elasticPillOpts, animS, animE, animNat float32, inFlight bool) float32 {
	if !inFlight || opts.MaxCrossSqueeze <= 0 || st.travelDist <= 0 {
		return 0
	}
	if animE < animS {
		animS, animE = animE, animS
	}
	excess := max(float32(0), (animE-animS)-animNat)
	if excess <= 0.25 {
		return 0
	}
	refStretch := max(float32(14), st.travelDist*0.38)
	return opts.MaxCrossSqueeze * clamp01(excess/refStretch)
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

// paintElasticPillFallbackReactive paints the resting indicator on the active item ONLY
// during mount frame 0 before track.LayoutBounds() is available, preventing any 1-frame
// flash. Reads zero signals inside Draw by syncing state via ui.Effect.
func paintElasticPillFallbackReactive(
	item ui.Element,
	active func() bool,
	glideActive func() bool,
	inset float32,
	paint func(pt *ui.Painter, r ui.Rect, alpha float32),
) {
	if paint == nil {
		return
	}
	var isActive, isGlide, initialized bool
	ui.Effect(func() {
		a := active == nil || active()
		g := glideActive != nil && glideActive()
		if !initialized {
			isActive = a
			isGlide = g
			initialized = true
			return
		}
		if a != isActive || g != isGlide {
			isActive = a
			isGlide = g
			item.Repaint()
		}
	})
	item.Draw(func(pt *ui.Painter, r ui.Rect) {
		if !isActive || isGlide {
			return
		}
		pr := r
		if inset > 0 {
			pr = ui.Rect{X: r.X, Y: r.Y + r.H - inset, W: r.W, H: inset}
		}
		paint(pt, pr, 1)
	})
}

// attachElasticPillReactive coordinates a single shared elastic selection capsule across
// tab or segmented-control items inside track using MyGo 1.0's ui.NewAnimated, ui.Watch,
// and ui.Effect. Coordinates are measured relative to track.LayoutBounds() so containers
// inside ScrollView never drift on scroll. track.Draw reads ONLY .Peek().
func attachElasticPillReactive(
	track ui.Element,
	key string,
	activeKey func() string,
	items []elasticPillItem,
	optsFn func() elasticPillOpts,
	glideActive *ui.Signal[bool],
	paint func(pt *ui.Painter, pillRect ui.Rect, alpha float32),
) {
	c := ui.Current()
	fadeAnim := ui.Animation{
		Duration:  reduceMotionFadeDur,
		Ease:      ui.EaseOut,
		NonMotion: true,
	}
	animS := ui.NewAnimated(0, fadeAnim)
	animE := ui.NewAnimated(0, fadeAnim)
	animNat := ui.NewAnimated(0, fadeAnim)
	animCP := ui.NewAnimated(0, fadeAnim)
	animCS := ui.NewAnimated(0, fadeAnim)
	animA := ui.NewAnimated(1, fadeAnim)

	st := &elasticPillState{}
	var curOpts elasticPillOpts
	if optsFn != nil {
		curOpts = ui.Untrack(optsFn)
	}
	syncRev := ui.NewSignal[uint64](0)

	jumpAll := func(sVal, eVal, natVal, cpVal, csVal, alphaVal float32) {
		animS.Jump(sVal)
		animE.Jump(eVal)
		animNat.Jump(natVal)
		animCP.Jump(cpVal)
		animCS.Jump(csVal)
		animA.Jump(alphaVal)
	}

	trackSize := track.Size()
	type elasticWatchKey struct {
		activeKey string
		size      ui.Size
		opts      elasticPillOpts
		osRM      bool
	}

	ui.Watch(func() elasticWatchKey {
		ak := ""
		if activeKey != nil {
			ak = activeKey()
		}
		sz := trackSize.Get()
		var opts elasticPillOpts
		if optsFn != nil {
			opts = optsFn()
		}
		osRM := c.Preferences().ReduceMotion
		return elasticWatchKey{activeKey: ak, size: sz, opts: opts, osRM: osRM}
	}, func(cur, _ elasticWatchKey) {
		opts := cur.opts
		opts.ReduceMotion = opts.ReduceMotion || cur.osRM
		curOpts = opts

		trackRect := track.LayoutBounds()
		hasTrack := trackRect.W > 1 && trackRect.H > 1

		anyFocusVisible := opts.KeyboardTriggered
		var activeEl, prevEl ui.Element
		var hasActiveEl, hasPrevEl bool
		for _, it := range items {
			if it.El.FocusVisible() {
				anyFocusVisible = true
			}
			if it.Key == cur.activeKey {
				activeEl = it.El
				hasActiveEl = true
			}
			if st.lastActiveKey != "" && st.lastActiveKey != cur.activeKey && it.Key == st.lastActiveKey {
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
			st.lastActiveKey = cur.activeKey
			st.tracked = false
			if glideActive != nil && glideActive.Peek() {
				glideActive.Set(false)
			}
			syncRev.Set(syncRev.Peek() + 1)
			return
		}
		targetR, ok := relRect(activeEl)
		if !ok {
			st.lastActiveKey = cur.activeKey
			st.tracked = false
			if glideActive != nil && glideActive.Peek() {
				glideActive.Set(false)
			}
			syncRev.Set(syncRev.Peek() + 1)
			return
		}

		tStart, tEnd, tCP, tCS := extractElasticPillCoords(targetR, opts)
		tLen := max(float32(0), tEnd-tStart)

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
				jumpAll(tStart, tEnd, tLen, tCP, tCS, 1)
				st.curStart = tStart
				st.curEnd = tEnd
				st.travelDist = 0
				st.tracked = true
				if opts.ReduceMotion && st.lastActiveKey != "" && st.lastActiveKey != cur.activeKey && !opts.Instant {
					animA.Jump(0)
					animA.Animate(1, fadeAnim)
				}
				st.lastActiveKey = cur.activeKey
				if glideActive != nil && !glideActive.Peek() {
					glideActive.Set(true)
				}
				syncRev.Set(syncRev.Peek() + 1)
				return
			}
		}

		trackResized := absF32(trackRect.W-st.lastTrackW) > 1.0 || absF32(trackRect.H-st.lastTrackH) > 1.0
		st.lastTrackW = trackRect.W
		st.lastTrackH = trackRect.H
		selectionChanged := cur.activeKey != st.lastActiveKey
		wasInFlight := st.lastSnap.InFlight

		switch {
		case opts.Instant || trackResized:
			// Static exemption: theme waves and window/breakpoint resizes snap cleanly with zero travel.
			jumpAll(tStart, tEnd, tLen, tCP, tCS, 1)
			st.curStart = tStart
			st.curEnd = tEnd
			st.lastActiveKey = cur.activeKey
			st.travelDist = 0

		case opts.ReduceMotion:
			// Section 5 ReduceMotion: zero displacement/scale, preserve state switch + 150ms fade.
			animS.Jump(tStart)
			animE.Jump(tEnd)
			animNat.Jump(tLen)
			animCP.Jump(tCP)
			animCS.Jump(tCS)
			st.curStart = tStart
			st.curEnd = tEnd
			st.travelDist = 0
			if selectionChanged {
				st.lastActiveKey = cur.activeKey
				animA.Jump(0)
				animA.Animate(1, fadeAnim)
			} else {
				animA.Animate(1, fadeAnim)
			}

		case !selectionChanged && !wasInFlight:
			// At rest on the same active tab: track micro layout shifts without wiggle.
			jumpAll(tStart, tEnd, tLen, tCP, tCS, 1)
			st.curStart = tStart
			st.curEnd = tEnd
			st.travelDist = 0

		default:
			if selectionChanged {
				curS, curE := animS.Peek(), animE.Peek()
				curCenter := (curS + curE) * 0.5
				targetCenter := (tStart + tEnd) * 0.5
				st.movingForward = targetCenter >= curCenter
				st.travelDist = absF32(targetCenter - curCenter)
				st.keyboardFlight = anyFocusVisible
				st.lastActiveKey = cur.activeKey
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
				animS.Animate(tStart, trailAnim)
				animE.Animate(tEnd, leadAnim)
			} else {
				animS.Animate(tStart, leadAnim)
				animE.Animate(tEnd, trailAnim)
			}
			animNat.Animate(tLen, midAnim)
			animCP.Animate(tCP, midAnim)
			animCS.Animate(tCS, midAnim)
			animA.Animate(1, fadeAnim)
		}

		if glideActive != nil && !glideActive.Peek() {
			glideActive.Set(true)
		}
		syncRev.Set(syncRev.Peek() + 1)
	})

	ui.Effect(func() {
		sVal := animS.Get()
		eVal := animE.Get()
		natVal := animNat.Get()
		cpVal := animCP.Get()
		csVal := animCS.Get()
		aVal := clamp01(animA.Get())
		inFlight := !animS.Settled() || !animE.Settled() || !animNat.Settled() ||
			!animCP.Settled() || !animCS.Settled() || !animA.Settled()
		_ = syncRev.Get()

		if !st.tracked {
			snap := elasticPillSnapshot{Active: false, Alpha: 1}
			st.lastSnap = snap
			if testElasticPillObserver != nil {
				testElasticPillObserver(key, snap)
			}
			return
		}

		if eVal < sVal {
			sVal, eVal = eVal, sVal
		}
		squeeze := computeElasticPillSqueeze(st, curOpts, sVal, eVal, natVal, inFlight)
		if !inFlight {
			squeeze = 0
			st.travelDist = 0
		}
		st.curStart = sVal
		st.curEnd = eVal
		pillR := buildElasticPillRect(curOpts.Axis, sVal, eVal, cpVal, csVal, squeeze)
		snap := elasticPillSnapshot{
			Active:       true,
			Rect:         pillR,
			RestLength:   natVal,
			CrossSize:    csVal,
			SqueezeRatio: squeeze,
			Alpha:        aVal,
			InFlight:     inFlight,
		}
		st.lastSnap = snap
		if testElasticPillObserver != nil {
			testElasticPillObserver(key, snap)
		}
		track.Repaint()
	})

	if paint != nil {
		track.Draw(func(pt *ui.Painter, r ui.Rect) {
			if !st.tracked {
				return
			}
			sVal := animS.Peek()
			eVal := animE.Peek()
			natVal := animNat.Peek()
			cpVal := animCP.Peek()
			csVal := animCS.Peek()
			aVal := clamp01(animA.Peek())
			if aVal <= 0.005 {
				return
			}
			squeeze := computeElasticPillSqueeze(st, curOpts, sVal, eVal, natVal, st.lastSnap.InFlight)
			pillR := buildElasticPillRect(curOpts.Axis, sVal, eVal, cpVal, csVal, squeeze)
			paint(pt, ui.Rect{X: r.X + pillR.X, Y: r.Y + pillR.Y, W: pillR.W, H: pillR.H}, aVal)
		})
	}
}

// paintLiquidElasticPill paints a Liquid Glass active pill inside track.Draw or a frame-0
// button fallback with 1:1 visual parity to liquidPillMaterial, fading cleanly under ReduceMotion.
func paintLiquidElasticPill(
	pt *ui.Painter,
	p palette,
	pr ui.Rect,
	radius float32,
	borderCol, shadowCol style.Color,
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
		pt.Border(pr, scaleColorAlpha(borderCol, alpha), 1, rad)
	}
}

// --- Directional Tab & Local Reveal (Fine-Grained MyGo 1.0 Reactive) ---

// revealAnimHandle holds the animated progress and directional sign (+1 forward,
// -1 backward, 0 settled or ReduceMotion pure fade) for a reactive content reveal.
type revealAnimHandle struct {
	Progress *ui.Animated
	Dir      *ui.Signal[float32]
}

func cubicEaseOut(t float32) float32 {
	inv := 1 - t
	return 1 - inv*inv*inv
}

// localRevealAnim starts settled and glides between keys when motion is enabled.
func (s *desktop) localRevealAnim(
	_ string,
	activeKey func() string,
	order func() int,
	dur time.Duration,
	reduceMotion func() bool,
) *revealAnimHandle {
	return s.newRevealAnim(activeKey, order, dur, reduceMotion, 0)
}

func (s *desktop) newRevealAnim(
	activeKey func() string,
	order func() int,
	dur time.Duration,
	reduceMotion func() bool,
	reducedMotionFade time.Duration,
) *revealAnimHandle {
	prog := ui.NewAnimated(1, ui.Animation{Duration: dur, Ease: cubicEaseOut})
	dirSig := ui.NewSignal[float32](0)
	if activeKey == nil {
		return &revealAnimHandle{Progress: prog, Dir: dirSig}
	}

	type revealKey struct {
		active  string
		order   int
		reduced bool
		bypass  bool
	}
	initialized := false
	ui.Watch(func() revealKey {
		ak := activeKey()
		ord := 0
		if order != nil {
			ord = order()
		}
		rm := s.reduceMotion() || (reduceMotion != nil && reduceMotion())
		return revealKey{active: ak, order: ord, reduced: rm, bypass: s.themeWaveActive()}
	}, func(cur, prev revealKey) {
		if !initialized {
			initialized = true
			return
		}
		changed := cur.active != prev.active
		snapReduced := cur.reduced && (reducedMotionFade == 0 || (!prev.reduced && !changed))
		if cur.bypass || snapReduced {
			dirSig.Set(0)
			prog.Jump(1)
			return
		}
		if !changed {
			return
		}
		if cur.reduced {
			dirSig.Set(0)
			prog.Jump(0)
			prog.Animate(1, ui.Animation{Duration: reducedMotionFade, Ease: ui.EaseOut, NonMotion: true})
			return
		}
		d := float32(1)
		if prev.active != "" && cur.order < prev.order {
			d = -1
		}
		dirSig.Set(d)
		prog.Jump(0)
		prog.Set(1)
	})

	return &revealAnimHandle{Progress: prog, Dir: dirSig}
}

// applyTabContentReveal slides tab body content smoothly from the selected tab's side in
// normal motion via paint-only ui.LivePose + ui.LiveOpacity, and falls back to a pure
// 150ms opacity fade (zero displacement/scale) under ReduceMotion.
func (s *desktop) applyTabContentReveal(
	stage ui.Element,
	_ string,
	activeKey func() string,
	order func() int,
	dur time.Duration,
	slidePx float32,
	horizontal bool,
	reduceMotion func() bool,
) *revealAnimHandle {
	h := s.newRevealAnim(activeKey, order, dur, reduceMotion, reduceMotionFadeDur)
	stage.Style(
		ui.LivePose(func() style.Transform {
			p := h.Progress.Get()
			d := h.Dir.Get()
			if p >= 0.999 || d == 0 {
				return style.Transform{}
			}
			off := (1 - p) * slidePx * d
			if horizontal {
				return style.Transform{X: off}
			}
			return style.Transform{Y: off}
		}),
		ui.LiveOpacity(func() float32 {
			p := h.Progress.Get()
			d := h.Dir.Get()
			if p >= 0.999 {
				return 1
			}
			if d == 0 {
				return clamp01(p)
			}
			return clamp01(0.2 + 0.8*p)
		}),
	)
	return h
}

// --- Menu Stagger & Sliding Menu Highlight ---

// menuStaggerTracker sequences menu item fade-ins at 25ms intervals after the hosting
// panel has expanded past halfway, driven by a single ui.Keyframes clock and paint-only
// ui.LiveOpacity, settling strictly to 0 FPS once complete.
type menuStaggerTracker struct {
	key     string
	elapsed *ui.Animated
	active  bool
}

func beginMenuStagger(host ui.Element, key string, itemCount int, reduceMotion, instant bool) menuStaggerTracker {
	_ = host
	if reduceMotion || instant || itemCount <= 0 {
		return menuStaggerTracker{key: key, active: false}
	}
	capped := min(itemCount, menuStaggerMaxItems)
	maxEnd := menuStaggerBaseDelay + time.Duration(capped-1)*menuStaggerStep + menuStaggerItemDur
	elapsed := ui.Keyframes([]ui.Keyframe{
		{At: 0, Value: 0},
		{At: maxEnd, Value: float32(maxEnd), Ease: ui.Linear},
	})
	return menuStaggerTracker{key: key, elapsed: elapsed, active: true}
}

func evalMenuStaggerOp(elapsed time.Duration, idx int) float32 {
	slot := min(max(idx, 0), menuStaggerMaxItems-1)
	start := menuStaggerBaseDelay + time.Duration(slot)*menuStaggerStep
	switch {
	case elapsed <= start:
		return 0
	case elapsed >= start+menuStaggerItemDur:
		return 1
	default:
		u := clamp01(float32(elapsed-start) / float32(menuStaggerItemDur))
		inv := 1 - u
		return 1 - inv*inv
	}
}

func (m menuStaggerTracker) Multiplier(idx int) float32 {
	if !m.active || m.elapsed == nil {
		if testMenuStaggerObserver != nil && idx >= 0 && idx < menuStaggerMaxItems {
			testMenuStaggerObserver(m.key, idx, 1)
		}
		return 1
	}
	op := evalMenuStaggerOp(time.Duration(m.elapsed.Get()), idx)
	if testMenuStaggerObserver != nil && idx >= 0 && idx < menuStaggerMaxItems {
		testMenuStaggerObserver(m.key, idx, op)
	}
	return op
}

func (m menuStaggerTracker) Apply(row ui.Element, idx int, baseOpacity float32) float32 {
	if !m.active || m.elapsed == nil {
		if testMenuStaggerObserver != nil && idx >= 0 && idx < menuStaggerMaxItems {
			testMenuStaggerObserver(m.key, idx, 1)
		}
		if baseOpacity < 0.999 {
			row.Style(ui.LiveOpacity(clamp01(baseOpacity)))
		}
		return 1
	}
	row.Style(ui.LiveOpacity(func() float32 {
		return clamp01(baseOpacity * m.Multiplier(idx))
	}))
	return evalMenuStaggerOp(time.Duration(m.elapsed.Peek()), idx)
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
	Scroll            *ui.ScrollState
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

// motionTrack is a paint-clock-driven scalar curve used by paint-only highlight tracks
// so updates triggered from ui.Watch apply closures animate cleanly at display cadence
// via Painter.Now() + Painter.AnimationFrame() without leaking or resetting across calls.
type motionTrack struct {
	from, to float32
	startAt  time.Time
	dur      time.Duration
	ease     ui.Easing
	active   bool
}

func (t *motionTrack) jump(v float32) {
	t.from, t.to = v, v
	t.dur = 0
	t.active = false
}

func (t *motionTrack) eval(now time.Time) (float32, bool) {
	if !t.active || t.dur <= 0 {
		t.active = false
		return t.to, false
	}
	el := now.Sub(t.startAt)
	if el <= 0 {
		return t.from, true
	}
	if el >= t.dur {
		t.from = t.to
		t.active = false
		return t.to, false
	}
	raw := clamp01(float32(el) / float32(t.dur))
	k := raw
	if t.ease != nil {
		k = t.ease(raw)
	}
	return t.from + (t.to-t.from)*k, true
}

func (t *motionTrack) toTarget(now time.Time, target float32, dur time.Duration, ease ui.Easing) {
	cur, _ := t.eval(now)
	if dur <= 0 || absF32(cur-target) <= 0.001 {
		t.jump(target)
		return
	}
	if t.active && absF32(t.to-target) <= 0.001 {
		return
	}
	t.from = cur
	t.to = target
	t.startAt = now
	t.dur = dur
	t.ease = ease
	t.active = true
}

type menuHLRegistryKey struct {
	host ui.Element
	key  string
}

type menuHighlightState struct {
	tracked       bool
	visible       bool
	hasLastRect   bool
	drawInstalled bool
	lastRect      ui.Rect
	lastActiveKey string
	activeEl      ui.Element
	lastHostW     float32
	lastHostH     float32
	lastScrollY   float32
	hasScrollY    bool
	lastSnap      menuHighlightSnapshot
	scroll        *ui.ScrollState

	x, y, w, h  motionTrack
	alpha       motionTrack
	danger, sel motionTrack
	paint       func(pt *ui.Painter, pr ui.Rect, dangerMix, selectedMix, alpha float32)
}

var (
	menuHLRegistryMu sync.Mutex
	menuHLRegistry   = map[menuHLRegistryKey]*menuHighlightState{}
)

func getMenuHighlightState(host ui.Element, key string) *menuHighlightState {
	menuHLRegistryMu.Lock()
	defer menuHLRegistryMu.Unlock()
	rk := menuHLRegistryKey{host: host, key: key}
	if st, ok := menuHLRegistry[rk]; ok {
		return st
	}
	if len(menuHLRegistry) > 64 {
		for k := range menuHLRegistry {
			if !k.host.Valid() {
				delete(menuHLRegistry, k)
			}
		}
	}
	st := &menuHighlightState{}
	menuHLRegistry[rk] = st
	return st
}

// attachSlidingMenuHighlight renders a single highlight capsule that glides smoothly
// (120ms fast-attack ease-out for pointer, 95ms for keyboard) across hovered or keyboard-selected
// menu items inside host. Safe to call repeatedly from ui.Watch apply closures (as in
// frosted_glass.go): all animation runs purely at paint time via pt.Now() +
// pt.AnimationFrame(), settling strictly to 0 FPS at rest.
func attachSlidingMenuHighlight(
	host ui.Element,
	key string,
	activeKey string,
	items []menuHighlightItem,
	opts menuHighlightOpts,
	paint func(pt *ui.Painter, pr ui.Rect, dangerMix, selectedMix, alpha float32),
) menuHighlightSnapshot {
	st := getMenuHighlightState(host, key)
	st.paint = paint
	st.scroll = opts.Scroll

	emit := func(snap menuHighlightSnapshot) menuHighlightSnapshot {
		st.lastSnap = snap
		if testMenuHighlightObserver != nil {
			testMenuHighlightObserver(key, snap)
		}
		return snap
	}

	syncActiveEl := func(hostRect ui.Rect) {
		if st.activeEl.Valid() && hostRect.W > 1 && hostRect.H > 1 {
			b := st.activeEl.LayoutBounds()
			if b.W > 0.5 && b.H > 0.5 {
				liveX := b.X - hostRect.X
				liveY := b.Y - hostRect.Y
				dx := liveX - st.x.to
				dy := liveY - st.y.to
				if st.visible {
					if absF32(dx) > 0.01 {
						st.x.from += dx
						st.x.to = liveX
					}
					if absF32(dy) > 0.01 {
						st.y.from += dy
						st.y.to = liveY
					}
					if absF32(b.W-st.w.to) > 0.5 && !st.w.active {
						st.w.jump(b.W)
					}
					if absF32(b.H-st.h.to) > 0.5 && !st.h.active {
						st.h.jump(b.H)
					}
				} else if st.hasLastRect {
					if absF32(dx) > 0.01 {
						st.lastRect.X += dx
						st.x.from += dx
						st.x.to = liveX
					}
					if absF32(dy) > 0.01 {
						st.lastRect.Y += dy
						st.y.from += dy
						st.y.to = liveY
					}
				}
				return
			}
		}
		if !st.visible && st.hasLastRect && st.scroll != nil && st.hasScrollY {
			sy := st.scroll.Y()
			if dsy := sy - st.lastScrollY; absF32(dsy) > 0.01 {
				st.lastRect.Y -= dsy
			}
		}
	}

	ensureDraw := func() {
		if st.drawInstalled {
			return
		}
		st.drawInstalled = true
		host.Draw(func(pt *ui.Painter, r ui.Rect) {
			now := pt.Now()
			syncActiveEl(host.LayoutBounds())
			if st.scroll != nil {
				st.lastScrollY = st.scroll.Y()
				st.hasScrollY = true
			}

			curX, mX := st.x.eval(now)
			curY, mY := st.y.eval(now)
			curW, mW := st.w.eval(now)
			curH, mH := st.h.eval(now)
			curA, mA := st.alpha.eval(now)
			curD, mD := st.danger.eval(now)
			curS, mS := st.sel.eval(now)
			inFlight := mX || mY || mW || mH || mA || mD || mS

			if !st.visible && curA <= 0.005 {
				st.tracked = false
				st.lastActiveKey = ""
				st.activeEl = ui.Element{}
				curA = 0
				inFlight = false
			}

			curR := ui.Rect{X: curX, Y: curY, W: curW, H: curH}
			if st.visible && curW > 0.5 && curH > 0.5 {
				st.lastRect = curR
				st.hasLastRect = true
			} else if !st.visible {
				curR = st.lastRect
			}

			aVal := clamp01(curA)
			if st.hasLastRect && aVal > 0.005 && st.paint != nil {
				pr := ui.Rect{X: r.X + curR.X, Y: r.Y + curR.Y, W: curR.W, H: curR.H}
				if st.scroll != nil {
					pt.Clip(r, 0, func() { st.paint(pt, pr, clamp01(curD), clamp01(curS), aVal) })
				} else {
					st.paint(pt, pr, clamp01(curD), clamp01(curS), aVal)
				}
			}

			if st.hasLastRect || st.visible {
				snap := menuHighlightSnapshot{
					Active:    true,
					Visible:   st.visible,
					Rect:      curR,
					Alpha:     aVal,
					InFlight:  inFlight,
					ActiveKey: st.lastActiveKey,
				}
				st.lastSnap = snap
				if testMenuHighlightObserver != nil {
					testMenuHighlightObserver(key, snap)
				}
			}

			if inFlight {
				pt.AnimationFrame()
			}
		})
	}

	c := ui.Current()
	now := c.Now()
	opts.ReduceMotion = opts.ReduceMotion || c.Preferences().ReduceMotion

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
		st.activeEl = ui.Element{}
		st.tracked = false
		st.visible = false
		return emit(menuHighlightSnapshot{Active: false, Visible: activeKey != "", Alpha: 1, ActiveKey: activeKey})
	}

	ensureDraw()
	if st.tracked {
		syncActiveEl(hostRect)
	}
	if opts.Scroll != nil {
		st.lastScrollY = opts.Scroll.Y()
		st.hasScrollY = true
	}

	// No active item: fade highlight out cleanly in place, resetting tracking once invisible.
	if !hasActive {
		st.lastHostW = hostRect.W
		st.lastHostH = hostRect.H
		st.visible = false
		if !st.hasLastRect {
			st.alpha.jump(0)
			st.lastActiveKey = ""
			st.activeEl = ui.Element{}
			st.tracked = false
			host.Repaint()
			return emit(menuHighlightSnapshot{Active: true, Visible: false, Alpha: 0})
		}
		if opts.Instant {
			st.alpha.jump(0)
			st.danger.jump(0)
			st.sel.jump(0)
		} else {
			st.alpha.toTarget(now, 0, menuHighlightFadeDur, ui.EaseOut)
			st.danger.toTarget(now, 0, menuHighlightGlideDur, ui.EaseOut)
			st.sel.toTarget(now, 0, menuHighlightGlideDur, ui.EaseOut)
		}
		curA, mA := st.alpha.eval(now)
		if curA <= 0.005 {
			st.tracked = false
			st.lastActiveKey = ""
			st.activeEl = ui.Element{}
			curA = 0
			mA = false
		}
		host.Repaint()
		return emit(menuHighlightSnapshot{
			Active:   true,
			Visible:  false,
			Rect:     st.lastRect,
			Alpha:    clamp01(curA),
			InFlight: mA,
		})
	}

	targetR, ok := relRect(activeItem.El)
	if !ok {
		st.lastActiveKey = activeKey
		st.activeEl = ui.Element{}
		return emit(menuHighlightSnapshot{Active: false, Visible: true, Alpha: 1, ActiveKey: activeKey})
	}

	targetDanger := boolToF32(activeItem.Danger)
	targetSel := boolToF32(activeItem.Selected)
	hostResized := st.tracked && (absF32(hostRect.W-st.lastHostW) > 1.0 || absF32(hostRect.H-st.lastHostH) > 1.0)
	st.lastHostW = hostRect.W
	st.lastHostH = hostRect.H
	st.visible = true
	st.activeEl = activeItem.El
	selectionChanged := activeKey != st.lastActiveKey

	if !st.tracked {
		if hasPrev && !opts.Instant && !opts.ReduceMotion {
			if prevR, prevOK := relRect(prevItem.El); prevOK {
				st.x.jump(prevR.X)
				st.y.jump(prevR.Y)
				st.w.jump(prevR.W)
				st.h.jump(prevR.H)
				st.alpha.jump(1)
				st.danger.jump(boolToF32(prevItem.Danger))
				st.sel.jump(boolToF32(prevItem.Selected))
				st.tracked = true
			}
		}
		if !st.tracked {
			st.x.jump(targetR.X)
			st.y.jump(targetR.Y)
			st.w.jump(targetR.W)
			st.h.jump(targetR.H)
			st.danger.jump(targetDanger)
			st.sel.jump(targetSel)
			if opts.Instant || st.lastActiveKey == activeKey {
				st.alpha.jump(1)
			} else {
				st.alpha.jump(0)
				fadeDur := menuHighlightFadeDur
				if opts.ReduceMotion {
					fadeDur = reduceMotionFadeDur
				}
				st.alpha.toTarget(now, 1, fadeDur, ui.EaseOut)
			}
			st.tracked = true
			st.lastActiveKey = activeKey
			st.lastRect = targetR
			st.hasLastRect = true
			curA, mA := st.alpha.eval(now)
			host.Repaint()
			return emit(menuHighlightSnapshot{
				Active:    true,
				Visible:   true,
				Rect:      targetR,
				Alpha:     clamp01(curA),
				InFlight:  mA,
				ActiveKey: activeKey,
			})
		}
	}

	switch {
	case opts.Instant || hostResized:
		st.x.jump(targetR.X)
		st.y.jump(targetR.Y)
		st.w.jump(targetR.W)
		st.h.jump(targetR.H)
		st.danger.jump(targetDanger)
		st.sel.jump(targetSel)
		st.alpha.jump(1)
		st.lastActiveKey = activeKey

	case opts.ReduceMotion:
		st.x.jump(targetR.X)
		st.y.jump(targetR.Y)
		st.w.jump(targetR.W)
		st.h.jump(targetR.H)
		st.danger.jump(targetDanger)
		st.sel.jump(targetSel)
		if selectionChanged {
			st.lastActiveKey = activeKey
			st.alpha.jump(0)
		}
		st.alpha.toTarget(now, 1, reduceMotionFadeDur, ui.EaseOut)

	default:
		glideDur := menuHighlightGlideDur
		if anyFocusVisible {
			glideDur = menuHighlightKeyDur
		}
		st.x.toTarget(now, targetR.X, glideDur, menuHighlightGlideEase)
		st.y.toTarget(now, targetR.Y, glideDur, menuHighlightGlideEase)
		st.w.toTarget(now, targetR.W, glideDur, menuHighlightGlideEase)
		st.h.toTarget(now, targetR.H, glideDur, menuHighlightGlideEase)
		st.danger.toTarget(now, targetDanger, menuHighlightGlideDur, menuHighlightGlideEase)
		st.sel.toTarget(now, targetSel, menuHighlightGlideDur, menuHighlightGlideEase)
		st.alpha.toTarget(now, 1, menuHighlightFadeDur, ui.EaseOut)
		st.lastActiveKey = activeKey
	}

	curX, mX := st.x.eval(now)
	curY, mY := st.y.eval(now)
	curW, mW := st.w.eval(now)
	curH, mH := st.h.eval(now)
	curA, mA := st.alpha.eval(now)
	_, mD := st.danger.eval(now)
	_, mS := st.sel.eval(now)
	curR := ui.Rect{X: curX, Y: curY, W: curW, H: curH}
	st.lastRect = curR
	st.hasLastRect = true
	inFlight := mX || mY || mW || mH || mA || mD || mS
	host.Repaint()

	return emit(menuHighlightSnapshot{
		Active:    true,
		Visible:   true,
		Rect:      curR,
		Alpha:     clamp01(curA),
		InFlight:  inFlight,
		ActiveKey: activeKey,
	})
}

// attachSlidingMenuHighlightReactive wires ui.Watch over activeKey, host.Size(), and
// optsFn to drive attachSlidingMenuHighlight automatically on every reactive change.
func attachSlidingMenuHighlightReactive(
	host ui.Element,
	key string,
	activeKey func() string,
	items func() []menuHighlightItem,
	optsFn func() menuHighlightOpts,
	glideActive *ui.Signal[bool],
	paint func(pt *ui.Painter, pr ui.Rect, dangerMix, selectedMix, alpha float32),
) {
	c := ui.Current()
	hostSize := host.Size()
	type hlWatchKey struct {
		active string
		size   ui.Size
		opts   menuHighlightOpts
		osRM   bool
	}
	ui.Watch(func() hlWatchKey {
		ak := ""
		if activeKey != nil {
			ak = activeKey()
		}
		var opts menuHighlightOpts
		if optsFn != nil {
			opts = optsFn()
		}
		osRM := c.Preferences().ReduceMotion
		return hlWatchKey{
			active: ak,
			size:   hostSize.Get(),
			opts:   opts,
			osRM:   osRM,
		}
	}, func(cur, _ hlWatchKey) {
		var list []menuHighlightItem
		if items != nil {
			list = items()
		}
		opts := cur.opts
		opts.ReduceMotion = opts.ReduceMotion || cur.osRM
		snap := attachSlidingMenuHighlight(host, key, cur.active, list, opts, paint)
		if glideActive != nil && glideActive.Peek() != snap.Active {
			glideActive.Set(snap.Active)
		}
	})
}

// paintGlassHoverHighlight paints the crystalline Liquid Glass hover capsule (matching
// styleGlassOptionRow hover state 1:1) inside host.Draw or a frame-0 fallback.
func paintGlassHoverHighlight(pt *ui.Painter, p palette, pr ui.Rect, radius, alpha float32) {
	if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
		return
	}
	rad := min(radius, min(pr.W, pr.H)*0.5)
	if pt.Preferences().ReduceTransparency {
		pt.Fill(pr, scaleColorAlpha(p.PanelOpaque, alpha), rad)
		pt.Border(pr, scaleColorAlpha(p.BorderStrong, alpha), 1, rad)
		return
	}
	if !glassIsSolid(p.GlassLevel) {
		sh := p.Shadow.Alpha(0.18)
		if p.Dark {
			sh = style.RGBA(0, 0, 0, 0.24)
		}
		pt.Shadow(pr, rad, 0, 1, 6, 0, scaleColorAlpha(sh, alpha))
	}
	pt.Fill(pr, scaleColorAlpha(settingsGlassHoverBg(p), alpha), rad)
	pt.Border(pr, scaleColorAlpha(settingsGlassHoverBorder(p), alpha), 1, rad)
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
		var sh style.Color
		if selectedMix >= 0.5 {
			if !p.Dark {
				sh = p.PrimaryFill.Alpha(0.10)
			}
		} else {
			sh = p.Shadow.Alpha(0.18)
			if p.Dark {
				sh = style.RGBA(0, 0, 0, 0.24)
			}
		}
		if sh.A > 0 {
			pt.Shadow(pr, rad, 0, 1, 5+1*(1-clamp01(selectedMix)), 0, scaleColorAlpha(sh, alpha))
		}
	}
	pt.Fill(pr, scaleColorAlpha(bg, alpha), rad)
	pt.Border(pr, scaleColorAlpha(bd, alpha), 1, rad)
}

func liquidMenuHighlightColors(p palette) (bg, border style.Color) {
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
			sh = style.RGBA(0, 0, 0, 0.24)
		}
		pt.Shadow(pr, rad, 0, 1, 6, 0, scaleColorAlpha(sh, alpha*(1-dm)))
	}
	pt.Fill(pr, scaleColorAlpha(bg, alpha), rad)
	pt.Border(pr, scaleColorAlpha(bd, alpha), 1, rad)
}

// paintSearchHighlight paints a single sliding selection/hover highlight capsule inside
// search result lists (command palette, project picker) matching the resting row visuals 1:1.
func paintSearchHighlight(pt *ui.Painter, pr ui.Rect, radius float32, hoverBg, selBg, selBorder style.Color, selectedMix, alpha float32) {
	if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
		return
	}
	rad := min(radius, min(pr.W, pr.H)*0.5)
	sm := clamp01(selectedMix)
	bg := hoverBg.Mix(selBg, sm)
	pt.Fill(pr, scaleColorAlpha(bg, alpha), rad)
	if selBorder.A > 0 && sm > 0.01 {
		pt.Border(pr, scaleColorAlpha(selBorder, alpha*sm), 1, rad)
	}
}

type menuPointerKbdState struct {
	lastSelectedKey string
	lastHoveredKey  string
	preferHover     bool
}

// menuActiveHighlight holds the arbitrated active menu row key and whether it
// originated from keyboard navigation.
type menuActiveHighlight struct {
	Key          string
	FromKeyboard bool
}

// resolveMenuActiveHighlight returns a Memo arbitrating between pointer hover and
// keyboard ↑/↓ selection: moving the pointer follows the pointer, while changing
// keyboard selection yields immediately back to the keyboard cursor even if the
// pointer rests over another row.
func resolveMenuActiveHighlight(selectedKey, hoveredKey func() string) *ui.Memo[menuActiveHighlight] {
	st := &menuPointerKbdState{}
	initialized := false
	return ui.NewMemo(func() menuActiveHighlight {
		sel := ""
		if selectedKey != nil {
			sel = selectedKey()
		}
		hov := ""
		if hoveredKey != nil {
			hov = hoveredKey()
		}
		if !initialized {
			initialized = true
			st.lastSelectedKey = sel
			st.lastHoveredKey = hov
		} else if sel != st.lastSelectedKey {
			st.preferHover = false
			st.lastSelectedKey = sel
			st.lastHoveredKey = hov
		} else if hov != st.lastHoveredKey {
			st.preferHover = hov != ""
			st.lastHoveredKey = hov
		}
		if st.preferHover && hov != "" {
			return menuActiveHighlight{Key: hov, FromKeyboard: false}
		}
		if sel != "" {
			return menuActiveHighlight{Key: sel, FromKeyboard: true}
		}
		return menuActiveHighlight{Key: hov, FromKeyboard: false}
	})
}

// --- Popover & Modal Focus Restoration ---

// popoverFocusHandle tracks popover open/close transitions on anchor so closing via
// Escape or keyboard selection returns focus cleanly to anchor without stealing focus
// when the user clicks an outside control.
type popoverFocusHandle struct {
	JustOpenedByKbd  *ui.Signal[bool]
	hadFocusChild    bool
	kbdOpened        bool
	dismissedOutside bool
	extraTriggers    []ui.Element
	restoreTarget    ui.Element
}

// TrackTrigger registers an additional focusable trigger button sharing the same popover
// (such as the twin quick-config half of the composer model pill).
func (h *popoverFocusHandle) TrackTrigger(el ui.Element) {
	if h == nil || !el.Valid() {
		return
	}
	h.extraTriggers = append(h.extraTriggers, el)
	ui.OnCleanup(func() {
		for i, cur := range h.extraTriggers {
			if cur == el {
				h.extraTriggers = append(h.extraTriggers[:i], h.extraTriggers[i+1:]...)
				break
			}
		}
	})
}

// MarkPressedOutside notes that the popover was dismissed by pressing outside so focus
// is not stolen back to the anchor.
func (h *popoverFocusHandle) MarkPressedOutside() {
	if h != nil {
		h.dismissedOutside = true
	}
}

// TrackPanel binds focus-within tracking and outside-press detection to an open popover panel.
func (h *popoverFocusHandle) TrackPanel(panel ui.Element) {
	if h == nil {
		return
	}
	panel.OnPressOutside(func() {
		h.dismissedOutside = true
	})
	ui.Watch(panel.FocusWithin, func(within, _ bool) {
		if within {
			h.hadFocusChild = true
		}
	})
}

// syncPopoverFocus watches isOpen on anchor and restores keyboard focus to anchor
// when a keyboard-opened popover closes without an outside press. Pointer-opened
// popovers do not force a keyboard focus ring onto anchor on close.
func syncPopoverFocus(anchor ui.Element, isOpen func() bool) *popoverFocusHandle {
	h := &popoverFocusHandle{
		JustOpenedByKbd: ui.NewSignal(false),
	}
	if isOpen == nil {
		return h
	}
	wasOpen := false
	ui.Watch(isOpen, func(open, _ bool) {
		if open {
			if !wasOpen {
				h.kbdOpened = false
				h.restoreTarget = anchor
				if anchor.FocusVisible() {
					h.kbdOpened = true
					h.restoreTarget = anchor
				} else {
					for _, tr := range h.extraTriggers {
						if tr.Valid() && tr.FocusVisible() {
							h.kbdOpened = true
							h.restoreTarget = tr
							break
						}
					}
				}
				h.hadFocusChild = false
				h.dismissedOutside = false
				h.JustOpenedByKbd.Set(h.kbdOpened)
			}
			wasOpen = true
			return
		}
		if wasOpen {
			if !h.dismissedOutside && h.kbdOpened {
				target := h.restoreTarget
				if !target.Valid() {
					target = anchor
				}
				target.Focus()
			}
			wasOpen = false
			h.hadFocusChild = false
			h.kbdOpened = false
			h.dismissedOutside = false
			h.restoreTarget = ui.Element{}
			h.JustOpenedByKbd.Set(false)
		}
	})
	return h
}

// modalTriggerFocus coordinates keyboard focus return to a modal's trigger button.
type modalTriggerFocus struct {
	armed bool
}

// Arm marks trigger as the keyboard focus-return target right before opening a modal.
func (m *modalTriggerFocus) Arm(byKeyboard bool) {
	if m != nil && byKeyboard {
		m.armed = true
	}
}

// syncModalTriggerFocus returns keyboard focus to trigger once a modal closes, unless
// suppressRestore returns true (e.g. a chosen command opened another surface intentionally).
func syncModalTriggerFocus(trigger ui.Element, isOpen, suppressRestore func() bool) *modalTriggerFocus {
	m := &modalTriggerFocus{}
	if isOpen == nil {
		return m
	}
	wasOpen := false
	ui.Watch(isOpen, func(open, _ bool) {
		if open {
			if !wasOpen && trigger.FocusVisible() {
				m.armed = true
			}
			wasOpen = true
			return
		}
		if wasOpen {
			suppress := suppressRestore != nil && ui.Untrack(suppressRestore)
			if m.armed && !suppress {
				trigger.Focus()
			}
			wasOpen = false
			m.armed = false
		}
	})
	return m
}

// --- Animated Disclosures (Fine-Grained MyGo 1.0 Reactive) ---

// animatedDisclosureProgress returns a *ui.Animated tracking a smooth 0..1 progress curve
// for collapsible panels and rotating chevrons. Settles strictly to 0 FPS at rest and
// snaps immediately under ReduceMotion or active theme-wave transitions.
func (s *desktop) animatedDisclosureProgress(open, reduceMotion func() bool) *ui.Animated {
	initVal := float32(0)
	if open != nil && ui.Untrack(open) {
		initVal = 1
	}
	prog := ui.NewAnimated(initVal, ui.Animation{Duration: disclosureOpenDur, Ease: disclosureOpenEase})
	if open == nil {
		return prog
	}
	initialized := false
	ui.Watch(open, func(isOpen, _ bool) {
		if !initialized {
			initialized = true
			return
		}
		target := boolToF32(isOpen)
		rm := s.reduceMotionPeek()
		if reduceMotion != nil {
			rm = rm || ui.Untrack(reduceMotion)
		}
		if rm || s.themeWaveActivePeek() {
			prog.Jump(target)
			return
		}
		if isOpen {
			prog.Animate(target, ui.Animation{Duration: disclosureOpenDur, Ease: disclosureOpenEase})
		} else {
			prog.Animate(target, ui.Animation{Duration: disclosureCloseDur, Ease: ui.EaseInOut})
		}
	})
	return prog
}

// animatedDisclosureBody renders a zero-flash height + opacity + Y-glide disclosure body
// controlled by prog. When closed and settled, ui.Show mounts no child elements so parent
// flexbox Gap is never inflated.
func (s *desktop) animatedDisclosureBody(key string, open func() bool, prog *ui.Animated, content func()) {
	measuredH := ui.NewSignal[float32](0)
	ui.Show(func() bool {
		if open != nil && open() {
			return true
		}
		return prog != nil && prog.Get() > 0.001
	}, func() {
		clip := ui.Column().Key(key+"-clip").Style(
			style.Width(style.Fill),
			style.NoShrink(true),
			style.Dynamic(func() style.Attr {
				if prog == nil {
					return style.Attr{}
				}
				p := prog.Get()
				if p >= 0.999 {
					return style.Attr{}
				}
				h := measuredH.Get()
				if h <= 0 {
					return style.Of(style.Overflow(style.ClipY), style.Height(0))
				}
				return style.Of(style.Overflow(style.ClipY), style.Height(p*h))
			}),
		)
		clip.Children(func() {
			inner := ui.Column().Key(key+"-inner").Style(
				style.Width(style.Fill),
				style.NoShrink(true),
				ui.LiveOpacity(func() float32 {
					if prog == nil {
						return 1
					}
					p := prog.Get()
					if p >= 0.999 {
						return 1
					}
					return clamp01(p * 1.45)
				}),
				ui.LivePose(func() style.Transform {
					if prog == nil {
						return style.Transform{}
					}
					p := prog.Get()
					if p >= 0.999 {
						return style.Transform{}
					}
					return style.Transform{Y: -(1 - p) * 8}
				}),
			)
			innerSize := inner.Size()
			ui.Watch(innerSize.Get, func(sz, _ ui.Size) {
				if sz.Height > 0 {
					measuredH.Set(sz.Height)
				}
			})
			inner.Children(content)
		})
	})
}

// animatedDisclosure renders a zero-gap reactive height/opacity disclosure and returns
// its progress *ui.Animated (e.g. for rotating a chevron in lockstep).
func (s *desktop) animatedDisclosure(key string, open, reduceMotion func() bool, content func()) *ui.Animated {
	prog := s.animatedDisclosureProgress(open, reduceMotion)
	s.animatedDisclosureBody(key, open, prog, content)
	return prog
}

// --- Single-Pane List <-> Detail Navigation Continuity ---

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

// paneNavController manages reactive list <-> detail navigation continuity,
// keyboard focus handoff, and static resize exemption for a persistent pane host.
type paneNavController struct {
	Snapshot *ui.Memo[paneNavSnapshot]
	st       *paneNavState
}

func (c *paneNavController) Snap() paneNavSnapshot {
	if c == nil || c.Snapshot == nil {
		return paneNavSnapshot{Progress: 1, BackAlpha: 1, BodyAlpha: 1, ListAlpha: 1, StageAlpha: 1}
	}
	return c.Snapshot.Get()
}

func (c *paneNavController) SnapPeek() paneNavSnapshot {
	if c == nil || c.Snapshot == nil {
		return paneNavSnapshot{Progress: 1, BackAlpha: 1, BodyAlpha: 1, ListAlpha: 1, StageAlpha: 1}
	}
	return c.Snapshot.Peek()
}

// MarkDrill records the list row that initiated a forward drill-in navigation.
func (c *paneNavController) MarkDrill(rowKey string, byKeyboard bool) {
	if c == nil || c.st == nil {
		return
	}
	c.st.lastTriggerKey = rowKey
	c.st.pendingKbd = byKeyboard
	c.st.wantFocusBack = byKeyboard
	c.st.wantRestoreTrigger = false
}

// MarkBack records a back navigation from detail -> list.
func (c *paneNavController) MarkBack(byKeyboard bool) {
	if c == nil || c.st == nil {
		return
	}
	c.st.pendingKbd = byKeyboard
	c.st.wantFocusBack = false
	if byKeyboard && c.st.lastTriggerKey != "" {
		c.st.wantRestoreTrigger = true
	}
}

// KeyboardFlight reports whether the active or pending navigation was keyboard-triggered.
func (c *paneNavController) KeyboardFlight() bool {
	if c == nil || c.st == nil {
		return false
	}
	return c.st.kbdRun || c.st.pendingKbd
}

// ConsumeFocusBack focuses backBtn once when a detail page is opened by keyboard.
func (c *paneNavController) ConsumeFocusBack(backBtn ui.Element) {
	if c == nil || c.st == nil {
		return
	}
	if c.st.wantFocusBack {
		c.st.wantFocusBack = false
		backBtn.Focus()
	}
}

// ConsumeRestoreRow restores keyboard focus to the originating list row when returning via keyboard.
func (c *paneNavController) ConsumeRestoreRow(rowKey string, rowEl ui.Element) {
	if c == nil || c.st == nil {
		return
	}
	if c.st.wantRestoreTrigger && c.st.lastTriggerKey == rowKey {
		c.st.wantRestoreTrigger = false
		rowEl.Focus()
	}
}

// ClearPendingRestore drops any unsatisfied restore request after the list view mounts.
func (c *paneNavController) ClearPendingRestore() {
	if c == nil || c.st == nil {
		return
	}
	c.st.wantRestoreTrigger = false
}

// evalPaneNavTransition creates a reactive paneNavController driving deterministic
// single-pane list <-> detail navigation along motion.SoftEase (280ms pointer, 200ms
// keyboard), gating destination-only detail body fade-in until >=45% displacement,
// keeping returning list rows stationary, snapping on resize, and falling back to a
// 150ms pure opacity fade under ReduceMotion.
func (s *desktop) evalPaneNavTransition(
	host ui.Element,
	key string,
	viewKey func() string,
	depth func() int,
	reduceMotion func() bool,
) *paneNavController {
	c := ui.Current()
	st := &paneNavState{}
	rawAnim := ui.NewAnimated(1, ui.Animation{Duration: paneNavDur, Ease: ui.Linear})
	rev := ui.NewSignal[uint64](0)
	hostSize := host.Size()

	type paneWatchKey struct {
		viewKey string
		depth   int
		size    ui.Size
		rm      bool
		wave    bool
	}

	ui.Watch(func() paneWatchKey {
		vk := ""
		if viewKey != nil {
			vk = viewKey()
		}
		dp := 0
		if depth != nil {
			dp = depth()
		}
		rm := s.reduceMotionIn(c)
		if reduceMotion != nil && reduceMotion() {
			rm = true
		}
		return paneWatchKey{
			viewKey: vk,
			depth:   dp,
			size:    hostSize.Get(),
			rm:      rm,
			wave:    s.themeWaveActive(),
		}
	}, func(cur, _ paneWatchKey) {
		hb := host.LayoutBounds()
		hostResized := st.hasHostSize && hb.W > 1 && hb.H > 1 &&
			(absF32(hb.W-st.lastHostW) > 1.0 || absF32(hb.H-st.lastHostH) > 1.0)
		if hb.W > 1 && hb.H > 1 {
			st.lastHostW, st.lastHostH, st.hasHostSize = hb.W, hb.H, true
		}

		if !st.initialized {
			st.initialized = true
			st.viewKey = cur.viewKey
			st.depth = cur.depth
			st.active = false
			st.pendingKbd = false
			st.kbdRun = false
			st.reduceMotionRun = cur.rm
			rawAnim.Jump(1)
			rev.Set(rev.Peek() + 1)
			return
		}

		if cur.viewKey != st.viewKey {
			switch {
			case cur.depth > st.depth:
				st.dir = 1
			case cur.depth < st.depth:
				st.dir = -1
			default:
				st.dir = 1
			}
			st.viewKey = cur.viewKey
			st.depth = cur.depth
			st.kbdRun = st.pendingKbd
			st.pendingKbd = false

			if cur.wave {
				st.active = false
				rawAnim.Jump(1)
				rev.Set(rev.Peek() + 1)
				return
			}
			st.active = true
			st.reduceMotionRun = cur.rm
			if cur.rm {
				st.dur = reduceMotionFadeDur
			} else if st.kbdRun {
				st.dur = paneNavKeyDur
			} else {
				st.dur = paneNavDur
			}
			rawAnim.Jump(0)
			rawAnim.Animate(1, ui.Animation{Duration: st.dur, Ease: ui.Linear, NonMotion: cur.rm})
			rev.Set(rev.Peek() + 1)
			return
		}

		if (hostResized || cur.wave) && st.active {
			// Static exemption: resizing the window or dragging the pane splitter snaps immediately.
			st.active = false
			st.kbdRun = false
			rawAnim.Jump(1)
			rev.Set(rev.Peek() + 1)
		}
	})

	snapMemo := ui.NewMemo(func() paneNavSnapshot {
		raw := clamp01(rawAnim.Get())
		settled := rawAnim.Settled()
		_ = rev.Get()

		if !st.active || settled || raw >= 0.999 {
			st.active = false
			st.kbdRun = false
			return paneNavSnapshot{
				ViewKey:      st.viewKey,
				Depth:        st.depth,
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
				ReduceMotion: st.reduceMotionRun,
			}
		}

		if st.reduceMotionRun {
			k := ui.EaseOut(raw)
			return paneNavSnapshot{
				ViewKey:      st.viewKey,
				Depth:        st.depth,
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
			}
		}

		k := motion.SoftEase(raw)
		if st.dir >= 0 {
			return paneNavSnapshot{
				ViewKey:      st.viewKey,
				Depth:        st.depth,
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
			}
		}

		return paneNavSnapshot{
			ViewKey:      st.viewKey,
			Depth:        st.depth,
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
		}
	})

	ui.Effect(func() {
		sn := snapMemo.Get()
		if testPaneNavObserver != nil {
			testPaneNavObserver(key, sn)
		}
	})

	return &paneNavController{
		Snapshot: snapMemo,
		st:       st,
	}
}

// --- Search / Filter & HUD Continuity ---

// searchFilterSnapshot exposes search/filter list transition parameters to unit tests.
type searchFilterSnapshot struct {
	Query              string
	ResultCount        int
	RowTransition      style.Attr
	RowPosition        bool
	RowDuration        time.Duration
	RowExitDuration    time.Duration
	RowHasDisplacement bool
	ModalOpenDur       time.Duration
	ReduceMotion       bool
}

func emitSearchFilterSnapshot(key string, snap searchFilterSnapshot) {
	if testSearchFilterObserver == nil {
		return
	}
	m := lookupTransitionMeta(snap.RowTransition, snap.ReduceMotion)
	snap.RowPosition = m.Position
	snap.RowDuration = m.Duration
	snap.RowExitDuration = m.ExitDuration
	snap.RowHasDisplacement = m.HasDisplacement
	testSearchFilterObserver(key, snap)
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
			Animation: ui.Animation{Duration: reduceMotionFadeDur, Ease: ui.EaseOut, NonMotion: true},
		})
		return el
	}
	el.ContentTransition(ui.ContentTransition{
		Numeric:   true,
		Animation: ui.Animation{Duration: hudNumberAnimDur, Ease: motion.SoftEase},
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
		Animation: ui.Animation{Duration: dur, Ease: ui.EaseOut, NonMotion: true},
	})
	return el
}

// applySummaryOriginGlide smoothly glides a summary glyph (such as a ring gauge) from its
// anchor capsule rect into its resting position inside an opening popover along motion.SoftEase
// using paint-only ui.LivePose. Disabled under ReduceMotion or instant frames, settles at 0 FPS.
func applySummaryOriginGlide(target ui.Element, fromRect ui.Rect, reduceMotion, instant bool) *ui.Animated {
	if reduceMotion || instant || fromRect.W <= 0.5 || fromRect.H <= 0.5 {
		return ui.NewAnimated(1, ui.Animation{Duration: menuPanelOpenDur, Ease: motion.SoftEase})
	}
	prog := ui.Keyframes([]ui.Keyframe{
		{At: 0, Value: 0},
		{At: menuPanelOpenDur, Value: 1, Ease: motion.SoftEase},
	})
	targetSize := target.Size()
	target.Style(ui.LivePose(func() style.Transform {
		k := prog.Get()
		_ = targetSize.Get()
		if k >= 0.999 {
			return style.Transform{}
		}
		tb := target.LayoutBounds()
		if tb.W <= 0.5 || tb.H <= 0.5 {
			return style.Transform{}
		}
		fromCX := fromRect.X + fromRect.W*0.5
		fromCY := fromRect.Y + fromRect.H*0.5
		toCX := tb.X + tb.W*0.5
		toCY := tb.Y + tb.H*0.5
		dx := (fromCX - toCX) * (1 - k)
		dy := (fromCY - toCY) * (1 - k)
		srcScale := clampF32(fromRect.W/tb.W, 0.5, 1.5)
		sc := srcScale + (1-srcScale)*k
		if absF32(dx) <= 0.25 && absF32(dy) <= 0.25 && absF32(sc-1) <= 0.005 {
			return style.Transform{}
		}
		return style.Transform{X: dx, Y: dy, Scale: sc}
	}))
	return prog
}

// --- Card Expand Continuity ---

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
	itemID     string
	rowRect    ui.Rect
	avatarRect ui.Rect
	titleRect  ui.Rect
	byKeyboard bool
	seq        uint64
}

type subagentCardExpandStore struct {
	origin            subagentCardOrigin
	originSeq         *ui.Signal[uint64]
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
		st = &subagentCardExpandStore{
			originSeq: ui.NewSignal[uint64](0),
		}
		subagentExpandStores[s] = st
	}
	return st
}

// recordSubagentCardOrigin captures the clicked chat-row bounds (card, avatar, title)
// right before opening or focusing the right-side subagent detail panel.
func (s *desktop) recordSubagentCardOrigin(itemID string, rowRect, avatarRect, titleRect ui.Rect, byKeyboard bool) {
	st := s.subagentExpandStore()
	nextSeq := st.origin.seq + 1
	st.origin = subagentCardOrigin{
		itemID:     itemID,
		rowRect:    rowRect,
		avatarRect: avatarRect,
		titleRect:  titleRect,
		byKeyboard: byKeyboard,
		seq:        nextSeq,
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
	st.originSeq.Set(nextSeq)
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
	dur             time.Duration
	byKeyboard      bool
	reduceMotionRun bool
	itemID          string
	origin          subagentCardOrigin
	lastHostW       float32
	lastHostH       float32
	hasHostSize     bool
}

// evalSubagentHeroExpand drives paint-only GPU-transform card expansion from a clicked
// subagent chat row into the right subagentPanel Hero identity card: card outer bounds
// morph along motion.SoftEase (260ms pointer / 190ms keyboard), avatar & title scale
// directly via ui.LivePose with zero crossfade duplication, destination-only badges &
// body fade in after >=45% progress, resize snaps immediately, and ReduceMotion uses 150ms fade.
func (s *desktop) evalSubagentHeroExpand(
	host, heroCard, avatarEl, titleEl ui.Element,
	itemID func() string,
	reduceMotion func() bool,
) *ui.Memo[cardExpandSnapshot] {
	c := ui.Current()
	store := s.subagentExpandStore()
	st := &subagentHeroExpandLocal{}
	rawAnim := ui.NewAnimated(1, ui.Animation{Duration: cardExpandDur, Ease: ui.Linear})
	rev := ui.NewSignal[uint64](0)
	hostSize := host.Size()
	heroSize := heroCard.Size()

	type heroWatchKey struct {
		itemID string
		seq    uint64
		size   ui.Size
		rm     bool
		wave   bool
	}

	ui.Watch(func() heroWatchKey {
		id := ""
		if itemID != nil {
			id = itemID()
		}
		rm := s.reduceMotionIn(c)
		if reduceMotion != nil && reduceMotion() {
			rm = true
		}
		return heroWatchKey{
			itemID: id,
			seq:    store.originSeq.Get(),
			size:   hostSize.Get(),
			rm:     rm,
			wave:   s.themeWaveActive(),
		}
	}, func(cur, _ heroWatchKey) {
		hb := host.LayoutBounds()
		hostResized := st.hasHostSize && hb.W > 1 && hb.H > 1 &&
			(absF32(hb.W-st.lastHostW) > 1.0 || absF32(hb.H-st.lastHostH) > 1.0)
		if hb.W > 1 && hb.H > 1 {
			st.lastHostW, st.lastHostH, st.hasHostSize = hb.W, hb.H, true
		}

		if cur.seq != 0 && cur.seq != st.seenSeq && store.origin.itemID == cur.itemID {
			st.seenSeq = cur.seq
			st.itemID = cur.itemID
			st.origin = store.origin
			st.byKeyboard = store.origin.byKeyboard
			if cur.wave {
				st.active = false
				rawAnim.Jump(1)
				rev.Set(rev.Peek() + 1)
				return
			}
			st.active = true
			st.reduceMotionRun = cur.rm
			if cur.rm {
				st.dur = reduceMotionFadeDur
			} else if st.byKeyboard {
				st.dur = cardExpandKeyDur
			} else {
				st.dur = cardExpandDur
			}
			rawAnim.Jump(0)
			rawAnim.Animate(1, ui.Animation{Duration: st.dur, Ease: ui.Linear, NonMotion: cur.rm})
			rev.Set(rev.Peek() + 1)
			return
		}

		if st.active && (st.itemID != cur.itemID || hostResized || cur.wave) {
			st.active = false
			st.itemID = cur.itemID
			rawAnim.Jump(1)
			rev.Set(rev.Peek() + 1)
			return
		}
		if st.itemID != cur.itemID {
			st.itemID = cur.itemID
			rev.Set(rev.Peek() + 1)
		}
	})

	snapMemo := ui.NewMemo(func() cardExpandSnapshot {
		raw := clamp01(rawAnim.Get())
		settled := rawAnim.Settled()
		_ = rev.Get()
		_ = heroSize.Get()

		if !st.active || settled || raw >= 0.999 {
			st.active = false
			return cardExpandSnapshot{
				ItemID:       st.itemID,
				Mode:         "subagent-hero",
				Progress:     1,
				ScaleX:       1,
				ScaleY:       1,
				BodyAlpha:    1,
				StageAlpha:   1,
				InFlight:     false,
				ReduceMotion: st.reduceMotionRun,
			}
		}

		if st.reduceMotionRun {
			k := ui.EaseOut(raw)
			return cardExpandSnapshot{
				ItemID:       st.itemID,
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
		}

		k := motion.SoftEase(raw)
		bodyAlpha := clamp01((k - 0.45) / 0.55)
		tx, ty := float32(0), float32(0)
		sx, sy := float32(1), float32(1)

		heroB := heroCard.LayoutBounds()
		srcB := st.origin.rowRect
		if heroB.W > 1 && heroB.H > 1 && srcB.W > 1 && srcB.H > 1 {
			srcCX, srcCY := srcB.X+srcB.W*0.5, srcB.Y+srcB.H*0.5
			dstCX, dstCY := heroB.X+heroB.W*0.5, heroB.Y+heroB.H*0.5
			dx := clampF32(srcCX-dstCX, -360, 360)
			dy := clampF32(srcCY-dstCY, -280, 280)
			tx = dx * (1 - k)
			ty = dy * (1 - k)
			initSX := clampF32(srcB.W/heroB.W, 0.72, 1.08)
			initSY := clampF32(srcB.H/heroB.H, 0.48, 1.0)
			sx = initSX + (1-initSX)*k
			sy = initSY + (1-initSY)*k
		} else {
			tx = -22 * (1 - k)
			sx = 0.94 + 0.06*k
			sy = 0.94 + 0.06*k
		}

		return cardExpandSnapshot{
			ItemID:       st.itemID,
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
	})

	heroCard.Style(
		style.ZIndex(func() int {
			sn := snapMemo.Get()
			if sn.InFlight && !sn.ReduceMotion {
				return 2
			}
			return 0
		}),
		ui.LivePose(func() style.Transform {
			sn := snapMemo.Get()
			if !sn.InFlight || sn.ReduceMotion {
				return style.Transform{}
			}
			return style.Transform{
				X:      sn.TranslateX,
				Y:      sn.TranslateY,
				ScaleX: sn.ScaleX,
				ScaleY: sn.ScaleY,
			}
		}),
	)

	if avatarEl.Valid() {
		avatarEl.Style(ui.LivePose(func() style.Transform {
			sn := snapMemo.Get()
			if !sn.InFlight || sn.ReduceMotion {
				return style.Transform{}
			}
			avScale := float32(19.0/34.0) + float32(1.0-19.0/34.0)*sn.Progress
			if absF32(avScale-1) <= 0.005 {
				return style.Transform{}
			}
			return style.Transform{Scale: avScale}
		}))
	}

	if titleEl.Valid() {
		titleEl.Style(ui.LivePose(func() style.Transform {
			sn := snapMemo.Get()
			if !sn.InFlight || sn.ReduceMotion {
				return style.Transform{}
			}
			tScale := float32(12.5/14.5) + float32(1.0-12.5/14.5)*sn.Progress
			if absF32(tScale-1) <= 0.005 {
				return style.Transform{}
			}
			return style.Transform{
				OriginX: style.Frac(0),
				OriginY: style.Frac(0.5),
				Scale:   tScale,
			}
		}))
	}

	ui.Effect(func() {
		emitCardExpandSnapshot("subagent-hero", snapMemo.Get())
	})

	return snapMemo
}

// --- Kanban & Grid Layout Reflow Continuity ---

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

// hostResizeTracker tracks layout size changes on a persistent host element to enforce
// static resize exemptions without polling or ui.Local.
type hostResizeTracker struct {
	ResizeSeq *ui.Signal[uint64]
	Size      ui.Reader[ui.Size]
}

// newHostResizeTracker watches host.Size() and bumps ResizeSeq whenever laid-out width
// or height shifts by more than 1.5 DIPs.
func newHostResizeTracker(host ui.Element) *hostResizeTracker {
	seq := ui.NewSignal[uint64](0)
	szReader := host.Size()
	var hasPrev bool
	var lastW, lastH float32
	ui.Watch(szReader.Get, func(sz, _ ui.Size) {
		if sz.Width <= 1 && sz.Height <= 1 {
			return
		}
		if !hasPrev {
			lastW, lastH, hasPrev = sz.Width, sz.Height, true
			return
		}
		if absF32(sz.Width-lastW) > 1.5 || absF32(sz.Height-lastH) > 1.5 {
			lastW, lastH = sz.Width, sz.Height
			seq.Set(seq.Peek() + 1)
		}
	})
	return &hostResizeTracker{ResizeSeq: seq, Size: szReader}
}

// breakpointTracker watches a responsive breakpoint boolean and bumps ChangeSeq on flips.
type breakpointTracker struct {
	ChangeSeq *ui.Signal[uint64]
}

func newBreakpointTracker(flag func() bool) *breakpointTracker {
	seq := ui.NewSignal[uint64](0)
	if flag == nil {
		return &breakpointTracker{ChangeSeq: seq}
	}
	initialized := false
	ui.Watch(flag, func(_, _ bool) {
		if !initialized {
			initialized = true
			return
		}
		seq.Set(seq.Peek() + 1)
	})
	return &breakpointTracker{ChangeSeq: seq}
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

type gridReflowSpec struct {
	ItemIDs      []string
	Cols         int
	CardH        float32
	Gap          float32
	Narrow       bool
	ReduceMotion bool
	Instant      bool
}

type gridReflowController struct {
	gridKey        string
	st             *gridReflowLocal
	clock          *ui.Animated
	rev            *ui.Signal[uint64]
	hostW          float32
	baseAt         time.Time
	maxDur         time.Duration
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

// newGridReflow creates a reactive gridReflowController on a persistent host that tracks
// regular grid card coordinates and drives paint-only reflow transforms (same-row horizontal
// glide, strict non-diagonal cross-row edge exit/enter, static resize/breakpoint exemption,
// and 150ms ReduceMotion fade) via ui.Watch + ui.NewAnimated + ui.LivePose/ui.LiveOpacity.
func newGridReflow(host ui.Element, gridKey string, spec func() gridReflowSpec) *gridReflowController {
	c := ui.Current()
	st := &gridReflowLocal{
		prevSlots: make(map[string]gridSlotPos),
		anims:     make(map[string]*gridItemAnim),
	}
	ctrl := &gridReflowController{
		gridKey: gridKey,
		st:      st,
		clock:   ui.NewAnimated(1, ui.Animation{Duration: gridReflowCrossDur, Ease: ui.Linear}),
		rev:     ui.NewSignal[uint64](0),
	}
	hostSize := host.Size()

	type gridWatchKey struct {
		orderKey     string
		cols         int
		cardH        float32
		gap          float32
		narrow       bool
		reduceMotion bool
		instant      bool
		hostW        float32
	}

	var latestIDs []string
	ui.Watch(func() gridWatchKey {
		sp := gridReflowSpec{}
		if spec != nil {
			sp = spec()
		}
		sz := hostSize.Get()
		rm := sp.ReduceMotion || c.Preferences().ReduceMotion
		latestIDs = sp.ItemIDs
		return gridWatchKey{
			orderKey:     strings.Join(sp.ItemIDs, "\x00"),
			cols:         sp.Cols,
			cardH:        sp.CardH,
			gap:          sp.Gap,
			narrow:       sp.Narrow,
			reduceMotion: rm,
			instant:      sp.Instant,
			hostW:        sz.Width,
		}
	}, func(cur, _ gridWatchKey) {
		now := c.Now()
		itemIDs := latestIDs
		hostW := cur.hostW
		if hostW <= 1 {
			hostW = host.LayoutBounds().W
		}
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
					slot.x, slot.y, slot.w = computeGridSlotXY(r, col, colCount, w, cur.cardH, cur.gap)
					slot.hasXY = true
				}
				m[id] = slot
			}
			return m
		}

		ctrl.hostW = hostW
		ctrl.reduceMotion = cur.reduceMotion

		if !st.initialized {
			st.initialized = true
			st.lastHostW = hostW
			st.lastNarrow = cur.narrow
			st.lastCols = cur.cols
			st.prevOrder = append([]string(nil), itemIDs...)
			st.prevSlots = buildSlots(itemIDs, cur.cols, hostW)
			ctrl.staticExempt = false
			ctrl.hasMovingItems = false
			ctrl.clock.Jump(1)
			ctrl.rev.Set(ctrl.rev.Peek() + 1)
			return
		}

		widthChanged := st.lastHostW > 1 && hostW > 1 && absF32(hostW-st.lastHostW) > 1.5
		breakpointChanged := cur.narrow != st.lastNarrow
		staticExempt := widthChanged || breakpointChanged || cur.instant

		if staticExempt {
			st.lastHostW = hostW
			st.lastNarrow = cur.narrow
			st.lastCols = cur.cols
			st.prevOrder = append([]string(nil), itemIDs...)
			st.prevSlots = buildSlots(itemIDs, cur.cols, hostW)
			clear(st.anims)
			ctrl.staticExempt = true
			ctrl.hasMovingItems = false
			ctrl.maxDur = 0
			ctrl.clock.Jump(1)
			ctrl.rev.Set(ctrl.rev.Peek() + 1)
			return
		}

		ctrl.staticExempt = false

		if st.lastHostW <= 1 && hostW > 1 {
			st.lastHostW = hostW
			for id, prev := range st.prevSlots {
				if !prev.hasXY {
					prev.x, prev.y, prev.w = computeGridSlotXY(prev.row, prev.col, prev.cols, hostW, cur.cardH, cur.gap)
					prev.hasXY = true
					st.prevSlots[id] = prev
				}
			}
		}

		curSlots := buildSlots(itemIDs, cur.cols, hostW)
		orderChanged := !gridOrderEqual(st.prevOrder, itemIDs) || (len(itemIDs) > 0 && st.lastCols != cur.cols)
		if !orderChanged {
			return
		}

		// Evaluate current live animation time before capturing mid-flight origins.
		evalNow := now
		if ctrl.maxDur > 0 && !ctrl.baseAt.IsZero() {
			evalNow = ctrl.baseAt.Add(time.Duration(float64(ctrl.maxDur) * float64(clamp01(ctrl.clock.Peek()))))
		}

		hadPrevItems := len(st.prevOrder) > 0
		nextAnims := make(map[string]*gridItemAnim, len(itemIDs))
		var maxDur time.Duration
		allRM := true
		for _, id := range itemIDs {
			cslot := curSlots[id]
			prev, existed := st.prevSlots[id]
			if existed && cslot.hasXY {
				if !prev.hasXY && hostW > 1 {
					prev.x, prev.y, prev.w = computeGridSlotXY(prev.row, prev.col, prev.cols, hostW, cur.cardH, cur.gap)
					prev.hasXY = true
				}
				startRow, startCol := prev.row, prev.col
				startX, startY, startW := prev.x, prev.y, prev.w
				if existing := st.anims[id]; existing != nil && existing.active {
					startRow, startX, startY = evalGridItemLiveOrigin(existing, evalNow, hostW)
					startW = existing.newW
				}
				moved := startRow != cslot.row || startCol != cslot.col || absF32(startX-cslot.x) > 0.5 || absF32(startY-cslot.y) > 0.5
				if moved {
					var a *gridItemAnim
					if cur.reduceMotion {
						a = &gridItemAnim{
							active: true, startedAt: now, dur: reduceMotionFadeDur, kind: gridReflowReduceFade,
							oldRow: startRow, oldCol: startCol, newRow: cslot.row, newCol: cslot.col,
							oldX: startX, oldY: startY, oldW: startW, newX: cslot.x, newY: cslot.y, newW: cslot.w,
							reduceMotionRun: true,
						}
					} else if startRow == cslot.row {
						a = &gridItemAnim{
							active: true, startedAt: now, dur: gridReflowSameRowDur, kind: gridReflowSameRow,
							oldRow: startRow, oldCol: startCol, newRow: cslot.row, newCol: cslot.col,
							oldX: startX, oldY: startY, oldW: startW, newX: cslot.x, newY: cslot.y, newW: cslot.w,
						}
						allRM = false
					} else {
						a = &gridItemAnim{
							active: true, startedAt: now, dur: gridReflowCrossDur, kind: gridReflowCrossExit,
							oldRow: startRow, oldCol: startCol, newRow: cslot.row, newCol: cslot.col,
							oldX: startX, oldY: startY, oldW: startW, newX: cslot.x, newY: cslot.y, newW: cslot.w,
						}
						allRM = false
					}
					nextAnims[id] = a
					if a.dur > maxDur {
						maxDur = a.dur
					}
				}
			} else if !existed {
				kind := gridReflowEnterNew
				dur := gridReflowEnterDur
				if cur.reduceMotion {
					kind = gridReflowReduceFade
					dur = reduceMotionFadeDur
				} else {
					allRM = false
				}
				a := &gridItemAnim{
					active: true, startedAt: now, dur: dur, kind: kind,
					oldRow: cslot.row, oldCol: cslot.col, newRow: cslot.row, newCol: cslot.col,
					oldX: cslot.x, oldY: cslot.y, oldW: cslot.w, newX: cslot.x, newY: cslot.y, newW: cslot.w,
					reduceMotionRun: cur.reduceMotion, fromEmpty: !hadPrevItems,
				}
				nextAnims[id] = a
				if a.dur > maxDur {
					maxDur = a.dur
				}
			}
		}

		st.anims = nextAnims
		st.prevOrder = append([]string(nil), itemIDs...)
		st.prevSlots = curSlots
		st.lastCols = cur.cols

		hasMoving := false
		for _, anim := range st.anims {
			if anim.active && (anim.kind == gridReflowSameRow || anim.kind == gridReflowCrossExit) {
				hasMoving = true
				break
			}
		}
		ctrl.hasMovingItems = hasMoving
		ctrl.baseAt = now
		ctrl.maxDur = maxDur

		if maxDur > 0 {
			ctrl.clock.Jump(0)
			ctrl.clock.Animate(1, ui.Animation{Duration: maxDur, Ease: ui.Linear, NonMotion: allRM})
		} else {
			ctrl.clock.Jump(1)
		}
		ctrl.rev.Set(ctrl.rev.Peek() + 1)
	})

	return ctrl
}

// Bind attaches paint-only ui.LivePose, ui.LiveOpacity, and reactive ZIndex bindings for
// one grid card and notifies testGridReflowObserver as its reflow progresses.
func (ctrl *gridReflowController) Bind(card ui.Element, itemID string, rowIdx, colIdx func() int) *ui.Memo[gridReflowSnapshot] {
	snapMemo := ui.NewMemo(func() gridReflowSnapshot {
		rawClock := clamp01(ctrl.clock.Get())
		settled := ctrl.clock.Settled()
		_ = ctrl.rev.Get()
		rIdx, cIdx := 0, 0
		if rowIdx != nil {
			rIdx = rowIdx()
		}
		if colIdx != nil {
			cIdx = colIdx()
		}

		anim := ctrl.st.anims[itemID]
		if anim == nil || !anim.active || ctrl.staticExempt {
			return gridReflowSnapshot{
				ItemID:       itemID,
				OldRow:       rIdx,
				OldCol:       cIdx,
				NewRow:       rIdx,
				NewCol:       cIdx,
				Phase:        gridReflowIdle,
				Progress:     1,
				Opacity:      1,
				InFlight:     false,
				ReduceMotion: ctrl.reduceMotion,
				StaticExempt: ctrl.staticExempt,
			}
		}

		elapsed := time.Duration(float64(ctrl.maxDur) * float64(rawClock))
		if settled || anim.dur <= 0 || elapsed >= anim.dur {
			anim.active = false
			return gridReflowSnapshot{
				ItemID:       itemID,
				OldRow:       anim.oldRow,
				OldCol:       anim.oldCol,
				NewRow:       rIdx,
				NewCol:       cIdx,
				Phase:        gridReflowIdle,
				Progress:     1,
				Opacity:      1,
				Duration:     anim.dur,
				InFlight:     false,
				ReduceMotion: ctrl.reduceMotion || anim.reduceMotionRun,
			}
		}

		raw := clamp01(float32(elapsed) / float32(anim.dur))

		if anim.reduceMotionRun || ctrl.reduceMotion {
			k := ui.EaseOut(raw)
			alpha := k
			if anim.oldRow != anim.newRow || anim.oldCol != anim.newCol {
				alpha = 0.2 + 0.8*k
			}
			return gridReflowSnapshot{
				ItemID:       itemID,
				OldRow:       anim.oldRow,
				OldCol:       anim.oldCol,
				NewRow:       rIdx,
				NewCol:       cIdx,
				Phase:        gridReflowReduceFade,
				Progress:     k,
				Opacity:      alpha,
				Duration:     reduceMotionFadeDur,
				InFlight:     true,
				ReduceMotion: true,
			}
		}

		switch anim.kind {
		case gridReflowSameRow:
			k := ui.EaseInOut(raw)
			tx := (anim.oldX - anim.newX) * (1 - k)
			return gridReflowSnapshot{
				ItemID:     itemID,
				OldRow:     anim.oldRow,
				OldCol:     anim.oldCol,
				NewRow:     rIdx,
				NewCol:     cIdx,
				Phase:      gridReflowSameRow,
				Progress:   k,
				TranslateX: tx,
				TranslateY: 0,
				Opacity:    1,
				ZIndex:     2,
				Duration:   anim.dur,
				InFlight:   true,
			}

		case gridReflowCrossExit:
			const split = float32(0.44)
			oldRowDeltaY := anim.oldY - anim.newY
			exitX, enterStartX := gridCrossRowBounds(anim, ctrl.hostW)
			if raw < split {
				u := ui.EaseIn(clamp01(raw / split))
				curX := anim.oldX + (exitX-anim.oldX)*u
				tx := curX - anim.newX
				ty := oldRowDeltaY
				alpha := clamp01(1 - u)
				return gridReflowSnapshot{
					ItemID:       itemID,
					OldRow:       anim.oldRow,
					OldCol:       anim.oldCol,
					NewRow:       rIdx,
					NewCol:       cIdx,
					Phase:        gridReflowCrossExit,
					Progress:     raw,
					TranslateX:   tx,
					TranslateY:   ty,
					OldRowDeltaY: oldRowDeltaY,
					Opacity:      alpha,
					ZIndex:       2,
					Duration:     anim.dur,
					InFlight:     true,
				}
			}
			u := motion.SoftEase(clamp01((raw - split) / (1 - split)))
			curX := enterStartX + (anim.newX-enterStartX)*u
			tx := curX - anim.newX
			alpha := clamp01(u * 1.45)
			return gridReflowSnapshot{
				ItemID:       itemID,
				OldRow:       anim.oldRow,
				OldCol:       anim.oldCol,
				NewRow:       rIdx,
				NewCol:       cIdx,
				Phase:        gridReflowCrossEnter,
				Progress:     raw,
				TranslateX:   tx,
				TranslateY:   0,
				OldRowDeltaY: oldRowDeltaY,
				Opacity:      alpha,
				ZIndex:       2,
				Duration:     anim.dur,
				InFlight:     true,
			}

		case gridReflowEnterNew:
			k := motion.SoftEase(raw)
			alpha := k
			if ctrl.hasMovingItems && !anim.fromEmpty {
				alpha = clamp01((raw - 0.35) / 0.65)
			}
			return gridReflowSnapshot{
				ItemID:   itemID,
				OldRow:   anim.oldRow,
				OldCol:   anim.oldCol,
				NewRow:   rIdx,
				NewCol:   cIdx,
				Phase:    gridReflowEnterNew,
				Progress: k,
				Opacity:  alpha,
				ZIndex:   0,
				Duration: anim.dur,
				InFlight: true,
			}
		}

		return gridReflowSnapshot{
			ItemID:   itemID,
			OldRow:   rIdx,
			OldCol:   cIdx,
			NewRow:   rIdx,
			NewCol:   cIdx,
			Phase:    gridReflowIdle,
			Progress: 1,
			Opacity:  1,
		}
	})

	card.Style(
		style.ZIndex(func() int { return snapMemo.Get().ZIndex }),
		ui.LiveOpacity(func() float32 { return snapMemo.Get().Opacity }),
		ui.LivePose(func() style.Transform {
			sn := snapMemo.Get()
			if !sn.InFlight || sn.ReduceMotion {
				return style.Transform{}
			}
			if sn.Phase == gridReflowEnterNew {
				sc := 0.97 + 0.03*sn.Progress
				return style.Transform{Scale: sc}
			}
			if sn.TranslateX == 0 && sn.TranslateY == 0 {
				return style.Transform{}
			}
			return style.Transform{X: sn.TranslateX, Y: sn.TranslateY}
		}),
	)

	ui.Effect(func() {
		emitGridReflowSnapshot(ctrl.gridKey, snapMemo.Get())
	})

	return snapMemo
}

// --- Composited Drawer Continuity ---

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

type drawerRevealOpts struct {
	Open         bool
	ByKeyboard   bool
	ReduceMotion bool
	ResetNow     bool
	StaticExempt bool
	SlideX       float32
	SlideY       float32
}

type drawerRevealState struct {
	initialized     bool
	wasOpen         bool
	dur             time.Duration
	byKeyboard      bool
	reduceMotionRun bool
	staticExempt    bool
	slideX          float32
	slideY          float32
}

type drawerRevealController struct {
	Snapshot *ui.Memo[drawerRevealSnapshot]
}

func (c *drawerRevealController) Snap() drawerRevealSnapshot {
	if c == nil || c.Snapshot == nil {
		return drawerRevealSnapshot{}
	}
	return c.Snapshot.Get()
}

func (c *drawerRevealController) SnapPeek() drawerRevealSnapshot {
	if c == nil || c.Snapshot == nil {
		return drawerRevealSnapshot{}
	}
	return c.Snapshot.Peek()
}

// newDrawerReveal creates a reactive drawerRevealController driving GPU-only composited
// slide/fade transitions for bottom and narrow overlay drawers without animating layout
// width/height:
//   - Normal motion: slides along motion.SoftEase at full Opacity=1.0 (opaque panel, no
//     underlying text bleed-through), shorter on keyboard triggers, mid-flight reversals
//     take over seamlessly from the live progress frame with proportional duration.
//   - ReduceMotion: removes all displacement (TranslateX/Y == 0) and performs a 150ms pure
//     opacity fade (0 <-> 1).
//   - Static exemption (window resize / breakpoint change) & ResetNow: snaps immediately.
func newDrawerReveal(key string, optsFn func() drawerRevealOpts) *drawerRevealController {
	c := ui.Current()
	initOpts := drawerRevealOpts{}
	if optsFn != nil {
		initOpts = ui.Untrack(optsFn)
	}
	initProg := boolToF32(initOpts.Open)
	progAnim := ui.NewAnimated(initProg, ui.Animation{Duration: drawerOpenDur, Ease: motion.SoftEase})
	rev := ui.NewSignal[uint64](0)
	st := &drawerRevealState{
		wasOpen:         initOpts.Open,
		reduceMotionRun: initOpts.ReduceMotion,
		slideX:          initOpts.SlideX,
		slideY:          initOpts.SlideY,
	}

	if optsFn != nil {
		type drawerWatchKey struct {
			opts drawerRevealOpts
			osRM bool
		}
		ui.Watch(func() drawerWatchKey {
			o := optsFn()
			osRM := c.Preferences().ReduceMotion
			return drawerWatchKey{opts: o, osRM: osRM}
		}, func(cur, _ drawerWatchKey) {
			o := cur.opts
			rm := o.ReduceMotion || cur.osRM
			st.slideX = o.SlideX
			st.slideY = o.SlideY

			if !st.initialized {
				st.initialized = true
				st.wasOpen = o.Open
				st.reduceMotionRun = rm
				st.staticExempt = o.StaticExempt
				progAnim.Jump(boolToF32(o.Open))
				rev.Set(rev.Peek() + 1)
				return
			}

			if o.ResetNow || o.StaticExempt {
				st.wasOpen = o.Open
				st.byKeyboard = false
				st.reduceMotionRun = rm
				st.staticExempt = o.StaticExempt
				st.dur = 0
				progAnim.Jump(boolToF32(o.Open))
				rev.Set(rev.Peek() + 1)
				return
			}

			st.staticExempt = false
			if o.Open != st.wasOpen {
				curProg := clamp01(progAnim.Peek())
				toProg := boolToF32(o.Open)
				st.wasOpen = o.Open
				st.byKeyboard = o.ByKeyboard
				st.reduceMotionRun = rm

				baseDur := drawerOpenDur
				switch {
				case rm:
					baseDur = reduceMotionFadeDur
				case o.Open && o.ByKeyboard:
					baseDur = drawerKeyOpenDur
				case !o.Open:
					baseDur = drawerCloseDur
				}
				span := absF32(toProg - curProg)
				switch {
				case span < 0.01:
					st.dur = 0
					progAnim.Jump(toProg)
				case span < 0.99:
					scaled := time.Duration(float64(baseDur) * float64(span))
					if scaled < 60*time.Millisecond {
						scaled = 60 * time.Millisecond
					}
					st.dur = scaled
					ease := motion.SoftEase
					if rm {
						ease = ui.EaseOut
					}
					progAnim.Animate(toProg, ui.Animation{Duration: scaled, Ease: ease, NonMotion: rm})
				default:
					st.dur = baseDur
					ease := motion.SoftEase
					if rm {
						ease = ui.EaseOut
					}
					progAnim.Animate(toProg, ui.Animation{Duration: baseDur, Ease: ease, NonMotion: rm})
				}
				rev.Set(rev.Peek() + 1)
				return
			}
			rev.Set(rev.Peek() + 1)
		})
	}

	snapMemo := ui.NewMemo(func() drawerRevealSnapshot {
		prog := clamp01(progAnim.Get())
		inFlight := !progAnim.Settled()
		_ = rev.Get()

		open := st.wasOpen
		rm := st.reduceMotionRun
		if st.staticExempt {
			return drawerRevealSnapshot{
				Key:          key,
				Open:         open,
				Progress:     prog,
				Opacity:      prog,
				ScrimAlpha:   prog,
				Mounted:      open,
				SettledOpen:  open,
				InFlight:     false,
				ReduceMotion: rm,
				StaticExempt: true,
			}
		}

		mounted := open || inFlight || prog > 0.005
		settledOpen := open && !inFlight && prog >= 0.995

		if !mounted {
			return drawerRevealSnapshot{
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
			}
		}
		if settledOpen {
			return drawerRevealSnapshot{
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
			}
		}
		if rm {
			return drawerRevealSnapshot{
				Key:          key,
				Open:         open,
				Progress:     prog,
				TranslateX:   0,
				TranslateY:   0,
				Opacity:      prog,
				ScrimAlpha:   prog,
				Mounted:      true,
				SettledOpen:  false,
				InFlight:     inFlight,
				Duration:     reduceMotionFadeDur,
				KeyboardRun:  st.byKeyboard,
				ReduceMotion: true,
			}
		}

		// Normal composited slide: keep expanded drawer surface fully opaque (Opacity=1)
		// so underlying conversation text never bleeds through during travel.
		return drawerRevealSnapshot{
			Key:          key,
			Open:         open,
			Progress:     prog,
			TranslateX:   (1 - prog) * st.slideX,
			TranslateY:   (1 - prog) * st.slideY,
			Opacity:      1,
			ScrimAlpha:   prog,
			Mounted:      true,
			SettledOpen:  false,
			InFlight:     inFlight,
			Duration:     st.dur,
			KeyboardRun:  st.byKeyboard,
			ReduceMotion: false,
		}
	})

	ui.Effect(func() {
		emitDrawerRevealSnapshot(key, snapMemo.Get())
	})

	return &drawerRevealController{Snapshot: snapMemo}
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

// --- Modal Accessibility Telemetry ---

// modalA11ySnapshot exposes modal/dialog transition properties to Section 5 audit tests.
type modalA11ySnapshot struct {
	Key             string
	Duration        time.Duration
	HasDisplacement bool
	ReduceMotion    bool
}

func emitModalA11ySnapshot(key string, tr style.Attr, reduceMotion bool) {
	if testModalA11yObserver == nil {
		return
	}
	m := lookupTransitionMeta(tr, reduceMotion)
	testModalA11yObserver(key, modalA11ySnapshot{
		Key:             key,
		Duration:        m.Duration,
		HasDisplacement: m.HasDisplacement,
		ReduceMotion:    reduceMotion,
	})
}

// --- Quota Indicators & Reveal Choreography ---

// quotaSpinnerIcon renders a smoothly rotating LoaderCircle while active and
// switches cleanly back to a static idleIcon (0 FPS) once settled or under ReduceMotion.
func (s *desktop) quotaSpinnerIcon(
	size float32,
	col func() style.Color,
	active func() bool,
	idleIcon *ui.SVG,
	reduceMotion func() bool,
) {
	ui.Show(active, func() {
		ui.Show(func() bool {
			rm := s.reduceMotion()
			if reduceMotion != nil && reduceMotion() {
				rm = true
			}
			return !rm && !s.themeWaveActive()
		}, func() {
			spin := ui.Loop(900*time.Millisecond, ui.Linear)
			ui.Icon(kubai.LoaderCircle()).Style(
				style.FontSize(size),
				style.TextColor(col),
				style.NoShrink(true),
				ui.LivePose(func() style.Transform {
					return style.Transform{Rotate: spin.Get() * 360}
				}),
			)
		}, func() {
			ui.Icon(kubai.LoaderCircle()).Style(
				style.FontSize(size),
				style.TextColor(col),
				style.NoShrink(true),
			)
		})
	}, func() {
		ui.Icon(idleIcon).Style(
			style.FontSize(size),
			style.TextColor(col),
			style.NoShrink(true),
		)
	})
}

// quotaQueryShimmerBarOn renders a compact 3px indeterminate sweeping accent bar
// wrapped in a smooth height disclosure while a provider quota query is in flight.
// Runs paint-only at 30 FPS while active and settles strictly to 0 FPS when done.
func (s *desktop) quotaQueryShimmerBarOn(
	pal func() palette,
	key string,
	active, reduceMotion func() bool,
	topPad, bottomPad float32,
) {
	var startAt time.Time
	var isActive bool
	var isRM bool

	s.animatedDisclosure(key+"-shimmer-fold", active, reduceMotion, func() {
		wrap := ui.Box().Style(
			style.Width(style.Fill),
			style.Padding(topPad, 0, bottomPad, 0),
			style.NoShrink(true),
		)
		wrap.Children(func() {
			track := ui.Box().Key(key+"-shimmer-track").Style(
				style.Width(style.Fill),
				style.Height(3),
				style.NoShrink(true),
			)
			ui.Effect(func() {
				c := ui.Current()
				act := active != nil && active()
				rm := s.reduceMotionIn(c) || s.themeWaveActive()
				if reduceMotion != nil && reduceMotion() {
					rm = true
				}
				if pal != nil {
					_ = pal()
				}
				if act && startAt.IsZero() {
					startAt = c.Now()
				} else if !act {
					startAt = time.Time{}
				}
				isActive = act
				isRM = rm
				track.Repaint()
			})
			track.Draw(func(pt *ui.Painter, r ui.Rect) {
				if r.W <= 1 || r.H <= 0.5 || pal == nil {
					return
				}
				p := ui.Untrack(pal)
				rad := r.H / 2
				accent := p.Accent
				trackCol := p.Accent.Alpha(0.14)
				if p.Dark {
					trackCol = p.Accent.Alpha(0.18)
				}
				pt.Fill(r, trackCol, rad)
				if isRM || pt.ReduceMotion() {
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

// quotaRevealHandle exposes reactive entrance timestamps and 0..1 cubic ease-out progress
// when per-runtime quota buckets arrive or finish probing.
type quotaRevealHandle struct {
	EnterAt    *ui.Signal[time.Time]
	RevealProg *ui.Animated
}

// trackQuotaReveal observes per-runtime bucket arrival (!hadBuckets -> hasBuckets)
// and probe completion (wasProbing -> !probing && hasBuckets) using ui.Watch +
// ui.NewAnimated, settling strictly to 1.0 at 0 FPS.
func (s *desktop) trackQuotaReveal(
	hasBuckets, probing, reduceMotion func() bool,
	fallbackEnterAt func() time.Time,
) *quotaRevealHandle {
	c := ui.Current()
	initEnter := time.Time{}
	if fallbackEnterAt != nil {
		initEnter = ui.Untrack(fallbackEnterAt)
	}
	enterAt := ui.NewSignal(initEnter)
	revealProg := ui.NewAnimated(1, ui.Animation{Duration: quotaRevealDur, Ease: cubicEaseOut})

	type quotaStateKey struct {
		hasBuckets bool
		probing    bool
		rm         bool
	}
	initialized := false
	var lastRevealAt time.Time
	ui.Watch(func() quotaStateKey {
		hb := hasBuckets != nil && hasBuckets()
		pr := probing != nil && probing()
		rm := s.reduceMotionIn(c) || s.themeWaveActive()
		if reduceMotion != nil && reduceMotion() {
			rm = true
		}
		return quotaStateKey{hasBuckets: hb, probing: pr, rm: rm}
	}, func(cur, prev quotaStateKey) {
		if !initialized {
			initialized = true
			if cur.rm {
				enterAt.Set(time.Time{})
				revealProg.Jump(1)
			}
			return
		}
		if cur.rm {
			enterAt.Set(time.Time{})
			revealProg.Jump(1)
			return
		}
		justArrived := !prev.hasBuckets && cur.hasBuckets
		justFinishedProbe := prev.probing && !cur.probing && cur.hasBuckets
		if justArrived || justFinishedProbe {
			lastRevealAt = c.Now()
			revealProg.Jump(0)
			revealProg.Animate(1, ui.Animation{Duration: quotaRevealDur, Ease: cubicEaseOut})
		}
		fb := time.Time{}
		if fallbackEnterAt != nil {
			fb = ui.Untrack(fallbackEnterAt)
		}
		if !lastRevealAt.IsZero() && lastRevealAt.After(fb) {
			enterAt.Set(lastRevealAt)
		} else {
			enterAt.Set(fb)
		}
	})

	return &quotaRevealHandle{
		EnterAt:    enterAt,
		RevealProg: revealProg,
	}
}

// queryingQuotaLabel returns a localized short status string for querying states.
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
