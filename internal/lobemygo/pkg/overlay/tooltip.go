package overlay

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

var tipContentTransition = s.Of(
	ui.Animate(&ui.Transition{
		Animation: ui.Animation{Duration: 120 * time.Millisecond, Ease: motion.EaseOut},
		Opacity:   true,
	}),
	s.Enter(s.Opacity(0)),
)

type TooltipProps struct {
	// Placement is the side of the anchor the tip shows on.
	Placement Placement
	// Hotkey shows a key combination after the text, written as display.Hotkey takes it, as "mod+k".
	Hotkey string
}

// Tooltip shows text by anchor once the pointer rests on it, or the keyboard focus comes to it,
// and describes anchor to assistive technology.
func Tooltip[V ui.StringValue](anchor ui.Element, text V, p TooltipProps) {
	if str, ok := any(text).(string); ok && str == "" {
		return
	}
	ui.TooltipBase(anchor, text, func(tip ui.Element) {
		tk := theme.TokensOf()
		tip.Style(
			s.Padding(4, 8),
			s.Radius(tk.BorderRadiusSM),
			s.MaxWidth(320),
			s.Background(tk.BgElevated),
			s.TextColor(tk.TextLabel),
			s.FontSize(tk.FontSizeSM),
			tk.ElevationAttr(theme.BoxShadowTertiary),
			motion.TooltipToward(p.Placement.side()),
		)
		ui.Row().Style(s.Gap(6), tipContentTransition).Children(func() {
			ui.Text(text)
			if p.Hotkey != "" {
				display.Hotkey(p.Hotkey, display.HotkeyProps{Compact: true})
			}
		})
	})
}
