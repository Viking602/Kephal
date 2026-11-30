package ui

import "github.com/egoist/mygo/ui"

const labelEmphasisStroke = 0.4

// emphasizedText keeps the same font face, advances and baseline across states.
// MyGo strokes the existing glyph mask at device scale without resampling the text.
func emphasizedText(c *ui.Context, label string, size float32, weight int, ink ui.Color, emphasized bool) ui.Element {
	text := ui.Text(c, label).FontSize(size).FontWeight(weight).TextColor(ink)
	if emphasized {
		text.TextStroke(labelEmphasisStroke, ink)
	}
	return text
}
