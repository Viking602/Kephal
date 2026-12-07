package overlay

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type MenuItem struct {
	// Key is passed to onSelect when the item is chosen.
	Key string
	// Label is the item's text.
	Label string
	// Icon shows before the label.
	Icon *ui.SVG
	// Hotkey shows a key combination in a key cap at the end of the row, written as display.Hotkey
	// takes it, as "mod+d"; it does not bind the keys.
	Hotkey string
	// Extra shows text at the end of the row, after the label.
	Extra string
	// Danger colors the item with the error color.
	Danger bool
	// Disabled dims the item and keeps it from being chosen.
	Disabled bool
	// Divider makes the item a line between groups; its other fields are ignored.
	Divider bool
}

type DropdownMenuProps struct {
	// Items are the menu's rows, in order.
	Items []MenuItem
}

var menuItemTransition = ui.Animate(&ui.Transition{
	Animation: ui.Animation{Duration: 150 * time.Millisecond, Ease: motion.EaseOut},
	Colors:    true,
})

// DropdownMenu shows a menu of p.Items below a trigger while open is true. trigger gives the
// trigger, a button without a look, its look and content, as action.StyleButton does. Pressing the
// trigger, or Enter, Space or Down on it, opens the menu; choosing an item closes the menu and
// calls onSelect with its Key.
func DropdownMenu(open *ui.Signal[bool], p DropdownMenuProps, trigger func(t ui.Element), onSelect func(key string)) {
	m := ui.MenuBase(open)
	if trigger != nil {
		trigger(m.Trigger)
	}
	m.Popup(func(panel ui.Element) {
		tk := theme.TokensOf()
		panel.Style(
			s.Padding(4),
			s.Radius(tk.BorderRadius),
			s.MinWidth(220),
			s.Background(tk.BgElevated),
			tk.ElevationAttr(theme.BoxShadowSecondary),
			motion.Popup(),
		)
		menuRows(tk, m, p.Items, onSelect)
	}, ui.Placement{Side: ui.SideBottom, Offset: 6})
}

func menuItem(tk *theme.Tokens, m *ui.MenuParts, it MenuItem) ui.Element {
	fg, icon := tk.Text, tk.TextSecondary
	if it.Danger {
		fg, icon = tk.Error, tk.Error
	}
	item := m.Item().Disabled(it.Disabled)
	var stateAttr s.Attr
	if it.Disabled {
		fg, icon = tk.TextDisabled, tk.TextDisabled
		stateAttr = s.Disabled(s.Opacity(0.5))
	} else {
		hlBg := tk.FillTertiary
		if it.Danger {
			hlBg = tk.ErrorBg
		}
		stateAttr = s.Of(
			s.When(item.Focused, s.Background(hlBg)),
			s.Pressed(s.Background(tk.FillSecondary)),
		)
	}
	item.Style(
		s.PaddingY(6),
		s.PaddingX(12),
		s.MinHeight(32),
		s.Radius(tk.BorderRadiusSM),
		s.AlignSelf(s.Stretch),
		s.FontSize(14),
		s.TextColor(fg),
		menuItemTransition,
		stateAttr,
	)
	item.Children(func() {
		ui.Row().Style(s.Grow(1)).Children(func() {
			if it.Icon != nil {
				ui.Icon(it.Icon).Style(s.FontSize(14), s.TextColor(icon), s.Margin(0, 12, 0, 0))
			}
			ui.Text(it.Label).Style(s.Grow(1), s.SingleLine(true))
			if it.Extra != "" {
				ui.Text(it.Extra).Style(s.Font("monospace"), s.FontSize(12), s.TextColor(tk.TextTertiary), s.Padding(0, 0, 0, 16), s.SingleLine(true))
			}
			if it.Hotkey != "" {
				// The cap sits 5 DIPs from the row's top, bottom and end alike, so its glyphs line up
				// with the icon's 12 DIP inset; the negative margins keep it from growing the 32 DIP row.
				display.Hotkey(it.Hotkey, display.HotkeyProps{Compact: true}).Style(s.Margin(-2, -7, -2, 16))
			}
		})
	})
	return item
}

// ContextMenu gives target a menu of p.Items that opens where target is clicked with the secondary
// button, or Control-clicked on macOS, and below it on the menu key or Shift+F10 while it has the
// focus. Choosing an item closes the menu and calls onSelect with its Key.
func ContextMenu(target ui.Element, p DropdownMenuProps, onSelect func(key string)) {
	open := ui.NewSignal(false)
	m := ui.ContextMenuBase(target, open)
	m.Popup(func(panel ui.Element) {
		tk := theme.TokensOf()
		panel.Style(
			s.Padding(4),
			s.Radius(tk.BorderRadius),
			s.MinWidth(220),
			s.Background(tk.BgElevated),
			tk.ElevationAttr(theme.BoxShadowSecondary),
			motion.Popup(),
		)
		menuRows(tk, m, p.Items, onSelect)
	})
}

func menuRows(tk *theme.Tokens, m *ui.MenuParts, items []MenuItem, onSelect func(key string)) {
	for i, it := range items {
		if it.Divider {
			m.Separator().Key(i).Style(s.Height(1), s.Margin(4, 0), s.AlignSelf(s.Stretch), s.Background(tk.Border))
			continue
		}
		key := it.Key
		item := menuItem(tk, m, it)
		if !it.Disabled && onSelect != nil {
			item.OnClick(func() { onSelect(key) })
		}
	}
}
