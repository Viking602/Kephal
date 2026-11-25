package ui

import (
	"fmt"

	"github.com/egoist/mygo/plugins/glass"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

// frostedMaterial paints a calibrated frosted or translucent silk glass surface:
//   - When Radius > 0 and not bypassed: GPU Gaussian backdrop blur (MyGo Metal shader)
//     + translucent tinted wash + subtle top frost glaze + 1px inner specular catchlight.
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

	// 2. Crisp optical specular top sheen (subtle light catch enhancing curved glass depth).
	if m.SheenTop.A > 0 {
		paintGlassOpticalSheen(p, box, radii, m.SheenTop, ui.Transparent)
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
			sheenH := min(box.H*0.36, 56)
			if sheenH > 4 {
				p.FillGradient(ui.Rect{X: box.X, Y: box.Y, W: box.W, H: sheenH}, ui.LinearGradient{
					Angle: 180,
					Stops: []ui.GradientStop{
						{Color: sheenTop, At: 0},
						{Color: sheenTop.Alpha(0), At: 1},
					},
				}, 0)
			}
		}
		if specEdge.A > 0 {
			inset := min(rad*0.55, 10)
			w := box.W - inset*2
			if w > 8 {
				p.FillGradient(ui.Rect{X: box.X + inset, Y: box.Y + 0.5, W: w, H: 1}, ui.LinearGradient{
					Angle: 90,
					Stops: []ui.GradientStop{
						{Color: specEdge.Alpha(0), At: 0},
						{Color: specEdge, At: 0.16},
						{Color: specEdge, At: 0.84},
						{Color: specEdge.Alpha(0), At: 1},
					},
				}, 0.5)
			}
		}
	})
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
	rim := ui.RGBA(255, 255, 255, 0.58)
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
// (composer card & execution plan dock) so both layers align geometrically.
func floatingDockRadius(p palette) float32 {
	if p.Nebula {
		return 16
	}
	return 12
}

// floatingDockGlassTint returns the theme-calibrated Liquid Glass tint shared by floating
// chat docks (composer card & execution plan dock). When elevated is true (focused composer
// or expanded plan checklist), translucency gently firms up for crisp text legibility.
func floatingDockGlassTint(p palette, elevated bool) ui.Color {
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
	if p.Spring {
		if p.Dark {
			return ui.RGBA(255, 255, 255, 0.14)
		}
		return ui.RGBA(182, 141, 71, 0.28)
	}
	if p.Nebula {
		if p.Dark {
			return ui.RGBA(255, 255, 255, 0.15)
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
	if p.Spring {
		return p.Shadow.Alpha(0.45)
	}
	if p.Nebula {
		return p.Shadow.Alpha(0.36)
	}
	if p.Dark {
		return ui.RGBA(0, 0, 0, 0.48)
	}
	return ui.RGBA(18, 24, 38, 0.11)
}

// paintFloatingDockTopCatchlight draws the subtle luminous top-rim hairline signature of
// Vortex floating docks (Spring mint-to-gold, Nebula iris sheen, or crystalline white edge).
func paintFloatingDockTopCatchlight(pt *ui.Painter, r ui.Rect, p palette, vis float32) {
	if glassIsSolid(p.GlassLevel) || vis <= 0.01 || r.W <= 64 {
		return
	}
	inset := min(r.W*0.12, 28)
	lineRect := ui.Rect{X: r.X + inset, Y: r.Y, W: r.W - inset*2, H: 1.5}
	if p.Spring {
		topA1, topA2 := float32(0.42)*vis, float32(0.55)*vis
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
		}, 0.75)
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
		}, 0.75)
		return
	}
	specA := float32(0.55) * vis
	if p.Dark {
		specA = 0.16 * vis
	}
	spec := scaleGlassSheen(ui.RGBA(255, 255, 255, specA), p.GlassLevel)
	if spec.A == 0 {
		return
	}
	pt.FillGradient(ui.Rect{X: r.X + inset, Y: r.Y + 0.5, W: r.W - inset*2, H: 1}, ui.LinearGradient{
		Angle: 90,
		Stops: []ui.GradientStop{
			{Color: spec.Alpha(0), At: 0},
			{Color: spec, At: 0.22},
			{Color: spec, At: 0.78},
			{Color: spec.Alpha(0), At: 1},
		},
	}, 0.5)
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
func liquidPopoverMaterialAlpha(p palette, lightAlpha, darkAlpha, clarity float32, bypass bool) ui.Material {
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
	a := float32(0.36)
	if p.Dark {
		a = 0.40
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
// a vivid curved-bezel Liquid Glass dropdown panel to anchor and wires click toggling.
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
	ui.PopoverBase(c.Key(key), anchor, open, func(panel ui.Element) {
		var tr ui.ElementTransition
		switch placement {
		case overlay.Top:
			panel.AttachTo(anchor, ui.AnchorTopStart, ui.AnchorBottomStart).Margin(0, 0, 8, 0).AttachedOrigin()
			tr = motion.Toward(motion.Popup(), motion.Top)
		case overlay.Left:
			panel.AttachTo(anchor, ui.AnchorTopLeft, ui.AnchorTopRight).Margin(0, 8, 0, 0).AttachedOrigin()
			tr = motion.Toward(motion.Popup(), motion.Left)
		case overlay.Right:
			panel.AttachTo(anchor, ui.AnchorTopRight, ui.AnchorTopLeft).Margin(0, 0, 0, 8).AttachedOrigin()
			tr = motion.Toward(motion.Popup(), motion.Right)
		default: // overlay.Bottom
			panel.AttachTo(anchor, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(8, 0, 0, 0).AttachedOrigin()
			tr = motion.Toward(motion.Popup(), motion.Bottom)
		}
		panel.Padding(8).Radius(16).
			Material(liquidDropdownMaterial(p, bypass)).
			Border(1, liquidGlassBorder(p)).
			Shadow(0, 16, 40, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(tr)
		panel.Children(content)
	})
}

func styleLiquidMenuPanel(panel ui.Element, p palette, bypass bool) {
	panel.MinWidth(188).Padding(5).Radius(14).
		Material(liquidDropdownMaterial(p, bypass)).
		Border(1, liquidGlassBorder(p)).
		Shadow(0, 16, 40, 0, liquidGlassShadow(p)).
		Clip().TextColor(p.Text).Transition(motion.Popup())
}

// styleGlassOptionRow applies Vortex's unified crystalline Liquid Glass selected & hover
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
	ui.DialogBase(c.Key(key), open, func(backdrop, panel ui.Element) {
		backdrop.Material(modalScrimGlassMaterial(p, backdropCol, 7)).Justify(ui.Center).AlignItems(ui.Center).Padding(24)
		panel.Width(width).MaxWidth(width).Radius(16).
			Material(liquidDialogMaterial(p, bypass)).
			Border(1, liquidGlassBorder(p)).
			Shadow(0, 28, 72, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(motion.Modal()).Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				ui.Row(c).FillWidth().Padding(14, 16, 12, 18).Gap(10).AlignItems(ui.Center).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Text(c, title).FontSize(14.5).FontWeight(650).TextColor(p.Text).Grow(1).SingleLine()
					xBtn := ui.ButtonBase(c.Key(key+"-close")).Label(closeLabel).
						Size(26, 26).Radius(8).Center().Border(1, ui.Transparent).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if xBtn.Hovered() {
						xBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					}
					xBtn.Children(func() {
						ui.Icon(c, lucide.X()).FontSize(13.5).TextColor(p.IconMuted)
					}).OnClick(func() { *open = false })
				})
				ui.Box(c).FillWidth().Padding(14, 18, 16, 18).Children(body)
			})
		})
	})
}

func renderLiquidMenuItem(c *ui.Context, row ui.Element, it overlay.MenuItem, p palette) {
	row.Label(it.Label).
		FillWidth().Height(30).Padding(0, 9).Gap(8).Radius(9).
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
			if it.Danger {
				row.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.28))
			} else {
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
	}
	row.Children(func() {
		if it.Icon != nil {
			ui.Icon(c, it.Icon).FontSize(13.5).TextColor(icFg).Shrink(0)
		}
		wt := 500
		if active && !it.Danger {
			wt = 560
		}
		ui.Text(c, it.Label).FontSize(12.5).FontWeight(wt).TextColor(fg).
			SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
		if it.Extra != "" {
			ui.Text(c, it.Extra).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		if it.Hotkey != "" {
			display.Hotkey(c, it.Hotkey, display.HotkeyProps{Compact: true, Size: ltheme.Small})
		}
	})
}

// liquidDropdownMenu is a drop-in Liquid Glass replacement for overlay.DropdownMenu:
// renders the trigger button and a vivid curved-bezel Liquid Glass dropdown menu,
// returning the chosen MenuItem.Key on the frame it is clicked.
func liquidDropdownMenu(
	c *ui.Context,
	key string,
	open *bool,
	items []overlay.MenuItem,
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

	var chosen string
	ui.PopoverBase(c.Key(key+"-menu"), trigger, open, func(panel ui.Element) {
		panel.AttachTo(trigger, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
		styleLiquidMenuPanel(panel, p, bypass)
		panel.Children(func() {
			ui.Column(c).FillWidth().Gap(1.5).Children(func() {
				for i, item := range items {
					it := item
					if it.Divider {
						ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						continue
					}
					row := ui.ButtonBase(c.Key(fmt.Sprintf("%s-item-%d-%s", key, i, it.Key)))
					renderLiquidMenuItem(c, row, it, p)
					row.OnClick(func() {
						*open = false
						chosen = it.Key
					})
				}
			})
		})
	})
	return chosen
}

// liquidContextMenu is a drop-in Liquid Glass replacement for overlay.ContextMenu:
// opens at the right-click / Ctrl-click location on target with the exact same Liquid Glass
// bezel, typography, hover highlights, and divider rhythm as liquidDropdownMenu.
func liquidContextMenu(
	c *ui.Context,
	target ui.Element,
	items []overlay.MenuItem,
	p palette,
	bypass bool,
) string {
	open := ui.Local(target, "liquidContextMenu", func() bool { return false })
	m := ui.ContextMenuBase(c, target, open)
	var chosen string
	m.Popup(func(panel ui.Element) {
		panel.AttachedOrigin()
		styleLiquidMenuPanel(panel, p, bypass)
		panel.Children(func() {
			ui.Column(c).FillWidth().Gap(1.5).Children(func() {
				for i, item := range items {
					it := item
					if it.Divider {
						ui.Box(c.Key(i)).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						continue
					}
					row := m.Item()
					renderLiquidMenuItem(c, row, it, p)
					if row.Clicked() && !it.Disabled {
						*open = false
						chosen = it.Key
					}
				}
			})
		})
	})
	return chosen
}
