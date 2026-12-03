package ui

import (
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
)

func (s *desktop) browserIconButton(c *ui.Context, p palette, key, label string, icon *ui.SVG, disabled, active bool, onClick func()) ui.Element {
	btn := ui.ButtonBase(c.Key(key)).Label(label).Size(28, 28).Radius(8).Center().Shrink(0).Disabled(disabled)
	fg := styleBrowserChromeButton(btn, p, active, s.reduceMotion(c))
	if disabled {
		fg = p.IconMuted.Alpha(0.40)
	}
	btn.Children(func() {
		ui.Icon(c, icon).FontSize(14).TextColor(fg)
	}).OnClick(onClick)
	overlay.Tooltip(c, btn, label, overlay.TooltipProps{})
	return btn
}

func browserNoticeRow(c *ui.Context, p palette, key, message string, icon *ui.SVG, danger bool, actions func()) {
	background, border, tint := settingsGlassControlBg(p, false), p.BorderSubtle, p.Accent
	if danger {
		background, border, tint = p.DangerSurface, p.Danger.Alpha(0.25), p.Danger
	}
	ui.Row(c.Key(key)).FillWidth().MinWidth(0).Padding(6, 8).Gap(7).AlignItems(ui.Center).
		Radius(9).Background(background).Border(1, border).Children(func() {
		ui.Icon(c, icon).FontSize(14).TextColor(tint).Shrink(0)
		ui.Text(c, message).FontSize(12).LineHeight(1.35).TextColor(p.Text).Grow(1).MinWidth(0).Wrap()
		if actions != nil {
			actions()
		}
	})
}

func browserProgressBar(c *ui.Context, p palette, fraction float32) {
	fraction = clampF32(fraction, 0, 1)
	ui.Row(c).FillWidth().Height(4).Radius(2).Background(p.BorderSubtle).Clip().Children(func() {
		if fraction > 0 {
			ui.Box(c).Height(4).Grow(fraction).Radius(2).Background(p.Accent)
		}
		if fraction < 1 {
			ui.Box(c).Height(4).Grow(1 - fraction)
		}
	})
}

func (s *desktop) browserSearchField(c *ui.Context, p palette, key string, query *string, placeholder string, onChange, onSubmit func()) ui.Element {
	field := ui.Row(c.Key(key+"-box")).MinWidth(0).Height(32).Padding(0, 8).Gap(7).
		Radius(8).AlignItems(ui.Center).Background(settingsGlassControlBg(p, false)).
		Border(1, p.BorderSubtle).Transition(p.Transition)
	if field.FocusWithin() {
		field.BorderColor(p.Accent.Alpha(0.55))
	}
	field.Children(func() {
		ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
		glassTextInput(c.Key(key), p, query).Label(placeholder).Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
			Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false).
			OnChange(onChange).OnSubmit(onSubmit)
		if *query != "" {
			clear := ui.ButtonBase(c.Key(key+"-clear")).Label(s.tr("Clear search")).
				Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
			if clear.Hovered() || clear.Focused() {
				clear.Background(settingsGlassHoverBg(p))
			}
			clear.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.IconMuted)
			}).OnClick(func() {
				*query = ""
				if onChange != nil {
					onChange()
				}
			})
		}
	})
	return field
}
