package overlay

import (
	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type PopoverProps struct {
	// Placement is the side of the anchor the panel shows on, centered along it.
	Placement Placement
}

// Popover shows content in a panel by anchor while open is true. Clicking anchor opens and closes
// it; pressing outside it or Escape closes it.
func Popover(anchor ui.Element, open *ui.Signal[bool], p PopoverProps, content func()) {
	anchor.OnClick(func() { open.Set(!open.Peek()) })
	ui.PopoverBase(anchor, open, func(panel ui.Element) {
		tk := theme.TokensOf()
		panel.Style(
			s.Padding(12),
			s.Radius(tk.BorderRadius),
			s.MinWidth(120),
			s.Background(tk.BgElevated),
			s.TextColor(tk.Text),
			s.FontSize(tk.FontSize),
			tk.ElevationAttr(theme.BoxShadowSecondary),
			motion.PopupToward(p.Placement.side()),
		)
		if content != nil {
			content()
		}
	}, toUIPlacement(p.Placement, 6))
}
