package action

import (
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/internal/l10n"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

type CopyButtonProps struct {
	// Variant picks the surface, as ActionIcon's.
	Variant ActionIconVariant
	// Size sets the button and icon size, as ActionIcon's.
	Size theme.Size
	// Icon replaces the copy icon.
	Icon *ui.SVG
}

const copiedFor = 2 * time.Second

// CopyButton copies text to the clipboard when clicked, and shows a check and says "Copied"
// for two seconds after.
func CopyButton(text string, p CopyButtonProps) ui.Element {
	c := ui.Current()
	tk := theme.TokensOf()
	copied := ui.NewSignal(false)
	var cancel func()
	ui.OnCleanup(func() {
		if cancel != nil {
			cancel()
		}
	})

	baseIcon := p.Icon
	if baseIcon == nil {
		baseIcon = lucide.Copy()
	}

	attr, glyph := actionIconStyle(tk, ActionIconProps{Variant: p.Variant, Size: p.Size})
	b := ui.ButtonBase().Style(
		attr,
		s.When(copied, actionIconActiveAttr(tk, p.Variant)),
	).Label(func() string {
		if copied.Get() {
			return l10n.Text("copied")
		}
		return l10n.Text("copy")
	}).OnClick(func() {
		c.Clipboard().SetText(text)
		copied.Set(true)
		if cancel != nil {
			cancel()
		}
		cancel = c.After(copiedFor, func() {
			cancel = nil
			copied.Set(false)
		})
	})
	overlay.Tooltip(b, l10n.Text("copy"), overlay.TooltipProps{})
	b.Children(func() {
		ui.Icon(func() *ui.SVG {
			if copied.Get() {
				return lucide.Check()
			}
			return baseIcon
		}).Style(s.FontSize(glyph))
	})
	return b
}
