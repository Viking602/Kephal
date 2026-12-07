package action

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type ButtonVariant int

const (
	Default ButtonVariant = iota
	Primary
	Dashed
	Filled
	Text
	Link
)

type ButtonProps struct {
	// Variant picks the surface: Primary fills with the primary color, Default and Dashed sit on
	// the container with a border, Filled uses a neutral fill, Text and Link have no surface.
	Variant ButtonVariant
	// Size sets the height (24, 32 or 40), padding, font size and corner radius.
	Size theme.Size
}

type buttonMetrics struct {
	height, paddingX, fontSize float32
}

var buttonTransition = &ui.Transition{
	Animation: ui.Animation{
		Duration: 160 * time.Millisecond,
		Ease:     ui.CubicBezier(0.32, 0.72, 0, 1),
	},
	Colors: true,
}

func Button(label string, p ButtonProps) ui.Element {
	return StyleButton(ui.ButtonBase(), label, p)
}

// StyleButton gives b, a button of any kind, as a menu's trigger (ui.MenuBase), the look of Button
// with label.
func StyleButton(b ui.Element, label string, p ButtonProps) ui.Element {
	tk := theme.TokensOf()
	m, radius := buttonSize(tk, p.Size)
	padX := m.paddingX
	if p.Variant == Link {
		padX = 0
	}

	bgRest, borderRest, fgRest := buttonColors(tk, p.Variant, buttonRest)
	bgHover, borderHover, fgHover := buttonColors(tk, p.Variant, buttonHover)
	bgActive, borderActive, fgActive := buttonColors(tk, p.Variant, buttonActive)

	var borderStyleAttr s.Attr
	if p.Variant == Dashed {
		borderStyleAttr = s.BorderStyle(s.Dashed)
	}

	b.Style(
		s.Height(m.height),
		s.PaddingX(padX),
		s.Gap(6),
		s.Radius(radius),
		s.FontSize(m.fontSize),
		s.FontWeight(500),
		s.BorderWidth(1),
		borderStyleAttr,
		s.Background(bgRest),
		s.BorderColor(borderRest),
		s.TextColor(fgRest),
		s.Hover(s.Background(bgHover), s.BorderColor(borderHover), s.TextColor(fgHover)),
		s.Pressed(s.Background(bgActive), s.BorderColor(borderActive), s.TextColor(fgActive)),
		s.Disabled(s.Cursor(s.CursorNotAllowed)),
		s.Cursor(s.CursorPointer),
		ui.Animate(buttonTransition),
	)

	if label != "" {
		b.Children(func() { ui.Text(label).Style(s.SingleLine(true)) })
	}
	return b
}

func buttonSize(tk *theme.Tokens, sz theme.Size) (buttonMetrics, float32) {
	switch sz {
	case theme.Small:
		return buttonMetrics{24, 8, 12}, tk.BorderRadiusSM
	case theme.Large:
		return buttonMetrics{40, 16, 14}, tk.BorderRadius
	default:
		return buttonMetrics{32, 14, 13}, tk.BorderRadiusSM
	}
}

type buttonState int

const (
	buttonRest buttonState = iota
	buttonHover
	buttonActive
)

func buttonColors(tk *theme.Tokens, v ButtonVariant, st buttonState) (bg, border, fg s.Color) {
	pick := func(rest, hover, active s.Color) s.Color {
		switch st {
		case buttonActive:
			return active
		case buttonHover:
			return hover
		}
		return rest
	}
	switch v {
	case Primary:
		c := pick(tk.Primary, tk.PrimaryHover, tk.PrimaryActive)
		return c, c, tk.PrimaryForeground
	case Filled:
		return pick(tk.FillTertiary, tk.FillSecondary, tk.Fill), s.Transparent, tk.Text
	case Text:
		return pick(s.Transparent, tk.FillSecondary, tk.FillSecondary), s.Transparent, tk.Text
	case Link:
		return s.Transparent, s.Transparent, pick(tk.Primary, tk.PrimaryHover, tk.PrimaryHover)
	default:
		bg = pick(tk.BgContainer, layer(tk.BgContainer, tk.FillTertiary), layer(tk.BgContainer, tk.FillSecondary))
		border = tk.Border
		if st != buttonRest {
			border = theme.Mix(tk.Border, tk.Text, 0.08)
		}
		return bg, border, tk.Text
	}
}

func layer(base, top s.Color) s.Color {
	return base.Mix(s.RGB(top.R, top.G, top.B), float32(top.A)/255)
}
