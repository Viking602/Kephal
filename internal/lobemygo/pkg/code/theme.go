package code

import (
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/egoist/mygo/ui/syntax"
	"github.com/lobehub/lobe-mygo/pkg/theme"
)

// Theme returns Lobe's code colors for tk, as lobe-ui's lobe-theme colors them: keywords and
// punctuation in the info color, strings in the success color, types in the warning color,
// functions in geekblue and comments in quaternary text, in italics.
func Theme(tk *theme.Tokens) *editor.Theme {
	ct := &editor.Theme{Background: tk.BgContainer, Text: tk.Text}
	set := func(k syntax.TokenKind, col s.Color) { ct.Tokens[k] = editor.TokenStyle{Color: col} }
	for _, k := range []syntax.TokenKind{syntax.TokenText, syntax.TokenVariable, syntax.TokenEscape} {
		set(k, tk.Text)
	}
	for _, k := range []syntax.TokenKind{syntax.TokenKeyword, syntax.TokenOperator, syntax.TokenPunctuation, syntax.TokenConstant, syntax.TokenHeading} {
		set(k, tk.Info)
	}
	for _, k := range []syntax.TokenKind{syntax.TokenString, syntax.TokenRegexp, syntax.TokenInserted, syntax.TokenCode} {
		set(k, tk.Success)
	}
	for _, k := range []syntax.TokenKind{syntax.TokenProperty, syntax.TokenNumber, syntax.TokenTag, syntax.TokenLink, syntax.TokenDeleted} {
		set(k, tk.Volcano)
	}
	set(syntax.TokenType, tk.Warning)
	set(syntax.TokenFunction, tk.Geekblue)
	set(syntax.TokenAttribute, tk.Purple)
	set(syntax.TokenMeta, tk.TextQuaternary)
	set(syntax.TokenInvalid, tk.Error)
	ct.Tokens[syntax.TokenComment] = editor.TokenStyle{Color: tk.TextQuaternary, Italic: true}
	return ct
}

// Spans highlights src, code in lang, into spans of text colored by ct, its lines joined by
// newline spans; code of a language mygo's syntax package does not know comes as plain text.
func Spans(ct *editor.Theme, lang, src string) []ui.Span {
	var tok syntax.Tokenizer
	if l := syntax.LanguageNamed(lang); l != nil {
		tok = l.Tokenizer
	}
	var spans []ui.Span
	var state uint64
	var toks []syntax.Token
	for i, line := range strings.Split(src, "\n") {
		if i > 0 {
			spans = append(spans, ui.Span{Text: "\n"})
		}
		start := 0
		if tok != nil {
			toks, state = tok.Tokenize(line, state, toks[:0])
			for _, t := range toks {
				end := min(t.End, len(line))
				if end > start {
					sp := ui.Span{Text: line[start:end], Style: s.TextColor(ct.TokenColor(t.Kind))}
					if st := ct.Tokens[t.Kind]; st.Bold && st.Italic {
						sp.Style = s.Of(sp.Style, s.FontWeight(s.Semibold), s.Italic(true))
					} else if st.Bold {
						sp.Style = s.Of(sp.Style, s.FontWeight(s.Semibold))
					} else if st.Italic {
						sp.Style = s.Of(sp.Style, s.Italic(true))
					}
					spans = append(spans, sp)
				}
				start = max(start, end)
			}
		}
		if start < len(line) {
			spans = append(spans, ui.Span{Text: line[start:], Style: s.TextColor(ct.Text)})
		}
	}
	return spans
}

// LanguageName is how a language shows in a code block's header: its name as mygo's syntax
// package knows it, from a name, an alias or an extension ("ts" is "TypeScript"), or "Plaintext".
func LanguageName(lang string) string {
	if l := syntax.LanguageNamed(lang); l != nil {
		return l.Name
	}
	return "Plaintext"
}
