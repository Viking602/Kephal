package ui

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/buildinfo"
	"kephal/internal/ui/kubai"
)

// kephalSidebarBrand renders the open theme-adaptive Kephal v6 brand mark + wordmark
// (+ subtle champagne-gold FireFly badge when FireFly theme is active).
func kephalSidebarBrand(pal func() palette) ui.Element {
	return ui.Row().Style(
		s.Align(s.Center), s.NoShrink(true),
		s.Gap(func() float32 {
			if pal().Spring {
				return 7
			}
			return 6
		}),
	).Children(func() {
		kephalBrandMarkReactive(pal, 17)
		ui.Text(buildinfo.ProductName).Style(
			s.FontSize(14.5), s.SingleLine(true), s.NoShrink(true),
			s.TextColor(func() s.Color { return pal().Text }),
			s.Dynamic(func() s.Attr {
				if pal().Spring {
					return s.Of(s.FontWeight(700), s.LetterSpacing(-0.2))
				}
				return s.Of(s.FontWeight(650), s.LetterSpacing(-0.25))
			}),
		)
		ui.Show(func() bool { return pal().Spring }, func() {
			ui.Row().Style(
				s.Height(18), s.Padding(0, 6), s.Radius(9), s.Align(s.Center), s.NoShrink(true),
				s.BorderWidth(1),
				s.Background(func() s.Color { return pal().Accent2Fill.Alpha(0.22) }),
				s.BorderColor(func() s.Color { return pal().Accent2Fill.Alpha(0.55) }),
			).Children(func() {
				ui.Text("FireFly").Style(
					s.FontSize(10), s.FontWeight(660), s.SingleLine(true),
					s.TextColor(func() s.Color { return pal().Accent2 }),
				)
			})
		})
	})
}

// nebulaGradientButton renders the D-full-spec Section 5.12 SendGrad primary button.
func nebulaGradientButton[S ui.StringValue, B ui.BoolValue](
	pal func() palette, key string, label S, icon *ui.SVG, height float32, disabled B, onClick func(),
) ui.Element {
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
	hovered := ui.NewSignal(false)
	pressed := ui.NewSignal(false)
	btn := ui.ButtonBase().Key(key).Label(label).Disabled(disabled).Style(
		s.Height(height), s.Padding(0, padX), s.Gap(6), s.Radius(rad),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.Cursor(s.CursorPointer),
		s.Disabled(s.Opacity(0.42), s.Cursor(s.CursorNotAllowed)),
		s.Dynamic(func() s.Attr { return pal().TransitionAttr }),
	)
	btn.OnHover(func(in bool) { hovered.Set(in) })
	btn.OnPress(func(in bool) { pressed.Set(in) })
	ui.Effect(func() {
		_ = pal()
		_ = hovered.Get()
		_ = pressed.Get()
		_ = readBool(disabled)
		btn.Repaint()
	})
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := ui.Untrack(pal)
		dis := pt.Disabled()
		hov := hovered.Peek()
		prs := pressed.Peek()
		c0, c1 := p.SendGrad[0], p.SendGrad[1]
		if !dis && hov && !prs {
			c0 = c0.Mix(s.Hex("#FFFFFF"), 0.08)
			c1 = c1.Mix(s.Hex("#FFFFFF"), 0.08)
		} else if !dis && prs {
			c0 = c0.Mix(s.Hex("#000000"), 0.08)
			c1 = c1.Mix(s.Hex("#000000"), 0.08)
		}
		if !dis {
			pt.Shadow(r, rad, 0, 2, 14, 0, p.SendGrad[0].Alpha(0.32))
		}
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Stops: []ui.GradientStop{
				{Color: c0, At: 0},
				{Color: c1, At: 1},
			},
		}, rad)
		pt.Fill(ui.Rect{X: r.X + 2, Y: r.Y + 0.5, W: max(float32(0), r.W-4), H: 1}, s.RGBA(255, 255, 255, 0.24), 0.5)
	})
	btn.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(s.FontSize(iconSize), s.TextColor(s.Hex("#FFFFFF")), s.NoShrink(true))
		}
		ui.Text(label).Style(s.FontSize(fontSize), s.FontWeight(600), s.TextColor(s.Hex("#FFFFFF")), s.SingleLine(true))
	})
	if onClick != nil {
		btn.OnClick(onClick)
	}
	return btn
}

// nebulaSecondaryButton renders the D-full-spec Section 5.12 secondary glass button.
func nebulaSecondaryButton[S ui.StringValue, B ui.BoolValue](
	pal func() palette, key string, label S, icon *ui.SVG, height float32, disabled B, onClick func(),
) ui.Element {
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
	btn := ui.ButtonBase().Key(key).Label(label).Disabled(disabled).Style(
		s.Height(height), s.Padding(0, padX), s.Gap(5.5), s.Radius(rad),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.BorderWidth(1), s.Cursor(s.CursorPointer),
		s.Dynamic(func() s.Attr {
			p := pal()
			return s.Of(
				s.Background(p.SurfaceRaised), s.BorderColor(p.Border),
				s.Hover(s.Background(p.SurfaceHover), s.BorderColor(p.BorderStrong)),
				s.Pressed(s.Background(p.SurfacePressed), s.BorderColor(p.BorderStrong)),
				s.Disabled(s.Opacity(0.42), s.Cursor(s.CursorNotAllowed), s.Background(p.Surface), s.BorderColor(p.Border)),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(
				s.FontSize(iconSize), s.NoShrink(true),
				s.TextColor(func() s.Color { return pal().IconMuted }),
			)
		}
		ui.Text(label).Style(
			s.FontSize(fontSize), s.FontWeight(560), s.SingleLine(true),
			s.TextColor(func() s.Color { return pal().Text }),
		)
	})
	if onClick != nil {
		btn.OnClick(onClick)
	}
	return btn
}

// nebulaDangerButton renders either a soft or solid Danger action button.
func nebulaDangerButton[S ui.StringValue, B ui.BoolValue](
	pal func() palette, key string, label S, icon *ui.SVG, height float32, solid bool, disabled B, onClick func(),
) ui.Element {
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
	btn := ui.ButtonBase().Key(key).Label(label).Disabled(disabled).Style(
		s.Height(height), s.Padding(0, padX), s.Gap(5.5), s.Radius(rad),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.Cursor(s.CursorPointer),
		s.Dynamic(func() s.Attr {
			p := pal()
			if solid {
				return s.Of(
					s.Background(p.Danger),
					s.TextColor(s.Hex("#FFFFFF")),
					s.Shadow(s.BoxShadow{Y: 2, Blur: 12, Color: p.Danger.Alpha(0.32)}),
					s.Hover(s.Background(p.Danger.Mix(s.Hex("#FFFFFF"), 0.08))),
					s.Pressed(s.Background(p.Danger.Mix(s.Hex("#000000"), 0.12))),
					s.Disabled(s.Opacity(0.42), s.Cursor(s.CursorNotAllowed), s.Shadow(s.BoxShadow{})),
					p.TransitionAttr,
				)
			}
			return s.Of(
				s.Background(p.Danger.Alpha(0.14)),
				s.BorderWidth(1), s.BorderColor(p.Danger.Alpha(0.40)),
				s.TextColor(p.Danger),
				s.Hover(s.Background(p.Danger.Alpha(0.22)), s.BorderColor(p.Danger.Alpha(0.55))),
				s.Disabled(s.Opacity(0.42), s.Cursor(s.CursorNotAllowed)),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(s.FontSize(iconSize), s.NoShrink(true))
		}
		ui.Text(label).Style(s.FontSize(fontSize), s.FontWeight(600), s.SingleLine(true))
	})
	if onClick != nil {
		btn.OnClick(onClick)
	}
	return btn
}

// nebulaStatusPill renders the Section 2.2 status capsule (H=18, R=9, 10/650, 14% fill + 34% border).
func nebulaStatusPill[S ui.StringValue](label S, hue s.Color) {
	ui.Row().Style(
		s.Height(18), s.Padding(0, 6), s.Radius(9), s.Align(s.Center), s.NoShrink(true),
		s.Background(hue.Alpha(0.14)), s.BorderWidth(1), s.BorderColor(hue.Alpha(0.34)),
	).Children(func() {
		ui.Text(label).Style(s.FontSize(10), s.FontWeight(650), s.TextColor(hue), s.SingleLine(true))
	})
}

// nebulaCheckbox renders the Section 5.12 15×15 checkbox (SendGrad + white check when selected).
func nebulaCheckbox[B ui.BoolValue](pal func() palette, checked B) {
	const checkboxRadius float32 = 4
	isChecked := func() bool { return readBool(checked) }
	box := ui.Box().Style(
		s.Width(15), s.Height(15), s.Radius(checkboxRadius),
		s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true),
		s.Dynamic(func() s.Attr {
			if isChecked() {
				return s.BorderWidth(0)
			}
			return s.Of(s.BorderWidth(1.5), s.BorderColor(pal().BorderStrong))
		}),
	)
	ui.Effect(func() {
		_ = pal()
		_ = isChecked()
		box.Repaint()
	})
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		if !ui.Untrack(isChecked) {
			return
		}
		p := ui.Untrack(pal)
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 135,
			Stops: []ui.GradientStop{
				{Color: p.SendGrad[0], At: 0},
				{Color: p.SendGrad[1], At: 1},
			},
		}, checkboxRadius)
	})
	box.Children(func() {
		ui.Show(isChecked, func() {
			ui.Icon(kubai.Check()).Style(s.FontSize(10), s.TextColor(s.Hex("#FFFFFF")))
		})
	})
}

func animateControlValue(target func() float32, snap func() bool, animation ui.Animation) *ui.Animated {
	value := ui.NewAnimated(ui.Untrack(target), animation)
	type state struct {
		target float32
		snap   bool
	}
	ui.Watch(func() state {
		return state{target: target(), snap: snap()}
	}, func(next, prev state) {
		if next.snap {
			value.Jump(next.target)
		} else if next.target != prev.target {
			value.Set(next.target)
		}
	})
	return value
}

func nebulaToggleSwitch[S ui.StringValue, B1 ui.BoolValue, B2 ui.BoolValue](
	pal func() palette, key string, label S, checked B1, disabled B2, onChange func(bool),
) {
	valSig := ui.NewSignal(ui.Untrack(func() bool { return readBool(checked) }))
	if _, isStatic := any(checked).(bool); !isStatic {
		ui.Watch(func() bool { return readBool(checked) }, func(v, _ bool) {
			if valSig.Peek() != v {
				valSig.Set(v)
			}
		})
	}
	hovered := ui.NewSignal(false)
	posAnim := animateControlValue(func() float32 {
		return boolToF32(valSig.Get())
	}, func() bool {
		p := pal()
		return p.ReduceMotion || p.InstantTransition
	}, ui.Animation{Spring: ui.SpringOptions{Duration: 200 * time.Millisecond, Bounce: 0.12}})

	btn := ui.SwitchBase(valSig).Key(key).Label(label).Disabled(disabled).Style(
		s.Width(32), s.Height(18), s.Radius(radiusPill),
		s.Cursor(s.CursorPointer),
		s.Disabled(s.Opacity(0.42), s.Cursor(s.CursorNotAllowed)),
		s.Dynamic(func() s.Attr { return pal().TransitionAttr }),
	)
	btn.OnHover(func(in bool) { hovered.Set(in) })
	btn.OnChange(func() {
		if onChange != nil {
			onChange(valSig.Peek())
		}
	})
	ui.Effect(func() {
		_ = pal()
		_ = hovered.Get()
		_ = readBool(disabled)
		_ = posAnim.Get()
		btn.Repaint()
	})
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := ui.Untrack(pal)
		pos := clampF32(posAnim.Peek(), 0, 1)
		bg, border := glassChoiceTrackColors(p)
		if hovered.Peek() && !pt.Disabled() {
			border = p.BorderStrong
		}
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
		pt.Border(r, border.Mix(p.Accent.Alpha(0.55), pos), 1, trackRadius)
		kx := r.X + 3 + pos*(r.W-18)
		ky := r.Y + (r.H-12)/2
		kr := ui.Rect{X: kx, Y: ky, W: 12, H: 12}
		pt.Shadow(kr, 6, 0, 1, 3, 0, s.RGBA(0, 0, 0, 0.28))
		pt.Fill(kr, s.Hex("#FFFFFF"), 6)
	})
}

// nebulaEmptyState renders the Section 5.11 empty state card (40px tile, 13/620 title, 11.5 desc, optional CTA).
func nebulaEmptyState[S1 ui.StringValue, S2 ui.StringValue, S3 ui.StringValue](
	pal func() palette, icon *ui.SVG, title S1, desc S2, actionLabel S3, onAction func(),
) {
	ui.Column().Style(s.Width(s.Fill), s.Padding(24, 16), s.Gap(10), s.Align(s.Center)).Children(func() {
		ui.Box().Style(
			s.Width(40), s.Height(40), s.Radius(12), s.Align(s.Center), s.Justify(s.Center),
			s.BorderWidth(1),
			s.Background(func() s.Color { return pal().Surface }),
			s.BorderColor(func() s.Color { return pal().Border }),
		).Children(func() {
			if icon != nil {
				ui.Icon(icon).Style(
					s.FontSize(18),
					s.TextColor(func() s.Color { return pal().IconMuted }),
				)
			}
		})
		ui.Text(title).Style(
			s.FontSize(13), s.FontWeight(620), s.TextAlign(s.Center),
			s.TextColor(func() s.Color { return pal().Text }),
		)
		ui.Show(func() bool { return readString(desc) != "" }, func() {
			ui.Text(desc).Style(
				s.FontSize(11.5), s.LineHeight(1.5), s.MaxWidth(260), s.TextAlign(s.Center),
				s.TextColor(func() s.Color { return pal().TextMuted }),
			)
		})
		if onAction != nil {
			ui.Show(func() bool { return readString(actionLabel) != "" }, func() {
				nebulaSecondaryButton(pal, "empty-cta", actionLabel, nil, 28, false, onAction)
			})
		}
	})
}

// nebulaModalBackdropColor returns the Section 3.4 modal scrim color.
func nebulaModalBackdropColor(dark bool) s.Color {
	if dark {
		return s.RGBA(6, 4, 18, 0.62)
	}
	return s.RGBA(28, 24, 56, 0.28)
}

// nebulaSessionStatusColor returns exact Section 2.2 status colors for Dark & Light.
func nebulaSessionStatusColor(dark bool, kind string) s.Color {
	switch kind {
	case "approval":
		if dark {
			return s.Hex("#FBBF24")
		}
		return s.Hex("#9A4A06")
	case "running":
		if dark {
			return s.Hex("#60A5FA")
		}
		return s.Hex("#2563EB")
	case "confirm":
		if dark {
			return s.Hex("#F472B6")
		}
		return s.Hex("#BE185D")
	case "done":
		if dark {
			return s.Hex("#34D399")
		}
		return s.Hex("#047857")
	case "failed":
		if dark {
			return s.Hex("#F87171")
		}
		return s.Hex("#BE123C")
	default: // idle
		if dark {
			return s.Hex("#8B5CF6")
		}
		return s.Hex("#6D28D9")
	}
}
