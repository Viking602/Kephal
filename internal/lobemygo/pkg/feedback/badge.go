package feedback

import (
	"strconv"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type BadgeStatus int

const (
	BadgeDefault BadgeStatus = iota
	BadgeSuccess
	BadgeProcessing
	BadgeError
	BadgeWarning
)

type BadgeProps struct {
	// Count shows on the top right corner of the content; zero hides it unless ShowZero.
	Count int
	// OverflowCount caps the count shown, as "99+": 99 when zero.
	OverflowCount int
	// ShowZero shows a count of zero.
	ShowZero bool
	// Dot shows an 8 DIP dot instead of the count.
	Dot bool
	// Small makes the count 14 DIPs tall instead of 18.
	Small bool
	// Color fills the count or the dot: the error color when unset.
	Color s.Color
	// Status colors the status dot shown when the badge has no content; Processing pulses.
	Status BadgeStatus
	// Text shows beside the status dot.
	Text string
}

const badgePulse = 1200 * time.Millisecond

// Badge shows a count or a dot on the top right corner of what content builds, or, without
// content, a status dot beside p.Text.
func Badge(p BadgeProps, content func()) ui.Element {
	tk := theme.TokensOf()
	if content == nil {
		return badgeStatus(tk, p)
	}
	root := ui.Box().Style(s.AlignSelf(s.Start), s.NoShrink(true))
	root.Children(func() {
		content()
		maxCount := p.OverflowCount
		if maxCount <= 0 {
			maxCount = 99
		}
		if !p.Dot && p.Count == 0 && !p.ShowZero {
			return
		}
		bg := p.Color
		if !bg.IsSet() {
			bg = tk.Error
		}
		pill := ui.Row().Style(
			s.Position(s.Absolute),
			s.Top(0),
			s.Right(0),
			s.TranslatePercent(50, -50),
			s.Background(bg),
			s.Align(s.Center),
			s.Justify(s.Center),
		).IgnoreInput(true)
		if p.Dot {
			pill.Style(s.Width(8), s.Height(8), s.Radius(4))
			return
		}
		h := float32(18)
		if p.Small {
			h = 14
		}
		text := strconv.Itoa(p.Count)
		if p.Count > maxCount {
			text = strconv.Itoa(maxCount) + "+"
		}
		pill.Style(
			s.Height(h),
			s.MinWidth(h),
			s.PaddingX(5),
			s.Radius(h/2),
			s.Shadow(s.BoxShadow{Spread: 1.5, Color: tk.BgContainer}),
			s.TextColor(s.RGB(255, 255, 255)),
			s.FontSize(11),
			s.FontWeight(500),
			s.Font("monospace"),
			s.FontFeatures("tnum"),
		)
		pill.Children(func() {
			ui.Text(text).Style(s.SingleLine(true), s.LineHeight(1))
		})
	})
	return root
}

func badgeStatus(tk *theme.Tokens, p BadgeProps) ui.Element {
	color := p.Color
	if !color.IsSet() {
		switch p.Status {
		case BadgeSuccess:
			color = tk.Success
		case BadgeProcessing:
			color = tk.Info
		case BadgeError:
			color = tk.Error
		case BadgeWarning:
			color = tk.Warning
		default:
			color = tk.TextQuaternary
		}
	}
	root := ui.Row().Style(s.Gap(8), s.Align(s.Center), s.AlignSelf(s.Start))
	root.Children(func() {
		dot := ui.Box().Style(
			s.Width(6),
			s.Height(6),
			s.Radius(3),
			s.Background(color),
			s.NoShrink(true),
		)
		if p.Status == BadgeProcessing {
			pulse := ui.Loop(badgePulse, ui.EaseOut)
			dot.Children(func() {
				ui.Box().Style(
					s.Position(s.Absolute),
					s.Left(-1),
					s.Top(-1),
					s.Width(8),
					s.Height(8),
					s.Radius(4),
					s.BorderWidth(1),
					s.BorderColor(color),
					ui.LiveOpacity(func() float32 { return 1 - pulse.Get() }),
					ui.LivePose(func() s.Transform {
						return s.Transform{Scale: 1 + 1.4*pulse.Get()}
					}),
				).IgnoreInput(true)
			})
		}
		if p.Text != "" {
			ui.Text(p.Text).Style(s.TextColor(tk.Text))
		}
	})
	return root
}
