package ui

import (
	"strconv"
	"time"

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
	fill, rim, ink  ui.Color
	onReselect      func()
}

func glassChoiceTrackColors(p palette) (ui.Color, ui.Color) {
	if glassIsSolid(p.GlassLevel) {
		return p.SurfacePressed, p.Border
	}
	switch {
	case p.Dark:
		return ui.RGBA(255, 255, 255, 0.075), ui.RGBA(255, 255, 255, 0.12)
	case p.Spring:
		return ui.RGBA(68, 62, 50, 0.085), ui.RGBA(255, 255, 255, 0.62)
	case p.Nebula && !p.Mono:
		return ui.RGBA(48, 36, 108, 0.075), ui.RGBA(255, 255, 255, 0.62)
	default:
		return ui.RGBA(22, 26, 34, 0.072), ui.RGBA(255, 255, 255, 0.50)
	}
}

func glassSegmented(c *ui.Context, p palette, key string, selected *int, labels []string) ui.Element {
	choices := make([]glassChoice, len(labels))
	for i, label := range labels {
		choices[i].label = label
	}
	return glassSegmentedChoices(c, p, key, selected, choices)
}

func glassSegmentedChoices(c *ui.Context, p palette, key string, selected *int, choices []glassChoice) ui.Element {
	parts := ui.SegmentedBase(c.Key(key+"-track"), selected, len(choices))
	renderGlassChoiceTrack(c, p, key, parts.Track, selected, choices, parts.Segment)
	return parts.Track
}

func glassTabs(c *ui.Context, p palette, key string, selected *int, choices []glassChoice) {
	parts := ui.TabsBase(c.Key(key+"-track"), selected, len(choices))
	renderGlassChoiceTrack(c, p, key, parts.List, selected, choices, parts.Tab)
}

func renderGlassChoiceTrack(c *ui.Context, p palette, key string, track ui.Element, selected *int, choices []glassChoice,
	newItem func(int) ui.Element,
) {
	bg, border := glassChoiceTrackColors(p)
	track.Padding(glassChoicePadding).Gap(2).Radius(glassChoiceHeight/2+glassChoicePadding+glassChoiceBorder).AlignItems(ui.Center).Shrink(0).
		Background(bg).Border(glassChoiceBorder, border).Transition(p.Transition)
	items := make([]elasticPillItem, 0, len(choices))
	var glideActive bool
	var tinted bool
	var fill, rim ui.Color
	paintPill := func(pt *ui.Painter, r ui.Rect, alpha float32) {
		paintLiquidActivePill(pt, r, r.H/2, p, alpha)
		if fill.A != 0 {
			pt.Fill(r, scaleColorAlpha(fill, alpha), r.H/2)
		}
		if rim.A != 0 {
			pt.Stroke(r, scaleColorAlpha(rim, alpha), r.H/2, 1)
		}
	}
	track.Children(func() {
		for i, opt := range choices {
			itemKey := opt.id
			if itemKey == "" {
				itemKey = strconv.Itoa(i)
			}
			tinted = tinted || opt.ink.A != 0
			c.Key(key + "-" + itemKey)
			name := opt.name
			if name == "" {
				name = opt.label
			}
			item := newItem(i).Label(name).Height(glassChoiceHeight).Padding(0, 10).Gap(5).Radius(radiusPill).
				Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
			items = append(items, elasticPillItem{Key: itemKey, El: item})
			fg := p.TextMuted
			iconColor := p.IconMuted
			if i == *selected {
				if opt.onReselect != nil && item.Clicked() {
					opt.onReselect()
				}
				fg = p.Text
				if opt.ink.A != 0 {
					fg = opt.ink
				}
				iconColor = fg
				paintElasticPillFallback(item, &glideActive, 0, paintPill)
			} else if item.Hovered() {
				fg, iconColor = p.Text, p.Text
				item.Background(settingsGlassHoverBg(p))
			} else if opt.ink.A != 0 {
				iconColor = opt.ink.Alpha(0.75)
			}
			item.Children(func() {
				if opt.runtime != "" {
					if i == *selected {
						runtimeLogoTinted(c, opt.runtime, 13, fg)
					} else {
						runtimeLogo(c, opt.runtime, 13)
					}
				} else if opt.icon != nil {
					ui.Icon(c, opt.icon).FontSize(13).TextColor(iconColor).Shrink(0)
				}
				ui.Text(c, opt.label).FontSize(12).FontWeight(540).TextColor(fg).SingleLine()
			})
		}
	})
	if *selected < 0 || *selected >= len(choices) {
		return
	}
	if tinted {
		opt := choices[*selected]
		fill, rim = opt.fill, opt.rim
		if p.Transition.Duration >= 0 && !p.ReduceMotion && !c.Preferences().ReduceMotion {
			tintAnim := ui.Animation{Duration: 150 * time.Millisecond, Oklab: true}
			fill = track.AnimateColor("choice-fill", fill, tintAnim)
			rim = track.AnimateColor("choice-rim", rim, tintAnim)
		}
	}
	snap := attachElasticPill(track, key, items[*selected].Key, items, elasticPillOpts{
		Axis:            elasticPillHorizontal,
		MaxCrossSqueeze: 0.15,
		ReduceMotion:    p.ReduceMotion || c.Preferences().ReduceMotion,
		Instant:         p.Transition.Duration < 0,
	}, paintPill)
	glideActive = snap.Active
}

func glassCheckbox(c *ui.Context, p palette, value *bool, label string) {
	box := ui.CheckboxBase(c, value).Label(label).MinHeight(26).Gap(7).AlignItems(ui.Center).Cursor(ui.CursorPointer)
	box.Children(func() {
		nebulaCheckbox(c, p, *value)
		ui.Text(c, label).FontSize(12).TextColor(p.Text).Grow(1).MinWidth(0)
	})
}

func settingsGlassSegmented(c *ui.Context, p palette, key string, labels []string, selected int, onChange func(int)) {
	next := selected
	track := glassSegmented(c, p, key, &next, labels)
	if track.Changed() && next != selected && onChange != nil {
		onChange(next)
	}
}
