package ui

import (
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
)

func browserChromeButtonStyle(pal func() palette, active, disabled, reduceMotion func() bool) style.Attr {
	return style.Dynamic(func() style.Attr {
		p := pal()
		act := active != nil && active()
		dis := disabled != nil && disabled()
		rm := reduceMotion != nil && reduceMotion()
		tr := style.Attr{}
		if !rm {
			tr = p.TransitionAttr
		}
		if dis {
			return style.Of(
				style.Cursor(style.CursorNotAllowed),
				style.Background(style.Transparent),
				style.BorderWidth(1),
				style.BorderColor(style.Transparent),
				style.TextColor(p.IconMuted.Alpha(0.40)),
				tr,
			)
		}
		if act {
			return style.Of(
				style.Cursor(style.CursorPointer),
				style.Background(settingsGlassActivePillBg(p)),
				style.BorderWidth(1),
				style.BorderColor(p.Accent.Alpha(0.25)),
				style.TextColor(p.Accent),
				tr,
			)
		}
		hoverAttr := style.Of(
			style.Background(settingsGlassHoverBg(p)),
			style.BorderColor(settingsGlassHoverBorder(p)),
			style.TextColor(p.Text),
		)
		return style.Of(
			style.Cursor(style.CursorPointer),
			style.Background(style.Transparent),
			style.BorderWidth(1),
			style.BorderColor(style.Transparent),
			style.TextColor(p.IconMuted),
			tr,
			style.Hover(hoverAttr),
			style.Pressed(hoverAttr),
			style.Focused(hoverAttr),
		)
	})
}

func (s *desktop) browserIconButton(key string, label func() string, icon *ui.SVG, disabled, active func() bool, onClick func()) ui.Element {
	btn := ui.ButtonBase().Key(key).Label(label).Disabled(func() bool {
		return disabled != nil && disabled()
	}).Style(
		style.Width(28),
		style.Height(28),
		style.Radius(8),
		style.Align(style.Center),
		style.Justify(style.Center),
		style.NoShrink(true),
		browserChromeButtonStyle(s.pal, active, disabled, s.reduceMotion),
	)
	btn.Children(func() {
		ui.Icon(icon).Style(style.FontSize(14))
	}).OnClick(onClick)
	overlay.Tooltip(btn, label, overlay.TooltipProps{})
	return btn
}

func browserNoticeRow[S ui.StringValue](pal func() palette, key string, message S, icon *ui.SVG, danger bool, actions func()) {
	ui.Row().Key(key).Style(
		style.Width(style.Fill),
		style.MinWidth(0),
		style.Padding(6, 8),
		style.Gap(7),
		style.Align(style.Center),
		style.Radius(9),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			p := pal()
			if danger {
				return style.Of(style.Background(p.DangerSurface), style.BorderColor(p.Danger.Alpha(0.25)))
			}
			return style.Of(style.Background(settingsGlassControlBg(p, false)), style.BorderColor(p.BorderSubtle))
		}),
	).Children(func() {
		ui.Icon(icon).Style(
			style.FontSize(14),
			style.TextColor(func() style.Color {
				p := pal()
				if danger {
					return p.Danger
				}
				return p.Accent
			}),
			style.NoShrink(true),
		)
		ui.Text(message).Style(
			style.FontSize(12),
			style.LineHeight(1.35),
			style.TextColor(func() style.Color { return pal().Text }),
			style.Grow(1),
			style.MinWidth(0),
		)
		if actions != nil {
			actions()
		}
	})
}

func browserProgressBar(pal func() palette, fraction func() float32) {
	clamped := func() float32 {
		if fraction == nil {
			return 0
		}
		return clampF32(fraction(), 0, 1)
	}
	ui.Row().Style(
		style.Width(style.Fill),
		style.Height(4),
		style.Radius(2),
		style.Background(func() style.Color { return pal().BorderSubtle }),
		style.Overflow(style.Clip),
	).Children(func() {
		ui.Show(func() bool { return clamped() > 0 }, func() {
			ui.Box().Style(
				style.Height(4),
				style.Grow(clamped),
				style.Radius(2),
				style.Background(func() style.Color { return pal().Accent }),
			)
		})
		ui.Show(func() bool { return clamped() < 1 }, func() {
			ui.Box().Style(
				style.Height(4),
				style.Grow(func() float32 { return 1 - clamped() }),
			)
		})
	})
}

func (s *desktop) browserSearchField(key string, query *ui.Signal[string], placeholder func() string, onChange, onSubmit func()) ui.Element {
	field := ui.Row().Key(key+"-box").Style(
		style.MinWidth(0),
		style.Height(32),
		style.Padding(0, 8),
		style.Gap(7),
		style.Align(style.Center),
	)
	styleGlassField(field, s.pal, nil)
	field.Children(func() {
		ui.Icon(kubai.Search()).Style(
			style.FontSize(13),
			style.TextColor(func() style.Color { return s.pal().IconMuted }),
			style.NoShrink(true),
		)
		input := glassTextInput(s.pal, query).Placeholder(placeholder)
		if onChange != nil {
			input.OnChange(onChange)
		}
		if onSubmit != nil {
			input.OnSubmit(onSubmit)
		}
		input.Key(key).Label(placeholder).FocusRing(false).Style(
			style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }),
			style.Grow(1),
			style.MinWidth(0),
			style.FontSize(12.5),
			style.TextColor(func() style.Color { return s.pal().Text }),
		)
		ui.Show(func() bool { return query.Get() != "" }, func() {
			clear := ui.ButtonBase().Key(key+"-clear").Label(s.trSig("Clear search")).Style(
				style.Width(20),
				style.Height(20),
				style.Radius(6),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
				style.Cursor(style.CursorPointer),
				style.Dynamic(func() style.Attr {
					hov := style.Background(settingsGlassHoverBg(s.pal()))
					return style.Of(style.Hover(hov), style.Focused(hov))
				}),
			)
			clear.Children(func() {
				ui.Icon(kubai.X()).Style(
					style.FontSize(11),
					style.TextColor(func() style.Color { return s.pal().IconMuted }),
				)
			}).OnClick(func() {
				query.Set("")
				if onChange != nil {
					onChange()
				}
			})
		})
	})
	return field
}
