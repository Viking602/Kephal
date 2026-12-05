package ui

import (
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/buildinfo"
	"kephal/internal/ui/kubai"
)

// vortexSidebarBrand renders the open theme-adaptive Vortex v6 brand mark + wordmark
// (+ subtle champagne-gold FireFly badge when FireFly theme is active).
func vortexSidebarBrand(c *ui.Context, p palette) ui.Element {
	if p.Spring {
		return ui.Row(c).Gap(7).AlignItems(ui.Center).Shrink(0).Children(func() {
			vortexBrandMark(c, p, 17)
			ui.Text(c, buildinfo.ProductName).FontSize(14.5).FontWeight(700).LetterSpacing(-0.2).
				TextColor(p.Text).SingleLine().Shrink(0)
			ui.Row(c).Height(18).Padding(0, 6).Radius(9).AlignItems(ui.Center).Shrink(0).
				Background(p.Accent2Fill.Alpha(0.22)).Border(1, p.Accent2Fill.Alpha(0.55)).Children(func() {
				ui.Text(c, "FireFly").FontSize(10).FontWeight(660).TextColor(p.Accent2).SingleLine()
			})
		})
	}
	return ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
		vortexBrandMark(c, p, 16)
		ui.Text(c, buildinfo.ProductName).FontSize(14.5).FontWeight(650).LetterSpacing(-0.25).
			TextColor(p.Text).SingleLine().Shrink(0)
	})
}

// nebulaGradientButton renders the D-full-spec Section 5.12 SendGrad primary button.
func nebulaGradientButton(c *ui.Context, p palette, key, label string, icon *ui.SVG, height float32, disabled bool, onClick func()) ui.Element {
	rad := float32(8)
	fontSize := float32(12.5)
	iconSize := float32(13.5)
	padX := float32(12)
	if height <= 26 {
		rad = 6
		fontSize = 11.5
		iconSize = 12.5
		padX = 10
	} else if height >= 34 {
		rad = 10
		fontSize = 13
		iconSize = 14.5
		padX = 14
	}
	btn := ui.ButtonBase(c.Key(key)).Label(label).Height(height).Padding(0, padX).Gap(6).
		Radius(rad).AlignItems(ui.Center).Justify(ui.Center).Shrink(0).
		Disabled(disabled).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.42).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
	}
	hov := btn.Hovered()
	prs := btn.Pressed()
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		c0, c1 := p.SendGrad[0], p.SendGrad[1]
		if !disabled && hov && !prs {
			c0 = c0.Mix(ui.Hex("#FFFFFF"), 0.08)
			c1 = c1.Mix(ui.Hex("#FFFFFF"), 0.08)
		} else if !disabled && prs {
			c0 = c0.Mix(ui.Hex("#000000"), 0.08)
			c1 = c1.Mix(ui.Hex("#000000"), 0.08)
		}
		if !disabled {
			pt.Shadow(r, rad, 0, 2, 14, 0, p.SendGrad[0].Alpha(0.32))
		}
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Stops: []ui.GradientStop{
				{Color: c0, At: 0},
				{Color: c1, At: 1},
			},
		}, rad)
		pt.Fill(ui.Rect{X: r.X + 2, Y: r.Y + 0.5, W: max(float32(0), r.W-4), H: 1}, ui.RGBA(255, 255, 255, 0.24), 0.5)
	})
	btn.Children(func() {
		if icon != nil {
			ui.Icon(c, icon).FontSize(iconSize).TextColor(ui.Hex("#FFFFFF")).Shrink(0)
		}
		ui.Text(c, label).FontSize(fontSize).FontWeight(600).TextColor(ui.Hex("#FFFFFF")).SingleLine()
	})
	if onClick != nil {
		btn.OnClick(onClick)
	}
	return btn
}

// nebulaSecondaryButton renders the D-full-spec Section 5.12 secondary glass button.
func nebulaSecondaryButton(c *ui.Context, p palette, key, label string, icon *ui.SVG, height float32, disabled bool, onClick func()) ui.Element {
	rad := float32(8)
	fontSize := float32(12)
	iconSize := float32(13)
	padX := float32(11)
	if height <= 26 {
		rad = 6
		fontSize = 11.5
		iconSize = 12
		padX = 9
	}
	btn := ui.ButtonBase(c.Key(key)).Label(label).Height(height).Padding(0, padX).Gap(5.5).
		Radius(rad).AlignItems(ui.Center).Justify(ui.Center).Shrink(0).
		Disabled(disabled).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.42).Cursor(ui.CursorNotAllowed).Background(p.Surface).Border(1, p.Border)
	} else {
		btn.Cursor(ui.CursorPointer)
		switch {
		case btn.Pressed():
			btn.Background(p.SurfacePressed).Border(1, p.BorderStrong)
		case btn.Hovered():
			btn.Background(p.SurfaceHover).Border(1, p.BorderStrong)
		default:
			btn.Background(p.SurfaceRaised).Border(1, p.Border)
		}
	}
	btn.Children(func() {
		if icon != nil {
			ui.Icon(c, icon).FontSize(iconSize).TextColor(p.IconMuted).Shrink(0)
		}
		ui.Text(c, label).FontSize(fontSize).FontWeight(560).TextColor(p.Text).SingleLine()
	})
	if onClick != nil {
		btn.OnClick(onClick)
	}
	return btn
}

// nebulaDangerButton renders either a soft or solid Danger action button (Spec 5.12 & 40-remove-project-confirm).
func nebulaDangerButton(c *ui.Context, p palette, key, label string, icon *ui.SVG, height float32, solid, disabled bool, onClick func()) ui.Element {
	rad := float32(8)
	fontSize := float32(12)
	iconSize := float32(13)
	padX := float32(12)
	if height <= 26 {
		rad = 6
		fontSize = 11.5
		iconSize = 12
		padX = 9
	}
	btn := ui.ButtonBase(c.Key(key)).Label(label).Height(height).Padding(0, padX).Gap(5.5).
		Radius(rad).AlignItems(ui.Center).Justify(ui.Center).Shrink(0).
		Disabled(disabled).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.42).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
	}
	fg := p.Danger
	if solid {
		fg = ui.Hex("#FFFFFF")
		bg := p.Danger
		if !disabled && btn.Hovered() {
			bg = p.Danger.Mix(ui.Hex("#FFFFFF"), 0.08)
		} else if !disabled && btn.Pressed() {
			bg = p.Danger.Mix(ui.Hex("#000000"), 0.12)
		}
		btn.Background(bg)
		if !disabled {
			btn.Shadow(0, 2, 12, 0, p.Danger.Alpha(0.32))
		}
	} else {
		bg := p.Danger.Alpha(0.14)
		bd := p.Danger.Alpha(0.40)
		if !disabled && btn.Hovered() {
			bg = p.Danger.Alpha(0.22)
			bd = p.Danger.Alpha(0.55)
		}
		btn.Background(bg).Border(1, bd)
	}
	btn.Children(func() {
		if icon != nil {
			ui.Icon(c, icon).FontSize(iconSize).TextColor(fg).Shrink(0)
		}
		ui.Text(c, label).FontSize(fontSize).FontWeight(600).TextColor(fg).SingleLine()
	})
	if onClick != nil {
		btn.OnClick(onClick)
	}
	return btn
}

// nebulaStatusPill renders the Section 2.2 status capsule (H=18, R=9, 10/650, 14% fill + 34% border).
func nebulaStatusPill(c *ui.Context, label string, hue ui.Color) {
	ui.Row(c).Height(18).Padding(0, 6).Radius(9).AlignItems(ui.Center).Shrink(0).
		Background(hue.Alpha(0.14)).Border(1, hue.Alpha(0.34)).Children(func() {
		ui.Text(c, label).FontSize(10).FontWeight(650).TextColor(hue).SingleLine()
	})
}

// nebulaCheckbox renders the Section 5.12 15×15 checkbox (SendGrad + white check when selected).
func nebulaCheckbox(c *ui.Context, p palette, checked bool) {
	const checkboxRadius float32 = 4
	box := ui.Box(c).Size(15, 15).Radius(checkboxRadius).Center().Shrink(0)
	if checked {
		box.Draw(func(pt *ui.Painter, r ui.Rect) {
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 135,
				Stops: []ui.GradientStop{
					{Color: p.SendGrad[0], At: 0},
					{Color: p.SendGrad[1], At: 1},
				},
			}, checkboxRadius)
		})
		box.Children(func() {
			ui.Icon(c, kubai.Check()).FontSize(10).TextColor(ui.Hex("#FFFFFF"))
		})
	} else {
		box.Border(1.5, p.BorderStrong)
	}
}

func nebulaToggleSwitch(c *ui.Context, p palette, key, label string, checked bool, disabled bool, onChange func(bool)) {
	next := checked
	btn := ui.SwitchBase(c.Key(key), &next).Label(label).Size(32, 18).Radius(radiusPill).
		Disabled(disabled).Transition(p.Transition)
	if disabled {
		btn.Opacity(0.42).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
	}
	target := boolToF32(next)
	pos := target
	if p.ReduceMotion || c.Preferences().ReduceMotion || p.Transition.Duration < 0 {
		btn.Jump("sw-pos", target)
	} else {
		pos = clampF32(btn.AnimateTo("sw-pos", target, ui.Animation{Spring: ui.SpringOptions{Duration: 200 * time.Millisecond, Bounce: 0.12}}), 0, 1)
	}
	bg, border := glassChoiceTrackColors(p)
	if btn.Hovered() && !disabled {
		border = p.BorderStrong
	}
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		trackRadius := r.H / 2
		pt.Fill(r, bg, trackRadius)
		if pos > 0 {
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 90,
				Stops: []ui.GradientStop{
					{Color: p.SendGrad[0].Alpha(pos), At: 0},
					{Color: p.SendGrad[1].Alpha(pos), At: 1},
				},
			}, trackRadius)
		}
		pt.Stroke(r, border.Mix(p.Accent.Alpha(0.55), pos), trackRadius, 1)
		kx := r.X + 3 + pos*(r.W-18)
		ky := r.Y + (r.H-12)/2
		kr := ui.Rect{X: kx, Y: ky, W: 12, H: 12}
		pt.Shadow(kr, 6, 0, 1, 3, 0, ui.RGBA(0, 0, 0, 0.28))
		pt.Fill(kr, ui.Hex("#FFFFFF"), 6)
	})
	if btn.Changed() && next != checked && onChange != nil {
		onChange(next)
		}
}

// nebulaEmptyState renders the Section 5.11 empty state card (40px tile, 13/620 title, 11.5 desc, optional CTA).
func nebulaEmptyState(c *ui.Context, p palette, icon *ui.SVG, title, desc, actionLabel string, onAction func()) {
	ui.Column(c).FillWidth().Padding(24, 16).Gap(10).AlignItems(ui.Center).Children(func() {
		ui.Box(c).Size(40, 40).Radius(12).Center().Background(p.Surface).Border(1, p.Border).Children(func() {
			if icon != nil {
				ui.Icon(c, icon).FontSize(18).TextColor(p.IconMuted)
			}
		})
		ui.Text(c, title).FontSize(13).FontWeight(620).TextColor(p.Text).TextAlign(ui.Center)
		if desc != "" {
			ui.Text(c, desc).FontSize(11.5).LineHeight(1.5).TextColor(p.TextMuted).MaxWidth(260).TextAlign(ui.Center)
		}
		if actionLabel != "" && onAction != nil {
			nebulaSecondaryButton(c, p, "empty-cta-"+title, actionLabel, nil, 28, false, onAction)
		}
	})
}

// nebulaModalBackdropColor returns the Section 3.4 modal scrim color.
func nebulaModalBackdropColor(dark bool) ui.Color {
	if dark {
		return ui.RGBA(6, 4, 18, 0.62)
	}
	return ui.RGBA(28, 24, 56, 0.28)
}

// nebulaSessionStatusColor returns exact Section 2.2 status colors for Dark & Light.
func nebulaSessionStatusColor(dark bool, kind string) ui.Color {
	switch kind {
	case "approval":
		if dark {
			return ui.Hex("#FBBF24")
		}
		return ui.Hex("#9A4A06")
	case "running":
		if dark {
			return ui.Hex("#60A5FA")
		}
		return ui.Hex("#2563EB")
	case "confirm":
		if dark {
			return ui.Hex("#F472B6")
		}
		return ui.Hex("#BE185D")
	case "done":
		if dark {
			return ui.Hex("#34D399")
		}
		return ui.Hex("#047857")
	case "failed":
		if dark {
			return ui.Hex("#F87171")
		}
		return ui.Hex("#BE123C")
	default: // idle
		if dark {
			return ui.Hex("#8B5CF6")
		}
		return ui.Hex("#6D28D9")
	}
}
