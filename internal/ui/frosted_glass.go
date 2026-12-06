package ui

import (
	"fmt"
	"runtime"
	"strings"

	"github.com/egoist/mygo/plugins/glass"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"kephal/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

// frostedMaterial paints a calibrated frosted or translucent silk glass surface:
//   - When Radius > 0 and not bypassed: GPU Gaussian backdrop blur (MyGo Metal shader)
//   - translucent tinted wash + subtle top frost glaze + 1px inner specular catchlight.
//   - When Radius == 0 (optical translucent silk glass): translucent tint + frost glaze +
//     specular catchlight with ZERO GPU backdrop render-pass splits (locked 120 FPS on hover/drag).
//   - When macOS/Windows Reduce Transparency is active: crisp opaque Fallback fill.
type frostedMaterial struct {
	Radius     float32
	Tint       ui.Color
	Fallback   ui.Color
	SheenTop   ui.Color
	SpecEdge   ui.Color
	BypassBlur bool
}

func (m frostedMaterial) PaintMaterial(p *ui.Painter, box ui.Rect, radii [4]float32) {
	if box.W <= 0 || box.H <= 0 {
		return
	}
	if p.Preferences().ReduceTransparency {
		fb := m.Fallback
		if fb.A == 0 {
			fb = frostedOpaqueFallback(m.Tint)
		}
		if fb.A > 0 {
			p.FillRadii(box, radii, fb)
		}
		return
	}

	// 1. Optional GPU backdrop Gaussian blur (skipped when Radius == 0 or bypassed during fast motion).
	if m.Radius > 0 && !m.BypassBlur {
		glass.Blur{Radius: m.Radius}.PaintMaterial(p, box, radii)
	}

	// 2. Calibrated frosted translucent tint wash (or crisp opaque fallback when blur is bypassed over text).
	tint := m.Tint
	if m.Radius > 0 && m.BypassBlur {
		if m.Fallback.A > 0 {
			tint = m.Fallback
		} else {
			tint = frostedOpaqueFallback(tint)
		}
	}
	if tint.A > 0 {
		p.FillRadii(box, radii, tint)
	}

	// 3. Subtle optical glass sheen + delicate 1px top inner specular catchlight.
	paintGlassOpticalSheen(p, box, radii, m.SheenTop, m.SpecEdge)
}

// liquidGlassMaterial paints Apple macOS 26-style Liquid Glass (Snell's law n=1.5
// curved optical bezel refraction + Gaussian blur + adaptive tone mapping + directional
// 1px specular rim via MyGo's compiled Metal glass.Effect shader), with a calibrated
// fallback when ReduceTransparency or BypassBlur is active.
type liquidGlassMaterial struct {
	Glass      glass.Glass
	Fallback   ui.Color
	SheenTop   ui.Color
	BypassBlur bool
}

func (m liquidGlassMaterial) PaintMaterial(p *ui.Painter, box ui.Rect, radii [4]float32) {
	if box.W <= 0 || box.H <= 0 {
		return
	}
	if m.BypassBlur || p.Preferences().ReduceTransparency {
		fb := m.Fallback
		if fb.A == 0 {
			fb = frostedOpaqueFallback(m.Glass.Tint)
		}
		if fb.A > 0 {
			p.FillRadii(box, radii, fb)
		}
		return
	}

	// 1. Single-pass Metal Liquid Glass shader: curved lens bezel refraction + blur + tint + specular rim.
	m.Glass.PaintMaterial(p, box, radii)

	// 2. Crisp optical specular top-left bevel & diagonal sheen (enhances curved Liquid Glass depth
	// and illuminates the left/top lens lip cleanly alongside Metal's vertical rim).
	if m.SheenTop.A > 0 {
		specA := float32(m.SheenTop.A) / 255.0 * 2.2
		if specA > 0.82 {
			specA = 0.82
		}
		paintGlassOpticalSheen(p, box, radii, m.SheenTop, ui.Color{R: m.SheenTop.R, G: m.SheenTop.G, B: m.SheenTop.B, A: uint8(clampF32(specA*255, 0, 255))})
	}
}

func paintGlassOpticalSheen(p *ui.Painter, box ui.Rect, radii [4]float32, sheenTop, specEdge ui.Color) {
	if sheenTop.A == 0 && specEdge.A == 0 {
		return
	}
	rad := radii[0]
	for _, r := range radii[1:] {
		if r > rad {
			rad = r
		}
	}
	p.Clip(box, rad, func() {
		if sheenTop.A > 0 {
			sheenH := min(box.H*0.44, 72)
			if sheenH > 4 {
				// Pure vertical (180°) top-to-bottom fade guarantees alpha reaches 0
				// along the entire bottom edge [0..W] of wide bars and floating docks,
				// preventing a tilted gradient from clipping mid-ramp into a horizontal seam.
				p.FillGradient(ui.Rect{X: box.X, Y: box.Y, W: box.W, H: sheenH}, ui.LinearGradient{
					Angle: 180,
					Stops: []ui.GradientStop{
						{Color: sheenTop, At: 0},
						{Color: sheenTop.Alpha(float32(sheenTop.A) / 255.0 * 0.42), At: 0.45},
						{Color: sheenTop.Alpha(0), At: 1},
					},
				}, 0)
			}
		}
		if specEdge.A > 0 {
			inset := min(rad*0.52, 10)
			w := box.W - inset*2
			baseA := float32(specEdge.A) / 255.0
			if w > 8 {
				// Directional top-left luminous specular rim tapering smoothly across the top edge.
				p.FillGradient(ui.Rect{X: box.X + inset, Y: box.Y + 0.5, W: w, H: 1}, ui.LinearGradient{
					Angle: 90,
					Stops: []ui.GradientStop{
						{Color: specEdge.Alpha(0), At: 0},
						{Color: specEdge, At: 0.14},
						{Color: specEdge.Alpha(baseA * 0.82), At: 0.58},
						{Color: specEdge.Alpha(baseA * 0.52), At: 0.88},
						{Color: specEdge.Alpha(0), At: 1},
					},
				}, 0.5)
				// Subtle bottom internal-reflection catchlight lip for physical thick-glass depth.
				if box.H > 26 {
					botA := baseA * 0.30
					p.FillGradient(ui.Rect{X: box.X + inset, Y: box.Y + box.H - 1.3, W: w, H: 0.8}, ui.LinearGradient{
						Angle: 90,
						Stops: []ui.GradientStop{
							{Color: specEdge.Alpha(0), At: 0},
							{Color: specEdge.Alpha(botA * 0.65), At: 0.24},
							{Color: specEdge.Alpha(botA), At: 0.72},
							{Color: specEdge.Alpha(0), At: 1},
						},
					}, 0.4)
				}
			}
			// Directional left-edge specular bevel highlight (matching top-left studio illumination).
			leftH := min(box.H-inset*2, max(box.H*0.64, 24))
			if leftH > 10 && box.W > 24 {
				leftA := baseA * 0.68
				p.FillGradient(ui.Rect{X: box.X + 0.5, Y: box.Y + inset, W: 1, H: leftH}, ui.LinearGradient{
					Angle: 180,
					Stops: []ui.GradientStop{
						{Color: specEdge.Alpha(0), At: 0},
						{Color: specEdge.Alpha(leftA), At: 0.14},
						{Color: specEdge.Alpha(leftA * 0.38), At: 0.62},
						{Color: specEdge.Alpha(0), At: 1},
					},
				}, 0.5)
			}
		}
	})
}

// paintLiquidGlassBevel overlays a precision sculptural glass bevel rim (luminous top-left
// specular catchlight + subtle bottom-right etched edge) on floating cards, islands, and docks.
func paintLiquidGlassBevel(pt *ui.Painter, r ui.Rect, radius float32, p palette, prominent bool) {
	if r.W <= 8 || r.H <= 8 || glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
		return
	}
	var sheen, spec ui.Color
	if p.Dark {
		sheen = ui.RGBA(255, 255, 255, 0.046)
		spec = ui.RGBA(255, 255, 255, 0.19)
		if prominent {
			sheen = ui.RGBA(255, 255, 255, 0.070)
			spec = ui.RGBA(255, 255, 255, 0.27)
		}
	} else {
		sheen = ui.RGBA(255, 255, 255, 0.23)
		spec = ui.RGBA(255, 255, 255, 0.85)
		if prominent {
			sheen = ui.RGBA(255, 255, 255, 0.33)
			spec = ui.RGBA(255, 255, 255, 0.94)
		}
	}
	paintGlassOpticalSheen(pt, r, [4]float32{radius, radius, radius, radius},
		scaleGlassSheen(sheen, p.GlassLevel),
		scaleGlassSheen(spec, p.GlassLevel),
	)
}

// paintLiquidActivePill paints the signature sculpted Liquid Glass active selection capsule
// harmonized to the active theme (Graphite silver-quartz, FireFly ivory-jade, Nebula lilac-ice)
// with crisp bright top-left specular bevel and soft floating lift.
func paintLiquidActivePill(pt *ui.Painter, r ui.Rect, radius float32, p palette, alpha float32) {
	op := clampF32(alpha, 0, 1)
	if r.W <= 4 || r.H <= 4 || op <= 0.01 {
		return
	}
	rad := min(radius, min(r.W, r.H)*0.5)
	if glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
		bg := p.SidebarRowSelected
		bd := p.BorderStrong
		if !p.Dark && p.Mono {
			bg = ui.Hex("#EAEDF1")
			bd = ui.Hex("#B8BDC6")
		} else if !p.Dark && p.Spring {
			bg = ui.Hex("#FFFFFF")
			bd = ui.RGBA(37, 169, 153, 0.34)
		} else if !p.Dark && p.Nebula {
			bg = ui.Hex("#FFFFFF")
			bd = ui.RGBA(124, 58, 237, 0.30)
		}
		pt.Fill(r, scaleColorAlpha(bg, op), rad)
		pt.Stroke(r, scaleColorAlpha(bd, op), rad, 1)
		return
	}

	if p.Dark {
		pt.Shadow(r, rad, 0, 5, 16, 0, ui.RGBA(0, 0, 0, 0.42*op))
		var g0, g1, g2, rim ui.Color
		switch {
		case p.Spring:
			g0 = ui.RGBA(56, 178, 164, 0.20*op)
			g1 = ui.RGBA(74, 194, 178, 0.12*op)
			g2 = ui.RGBA(203, 178, 125, 0.14*op)
			rim = ui.RGBA(218, 246, 240, 0.24*op)
		case p.Nebula && !p.Mono:
			g0 = ui.RGBA(139, 92, 246, 0.24*op)
			g1 = ui.RGBA(56, 189, 248, 0.13*op)
			g2 = ui.RGBA(186, 156, 255, 0.18*op)
			rim = ui.RGBA(232, 226, 255, 0.24*op)
		default:
			g0 = ui.RGBA(255, 255, 255, 0.13*op)
			g1 = ui.RGBA(206, 224, 224, 0.095*op)
			g2 = ui.RGBA(244, 248, 252, 0.15*op)
			rim = ui.RGBA(255, 255, 255, 0.22*op)
		}
		pt.Fill(r, ui.RGBA(255, 255, 255, 0.04*op), rad)
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 102,
			Stops: []ui.GradientStop{
				{Color: g0, At: 0},
				{Color: g1, At: 0.56},
				{Color: g2, At: 1},
			},
		}, rad)
		pt.Stroke(r, rim, rad, 1)
		paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
			ui.RGBA(255, 255, 255, 0.055*op),
			ui.RGBA(255, 255, 255, 0.34*op),
		)
		return
	}

	// Luminous frosted quartz-pearl glass pill with subtle theme-harmonized refraction and floating lift.
	var shLift, shContact, g0, g1, g2, rim ui.Color
	switch {
	case p.Spring:
		shLift = ui.RGBA(22, 62, 58, 0.105*op)
		shContact = ui.RGBA(22, 62, 58, 0.05*op)
		g0 = ui.RGBA(255, 255, 255, 0.74*op)
		g1 = ui.RGBA(224, 246, 240, 0.68*op)
		g2 = ui.RGBA(254, 251, 243, 0.84*op)
		rim = ui.RGBA(255, 255, 255, 0.92*op)
	case p.Nebula && !p.Mono:
		shLift = ui.RGBA(56, 38, 128, 0.11*op)
		shContact = ui.RGBA(56, 38, 128, 0.05*op)
		g0 = ui.RGBA(255, 255, 255, 0.74*op)
		g1 = ui.RGBA(238, 231, 255, 0.66*op)
		g2 = ui.RGBA(232, 248, 255, 0.80*op)
		rim = ui.RGBA(255, 255, 255, 0.92*op)
	default:
		shLift = ui.RGBA(18, 24, 34, 0.095*op)
		shContact = ui.RGBA(18, 24, 34, 0.05*op)
		g0 = ui.RGBA(255, 255, 255, 0.90*op)
		g1 = ui.RGBA(244, 248, 250, 0.84*op)
		g2 = ui.RGBA(255, 255, 255, 0.96*op)
		rim = ui.RGBA(22, 26, 34, 0.075*op)
	}
	pt.Shadow(r, rad, 0, 5, 16, 0, shLift)
	pt.Shadow(r, rad, 0, 1, 3, 0, shContact)
	pt.FillGradient(r, ui.LinearGradient{
		Angle: 98,
		Stops: []ui.GradientStop{
			{Color: g0, At: 0},
			{Color: g1, At: 0.54},
			{Color: g2, At: 1},
		},
	}, rad)
	pt.Stroke(r, rim, rad, 1)
	paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
		ui.RGBA(255, 255, 255, 0.30*op),
		ui.RGBA(255, 255, 255, 0.96*op),
	)
}

func frostedOpaqueFallback(c ui.Color) ui.Color {
	c.A = 255
	return c
}

// frostedGlassSheen returns calibrated, zero-glare optical frost sheen and top
// catchlight tokens for Light and Dark modes.
func frostedGlassSheen(dark bool, prominent bool) (sheen, spec ui.Color) {
	if dark {
		if prominent {
			return ui.RGBA(255, 255, 255, 0.055), ui.RGBA(255, 255, 255, 0.16)
		}
		return ui.RGBA(255, 255, 255, 0.036), ui.RGBA(255, 255, 255, 0.11)
	}
	if prominent {
		return ui.RGBA(255, 255, 255, 0.28), ui.RGBA(255, 255, 255, 0.84)
	}
	return ui.RGBA(255, 255, 255, 0.22), ui.RGBA(255, 255, 255, 0.72)
}

const (
	defaultGlassLevel float32 = float32(defaultGlassTransparency) / 100.0
	glassSolidEpsilon float32 = 0.005
)

func glassIsSolid(level float32) bool {
	return level <= glassSolidEpsilon
}

// scaleGlassTint maps a surface's calibrated default tint alpha across the user's
// glass transparency setting [0, 1]:
//   - 0.00 (0%)   -> 1.0 (completely opaque solid)
//   - 0.60 (60%)  -> exact baseAlpha (zero visual regression on default)
//   - 1.00 (100%) -> max(baseAlpha*0.25, 0.04) (maximum crystal translucency)
func scaleGlassTint(baseAlpha, glassLevel float32) float32 {
	level := clampF32(glassLevel, 0, 1)
	if glassIsSolid(level) {
		return 1.0
	}
	base := clampF32(baseAlpha, 0, 1)
	if level <= defaultGlassLevel {
		t := level / defaultGlassLevel
		return 1.0 + (base-1.0)*t
	}
	t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
	minAlpha := min(base, max(base*0.25, float32(0.04)))
	return base + (minAlpha-base)*t
}

// scaleGlassClarity maps a Liquid Glass surface's calibrated Clarity across [0, 1]:
//   - 0.00 (0%)   -> 0.0 (opaque fallback)
//   - 0.60 (60%)  -> exact baseClarity
//   - 1.00 (100%) -> crisp crystal clarity (up to 0.80)
func scaleGlassClarity(baseClarity, glassLevel float32) float32 {
	level := clampF32(glassLevel, 0, 1)
	if glassIsSolid(level) {
		return 0
	}
	base := clampF32(baseClarity, 0, 1)
	if level <= defaultGlassLevel {
		t := level / defaultGlassLevel
		minC := min(base, float32(0.08))
		return minC + (base-minC)*t
	}
	t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
	maxC := clampF32(max(base+0.26, 0.72), base, 0.80)
	return base + (maxC-base)*t
}

// scaleGlassSheen modulates top optical frost sheen and specular catchlight intensity.
func scaleGlassSheen(c ui.Color, glassLevel float32) ui.Color {
	level := clampF32(glassLevel, 0, 1)
	if glassIsSolid(level) || c.A == 0 {
		return ui.Transparent
	}
	var mult float32
	if level <= defaultGlassLevel {
		mult = level / defaultGlassLevel
	} else {
		t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
		mult = 1.0 + 0.18*t
	}
	c.A = uint8(clampF32(float32(c.A)*mult, 0, 255))
	return c
}

// scaleGlassBlurRadius scales Gaussian backdrop blur radius smoothly with GlassLevel.
func scaleGlassBlurRadius(baseRadius, glassLevel float32) float32 {
	level := clampF32(glassLevel, 0, 1)
	if glassIsSolid(level) || baseRadius <= 0 {
		return 0
	}
	if level <= defaultGlassLevel {
		t := level / defaultGlassLevel
		return baseRadius * (0.45 + 0.55*t)
	}
	t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
	return baseRadius * (1.0 - 0.15*t)
}

// liquidGlassBorder returns a luminous crystalline hairline edge that enhances
// Liquid Glass's built-in directional specular rim without hiding the refracted bezel.
// At 0% transparency it blends cleanly to the theme's standard crisp border.
func liquidGlassBorder(p palette) ui.Color {
	level := clampF32(p.GlassLevel, 0, 1)
	if glassIsSolid(level) {
		return p.Border
	}
	rim := ui.RGBA(255, 255, 255, 0.74)
	if p.Dark {
		rim = ui.RGBA(255, 255, 255, 0.18)
	}
	if level < defaultGlassLevel {
		return p.Border.Mix(rim, level/defaultGlassLevel)
	}
	if level > defaultGlassLevel {
		t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
		boost := float32(0.08)
		if p.Dark {
			boost = 0.06
		}
		rim.A = uint8(clampF32(float32(rim.A)+boost*255*t, 0, 255))
	}
	return rim
}

// liquidGlassShadow returns a layered ambient elevation shadow for floating Liquid Glass surfaces.
func liquidGlassShadow(p palette) ui.Color {
	if p.Dark {
		return ui.RGBA(0, 0, 0, 0.58)
	}
	return ui.RGBA(18, 24, 38, 0.14)
}

// translucentGlassMaterial builds zero-split optical silk glass for Tier-1 shell chrome
// over already-smooth L0 aurora backdrops (topbar, morphing sidebar, right floating islands).
// Zero Metal backdrop pass splits keeps hover, tooltips, and sidebar dragging locked at 120 FPS.
func translucentGlassMaterial(p palette, base ui.Color, lightAlpha, darkAlpha float32) frostedMaterial {
	if glassIsSolid(p.GlassLevel) {
		fb := frostedOpaqueFallback(base)
		return frostedMaterial{
			Radius:     0,
			Tint:       fb,
			Fallback:   fb,
			BypassBlur: true,
		}
	}
	a := lightAlpha
	if p.Dark {
		a = darkAlpha
	}
	if p.Mono {
		if p.Dark {
			a = max(a, 0.44)
		} else {
			a = max(a, 0.40)
		}
	}
	a = scaleGlassTint(a, p.GlassLevel)
	sheen, spec := frostedGlassSheen(p.Dark, false)
	return frostedMaterial{
		Radius:   0,
		Tint:     ui.Color{R: base.R, G: base.G, B: base.B, A: uint8(clampF32(a*255, 0, 255))},
		Fallback: frostedOpaqueFallback(base),
		SheenTop: scaleGlassSheen(sheen, p.GlassLevel),
		SpecEdge: scaleGlassSheen(spec, p.GlassLevel),
	}
}

// shellGlassMaterial builds GPU-blurred frosted glass for compact bars over live content
// (e.g. the 40px floating session sub-header over scrolling conversation bubbles).
func shellGlassMaterial(p palette, base ui.Color, lightAlpha, darkAlpha, radius float32, bypass bool) frostedMaterial {
	if glassIsSolid(p.GlassLevel) {
		fb := frostedOpaqueFallback(base)
		return frostedMaterial{
			Radius:     0,
			Tint:       fb,
			Fallback:   fb,
			BypassBlur: true,
		}
	}
	a := lightAlpha
	if p.Dark {
		a = darkAlpha
	}
	if p.Mono {
		if p.Dark {
			a = max(a, 0.44)
		} else {
			a = max(a, 0.40)
		}
	}
	a = scaleGlassTint(a, p.GlassLevel)
	sheen, spec := frostedGlassSheen(p.Dark, false)
	return frostedMaterial{
		Radius:     scaleGlassBlurRadius(radius, p.GlassLevel),
		Tint:       ui.Color{R: base.R, G: base.G, B: base.B, A: uint8(clampF32(a*255, 0, 255))},
		Fallback:   frostedOpaqueFallback(base),
		SheenTop:   scaleGlassSheen(sheen, p.GlassLevel),
		SpecEdge:   scaleGlassSheen(spec, p.GlassLevel),
		BypassBlur: bypass,
	}
}

// floatingApprovalGlassMaterial builds high-legibility GPU-blurred frosted glass for
// interactive cards floating directly over live chat timeline text (ask_user / requestUserInput
// questions, permissions prompts, and shell/diff approval cards).
//
// Unlike settingsGlassCardMaterial (zero-blur translucent glass meant to sit atop the already-
// blurred Settings sheet), floating approval cards cover dense scrolling paragraphs. Pairing a
// wide Gaussian backdrop blur (Radius 22) with a calibrated frosted veil (88% Light / 86% Dark at
// default GlassLevel, clamped >= 78% / 76% even at 100% transparency) melts underlying text into a
// quiet ambient wash while preserving the frosted glass depth, specular rim, and theme warmth.
func floatingApprovalGlassMaterial(p palette) frostedMaterial {
	base := settingsSurfaceBase(p)
	if p.Dark {
		base = frostedOpaqueFallback(p.PanelOpaque).Mix(ui.Hex("#FFFFFF"), 0.04)
	}
	fb := frostedOpaqueFallback(base)
	level := clampF32(p.GlassLevel, 0, 1)
	if glassIsSolid(level) {
		return frostedMaterial{
			Radius:     0,
			Tint:       fb,
			Fallback:   fb,
			BypassBlur: true,
		}
	}
	defaultA, minA := float32(0.88), float32(0.78)
	if p.Dark {
		defaultA, minA = 0.86, 0.76
	}
	var a float32
	if level <= defaultGlassLevel {
		t := level / defaultGlassLevel
		a = 1.0 + (defaultA-1.0)*t
	} else {
		t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
		a = defaultA + (minA-defaultA)*t
	}
	sheen, spec := frostedGlassSheen(p.Dark, false)
	return frostedMaterial{
		Radius:   scaleGlassBlurRadius(22, level),
		Tint:     ui.Color{R: base.R, G: base.G, B: base.B, A: uint8(clampF32(a*255, 0, 255))},
		Fallback: fb,
		SheenTop: scaleGlassSheen(sheen, level),
		SpecEdge: scaleGlassSheen(spec, level),
	}
}

// wallpaperShellGlassMaterial renders Tier-1 static shell chrome (topbar & morphing sidebar)
// over workbench-backdrop.Cache(). Because workbench-backdrop already applies the cached GPU
// Gaussian blur once for the active wallpaper, zero-split translucent silk glass preserves
// identical optical frost, tint, sheen, and ReduceTransparency behavior without running
// per-frame full-res backdrop passes or triggering partial-redraw damage cascades.
func wallpaperShellGlassMaterial(p palette, base ui.Color, lightAlpha, darkAlpha float32, bypass bool) frostedMaterial {
	_ = bypass
	return translucentGlassMaterial(p, base, lightAlpha, darkAlpha)
}

// wallpaperRightIslandMaterial renders docked right islands (workspace / subagent panels)
// over static workbench-backdrop.Cache() + smooth ambient radial aura gradients.
// Using zero-split optical silk glass eliminates redundant per-frame backdrop blur passes
// (especially behind opaque embedded browser / file / terminal views) and stops the wide
// blur reach halo from crossing the 10px split gutter into atelier-main-island.
func wallpaperRightIslandMaterial(p palette, base ui.Color, lightAlpha, darkAlpha, baseRadius float32, bypass bool) frostedMaterial {
	_, _ = baseRadius, bypass
	return translucentGlassMaterial(p, base, lightAlpha, darkAlpha)
}

// liquidPillMaterial builds interactive macOS 26 Liquid Glass for floating pills and capsules
// (e.g. jump-to-bottom pill, topbar quota capsule): vivid optical lens bezel refraction,
// rim lighting on hover, and subtle press expansion.
func liquidPillMaterial(p palette, tint, fallback ui.Color, interactive, bypass bool) ui.Material {
	if fallback.A == 0 {
		fallback = frostedOpaqueFallback(tint)
	}
	if bypass || glassIsSolid(p.GlassLevel) {
		return frostedMaterial{
			Radius:     0,
			Tint:       fallback,
			Fallback:   fallback,
			BypassBlur: true,
		}
	}
	scaledAlpha := scaleGlassTint(float32(tint.A)/255.0, p.GlassLevel)
	scaledTint := ui.Color{R: tint.R, G: tint.G, B: tint.B, A: uint8(clampF32(scaledAlpha*255, 0, 255))}
	style := glass.Regular
	if p.GlassLevel >= 0.85 {
		style = glass.Clear
	}
	if interactive {
		return glass.Glass{
			Style:       style,
			Tint:        scaledTint,
			Interactive: true,
		}
	}
	return liquidGlassMaterial{
		Glass: glass.Glass{
			Style: style,
			Tint:  scaledTint,
		},
		Fallback: fallback,
	}
}

// liquidDockMaterial builds vivid Liquid Glass for floating chat docks (composer card &
// execution track dock) with wide 48px optical bezel refraction and bright specular rim.
func liquidDockMaterial(p palette, tint, fallback ui.Color, clarity float32, bypass bool) ui.Material {
	if fallback.A == 0 {
		fallback = frostedOpaqueFallback(tint)
	}
	if glassIsSolid(p.GlassLevel) {
		return liquidGlassMaterial{
			Fallback:   fallback,
			BypassBlur: true,
		}
	}
	scaledAlpha := scaleGlassTint(float32(tint.A)/255.0, p.GlassLevel)
	scaledTint := ui.Color{R: tint.R, G: tint.G, B: tint.B, A: uint8(clampF32(scaledAlpha*255, 0, 255))}
	sheen, _ := frostedGlassSheen(p.Dark, false)
	return liquidGlassMaterial{
		Glass: glass.Glass{
			Style:   glass.Regular,
			Tint:    scaledTint,
			Clarity: scaleGlassClarity(clarity, p.GlassLevel),
		},
		Fallback:   fallback,
		SheenTop:   scaleGlassSheen(sheen.Alpha(0.75), p.GlassLevel),
		BypassBlur: bypass,
	}
}

// floatingDockRadius returns the unified outer corner radius shared by floating chat docks
// (composer card & execution plan dock) so they align geometrically with the L0 shell islands.
func floatingDockRadius(p palette) float32 {
	if p.Nebula {
		return radiusShell
	}
	return radiusCard
}

// floatingDockGlassTint returns the theme-calibrated Liquid Glass tint shared by floating
// chat docks (composer card & execution plan dock). When elevated is true (focused composer
// or expanded plan checklist), translucency gently firms up for crisp text legibility.
func floatingDockGlassTint(p palette, elevated bool) ui.Color {
	if p.Mono {
		if p.Dark {
			if elevated {
				return ui.RGBA(34, 37, 44, 0.48)
			}
			return ui.RGBA(28, 31, 37, 0.36)
		}
		if elevated {
			return ui.RGBA(255, 255, 255, 0.58)
		}
		return ui.RGBA(255, 255, 255, 0.44)
	}
	if p.Spring {
		if p.Dark {
			if elevated {
				return ui.RGBA(28, 35, 58, 0.30)
			}
			return ui.RGBA(24, 30, 50, 0.22)
		}
		if elevated {
			return ui.RGBA(255, 255, 255, 0.26)
		}
		return ui.RGBA(255, 255, 255, 0.16)
	}
	if p.Nebula {
		if p.Dark {
			if elevated {
				return ui.RGBA(24, 18, 56, 0.28)
			}
			return ui.RGBA(22, 17, 50, 0.20)
		}
		if elevated {
			return ui.RGBA(246, 245, 252, 0.26)
		}
		return ui.RGBA(244, 243, 250, 0.16)
	}
	if p.Dark {
		if elevated {
			return ui.RGBA(24, 24, 31, 0.32)
		}
		return ui.RGBA(22, 22, 28, 0.24)
	}
	if elevated {
		return ui.RGBA(255, 255, 255, 0.28)
	}
	return ui.RGBA(255, 255, 255, 0.18)
}

// floatingDockGlassBorder returns a theme-harmonized crystalline hairline rim for floating
// Liquid Glass docks (avoiding harsh solid colored borders that break optical glass refraction).
func floatingDockGlassBorder(p palette) ui.Color {
	if glassIsSolid(p.GlassLevel) {
		if p.Dark {
			return p.BorderStrong.Alpha(0.85)
		}
		return p.Border
	}
	if p.Mono {
		if p.Dark {
			return ui.RGBA(255, 255, 255, 0.16)
		}
		return ui.RGBA(24, 30, 42, 0.11)
	}
	if p.Spring {
		if p.Dark {
			return ui.RGBA(255, 255, 255, 0.16)
		}
		return ui.RGBA(36, 48, 52, 0.11)
	}
	if p.Nebula {
		if p.Dark {
			return ui.RGBA(255, 255, 255, 0.16)
		}
		return ui.RGBA(34, 26, 82, 0.11)
	}
	if p.Dark {
		return liquidGlassBorder(p)
	}
	return p.Border.Mix(liquidGlassBorder(p), 0.45)
}

// floatingDockGlassShadow returns the calibrated soft ambient lift for floating Liquid Glass docks.
func floatingDockGlassShadow(p palette) ui.Color {
	if p.Dark {
		return ui.RGBA(0, 0, 0, 0.46)
	}
	if p.Mono {
		return ui.RGBA(18, 24, 34, 0.11)
	}
	if p.Spring {
		return ui.RGBA(20, 44, 44, 0.11)
	}
	if p.Nebula {
		return ui.RGBA(30, 22, 74, 0.11)
	}
	return ui.RGBA(18, 24, 38, 0.11)
}

// paintFloatingDockTopCatchlight draws the subtle luminous top-rim hairline signature of
// Kephal floating docks (sculpted white studio specular lip + optional Spring mint-gold or
// Nebula iris-cyan chromatic prism kiss).
func paintFloatingDockTopCatchlight(pt *ui.Painter, r ui.Rect, p palette, vis float32) {
	if glassIsSolid(p.GlassLevel) || vis <= 0.01 || r.W <= 64 {
		return
	}
	inset := min(r.W*0.12, 28)
	// Base directional top-left white specular glass rim shared by all Liquid Glass themes.
	specA := float32(0.84) * vis
	if p.Dark {
		specA = 0.24 * vis
	}
	spec := scaleGlassSheen(ui.RGBA(255, 255, 255, specA), p.GlassLevel)
	if spec.A > 0 {
		pt.FillGradient(ui.Rect{X: r.X + inset*0.65, Y: r.Y + 0.5, W: r.W - inset*1.3, H: 1}, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: spec.Alpha(0), At: 0},
				{Color: spec, At: 0.16},
				{Color: spec.Alpha(specA * 0.72), At: 0.65},
				{Color: spec.Alpha(0), At: 1},
			},
		}, 0.5)
	}
	if p.Mono {
		return
	}
	lineRect := ui.Rect{X: r.X + inset, Y: r.Y, W: r.W - inset*2, H: 1.4}
	if p.Spring {
		topA1, topA2 := float32(0.32)*vis, float32(0.42)*vis
		if p.Dark {
			topA1, topA2 = 0.24*vis, 0.28*vis
		}
		pt.FillGradient(lineRect, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: ui.Hex("#248F83").Alpha(0), At: 0},
				{Color: ui.Hex("#248F83").Alpha(topA1), At: 0.35},
				{Color: ui.Hex("#CBB27D").Alpha(topA2), At: 0.65},
				{Color: ui.Hex("#CBB27D").Alpha(0), At: 1},
			},
		}, 0.7)
		return
	}
	if p.Nebula {
		a1, a2 := float32(0.28)*vis, float32(0.24)*vis
		if p.Dark {
			a1, a2 = 0.24*vis, 0.20*vis
		}
		pt.FillGradient(lineRect, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: p.SendGrad[0].Alpha(0), At: 0},
				{Color: p.SendGrad[0].Alpha(a1), At: 0.35},
				{Color: p.SendGrad[1].Alpha(a2), At: 0.65},
				{Color: p.SendGrad[1].Alpha(0), At: 1},
			},
		}, 0.7)
	}
}

// liquidDropdownMaterial builds vivid Liquid Glass for dropdown menus & pickers
// (Clarity 0.52 -> 48px curved optical lens bezel, 0.50 bright directional rim, 5px liquid blur,
// light 0.18/0.24 tint so refracted shapes & colors visibly bend through the glass!).
func liquidDropdownMaterial(p palette, bypass bool) ui.Material {
	return liquidPopoverMaterialAlpha(p, 0.18, 0.24, 0.52, bypass)
}

// liquidPopoverMaterial builds crystal-clear Liquid Glass for floating popovers
// (quota snapshot, turn telemetry, context window, hooks, warnings, icon picker).
func liquidPopoverMaterial(p palette, bypass bool) ui.Material {
	return liquidPopoverMaterialAlpha(p, 0.24, 0.30, 0.44, bypass)
}

// liquidPopoverMaterialAlpha builds a Liquid Glass surface with explicit Light/Dark tint alpha and clarity.
func liquidPopoverMaterialAlpha(p palette, lightAlpha, darkAlpha, clarity float32, bypass bool) liquidGlassMaterial {
	base := p.PanelOpaque
	if glassIsSolid(p.GlassLevel) {
		return liquidGlassMaterial{
			Fallback:   frostedOpaqueFallback(base),
			BypassBlur: true,
		}
	}
	a := lightAlpha
	if p.Dark {
		a = darkAlpha
	}
	if p.Dark {
		a = max(a, 0.38)
	} else {
		a = max(a, 0.34)
	}
	if p.Mono {
		if p.Dark {
			a = max(a, 0.44)
		} else {
			a = max(a, 0.40)
		}
	}
	a = scaleGlassTint(a, p.GlassLevel)
	sheen, _ := frostedGlassSheen(p.Dark, true)
	return liquidGlassMaterial{
		Glass: glass.Glass{
			Style:   glass.Regular,
			Tint:    base.Alpha(a),
			Clarity: scaleGlassClarity(clarity, p.GlassLevel),
		},
		Fallback:   frostedOpaqueFallback(base),
		SheenTop:   scaleGlassSheen(sheen.Alpha(0.65), p.GlassLevel),
		BypassBlur: bypass,
	}
}

// liquidDialogMaterial builds carved Liquid Frosted Glass for spotlight modals and dialogs
// (Command Palette, Project Picker, Confirm Modal) floating over a frosted backdrop scrim.
func liquidDialogMaterial(p palette, bypass bool) ui.Material {
	return liquidPopoverMaterialAlpha(p, 0.32, 0.38, 0.38, bypass)
}

// liquidSettingsSheetMaterial builds Liquid Frosted Glass for the full-size Settings sheet
// floating over the live workbench so the Settings window itself reflects GlassLevel live
// (0% crisp opaque solid -> 60% readable frosted glass -> 100% crystal Liquid Glass).
func liquidSettingsSheetMaterial(p palette, base ui.Color, bypass bool) ui.Material {
	if base.A == 0 {
		base = p.PanelOpaque
	}
	if glassIsSolid(p.GlassLevel) {
		return liquidGlassMaterial{
			Fallback:   frostedOpaqueFallback(base),
			BypassBlur: true,
		}
	}
	a := float32(0.60)
	if p.Dark {
		a = 0.50
	}
	if p.Mono {
		if p.Dark {
			a = 0.56
		} else {
			a = 0.66
		}
	}
	a = scaleGlassTint(a, p.GlassLevel)
	sheen, _ := frostedGlassSheen(p.Dark, false)
	return liquidGlassMaterial{
		Glass: glass.Glass{
			Style:   glass.Regular,
			Tint:    base.Alpha(a),
			Clarity: scaleGlassClarity(0.42, p.GlassLevel),
		},
		Fallback:   frostedOpaqueFallback(base),
		SheenTop:   scaleGlassSheen(sheen.Alpha(0.55), p.GlassLevel),
		BypassBlur: bypass,
	}
}

// modalScrimGlassMaterial paints a translucent modal backdrop with velvety frosted blur
// scaled by the user's glass transparency preference (0% disables backdrop blur).
func modalScrimGlassMaterial(p palette, scrim ui.Color, radius float32) frostedMaterial {
	level := clampF32(p.GlassLevel, 0, 1)
	if glassIsSolid(level) {
		return frostedMaterial{
			Radius:     0,
			Tint:       scrim,
			Fallback:   scrim,
			BypassBlur: true,
		}
	}
	tint := scrim
	if level > defaultGlassLevel {
		t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
		a := (float32(scrim.A) / 255.0) * (1.0 - 0.25*t)
		tint.A = uint8(clampF32(a*255, 0, 255))
	}
	return frostedMaterial{
		Radius:   scaleGlassBlurRadius(radius, level),
		Tint:     tint,
		Fallback: scrim,
	}
}

// liquidPopover is a drop-in Liquid Glass replacement for overlay.Popover that attaches
// a vivid curved-bezel Liquid Glass dropdown panel to anchor, expands from the anchor
// corner along SoftEase (150ms fade under ReduceMotion), and restores trigger focus on close.
func liquidPopover(
	c *ui.Context,
	key string,
	anchor ui.Element,
	open *bool,
	placement overlay.Placement,
	p palette,
	bypass bool,
	content func(),
) {
	if open == nil {
		return
	}
	anchor.OnClick(func() {
		*open = !*open
	})
	rm := p.ReduceMotion || c.Preferences().ReduceMotion
	instant := bypass || p.Transition.Duration < 0
	var dir motion.Side
	switch placement {
	case overlay.Top:
		dir = motion.Top
	case overlay.Left:
		dir = motion.Left
	case overlay.Right:
		dir = motion.Right
	default:
		dir = motion.Bottom
	}
	tr := panelCornerOpenTransition(dir, rm, instant)
	panelFocusWithin := false
	pressedOutside := false
	ui.PopoverBase(c.Key(key), anchor, open, func(panel ui.Element) {
		switch placement {
		case overlay.Top:
			panel.AttachTo(anchor, ui.AnchorTopStart, ui.AnchorBottomStart).Margin(0, 0, 8, 0).AttachedOrigin()
		case overlay.Left:
			panel.AttachTo(anchor, ui.AnchorTopLeft, ui.AnchorTopRight).Margin(0, 8, 0, 0).AttachedOrigin()
		case overlay.Right:
			panel.AttachTo(anchor, ui.AnchorTopRight, ui.AnchorTopLeft).Margin(0, 0, 0, 8).AttachedOrigin()
		default: // overlay.Bottom
			panel.AttachTo(anchor, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(8, 0, 0, 0).AttachedOrigin()
		}
		panelFocusWithin = panel.FocusWithin()
		pressedOutside = panel.PressedOutside()
		panel.Padding(8).Radius(radiusShell).
			Material(liquidDropdownMaterial(p, false)).
			Border(1, liquidGlassBorder(p)).
			Shadow(0, 16, 40, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(tr)
		panel.Children(content)
	})
	syncPopoverFocus(anchor, key, *open, panelFocusWithin, pressedOutside)
}

func styleLiquidMenuPanel(panel ui.Element, p palette, bypass bool) {
	styleLiquidMenuPanelDir(panel, p, motion.Bottom, bypass)
}

const (
	liquidMenuPadding float32 = 5
	radiusMenuRow             = radiusShellInner - liquidMenuPadding
)

func styleLiquidMenuPanelDir(panel ui.Element, p palette, dir motion.Side, bypass bool) {
	rm := p.ReduceMotion
	instant := bypass || p.Transition.Duration < 0
	panel.MinWidth(188).Padding(liquidMenuPadding).Radius(radiusShell).
		Material(liquidDropdownMaterial(p, false)).
		Border(shellBorderInset, liquidGlassBorder(p)).
		Shadow(0, 16, 40, 0, liquidGlassShadow(p)).
		Clip().TextColor(p.Text).Transition(panelCornerOpenTransition(dir, rm, instant))
}

// styleGlassOptionRow applies Kephal's unified crystalline Liquid Glass selected & hover
// capsule styling to option rows inside floating popovers, replacing flat opaque fills.
func styleGlassOptionRow(row ui.Element, p palette, selected, hovered bool) {
	row.Border(1, ui.Transparent).Transition(p.Transition)
	switch {
	case selected:
		row.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
		if !glassIsSolid(p.GlassLevel) && !p.Dark {
			row.Shadow(0, 1, 5, 0, p.PrimaryFill.Alpha(0.10))
		}
	case hovered:
		row.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
		if !glassIsSolid(p.GlassLevel) {
			sh := p.Shadow.Alpha(0.18)
			if p.Dark {
				sh = ui.RGBA(0, 0, 0, 0.24)
			}
			row.Shadow(0, 1, 6, 0, sh)
		}
	}
}

// File rows in the conversation and workspace use the same glass surface.
func styleFileListAction(row ui.Element, p palette) {
	row.Border(1, ui.Transparent).Transition(p.Transition)
	focused := row.FocusVisible()
	switch {
	case row.Pressed():
		row.Background(settingsGlassActivePillBg(p)).BorderColor(p.Accent.Alpha(0.32))
	case row.Hovered() || focused:
		row.Background(settingsGlassHoverBg(p)).BorderColor(settingsGlassHoverBorder(p))
	}
	if focused {
		row.BorderColor(p.Focus)
	}
}

// liquidModalDialog renders a Liquid Glass modal dialog (matching Project Picker and Settings)
// with a frosted backdrop scrim, curved glass surface, specular rim, header bar, and close button.
func liquidModalDialog(
	c *ui.Context,
	key string,
	open *bool,
	title string,
	width float32,
	p palette,
	bypass bool,
	closeLabel string,
	body func(),
) {
	if open == nil || !*open {
		return
	}
	backdropCol := ui.RGBA(18, 22, 34, 0.34)
	if p.Dark {
		backdropCol = ui.RGBA(5, 7, 16, 0.56)
	}
	rm := p.ReduceMotion || c.Preferences().ReduceMotion
	backdropTr := overlayFadeTransition(p, rm)
	panelTr := liquidModalPanelTransition(p, rm)
	emitModalA11ySnapshot(key+"-backdrop", backdropTr, rm)
	emitModalA11ySnapshot(key+"-panel", panelTr, rm)
	ui.DialogBase(c.Key(key), open, func(backdrop, panel ui.Element) {
		backdrop.Material(modalScrimGlassMaterial(p, backdropCol, 7)).Justify(ui.Center).AlignItems(ui.Center).Padding(24).
			Transition(backdropTr)
		panel.Width(width).MaxWidth(width).Radius(radiusShell).
			Material(liquidDialogMaterial(p, false)).
			Border(1, liquidGlassBorder(p)).
			Shadow(0, 28, 72, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(panelTr).Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				ui.Row(c).FillWidth().Padding(14, 16, 12, 18).Gap(10).AlignItems(ui.Center).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Text(c, title).FontSize(14.5).FontWeight(650).TextColor(p.Text).Grow(1).SingleLine()
					xBtn := ui.ButtonBase(c.Key(key+"-close")).Label(closeLabel).
						Size(26, 26).Radius(radiusControl).Center().Border(1, ui.Transparent).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if xBtn.Hovered() {
						xBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					}
					xBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(13.5).TextColor(p.IconMuted)
					}).OnClick(func() { *open = false })
				})
				ui.Box(c).FillWidth().Padding(14, 18, 16, 18).Children(body)
			})
		})
	})
}

func renderLiquidMenuItem(c *ui.Context, row ui.Element, it overlay.MenuItem, p palette) {
	renderLiquidMenuItemWithHighlight(c, row, it, p, nil)
}

func renderLiquidMenuItemWithHighlight(c *ui.Context, row ui.Element, it overlay.MenuItem, p palette, highlightOwned *bool) bool {
	row.Label(it.Label).
		FillWidth().Height(30).Padding(0, 9).Gap(8).Radius(radiusMenuRow).
		AlignItems(ui.Center).Justify(ui.Start).Disabled(it.Disabled).
		Border(1, ui.Transparent).Transition(p.Transition)
	active := !it.Disabled && (row.Hovered() || row.Focused() || row.Highlighted())
	fg := p.Text
	icFg := p.IconMuted
	if it.Danger {
		fg = p.Danger
		icFg = p.Danger
	} else if active {
		icFg = p.Accent
	}
	if it.Disabled {
		row.Opacity(0.45).Cursor(ui.CursorNotAllowed)
	} else {
		row.Cursor(ui.CursorPointer)
		if active {
			if highlightOwned == nil {
				if it.Danger {
					row.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.28))
				} else {
					row.Background(settingsGlassHoverBg(p).Mix(p.Accent, 0.12)).
						Border(1, settingsGlassHoverBorder(p).Mix(p.Accent, 0.24))
					if !glassIsSolid(p.GlassLevel) {
						sh := p.Shadow.Alpha(0.18)
						if p.Dark {
							sh = ui.RGBA(0, 0, 0, 0.24)
						}
						row.Shadow(0, 1, 6, 0, sh)
					}
				}
			} else {
				dangerMix := boolToF32(it.Danger)
				paintElasticPillFallback(row, highlightOwned, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
					paintLiquidMenuHighlight(pt, p, pr, radiusMenuRow, dangerMix, alpha)
				})
			}
		}
	}
	row.Children(func() {
		if it.Icon != nil {
			ui.Icon(c, it.Icon).FontSize(13.5).TextColor(icFg).Shrink(0)
		}
		ui.Text(c, it.Label).FontSize(12.5).FontWeight(500).TextColor(fg).
			SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
		if it.Extra != "" {
			ui.Text(c, it.Extra).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		if it.Hotkey != "" {
			display.Hotkey(c, it.Hotkey, display.HotkeyProps{Compact: true, Size: ltheme.Small})
		}
	})
	return active
}

// liquidDropdownMenu is a drop-in Liquid Glass replacement for overlay.DropdownMenu:
// renders the trigger button and a corner-expanding Liquid Glass dropdown menu with
// 25ms item stagger, a single sliding hover/keyboard highlight capsule, and trigger focus return.
func liquidDropdownMenu(
	c *ui.Context,
	key string,
	open *bool,
	items func() []overlay.MenuItem,
	p palette,
	bypass bool,
	renderTrigger func(trigger ui.Element),
) string {
	trigger := ui.ButtonBase(c.Key(key + "-trigger"))
	if renderTrigger != nil {
		renderTrigger(trigger)
	}
	if open == nil {
		return ""
	}
	if trigger.Clicked() {
		*open = !*open
	}

	rm := p.ReduceMotion || c.Preferences().ReduceMotion
	instant := bypass || p.Transition.Duration < 0
	var chosen string
	panelFocusWithin := false
	pressedOutside := false
	justOpenedByKbd := false
	if *open {
		justOpenedByKbd = syncPopoverFocus(trigger, key+"-menu", true, false, false)
	}
	ui.PopoverBase(c.Key(key+"-menu"), trigger, open, func(panel ui.Element) {
		panel.AttachTo(trigger, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
		styleLiquidMenuPanelDir(panel, p, motion.Bottom, bypass)
		panelFocusWithin = panel.FocusWithin()
		pressedOutside = panel.PressedOutside()
		panel.Children(func() {
			list := ui.Column(c.Key(key + "-menu-list")).FillWidth().Gap(1.5)
			menuItems := items()
			stagger := beginMenuStagger(c, list, key+"-menu", len(menuItems), rm, instant)
			var hlItems []menuHighlightItem
			var hlOwned bool
			activeKey := ""
			kbdHighlight := false
			focusedFirst := false
			list.Children(func() {
				visIdx := 0
				for i, item := range menuItems {
					it := item
					if it.Divider {
						div := ui.Box(c.Key(fmt.Sprintf("%s-div-%d", key, i))).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						stagger.Apply(div, visIdx, 1)
						continue
					}
					itemKey := fmt.Sprintf("%s-item-%d-%s", key, i, it.Key)
					row := ui.ButtonBase(c.Key(itemKey))
					if justOpenedByKbd && !focusedFirst && !it.Disabled {
						focusedFirst = true
						row.Focus()
					}
					active := renderLiquidMenuItemWithHighlight(c, row, it, p, &hlOwned)
					baseOp := float32(1)
					if it.Disabled {
						baseOp = 0.45
					}
					stagger.Apply(row, visIdx, baseOp)
					visIdx++
					if !it.Disabled {
						hlItems = append(hlItems, menuHighlightItem{Key: itemKey, El: row, Danger: it.Danger})
						if active {
							activeKey = itemKey
							if row.Focused() || row.Highlighted() {
								kbdHighlight = true
							}
						}
					}
					if row.Clicked() && !it.Disabled {
						*open = false
						chosen = it.Key
					}
				}
			})
			snap := attachSlidingMenuHighlight(list, key+"-menu-hl", activeKey, hlItems, menuHighlightOpts{
				Radius:            radiusMenuRow,
				KeyboardTriggered: kbdHighlight,
				ReduceMotion:      rm,
				Instant:           instant,
			}, func(pt *ui.Painter, pr ui.Rect, dangerMix, _, alpha float32) {
				paintLiquidMenuHighlight(pt, p, pr, radiusMenuRow, dangerMix, alpha)
			})
			hlOwned = snap.Active
		})
	})
	syncPopoverFocus(trigger, key+"-menu", *open, panelFocusWithin, pressedOutside)
	return chosen
}

// liquidContextMenu is a drop-in Liquid Glass replacement for overlay.ContextMenu:
// opens from the click corner with 25ms item stagger and a single sliding hover/keyboard
// highlight capsule matching liquidDropdownMenu.
func liquidContextMenu(
	c *ui.Context,
	target ui.Element,
	items func() []overlay.MenuItem,
	p palette,
	bypass bool,
) string {
	open := ui.Local(target, "liquidContextMenu", func() bool { return false })
	m := ui.ContextMenuBase(c, target, open)
	rm := p.ReduceMotion || c.Preferences().ReduceMotion
	instant := bypass || p.Transition.Duration < 0
	var chosen string
	m.Popup(func(panel ui.Element) {
		panel.AttachedOrigin()
		styleLiquidMenuPanelDir(panel, p, motion.Bottom, bypass)
		panel.Children(func() {
			list := ui.Column(c.Key("liquid-ctx-list")).FillWidth().Gap(1.5)
			menuItems := items()
			stagger := beginMenuStagger(c, list, "liquid-ctx", len(menuItems), rm, instant)
			var hlItems []menuHighlightItem
			var hlOwned bool
			activeKey := ""
			kbdHighlight := false
			list.Children(func() {
				visIdx := 0
				for i, item := range menuItems {
					it := item
					if it.Divider {
						div := ui.Box(c.Key(i)).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						stagger.Apply(div, visIdx, 1)
						continue
					}
					itemKey := fmt.Sprintf("ctx-%d-%s", i, it.Key)
					row := m.Item()
					active := renderLiquidMenuItemWithHighlight(c, row, it, p, &hlOwned)
					baseOp := float32(1)
					if it.Disabled {
						baseOp = 0.45
					}
					stagger.Apply(row, visIdx, baseOp)
					visIdx++
					if !it.Disabled {
						hlItems = append(hlItems, menuHighlightItem{Key: itemKey, El: row, Danger: it.Danger})
						if active {
							activeKey = itemKey
							if row.Highlighted() || row.Focused() {
								kbdHighlight = true
							}
						}
					}
					if row.Clicked() && !it.Disabled {
						*open = false
						chosen = it.Key
					}
				}
			})
			snap := attachSlidingMenuHighlight(list, "liquid-ctx-hl", activeKey, hlItems, menuHighlightOpts{
				Radius:            radiusMenuRow,
				KeyboardTriggered: kbdHighlight,
				ReduceMotion:      rm,
				Instant:           instant,
			}, func(pt *ui.Painter, pr ui.Rect, dangerMix, _, alpha float32) {
				paintLiquidMenuHighlight(pt, p, pr, radiusMenuRow, dangerMix, alpha)
			})
			hlOwned = snap.Active
		})
	})
	return chosen
}

func sliceRunesRange(s string, from, to int) string {
	if from > to {
		from, to = to, from
	}
	if from < 0 {
		from = 0
	}
	if to <= from || s == "" {
		return ""
	}
	byteStart := len(s)
	byteEnd := len(s)
	idx := 0
	for i := range s {
		if idx == from {
			byteStart = i
		}
		if idx == to {
			byteEnd = i
			break
		}
		idx++
	}
	if from > idx {
		return ""
	}
	return s[byteStart:byteEnd]
}

func joinSelectedMarkdownTexts(parts []ui.SelectedText) string {
	var b strings.Builder
	for _, p := range parts {
		chunk := sliceRunesRange(p.Text, p.Start, p.End)
		chunk = strings.ReplaceAll(chunk, "\uFFFC", "")
		chunk = strings.ReplaceAll(chunk, "\u2060", "")
		if chunk == "" {
			continue
		}
		if b.Len() > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(chunk)
	}
	return b.String()
}

type selectionContextMenuState struct {
	open                   bool
	pendingUp              bool
	reopened               bool
	x, y                   float32
	dragStartX, dragStartY float32
	dragEndX, dragEndY     float32
	hasAnchor              bool
	dismissedSel           string
	hasSelection           bool
	selectedText           string
	fullText               string
}

// attachSelectionContextMenu attaches a floating "Add to conversation | Copy"
// action pill on selection release plus a right-click Liquid Glass context menu
// to host when text is currently selected, intercepting secondary clicks before
// MyGo's default textSelectionMenu so right-clicking never clears selection or
// steals focus from the selected text.
func (s *desktop) attachSelectionContextMenu(c *ui.Context, p palette, host ui.Element, threadID, key string, hasSelection bool, selectedText, fullText string) {
	st := *ui.Local(host, "sel-ctx-menu", func() *selectionContextMenuState { return &selectionContextMenuState{} })
	host.ObserveInput(func(ev ui.InputEvent) {
		if ev.Button != 0 {
			return
		}
		switch ev.Kind {
		case ui.InputPointerDown:
			st.dragStartX, st.dragStartY = ev.X, ev.Y
			st.dragEndX, st.dragEndY = ev.X, ev.Y
			st.hasAnchor = true
			st.dismissedSel = ""
		case ui.InputPointerMove:
			if s.primaryPointerDown {
				st.dragEndX, st.dragEndY = ev.X, ev.Y
			}
		case ui.InputPointerUp:
			st.dragEndX, st.dragEndY = ev.X, ev.Y
		}
	})

	st.hasSelection = hasSelection && selectedText != ""
	st.selectedText = selectedText
	st.fullText = fullText
	if !st.hasSelection {
		st.open = false
		st.pendingUp = false
		st.reopened = false
		st.dismissedSel = ""
		return
	}

	targetThreadID := s.resolveAnnotationThreadID(threadID)
	hb := host.Bounds()
	var pinX, pinY float32
	if st.hasAnchor {
		pinX = max(st.dragStartX, st.dragEndX) + 6
		pinY = max(float32(0), max(st.dragStartY, st.dragEndY)-10)
	} else {
		pinX = max(float32(8), hb.W-28)
		pinY = 4
	}

	host.HandleInput(func(ev ui.InputEvent) bool {
		if (!st.hasSelection && !st.open) || ev.Button != 1 {
			return false
		}
		switch ev.Kind {
		case ui.InputPointerDown:
			if runtime.GOOS == "windows" {
				st.pendingUp = true
			} else {
				st.open = true
				st.x, st.y = ev.X, ev.Y
				st.reopened = true
			}
			return true
		case ui.InputPointerUp:
			if st.pendingUp {
				st.pendingUp = false
				if !ev.Canceled {
					st.open = true
					st.x, st.y = ev.X, ev.Y
					st.reopened = true
				}
			}
			return true
		default:
			return false
		}
	})

	if st.hasSelection && !s.primaryPointerDown && !st.open && st.dismissedSel != st.selectedText && targetThreadID != "" {
		midX := hb.W / 2
		var pillY float32
		if st.hasAnchor {
			topY := min(st.dragStartY, st.dragEndY)
			midX = (st.dragStartX + st.dragEndX) / 2
			if hb.W > 48 {
				midX = clampF32(midX, 24, hb.W-24)
			}
			pillY = max(float32(0), topY-10)
		}
		ui.Overlay(c, func() {
			anchor := ui.Box(c.Key(key+"/sel-pill-anchor")).Size(0, 0).
				AttachTo(host, ui.AnchorTopLeft, ui.AnchorTopLeft).
				Margin(pillY, 0, 0, midX)
			pill := ui.Row(c.Key(key+"/sel-pill")).
				AttachTo(anchor, ui.AnchorTop, ui.AnchorBottom).Margin(0, 0, 8, 0).
				KeepFocus().AttachedOrigin().AlignItems(ui.Center).
				Height(34).Padding(3).Radius(radiusCard).
				Material(liquidPopoverMaterial(p, false)).
				Border(1, liquidGlassBorder(p)).
				Shadow(0, 6, 20, 0, liquidGlassShadow(p)).
				Transition(panelCornerOpenTransition(motion.Top, s.reduceMotion(c), s.themeWave.active || p.Transition.Duration < 0))
			pill.Children(func() {
				addLbl := s.tr("Add to conversation")
				addBtn := ui.ButtonBase(c.Key(key+"/sel-pill-add")).KeepFocus().Label(addLbl).
					Height(28).Padding(0, 11).Radius(radiusControl).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if addBtn.Hovered() {
					addBtn.Background(settingsGlassHoverBg(p))
				}
				addBtn.Children(func() {
					ui.Text(c, addLbl).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine()
				}).OnClick(func() {
					s.addSelectionAnnotation(targetThreadID, key, st.selectedText, pinX, pinY)
					st.dismissedSel = st.selectedText
				})

				ui.Box(c).Width(1).Height(16).Margin(0, 2).Background(p.BorderSubtle).Shrink(0)

				copyLbl := s.tr("Copy")
				copyBtn := ui.ButtonBase(c.Key(key+"/sel-pill-copy")).KeepFocus().Label(copyLbl).
					Height(28).Padding(0, 11).Radius(radiusControl).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if copyBtn.Hovered() {
					copyBtn.Background(settingsGlassHoverBg(p))
				}
				copyBtn.Children(func() {
					ui.Text(c, copyLbl).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine()
				}).OnClick(func() {
					c.WriteClipboard(st.selectedText)
					st.dismissedSel = st.selectedText
				})
			})
		})
	}

	if !st.open {
		return
	}
	reopened := st.reopened
	st.reopened = false
	hotkeyCopy := "Ctrl+C"
	if runtime.GOOS == "darwin" {
		hotkeyCopy = "⌘C"
	}

	ui.Overlay(c, func() {
		anchor := ui.Box(c.Key(key+"/sel-menu-anchor")).Size(0, 0).
			AttachTo(host, ui.AnchorTopLeft, ui.AnchorTopLeft).
			Margin(st.y, 0, 0, st.x)
		panel := ui.Column(c.Key(key+"/sel-menu-panel")).
			AttachTo(anchor, ui.AnchorTopStart, ui.AnchorTopStart).
			KeepFocus().Role(ui.RoleMenu).AttachedOrigin()
		styleLiquidMenuPanel(panel, p, s.themeWave.active)
		if panel.OverlayShortcut(0, ui.KeyEscape) || (!reopened && !st.pendingUp && panel.PressedOutside()) {
			st.open = false
			return
		}
		panel.Children(func() {
			rm := s.reduceMotion(c)
			instant := s.themeWave.active || p.Transition.Duration < 0
			list := ui.Column(c.Key(key + "/sel-menu-list")).FillWidth().Gap(1.5)
			itemCount := 1
			if targetThreadID != "" {
				itemCount++
			}
			trimmedFull := strings.TrimSpace(st.fullText)
			showCopyAll := trimmedFull != "" && trimmedFull != strings.TrimSpace(st.selectedText)
			if showCopyAll {
				itemCount++
			}
			stagger := beginMenuStagger(c, list, key+"/sel-menu", itemCount, rm, instant)
			var hlItems []menuHighlightItem
			var hlOwned bool
			activeKey := ""
			list.Children(func() {
				visIdx := 0
				if targetThreadID != "" {
					addItem := overlay.MenuItem{
						Key:   "sel-add-to-conv",
						Label: s.tr("Add to conversation"),
						Icon:  kubai.MessageSquare(),
					}
					addRow := ui.ButtonBase(c.Key(key + "/sel-add")).KeepFocus()
					if renderLiquidMenuItemWithHighlight(c, addRow, addItem, p, &hlOwned) {
						activeKey = "sel-add"
					}
					stagger.Apply(addRow, visIdx, 1)
					visIdx++
					hlItems = append(hlItems, menuHighlightItem{Key: "sel-add", El: addRow})
					addRow.OnClick(func() {
						s.addSelectionAnnotation(targetThreadID, key, st.selectedText, st.x, max(float32(0), st.y-10))
						st.open = false
						st.dismissedSel = st.selectedText
					})
					div := ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
					stagger.Apply(div, visIdx, 1)
				}

				copyItem := overlay.MenuItem{
					Key:    "sel-copy",
					Label:  s.tr("Copy"),
					Icon:   kubai.Copy(),
					Hotkey: hotkeyCopy,
				}
				copyRow := ui.ButtonBase(c.Key(key + "/sel-copy")).KeepFocus()
				if renderLiquidMenuItemWithHighlight(c, copyRow, copyItem, p, &hlOwned) {
					activeKey = "sel-copy"
				}
				stagger.Apply(copyRow, visIdx, 1)
				visIdx++
				hlItems = append(hlItems, menuHighlightItem{Key: "sel-copy", El: copyRow})
				copyRow.OnClick(func() {
					c.WriteClipboard(st.selectedText)
					st.open = false
					st.dismissedSel = st.selectedText
				})

				if showCopyAll {
					div := ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
					stagger.Apply(div, visIdx, 1)
					copyAllItem := overlay.MenuItem{
						Key:   "sel-copy-all",
						Label: s.tr("Copy full text"),
						Icon:  kubai.FileText(),
					}
					copyAllRow := ui.ButtonBase(c.Key(key + "/sel-copy-all")).KeepFocus()
					if renderLiquidMenuItemWithHighlight(c, copyAllRow, copyAllItem, p, &hlOwned) {
						activeKey = "sel-copy-all"
					}
					stagger.Apply(copyAllRow, visIdx, 1)
					hlItems = append(hlItems, menuHighlightItem{Key: "sel-copy-all", El: copyAllRow})
					copyAllRow.OnClick(func() {
						c.WriteClipboard(trimmedFull)
						st.open = false
						st.dismissedSel = st.selectedText
					})
				}
			})
			snap := attachSlidingMenuHighlight(list, key+"/sel-menu-hl", activeKey, hlItems, menuHighlightOpts{
				Radius:       radiusMenuRow,
				ReduceMotion: rm,
				Instant:      instant,
			}, func(pt *ui.Painter, pr ui.Rect, dangerMix, _, alpha float32) {
				paintLiquidMenuHighlight(pt, p, pr, radiusMenuRow, dangerMix, alpha)
			})
			hlOwned = snap.Active
		})
	})
}

func (s *desktop) attachSelectableTextMenu(c *ui.Context, p palette, el ui.Element, threadID, key, fullText string) {
	start, end := el.TextSelection()
	hasSel := el.Focused() && start != end
	selText := ""
	if hasSel {
		selText = sliceRunesRange(fullText, start, end)
	}
	s.attachSelectionContextMenu(c, p, el, threadID, key, hasSel, selText, fullText)
}
