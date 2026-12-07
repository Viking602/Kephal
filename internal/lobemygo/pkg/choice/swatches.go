package choice

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/internal/l10n"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type ColorSwatch struct {
	// Color is the swatch's color; a fully transparent one shows a checkerboard.
	Color s.Color
	// Title names the color in a tooltip and to assistive technology.
	Title string
}

type ColorSwatchesProps struct {
	// Colors are the swatches, in order.
	Colors []ColorSwatch
	// Size is a swatch's side in DIPs: 24 when zero.
	Size float32
	// Square rounds the swatches' corners instead of making them circles.
	Square bool
	// EnableColorPicker adds a button opening a ColorPicker for a color of one's own, which then
	// shows as a swatch of its own after the others.
	EnableColorPicker bool
	// Alpha lets the color picker choose the opacity too.
	Alpha bool
}

var swatchTransition = &ui.Transition{
	Animation: ui.Animation{Duration: 150 * time.Millisecond, Ease: motion.EaseOut},
	Colors:    true,
	Shadow:    true,
}

var hueTurnGradient = ui.ConicGradient{
	Stops: []ui.GradientStop{
		{Color: s.Hex("#f5222d"), At: 0},
		{Color: s.Hex("#fa541c"), At: 1.0 / 12},
		{Color: s.Hex("#fa8c16"), At: 2.0 / 12},
		{Color: s.Hex("#faad14"), At: 3.0 / 12},
		{Color: s.Hex("#fadb14"), At: 4.0 / 12},
		{Color: s.Hex("#a0d911"), At: 5.0 / 12},
		{Color: s.Hex("#52c41a"), At: 6.0 / 12},
		{Color: s.Hex("#13c2c2"), At: 7.0 / 12},
		{Color: s.Hex("#1677ff"), At: 8.0 / 12},
		{Color: s.Hex("#2f54eb"), At: 9.0 / 12},
		{Color: s.Hex("#722ed1"), At: 10.0 / 12},
		{Color: s.Hex("#eb2f96"), At: 11.0 / 12},
		{Color: s.Hex("#f5222d"), At: 1},
	},
}

// ColorSwatches chooses one of p.Colors into value from a row of swatches; the chosen one shows a
// check. The arrows move among them.
func ColorSwatches(value *ui.Signal[s.Color], p ColorSwatchesProps) ui.Element {
	tk := theme.TokensOf()
	size := p.Size
	if size <= 0 {
		size = 24
	}
	radius := size / 2
	if p.Square {
		radius = tk.BorderRadius
	}
	chosen := ui.NewSelector[s.Color](value)
	restRing := s.BoxShadow{Spread: 1, Color: tk.FillSecondary, Inset: true}
	chosenRing := s.BoxShadow{Spread: 1, Color: tk.Fill, Inset: true}
	hoverRing := s.BoxShadow{Spread: 2, Color: tk.Text}

	return ui.RadioGroup(func() {
		for i, sw := range p.Colors {
			sw := sw
			bgAttr := s.Background(sw.Color)
			if sw.Color.A == 0 {
				bgAttr = s.Of(s.Background(tk.BgContainer), s.Overflow(s.Clip))
			}
			b := ui.RadioBase(value, sw.Color).Key(i).Style(
				s.Width(size), s.Height(size),
				s.Radius(radius),
				s.Align(s.Center), s.Justify(s.Center),
				s.NoShrink(true),
				s.Cursor(s.CursorPointer),
				bgAttr,
				s.Shadow(restRing),
				s.Hover(s.Shadow(restRing, hoverRing)),
				s.When(func() bool { return chosen.Is(sw.Color) },
					s.Shadow(chosenRing),
					s.Hover(s.Shadow(chosenRing, hoverRing)),
				),
				ui.Animate(swatchTransition),
			)
			if sw.Title != "" {
				b.Label(sw.Title)
				overlay.Tooltip(b, sw.Title, overlay.TooltipProps{})
			}
			b.Children(func() {
				if sw.Color.A == 0 {
					checker(tk, size)
				}
				ui.Show(func() bool { return chosen.Is(sw.Color) }, func() {
					ui.Icon(lucide.Check()).Style(s.FontSize(14), s.TextColor(checkColor(sw.Color, tk)))
				})
			})
		}
		if p.EnableColorPicker {
			customPicker(tk, value, p, size, radius)
		}
	}).Style(s.Direction(s.Horizontal), s.Wrap(true), s.Gap(6))
}

func customPicker(tk *theme.Tokens, value *ui.Signal[s.Color], p ColorSwatchesProps, size, radius float32) {
	presets := make([]s.Color, len(p.Colors))
	for i, sw := range p.Colors {
		presets[i] = sw.Color
	}
	isCustom := ui.NewMemo(func() bool {
		v := value.Get()
		if !v.IsSet() {
			return false
		}
		for _, sw := range p.Colors {
			if sw.Color == v {
				return false
			}
		}
		return true
	})

	picker := ColorPickerProps{Alpha: p.Alpha, Presets: presets}
	restRing := s.BoxShadow{Spread: 1, Color: tk.FillSecondary, Inset: true}
	customRing := s.BoxShadow{Spread: 1, Color: tk.Fill, Inset: true}
	hoverRing := s.BoxShadow{Spread: 2, Color: tk.Text}

	ui.Box().Style(
		s.Width(1), s.Height(size*0.75),
		s.Margin(0, 2), s.AlignSelf(s.Center),
		s.Background(tk.FillSecondary),
	)
	ui.Show(isCustom, func() {
		hovered := ui.NewSignal(false)
		chip := ui.ButtonBase().Key("custom").Label(func() string {
			return formatHex(value.Get())
		}).Style(
			s.Width(size), s.Height(size),
			s.Radius(radius), s.Overflow(s.Clip),
			s.Align(s.Center), s.Justify(s.Center),
			s.NoShrink(true), s.Cursor(s.CursorPointer),
			s.Shadow(customRing),
			s.Hover(s.Shadow(customRing, hoverRing)),
		).OnHover(func(in bool) { hovered.Set(in) })
		chip.Children(func() {
			colorTile(tk, value)
			ui.Row().Style(
				s.Position(s.Absolute), s.Width(s.Fill), s.Height(s.Fill),
				s.Align(s.Center), s.Justify(s.Center),
			).IgnoreInput(true).Children(func() {
				ui.Icon(func() *ui.SVG {
					if hovered.Get() {
						return lucide.Pencil()
					}
					return lucide.Check()
				}).Style(
					s.FontSize(func() float32 {
						if hovered.Get() {
							return 12
						}
						return 14
					}),
					s.TextColor(func() s.Color { return checkColor(value.Get(), tk) }),
				)
			})
		})
		ColorPopover(chip, value, picker)
	})

	title := l10n.Text("colorCustom")
	add := ui.ButtonBase().Key("add").Label(title).Style(
		s.Width(size), s.Height(size),
		s.Radius(radius),
		s.Align(s.Center), s.Justify(s.Center),
		s.NoShrink(true), s.Cursor(s.CursorPointer),
		s.TextColor(s.RGB(255, 255, 255)),
		s.Shadow(restRing),
		s.Hover(s.Shadow(restRing, hoverRing)),
		ui.GradientFill(hueTurnGradient),
	)
	overlay.Tooltip(add, title, overlay.TooltipProps{})
	add.Children(func() { ui.Icon(lucide.Plus()).Style(s.FontSize(12)) })
	ColorPopover(add, value, picker)
}

func checker(tk *theme.Tokens, size float32) {
	half := size / 2
	for _, at := range [][2]float32{{0, 0}, {half, half}} {
		ui.Box().Key(at).Style(
			s.Position(s.Absolute),
			s.Left(at[0]), s.Top(at[1]),
			s.Width(half), s.Height(half),
			s.Background(tk.FillSecondary),
		).IgnoreInput(true)
	}
}

func checkColor(bg s.Color, tk *theme.Tokens) s.Color {
	if bg.A == 0 {
		return tk.Text.Alpha(0.33)
	}
	l := (0.2126*float32(bg.R) + 0.7152*float32(bg.G) + 0.0722*float32(bg.B)) / 255
	if l > 0.6 {
		return s.RGB(0, 0, 0).Alpha(0.33)
	}
	return s.RGB(255, 255, 255).Alpha(0.33)
}
