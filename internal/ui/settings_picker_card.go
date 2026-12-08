package ui

import (
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type settingsPickerCard struct {
	Key              string
	Name, Desc, Meta func() string
	Icon             *ui.SVG
	Badge            func(palette) settingsPickerBadge
	Selected, Dimmed func() bool
}

type settingsPickerBadge struct {
	Label      string
	Foreground style.Color
	Background style.Color
}

// settingsPickerCardGrid keeps card widths uniform, including the last row.
func settingsPickerCardGrid(n, cols int, cardH float32, card func(int)) {
	for i := 0; i < n; i += cols {
		end := min(i+cols, n)
		ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
			for j := i; j < end; j++ {
				card(j)
			}
			for k := end - i; k < cols; k++ {
				ui.Box().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(cardH),
					style.Padding(11, 13), style.BorderWidth(1.5), style.BorderColor(style.Transparent))
			}
		})
	}
}

// bindSettingsPickerSurface keeps the selection on the card itself while its
// label, status badge and keyboard focus remain independently legible.
func bindSettingsPickerSurface(card ui.Element, pal func() palette, selected, dimmed func() bool, radius float32) {
	c := ui.Current()
	card.Disabled(dimmed).AccessSelected(selected).Style(style.BorderWidth(1.5), style.Dynamic(func() style.Attr {
		p := pal()
		opaque := c.Preferences().ReduceTransparency || glassIsSolid(p.GlassLevel)
		if selected() {
			base := settingsGlassTint(p, 0.50, 0.28)
			if opaque {
				base = p.PanelOpaque
			} else if p.Dark {
				// Keep secondary ink legible beneath the bright glass rim.
				base = p.Canvas.Alpha(scaleGlassTint(0.70, p.GlassLevel))
			}
			return style.Of(style.Background(base), style.Cursor(style.CursorPointer), style.BorderColor(settingsGlassCardBorder(p)),
				style.FocusVisible(style.BorderColor(p.Focus)))
		}
		fill, hover := settingsGlassTint(p, 0.34, 0.28), settingsGlassHoverBg(p)
		if opaque {
			fill, hover = p.PanelOpaque, p.SurfaceHover.Over(p.PanelOpaque)
		}
		base := style.Of(style.Background(fill), style.BorderColor(p.BorderSubtle))
		if dimmed() {
			return style.Of(base, style.Cursor(style.CursorNotAllowed), style.Opacity(0.56))
		}
		return style.Of(base, style.Cursor(style.CursorPointer),
			style.Hover(style.Background(hover), style.BorderColor(settingsGlassHoverBorder(p))))
	}))
	progress := ui.NewAnimated(boolToF32(ui.Untrack(selected)), ui.Animation{})
	ui.Watch(selected, func(on, _ bool) {
		p := pal()
		duration := elasticPillLeadDur
		if p.ReduceMotion {
			duration = reduceMotionFadeDur
		} else if card.FocusVisible() {
			duration = elasticPillKeyLeadDur
		}
		if p.InstantTransition {
			progress.Jump(boolToF32(on))
		} else {
			progress.Animate(boolToF32(on), ui.Animation{Duration: duration, Ease: ui.EaseOut, NonMotion: true})
		}
	})
	var colors palette
	ui.Effect(func() {
		colors = pal()
		_ = progress.Get()
		card.Repaint()
	})
	card.Draw(func(pt *ui.Painter, r ui.Rect) {
		paintLiquidActivePill(pt, r, radius, colors, progress.Peek())
	})
}

func settingsPickerOptionCard(pal func() palette, o settingsPickerCard, cardH float32, tr style.Attr, onClick func()) {
	badge := ui.NewMemo(func() settingsPickerBadge { return o.Badge(pal()) })
	card := ui.ButtonBase().Key(o.Key).Label(o.Name).Style(
		style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(cardH), style.Overflow(style.Clip),
		style.Padding(11, 13), style.Gap(5), style.Radius(radiusCard), style.Direction(style.Vertical),
		style.Align(style.Start), style.Justify(style.Start), tr,
	)
	bindSettingsPickerSurface(card, pal, o.Selected, o.Dimmed, radiusCard)
	card.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Height(20), style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			if o.Icon != nil {
				ui.Icon(o.Icon).Style(style.FontSize(14), style.NoShrink(true), style.TextColor(func() style.Color {
					p := pal()
					if o.Selected() {
						return p.Accent
					}
					if o.Dimmed() {
						return p.TextSubtle
					}
					return p.IconMuted
				}))
			}
			ui.Text(o.Name).Style(style.FontSize(13), style.FontWeight(620), style.SingleLine(true),
				style.Ellipsis("…"), style.Grow(1), style.MinWidth(0), style.TextColor(func() style.Color {
					p := pal()
					if o.Dimmed() {
						return p.TextMuted
					}
					return p.Text
				}))
			ui.Show(func() bool { return badge.Get().Label != "" }, func() {
				ui.Box().Key(o.Key+"-badge").Style(style.Height(19), style.Padding(0, 7), style.Radius(999),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.BorderWidth(1), tr,
					style.Background(func() style.Color { return badge.Get().Background }),
					style.BorderColor(func() style.Color { return badge.Get().Foreground.Alpha(0.28) }),
				).Children(func() {
					ui.Text(func() string { return badge.Get().Label }).Style(style.FontSize(10), style.FontWeight(580),
						style.TextColor(func() style.Color { return badge.Get().Foreground }), style.SingleLine(true))
				})
			})
		})
		ui.Show(func() bool { return o.Desc() != "" }, func() {
			ui.Text(o.Desc).Style(style.FontSize(11.5), style.LineHeight(1.38), style.Grow(1), style.MinHeight(0),
				style.TextColor(func() style.Color {
					p := pal()
					if o.Dimmed() {
						return p.TextSubtle
					}
					return p.TextMuted
				}))
		})
		ui.Show(func() bool { return o.Meta() != "" }, func() {
			ui.Text(o.Meta).Style(style.Font(func() string { return pal().CodeFont }), style.FontSize(10.5),
				style.TextColor(func() style.Color {
					p := pal()
					if o.Selected() {
						return p.TextMuted
					}
					return p.TextSubtle
				}), style.SingleLine(true),
				style.Ellipsis("…"), style.Width(style.Fill), style.NoShrink(true))
		})
	}).OnClick(onClick)
}
