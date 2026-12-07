package field

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type SelectOption struct {
	// Value is what choosing the option puts in the selection.
	Value string
	// Label is the option's text, in the popup and in the trigger once chosen.
	Label string
	// Icon shows before the label.
	Icon *ui.SVG
	// Disabled dims the option and keeps it from being chosen.
	Disabled bool
}

type SelectProps struct {
	// Options are the choices, in order.
	Options []SelectOption
	// Placeholder shows in the trigger while nothing is chosen.
	Placeholder string
	// Variant picks the trigger's surface, as Input's.
	Variant InputVariant
	// Size sets the trigger height (24, 32 or 40), padding and font size.
	Size theme.Size
	// Disabled keeps the select from opening.
	Disabled bool
}

var (
	optionTransition = &ui.Transition{
		Animation: ui.Animation{Duration: 150 * time.Millisecond, Ease: motion.EaseOut},
		Colors:    true,
	}
	arrowTransition = &ui.Transition{
		Animation: ui.Animation{Duration: 150 * time.Millisecond, Ease: motion.EaseOut},
		Pose:      true,
	}
)

// Select chooses one of p.Options into selected from a popup below its trigger. The arrows open
// it and move among the options, Enter or Space chooses one and Escape closes it. It returns the
// trigger.
func Select(selected *ui.Signal[string], p SelectProps) ui.Element {
	tk := theme.TokensOf()
	minHeight, fontSize, radius, padX, padY := float32(32), float32(14), tk.BorderRadius, float32(11), float32(4)
	switch p.Size {
	case theme.Small:
		minHeight, fontSize, radius, padX, padY = 24, 12, tk.BorderRadiusSM, 8, 0
	case theme.Large:
		minHeight, fontSize, radius, padX, padY = 40, 16, tk.BorderRadiusLG, 12, 6
	}

	sel := ui.SelectBase(selected)
	tr := sel.Trigger.Style(
		s.MinHeight(minHeight),
		s.Padding(padY, padX),
		s.Gap(8),
		s.Radius(radius),
		s.FontSize(fontSize),
		s.Align(s.Center),
		s.TextColor(tk.Text),
		s.Cursor(s.CursorPointer),
		s.Disabled(s.Cursor(s.CursorNotAllowed), s.TextColor(tk.TextDisabled)),
		ui.Animate(fieldTransition),
		fieldStyle(tk, p.Variant, false, sel.Open),
	).Unselectable()
	if p.Disabled {
		tr.Disabled(true)
	}

	findOption := func(val string) (SelectOption, bool) {
		for _, o := range p.Options {
			if o.Value == val {
				return o, true
			}
		}
		return SelectOption{}, false
	}

	tr.Children(func() {
		ui.Row().Style(s.Grow(1), s.MinWidth(0), s.Gap(8), s.Align(s.Center)).Children(func() {
			ui.DynamicOn(selected.Get, func(val string) {
				if cur, ok := findOption(val); ok {
					if cur.Icon != nil {
						ui.Icon(cur.Icon).Style(s.TextColor(tk.TextSecondary))
					}
					ui.Text(cur.Label).Style(s.SingleLine(true))
					return
				}
				ui.Text(p.Placeholder).Style(s.TextColor(tk.TextPlaceholder), s.SingleLine(true))
			})
		})
		ui.Icon(lucide.ChevronDown()).Style(
			s.FontSize(16),
			s.TextColor(tk.TextSecondary),
			s.NoShrink(true),
			s.Rotate(0),
			s.When(sel.Open, s.Rotate(180)),
			ui.Animate(arrowTransition),
		)
	})

	sel.Popup(func(panel ui.Element) {
		panel.Style(
			s.Padding(4),
			s.Radius(tk.BorderRadius),
			s.MaxHeight(256),
			s.Overflow(s.Scroll),
			s.Background(tk.BgElevated),
			tk.ElevationAttr(theme.BoxShadowSecondary),
			motion.Popup(),
		)
		for _, o := range p.Options {
			selectOption(tk, sel, selected, o)
		}
	})
	return tr
}

func selectOption(tk *theme.Tokens, sel *ui.SelectParts[string], selected *ui.Signal[string], o SelectOption) {
	item := sel.Item(o.Value).Key(o.Value).Label(o.Label).Style(
		s.Padding(6, 12),
		s.MinHeight(32),
		s.Gap(8),
		s.Align(s.Center),
		s.Radius(tk.BorderRadiusSM),
		s.AlignSelf(s.Stretch),
		s.FontSize(14),
		s.TextColor(tk.Text),
		s.Cursor(s.CursorPointer),
		s.Focused(s.Background(tk.FillTertiary)),
		s.Disabled(s.TextColor(tk.TextDisabled), s.Cursor(s.CursorNotAllowed), s.Background(s.Transparent)),
		ui.Animate(optionTransition),
	)
	if o.Disabled {
		item.Disabled(true)
	}
	item.Children(func() {
		if o.Icon != nil {
			ui.Icon(o.Icon).Style(s.FontSize(14), s.TextColor(tk.TextSecondary))
		}
		ui.Text(o.Label).Style(s.Grow(1), s.SingleLine(true))
		ui.Show(func() bool { return selected.Get() == o.Value }, func() {
			ui.Icon(lucide.Check()).Style(s.FontSize(14), s.TextColor(tk.Primary), s.Margin(0, 0, 0, 8))
		})
	})
}
