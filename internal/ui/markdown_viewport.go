package ui

import (
	"maps"
	"math"
	"strings"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/markdown/parser"
)

// A single reply can be taller than thousands of ordinary timeline rows.
// While scrolling, keep the measured height of distant, settled blocks. The
// original Markdown view still owns the document, block ordering and margins.
type markdownBlockViewport struct {
	probes map[markdownBlockRange]markdownBlockProbe
}

type markdownCodeState struct {
	scroll    *ui.ScrollState
	collapsed *ui.Signal[bool]
}

type markdownBlockRange struct {
	start, end int
	kind       parser.Kind
	source     string
}

type markdownBlockProbe struct {
	start, end ui.Element
	open       bool
}

type markdownBlockWindow struct {
	theme        chatMarkdownThemeKey
	placeholders map[markdownBlockRange]float32
}

func (v *markdownBlockViewport) watch(root ui.Element, scroll *ui.ScrollState, large, streaming func() bool, theme func() chatMarkdownThemeKey) *ui.Signal[*markdownBlockWindow] {
	window := ui.NewSignal[*markdownBlockWindow](nil)
	if scroll == nil {
		return window
	}
	c := ui.Current()
	moving := ui.NewSignal(false)
	var quietAt time.Time
	var cancel func()
	var finish func()
	finish = func() {
		if remaining := quietAt.Sub(c.Now()); remaining > 0 {
			cancel = c.After(remaining, finish)
			return
		}
		cancel = nil
		moving.Set(false)
	}
	ui.OnCleanup(func() {
		if cancel != nil {
			cancel()
		}
	})
	ui.Watch(func() float32 {
		if large() {
			return scroll.Y()
		}
		return 0
	}, func(y, prev float32) {
		if y == prev {
			return
		}
		// A continuous gesture extends one pending check. Cancelling and
		// replacing a MyGo timer on every frame still wakes the native loop.
		quietAt = c.Now().Add(timelineScrollQuietPeriod)
		if cancel == nil {
			moving.Set(true)
			cancel = c.After(timelineScrollQuietPeriod, finish)
		}
	})

	type viewportInput struct {
		theme         chatMarkdownThemeKey
		width, height float32
		page          int
		live, focused bool
	}
	size := root.Size()
	ui.Watch(func() viewportInput {
		if !large() {
			return viewportInput{}
		}
		live := streaming()
		if !live && !moving.Get() && !scroll.Scrolling() {
			return viewportInput{focused: root.FocusWithin()}
		}
		_ = scroll.Y()
		height := c.Size().Get().Height
		if height <= 0 {
			return viewportInput{}
		}
		page := int(math.Floor(float64(-root.LayoutBounds().Y / height)))
		return viewportInput{theme(), size.Get().Width, height, page, live, root.FocusWithin()}
	}, func(in, prev viewportInput) {
		// Keep the elements that own an active selection or focused control.
		if in.focused {
			return
		}
		if in.width <= 0 || prev.width > 0 && (in.width != prev.width || in.theme != prev.theme) {
			window.Set(nil)
			return
		}
		rootY := root.LayoutBounds().Y
		// Keep a full page of overscan on both sides. Moving within a page
		// keeps the same blocks mounted, including after a programmatic jump.
		top := float32(in.page-1) * in.height
		bottom := float32(in.page+3) * in.height
		placeholders := make(map[markdownBlockRange]float32)
		for span, probe := range v.probes {
			if in.live && (probe.open || span.kind != parser.CodeBlock && strings.Contains(span.source, "[")) {
				continue
			}
			start := probe.start.LayoutBounds()
			end := probe.end.LayoutBounds().Y
			height := end - start.Y
			if start.W > 0 && height > 0 && (end-rootY < top || start.Y-rootY > bottom) {
				placeholders[span] = height
			}
		}
		if len(placeholders) == 0 {
			window.Set(nil)
		} else if old := window.Peek(); old == nil || old.theme != in.theme || !maps.Equal(old.placeholders, placeholders) {
			window.Set(&markdownBlockWindow{in.theme, placeholders})
		}
	})
	return window
}

func (v *markdownBlockViewport) placeholder(doc *parser.Document, block *parser.Block, window *markdownBlockWindow) bool {
	switch block.Kind {
	case parser.Paragraph, parser.Heading, parser.Table, parser.CodeBlock:
	default:
		return false
	}
	span := markdownBlockRange{block.Start, block.End, block.Kind, doc.Source()[block.Start:block.End]}
	// Images can load after the rest of the block has settled.
	if strings.Contains(span.source, "![") {
		return false
	}
	// The first child starts below the block's top padding. Measure from
	// there so the placeholder only replaces content, leaving the padding
	// and any list marker to the Markdown renderer.
	start := ui.Box().Style(s.Height(0), s.NoShrink(true)).IgnoreInput(true)
	end := ui.Box().Style(s.Position(s.Absolute), s.Height(0), s.Bottom(0)).IgnoreInput(true)
	if v.probes == nil {
		v.probes = make(map[markdownBlockRange]markdownBlockProbe)
	}
	v.probes[span] = markdownBlockProbe{start, end, block.Open}
	ui.OnCleanup(func() {
		if v.probes[span].start == start {
			delete(v.probes, span)
		}
	})
	if window != nil && !block.Open {
		if height, ok := window.placeholders[span]; ok {
			ui.Box().Style(s.Height(height), s.NoShrink(true))
			return true
		}
	}
	return false
}
