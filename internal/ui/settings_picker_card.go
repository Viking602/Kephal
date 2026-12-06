package ui

import (
	"github.com/egoist/mygo/ui"
)

// settingsPickerCard is one option of a settings option-card grid (terminal
// host, sandbox backend): icon, name, status badge, description and a mono
// meta line (path / version / reason).
type settingsPickerCard struct {
	Key, Name, Desc, Meta string
	Icon                  *ui.SVG
	Badge                 string
	BadgeCol, BadgeBg     ui.Color
	Selected, Dimmed      bool
}

// settingsPickerCardGrid lays out n fixed-height cards in two columns (one when
// narrow), padding the last row with invisible fillers so cards keep one width.
func settingsPickerCardGrid(c *ui.Context, n int, narrow bool, cardH float32, card func(i int)) {
	cols := 2
	if narrow {
		cols = 1
	}
	for i := 0; i < n; i += cols {
		end := min(i+cols, n)
		ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
			for j := i; j < end; j++ {
				card(j)
			}
			for k := end - i; k < cols; k++ {
				ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(cardH).Padding(11, 13).Border(1.5, ui.Transparent)
			}
		})
	}
}

// settingsPickerOptionCard renders one glass option card. Selection, hover and
// badge colours glide over tr (the shared 200 ms uiMotionTransition). Dimmed
// cards are disabled; onClick runs only for enabled cards.
func settingsPickerOptionCard(c *ui.Context, p palette, o settingsPickerCard, cardH float32, tr ui.ElementTransition, onClick func()) {
	card := ui.ButtonBase(c.Key(o.Key)).Label(o.Name).
		Grow(1).Basis(0).MinWidth(0).Height(cardH).Clip().
		Padding(11, 13).Gap(5).Radius(radiusCard).
		Column().AlignItems(ui.Start).Justify(ui.Start).
		Disabled(o.Dimmed).Transition(tr)
	if o.Dimmed {
		card.Cursor(ui.CursorNotAllowed).Opacity(0.56)
	} else {
		card.Cursor(ui.CursorPointer)
	}
	switch {
	case o.Selected:
		card.Background(settingsGlassActivePillBg(p)).Border(1.5, p.Accent)
	case !o.Dimmed && card.Hovered():
		card.Background(settingsGlassHoverBg(p)).Border(1.5, p.BorderStrong)
	default:
		card.Background(settingsGlassTint(p, 0.34, 0.28)).Border(1.5, p.BorderSubtle)
	}
	titleCol, descCol, icCol := p.Text, p.TextMuted, p.IconMuted
	if o.Dimmed {
		titleCol, descCol, icCol = p.TextMuted, p.TextSubtle, p.TextSubtle
	}
	if o.Selected {
		icCol = p.Accent
	}
	card.Children(func() {
		ui.Row(c).FillWidth().Height(20).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
			if o.Icon != nil {
				ui.Icon(c, o.Icon).FontSize(14).TextColor(icCol).Shrink(0)
			}
			ui.Text(c, o.Name).FontSize(13).FontWeight(620).TextColor(titleCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			if o.Badge != "" {
				ui.Box(c.Key(o.Key+"-badge")).Height(19).Padding(0, 7).Radius(999).Center().Shrink(0).
					Background(o.BadgeBg).Border(1, o.BadgeCol.Alpha(0.28)).Transition(tr).Children(func() {
					ui.Text(c, o.Badge).FontSize(10).FontWeight(580).TextColor(o.BadgeCol).SingleLine()
				})
			}
		})
		if o.Desc != "" {
			ui.Text(c, o.Desc).FontSize(11.5).LineHeight(1.38).TextColor(descCol).Grow(1).MinHeight(0)
		}
		if o.Meta != "" {
			ui.Text(c, o.Meta).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").FillWidth().Shrink(0)
		}
	}).OnClick(func() {
		if !o.Dimmed && onClick != nil {
			onClick()
		}
	})
}
