package action

import (
	"math"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type ActionIconVariant int

const (
	ActionIconBorderless ActionIconVariant = iota
	ActionIconFilled
	ActionIconOutlined
)

type ActionIconProps struct {
	// Variant picks the surface: Borderless shows a fill only on hover, Filled keeps a neutral
	// fill, Outlined sits on the container with a border.
	Variant ActionIconVariant
	// Size sets the box (24, 36 or 44), corner radius and glyph size (14, 20 or 24).
	Size theme.Size
	// GlyphSize sets the glyph in DIPs, as Lobe UI's numeric size: the box is 1.8 times it, rounded
	// by a sixth of the box, unless BlockSize sets the box.
	GlyphSize float32
	// BlockSize sets the box in DIPs, rounded by 6, as Lobe UI's size object.
	BlockSize float32
	// Active keeps the hover fill, for a toggled or open state.
	Active bool
	// Danger colors the glyph with the error color.
	Danger bool
	// Title names the button for assistive technology and shows as its tooltip.
	Title string
}

func ActionIcon(svg *ui.SVG, p ActionIconProps) ui.Element {
	return StyleActionIcon(ui.ButtonBase(), svg, p)
}

// StyleActionIcon gives b, a button of any kind, as a menu's trigger (ui.MenuBase), the look of
// ActionIcon with svg.
func StyleActionIcon(b ui.Element, svg *ui.SVG, p ActionIconProps) ui.Element {
	tk := theme.TokensOf()
	attr, glyph := actionIconStyle(tk, p)
	b.Style(attr)
	if p.Title != "" {
		b.Label(p.Title)
		overlay.Tooltip(b, p.Title, overlay.TooltipProps{})
	}
	b.Children(func() {
		ui.Icon(svg).Style(s.FontSize(glyph))
	})
	return b
}

func actionIconStyle(tk *theme.Tokens, p ActionIconProps) (s.Attr, float32) {
	box, radius, glyph := actionIconSize(p.Size)
	if p.GlyphSize > 0 {
		glyph = p.GlyphSize
		box = p.GlyphSize * 1.8
		radius = float32(math.Floor(float64(box / 6)))
	}
	if p.BlockSize > 0 {
		box, radius = p.BlockSize, 6
	}

	surface := actionIconSurface(p.Variant)
	bgRest, borderRest, _ := buttonColors(tk, surface, buttonRest)
	bgHover, borderHover, _ := buttonColors(tk, surface, buttonHover)
	bgActive, borderActive, _ := buttonColors(tk, surface, buttonActive)
	if p.Active {
		bgRest = actionIconActiveFill(tk, p.Variant, buttonRest)
		bgHover = actionIconActiveFill(tk, p.Variant, buttonHover)
		bgActive = actionIconActiveFill(tk, p.Variant, buttonActive)
	}

	fgRest := actionIconGlyphColor(tk, p.Danger, buttonRest)
	fgHover := actionIconGlyphColor(tk, p.Danger, buttonHover)
	fgActive := actionIconGlyphColor(tk, p.Danger, buttonActive)

	return s.Of(
		s.Width(box),
		s.Height(box),
		s.Radius(radius),
		s.BorderWidth(1),
		s.Background(bgRest),
		s.BorderColor(borderRest),
		s.TextColor(fgRest),
		s.Hover(s.Background(bgHover), s.BorderColor(borderHover), s.TextColor(fgHover)),
		s.Pressed(s.Background(bgActive), s.BorderColor(borderActive), s.TextColor(fgActive)),
		s.Disabled(s.Cursor(s.CursorNotAllowed)),
		s.Cursor(s.CursorPointer),
		ui.Animate(buttonTransition),
	), glyph
}

func actionIconActiveAttr(tk *theme.Tokens, v ActionIconVariant) s.Attr {
	return s.Of(
		s.Background(actionIconActiveFill(tk, v, buttonRest)),
		s.Hover(s.Background(actionIconActiveFill(tk, v, buttonHover))),
		s.Pressed(s.Background(actionIconActiveFill(tk, v, buttonActive))),
	)
}

func actionIconSize(sz theme.Size) (box, radius, glyph float32) {
	switch sz {
	case theme.Small:
		return 24, 4, 14
	case theme.Large:
		return 44, 8, 24
	}
	return 36, 6, 20
}

func actionIconSurface(v ActionIconVariant) ButtonVariant {
	switch v {
	case ActionIconFilled:
		return Filled
	case ActionIconOutlined:
		return Default
	}
	return Text
}

func actionIconActiveFill(tk *theme.Tokens, v ActionIconVariant, st buttonState) s.Color {
	switch {
	case v == ActionIconFilled && st == buttonActive:
		return tk.Fill
	case v == ActionIconOutlined && st != buttonRest:
		return tk.Fill
	}
	return tk.FillSecondary
}

func actionIconGlyphColor(tk *theme.Tokens, danger bool, st buttonState) s.Color {
	if danger {
		switch st {
		case buttonActive:
			return tk.ErrorActive
		case buttonHover:
			return tk.Error
		}
		return tk.Error.Alpha(0.66)
	}
	switch st {
	case buttonActive:
		return tk.Text
	case buttonHover:
		return tk.TextSecondary
	}
	return tk.TextTertiary
}
