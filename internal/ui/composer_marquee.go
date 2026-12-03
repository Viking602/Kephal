package ui

import (
	"math"
	"time"

	"github.com/egoist/mygo/ui"
)

const (
	// composerMarqueeSweepDuration is how long the one-shot focus activation sweep takes.
	composerMarqueeSweepDuration = 2600 * time.Millisecond
	// composerMarqueeStartPhase starts the activation sweep near the top-left corner (cursor side).
	composerMarqueeStartPhase = float32(0.84)
	// composerMarqueeBeamLen is the perimeter fraction spanned by each luminous comet tail.
	composerMarqueeBeamLen = float32(0.26)
	// composerMarqueeLeadLen is the soft leading fade-out fraction ahead of each comet head.
	composerMarqueeLeadLen = float32(0.055)
)

type composerMarqueeColors struct {
	baseRim ui.Color
	beam1   [4]ui.Color // tail -> mid -> hot core -> leading tip
	beam2   [4]ui.Color // opposing companion beam: tail -> mid -> hot core -> leading tip
}

func composerMarqueePalette(p palette) composerMarqueeColors {
	if p.Mono {
		if p.Dark {
			return composerMarqueeColors{
				baseRim: ui.RGBA(255, 255, 255, 0.16),
				beam1: [4]ui.Color{
					ui.Hex("#52525B"),
					ui.Hex("#8E8E96"),
					ui.Hex("#D4D4DC"),
					ui.Hex("#F4F4F6"),
				},
				beam2: [4]ui.Color{
					ui.Hex("#3F3F46"),
					ui.Hex("#71717A"),
					ui.Hex("#B4B4BC"),
					ui.Hex("#E4E4E7"),
				},
			}
		}
		return composerMarqueeColors{
			baseRim: ui.RGBA(38, 38, 42, 0.24),
			beam1: [4]ui.Color{
				ui.Hex("#52525B"),
				ui.Hex("#2F2F33"),
				ui.Hex("#18181B"),
				ui.Hex("#6B6B73"),
			},
			beam2: [4]ui.Color{
				ui.Hex("#71717A"),
				ui.Hex("#3F3F46"),
				ui.Hex("#27272A"),
				ui.Hex("#8E8E96"),
			},
		}
	}
	if p.Spring {
		if p.Dark {
			return composerMarqueeColors{
				baseRim: ui.Hex("#38C6B4").Alpha(0.20),
				beam1: [4]ui.Color{
					ui.Hex("#248F83"),
					ui.Hex("#34D399"),
					ui.Hex("#E3C27A"),
					ui.Hex("#A7F3D0"),
				},
				beam2: [4]ui.Color{
					ui.Hex("#CBB27D"),
					ui.Hex("#2DD4BF"),
					ui.Hex("#5EEAD4"),
					ui.Hex("#F3DC9F"),
				},
			}
		}
		return composerMarqueeColors{
			baseRim: ui.Hex("#248F83").Alpha(0.24),
			beam1: [4]ui.Color{
				ui.Hex("#248F83"),
				ui.Hex("#14B8A6"),
				ui.Hex("#D4AE62"),
				ui.Hex("#2BD4BD"),
			},
			beam2: [4]ui.Color{
				ui.Hex("#CBB27D"),
				ui.Hex("#248F83"),
				ui.Hex("#22C5AC"),
				ui.Hex("#DFBA6D"),
			},
		}
	}
	if p.Nebula {
		baseA := float32(0.22)
		if p.Dark {
			baseA = 0.25
		}
		return composerMarqueeColors{
			baseRim: p.PrimaryFill.Alpha(baseA),
			beam1: [4]ui.Color{
				ui.Hex("#8B5CF6"),
				ui.Hex("#22D3EE"),
				ui.Hex("#F472B6"),
				ui.Hex("#A5F3FC"),
			},
			beam2: [4]ui.Color{
				ui.Hex("#F472B6"),
				ui.Hex("#8B5CF6"),
				ui.Hex("#38BDF8"),
				ui.Hex("#DDD6FE"),
			},
		}
	}
	hi := p.Accent.Mix(ui.Hex("#FFFFFF"), 0.36)
	if p.Dark {
		hi = p.Accent.Mix(ui.Hex("#FFFFFF"), 0.45)
	}
	return composerMarqueeColors{
		baseRim: p.Accent.Alpha(0.22),
		beam1:   [4]ui.Color{p.Accent, p.Primary, hi, p.Accent},
		beam2:   [4]ui.Color{p.Primary, p.Accent, hi, p.Primary},
	}
}

func smoothStep01(x float32) float32 {
	t := clamp01(x)
	return t * t * (3 - 2*t)
}

// composerActivationMarqueeState computes the one-shot focus activation marquee phase and
// cross-fade weights between the traveling marquee ribbon and the steady focused glow ring.
//   - On focus activation: sweeps briskly around the perimeter once (sweepT 0 -> 1), then
//     smoothly dissolves into the steady focused glow (marqueeAlpha -> 0, steadyAlpha -> 1).
//   - Once settled (sweepT == 1): marqueeAlpha is 0 and steadyAlpha holds at 1 (no extra frames).
//   - On blur (focused == false): marquee stays off while steadyAlpha fades cleanly with focusT.
func composerActivationMarqueeState(focused bool, focusT, sweepT float32) (phase, marqueeAlpha, steadyAlpha float32) {
	ft := clamp01(focusT)
	if ft <= 0.005 {
		return composerMarqueeStartPhase, 0, 0
	}
	if !focused {
		return composerMarqueeStartPhase, 0, ft
	}
	st := clamp01(sweepT)
	if st >= 0.999 {
		return composerMarqueeStartPhase, 0, ft
	}

	// Calm, unhurried glide curve: smooth gentle ease-in-out blended with linear motion
	// so the beam never darts abruptly on click and decelerates gracefully into steady glow.
	easedLap := 0.60*smoothStep01(st) + 0.40*st
	phase = composerMarqueeStartPhase + easedLap

	// Marquee bloom envelope: gentle fade-in [0..0.08], serene full glide [0.08..0.76], soft melt [0.76..1.0].
	var env float32
	switch {
	case st < 0.08:
		env = smoothStep01(st / 0.08)
	case st <= 0.76:
		env = 1
	default:
		env = 1 - smoothStep01((st-0.76)/0.24)
	}
	marqueeAlpha = ft * env

	// Steady glow wakes gently underneath and reaches full brightness as the marquee melts away.
	steadyAlpha = ft * (0.25 + 0.75*smoothStep01(st/0.88))
	return phase, marqueeAlpha, steadyAlpha
}

// composerPerimeterAngle maps a uniform clockwise perimeter fraction [0, 1) (starting at
// top-center / 12 o'clock) on a w x h box to its conic angle in degrees [0, 360) clockwise
// from upwards. Mapping stops through this function keeps the marquee beam at constant visual
// speed and constant pixel length on wide composer boxes instead of racing across long edges.
func composerPerimeterAngle(w, h, frac float32) float32 {
	if w <= 0 || h <= 0 {
		return 0
	}
	f := float64(frac)
	f -= math.Floor(f)
	perim := 2 * (float64(w) + float64(h))
	d := f * perim
	hw := float64(w) * 0.5
	hh := float64(h) * 0.5

	var x, y float64
	switch {
	case d < hw:
		x, y = d, -hh
	case d < hw+float64(h):
		x, y = hw, -hh+(d-hw)
	case d < hw+float64(h)+float64(w):
		x, y = hw-(d-hw-float64(h)), hh
	case d < hw+2*float64(h)+float64(w):
		x, y = -hw, hh-(d-hw-float64(h)-float64(w))
	default:
		x, y = -hw+(d-hw-2*float64(h)-float64(w)), -hh
	}

	deg := math.Atan2(x, -y) * 180 / math.Pi
	if deg < 0 {
		deg += 360
	}
	return float32(deg)
}

// composerMarqueeGradient constructs a strictly-sorted dual-beam Oklab ConicGradient whose
// stops track constant perimeter arc-length at the given phase.
func composerMarqueeGradient(w, h, phase, intensity float32, pal composerMarqueeColors, alphaScale, baseRimScale float32) ui.ConicGradient {
	k := clamp01(intensity) * alphaScale
	baseCol := pal.baseRim.Alpha(clamp01(intensity) * baseRimScale)
	baseAngle := composerPerimeterAngle(w, h, phase-composerMarqueeBeamLen)

	atFor := func(frac float32) float32 {
		delta := composerPerimeterAngle(w, h, frac) - baseAngle
		for delta < 0 {
			delta += 360
		}
		for delta >= 360 {
			delta -= 360
		}
		return delta / 360
	}

	b1 := pal.beam1
	b2 := pal.beam2
	stops := []ui.GradientStop{
		// Primary luminous comet
		{Color: baseCol, At: 0},
		{Color: b1[0].Alpha(0.50 * k), At: atFor(phase - composerMarqueeBeamLen*0.74)},
		{Color: b1[1].Alpha(0.88 * k), At: atFor(phase - composerMarqueeBeamLen*0.42)},
		{Color: b1[2].Alpha(1.00 * k), At: atFor(phase - composerMarqueeBeamLen*0.14)},
		{Color: b1[3].Alpha(0.94 * k), At: atFor(phase)},
		{Color: baseCol, At: atFor(phase + composerMarqueeLeadLen)},
		// 180-degree opposing companion comet (keeps top & bottom balanced on wide boxes)
		{Color: baseCol, At: atFor(phase + 0.5 - composerMarqueeBeamLen)},
		{Color: b2[0].Alpha(0.42 * k), At: atFor(phase + 0.5 - composerMarqueeBeamLen*0.74)},
		{Color: b2[1].Alpha(0.74 * k), At: atFor(phase + 0.5 - composerMarqueeBeamLen*0.42)},
		{Color: b2[2].Alpha(0.86 * k), At: atFor(phase + 0.5 - composerMarqueeBeamLen*0.14)},
		{Color: b2[3].Alpha(0.78 * k), At: atFor(phase + 0.5)},
		{Color: baseCol, At: atFor(phase + 0.5 + composerMarqueeLeadLen)},
		{Color: baseCol, At: 1},
	}

	return ui.ConicGradient{
		Stops:  stops,
		Center: ui.Point{X: 0.5, Y: 0.5},
		Angle:  baseAngle,
		Oklab:  true,
	}
}

// roundedRectPath builds a closed clockwise rounded-rectangle vector path whose mask is
// automatically cached by MyGo's GPU path cache whenever dimensions stay steady.
func roundedRectPath(r ui.Rect, rad float32) *ui.Path {
	const kappa = float32(0.5522847498)
	maxRad := min(r.W, r.H) * 0.5
	if rad > maxRad {
		rad = maxRad
	}
	if rad < 0 {
		rad = 0
	}
	c := rad * kappa
	x0, y0, x1, y1 := r.X, r.Y, r.X+r.W, r.Y+r.H

	p := &ui.Path{}
	p.MoveTo(x0+rad, y0)
	p.LineTo(x1-rad, y0)
	if rad > 0 {
		p.CubeTo(x1-rad+c, y0, x1, y0+rad-c, x1, y0+rad)
	}
	p.LineTo(x1, y1-rad)
	if rad > 0 {
		p.CubeTo(x1, y1-rad+c, x1-rad+c, y1, x1-rad, y1)
	}
	p.LineTo(x0+rad, y1)
	if rad > 0 {
		p.CubeTo(x0+rad-c, y1, x0, y1-rad+c, x0, y1-rad)
	}
	p.LineTo(x0, y0+rad)
	if rad > 0 {
		p.CubeTo(x0, y0+rad-c, x0+rad-c, y0, x0+rad, y0)
	}
	return p.Close()
}

func insetRect(r ui.Rect, d float32) ui.Rect {
	return ui.Rect{X: r.X + d, Y: r.Y + d, W: max(0, r.W-2*d), H: max(0, r.H-2*d)}
}

// paintComposerSteadyFocusRing paints the calm steady illuminated focus ring that remains
// active after the one-shot activation marquee completes.
func paintComposerSteadyFocusRing(pt *ui.Painter, r ui.Rect, rad float32, p palette, alpha float32) {
	a := clamp01(alpha)
	if a <= 0.005 || r.W < 16 || r.H < 16 {
		return
	}
	if p.Spring {
		strokeA, haloA := float32(0.46)*a, float32(0.14)*a
		topA1, topA2 := float32(0.75)*a, float32(0.85)*a
		if p.Dark {
			strokeA, haloA = 0.34*a, 0.09*a
			topA1, topA2 = 0.46*a, 0.50*a
		}
		pt.Stroke(r, p.AccentFill.Alpha(strokeA), rad, 1.2)
		pt.Stroke(insetRect(r, -1.5), p.AccentFill.Alpha(haloA), rad+1.5, 2.0)
		if r.W > 64 {
			pt.FillGradient(ui.Rect{X: r.X + 24, Y: r.Y, W: r.W - 48, H: 1.6}, ui.LinearGradient{
				Angle: 90,
				Stops: []ui.GradientStop{
					{Color: ui.Hex("#248F83").Alpha(0), At: 0},
					{Color: ui.Hex("#248F83").Alpha(topA1), At: 0.32},
					{Color: ui.Hex("#CBB27D").Alpha(topA2), At: 0.68},
					{Color: ui.Hex("#CBB27D").Alpha(0), At: 1},
				},
			}, 1)
		}
		return
	}
	if p.Nebula {
		pt.Stroke(r, p.PrimaryFill.Alpha(0.42*a), rad, 1.3)
		pt.Stroke(insetRect(r, -1.5), p.PrimaryFill.Alpha(0.14*a), rad+1.5, 2.5)
		return
	}
	pt.Stroke(r, p.Accent.Alpha(0.50*a), rad, 1.2)
	pt.Stroke(insetRect(r, -1.5), p.Accent.Alpha(0.14*a), rad+1.5, 2.0)
}

// paintComposerFocusGlow renders the steady focused ring layered with the one-shot
// activation marquee ribbon that sweeps once on focus and then settles cleanly to steady glow.
func paintComposerFocusGlow(pt *ui.Painter, r ui.Rect, rad float32, p palette, focused bool, focusT, sweepT float32) {
	if r.W < 16 || r.H < 16 {
		return
	}
	phase, marqueeAlpha, steadyAlpha := composerActivationMarqueeState(focused, focusT, sweepT)
	if steadyAlpha > 0.005 {
		paintComposerSteadyFocusRing(pt, r, rad, p, steadyAlpha)
	}
	if marqueeAlpha > 0.005 {
		paintComposerFocusMarqueeAtPhase(pt, r, rad, p, marqueeAlpha, phase)
	}
}

func paintComposerFocusMarqueeAtPhase(pt *ui.Painter, r ui.Rect, rad float32, p palette, intensity, phase float32) {
	pal := composerMarqueePalette(p)
	wideAlpha, outerAlpha, midAlpha, coreAlpha := float32(0.09), float32(0.17), float32(0.32), float32(0.95)
	if p.Dark {
		wideAlpha, outerAlpha, midAlpha, coreAlpha = 0.12, 0.22, 0.38, 0.96
	}

	// 1. Wide feathered optical bloom (softest outermost scatter around moving beams only)
	wideR := insetRect(r, -2.0)
	pt.StrokePathConicGradient(roundedRectPath(wideR, rad+2.0), 7.4,
		composerMarqueeGradient(wideR.W, wideR.H, phase, intensity, pal, wideAlpha, 0))

	// 2. Inner feathered bloom halo (glides along with the two marquee beams)
	outerR := insetRect(r, -1.0)
	pt.StrokePathConicGradient(roundedRectPath(outerR, rad+1.0), 4.4,
		composerMarqueeGradient(outerR.W, outerR.H, phase, intensity, pal, outerAlpha, 0))

	// 3. Liquid-glass refraction aura hugging the card edge
	midR := insetRect(r, -0.2)
	pt.StrokePathConicGradient(roundedRectPath(midR, rad+0.2), 2.5,
		composerMarqueeGradient(midR.W, midR.H, phase, intensity, pal, midAlpha, 0.18))

	// 4. Crisp marquee core filament gliding smoothly along the rounded border
	coreR := insetRect(r, 0.55)
	pt.StrokePathConicGradient(roundedRectPath(coreR, max(0, rad-0.55)), 1.55,
		composerMarqueeGradient(coreR.W, coreR.H, phase, intensity, pal, coreAlpha, 0.35))
}
