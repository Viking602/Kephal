package ui

import (
	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/ui/kubai"
)

func glassFieldStyle(pal func() palette, invalid func() bool) s.Attr {
	return s.Dynamic(func() s.Attr {
		p := pal()
		inv := invalid != nil && invalid()
		restBorder := settingsGlassCardBorder(p)
		hoverBorder := p.BorderStrong
		focusBorder := p.Accent.Alpha(0.75)
		if inv {
			restBorder = p.Danger.Alpha(0.8)
			hoverBorder = restBorder
			focusBorder = restBorder
		}
		restBg := settingsGlassControlBg(p, false)
		activeBg := settingsGlassControlBg(p, true)
		return s.Of(
			s.Radius(radiusControl),
			s.Background(restBg),
			s.BorderWidth(1),
			s.BorderColor(restBorder),
			p.TransitionAttr,
			s.Hover(s.Background(activeBg), s.BorderColor(hoverBorder)),
			s.FocusWithin(
				s.Background(activeBg),
				s.BorderColor(focusBorder),
				s.Shadow(s.BoxShadow{Spread: 2, Color: focusBorder.Alpha(0.15)}),
			),
			s.Disabled(s.Background(restBg), s.BorderColor(restBorder)),
		)
	})
}

func styleGlassField(box ui.Element, pal func() palette, invalid func() bool) ui.Element {
	return box.Style(glassFieldStyle(pal, invalid))
}

func (d *desktop) glassSearchInput(key string, value *ui.Signal[string], placeholder func() string, height float32) *ui.TextInputElement {
	box := ui.Row().Key(key+"-box").Style(
		s.Width(s.Fill), s.MinWidth(0), s.Height(height),
		s.Padding(0, 9, 0, 10), s.Gap(7), s.Align(s.Center),
		glassFieldStyle(d.pal, nil),
	)
	var input *ui.TextInputElement
	box.Children(func() {
		ui.Icon(kubai.Search()).Style(
			s.FontSize(13),
			s.TextColor(func() s.Color { return d.pal().IconMuted }),
			s.NoShrink(true),
		)
		input = glassTextInput(d.pal, value)
		input.Placeholder(placeholder).FocusRing(false).Key(key).Label(placeholder).Style(
			s.PlaceholderColor(func() s.Color { return d.pal().TextSubtle }),
			s.Grow(1), s.MinWidth(0), s.FontSize(12.5),
			s.TextColor(func() s.Color { return d.pal().Text }),
		)
		ui.Show(func() bool { return value.Get() != "" }, func() {
			ui.ButtonBase().Key(key+"-clr").Label(d.trSig("Clear search")).Style(
				s.Width(18), s.Height(18), s.Radius(radiusPill),
				s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true), s.Cursor(s.CursorPointer),
				s.Dynamic(func() s.Attr {
					return s.Hover(s.Background(settingsGlassHoverBg(d.pal())))
				}),
			).OnClick(func() {
				value.Set("")
				input.Focus()
			}).Children(func() {
				ui.Icon(kubai.X()).Style(
					s.FontSize(11),
					s.TextColor(func() s.Color { return d.pal().IconMuted }),
				)
			})
		})
	})
	return input
}

func glassFieldInput(pal func() palette, value *ui.Signal[string], props field.InputProps) *ui.TextInputElement {
	return glassInputWithAccessory(pal, value, props, nil)
}

func glassInputWithAccessory(pal func() palette, value *ui.Signal[string], props field.InputProps, accessory func(*ui.TextInputElement)) *ui.TextInputElement {
	height, fontSize, pad := float32(32), float32(13), float32(10)
	switch props.Size {
	case ltheme.Small:
		height, fontSize, pad = 28, 12, 9
	case ltheme.Large:
		height, fontSize, pad = 40, 15, 12
	}
	box := ui.Row().Style(
		s.MinHeight(height), s.MinWidth(0), s.Padding(0, pad), s.Gap(7),
		s.Align(s.Center), s.Cursor(s.CursorText),
	)
	if props.Variant != field.InputBorderless {
		inv := props.Invalid
		styleGlassField(box, pal, func() bool { return inv })
	}
	var input *ui.TextInputElement
	box.Children(func() {
		if props.Prefix != nil {
			ui.Icon(props.Prefix).Style(
				s.FontSize(fontSize+1),
				s.TextColor(func() s.Color { return pal().IconMuted }),
				s.NoShrink(true),
			)
		}
		input = glassTextInput(pal, value)
		input.Placeholder(props.Placeholder).Invalid(props.Invalid).FocusRing(false).Style(
			s.Grow(1), s.MinWidth(0), s.FontSize(fontSize),
			s.TextColor(func() s.Color { return pal().Text }),
			s.PlaceholderColor(func() s.Color { return pal().TextSubtle }),
		)
		if props.Suffix != nil {
			ui.Icon(props.Suffix).Style(
				s.FontSize(fontSize+1),
				s.TextColor(func() s.Color { return pal().IconMuted }),
				s.NoShrink(true),
			)
		}
		if accessory != nil {
			accessory(input)
		}
	})
	return input
}

func (d *desktop) glassPasswordField(key string, value *ui.Signal[string], props field.InputProps) *ui.TextInputElement {
	return glassInputWithAccessory(d.pal, value, props, func(input *ui.TextInputElement) {
		visible := ui.NewSignal(false)
		input.Password(func() bool { return !visible.Get() }).Key(key)
		label := func() string {
			_ = d.rxInit().language.Get()
			if visible.Get() {
				return d.trPair("Hide password", "隐藏密码")
			}
			return d.trPair("Show password", "显示密码")
		}
		button := ui.ButtonBase().Key(key+"-visibility").Label(label).Style(
			s.Width(20), s.Height(20), s.Radius(radiusBadge),
			s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true), s.Cursor(s.CursorPointer),
			glassOptionRowStyle(d.pal, visible.Get),
		)
		button.OnClick(func() { visible.Set(!visible.Peek()) }).Children(func() {
			ui.Icon(kubai.Eye()).Style(
				s.FontSize(13),
				s.TextColor(func() s.Color { return d.pal().IconMuted }),
			)
		})
	})
}

func glassFieldTextArea(pal func() palette, value *ui.Signal[string], props field.TextAreaProps) *ui.TextAreaElement {
	minRows, maxRows := props.MinRows, props.MaxRows
	if minRows <= 0 {
		minRows = 2
	}
	if maxRows <= 0 {
		maxRows = 8
	}
	box := ui.Column().Style(s.MinWidth(0), s.Padding(8, 10), s.Cursor(s.CursorText))
	if props.Variant != field.InputBorderless {
		inv := props.Invalid
		styleGlassField(box, pal, func() bool { return inv })
	}
	var area *ui.TextAreaElement
	box.Children(func() {
		area = glassTextArea(pal, value)
		area.Lines(minRows, maxRows).Placeholder(props.Placeholder).Invalid(props.Invalid).FocusRing(false).Style(
			s.FontSize(13),
			s.TextColor(func() s.Color { return pal().Text }),
			s.PlaceholderColor(func() s.Color { return pal().TextSubtle }),
		)
	})
	return area
}

func glassSelectField(pal func() palette, value *ui.Signal[string], label string, options func() []field.SelectOption) ui.Element {
	sel := ui.SelectBase(value)
	trigger := sel.Trigger.Label(label).Style(
		s.MinHeight(32), s.Padding(0, 10), s.Gap(7),
		s.Align(s.Center), s.Cursor(s.CursorPointer),
		glassFieldStyle(pal, nil),
	).Unselectable()
	trigger.Children(func() {
		ui.Dynamic(func() {
			opts := options()
			cur := value.Get()
			selectedLabel := label
			hasSelected := false
			var icon *ui.SVG
			for _, option := range opts {
				if option.Value == cur {
					selectedLabel = option.Label
					hasSelected = true
					icon = option.Icon
					break
				}
			}
			if icon != nil {
				ui.Icon(icon).Style(
					s.FontSize(13),
					s.TextColor(func() s.Color { return pal().IconMuted }),
					s.NoShrink(true),
				)
			}
			ui.Text(selectedLabel).Style(
				s.Grow(1), s.MinWidth(0), s.FontSize(13), s.SingleLine(true), s.Ellipsis("…"),
				s.TextColor(func() s.Color {
					if hasSelected {
						return pal().Text
					}
					return pal().TextSubtle
				}),
			)
		})
		ui.Icon(kubai.ChevronDown()).Style(
			s.FontSize(13),
			s.TextColor(func() s.Color { return pal().IconMuted }),
			s.NoShrink(true),
		)
	})
	sel.Popup(func(panel ui.Element) {
		p := pal()
		w := max(float32(188), trigger.Size().Peek().Width)
		panel.Style(
			s.MinWidth(w), s.MaxHeight(256),
			liquidMenuPanelStyle(pal, motion.Bottom, false),
		)
		panel.MaterialFunc(func() ui.Material { return liquidDropdownMaterial(pal(), false) })
		_ = p
		ui.For(options, func(o field.SelectOption) string { return o.Value }, func(option field.SelectOption) {
			isActive := func() bool { return value.Get() == option.Value }
			row := sel.Item(option.Value).Label(option.Label).Disabled(option.Disabled).Style(
				s.MinHeight(30), s.Padding(0, 9), s.Gap(8), s.Radius(radiusMenuRow), s.Align(s.Center),
				glassOptionRowStyle(pal, isActive),
			)
			row.Children(func() {
				if option.Icon != nil {
					ui.Icon(option.Icon).Style(
						s.FontSize(13),
						s.TextColor(func() s.Color { return pal().IconMuted }),
						s.NoShrink(true),
					)
				}
				ui.Text(option.Label).Style(
					s.Grow(1), s.MinWidth(0), s.FontSize(13), s.SingleLine(true), s.Ellipsis("…"),
					s.TextColor(func() s.Color { return pal().Text }),
				)
				ui.Show(isActive, func() {
					ui.Icon(kubai.Check()).Style(
						s.FontSize(13),
						s.TextColor(func() s.Color { return pal().Accent }),
						s.NoShrink(true),
					)
				})
			})
		})
	}, ui.Placement{Side: ui.SideBottom, Offset: 4})
	return trigger
}
