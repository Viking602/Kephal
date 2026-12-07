package ui

import (
	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
)

// styleGlassMenu styles a MyGo 1.0 popover context menu with Kephal's Liquid Glass
// panel look while letting MyGo remain in charge of edit commands, selection, undo
// history, and keyboard focus.
func styleGlassMenu(m *ui.Menu, p palette) {
	if m == nil {
		return
	}
	m.Style(
		s.Padding(liquidMenuPadding),
		s.Radius(radiusShell),
		s.BorderWidth(shellBorderInset),
		s.BorderColor(liquidGlassBorder(p)),
		s.Shadow(s.BoxShadow{Y: 16, Blur: 40, Color: liquidGlassShadow(p)}),
		// MyGo pads each menu item by 4 DIPs above and below the label.
		s.FontSize(13),
		s.FixedLineHeight(22),
		s.TextColor(p.Text),
		panelCornerOpenTransition(motion.Bottom, p.ReduceMotion, p.InstantTransition),
	)
}

// glassEditMenu attaches a styled Liquid Glass edit context menu to target.
func glassEditMenu(target ui.Element, pal func() palette) ui.Element {
	return target.PopoverMenu(func(m *ui.Menu) {
		if pal != nil {
			styleGlassMenu(m, ui.Untrack(pal))
		}
		m.EditItems()
	})
}

func glassTextInput(pal func() palette, value *ui.Signal[string]) *ui.TextInputElement {
	el := ui.TextInputBase(value)
	glassEditMenu(el.Element, pal)
	return el
}

func glassTextArea(pal func() palette, value *ui.Signal[string]) *ui.TextAreaElement {
	el := ui.TextAreaBase(value)
	glassEditMenu(el.Element, pal)
	return el
}
