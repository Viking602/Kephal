package domain

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// AgentMention represents an explicit `@<agent>` delegation directive parsed from
// a user prompt (e.g. `@codex`, `@codex:high`, `@codex/gpt-6.2-astra:xhigh`, or
// `@codex(Astra 6.2, high, 只读)`).
type AgentMention struct {
	ID       string      `json:"id,omitempty"`
	Raw      string      `json:"raw"`
	Agent    string      `json:"agent"`
	Model    string      `json:"model,omitempty"`
	Effort   EffortLevel `json:"effort,omitempty"`
	ReadOnly *bool       `json:"read_only,omitempty"`
	Start    int         `json:"start"`
	End      int         `json:"end"`
}

// ResolveAgentMentionAlias maps a canonical agent ID or alias in `@<agent>` to its
// registered runtime ID, or returns "" if the identifier is not a known coding agent.
func ResolveAgentMentionAlias(raw string) string {
	norm := strings.ToLower(strings.TrimSpace(raw))
	switch norm {
	case "":
		return ""
	case "codex", "openai", "chatgpt":
		return "codex"
	case "claude", "claudecode", "claude-code":
		return "claude"
	case "agy", "antigravity":
		return "agy"
	case "pi", "pi-coding-agent":
		return "pi"
	case "dim", "dimcode", "dimagent", "dima":
		return "dim"
	default:
		if IsKnownRuntime(norm) {
			return norm
		}
		return ""
	}
}

// ParseAgentMentionEffort maps English or Chinese thinking-depth tokens from `@`
// mentions to canonical EffortLevel values.
func ParseAgentMentionEffort(raw string) (EffortLevel, bool) {
	norm := strings.ToLower(strings.TrimSpace(raw))
	switch norm {
	case "low", "l", "低", "轻", "浅", "快速":
		return EffortLow, true
	case "medium", "med", "m", "中", "中等", "均衡", "默认深度":
		return EffortMedium, true
	case "high", "h", "高", "深", "深度":
		return EffortHigh, true
	case "xhigh", "xh", "extra-high", "extra_high", "extrahigh", "超高", "极高", "超深":
		return EffortXHigh, true
	case "max", "最大", "最高":
		return EffortMax, true
	case "ultra", "u", "极致", "超级":
		return EffortUltra, true
	default:
		return EffortDefault, false
	}
}

func parseAgentMentionReadOnly(raw string) (bool, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "readonly", "read-only", "read_only", "ro", "只读", "review":
		return true, true
	case "write", "rw", "edit", "可写", "修改":
		return false, true
	default:
		return false, false
	}
}

func isASCIIAlnumRune(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')
}

func isAgentMentionIdentByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-'
}

// IsValidAgentMentionBoundary checks whether the rune immediately preceding `@`
// allows treating `@` as an inline agent mention (e.g. rejects emails or `npm:@...`
// while allowing whitespace, opening brackets/quotes, and CJK text).
func IsValidAgentMentionBoundary(text string, atIndex int) bool {
	if atIndex <= 0 {
		return true
	}
	prev, _ := utf8.DecodeLastRuneInString(text[:atIndex])
	if prev == utf8.RuneError {
		return false
	}
	if isASCIIAlnumRune(prev) {
		return false
	}
	switch prev {
	case '.', '_', '-', '/', ':':
		return false
	}
	return true
}

func isAgentMentionStopPunct(r rune) bool {
	switch r {
	case ',', ';', ')', ']', '}', '>', '"', '\'', '`',
		'，', '。', '、', '；', '！', '？',
		'（', '）', '【', '】', '《', '》',
		'「', '」', '『', '』', '：',
		'“', '”', '‘', '’':
		return true
	default:
		return false
	}
}

func fenceOpenerAt(text string, idx int) (fenceChar byte, fenceLen int, lineEnd int, ok bool) {
	if idx > 0 && text[idx-1] != '\n' {
		return 0, 0, 0, false
	}
	pos := idx
	spaces := 0
	for pos < len(text) && (text[pos] == ' ' || text[pos] == '\t') && spaces < 3 {
		pos++
		spaces++
	}
	if pos+3 > len(text) {
		return 0, 0, 0, false
	}
	ch := text[pos]
	if ch != '`' && ch != '~' {
		return 0, 0, 0, false
	}
	n := 0
	for pos+n < len(text) && text[pos+n] == ch {
		n++
	}
	if n < 3 {
		return 0, 0, 0, false
	}
	end := pos + n
	for end < len(text) && text[end] != '\n' {
		if ch == '`' && text[end] == '`' {
			return 0, 0, 0, false
		}
		end++
	}
	if end < len(text) && text[end] == '\n' {
		end++
	}
	return ch, n, end, true
}

func skipFencedCodeBlock(text string, start int, fenceChar byte, fenceLen int) int {
	pos := start
	for pos < len(text) {
		lineStart := pos
		for lineStart < len(text) && (text[lineStart] == ' ' || text[lineStart] == '\t') {
			lineStart++
		}
		n := 0
		for lineStart+n < len(text) && text[lineStart+n] == fenceChar {
			n++
		}
		if n >= fenceLen {
			rest := lineStart + n
			onlySpace := true
			for rest < len(text) && text[rest] != '\n' {
				if text[rest] != ' ' && text[rest] != '\t' && text[rest] != '\r' {
					onlySpace = false
					break
				}
				rest++
			}
			if onlySpace {
				if rest < len(text) && text[rest] == '\n' {
					rest++
				}
				return rest
			}
		}
		nl := strings.IndexByte(text[pos:], '\n')
		if nl < 0 {
			return len(text)
		}
		pos += nl + 1
	}
	return len(text)
}

func skipInlineCodeSpan(text string, start int) (next int, matched bool) {
	ticks := 0
	for start+ticks < len(text) && text[start+ticks] == '`' {
		ticks++
	}
	if ticks == 0 {
		return start, false
	}
	pos := start + ticks
	for pos < len(text) {
		if text[pos] == '\n' {
			// Stop at blank line (paragraph break) so an unclosed backtick does not eat the rest of the prompt.
			j := pos + 1
			for j < len(text) && (text[j] == ' ' || text[j] == '\t' || text[j] == '\r') {
				j++
			}
			if j < len(text) && text[j] == '\n' {
				return start + ticks, false
			}
		}
		if text[pos] != '`' {
			pos++
			continue
		}
		run := 0
		for pos+run < len(text) && text[pos+run] == '`' {
			run++
		}
		if run == ticks {
			return pos + run, true
		}
		pos += run
	}
	return start + ticks, false
}

// ParseAgentMentions extracts explicit `@<agent>` delegation mentions from text,
// skipping literal mentions inside fenced code blocks or inline backtick spans.
func ParseAgentMentions(text string) []AgentMention {
	var mentions []AgentMention
	for i := 0; i < len(text); i++ {
		if fc, fl, afterLine, ok := fenceOpenerAt(text, i); ok {
			i = skipFencedCodeBlock(text, afterLine, fc, fl) - 1
			continue
		}
		if text[i] == '`' {
			next, matched := skipInlineCodeSpan(text, i)
			if matched {
				i = next - 1
				continue
			}
			i = next - 1
			continue
		}
		if text[i] != '@' {
			continue
		}
		if !IsValidAgentMentionBoundary(text, i) {
			continue
		}
		idEnd := i + 1
		for idEnd < len(text) && isAgentMentionIdentByte(text[idEnd]) {
			idEnd++
		}
		if idEnd == i+1 {
			continue
		}
		agentID := ResolveAgentMentionAlias(text[i+1 : idEnd])
		if agentID == "" {
			continue
		}

		mention := AgentMention{
			Agent: agentID,
			Start: i,
		}
		pos := idEnd

		if pos < len(text) && (strings.HasPrefix(text[pos:], "(") || strings.HasPrefix(text[pos:], "（")) {
			_, openLen := utf8.DecodeRuneInString(text[pos:])
			openEnd := pos + openLen
			closeEnd := -1
			closeStart := -1
			for rel, r := range text[openEnd:] {
				if rel > 120 || r == '\n' || r == '\r' {
					break
				}
				if r == ')' || r == '）' {
					closeStart = openEnd + rel
					closeEnd = closeStart + utf8.RuneLen(r)
					break
				}
			}
			if closeEnd > 0 {
				inner := text[openEnd:closeStart]
				parts := strings.FieldsFunc(inner, func(r rune) bool {
					return r == ',' || r == '，' || r == ';' || r == '；' || r == '|'
				})
				for _, rawPart := range parts {
					part := strings.TrimSpace(rawPart)
					if part == "" {
						continue
					}
					if eff, ok := ParseAgentMentionEffort(part); ok && mention.Effort == "" {
						mention.Effort = eff
					} else if ro, ok := parseAgentMentionReadOnly(part); ok && mention.ReadOnly == nil {
						v := ro
						mention.ReadOnly = &v
					} else if mention.Model == "" {
						mention.Model = part
					}
				}
				pos = closeEnd
			}
		} else if pos < len(text) && text[pos] == '/' {
			tokEnd := pos + 1
			for tokEnd < len(text) {
				r, size := utf8.DecodeRuneInString(text[tokEnd:])
				if unicode.IsSpace(r) || isAgentMentionStopPunct(r) {
					break
				}
				tokEnd += size
			}
			if rawSpec := strings.TrimRight(text[pos+1:tokEnd], ".,;:"); rawSpec != "" {
				pos = pos + 1 + len(rawSpec)
				if colon := strings.LastIndexByte(rawSpec, ':'); colon > 0 {
					if eff, ok := ParseAgentMentionEffort(rawSpec[colon+1:]); ok {
						mention.Model = strings.TrimSpace(rawSpec[:colon])
						mention.Effort = eff
					} else {
						mention.Model = rawSpec
					}
				} else {
					mention.Model = rawSpec
				}
			}
		} else if pos < len(text) && text[pos] == ':' {
			tokEnd := pos + 1
			for tokEnd < len(text) {
				r, size := utf8.DecodeRuneInString(text[tokEnd:])
				if unicode.IsSpace(r) || isAgentMentionStopPunct(r) {
					break
				}
				tokEnd += size
			}
			if rawEff := strings.TrimRight(text[pos+1:tokEnd], ".,;:"); rawEff != "" {
				if eff, ok := ParseAgentMentionEffort(rawEff); ok {
					mention.Effort = eff
					pos = pos + 1 + len(rawEff)
				}
			}
		}

		mention.End = pos
		mention.Raw = text[i:pos]
		mentions = append(mentions, mention)
		i = pos - 1
	}
	return mentions
}

// StripAgentMention removes m cleanly from text without leaving double spaces.
func StripAgentMention(text string, m AgentMention) string {
	if m.Start < 0 || m.End > len(text) || m.Start > m.End {
		return text
	}
	if m.Raw != "" && text[m.Start:m.End] != m.Raw {
		return text
	}
	before := text[:m.Start]
	after := text[m.End:]
	var combined string
	if before != "" && after != "" && strings.HasSuffix(before, " ") && strings.HasPrefix(after, " ") {
		combined = before + after[1:]
	} else {
		combined = before + after
	}
	if strings.TrimSpace(combined) == "" {
		return ""
	}
	if before == "" {
		return strings.TrimLeft(combined, " \t")
	}
	if strings.TrimSpace(after) == "" {
		return strings.TrimRight(combined, " \t")
	}
	return combined
}
