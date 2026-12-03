package ui

import (
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/motion"
)

// Keep MyGo in charge of the edit commands, selection, undo history and
// keyboard focus. Only replace the stock popover's panel and row styling.
func glassEditMenu(target ui.Element, p palette) ui.Element {
	return target.PopoverMenu(func(m *ui.Menu) { m.EditItems() }, glassContextMenuOptions(p))
}

func glassContextMenuOptions(p palette) ui.PopoverMenuOptions {
	return ui.PopoverMenuOptions{
		Panel: func(panel ui.Element) {
			panel.AttachedOrigin().Background(ui.Transparent)
			styleLiquidMenuPanelDir(panel, p, motion.Bottom, false)
		},
		Item: func(row ui.Element) {
			row.Height(30).Padding(0, 9).Gap(8).Radius(9).FontSize(13).
				Background(ui.Transparent).Border(1, ui.Transparent).TextColor(p.Text)
			if row.IsDisabled() {
				row.TextColor(p.TextMuted)
			} else if row.Highlighted() {
				bg, border := liquidMenuHighlightColors(p)
				row.Background(bg).BorderColor(border)
			}
		},
	}
}

func glassTextInput(c *ui.Context, p palette, value *string) ui.Element {
	return glassEditMenu(ui.TextInputBase(c, value), p)
}

func glassTextArea(c *ui.Context, p palette, value *string) ui.Element {
	return glassEditMenu(ui.TextAreaBase(c, value), p)
}

func glassFieldInput(c *ui.Context, p palette, value *string, props field.InputProps) ui.Element {
	return glassEditMenu(field.Input(c, value, props), p)
}

func glassFieldTextArea(c *ui.Context, p palette, value *string, props field.TextAreaProps) ui.Element {
	return glassEditMenu(field.TextArea(c, value, props), p)
}
