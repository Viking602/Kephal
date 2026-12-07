package ui

import (
	"github.com/egoist/mygo/style"
	"kephal/internal/terminal"
)

// Codex's history_prompt_style composites white at 16% on dark backgrounds
// and black at 2% on light ones. Keep the tint separate from the terminal's
// backdrop so the wallpaper remains visible through a submitted prompt.
func (s terminalStyle) codexPromptTint() style.Color {
	bg := s.background
	if 299*int(bg.R)+587*int(bg.G)+114*int(bg.B) > 128000 {
		return style.RGBA(0, 0, 0, 0.02)
	}
	return style.RGBA(255, 255, 255, 0.16)
}

func isCodexFallbackText(s terminal.Style) bool {
	return (s.Background == terminal.IndexedColor(238) || s.Background == terminal.RGBColor(68, 68, 68)) &&
		(s.Foreground == terminal.IndexedColor(255) || s.Foreground == terminal.RGBColor(238, 238, 238))
}

// A history prompt has a leading › and a continuous fill extending over its
// padding and wrapped lines. Keep the terminal's original styles everywhere
// else, including other output using the same gray.
func codexPromptLine(row terminal.Row) (terminal.Color, bool) {
	if len(row.Runs) == 0 {
		return 0, false
	}
	first := row.Runs[0]
	bg := first.Style.Background
	if bg == 0 {
		return 0, false
	}
	col := 0
	for _, r := range row.Runs {
		if r.Col != col || r.Style.Background != bg || r.Style.Attr&terminal.Inverse != 0 {
			return 0, false
		}
		col += r.Width
	}
	// Submitted prompts have a bold, dim marker (red for a spoken prompt).
	// The editable composer also starts with ›, but uses a plain bold marker.
	marker := first.Text == "›" && first.Style.Attr&terminal.Bold != 0 &&
		(first.Style.Attr&terminal.Faint != 0 || first.Style.Foreground == terminal.IndexedColor(1))
	return bg, marker
}

func (p *terminalDisplayPane) codexHistoryPrompts(rows []terminal.Row, top int) []bool {
	var prompts []bool
	for start := 0; start < len(rows); {
		bg, marked := codexPromptLine(rows[start])
		if bg == 0 {
			start++
			continue
		}
		end := start + 1
		for ; end < len(rows); end++ {
			next, marker := codexPromptLine(rows[end])
			if next != bg {
				break
			}
			marked = marked || marker
		}
		// The marker may be above the viewport in a long prompt, or below
		// it when only the top padding is visible.
		for i := top - 1; !marked && start == 0 && i >= 0; i-- {
			other, marker := codexPromptLine(p.rowAt(i))
			if other != bg {
				break
			}
			marked = marker
		}
		for i := top + end; !marked && end == len(rows) && i < p.historyRows()+len(p.Rows); i++ {
			other, marker := codexPromptLine(p.rowAt(i))
			if other != bg {
				break
			}
			marked = marker
		}
		if marked {
			if prompts == nil {
				prompts = make([]bool, len(rows))
			}
			for i := start; i < end; i++ {
				prompts[i] = true
			}
		}
		start = end
	}
	return prompts
}
