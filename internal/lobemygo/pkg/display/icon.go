package display

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type IconSize int

const (
	IconInherit IconSize = iota
	IconSmall
	IconMiddle
	IconLarge
)

type IconProps struct {
	// Size picks 14, 20 or 24 DIPs; IconInherit follows the font size around the icon.
	Size IconSize
	// Spin turns the icon once a second, as a loading indicator.
	Spin bool
}

func iconPixels(s IconSize) float32 {
	switch s {
	case IconSmall:
		return 14
	case IconMiddle:
		return 20
	case IconLarge:
		return 24
	}
	return 0
}

func Icon(svg *ui.SVG, p IconProps) ui.Element {
	icon := ui.Icon(svg)
	if px := iconPixels(p.Size); px > 0 {
		icon.Style(s.FontSize(px))
	}
	if p.Spin {
		loop := ui.Loop(time.Second, ui.Linear)
		icon.Style(ui.LivePose(func() s.Transform { return s.Transform{Rotate: loop.Get() * 360} }))
	}
	return icon
}
