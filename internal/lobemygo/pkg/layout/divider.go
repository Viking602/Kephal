package layout

import (
	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type DividerProps struct {
	// Vertical draws a line one font size tall between inline items, in place of a line across
	// its column.
	Vertical bool
	// Dashed draws the line in dashes.
	Dashed bool
	// Label shows in the middle of a horizontal line.
	Label string
}

// Divider draws a thin line between content: across its column, or upright between the items of a
// row with Vertical.
func Divider(p DividerProps) ui.Element {
	tk := theme.TokensOf()
	if p.Vertical {
		return line(tk, p.Dashed).Style(s.Width(1), s.Height(tk.FontSize), s.AlignSelf(s.Center))
	}
	if p.Label == "" {
		return line(tk, p.Dashed).Style(s.Height(1), s.AlignSelf(s.Stretch))
	}
	row := ui.Row().Style(s.Gap(12), s.AlignSelf(s.Stretch), s.Align(s.Center))
	row.Children(func() {
		line(tk, p.Dashed).Style(s.Height(1), s.Grow(1))
		ui.Text(p.Label).Style(s.FontSize(12), s.TextColor(tk.TextDescription), s.SingleLine(true))
		line(tk, p.Dashed).Style(s.Height(1), s.Grow(1))
	})
	return row
}

func line(tk *theme.Tokens, dashed bool) ui.Element {
	color := tk.BorderSecondary
	if !dashed {
		return ui.Box().Style(s.NoShrink(true), s.Background(color))
	}
	return ui.Box().Style(s.NoShrink(true)).Draw(func(p *ui.Painter, r ui.Rect) {
		const dash, gap = 4, 4
		if r.W >= r.H {
			for x := r.X; x < r.X+r.W; x += dash + gap {
				p.Line(x, r.Y+r.H/2, min(x+dash, r.X+r.W), r.Y+r.H/2, r.H, color)
			}
			return
		}
		for y := r.Y; y < r.Y+r.H; y += dash + gap {
			p.Line(r.X+r.W/2, y, r.X+r.W/2, min(y+dash, r.Y+r.H), r.W, color)
		}
	})
}
