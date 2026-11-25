package ui

import (
	"net/url"
	"path"
	"strings"
	"unicode/utf8"
)

// normalizeMarkdownDirectives rewrites proprietary agent Markdown directives
// (such as OpenAI Codex's `:codex-file-citation{path="..." artifact_kind="workbook" purpose="output"}`)
// into standard clickable GFM links while leaving fenced code blocks, inline code spans,
// and escaped `\:...` sequences completely untouched.
func normalizeMarkdownDirectives(src string) string {
	if !strings.Contains(src, ":codex-") && !strings.Contains(src, ":file-citation") &&
		!strings.Contains(src, ":Codex-") && !strings.Contains(src, ":File-Citation") {
		return src
	}

	var out strings.Builder
	copied := 0

	var (
		inFence   bool
		fenceChar byte
		fenceLen  int
	)

	pos := 0
	for pos < len(src) {
		ls := pos
		nl := strings.IndexByte(src[pos:], '\n')
		var le, nextPos int
		if nl >= 0 {
			le = pos + nl
			nextPos = le + 1
		} else {
			le = len(src)
			nextPos = len(src)
		}
		lineNoCR := strings.TrimSuffix(src[ls:le], "\r")
		trim := strings.TrimLeft(lineNoCR, " \t")
		indent := len(lineNoCR) - len(trim)

		if inFence {
			if indent <= 3 && len(trim) > 0 && trim[0] == fenceChar {
				run := countLeadingByte(trim, fenceChar)
				if run >= fenceLen && strings.Trim(trim[run:], " \t") == "" {
					inFence = false
				}
			}
			pos = nextPos
			continue
		}

		if indent <= 3 && len(trim) > 0 && (trim[0] == '`' || trim[0] == '~') {
			ch := trim[0]
			run := countLeadingByte(trim, ch)
			if run >= 3 && (ch == '~' || !strings.Contains(trim[run:], "`")) {
				inFence = true
				fenceChar = ch
				fenceLen = run
				pos = nextPos
				continue
			}
		}

		// Scan this line for inline code spans and directives (directives may span multiple lines).
		i := ls
		jumpedPastLine := false
		for i < le {
			c := src[i]
			if c == '\\' {
				i += 2
				continue
			}
			if c == '`' {
				n := countLeadingByte(src[i:le], '`')
				if _, closeEnd := findClosingBackticks(src, i+n, le, n); closeEnd > 0 {
					i = closeEnd
					continue
				}
				i += n
				continue
			}
			if c == ':' {
				if repl, end, ok := matchCompleteMarkdownDirective(src, ls, i); ok {
					out.WriteString(src[copied:i])
					out.WriteString(repl)
					copied = end
					i = end
					if end > le {
						// Multi-line directive crossed past this line's newline; continue scanning
						// from the exact byte after `}` (or closing `:::`).
						pos = end
						jumpedPastLine = true
						break
					}
					continue
				}
			}
			_, sz := utf8.DecodeRuneInString(src[i:le])
			if sz <= 0 {
				sz = 1
			}
			i += sz
		}
		if !jumpedPastLine {
			pos = nextPos
		}
	}

	if copied == 0 {
		return src
	}
	out.WriteString(src[copied:])
	return out.String()
}

func canStartMarkdownDirective(src string, ls, pos int) bool {
	if pos >= len(src) || src[pos] != ':' {
		return false
	}
	if pos > ls {
		prev := src[pos-1]
		if prev == ':' || prev == '/' || prev == '\\' {
			return false
		}
		if isStreamASCIIWordByte(lastRuneBefore(src, ls, pos)) {
			return false
		}
	}
	return true
}

func isDirectiveNameChar(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
}

func isRecognizedDirectiveName(name string) bool {
	lower := strings.ToLower(name)
	return strings.HasPrefix(lower, "codex-") || lower == "file-citation"
}

// isPartialDirectivePrefix reports whether a streaming tail starting at `:` could still
// grow into a recognized directive opener (`:codex-...` / `::codex-...` / `:file-citation`).
func isPartialDirectivePrefix(src string, ls, pos, limit int) bool {
	if !canStartMarkdownDirective(src, ls, pos) {
		return false
	}
	rem := src[pos:limit]
	colons := countLeadingByte(rem, ':')
	if colons < 1 || colons > 3 {
		return false
	}
	afterColons := rem[colons:]
	if afterColons == "" {
		// Hold bare `:` only after start-of-line or whitespace (or `::`/`:::`), never after CJK prose like "如下:".
		return colons >= 2 || pos == ls || isASCIISpace(src[pos-1])
	}
	// Extract the directive name prefix so far.
	nameEnd := 0
	for nameEnd < len(afterColons) && isDirectiveNameChar(afterColons[nameEnd]) {
		nameEnd++
	}
	name := strings.ToLower(afterColons[:nameEnd])
	if nameEnd == len(afterColons) {
		if strings.HasPrefix("codex-", name) || strings.HasPrefix("file-citation", name) || isRecognizedDirectiveName(name) {
			return true
		}
		return false
	}
	if !isRecognizedDirectiveName(name) {
		return false
	}
	// After a recognized directive name, hold while streaming optional `[label]` or `{attrs...` until closed.
	rest := afterColons[nameEnd:]
	if rest[0] != '[' && rest[0] != '{' {
		return false
	}
	if rest[0] == '[' {
		rb := findMatchingRightBracket(src, pos+colons+nameEnd, limit)
		if rb < 0 {
			return limit-pos <= 256
		}
		next := rb + 1
		if next >= limit {
			return limit-pos <= 256
		}
		if src[next] != '{' {
			return false
		}
		if _, ok := findDirectiveAttrClose(src, next, limit); !ok {
			return limit-pos <= 2048
		}
		return false
	}
	if _, ok := findDirectiveAttrClose(src, pos+colons+nameEnd, limit); !ok {
		return limit-pos <= 2048
	}
	return false
}

// findDirectiveAttrClose finds the matching `}` for a `{` at bracePos, respecting
// quoted attribute values `"..."` and `'...'`.
func findDirectiveAttrClose(src string, bracePos, limit int) (int, bool) {
	if bracePos >= limit || src[bracePos] != '{' {
		return -1, false
	}
	var quote byte
	depth := 0
	for i := bracePos; i < limit && i-bracePos <= 2048; i++ {
		c := src[i]
		if quote != 0 {
			if c == '\\' && i+1 < limit && (src[i+1] == quote || src[i+1] == '\\') {
				i++
				continue
			}
			if c == quote {
				quote = 0
			}
			continue
		}
		switch c {
		case '"', '\'':
			quote = c
		case '{':
			depth++
		case '}':
			depth--
			if depth == 0 {
				return i, true
			}
		}
	}
	return -1, false
}

// matchCompleteMarkdownDirective parses a complete recognized directive starting at pos
// (`:codex-...[opt]{...}`, `::codex-...{...}`, `:::codex-...{...}\n...\n:::`, or `:file-citation{...}`)
// and returns its clean Markdown replacement and exclusive end offset.
func matchCompleteMarkdownDirective(src string, ls, pos int) (replacement string, end int, ok bool) {
	if !canStartMarkdownDirective(src, ls, pos) {
		return "", 0, false
	}
	colons := countLeadingByte(src[pos:], ':')
	if colons < 1 || colons > 3 {
		return "", 0, false
	}
	i := pos + colons
	nameStart := i
	for i < len(src) && isDirectiveNameChar(src[i]) {
		i++
	}
	if i == nameStart {
		return "", 0, false
	}
	name := src[nameStart:i]
	if !isRecognizedDirectiveName(name) {
		return "", 0, false
	}

	bracketLabel := ""
	if i < len(src) && src[i] == '[' {
		lineEnd := len(src)
		if nl := strings.IndexByte(src[i:], '\n'); nl >= 0 {
			lineEnd = i + nl
		}
		rb := findMatchingRightBracket(src, i, lineEnd)
		if rb < 0 {
			return "", 0, false
		}
		bracketLabel = strings.TrimSpace(src[i+1 : rb])
		i = rb + 1
	}

	if i >= len(src) || src[i] != '{' {
		return "", 0, false
	}
	closeBrace, closed := findDirectiveAttrClose(src, i, len(src))
	if !closed {
		return "", 0, false
	}
	attrs := parseDirectiveAttrs(src[i+1 : closeBrace])
	end = closeBrace + 1

	// Support fenced container directives `:::codex-file-citation{...}\noptional body\n:::`.
	if colons == 3 {
		if body, containerEnd, okBody := consumeContainerDirectiveBody(src, end); okBody {
			if bracketLabel == "" && body != "" {
				bracketLabel = body
			}
			end = containerEnd
		}
	}

	repl, rendered := formatMarkdownDirective(name, bracketLabel, attrs)
	if !rendered {
		return "", 0, false
	}
	return repl, end, true
}

func consumeContainerDirectiveBody(src string, afterBrace int) (body string, end int, ok bool) {
	p := afterBrace
	for p < len(src) && (src[p] == ' ' || src[p] == '\t' || src[p] == '\r') {
		p++
	}
	if p >= len(src) || src[p] != '\n' {
		return "", 0, false
	}
	p++
	bodyStart := p
	for p < len(src) && p-bodyStart <= 1024 {
		nl := strings.IndexByte(src[p:], '\n')
		le := len(src)
		next := len(src)
		if nl >= 0 {
			le = p + nl
			next = le + 1
		}
		trim := strings.TrimSpace(strings.TrimSuffix(src[p:le], "\r"))
		if strings.HasPrefix(trim, ":::") && strings.Trim(trim, ":") == "" {
			return strings.TrimSpace(src[bodyStart:p]), le, true
		}
		p = next
	}
	return "", 0, false
}

// parseDirectiveAttrs parses key="value", key='value', or key=value pairs inside `{...}`.
func parseDirectiveAttrs(raw string) map[string]string {
	attrs := make(map[string]string, 4)
	i := 0
	n := len(raw)
	for i < n {
		for i < n && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\n' || raw[i] == '\r' || raw[i] == ',') {
			i++
		}
		if i >= n {
			break
		}
		keyStart := i
		for i < n && raw[i] != '=' && raw[i] != ' ' && raw[i] != '\t' && raw[i] != '\n' && raw[i] != '\r' {
			i++
		}
		key := strings.ToLower(strings.TrimSpace(raw[keyStart:i]))
		for i < n && (raw[i] == ' ' || raw[i] == '\t') {
			i++
		}
		if i >= n || raw[i] != '=' {
			if key != "" {
				attrs[key] = "true"
			}
			continue
		}
		i++ // skip '='
		for i < n && (raw[i] == ' ' || raw[i] == '\t') {
			i++
		}
		if i >= n {
			break
		}
		var val string
		if raw[i] == '"' || raw[i] == '\'' {
			q := raw[i]
			i++
			var sb strings.Builder
			for i < n {
				c := raw[i]
				// Preserve Windows path backslashes (`C:\Users\...`), only unescape matching quote or `\\`.
				if c == '\\' && i+1 < n && (raw[i+1] == q || raw[i+1] == '\\') {
					sb.WriteByte(raw[i+1])
					i += 2
					continue
				}
				if c == q {
					i++
					break
				}
				sb.WriteByte(c)
				i++
			}
			val = sb.String()
		} else {
			valStart := i
			for i < n && raw[i] != ' ' && raw[i] != '\t' && raw[i] != '\n' && raw[i] != '\r' {
				i++
			}
			val = raw[valStart:i]
		}
		if key != "" {
			attrs[key] = strings.TrimSpace(val)
		}
	}
	return attrs
}

func firstNonEmptyAttr(attrs map[string]string, keys ...string) string {
	for _, k := range keys {
		if v := strings.TrimSpace(attrs[k]); v != "" {
			return v
		}
	}
	return ""
}

func formatMarkdownDirective(name, bracketLabel string, attrs map[string]string) (string, bool) {
	target := firstNonEmptyAttr(attrs, "path", "file", "file_path", "filepath", "url", "href")
	if target == "" {
		// Unknown Codex metadata directive without a path/url: gracefully show readable label
		// instead of leaking raw `:codex-...{...}` syntax into prose.
		if fallback := firstNonEmptyAttr(attrs, "label", "title", "name", "text"); fallback != "" {
			return fallback, true
		}
		if bracketLabel != "" {
			return bracketLabel, true
		}
		if cmd := firstNonEmptyAttr(attrs, "command", "cmd"); cmd != "" {
			return "`" + strings.ReplaceAll(cmd, "`", "'") + "`", true
		}
		return "", false
	}

	lineSpec, lineFrag := directiveLineSpec(attrs)
	label := bracketLabel
	if label == "" {
		label = firstNonEmptyAttr(attrs, "label", "title", "name")
	}
	if label == "" {
		label = directiveDisplayFilename(target)
	}
	if lineSpec != "" && !strings.Contains(label, ":"+lineSpec) && !strings.Contains(label, "#L"+lineSpec) {
		label += ":" + lineSpec
	}
	if sheet := firstNonEmptyAttr(attrs, "sheet_name", "sheet"); sheet != "" && !strings.Contains(label, sheet) {
		label += " · " + sheet
	}
	if slide := firstNonEmptyAttr(attrs, "slide_number", "slide"); slide != "" {
		label += " · Slide " + slide
	} else if page := firstNonEmptyAttr(attrs, "page_number", "page"); page != "" {
		label += " · p." + page
	}

	dest := formatDirectiveLinkDest(target, lineFrag)
	if dest == "" {
		return label, true
	}
	return "[" + escapeMarkdownLinkLabel(label) + "](" + dest + ")", true
}

func directiveLineSpec(attrs map[string]string) (display, frag string) {
	if line := firstNonEmptyAttr(attrs, "line", "line_number"); line != "" {
		return line, "L" + strings.TrimPrefix(strings.TrimPrefix(line, "L"), "l")
	}
	if lines := firstNonEmptyAttr(attrs, "lines", "line_range"); lines != "" {
		clean := strings.TrimPrefix(strings.TrimPrefix(lines, "L"), "l")
		return clean, "L" + clean
	}
	start := firstNonEmptyAttr(attrs, "start_line", "line_start")
	end := firstNonEmptyAttr(attrs, "end_line", "line_end")
	if start != "" {
		if end != "" && end != start {
			return start + "-" + end, "L" + start + "-L" + end
		}
		return start, "L" + start
	}
	return "", ""
}

func directiveDisplayFilename(target string) string {
	t := strings.TrimSpace(target)
	lower := strings.ToLower(t)
	if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") {
		if u, err := url.Parse(t); err == nil {
			if base := path.Base(u.Path); base != "" && base != "/" && base != "." {
				return base
			}
			if u.Host != "" {
				return u.Host
			}
		}
		return t
	}
	if parsed, ok := parseFileLinkDest(t); ok {
		t = parsed.Path
	}
	slash := strings.ReplaceAll(t, `\`, `/`)
	base := path.Base(strings.TrimRight(slash, "/"))
	if base != "" && base != "." && base != "/" {
		return base
	}
	return t
}

func isWindowsAbsPath(p string) bool {
	return len(p) >= 3 && isASCIIAlpha(p[0]) && p[1] == ':' && (p[2] == '\\' || p[2] == '/')
}

func formatDirectiveLinkDest(target, lineFrag string) string {
	t := strings.TrimSpace(target)
	if t == "" {
		return ""
	}
	lower := strings.ToLower(t)
	var dest string
	switch {
	case strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://"):
		dest = strings.ReplaceAll(t, " ", "%20")
	case strings.HasPrefix(lower, "file://"):
		if u, err := url.Parse(t); err == nil {
			if u.Fragment == "" && lineFrag != "" {
				u.Fragment = lineFrag
			}
			dest = u.String()
		} else {
			dest = strings.ReplaceAll(t, " ", "%20")
		}
	case isWindowsAbsPath(t):
		slash := "/" + strings.ReplaceAll(t, `\`, `/`)
		dest = (&url.URL{Scheme: "file", Path: slash, Fragment: lineFrag}).String()
	case strings.HasPrefix(t, "/"):
		dest = (&url.URL{Scheme: "file", Path: t, Fragment: lineFrag}).String()
	default:
		slash := strings.ReplaceAll(t, `\`, `/`)
		dest = (&url.URL{Path: slash, Fragment: lineFrag}).String()
	}
	// Escape parentheses so CommonMark links never terminate early on filenames like "report (final).xlsx".
	dest = strings.ReplaceAll(dest, "(", "%28")
	dest = strings.ReplaceAll(dest, ")", "%29")
	return dest
}

func escapeMarkdownLinkLabel(s string) string {
	s = strings.ReplaceAll(s, `\`, `\\`)
	s = strings.ReplaceAll(s, "[", `\[`)
	s = strings.ReplaceAll(s, "]", `\]`)
	return s
}
