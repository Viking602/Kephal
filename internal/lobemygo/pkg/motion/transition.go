package motion

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

type Side int

const (
	Bottom Side = iota
	Top
	Left
	Right
)

func sideOffsetAttr(side Side, y float32) s.Attr {
	switch side {
	case Top:
		return s.Y(-y)
	case Right:
		return s.X(y)
	case Left:
		return s.X(-y)
	default:
		return s.Y(y)
	}
}

func Popup() s.Attr {
	return PopupToward(Bottom)
}

func PopupToward(side Side) s.Attr {
	off := sideOffsetAttr(side, -6)
	return s.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 150 * time.Millisecond, Ease: EaseOut},
			ExitDuration: 75 * time.Millisecond,
			ExitEase:     CSSEaseIn,
			Flip:         true,
		}),
		s.Enter(s.Opacity(0), s.Scale(0.96), off),
		s.Exit(s.Opacity(0), s.Scale(0.96), off),
	)
}

func Tooltip() s.Attr {
	return TooltipToward(Bottom)
}

func TooltipToward(side Side) s.Attr {
	off := sideOffsetAttr(side, -3)
	return s.Of(
		ui.Animate(&ui.Transition{
			Animation:    Bouncy(280 * time.Millisecond),
			ExitDuration: 100 * time.Millisecond,
			ExitEase:     ExitEase,
			Flip:         true,
		}),
		s.Enter(s.Opacity(0), s.Scale(0.97), off),
		s.Exit(s.Opacity(0), s.Scale(0.97), off),
	)
}

func Modal() s.Attr {
	return s.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 220 * time.Millisecond, Ease: SoftEase},
			ExitDuration: 120 * time.Millisecond,
			ExitEase:     ExitEase,
		}),
		s.Enter(s.Opacity(0), s.Scale(0.97)),
		s.Exit(s.Opacity(0), s.Scale(0.98)),
	)
}

func Backdrop() s.Attr {
	return s.Of(
		ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 180 * time.Millisecond, Ease: SoftEase},
		}),
		s.Enter(s.Opacity(0)),
		s.Exit(s.Opacity(0)),
	)
}

func Drawer(from Side) s.Attr {
	var pos s.Attr
	switch from {
	case Right:
		pos = s.TranslatePercent(100, 0)
	case Left:
		pos = s.TranslatePercent(-100, 0)
	case Top:
		pos = s.TranslatePercent(0, -100)
	default:
		pos = s.TranslatePercent(0, 100)
	}
	return s.Of(
		ui.Animate(&ui.Transition{
			Animation:    ui.Animation{Duration: 300 * time.Millisecond, Ease: SoftEase},
			ExitDuration: 220 * time.Millisecond,
			ExitEase:     ExitEase,
		}),
		s.Enter(pos),
		s.Exit(pos),
	)
}

func Toast(from Side) s.Attr {
	offset := float32(150)
	if from == Top {
		offset = -150
	}
	return s.Of(
		ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 400 * time.Millisecond, Ease: ToastEase},
		}),
		s.Enter(s.Opacity(0), s.TranslatePercent(0, offset)),
		s.Exit(s.Opacity(0), s.TranslatePercent(0, offset)),
	)
}

func Collapse() s.Attr {
	return s.Of(
		ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 200 * time.Millisecond, Ease: EaseOut},
		}),
		s.Enter(s.Opacity(0), s.Collapse(true), s.Y(6)),
		s.Exit(s.Opacity(0), s.Collapse(true), s.Y(-6)),
	)
}
