package feedback

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/internal/l10n"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type ModalProps struct {
	// Title shows in the header; without one, the content starts at the top.
	Title string
	// Width is the panel's width, 520 DIPs when zero, and at most the window's less 32.
	Width float32
	// OkText labels the primary button, "OK" when empty.
	OkText string
	// CancelText labels the other button, "Cancel" when empty.
	CancelText string
	// OnOk runs when the OK button is clicked, leaving open to the caller so it can close once
	// the action succeeds; when nil, clicking OK closes open.
	OnOk func()
	// NoFooter hides both buttons.
	NoFooter bool
}

var dialogCloseTransition = &ui.Transition{
	Animation: ui.Animation{Duration: 160 * time.Millisecond, Ease: motion.SoftEase},
	Colors:    true,
}

// Modal shows content in a dialog over the window while open is true. Cancel, the close button,
// Escape and a click on the backdrop close it.
func Modal(open *ui.Signal[bool], p ModalProps, content func()) {
	tk := theme.TokensOf()
	ui.DialogBase(open, func(backdrop, panel ui.Element) {
		backdrop.Style(
			s.Padding(32, 16),
			s.Background(tk.BgContainer.Alpha(0.6)),
			motion.Backdrop(),
		)
		width := p.Width
		if width == 0 {
			width = 520
		}
		panel.Style(
			s.Width(width),
			s.MaxWidth(s.Percent(100)),
			s.MaxHeight(s.Percent(100)),
			s.Radius(12),
			s.Overflow(s.Clip),
			s.Background(tk.BgElevated),
			s.TextColor(tk.Text),
			s.FontSize(tk.FontSize),
			tk.ElevationAttr(theme.BoxShadow),
			motion.Modal(),
		)
		if p.Title != "" {
			ui.Row().Style(s.MinHeight(48), s.Padding(8, 56, 8, 16), s.Align(s.Center)).Children(func() {
				ui.Text(p.Title).Style(s.FontSize(14), s.FontWeight(600))
			})
		}
		ui.ScrollView().Style(s.Shrink(1)).Children(func() {
			pad := s.Padding(0, 16, 16, 16)
			if p.Title == "" {
				pad = s.Padding(16)
			}
			ui.Column().Style(pad).Children(content)
		})
		if !p.NoFooter {
			ui.Row().Style(s.Gap(8), s.Padding(12, 16), s.Justify(s.End)).Children(func() {
				action.Button(textOr(p.CancelText, l10n.Text("cancel")), action.ButtonProps{}).OnClick(func() {
					open.Set(false)
				})
				action.Button(textOr(p.OkText, l10n.Text("ok")), action.ButtonProps{Variant: action.Primary}).OnClick(func() {
					if p.OnOk != nil {
						p.OnOk()
					} else {
						open.Set(false)
					}
				})
			})
		}
		dialogClose(tk, 18).Style(
			s.Position(s.Absolute),
			s.Top(8),
			s.Right(12),
			s.Radius(12),
		).OnClick(func() {
			open.Set(false)
		})
	})
}

func dialogClose(tk *theme.Tokens, glyph float32) ui.Element {
	b := ui.ButtonBase().Label(l10n.Text("close")).Style(
		s.Width(32),
		s.Height(32),
		s.Radius(8),
		s.Cursor(s.CursorPointer),
		s.TextColor(tk.TextTertiary),
		s.Hover(s.Background(tk.FillSecondary), s.TextColor(tk.Text)),
		ui.Animate(dialogCloseTransition),
	)
	b.Children(func() { ui.Icon(lucide.X()).Style(s.FontSize(glyph)) })
	return b
}

func textOr(v, fallback string) string {
	if v == "" {
		return fallback
	}
	return v
}
