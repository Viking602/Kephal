package ui

import (
	"math"
	"time"

	"github.com/egoist/mygo/ui"
)

const themeWaveDuration = 380 * time.Millisecond

var themeWaveEase = ui.CubicBezier(0.22, 0.85, 0.32, 1.0)

type themeWaveState struct {
	active      bool
	startedAt   time.Time
	originX     float32
	originY     float32
	fromPalette palette
	toDark      bool
}

func (w *themeWaveState) clear() {
	*w = themeWaveState{}
}

// toggleAppearanceFrom flips Light <-> Dark immediately (0ms latency) with an
// outward circular GPU reveal wave radiating from btnRect's center.
// Respects ReduceMotion with an instantaneous switch.
func (s *desktop) toggleAppearanceFrom(c *ui.Context, p palette, btnRect ui.Rect) {
	nextDark := !p.Dark
	nextAppearance := "dark"
	if !nextDark {
		nextAppearance = "light"
	}

	winW, winH := c.Size()
	ox, oy := float32(28), max(float32(28), winH-56)
	if btnRect.W > 0 && btnRect.H > 0 {
		ox = btnRect.X + btnRect.W/2
		oy = btnRect.Y + btnRect.H/2
	} else if winW > 0 {
		ox = clampF32(ox, 1, winW-1)
	}

	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	s.themeWave.clear()
	s.prefs.Appearance = nextAppearance
	if reduceMotion {
		return
	}

	s.themeWave = themeWaveState{
		active:      true,
		originX:     ox,
		originY:     oy,
		fromPalette: p,
		toDark:      nextDark,
	}
}

func maxCornerDist(ox, oy, w, h float32) float32 {
	dx := max(ox, w-ox)
	dy := max(oy, h-oy)
	return float32(math.Hypot(float64(dx), float64(dy)))
}

// renderThemeRevealWave draws the 100% GPU-native expanding circular Light <-> Dark
// transition overlay (zero CPU path rasterization, zero CapturePage PNG encode/decode)
// on top of the live new-theme root without blocking pointer input (PassThrough).
func (s *desktop) renderThemeRevealWave(c *ui.Context, p palette, winW, winH float32) {
	if !s.themeWave.active || winW <= 0 || winH <= 0 {
		return
	}
	now := c.Now()
	if s.themeWave.startedAt.IsZero() {
		s.themeWave.startedAt = now
	}
	elapsed := now.Sub(s.themeWave.startedAt)
	if elapsed >= themeWaveDuration {
		s.themeWave.clear()
		return
	}
	c.AnimationFrame()

	raw := clampF32(float32(elapsed)/float32(themeWaveDuration), 0, 1)
	e := clampF32(themeWaveEase(raw), 0, 1)

	ox := clampF32(s.themeWave.originX, 1, winW-1)
	oy := clampF32(s.themeWave.originY, 1, winH-1)
	rMax := maxCornerDist(ox, oy, winW, winH) + 28
	curR := e * rMax
	cx := clampF32(ox/winW, 0.001, 0.999)
	cy := clampF32(oy/winH, 0.001, 0.999)

	// 1. Old-theme veil punched by a GPU-native radial gradient hole expanding from (ox, oy).
	//    Inside curR -> Transparent (reveals real live new theme); outside -> Opaque (old theme).
	var stops []ui.GradientStop
	if curR <= 1 {
		stops = []ui.GradientStop{
			{Color: ui.RGB(0, 0, 0), At: 0},
			{Color: ui.RGB(0, 0, 0), At: 1},
		}
	} else {
		const feather = float32(14)
		stopIn := clampF32((curR-feather)/rMax, 0, 1)
		stopOut := clampF32(curR/rMax, 0, 1)
		if stopOut <= stopIn+0.0005 {
			stopOut = min(float32(1), stopIn+0.0005)
		}
		stops = []ui.GradientStop{
			{Color: ui.Transparent, At: 0},
			{Color: ui.Transparent, At: stopIn},
			{Color: ui.RGB(0, 0, 0), At: stopOut},
			{Color: ui.RGB(0, 0, 0), At: 1},
		}
	}

	fromPal := s.themeWave.fromPalette
	ui.Box(c.Key("theme-reveal-old")).Absolute().Top(0).Left(0).Width(winW).Height(winH).
		PassThrough().MaskRadialGradient(ui.RadialGradient{
		Center: ui.Point{X: cx, Y: cy},
		Radius: rMax,
		Stops:  stops,
	}).Draw(func(pt *ui.Painter, r ui.Rect) {
		drawThemeBackdropRounded(pt, r, fromPal, 0)
	})

	// 2. Single-quad GPU-native luminous wavefront rim + soft inner halo (zero CPU StrokePath!).
	ringAlpha := (1 - raw) * clampF32(raw*8, 0, 1)
	if curR > 6 && ringAlpha > 0.01 {
		ringCol := p.Accent.Alpha(0.34 * ringAlpha)
		if !p.Dark {
			ringCol = p.Accent.Alpha(0.30 * ringAlpha)
		}
		sheenCol := p.Accent.Alpha(0.09 * ringAlpha)
		outerR := curR + 2.5
		innerGlow := clampF32((curR-30)/outerR, 0, 0.94)
		ringInner := clampF32((curR-2.2)/outerR, innerGlow+0.001, 0.985)
		ringPeak := clampF32(curR/outerR, ringInner+0.0005, 0.995)
		ui.Box(c.Key("theme-reveal-ring")).Absolute().Top(0).Left(0).Width(winW).Height(winH).
			PassThrough().Draw(func(pt *ui.Painter, r ui.Rect) {
			pt.FillRadialGradient(r, ui.RadialGradient{
				Center: ui.Point{X: cx, Y: cy},
				Radius: outerR,
				Stops: []ui.GradientStop{
					{Color: ui.Transparent, At: 0},
					{Color: ui.Transparent, At: innerGlow},
					{Color: sheenCol, At: ringInner},
					{Color: ringCol, At: ringPeak},
					{Color: ui.Transparent, At: 1},
				},
			}, 0)
		})
	}
}
