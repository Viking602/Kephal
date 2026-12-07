package ui

import (
	"strconv"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

const (
	glassChoiceHeight  = 26
	glassChoicePadding = 2.5
	glassChoiceBorder  = 1
)

type glassChoice struct {
	id, label, name string
	icon            *ui.SVG
	runtime         string
	fill, rim, ink  s.Color
	onReselect      func()
}

func glassChoiceTrackColors(p palette) (s.Color, s.Color) {
	if glassIsSolid(p.GlassLevel) {
		return p.SurfacePressed, p.Border
	}
	switch {
	case p.Dark:
		return s.RGBA(255, 255, 255, 0.075), s.RGBA(255, 255, 255, 0.12)
	case p.Spring:
		return s.RGBA(68, 62, 50, 0.085), s.RGBA(255, 255, 255, 0.62)
	case p.Nebula && !p.Mono:
		return s.RGBA(48, 36, 108, 0.075), s.RGBA(255, 255, 255, 0.62)
	default:
		return s.RGBA(22, 26, 34, 0.072), s.RGBA(255, 255, 255, 0.50)
	}
}

func glassSegmented(pal func() palette, key string, selected *ui.Signal[int], labels []string) ui.Element {
	choices := make([]glassChoice, len(labels))
	for i, label := range labels {
		choices[i].label = label
	}
	return glassSegmentedChoices(pal, key, selected, choices)
}

func glassSegmentedChoices(pal func() palette, key string, selected *ui.Signal[int], choices []glassChoice) ui.Element {
	parts := ui.SegmentedBase(selected)
	parts.Group.Key(key + "-track")
	renderGlassChoiceTrack(pal, key, parts.Group, selected, choices, parts.Segment)
	return parts.Group
}

func glassTabs(pal func() palette, key string, selected *ui.Signal[int], choices []glassChoice) {
	parts := ui.TabsBase(selected)
	parts.List.Key(key + "-track")
	renderGlassChoiceTrack(pal, key, parts.List, selected, choices, parts.Tab)
}

func renderGlassChoiceTrack(
	pal func() palette,
	key string,
	track ui.Element,
	selected *ui.Signal[int],
	choices []glassChoice,
	newItem func() ui.Element,
) {
	track.Style(
		s.Padding(glassChoicePadding),
		s.Gap(2),
		s.Radius(glassChoiceHeight/2+glassChoicePadding+glassChoiceBorder),
		s.Align(s.Center),
		s.NoShrink(true),
		s.Dynamic(func() s.Attr {
			p := pal()
			bg, border := glassChoiceTrackColors(p)
			return s.Of(s.Background(bg), s.BorderWidth(glassChoiceBorder), s.BorderColor(border), p.TransitionAttr)
		}),
	)

	tinted := false
	for _, opt := range choices {
		if opt.ink.A != 0 {
			tinted = true
			break
		}
	}

	var fillAnim, rimAnim *ui.AnimatedColor
	if tinted {
		tintAnim := ui.Animation{Duration: 150 * time.Millisecond, Oklab: true}
		fillAnim = ui.AnimateColorTo(func() s.Color {
			idx := selected.Get()
			if idx >= 0 && idx < len(choices) {
				return choices[idx].fill
			}
			return s.Transparent
		}, tintAnim)
		rimAnim = ui.AnimateColorTo(func() s.Color {
			idx := selected.Get()
			if idx >= 0 && idx < len(choices) {
				return choices[idx].rim
			}
			return s.Transparent
		}, tintAnim)
	}

	items := make([]elasticPillItem, 0, len(choices))
	glideActive := ui.NewSignal(false)

	paintPill := func(pt *ui.Painter, r ui.Rect, alpha float32) {
		p := ui.Untrack(pal)
		paintLiquidActivePill(pt, r, r.H/2, p, alpha)
		var fill, rim s.Color
		if fillAnim != nil {
			fill = fillAnim.Peek()
		}
		if rimAnim != nil {
			rim = rimAnim.Peek()
		}
		if fill.A != 0 {
			pt.Fill(r, scaleColorAlpha(fill, alpha), r.H/2)
		}
		if rim.A != 0 {
			pt.Border(r, scaleColorAlpha(rim, alpha), 1, r.H/2)
		}
	}

	sel := ui.NewSelector[int](selected)
	track.Children(func() {
		for i, opt := range choices {
			idx := i
			copt := opt
			itemKey := copt.id
			if itemKey == "" {
				itemKey = strconv.Itoa(idx)
			}
			name := copt.name
			if name == "" {
				name = copt.label
			}
			isSel := func() bool { return sel.Is(idx) }
			item := newItem().Key(key+"-"+itemKey).Label(name).Style(
				s.Height(glassChoiceHeight), s.Padding(0, 10), s.Gap(5), s.Radius(radiusPill),
				s.Align(s.Center), s.Justify(s.Center), s.NoShrink(true), s.Cursor(s.CursorPointer),
				s.Dynamic(func() s.Attr {
					p := pal()
					if isSel() {
						fg := p.Text
						if copt.ink.A != 0 {
							fg = copt.ink
						}
						return s.Of(s.Background(s.Transparent), s.TextColor(fg), p.TransitionAttr)
					}
					return s.Of(
						s.Background(s.Transparent),
						s.TextColor(p.TextMuted),
						s.Hover(s.Background(settingsGlassHoverBg(p)), s.TextColor(p.Text)),
						p.TransitionAttr,
					)
				}),
			)
			if copt.onReselect != nil {
				// A release reaches OnPointer before the segment's built-in click handler.
				item.OnPointer(func(ev ui.PointerEvent) {
					if ev.Kind == ui.PointerRelease && ev.Button == 0 && selected.Peek() == idx && item.Bounds().Contains(ev.Window) {
						copt.onReselect()
					}
				})
			}
			paintElasticPillFallbackReactive(item, isSel, glideActive.Get, 0, paintPill)
			items = append(items, elasticPillItem{Key: itemKey, El: item})
			item.Children(func() {
				if copt.runtime != "" {
					ui.Show(isSel, func() {
						fg := func() s.Color {
							p := pal()
							if copt.ink.A != 0 {
								return copt.ink
							}
							return p.Text
						}
						runtimeLogoTinted(copt.runtime, 13, fg)
					}, func() {
						runtimeLogo(copt.runtime, 13)
					})
				} else if copt.icon != nil {
					ui.Icon(copt.icon).Style(
						s.FontSize(13), s.NoShrink(true),
						s.TextColor(func() s.Color {
							p := pal()
							if isSel() {
								if copt.ink.A != 0 {
									return copt.ink
								}
								return p.Text
							}
							if copt.ink.A != 0 {
								return copt.ink.Alpha(0.75)
							}
							return p.IconMuted
						}),
					)
				}
				ui.Text(copt.label).Style(s.FontSize(12), s.FontWeight(540), s.SingleLine(true))
			})
		}
	})

	attachElasticPillReactive(
		track,
		key,
		func() string {
			idx := selected.Get()
			if idx < 0 || idx >= len(items) {
				return ""
			}
			return items[idx].Key
		},
		items,
		func() elasticPillOpts {
			p := pal()
			return elasticPillOpts{
				Axis:            elasticPillHorizontal,
				MaxCrossSqueeze: 0.15,
				ReduceMotion:    p.ReduceMotion,
				Instant:         p.InstantTransition,
			}
		},
		glideActive,
		paintPill,
	)
	if fillAnim != nil || rimAnim != nil {
		ui.Effect(func() {
			if fillAnim != nil {
				_ = fillAnim.Get()
			}
			if rimAnim != nil {
				_ = rimAnim.Get()
			}
			track.Repaint()
		})
	}
}

func glassCheckbox[S ui.StringValue](pal func() palette, value *ui.Signal[bool], label S) {
	box := ui.CheckboxBase(value).Label(label).Style(
		s.MinHeight(26), s.Gap(7), s.Align(s.Center), s.Cursor(s.CursorPointer),
	)
	box.Children(func() {
		nebulaCheckbox(pal, value.Get)
		ui.Text(label).Style(
			s.FontSize(12), s.Grow(1), s.MinWidth(0),
			s.TextColor(func() s.Color { return pal().Text }),
		)
	})
}

func settingsGlassSegmented(pal func() palette, key string, labels []string, selected func() int, onChange func(int)) {
	sig := ui.NewSignal(ui.Untrack(selected))
	ui.Watch(selected, func(v, _ int) {
		if sig.Peek() != v {
			sig.Set(v)
		}
	})
	track := glassSegmented(pal, key, sig, labels)
	track.OnChange(func() {
		if onChange != nil {
			onChange(sig.Peek())
		}
	})
}
