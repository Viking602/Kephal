package display

import (
	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type EmptyProps struct {
	// Icon shows above the title, 32 DIPs in the quaternary text color.
	Icon *ui.SVG
	// Title and Description say what is missing and what to do about it.
	Title, Description string
	// Action builds a button or link below the text.
	Action func()
	// Page lays it out for a whole page: the icon beside larger text, aligned to the start.
	Page bool
}

// Empty fills the place of content there is none of yet.
func Empty(p EmptyProps) ui.Element {
	tk := theme.TokensOf()
	if p.Page {
		root := ui.Row().Style(s.Padding(8), s.Gap(20), s.Align(s.Start), s.Width(s.Fill))
		root.Children(func() {
			if p.Icon != nil {
				ui.Icon(p.Icon).Style(s.FontSize(36), s.TextColor(tk.TextQuaternary), s.NoShrink(true))
			}
			ui.Column().Style(s.Grow(1), s.MinWidth(0)).Children(func() {
				if p.Title != "" {
					ui.Text(p.Title).Style(s.FontSize(18), s.FontWeight(600), s.TextColor(tk.Text), s.Margin(0, 0, 4, 0))
				}
				if p.Description != "" {
					ui.Text(p.Description).Style(s.FontSize(13), s.TextColor(tk.TextTertiary), s.MaxWidth(13*0.55*52))
				}
				if p.Action != nil {
					ui.Row().Style(s.Gap(8), s.Margin(14, 0, 0, 0)).Children(p.Action)
				}
			})
		})
		return root
	}
	root := ui.Column().Style(s.Gap(4), s.Padding(16, 8), s.Align(s.Center), s.Width(s.Fill))
	root.Children(func() {
		if p.Icon != nil {
			ui.Icon(p.Icon).Style(s.FontSize(32), s.TextColor(tk.TextQuaternary))
		}
		if p.Title != "" {
			ui.Text(p.Title).Style(s.FontWeight(500), s.TextColor(tk.Text), s.TextAlign(s.Center), s.Margin(8, 0, 0, 0))
		}
		if p.Description != "" {
			ui.Text(p.Description).Style(s.FontSize(13), s.TextColor(tk.TextTertiary), s.TextAlign(s.Center), s.MaxWidth(13*0.55*34))
		}
		if p.Action != nil {
			ui.Row().Style(s.Margin(8, 0, 0, 0)).Children(p.Action)
		}
	})
	return root
}
