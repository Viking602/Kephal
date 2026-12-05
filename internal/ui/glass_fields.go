package ui

import (
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"
)

func styleGlassField(box ui.Element, p palette, invalid bool) ui.Element {
	focused := !box.IsDisabled() && box.FocusWithin()
	hovered := !box.IsDisabled() && box.Hovered()
	border := settingsGlassCardBorder(p)
	switch {
	case invalid:
		border = p.Danger.Alpha(0.8)
	case focused:
		border = p.Accent.Alpha(0.75)
	case hovered:
		border = p.BorderStrong
	}
	box.Radius(radiusControl).Background(settingsGlassControlBg(p, hovered || focused)).
		Border(1, border).Transition(p.Transition)
	if focused {
		box.Shadow(0, 0, 0, 2, border.Alpha(0.15))
	}
	return box
}

func (s *desktop) glassSearchInput(c *ui.Context, p palette, key string, value *string, placeholder string, height float32) ui.Element {
	box := ui.Row(c.Key(key+"-box")).FillWidth().MinWidth(0).Height(height).Padding(0, 9, 0, 10).
		Gap(7).AlignItems(ui.Center)
	styleGlassField(box, p, false)
	var input ui.Element
	box.Children(func() {
		ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
		input = glassTextInput(c.Key(key), p, value).Label(placeholder).Placeholder(placeholder).
			PlaceholderColor(p.TextSubtle).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
		if *value != "" {
			clear := ui.ButtonBase(c.Key(key+"-clr")).Label(s.tr("Clear search")).Size(18, 18).
				Radius(radiusPill).Center().Shrink(0).Cursor(ui.CursorPointer)
			if clear.Hovered() {
				clear.Background(settingsGlassHoverBg(p))
			}
			clear.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.IconMuted)
			}).OnClick(func() {
				*value = ""
				input.Focus()
			})
		}
	})
	return input
}

func glassFieldInput(c *ui.Context, p palette, value *string, props field.InputProps) ui.Element {
	return glassInputWithAccessory(c, p, value, props, nil)
}

func glassInputWithAccessory(c *ui.Context, p palette, value *string, props field.InputProps, accessory func(ui.Element)) ui.Element {
	height, fontSize, pad := float32(32), float32(13), float32(10)
	switch props.Size {
	case ltheme.Small:
		height, fontSize, pad = 28, 12, 9
	case ltheme.Large:
		height, fontSize, pad = 40, 15, 12
	}
	box := ui.Row(c).MinHeight(height).MinWidth(0).Padding(0, pad).Gap(7).
		AlignItems(ui.Center).Cursor(ui.CursorText)
	if props.Variant != field.InputBorderless {
		styleGlassField(box, p, props.Invalid)
	}
	var input ui.Element
	box.Children(func() {
		if props.Prefix != nil {
			ui.Icon(c, props.Prefix).FontSize(fontSize + 1).TextColor(p.IconMuted).Shrink(0)
		}
		input = glassTextInput(c, p, value).Grow(1).MinWidth(0).FontSize(fontSize).TextColor(p.Text).
			Placeholder(props.Placeholder).PlaceholderColor(p.TextSubtle).Invalid(props.Invalid).FocusRing(false)
		if props.Suffix != nil {
			ui.Icon(c, props.Suffix).FontSize(fontSize + 1).TextColor(p.IconMuted).Shrink(0)
		}
		if accessory != nil {
			accessory(input)
		}
	})
	return input
}

func (s *desktop) glassPasswordField(c *ui.Context, p palette, key string, value *string, props field.InputProps) ui.Element {
	return glassInputWithAccessory(c.Key(key), p, value, props, func(input ui.Element) {
		visible := ui.Local(input, "password-visible", func() bool { return false })
		label := s.trPair("Hide password", "隐藏密码")
		if !*visible {
			input.Password()
			label = s.trPair("Show password", "显示密码")
		}
		button := ui.ButtonBase(c.Key(key+"-visibility")).Label(label).Size(20, 20).Radius(radiusBadge).
			Center().Shrink(0).Cursor(ui.CursorPointer)
		styleGlassOptionRow(button, p, *visible, button.Hovered())
		button.Children(func() {
			ui.Icon(c, kubai.Eye()).FontSize(13).TextColor(p.IconMuted)
		}).OnClick(func() { *visible = !*visible })
	})
}

func glassFieldTextArea(c *ui.Context, p palette, value *string, props field.TextAreaProps) ui.Element {
	minRows, maxRows := props.MinRows, props.MaxRows
	if minRows <= 0 {
		minRows = 2
	}
	if maxRows <= 0 {
		maxRows = 8
	}
	box := ui.Column(c).MinWidth(0).Padding(8, 10).Cursor(ui.CursorText)
	if props.Variant != field.InputBorderless {
		styleGlassField(box, p, props.Invalid)
	}
	var area ui.Element
	box.Children(func() {
		area = glassTextArea(c, p, value).Lines(minRows, maxRows).FontSize(13).TextColor(p.Text).
			Placeholder(props.Placeholder).PlaceholderColor(p.TextSubtle).Invalid(props.Invalid).FocusRing(false)
	})
	return area
}

func glassSelectField(c *ui.Context, p palette, value *string, label string, options []field.SelectOption) ui.Element {
	selectParts := ui.SelectBase(c, value)
	trigger := selectParts.Trigger.Label(label).MinHeight(32).Padding(0, 10).Gap(7).
		AlignItems(ui.Center).Cursor(ui.CursorPointer).Unselectable()
	styleGlassField(trigger, p, false)
	trigger.Children(func() {
		selectedLabel, color := label, p.TextSubtle
		for _, option := range options {
			if option.Value == *value {
				selectedLabel, color = option.Label, p.Text
				if option.Icon != nil {
					ui.Icon(c, option.Icon).FontSize(13).TextColor(p.IconMuted).Shrink(0)
				}
				break
			}
		}
		ui.Text(c, selectedLabel).Grow(1).MinWidth(0).FontSize(13).TextColor(color).SingleLine().Ellipsis("…")
		ui.Icon(c, kubai.ChevronDown()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
	})
	selectParts.Popup(func(panel ui.Element) {
		panel.Margin(4, 0, 0, 0).MaxHeight(256).AttachedOrigin()
		styleLiquidMenuPanel(panel, p, false)
		panel.MinWidth(max(188, trigger.Bounds().W))
		panel.Children(func() {
			for _, option := range options {
				c.Key(option.Value)
				row := selectParts.Item(option.Value).Label(option.Label).Disabled(option.Disabled).
					MinHeight(30).Padding(0, 9).Gap(8).Radius(radiusMenuRow).AlignItems(ui.Center)
				active := option.Value == *value
				styleGlassOptionRow(row, p, active, row.Highlighted())
				row.Children(func() {
					if option.Icon != nil {
						ui.Icon(c, option.Icon).FontSize(13).TextColor(p.IconMuted).Shrink(0)
					}
					ui.Text(c, option.Label).Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).SingleLine().Ellipsis("…")
					if active {
						ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
					}
				})
			}
		})
	})
	return trigger
}
