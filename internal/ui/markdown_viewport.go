package ui

import (
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/markdown/parser"
)

// A single reply can be taller than thousands of ordinary timeline rows.
// While scrolling, keep the measured height of distant, settled blocks. The
// original Markdown view still owns the document, block ordering and margins.
type markdownBlockViewport struct {
	width, windowWidth, windowHeight float32
	scrollY, scrollDelta             float32
	measuredAfter                    time.Time
}

type markdownCodeState struct {
	scroll    ui.ScrollState
	collapsed bool
}

type markdownBlockMeasure struct {
	start, end int
	width      float32
}

func (v *markdownBlockViewport) canSkip(c *ui.Context, root ui.Element, session *sessionView, changed, streaming bool) bool {
	w, h := c.Size()
	width := root.LayoutBounds().W
	if changed || width != v.width || w != v.windowWidth || h != v.windowHeight {
		v.width, v.windowWidth, v.windowHeight = width, w, h
		v.measuredAfter = c.Now()
	}
	if session == nil || session.timelineScroll == nil {
		return false
	}
	y := session.timelineScroll.Y
	v.scrollDelta = y - v.scrollY
	v.scrollY = y
	return width > 0 && c.Now().After(v.measuredAfter) &&
		(streaming || c.Now().Before(session.scrollUntil)) && !root.FocusWithin()
}

func (v *markdownBlockViewport) placeholder(c *ui.Context, doc *parser.Document, block *parser.Block, canSkip, hasImages, streaming bool) bool {
	switch block.Kind {
	case parser.Paragraph, parser.Heading, parser.Table, parser.CodeBlock:
	default:
		return false
	}
	// An absolutely positioned element measures its enclosing block without
	// participating in layout, including when the placeholder is showing.
	probe := ui.Box(c.Key("markdown-block-bounds")).Absolute().
		Left(0).Right(0).Top(0).Bottom(0).IgnoreInput(true)
	layout := probe.LayoutBounds()
	current := markdownBlockMeasure{block.Start, block.End, layout.W}
	last := ui.Local(probe, "source-range", func() markdownBlockMeasure { return markdownBlockMeasure{start: -1} })
	measured := *last == current
	*last = current
	if !canSkip || !measured || (streaming && block.Open) || layout.H <= 0 {
		return false
	}
	bounds := probe.Bounds()
	// Bounds describe the last layout. On a page jump, build both the old
	// and the incoming viewport before the scroll transform takes effect.
	nearViewport := func(y float32) bool {
		return y+bounds.H >= -v.windowHeight && y <= 2*v.windowHeight
	}
	if bounds.H <= 0 || nearViewport(bounds.Y) || nearViewport(bounds.Y-v.scrollDelta) {
		return false
	}
	if hasImages || (streaming && block.Kind != parser.CodeBlock) {
		// Images can load asynchronously. A newly appended reference
		// definition can also change the layout of an earlier paragraph.
		content := doc.Source()[block.Start:block.End]
		if (hasImages && strings.Contains(content, "![")) || (streaming && block.Kind != parser.CodeBlock && strings.Contains(content, "[")) {
			return false
		}
	}
	ui.Box(c).Height(layout.H).Shrink(0)
	return true
}
