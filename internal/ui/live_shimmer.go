package ui

import (
	"math"
	"time"

	"kephal/internal/ui/kubai"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// Live-state motion language
//
// Every "in progress" affordance in the chat (the turn header verb, the active step verb,
// the reasoning "思考中" label, plan / status events and the breathing step glyphs) reads
// one shared clock, so they sweep and breathe in lockstep instead of each element running
// its own out-of-phase loop from the moment it mounted. The sweep itself is deliberately
// calm: the text never drops below a legible resting opacity, the band has a soft
// raised-cosine edge (no hard triangle kinks cutting through CJK glyphs), and each pass is
// followed by a short rest so the label reads as "alive", not as blinking.
const (
	// liveShimmerPeriod is one full cycle: a sweep plus a rest.
	liveShimmerPeriod = 2400 * time.Millisecond
	// liveShimmerSweep is the fraction of the period the band spends crossing the text.
	liveShimmerSweep = 0.62
	// liveShimmerFloor is the resting opacity of shimmering text (still fully legible).
	liveShimmerFloor = 0.55
	// liveShimmerHalf is the band's half-width, in text widths.
	liveShimmerHalf = 0.42
	// liveShimmerFade is how long a label takes to settle from shimmering to solid.
	liveShimmerFade = 280 * time.Millisecond
	// liveShimmerStep paces live shimmer updates at ~30 FPS (via c.After) instead of
	// pinning continuous 120-500Hz full view rebuilds while tasks run.
	liveShimmerStep = 33 * time.Millisecond
)

// liveShimmerPhaseAt maps a wall-clock instant onto the shared cycle, so every live label
// on screen (and every window repaint) agrees on where the band is.
func liveShimmerPhaseAt(now time.Time) float32 {
	p := int64(liveShimmerPeriod)
	ns := ((now.UnixNano() % p) + p) % p
	return float32(ns) / float32(p)
}

// liveShimmerCenter is the band centre, in text widths, at phase: it eases in from just
// left of the text to just right of it during the sweep and parks off-text for the rest.
func liveShimmerCenter(phase float32) float32 {
	t := phase / liveShimmerSweep
	if t >= 1 {
		return 1 + 4*liveShimmerHalf
	}
	e := t * t * (3 - 2*t) // smoothstep: no sudden start or stop
	return -liveShimmerHalf + e*(1+2*liveShimmerHalf)
}

// liveShimmerAlpha is the mask opacity at x (0..1 across the text) for a band at centre;
// amount blends from solid text (0) to the full shimmer (1).
func liveShimmerAlpha(x, center, amount float32) float32 {
	amount = clamp01(amount)
	floor := 1 - amount*(1-liveShimmerFloor)
	d := x - center
	if d < 0 {
		d = -d
	}
	d /= liveShimmerHalf
	if d >= 1 {
		return floor
	}
	w := float32(0.5 + 0.5*math.Cos(math.Pi*float64(d)))
	return floor + (1-floor)*w
}

// liveShimmerMask builds the horizontal alpha mask for one frame of the shimmer.
func liveShimmerMask(phase, amount float32) ui.LinearGradient {
	const samples = 16
	center := liveShimmerCenter(phase)
	stops := make([]ui.GradientStop, 0, samples+1)
	for i := 0; i <= samples; i++ {
		x := float32(i) / samples
		stops = append(stops, ui.GradientStop{Color: s.RGBA(0, 0, 0, liveShimmerAlpha(x, center, amount)), At: x})
	}
	return ui.LinearGradient{Angle: 90, Stops: stops}
}

// liveText renders a status label that shimmers while active and settles in place.
//
// The element key is identical in the active and settled states, so "正在测试" → "运行测试"
// morphs inside one element instead of unmounting a shiny label and mounting a plain one.
// The shimmer amount itself eases out over liveShimmerFade and updates only the retained
// element's mask at ~30 FPS during sweeps (sleeping through the rest period).
func liveText[S ui.StringValue, B1 ui.BoolValue, B2 ui.BoolValue](key string, text S, active B1, reduceMotion B2) ui.Element {
	c := ui.Current()
	el := ui.Text(text).Key(key)
	target := func() float32 {
		sysRM := c.Preferences().ReduceMotion
		act := readBool(active)
		rm := readBool(reduceMotion)
		if act && !rm && !sysRM {
			return 1
		}
		return 0
	}
	amt := ui.AnimateTo(target, ui.Animation{Duration: liveShimmerFade, Ease: ui.EaseInOut})

	var cancel func()
	stopTimer := func() {
		if cancel != nil {
			cancel()
			cancel = nil
		}
	}
	ui.OnCleanup(stopTimer)

	var applyMask func(a float32)
	schedule := func(a float32) {
		stopTimer()
		if !el.Valid() || a <= 0.002 {
			return
		}
		phase := liveShimmerPhaseAt(c.Now())
		delay := liveShimmerStep
		if phase >= liveShimmerSweep {
			rem := time.Duration(float64(1-phase) * float64(liveShimmerPeriod))
			if rem < 16*time.Millisecond {
				rem = 16 * time.Millisecond
			}
			delay = rem
		}
		cancel = c.After(delay, func() {
			cancel = nil
			if !el.Valid() {
				return
			}
			applyMask(amt.Peek())
		})
	}
	applyMask = func(a float32) {
		if a <= 0.002 {
			stopTimer()
			el.Mask()
			return
		}
		phase := liveShimmerPhaseAt(c.Now())
		el.Mask(ui.Mask{Image: liveShimmerMask(phase, a)})
		schedule(a)
	}

	ui.Watch(amt.Get, func(a, _ float32) { applyMask(a) })
	return el
}

// applySettlingShimmerMask smoothly winds down an active shimmer highlight on a
// settled text element in lockstep with the shared live shimmer clock as settle
// progresses 0 → 1, clearing the mask completely at rest (0 FPS / 0 mask cost).
func applySettlingShimmerMask(el ui.Element, settle *ui.Animated) {
	if settle == nil {
		return
	}
	c := ui.Current()
	ui.Watch(settle.Get, func(raw, _ float32) {
		if !el.Valid() {
			return
		}
		a := 1 - ui.EaseInOut(clamp01(raw))
		if a <= 0.002 || raw >= 0.999 {
			el.Mask()
			return
		}
		el.Mask(ui.Mask{Image: liveShimmerMask(liveShimmerPhaseAt(c.Now()), a)})
	})
}

// liveBreathAt computes the shared breathing opacity at a specific wall-clock instant
// without triggering a full view rebuild (suitable for paint-only Draw callbacks).
func liveBreathAt(now time.Time) float32 {
	ph := float64(liveShimmerPhaseAt(now))
	return float32(0.62 + 0.38*(0.5+0.5*math.Cos(2*math.Pi*ph)))
}

func readColorValue[C s.ColorValue](v C) s.Color {
	var zero s.Color
	switch x := any(v).(type) {
	case s.Color:
		return x
	case func() s.Color:
		if x == nil {
			return zero
		}
		return x()
	case *ui.Signal[s.Color]:
		if x == nil {
			return zero
		}
		return x.Get()
	case *ui.Memo[s.Color]:
		if x == nil {
			return zero
		}
		return x.Get()
	default:
		return zero
	}
}

// paintSpinningIcon renders a continuously rotating vector icon purely inside a retained
// Painter.Draw callback paced at 30 FPS (paint-only, ZERO view rebuilds).
func paintSpinningIcon[C s.ColorValue, B ui.BoolValue](key string, icon *ui.SVG, boxSize, iconSize float32, color C, period time.Duration, reduceMotion B) ui.Element {
	if icon == nil {
		icon = kubai.Loader()
	}
	if boxSize <= 0 {
		boxSize = iconSize
	}
	if period <= 0 {
		period = 1100 * time.Millisecond
	}
	var box ui.Element
	if key != "" {
		box = ui.Box().Key(key)
	} else {
		box = ui.Box()
	}
	box.Style(
		s.Width(boxSize), s.Height(boxSize),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
	)
	_, staticCol := any(color).(s.Color)
	_, staticRM := any(reduceMotion).(bool)
	if !staticCol || !staticRM {
		ui.Effect(func() {
			_ = readColorValue(color)
			_ = readBool(reduceMotion)
			box.Repaint()
		})
	}
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		ir := ui.Rect{
			X: r.X + (r.W-iconSize)*0.5,
			Y: r.Y + (r.H-iconSize)*0.5,
			W: iconSize,
			H: iconSize,
		}
		col := ui.Untrack(func() s.Color { return readColorValue(color) })
		rm := ui.Untrack(func() bool { return readBool(reduceMotion) }) || pt.Preferences().ReduceMotion
		if rm {
			pt.Icon(icon, ir, col)
			return
		}
		p := int64(period)
		ns := ((pt.Now().UnixNano() % p) + p) % p
		deg := float32(ns) / float32(p) * 360
		cx, cy := r.X+r.W*0.5, r.Y+r.H*0.5
		pt.Transform(ui.Rotation(deg).Around(cx, cy), func() {
			pt.Icon(icon, ir, col)
		})
		pt.AnimationFrameRate(30)
	})
	return box
}

// paintBreathingIcon renders a gently breathing vector icon purely inside a retained
// Painter.Draw callback paced at 30 FPS (paint-only, ZERO view rebuilds).
func paintBreathingIcon[C s.ColorValue, B ui.BoolValue](key string, icon *ui.SVG, boxSize, iconSize float32, color C, reduceMotion B) ui.Element {
	if icon == nil {
		icon = kubai.Terminal()
	}
	if boxSize <= 0 {
		boxSize = iconSize
	}
	var box ui.Element
	if key != "" {
		box = ui.Box().Key(key)
	} else {
		box = ui.Box()
	}
	box.Style(
		s.Width(boxSize), s.Height(boxSize),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
	)
	_, staticCol := any(color).(s.Color)
	_, staticRM := any(reduceMotion).(bool)
	if !staticCol || !staticRM {
		ui.Effect(func() {
			_ = readColorValue(color)
			_ = readBool(reduceMotion)
			box.Repaint()
		})
	}
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		ir := ui.Rect{
			X: r.X + (r.W-iconSize)*0.5,
			Y: r.Y + (r.H-iconSize)*0.5,
			W: iconSize,
			H: iconSize,
		}
		col := ui.Untrack(func() s.Color { return readColorValue(color) })
		rm := ui.Untrack(func() bool { return readBool(reduceMotion) }) || pt.Preferences().ReduceMotion
		if rm {
			pt.Icon(icon, ir, col)
			return
		}
		pt.Icon(icon, ir, col.Alpha(liveBreathAt(pt.Now())))
		pt.AnimationFrameRate(30)
	})
	return box
}

// reasoningNarrationIcon is the colour of a settled reasoning row's Brain glyph: a step
// quieter than tool icons, so thoughts sit between the action rows as narration.
func reasoningNarrationIcon(p palette) s.Color {
	return p.TextSubtle.Alpha(0.85)
}
