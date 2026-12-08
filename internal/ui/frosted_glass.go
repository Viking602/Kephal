package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/plugins/glass"
	mygostyle "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"
)

// frostedMaterial paints a calibrated frosted or translucent silk glass surface:
//   - When Radius > 0 and not bypassed: GPU Gaussian backdrop blur (MyGo Metal shader)
//   - translucent tinted wash + subtle top frost glaze + 1px inner specular catchlight.
//   - When Radius == 0 (optical translucent silk glass): translucent tint + frost glaze +
//     specular catchlight with ZERO GPU backdrop render-pass splits (locked 120 FPS on hover/drag).
//   - When macOS/Windows Reduce Transparency is active: crisp opaque Fallback fill.
type frostedMaterial struct {
	Radius     float32
	Tint       mygostyle.Color
	Fallback   mygostyle.Color
	SheenTop   mygostyle.Color
	SpecEdge   mygostyle.Color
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
	Fallback   mygostyle.Color
	SheenTop   mygostyle.Color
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
		paintGlassOpticalSheen(p, box, radii, m.SheenTop, mygostyle.RGBA(m.SheenTop.R, m.SheenTop.G, m.SheenTop.B, clampF32(specA, 0, 1)))
	}
}

func paintGlassOpticalSheen(p *ui.Painter, box ui.Rect, radii [4]float32, sheenTop, specEdge mygostyle.Color) {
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
	var sheen, spec mygostyle.Color
	if p.Dark {
		sheen = mygostyle.RGBA(255, 255, 255, 0.046)
		spec = mygostyle.RGBA(255, 255, 255, 0.19)
		if prominent {
			sheen = mygostyle.RGBA(255, 255, 255, 0.070)
			spec = mygostyle.RGBA(255, 255, 255, 0.27)
		}
	} else {
		sheen = mygostyle.RGBA(255, 255, 255, 0.23)
		spec = mygostyle.RGBA(255, 255, 255, 0.85)
		if prominent {
			sheen = mygostyle.RGBA(255, 255, 255, 0.33)
			spec = mygostyle.RGBA(255, 255, 255, 0.94)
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
	if pt.Preferences().HighContrast {
		defer pt.Border(r, scaleColorAlpha(p.Focus, op), 1, rad)
	}
	if glassIsSolid(p.GlassLevel) || pt.Preferences().ReduceTransparency {
		bg := p.SidebarRowSelected.Over(p.PanelOpaque)
		bd := p.BorderStrong
		if !p.Dark && p.Mono {
			bg = mygostyle.Hex("#EAEDF1")
			bd = mygostyle.Hex("#B8BDC6")
		} else if !p.Dark && p.Spring {
			bg = mygostyle.Hex("#FFFFFF")
			bd = mygostyle.RGBA(37, 169, 153, 0.34)
		} else if !p.Dark && p.Nebula {
			bg = mygostyle.Hex("#FFFFFF")
			bd = mygostyle.RGBA(124, 58, 237, 0.30)
		}
		pt.Fill(r, scaleColorAlpha(bg, op), rad)
		pt.Border(r, scaleColorAlpha(bd, op), 1, rad)
		return
	}

	if p.Dark {
		pt.Shadow(r, rad, 0, 5, 16, 0, mygostyle.RGBA(0, 0, 0, 0.42*op))
		var g0, g1, g2, rim mygostyle.Color
		switch {
		case p.Spring:
			g0 = mygostyle.RGBA(56, 178, 164, 0.20*op)
			g1 = mygostyle.RGBA(74, 194, 178, 0.12*op)
			g2 = mygostyle.RGBA(203, 178, 125, 0.14*op)
			rim = mygostyle.RGBA(218, 246, 240, 0.24*op)
		case p.Nebula && !p.Mono:
			g0 = mygostyle.RGBA(139, 92, 246, 0.24*op)
			g1 = mygostyle.RGBA(56, 189, 248, 0.13*op)
			g2 = mygostyle.RGBA(186, 156, 255, 0.18*op)
			rim = mygostyle.RGBA(232, 226, 255, 0.24*op)
		default:
			g0 = mygostyle.RGBA(255, 255, 255, 0.13*op)
			g1 = mygostyle.RGBA(206, 224, 224, 0.095*op)
			g2 = mygostyle.RGBA(244, 248, 252, 0.15*op)
			rim = mygostyle.RGBA(255, 255, 255, 0.22*op)
		}
		pt.Fill(r, mygostyle.RGBA(255, 255, 255, 0.04*op), rad)
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 102,
			Stops: []ui.GradientStop{
				{Color: g0, At: 0},
				{Color: g1, At: 0.56},
				{Color: g2, At: 1},
			},
		}, rad)
		pt.Border(r, rim, 1, rad)
		paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
			mygostyle.RGBA(255, 255, 255, 0.055*op),
			mygostyle.RGBA(255, 255, 255, 0.34*op),
		)
		return
	}

	// Luminous frosted quartz-pearl glass pill with subtle theme-harmonized refraction and floating lift.
	var shLift, shContact, g0, g1, g2, rim mygostyle.Color
	switch {
	case p.Spring:
		shLift = mygostyle.RGBA(22, 62, 58, 0.105*op)
		shContact = mygostyle.RGBA(22, 62, 58, 0.05*op)
		g0 = mygostyle.RGBA(255, 255, 255, 0.74*op)
		g1 = mygostyle.RGBA(224, 246, 240, 0.68*op)
		g2 = mygostyle.RGBA(254, 251, 243, 0.84*op)
		rim = mygostyle.RGBA(255, 255, 255, 0.92*op)
	case p.Nebula && !p.Mono:
		shLift = mygostyle.RGBA(56, 38, 128, 0.11*op)
		shContact = mygostyle.RGBA(56, 38, 128, 0.05*op)
		g0 = mygostyle.RGBA(255, 255, 255, 0.74*op)
		g1 = mygostyle.RGBA(238, 231, 255, 0.66*op)
		g2 = mygostyle.RGBA(232, 248, 255, 0.80*op)
		rim = mygostyle.RGBA(255, 255, 255, 0.92*op)
	default:
		shLift = mygostyle.RGBA(18, 24, 34, 0.095*op)
		shContact = mygostyle.RGBA(18, 24, 34, 0.05*op)
		g0 = mygostyle.RGBA(255, 255, 255, 0.90*op)
		g1 = mygostyle.RGBA(244, 248, 250, 0.84*op)
		g2 = mygostyle.RGBA(255, 255, 255, 0.96*op)
		rim = mygostyle.RGBA(22, 26, 34, 0.075*op)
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
	pt.Border(r, rim, 1, rad)
	paintGlassOpticalSheen(pt, r, [4]float32{rad, rad, rad, rad},
		mygostyle.RGBA(255, 255, 255, 0.30*op),
		mygostyle.RGBA(255, 255, 255, 0.96*op),
	)
}

func frostedOpaqueFallback(c mygostyle.Color) mygostyle.Color {
	if !c.IsSet() {
		return mygostyle.RGB(c.R, c.G, c.B)
	}
	c.A = 255
	return c
}

// frostedGlassSheen returns calibrated, zero-glare optical frost sheen and top
// catchlight tokens for Light and Dark modes.
func frostedGlassSheen(dark bool, prominent bool) (sheen, spec mygostyle.Color) {
	if dark {
		if prominent {
			return mygostyle.RGBA(255, 255, 255, 0.055), mygostyle.RGBA(255, 255, 255, 0.16)
		}
		return mygostyle.RGBA(255, 255, 255, 0.036), mygostyle.RGBA(255, 255, 255, 0.11)
	}
	if prominent {
		return mygostyle.RGBA(255, 255, 255, 0.28), mygostyle.RGBA(255, 255, 255, 0.84)
	}
	return mygostyle.RGBA(255, 255, 255, 0.22), mygostyle.RGBA(255, 255, 255, 0.72)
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
func scaleGlassSheen(c mygostyle.Color, glassLevel float32) mygostyle.Color {
	level := clampF32(glassLevel, 0, 1)
	if glassIsSolid(level) || c.A == 0 {
		return mygostyle.Transparent
	}
	var mult float32
	if level <= defaultGlassLevel {
		mult = level / defaultGlassLevel
	} else {
		t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
		mult = 1.0 + 0.18*t
	}
	if !c.IsSet() {
		return mygostyle.RGBA(c.R, c.G, c.B, clampF32(float32(c.A)/255.0*mult, 0, 1))
	}
	return c.Alpha(mult)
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
func liquidGlassBorder(p palette) mygostyle.Color {
	level := clampF32(p.GlassLevel, 0, 1)
	if glassIsSolid(level) {
		return p.Border
	}
	rim := mygostyle.RGBA(255, 255, 255, 0.74)
	if p.Dark {
		rim = mygostyle.RGBA(255, 255, 255, 0.18)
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
		rim = mygostyle.RGBA(rim.R, rim.G, rim.B, clampF32(float32(rim.A)/255.0+boost*t, 0, 1))
	}
	return rim
}

// liquidGlassShadow returns a layered ambient elevation shadow for floating Liquid Glass surfaces.
func liquidGlassShadow(p palette) mygostyle.Color {
	if p.Dark {
		return mygostyle.RGBA(0, 0, 0, 0.58)
	}
	return mygostyle.RGBA(18, 24, 38, 0.14)
}

// translucentGlassMaterial builds zero-split optical silk glass for Tier-1 shell chrome
// over already-smooth L0 aurora backdrops (topbar, morphing sidebar, right floating islands).
// Zero Metal backdrop pass splits keeps hover, tooltips, and sidebar dragging locked at 120 FPS.
func translucentGlassMaterial(p palette, base mygostyle.Color, lightAlpha, darkAlpha float32) frostedMaterial {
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
		Tint:     mygostyle.RGBA(base.R, base.G, base.B, a),
		Fallback: frostedOpaqueFallback(base),
		SheenTop: scaleGlassSheen(sheen, p.GlassLevel),
		SpecEdge: scaleGlassSheen(spec, p.GlassLevel),
	}
}

// shellGlassMaterial builds GPU-blurred frosted glass for compact bars over live content
// (e.g. the 40px floating session sub-header over scrolling conversation bubbles).
func shellGlassMaterial(p palette, base mygostyle.Color, lightAlpha, darkAlpha, radius float32, bypass bool) frostedMaterial {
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
		Tint:       mygostyle.RGBA(base.R, base.G, base.B, a),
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
		base = frostedOpaqueFallback(p.PanelOpaque).Mix(mygostyle.Hex("#FFFFFF"), 0.04)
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
		Tint:     mygostyle.RGBA(base.R, base.G, base.B, a),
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
func wallpaperShellGlassMaterial(p palette, base mygostyle.Color, lightAlpha, darkAlpha float32, bypass bool) frostedMaterial {
	_ = bypass
	return translucentGlassMaterial(p, base, lightAlpha, darkAlpha)
}

// wallpaperRightIslandMaterial renders docked right islands (workspace / subagent panels)
// over static workbench-backdrop.Cache() + smooth ambient radial aura gradients.
// Using zero-split optical silk glass eliminates redundant per-frame backdrop blur passes
// (especially behind opaque embedded browser / file / terminal views) and stops the wide
// blur reach halo from crossing the 10px split gutter into atelier-main-island.
func wallpaperRightIslandMaterial(p palette, base mygostyle.Color, lightAlpha, darkAlpha, baseRadius float32, bypass bool) frostedMaterial {
	_, _ = baseRadius, bypass
	return translucentGlassMaterial(p, base, lightAlpha, darkAlpha)
}

// liquidPillMaterial builds interactive macOS 26 Liquid Glass for floating pills and capsules
// (e.g. jump-to-bottom pill, topbar quota capsule): vivid optical lens bezel refraction,
// rim lighting on hover, and subtle press expansion.
func liquidPillMaterial(p palette, tint, fallback mygostyle.Color, interactive, bypass bool) ui.Material {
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
	scaledTint := mygostyle.RGBA(tint.R, tint.G, tint.B, scaledAlpha)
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
func liquidDockMaterial(p palette, tint, fallback mygostyle.Color, clarity float32, bypass bool) ui.Material {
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
	scaledTint := mygostyle.RGBA(tint.R, tint.G, tint.B, scaledAlpha)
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
func floatingDockGlassTint(p palette, elevated bool) mygostyle.Color {
	if p.Mono {
		if p.Dark {
			if elevated {
				return mygostyle.RGBA(34, 37, 44, 0.48)
			}
			return mygostyle.RGBA(28, 31, 37, 0.36)
		}
		if elevated {
			return mygostyle.RGBA(255, 255, 255, 0.58)
		}
		return mygostyle.RGBA(255, 255, 255, 0.44)
	}
	if p.Spring {
		if p.Dark {
			if elevated {
				return mygostyle.RGBA(28, 35, 58, 0.30)
			}
			return mygostyle.RGBA(24, 30, 50, 0.22)
		}
		if elevated {
			return mygostyle.RGBA(255, 255, 255, 0.26)
		}
		return mygostyle.RGBA(255, 255, 255, 0.16)
	}
	if p.Nebula {
		if p.Dark {
			if elevated {
				return mygostyle.RGBA(24, 18, 56, 0.28)
			}
			return mygostyle.RGBA(22, 17, 50, 0.20)
		}
		if elevated {
			return mygostyle.RGBA(246, 245, 252, 0.26)
		}
		return mygostyle.RGBA(244, 243, 250, 0.16)
	}
	if p.Dark {
		if elevated {
			return mygostyle.RGBA(24, 24, 31, 0.32)
		}
		return mygostyle.RGBA(22, 22, 28, 0.24)
	}
	if elevated {
		return mygostyle.RGBA(255, 255, 255, 0.28)
	}
	return mygostyle.RGBA(255, 255, 255, 0.18)
}

// floatingDockGlassBorder returns a theme-harmonized crystalline hairline rim for floating
// Liquid Glass docks (avoiding harsh solid colored borders that break optical glass refraction).
func floatingDockGlassBorder(p palette) mygostyle.Color {
	if glassIsSolid(p.GlassLevel) {
		if p.Dark {
			return p.BorderStrong.Alpha(0.85)
		}
		return p.Border
	}
	if p.Mono {
		if p.Dark {
			return mygostyle.RGBA(255, 255, 255, 0.16)
		}
		return mygostyle.RGBA(24, 30, 42, 0.11)
	}
	if p.Spring {
		if p.Dark {
			return mygostyle.RGBA(255, 255, 255, 0.16)
		}
		return mygostyle.RGBA(36, 48, 52, 0.11)
	}
	if p.Nebula {
		if p.Dark {
			return mygostyle.RGBA(255, 255, 255, 0.16)
		}
		return mygostyle.RGBA(34, 26, 82, 0.11)
	}
	if p.Dark {
		return liquidGlassBorder(p)
	}
	return p.Border.Mix(liquidGlassBorder(p), 0.45)
}

// floatingDockGlassShadow returns the calibrated soft ambient lift for floating Liquid Glass docks.
func floatingDockGlassShadow(p palette) mygostyle.Color {
	if p.Dark {
		return mygostyle.RGBA(0, 0, 0, 0.46)
	}
	if p.Mono {
		return mygostyle.RGBA(18, 24, 34, 0.11)
	}
	if p.Spring {
		return mygostyle.RGBA(20, 44, 44, 0.11)
	}
	if p.Nebula {
		return mygostyle.RGBA(30, 22, 74, 0.11)
	}
	return mygostyle.RGBA(18, 24, 38, 0.11)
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
	spec := scaleGlassSheen(mygostyle.RGBA(255, 255, 255, specA), p.GlassLevel)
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
				{Color: mygostyle.Hex("#248F83").Alpha(0), At: 0},
				{Color: mygostyle.Hex("#248F83").Alpha(topA1), At: 0.35},
				{Color: mygostyle.Hex("#CBB27D").Alpha(topA2), At: 0.65},
				{Color: mygostyle.Hex("#CBB27D").Alpha(0), At: 1},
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
func liquidSettingsSheetMaterial(p palette, base mygostyle.Color, bypass bool) ui.Material {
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
			Tint:    frostedOpaqueFallback(base).Alpha(a),
			Clarity: scaleGlassClarity(0.42, p.GlassLevel),
		},
		Fallback:   frostedOpaqueFallback(base),
		SheenTop:   scaleGlassSheen(sheen.Alpha(0.55), p.GlassLevel),
		BypassBlur: bypass,
	}
}

// modalScrimGlassMaterial paints a translucent modal backdrop with velvety frosted blur
// scaled by the user's glass transparency preference (0% disables backdrop blur).
func modalScrimGlassMaterial(p palette, scrim mygostyle.Color, radius float32) frostedMaterial {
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
	if !tint.IsSet() {
		tint = mygostyle.RGBA(scrim.R, scrim.G, scrim.B, float32(scrim.A)/255.0)
	}
	if level > defaultGlassLevel {
		t := (level - defaultGlassLevel) / (1.0 - defaultGlassLevel)
		a := (float32(scrim.A) / 255.0) * (1.0 - 0.25*t)
		tint = mygostyle.RGBA(scrim.R, scrim.G, scrim.B, a)
	}
	return frostedMaterial{
		Radius:   scaleGlassBlurRadius(radius, level),
		Tint:     tint,
		Fallback: scrim,
	}
}

func toPopoverPlacement(placement overlay.Placement, offset float32) ui.Placement {
	side := ui.SideBottom
	switch placement {
	case overlay.Top:
		side = ui.SideTop
	case overlay.Left:
		side = ui.SideLeft
	case overlay.Right:
		side = ui.SideRight
	}
	return ui.Placement{Side: side, Align: mygostyle.Start, Offset: offset}
}

func overlayPlacementSide(placement overlay.Placement) motion.Side {
	switch placement {
	case overlay.Top:
		return motion.Top
	case overlay.Left:
		return motion.Left
	case overlay.Right:
		return motion.Right
	default:
		return motion.Bottom
	}
}

// liquidPopover is a drop-in Liquid Glass replacement for overlay.Popover that attaches
// a vivid curved-bezel Liquid Glass dropdown panel to anchor, expands from the anchor
// corner along SoftEase (150ms fade under ReduceMotion), and restores trigger focus on close.
func liquidPopover(
	key string,
	anchor ui.Element,
	open *ui.Signal[bool],
	placement overlay.Placement,
	pal func() palette,
	bypass func() bool,
	content func(),
) {
	if open == nil {
		return
	}
	c := ui.Current()
	anchor.OnClick(func() {
		open.Set(!open.Peek())
	})
	dir := overlayPlacementSide(placement)
	ui.PopoverBase(anchor, open, func(panel ui.Element) {
		panel.Key(key).Style(mygostyle.Dynamic(func() mygostyle.Attr {
			p := pal()
			rm := p.ReduceMotion || c.Preferences().ReduceMotion
			instant := p.InstantTransition || (bypass != nil && bypass())
			return mygostyle.Of(
				mygostyle.Padding(8),
				mygostyle.Radius(radiusShell),
				mygostyle.BorderWidth(1),
				mygostyle.BorderColor(liquidGlassBorder(p)),
				mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 16, Blur: 40, Spread: 0, Color: liquidGlassShadow(p)}),
				mygostyle.Overflow(mygostyle.Clip),
				mygostyle.TextColor(p.Text),
				panelCornerOpenTransition(dir, rm, instant),
			)
		})).MaterialFunc(func() ui.Material {
			return liquidDropdownMaterial(pal(), false)
		})
		if content != nil {
			panel.Children(content)
		}
	}, toPopoverPlacement(placement, 8))
}

const (
	liquidMenuPadding float32 = 5
	radiusMenuRow             = radiusShellInner - liquidMenuPadding
)

func liquidMenuPanelStyle(pal func() palette, dir motion.Side, bypass bool) mygostyle.Attr {
	c := ui.Current()
	return mygostyle.Dynamic(func() mygostyle.Attr {
		p := pal()
		rm := p.ReduceMotion || c.Preferences().ReduceMotion
		return mygostyle.Of(
			mygostyle.MinWidth(188),
			mygostyle.Padding(liquidMenuPadding),
			mygostyle.Radius(radiusShell),
			mygostyle.BorderWidth(shellBorderInset),
			mygostyle.BorderColor(liquidGlassBorder(p)),
			mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 16, Blur: 40, Spread: 0, Color: liquidGlassShadow(p)}),
			mygostyle.Overflow(mygostyle.Clip),
			mygostyle.TextColor(p.Text),
			panelCornerOpenTransition(dir, rm, bypass || p.InstantTransition),
		)
	})
}

func styleLiquidMenuPanel(panel ui.Element, pal func() palette, bypass bool) {
	styleLiquidMenuPanelDir(panel, pal, motion.Bottom, bypass)
}

func styleLiquidMenuPanelDir(panel ui.Element, pal func() palette, dir motion.Side, bypass bool) {
	panel.Style(liquidMenuPanelStyle(pal, dir, bypass))
	panel.MaterialFunc(func() ui.Material {
		return liquidDropdownMaterial(pal(), false)
	})
}

func styleLiquidMenuPanelReactive(panel ui.Element, pal func() palette, dir motion.Side, bypass func() bool) {
	c := ui.Current()
	panel.Style(mygostyle.Dynamic(func() mygostyle.Attr {
		p := pal()
		rm := p.ReduceMotion || c.Preferences().ReduceMotion
		instant := p.InstantTransition || (bypass != nil && bypass())
		return mygostyle.Of(
			mygostyle.MinWidth(188),
			mygostyle.Padding(liquidMenuPadding),
			mygostyle.Radius(radiusShell),
			mygostyle.BorderWidth(shellBorderInset),
			mygostyle.BorderColor(liquidGlassBorder(p)),
			mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 16, Blur: 40, Spread: 0, Color: liquidGlassShadow(p)}),
			mygostyle.Overflow(mygostyle.Clip),
			mygostyle.TextColor(p.Text),
			panelCornerOpenTransition(dir, rm, instant),
		)
	}))
	panel.MaterialFunc(func() ui.Material {
		return liquidDropdownMaterial(pal(), false)
	})
}

// glassOptionRowStyle returns Kephal's unified crystalline Liquid Glass selected & hover
// capsule styling for option rows inside floating popovers, replacing flat opaque fills.
func glassOptionRowStyle(pal func() palette, selected func() bool) mygostyle.Attr {
	return mygostyle.Dynamic(func() mygostyle.Attr {
		p := pal()
		sel := selected != nil && selected()
		if sel {
			if !glassIsSolid(p.GlassLevel) && !p.Dark {
				return mygostyle.Of(
					mygostyle.Background(settingsGlassActivePillBg(p)),
					mygostyle.BorderWidth(1),
					mygostyle.BorderColor(p.Accent.Alpha(0.32)),
					mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 1, Blur: 5, Spread: 0, Color: p.PrimaryFill.Alpha(0.10)}),
					p.TransitionAttr,
				)
			}
			return mygostyle.Of(
				mygostyle.Background(settingsGlassActivePillBg(p)),
				mygostyle.BorderWidth(1),
				mygostyle.BorderColor(p.Accent.Alpha(0.32)),
				p.TransitionAttr,
			)
		}
		hoverAttrs := mygostyle.Of(
			mygostyle.Background(settingsGlassHoverBg(p)),
			mygostyle.BorderColor(settingsGlassHoverBorder(p)),
		)
		if !glassIsSolid(p.GlassLevel) {
			sh := p.Shadow.Alpha(0.18)
			if p.Dark {
				sh = mygostyle.RGBA(0, 0, 0, 0.24)
			}
			hoverAttrs = mygostyle.Of(
				hoverAttrs,
				mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 1, Blur: 6, Spread: 0, Color: sh}),
			)
		}
		return mygostyle.Of(
			mygostyle.Background(mygostyle.Transparent),
			mygostyle.BorderWidth(1),
			mygostyle.BorderColor(mygostyle.Transparent),
			mygostyle.Hover(hoverAttrs),
			mygostyle.FocusVisible(hoverAttrs),
			p.TransitionAttr,
		)
	})
}

// styleGlassOptionRow applies Kephal's unified crystalline Liquid Glass selected & hover
// capsule styling to option rows inside floating popovers, replacing flat opaque fills.
func styleGlassOptionRow(row ui.Element, pal func() palette, selected func() bool) {
	row.Style(glassOptionRowStyle(pal, selected))
}

// File rows in the conversation and workspace use the same glass surface.
func styleFileListAction(row ui.Element, pal func() palette) {
	row.Style(mygostyle.Dynamic(func() mygostyle.Attr {
		p := pal()
		return mygostyle.Of(
			mygostyle.Background(mygostyle.Transparent),
			mygostyle.BorderWidth(1),
			mygostyle.BorderColor(mygostyle.Transparent),
			mygostyle.Hover(
				mygostyle.Background(settingsGlassHoverBg(p)),
				mygostyle.BorderColor(settingsGlassHoverBorder(p)),
			),
			mygostyle.Pressed(
				mygostyle.Background(settingsGlassActivePillBg(p)),
				mygostyle.BorderColor(p.Accent.Alpha(0.32)),
			),
			mygostyle.FocusVisible(
				mygostyle.Background(settingsGlassHoverBg(p)),
				mygostyle.BorderColor(p.Focus),
			),
			p.TransitionAttr,
		)
	}))
}

// liquidModalDialog renders a Liquid Glass modal dialog (matching Project Picker and Settings)
// with a frosted backdrop scrim, curved glass surface, specular rim, header bar, and close button.
func liquidModalDialog(
	key string,
	open *ui.Signal[bool],
	title func() string,
	width float32,
	pal func() palette,
	bypass func() bool,
	closeLabel func() string,
	body func(),
) {
	if open == nil {
		return
	}
	titleFn := title
	if titleFn == nil {
		titleFn = func() string { return "" }
	}
	closeLblFn := closeLabel
	if closeLblFn == nil {
		closeLblFn = func() string { return "Close" }
	}
	c := ui.Current()
	ui.DialogBase(open, func(backdrop, panel ui.Element) {
		backdrop.MaterialFunc(func() ui.Material {
			p := pal()
			backdropCol := mygostyle.RGBA(18, 22, 34, 0.34)
			if p.Dark {
				backdropCol = mygostyle.RGBA(5, 7, 16, 0.56)
			}
			return modalScrimGlassMaterial(p, backdropCol, 7)
		}).Style(
			mygostyle.Justify(mygostyle.Center),
			mygostyle.Align(mygostyle.Center),
			mygostyle.Padding(24),
			mygostyle.Dynamic(func() mygostyle.Attr {
				p := pal()
				rm := p.ReduceMotion || c.Preferences().ReduceMotion
				if bypass != nil && bypass() {
					p.InstantTransition = true
				}
				if testModalA11yObserver != nil {
					dur := 160 * time.Millisecond
					if rm {
						dur = reduceMotionFadeDur
					}
					if p.InstantTransition {
						dur = 0
					}
					testModalA11yObserver(key+"-backdrop", modalA11ySnapshot{
						Key:             key + "-backdrop",
						Duration:        dur,
						HasDisplacement: false,
						ReduceMotion:    rm,
					})
				}
				return overlayFadeTransition(p, rm)
			}),
		)
		panel.Key(key).MaterialFunc(func() ui.Material {
			return liquidDialogMaterial(pal(), false)
		}).Style(
			mygostyle.Width(width),
			mygostyle.MaxWidth(width),
			mygostyle.Radius(radiusShell),
			mygostyle.BorderWidth(1),
			mygostyle.Overflow(mygostyle.Clip),
			mygostyle.Dynamic(func() mygostyle.Attr {
				p := pal()
				rm := p.ReduceMotion || c.Preferences().ReduceMotion
				if bypass != nil && bypass() {
					p.InstantTransition = true
				}
				if testModalA11yObserver != nil {
					dur := 220 * time.Millisecond
					hasDisp := true
					if rm {
						dur = reduceMotionFadeDur
						hasDisp = false
					}
					if p.InstantTransition {
						dur = 0
						hasDisp = false
					}
					testModalA11yObserver(key+"-panel", modalA11ySnapshot{
						Key:             key + "-panel",
						Duration:        dur,
						HasDisplacement: hasDisp,
						ReduceMotion:    rm,
					})
				}
				return mygostyle.Of(
					mygostyle.BorderColor(liquidGlassBorder(p)),
					mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 28, Blur: 72, Spread: 0, Color: liquidGlassShadow(p)}),
					mygostyle.TextColor(p.Text),
					liquidModalPanelTransition(p, rm),
				)
			}),
		).Children(func() {
			ui.Column().Style(mygostyle.Width(mygostyle.Fill)).Children(func() {
				ui.Row().Style(
					mygostyle.Width(mygostyle.Fill),
					mygostyle.Padding(14, 16, 12, 18),
					mygostyle.Gap(10),
					mygostyle.Align(mygostyle.Center),
					mygostyle.BorderWidth(0, 0, 1, 0),
					mygostyle.BorderColor(func() mygostyle.Color { return pal().BorderSubtle }),
				).Children(func() {
					ui.Text(titleFn).Style(
						mygostyle.FontSize(14.5),
						mygostyle.FontWeight(650),
						mygostyle.TextColor(func() mygostyle.Color { return pal().Text }),
						mygostyle.Grow(1),
						mygostyle.SingleLine(true),
					)
					ui.ButtonBase().Key(key+"-close").Label(closeLblFn).Style(
						mygostyle.Width(26),
						mygostyle.Height(26),
						mygostyle.Radius(radiusControl),
						mygostyle.Align(mygostyle.Center),
						mygostyle.Justify(mygostyle.Center),
						mygostyle.Cursor(mygostyle.CursorPointer),
						mygostyle.Dynamic(func() mygostyle.Attr {
							p := pal()
							return mygostyle.Of(
								mygostyle.BorderWidth(1),
								mygostyle.BorderColor(mygostyle.Transparent),
								mygostyle.Hover(
									mygostyle.Background(settingsGlassHoverBg(p)),
									mygostyle.BorderColor(settingsGlassHoverBorder(p)),
								),
								p.TransitionAttr,
							)
						}),
					).OnClick(func() {
						open.Set(false)
					}).Children(func() {
						ui.Icon(kubai.X()).Style(
							mygostyle.FontSize(13.5),
							mygostyle.TextColor(func() mygostyle.Color { return pal().IconMuted }),
						)
					})
				})
				ui.Box().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Padding(14, 18, 16, 18)).Children(func() {
					if body != nil {
						body()
					}
				})
			})
		})
	})
}

func renderLiquidMenuItem(row ui.Element, it overlay.MenuItem, pal func() palette) {
	renderLiquidMenuItemWithHighlight(row, it, pal, nil)
}

func renderLiquidMenuItemWithHighlight(row ui.Element, it overlay.MenuItem, pal func() palette, highlightOwned func() bool) {
	row.Group().Label(it.Label).Disabled(it.Disabled).Style(
		mygostyle.Width(mygostyle.Fill),
		mygostyle.Height(30),
		mygostyle.Padding(0, 9),
		mygostyle.Gap(8),
		mygostyle.Radius(radiusMenuRow),
		mygostyle.Align(mygostyle.Center),
		mygostyle.Justify(mygostyle.Start),
		mygostyle.Dynamic(func() mygostyle.Attr {
			p := pal()
			if it.Disabled {
				return mygostyle.Of(
					mygostyle.Background(mygostyle.Transparent),
					mygostyle.BorderWidth(1),
					mygostyle.BorderColor(mygostyle.Transparent),
					mygostyle.Opacity(0.45),
					mygostyle.Cursor(mygostyle.CursorNotAllowed),
					p.TransitionAttr,
				)
			}
			if highlightOwned != nil && highlightOwned() {
				return mygostyle.Of(
					mygostyle.Background(mygostyle.Transparent),
					mygostyle.BorderWidth(1),
					mygostyle.BorderColor(mygostyle.Transparent),
					mygostyle.Cursor(mygostyle.CursorPointer),
					p.TransitionAttr,
				)
			}
			var activeAttrs mygostyle.Attr
			if it.Danger {
				activeAttrs = mygostyle.Of(
					mygostyle.Background(p.DangerSurface),
					mygostyle.BorderColor(p.Danger.Alpha(0.28)),
				)
			} else {
				activeAttrs = mygostyle.Of(
					mygostyle.Background(settingsGlassHoverBg(p).Mix(p.Accent, 0.12)),
					mygostyle.BorderColor(settingsGlassHoverBorder(p).Mix(p.Accent, 0.24)),
				)
				if !glassIsSolid(p.GlassLevel) {
					sh := p.Shadow.Alpha(0.18)
					if p.Dark {
						sh = mygostyle.RGBA(0, 0, 0, 0.24)
					}
					activeAttrs = mygostyle.Of(
						activeAttrs,
						mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 1, Blur: 6, Spread: 0, Color: sh}),
					)
				}
			}
			return mygostyle.Of(
				mygostyle.Background(mygostyle.Transparent),
				mygostyle.BorderWidth(1),
				mygostyle.BorderColor(mygostyle.Transparent),
				mygostyle.Cursor(mygostyle.CursorPointer),
				mygostyle.Hover(activeAttrs),
				mygostyle.Focused(activeAttrs),
				mygostyle.FocusVisible(activeAttrs),
				p.TransitionAttr,
			)
		}),
	)

	row.Children(func() {
		if it.Icon != nil {
			ui.Icon(it.Icon).Style(
				mygostyle.FontSize(13.5),
				mygostyle.NoShrink(true),
				mygostyle.Dynamic(func() mygostyle.Attr {
					p := pal()
					if it.Danger {
						return mygostyle.TextColor(p.Danger)
					}
					if it.Disabled {
						return mygostyle.TextColor(p.IconMuted)
					}
					return mygostyle.Of(
						mygostyle.TextColor(p.IconMuted),
						mygostyle.GroupHover(mygostyle.TextColor(p.Accent)),
						mygostyle.GroupFocusWithin(mygostyle.TextColor(p.Accent)),
					)
				}),
			)
		}
		ui.Text(it.Label).Style(
			mygostyle.FontSize(12.5),
			mygostyle.FontWeight(500),
			mygostyle.TextColor(func() mygostyle.Color {
				p := pal()
				if it.Danger {
					return p.Danger
				}
				return p.Text
			}),
			mygostyle.SingleLine(true),
			mygostyle.Ellipsis("…"),
			mygostyle.Grow(1),
			mygostyle.MinWidth(0),
		)
		if it.Extra != "" {
			ui.Text(it.Extra).Style(
				mygostyle.FontSize(11),
				mygostyle.TextColor(func() mygostyle.Color { return pal().TextSubtle }),
				mygostyle.SingleLine(true),
				mygostyle.NoShrink(true),
			)
		}
		if it.Hotkey != "" {
			display.Hotkey(it.Hotkey, display.HotkeyProps{Compact: true, Size: ltheme.Small})
		}
	})
}

func renderLiquidMenuBody(
	list ui.Element,
	staggerKey string,
	hlKey string,
	itemKeyPrefix string,
	items func() []overlay.MenuItem,
	pal func() palette,
	bypass func() bool,
	newDivider func(idx int) ui.Element,
	newRow func(itemKey string) ui.Element,
	onChoose func(key string),
	autoFocusFirst ...bool,
) {
	c := ui.Current()
	focusFirst := len(autoFocusFirst) > 0 && autoFocusFirst[0]
	list.Children(func() {
		ui.Dynamic(func() {
			if items == nil {
				return
			}
			menuItems := items()
			p0 := ui.Untrack(pal)
			rm0 := p0.ReduceMotion || ui.Untrack(c.Preferences).ReduceMotion
			instant0 := p0.InstantTransition || (bypass != nil && ui.Untrack(bypass))
			stagger := beginMenuStagger(list, staggerKey, len(menuItems), rm0, instant0)
			hoveredKey := ui.NewSignal("")
			focusedKey := ui.NewSignal("")
			hlOwned := ui.NewSignal(false)
			hlItems := make([]menuHighlightItem, 0, len(menuItems))
			visIdx := 0
			for i, item := range menuItems {
				it := item
				if it.Divider {
					div := newDivider(i).Style(
						mygostyle.Width(mygostyle.Fill),
						mygostyle.Height(1),
						mygostyle.Margin(4, 6),
						mygostyle.Background(func() mygostyle.Color { return pal().BorderSubtle }),
					)
					stagger.Apply(div, visIdx, 1)
					continue
				}
				itemKey := fmt.Sprintf("%s-%d-%s", itemKeyPrefix, i, it.Key)
				row := newRow(itemKey)
				renderLiquidMenuItemWithHighlight(row, it, pal, hlOwned.Get)
				baseOp := float32(1)
				if it.Disabled {
					baseOp = 0.45
				}
				stagger.Apply(row, visIdx, baseOp)
				visIdx++
				if !it.Disabled {
					if focusFirst {
						row.AutoFocus()
						focusFirst = false
					}
					hlItems = append(hlItems, menuHighlightItem{Key: itemKey, El: row, Danger: it.Danger})
					rk := itemKey
					row.OnHover(func(in bool) {
						if in {
							hoveredKey.Set(rk)
						} else if hoveredKey.Peek() == rk {
							hoveredKey.Set("")
						}
					})
					row.OnFocus(func(in bool) {
						if in {
							focusedKey.Set(rk)
						} else if focusedKey.Peek() == rk {
							focusedKey.Set("")
						}
					})
					selKey := it.Key
					row.OnClick(func() {
						if onChoose != nil {
							onChoose(selKey)
						}
					})
				}
			}

			type menuHLWatchKey struct {
				active  string
				kbd     bool
				rm      bool
				instant bool
				size    ui.Size
			}
			listSize := list.Size()
			ui.Watch(func() menuHLWatchKey {
				hk := hoveredKey.Get()
				fk := focusedKey.Get()
				ak := hk
				kbd := false
				if fk != "" && hk == "" {
					ak = fk
					kbd = true
				}
				p := pal()
				rm := p.ReduceMotion || c.Preferences().ReduceMotion
				inst := p.InstantTransition || (bypass != nil && bypass())
				return menuHLWatchKey{
					active:  ak,
					kbd:     kbd,
					rm:      rm,
					instant: inst,
					size:    listSize.Get(),
				}
			}, func(k, _ menuHLWatchKey) {
				snap := attachSlidingMenuHighlight(list, hlKey, k.active, hlItems, menuHighlightOpts{
					Radius:            radiusMenuRow,
					KeyboardTriggered: k.kbd,
					ReduceMotion:      k.rm,
					Instant:           k.instant,
				}, func(pt *ui.Painter, pr ui.Rect, dangerMix, _, alpha float32) {
					paintLiquidMenuHighlight(pt, ui.Untrack(pal), pr, radiusMenuRow, dangerMix, alpha)
				})
				if hlOwned.Peek() != snap.Active {
					hlOwned.Set(snap.Active)
				}
			})
		})
	})
}

// liquidDropdownMenu is a drop-in Liquid Glass replacement for overlay.DropdownMenu:
// renders the trigger button and a corner-expanding Liquid Glass dropdown menu with
// 25ms item stagger, a single sliding hover/keyboard highlight capsule, and trigger focus return.
func liquidDropdownMenu(
	key string,
	open *ui.Signal[bool],
	items func() []overlay.MenuItem,
	pal func() palette,
	bypass func() bool,
	renderTrigger func(trigger ui.Element),
	onSelect func(key string),
) {
	trigger := ui.ButtonBase().Key(key + "-trigger")
	if renderTrigger != nil {
		renderTrigger(trigger)
	}
	if open == nil {
		return
	}
	trigger.OnClick(func() {
		open.Set(!open.Peek())
	})

	ui.PopoverBase(trigger, open, func(panel ui.Element) {
		panel.Key(key + "-menu")
		styleLiquidMenuPanelReactive(panel, pal, motion.Bottom, bypass)
		panel.Children(func() {
			list := ui.Column().Key(key+"-menu-list").Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(1.5))
			renderLiquidMenuBody(
				list,
				key+"-menu",
				key+"-menu-hl",
				key+"-item",
				items,
				pal,
				bypass,
				func(idx int) ui.Element { return ui.Box().Key(fmt.Sprintf("%s-div-%d", key, idx)) },
				func(itemKey string) ui.Element { return ui.ButtonBase().Key(itemKey) },
				func(selKey string) {
					open.Set(false)
					if onSelect != nil {
						onSelect(selKey)
					}
				},
				trigger.FocusVisible(),
			)
		})
	}, ui.Placement{Side: ui.SideBottom, Align: mygostyle.End, Offset: 6})
}

// liquidContextMenu is a drop-in Liquid Glass replacement for overlay.ContextMenu:
// opens from the click corner with 25ms item stagger and a single sliding hover/keyboard
// highlight capsule matching liquidDropdownMenu.
func liquidContextMenu(
	target ui.Element,
	items func() []overlay.MenuItem,
	pal func() palette,
	bypass func() bool,
	onSelect func(key string),
) {
	open := ui.NewSignal(false)
	m := ui.ContextMenuBase(target, open)
	m.Popup(func(panel ui.Element) {
		styleLiquidMenuPanelReactive(panel, pal, motion.Bottom, bypass)
		panel.Children(func() {
			list := ui.Column().Key("liquid-ctx-list").Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(1.5))
			renderLiquidMenuBody(
				list,
				"liquid-ctx",
				"liquid-ctx-hl",
				"ctx",
				items,
				pal,
				bypass,
				func(idx int) ui.Element { return m.Separator().Key(idx) },
				func(itemKey string) ui.Element { return m.Item().Key(itemKey) },
				func(selKey string) {
					if onSelect != nil {
						onSelect(selKey)
					}
				},
			)
		})
	})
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

// attachSelectionContextMenu attaches a floating "Add to conversation | Copy"
// action pill on selection release plus a right-click Liquid Glass PopoverMenu
// to host so right-clicking preserves selection highlight and focus cleanly.
func (s *desktop) attachSelectionContextMenu(host ui.Element, threadID, key string, fullText func() string) {
	c := ui.Current()
	dismissedSel := ui.NewSignal("")
	var dragStartX, dragStartY, dragEndX, dragEndY float32
	var hasAnchor bool

	host.OnPointer(func(ev ui.PointerEvent) {
		if ev.Button != 0 {
			return
		}
		switch ev.Kind {
		case ui.PointerPress:
			dragStartX, dragStartY = ev.X, ev.Y
			dragEndX, dragEndY = ev.X, ev.Y
			hasAnchor = true
			if dismissedSel.Peek() != "" {
				dismissedSel.Set("")
			}
		case ui.PointerMove, ui.PointerRelease:
			dragEndX, dragEndY = ev.X, ev.Y
		}
	})

	pinCoords := func() (float32, float32) {
		if hasAnchor {
			return max(dragStartX, dragEndX) + 6, max(float32(0), max(dragStartY, dragEndY)-10)
		}
		hb := host.Bounds()
		return max(float32(8), hb.W-28), 4
	}

	readFullText := func() string {
		if fullText == nil {
			return ""
		}
		return strings.TrimSpace(ui.Untrack(fullText))
	}

	// Floating "Add to conversation | Copy" action pill shown after drag selection releases.
	showPill := ui.NewMemo(func() bool {
		if host.Selecting() {
			return false
		}
		selText := joinSelectedMarkdownTexts(host.SelectedTexts())
		if selText == "" || selText == dismissedSel.Get() {
			return false
		}
		if strings.TrimSpace(threadID) != "" {
			return true
		}
		rx := s.rxInit()
		return !rx.composingNew.Get() && strings.TrimSpace(rx.selected.Get()) != ""
	})

	ui.Show(showPill, func() {
		ui.AttachTo(host, ui.Placement{Side: ui.SideTop, Align: mygostyle.Center, Offset: 8}, func(panel ui.Element) {
			panel.Key(key + "/sel-pill").KeepFocus().Style(mygostyle.Dynamic(func() mygostyle.Attr {
				p := s.pal()
				return mygostyle.Of(
					mygostyle.Direction(mygostyle.Horizontal),
					mygostyle.Align(mygostyle.Center),
					mygostyle.Height(34),
					mygostyle.Padding(3),
					mygostyle.Radius(radiusCard),
					mygostyle.BorderWidth(1),
					mygostyle.BorderColor(liquidGlassBorder(p)),
					mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 6, Blur: 20, Spread: 0, Color: liquidGlassShadow(p)}),
					panelCornerOpenTransition(motion.Top, p.ReduceMotion, p.InstantTransition),
				)
			})).MaterialFunc(func() ui.Material {
				return liquidPopoverMaterial(s.pal(), false)
			}).Children(func() {
				pillBtnStyle := mygostyle.Dynamic(func() mygostyle.Attr {
					p := s.pal()
					return mygostyle.Of(
						mygostyle.Height(28),
						mygostyle.Padding(0, 11),
						mygostyle.Radius(radiusControl),
						mygostyle.Align(mygostyle.Center),
						mygostyle.Cursor(mygostyle.CursorPointer),
						mygostyle.Hover(mygostyle.Background(settingsGlassHoverBg(p))),
						p.TransitionAttr,
					)
				})

				addLbl := s.trSig("Add to conversation")
				ui.ButtonBase().Key(key + "/sel-pill-add").KeepFocus().Label(addLbl).Style(pillBtnStyle).OnClick(func() {
					selText := joinSelectedMarkdownTexts(host.SelectedTexts())
					if selText == "" {
						return
					}
					if targetThreadID := s.resolveAnnotationThreadID(threadID); targetThreadID != "" {
						pinX, pinY := pinCoords()
						s.addSelectionAnnotation(targetThreadID, key, selText, pinX, pinY)
					}
					dismissedSel.Set(selText)
				}).Children(func() {
					ui.Text(addLbl).Style(
						mygostyle.FontSize(12.5),
						mygostyle.FontWeight(540),
						mygostyle.TextColor(func() mygostyle.Color { return s.pal().Text }),
						mygostyle.SingleLine(true),
					)
				})

				ui.Box().Style(
					mygostyle.Width(1),
					mygostyle.Height(16),
					mygostyle.Margin(0, 2),
					mygostyle.Background(func() mygostyle.Color { return s.pal().BorderSubtle }),
					mygostyle.NoShrink(true),
				)

				copyLbl := s.trSig("Copy")
				ui.ButtonBase().Key(key + "/sel-pill-copy").KeepFocus().Label(copyLbl).Style(pillBtnStyle).OnClick(func() {
					selText := joinSelectedMarkdownTexts(host.SelectedTexts())
					if selText == "" {
						return
					}
					c.Clipboard().SetText(selText)
					dismissedSel.Set(selText)
				}).Children(func() {
					ui.Text(copyLbl).Style(
						mygostyle.FontSize(12.5),
						mygostyle.FontWeight(540),
						mygostyle.TextColor(func() mygostyle.Color { return s.pal().Text }),
						mygostyle.SingleLine(true),
					)
				})
			})
		})
	})

	host.PopoverMenu(func(m *ui.Menu) {
		styleGlassMenu(m, s.palPeek())
		selText := joinSelectedMarkdownTexts(host.SelectedTexts())
		trimmedFull := readFullText()
		targetThreadID := s.resolveAnnotationThreadID(threadID)

		if selText != "" {
			if targetThreadID != "" {
				m.Item(s.tr("Add to conversation")).OnClick(func() {
					pinX, pinY := pinCoords()
					s.addSelectionAnnotation(targetThreadID, key, selText, pinX, pinY)
					dismissedSel.Set(selText)
				})
				m.Separator()
			}
			m.Item(s.tr("Copy")).Shortcut(ui.Cmd, ui.KeyC).OnClick(func() {
				c.Clipboard().SetText(selText)
				dismissedSel.Set(selText)
			})
			if trimmedFull != "" && trimmedFull != strings.TrimSpace(selText) {
				m.Separator()
				m.Item(s.tr("Copy full text")).OnClick(func() {
					c.Clipboard().SetText(trimmedFull)
					dismissedSel.Set(selText)
				})
			}
			return
		}

		// Standalone selectable text or empty selection: delegate Copy / Select All
		// to MyGo's EditItems so selectable text copies its active selection range.
		m.EditItems()
		if trimmedFull != "" {
			m.Separator()
			m.Item(s.tr("Copy full text")).OnClick(func() {
				c.Clipboard().SetText(trimmedFull)
			})
		}
	})
}

func (s *desktop) attachSelectableTextMenu(el ui.Element, threadID, key string, fullText func() string) {
	s.attachSelectionContextMenu(el, threadID, key, fullText)
}
