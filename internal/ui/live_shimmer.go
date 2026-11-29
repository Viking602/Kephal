package ui

import (
	"math"
	"time"

	"vortex/internal/ui/kubai"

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
	// pinning rt.animating=true at 120-500Hz full view rebuilds while tasks run.
	liveShimmerStep = 33 * time.Millisecond
)

// livePhase returns the shared live-motion phase in [0, 1) and schedules the next paced
// step via c.After (30 FPS during the sweep, sleeping through the 912ms rest period) so
// active runs never saturate high-refresh displays with 240-500Hz full view rebuilds.
func livePhase(c *ui.Context) float32 {
	phase := liveShimmerPhaseAt(c.Now())
	if phase >= liveShimmerSweep {
		rem := time.Duration(float64(1-phase) * float64(liveShimmerPeriod))
		if rem < 16*time.Millisecond {
			rem = 16 * time.Millisecond
		}
		c.After(rem)
	} else {
		c.After(liveShimmerStep)
	}
	return phase
}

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
		stops = append(stops, ui.GradientStop{Color: ui.RGBA(0, 0, 0, liveShimmerAlpha(x, center, amount)), At: x})
	}
	return ui.LinearGradient{Angle: 90, Stops: stops}
}

// liveText renders a status label that shimmers while active and settles in place.
//
// The element key is identical in the active and settled states, so "正在测试" → "运行测试"
// morphs inside one element instead of unmounting a shiny label and mounting a plain one
// (the old swap jumped straight from 28% to 100% opacity, which read as a flash). The
// shimmer amount itself eases out over liveShimmerFade.
func liveText(c *ui.Context, key, text string, active, reduceMotion bool) ui.Element {
	el := ui.Text(c.Key(key), text)
	target := float32(0)
	if active && !reduceMotion {
		target = 1
	}
	amt := el.AnimateWith("live-shine", target, liveShimmerFade, ui.EaseInOut)
	if amt > 0.002 {
		el.MaskLinearGradient(liveShimmerMask(livePhase(c), amt))
	}
	return el
}

// liveBreathAt computes the shared breathing opacity at a specific wall-clock instant
// without triggering a full view rebuild (suitable for paint-only Draw callbacks).
func liveBreathAt(now time.Time) float32 {
	ph := float64(liveShimmerPhaseAt(now))
	return float32(0.62 + 0.38*(0.5+0.5*math.Cos(2*math.Pi*ph)))
}

// liveBreath is the shared breathing opacity for live glyphs, peaking as each shimmer
// sweep starts so icon and label pulse together.
func liveBreath(c *ui.Context) float32 {
	c.After(liveShimmerStep)
	return liveBreathAt(c.Now())
}

// paintSpinningIcon renders a continuously rotating vector icon purely inside a retained
// Painter.Draw callback paced at 30 FPS (MyGo repaintParts, ZERO s.view() rebuilds).
func paintSpinningIcon(c *ui.Context, key string, icon *ui.SVG, boxSize, iconSize float32, color ui.Color, period time.Duration, reduceMotion bool) ui.Element {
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
		box = ui.Box(c.Key(key))
	} else {
		box = ui.Box(c)
	}
	box.Size(boxSize, boxSize).Center().Shrink(0)
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		ir := ui.Rect{
			X: r.X + (r.W-iconSize)*0.5,
			Y: r.Y + (r.H-iconSize)*0.5,
			W: iconSize,
			H: iconSize,
		}
		if reduceMotion {
			pt.Icon(icon, ir, color)
			return
		}
		p := int64(period)
		ns := ((pt.Now().UnixNano() % p) + p) % p
		deg := float32(ns) / float32(p) * 360
		cx, cy := r.X+r.W*0.5, r.Y+r.H*0.5
		pt.Transform(ui.Rotation(deg), cx, cy, func() {
			pt.Icon(icon, ir, color)
		})
		pt.AnimationFrameRate(30)
	})
	return box
}

// paintBreathingIcon renders a gently breathing vector icon purely inside a retained
// Painter.Draw callback paced at 30 FPS (MyGo repaintParts, ZERO s.view() rebuilds).
func paintBreathingIcon(c *ui.Context, key string, icon *ui.SVG, boxSize, iconSize float32, color ui.Color, reduceMotion bool) ui.Element {
	if icon == nil {
		icon = kubai.Terminal()
	}
	if boxSize <= 0 {
		boxSize = iconSize
	}
	var box ui.Element
	if key != "" {
		box = ui.Box(c.Key(key))
	} else {
		box = ui.Box(c)
	}
	box.Size(boxSize, boxSize).Center().Shrink(0)
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		ir := ui.Rect{
			X: r.X + (r.W-iconSize)*0.5,
			Y: r.Y + (r.H-iconSize)*0.5,
			W: iconSize,
			H: iconSize,
		}
		if reduceMotion {
			pt.Icon(icon, ir, color)
			return
		}
		pt.Icon(icon, ir, color.Alpha(liveBreathAt(pt.Now())))
		pt.AnimationFrameRate(30)
	})
	return box
}

// reasoningNarrationIcon is the colour of a settled reasoning row's Brain glyph: a step
// quieter than tool icons, so thoughts sit between the action rows as narration.
func reasoningNarrationIcon(p palette) ui.Color {
	return p.TextSubtle.Alpha(0.85)
}

// traceSpineColor is the whisper-soft 1.5px vertical editorial thread connecting
// thinking blocks and tool calls inside a live or expanded trace.
func traceSpineColor(p palette, live bool) ui.Color {
	if live {
		if p.Dark {
			return p.RunAccent.Alpha(0.34)
		}
		return p.RunAccent.Alpha(0.30)
	}
	if p.Spring && !p.Dark {
		return ui.Hex("#DFD9C9")
	}
	if p.Dark {
		return p.Border.Alpha(0.55)
	}
	return p.BorderSubtle.Alpha(0.95)
}
