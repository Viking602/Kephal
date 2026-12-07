package ui

import (
	"kephal/internal/ui/kubai"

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

func settingsPickerOptionCard(pal func() palette, o settingsPickerCard, cardH float32, tr style.Attr, onClick func()) {
	badge := ui.NewMemo(func() settingsPickerBadge { return o.Badge(pal()) })
	card := ui.ButtonBase().Key(o.Key).Label(o.Name).Disabled(o.Dimmed).Selected(o.Selected).Style(
		style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(cardH), style.Overflow(style.Clip),
		style.Padding(11, 13), style.Gap(5), style.Radius(radiusCard), style.Direction(style.Vertical),
		style.Align(style.Start), style.Justify(style.Start), style.BorderWidth(1.5), tr,
		style.Dynamic(func() style.Attr {
			p := pal()
			switch {
			case o.Selected():
				return style.Of(style.Cursor(style.CursorPointer), style.Background(p.SurfaceRaised), style.BorderColor(p.TextMuted))
			case o.Dimmed():
				return style.Of(style.Cursor(style.CursorNotAllowed), style.Opacity(0.56),
					style.Background(settingsGlassTint(p, 0.34, 0.28)), style.BorderColor(p.BorderSubtle))
			default:
				return style.Of(style.Cursor(style.CursorPointer), style.Background(settingsGlassTint(p, 0.34, 0.28)),
					style.BorderColor(p.BorderSubtle), style.Hover(style.Background(settingsGlassHoverBg(p)), style.BorderColor(p.BorderStrong)))
			}
		}),
	)
	card.Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Height(20), style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			ui.DynamicOn(o.Selected, func(selected bool) {
				icon := o.Icon
				if selected {
					icon = kubai.Check()
				}
				if icon != nil {
					ui.Icon(icon).Style(style.FontSize(14), style.NoShrink(true), style.TextColor(func() style.Color {
						p := pal()
						if selected {
							return p.Text
						}
						if o.Dimmed() {
							return p.TextSubtle
						}
						return p.IconMuted
					}))
				}
			})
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
				style.TextColor(func() style.Color { return pal().TextSubtle }), style.SingleLine(true),
				style.Ellipsis("…"), style.Width(style.Fill), style.NoShrink(true))
		})
	}).OnClick(onClick)
}
