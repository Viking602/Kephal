package ui

import (
	"strings"
	"unicode/utf8"
)

// Syntax-aware streaming boundaries for Markdown.
//
// Why this exists:
//   - mygo's streaming parser only heals the very last block (`d.tail`). For a GFM table row
//     with N columns, `addCells` always appends N TableCell blocks so `d.tail` points at the
//     trailing empty cell instead of the cell currently being streamed. As a result, a link
//     like `[breathing_trace.go](file:///C:/.../breathing_trace` inside column 1 renders as
//     multi-line raw Markdown, blows up column width and row height, and then snaps down to a
//     single-line iconed link once `)` arrives.
//   - Even in normal paragraphs, mygo's healer does not trim opening `*`/`**` right after CJK
//     characters (no preceding space), does not hide half-written closing `**bold*`, flashes
//     literal `[label]` right before `(url)` arrives, hides file icons on pending links, and
//     flashes raw heading/code-fence/setext-underline markers.
//   - Independently, slicing raw Markdown at a fixed byte rate makes the pacer stall invisibly
//     while crawling through 120-byte `file:///` destinations.
//
// Solution:
//   Scan `src` into block- and inline-level atomic spans + a safe streaming tail limit.
//   1. `safeMarkdownStreamEnd(src, active)` returns the longest safe prefix of `src` while
//      `active == true` (holding back unclosed links/images, incomplete table rows/headers,
//      incomplete fences/headings/list-markers, dangling emphasis/backtick/HTML openers, and
//      half-written multi-char closers). When `active == false`, it returns `len(src)`.
//   2. `snapMarkdownStreamBoundary(src, cur, next, limit)` snaps a pacer offset `next`
//      (`cur < next <= limit`) forward so it never stops inside an atomic Markdown construct
//      within `src[:limit]`, and returns the visual byte cost (excluding hidden URLs and
//      syntax markers) so pacing speed stays steady across file links and table rows.
//
// Because the output is always a monotonic prefix `src[:shown]` (never mutating bytes),
// mygo's incremental parser and per-span ink fade marks remain 100% intact.

type mdStreamSpan struct {
	start  int
	end    int
	visual int // approximate rendered byte weight (<= end-start)
}

type mdStreamPlan struct {
	safeEnd int
	spans   []mdStreamSpan // non-overlapping, sorted by start, all <= safeEnd
}

// safeMarkdownStreamEnd returns the longest prefix of src safe to render while streaming.
// Once active is false (the turn has finished), the entire src is always released.
func safeMarkdownStreamEnd(src string, active bool) int {
	if !active || src == "" {
		return len(src)
	}
	return analyzeMarkdownStream(src, true).safeEnd
}

// snapMarkdownStreamBoundary advances next (cur < next <= limit) to a clean UTF-8,
// ASCII-word, and Markdown-syntax boundary within src[:limit], returning both the new
// byte offset and the visual byte cost for smooth pacing.
func snapMarkdownStreamBoundary(src string, cur, next, limit int) (int, int) {
	if limit > len(src) {
		limit = len(src)
	}
	if next >= limit {
		next = limit
	}
	if next <= cur {
		return cur, 0
	}
	plan := analyzeMarkdownStream(src[:limit], false)
	snapped := snapStreamBoundary(src, next, limit)
	for _, sp := range plan.spans {
		if sp.end <= cur {
			continue
		}
		if sp.start >= snapped {
			break
		}
		// If snapped lands strictly inside an atomic span (or right at its start when
		// advancing into it), snap all the way to the end of that span.
		if snapped > sp.start && snapped < sp.end {
			snapped = sp.end
		}
	}
	if snapped > limit {
		snapped = limit
	}
	vis := visualCostRange(cur, snapped, plan.spans)
	return snapped, vis
}

func visualCostRange(cur, end int, spans []mdStreamSpan) int {
	if end <= cur {
		return 0
	}
	raw := end - cur
	saved := 0
	for _, sp := range spans {
		if sp.end <= cur {
			continue
		}
		if sp.start >= end {
			break
		}
		// Overlap of [cur, end) with [sp.start, sp.end).
		lo := max(cur, sp.start)
		hi := min(end, sp.end)
		if hi > lo && sp.end > sp.start {
			spanLen := sp.end - sp.start
			if sp.visual < spanLen {
				// Scale proportionally if partially overlapped (rare; normally full span).
				overhead := spanLen - sp.visual
				saved += overhead * (hi - lo) / spanLen
			}
		}
	}
	vis := raw - saved
	if vis < 1 {
		vis = 1
	}
	return vis
}

// analyzeMarkdownStream walks src line-by-line (handling fenced code blocks, tables,
// block prefixes, and inline constructs) to produce atomic spans and safeEnd.
func analyzeMarkdownStream(src string, streaming bool) mdStreamPlan {
	plan := mdStreamPlan{safeEnd: len(src)}
	if src == "" {
		return plan
	}

	var (
		inFence         bool
		fenceIsMermaid  bool
		fenceChar       byte
		fenceLen        int
		inTable         bool
		tableCols       int
		hasPipeHeader   bool
		pipeHeaderStart int
		pipeHeaderCols  int
		prevWasProse    bool
	)

	addSpan := func(start, end, visual int) {
		if end <= start {
			return
		}
		if visual < 1 {
			visual = 1
		}
		if visual > end-start {
			visual = end - start
		}
		// Coalesce or drop if overlapping a previous span.
		if n := len(plan.spans); n > 0 {
			last := &plan.spans[n-1]
			if start < last.end {
				if end > last.end {
					last.visual += visual
					last.end = end
					if last.visual > last.end-last.start {
						last.visual = last.end - last.start
					}
				}
				return
			}
		}
		plan.spans = append(plan.spans, mdStreamSpan{start: start, end: end, visual: visual})
	}

	holdAt := func(off int) mdStreamPlan {
		if off < 0 {
			off = 0
		}
		if off < plan.safeEnd {
			plan.safeEnd = off
		}
		// Trim any spans that cross past safeEnd.
		keep := plan.spans[:0]
		for _, sp := range plan.spans {
			if sp.end <= plan.safeEnd {
				keep = append(keep, sp)
			}
		}
		plan.spans = keep
		return plan
	}

	pos := 0
	for pos < len(src) {
		ls := pos
		nl := strings.IndexByte(src[pos:], '\n')
		hasNL := nl >= 0
		var le, nextPos int
		if hasNL {
			le = pos + nl
			nextPos = le + 1
		} else {
			le = len(src)
			nextPos = len(src)
		}
		line := src[ls:le]
		lineNoCR := strings.TrimSuffix(line, "\r")
		trim := strings.TrimLeft(lineNoCR, " \t")
		indent := len(lineNoCR) - len(trim)

		// 1. Inside a fenced code block: only watch for the closing fence.
		if inFence {
			if indent <= 3 && len(trim) > 0 && trim[0] == fenceChar {
				run := countLeadingByte(trim, fenceChar)
				rest := strings.Trim(trim[run:], " \t")
				if rest == "" {
					if run >= fenceLen {
						if hasNL {
							addSpan(ls, nextPos, 1)
							inFence = false
							fenceIsMermaid = false
							prevWasProse = false
							pos = nextPos
							continue
						}
						if streaming {
							return holdAt(ls)
						}
						addSpan(ls, nextPos, 1)
						inFence = false
						fenceIsMermaid = false
						pos = nextPos
						continue
					}
					if !hasNL && streaming {
						// Partial closing fence like "`" or "``" at the very end.
						return holdAt(ls)
					}
				}
			}
			if fenceIsMermaid {
				if !hasNL && streaming && len(lineNoCR) <= 1024 {
					// Hold half-typed Mermaid line until newline so the live diagram
					// advances cleanly statement-by-statement instead of stalling mid-token.
					return holdAt(ls)
				}
				vis := len(trim)
				if vis < 1 {
					vis = 1
				} else if vis > 24 {
					vis = 24
				}
				addSpan(ls, nextPos, vis)
			}
			pos = nextPos
			continue
		}

		// 2. If the previous line looked like a table header, check if THIS line is its delimiter.
		if hasPipeHeader {
			if isTableDelimiterRow(trim, pipeHeaderCols) {
				if hasNL || !streaming || isCompleteTableDelimiterRow(trim, pipeHeaderCols) {
					inTable = true
					tableCols = pipeHeaderCols
					hasPipeHeader = false
					prevWasProse = false
					// Reveal header + delimiter atomically so the header never flashes as plain pipe text.
					hdrVis := visibleTableRowBytes(src[pipeHeaderStart:ls])
					addSpan(pipeHeaderStart, nextPos, hdrVis)
					pos = nextPos
					continue
				}
				// Delimiter row is still streaming (e.g. "| --- | ---" without final "|").
				return holdAt(pipeHeaderStart)
			}
			if !hasNL && streaming && looksLikePartialTableDelimiter(trim) {
				return holdAt(pipeHeaderStart)
			}
			// Not a table after all: scan the buffered header line as normal prose.
			hasPipeHeader = false
			scanInlineLine(src, pipeHeaderStart, ls, false, false, addSpan)
			prevWasProse = true
		}

		// 3. Inside a confirmed GFM table.
		if inTable {
			if trim == "" || !strings.Contains(trim, "|") {
				inTable = false
				// Fall through to handle this non-table line normally.
			} else {
				if hasNL || !streaming {
					vis := visibleTableRowBytes(lineNoCR)
					addSpan(ls, nextPos, vis)
					pos = nextPos
					continue
				}
				// Streaming last table row without \n: release only if it is already a complete
				// outer-pipe row with all columns and balanced inline syntax (handles TrimRight).
				if isCompletePipeTableRow(trim, tableCols) {
					vis := visibleTableRowBytes(lineNoCR)
					addSpan(ls, nextPos, vis)
					pos = nextPos
					continue
				}
				// Safety valve: don't hold an absurdly huge unterminated line forever.
				if len(lineNoCR) <= 4096 {
					return holdAt(ls)
				}
			}
		}

		// 4. Blank line.
		if trim == "" {
			prevWasProse = false
			pos = nextPos
			continue
		}

		// 5. Opening code fence (``` or ~~~).
		if indent <= 3 && (trim[0] == '`' || trim[0] == '~') {
			ch := trim[0]
			run := countLeadingByte(trim, ch)
			if run >= 3 && (ch == '~' || !strings.Contains(trim[run:], "`")) {
				if !hasNL && streaming {
					// Info string (e.g. ```go) not terminated by \n yet.
					return holdAt(ls)
				}
				addSpan(ls, nextPos, 4)
				inFence = true
				info := strings.TrimSpace(trim[run:])
				lang, _, _ := strings.Cut(info, " ")
				fenceIsMermaid = strings.EqualFold(lang, "mermaid")
				fenceChar = ch
				fenceLen = run
				prevWasProse = false
				pos = nextPos
				continue
			}
			if !hasNL && streaming && run <= 2 && strings.Trim(trim[run:], " \t") == "" {
				// Could still become ``` or ~~~ (or inline code / strikethrough).
				return holdAt(ls)
			}
		}

		// 6. Potential table header line (starts with `|`, or has `|` followed on next line by delimiter).
		if indent <= 3 && strings.Contains(trim, "|") {
			cols := countTableCells(trim)
			startsWithPipe := trim[0] == '|'
			if cols >= 1 && startsWithPipe {
				if !hasNL && streaming {
					if len(lineNoCR) <= 512 {
						return holdAt(ls)
					}
				} else if hasNL {
					if nextPos == len(src) && streaming {
						// Header line just finished with \n; wait for delimiter row.
						return holdAt(ls)
					}
					// Defer decision until we inspect the next line.
					hasPipeHeader = true
					pipeHeaderStart = ls
					pipeHeaderCols = cols
					pos = nextPos
					continue
				}
			} else if cols >= 2 && hasNL {
				// Pipe-without-outer-borders header (e.g. "Col1 | Col2\n--- | ---"): peek next line.
				nextNL := strings.IndexByte(src[nextPos:], '\n')
				var nextLine string
				if nextNL >= 0 {
					nextLine = src[nextPos : nextPos+nextNL]
				} else {
					nextLine = src[nextPos:]
				}
				nextTrim := strings.TrimLeft(strings.TrimSuffix(nextLine, "\r"), " \t")
				if isTableDelimiterRow(nextTrim, cols) || (nextNL < 0 && streaming && looksLikePartialTableDelimiter(nextTrim)) {
					hasPipeHeader = true
					pipeHeaderStart = ls
					pipeHeaderCols = cols
					pos = nextPos
					continue
				}
			}
		}

		// 7. Ambiguous block-start lines while streaming (setext underlines, HRs, bare list/heading/quote markers).
		if indent <= 3 {
			// Bare `-`, `=`, `*`, `_` lines (may be HR, list marker, emphasis, or Setext heading underline!).
			if isBareRuleOrMarkerLine(trim, prevWasProse) {
				if !hasNL && streaming {
					return holdAt(ls)
				}
				if hasNL && isHorizontalRuleLine(trim) {
					addSpan(ls, nextPos, 4)
					prevWasProse = false
					pos = nextPos
					continue
				}
			}

			// ATX Heading marker: `#`, `##`, ..., `######` with no heading content yet.
			if trim[0] == '#' {
				hashes := countLeadingByte(trim, '#')
				if hashes <= 6 {
					after := trim[hashes:]
					if strings.Trim(after, " \t") == "" {
						if !hasNL && streaming {
							return holdAt(ls)
						}
					} else if after[0] == ' ' || after[0] == '\t' {
						// Keep `### ` attached to the first visible rune/word of the heading.
						contentOff := ls + indent + hashes
						for contentOff < le && (src[contentOff] == ' ' || src[contentOff] == '\t') {
							contentOff++
						}
						if contentOff < le {
							firstEnd := nextVisibleUnit(src, contentOff, le)
							addSpan(ls, firstEnd, max(firstEnd-contentOff, 2))
						}
					}
				}
			}

			// Blockquote / GitHub Alert (`> [!NOTE]`).
			if trim[0] == '>' {
				after := strings.TrimLeft(trim[1:], " \t>")
				if after == "" || looksLikePartialAlertMarker(after) {
					if !hasNL && streaming {
						return holdAt(ls)
					}
				}
				if hasNL && isCompleteAlertMarker(after) {
					addSpan(ls, nextPos, 4)
					prevWasProse = false
					pos = nextPos
					continue
				}
			}

			// Unordered / ordered / task list marker with no item text yet (`- `, `1. `, `- [x] `).
			if markerEnd, emptyItem := matchListMarker(trim); markerEnd > 0 {
				if emptyItem {
					if !hasNL && streaming {
						return holdAt(ls)
					}
				} else {
					absContent := ls + indent + markerEnd
					if absContent < le {
						firstEnd := nextVisibleUnit(src, absContent, le)
						addSpan(ls, firstEnd, max(firstEnd-absContent, 2))
					}
				}
			}
		}

		// 8. Normal line: scan inline Markdown constructs.
		if hold := scanInlineLine(src, ls, le, streaming && !hasNL, streaming, addSpan); hold >= 0 {
			return holdAt(hold)
		}

		prevWasProse = true
		pos = nextPos
	}

	// If the document ended on a buffered potential table header line without a delimiter
	// row (when !streaming), scan its inline syntax normally.
	if hasPipeHeader {
		scanInlineLine(src, pipeHeaderStart, len(src), false, false, addSpan)
	}

	return plan
}

// scanInlineLine scans a single non-table, non-fence line [ls, le) for inline Markdown
// constructs (code spans, links/images, emphasis/strikethrough/math delimiters, inline HTML,
// custom agent directives, trailing escapes). If streamingTail (or streamingDoc for multi-line
// directives) is true and an incomplete construct is encountered, it returns the byte offset
// to hold back at; otherwise it returns -1.
func scanInlineLine(src string, ls, le int, streamingTail, streamingDoc bool, addSpan func(start, end, visual int)) int {
	type openDelim struct {
		ch  byte
		n   int
		pos int
	}
	var stack []openDelim

	i := ls
	for i < le {
		c := src[i]

		// Backslash escape.
		if c == '\\' {
			if i+1 >= le {
				if streamingTail {
					return i
				}
				break
			}
			addSpan(i, i+2, 1)
			i += 2
			continue
		}

		// Inline code span (`...` or ``...``).
		if c == '`' {
			n := countLeadingByte(src[i:le], '`')
			openEnd := i + n
			if openEnd >= le {
				if streamingTail {
					return i
				}
				break
			}
			// Search for matching closing run of exact length n.
			closeStart, closeEnd := findClosingBackticks(src, openEnd, le, n)
			if closeEnd > 0 {
				if closeEnd-i <= 80 {
					addSpan(i, closeEnd, max(closeStart-openEnd, 2))
				} else {
					// Very long inline code: keep opening and closing backticks atomic with adjacent text.
					firstEnd := nextVisibleUnit(src, openEnd, closeStart)
					addSpan(i, firstEnd, max(firstEnd-openEnd, 1))
					prevStart := prevRuneStart(src, openEnd, closeStart)
					addSpan(prevStart, closeEnd, max(closeStart-prevStart, 1))
				}
				i = closeEnd
				continue
			}
			// Unclosed code span on this line.
			if streamingTail {
				// If it ends with a partial closing backtick run (e.g. ``foo` needing 2 backticks),
				// hold right before the partial closer.
				if n > 1 {
					tailTicks := countTrailingByte(src[openEnd:le], '`')
					if tailTicks > 0 && tailTicks < n {
						return le - tailTicks
					}
				}
				// Let mygo's healer render `foo smoothly once content is present; never scan
				// inside unclosed code for links or emphasis.
				return -1
			}
			i = openEnd
			continue
		}

		// Link or image: [label](dest), ![alt](dest), [label][ref].
		if c == '[' || (c == '!' && i+1 < le && src[i+1] == '[') {
			isImg := c == '!'
			bracketPos := i
			if isImg {
				bracketPos = i + 1
			}
			// Ignore obvious array subscripts like arr[0] unless they actually become ](...).
			precededByASCIIWord := i > ls && isStreamASCIIWordByte(lastRuneBefore(src, ls, i))

			rb := findMatchingRightBracket(src, bracketPos, le)
			if rb < 0 {
				// Unclosed [ or ![ at end of streaming line.
				if streamingTail {
					if isImg && le-i <= 512 {
						return i
					}
					if !isImg && !precededByASCIIWord && le-i <= 160 {
						return i
					}
				}
				i = bracketPos + 1
				continue
			}

			// Found matching ] at rb. Inspect what follows.
			after := rb + 1
			if after >= le {
				// Line ends right at `]`: could be the frame right before `(` arrives!
				if streamingTail && (isImg || (!precededByASCIIWord && rb-i <= 200)) {
					return i
				}
				i = after
				continue
			}

			if src[after] == '(' {
				rp, ok := findLinkDestClose(src, after, le)
				if ok {
					// Complete [label](dest)! Reveal atomically; charge only visible label weight.
					labelVis := max(rb-(bracketPos+1), 4)
					if rp+1-i <= 2048 {
						addSpan(i, rp+1, labelVis)
					}
					i = rp + 1
					continue
				}
				// Still inside `(url...`: hold the ENTIRE link/image so raw URL never leaks!
				if streamingTail && le-i <= 2048 {
					return i
				}
				i = after + 1
				continue
			}

			if src[after] == '[' {
				rb2 := findMatchingRightBracket(src, after, le)
				if rb2 >= 0 {
					labelVis := max(rb-(bracketPos+1), 4)
					if rb2+1-i <= 256 {
						addSpan(i, rb2+1, labelVis)
					}
					i = rb2 + 1
					continue
				}
				if streamingTail && le-i <= 256 {
					return i
				}
			}

			// Plain bracketed text like `[TODO] fix` — continue scanning inside normally.
			i = bracketPos + 1
			continue
		}

		// Inline HTML tag or autolink (`<br>`, `<b>`, `</span>`, `<https://...>`).
		if c == '<' && i+1 < le {
			next := src[i+1]
			if isASCIIAlpha(next) || next == '/' {
				gt := strings.IndexByte(src[i+1:le], '>')
				if gt >= 0 && gt < 160 {
					end := i + 1 + gt + 1
					addSpan(i, end, 1)
					i = end
					continue
				}
				if gt < 0 && streamingTail && le-i < 160 && !strings.ContainsAny(src[i+1:le], "<\n") {
					return i
				}
			}
		} else if c == '<' && i+1 >= le && streamingTail {
			// Bare `<` at end of line could start `<br>` or `<https://...>`.
			return i
		}

		// Emphasis / strikethrough / inline math delimiters: *, _, ~, $.
		if c == '*' || c == '_' || c == '~' || c == '$' {
			n := countLeadingByte(src[i:le], c)
			end := i + n

			// Skip intra-ASCII-word `_` (snake_case) and `*` (2*3).
			prevWord := i > ls && isStreamASCIIWordByte(lastRuneBefore(src, ls, i))
			nextWord := end < le && isStreamASCIIWordByte(firstRuneAt(src, end, le))
			if c == '_' && (prevWord && nextWord) {
				i = end
				continue
			}
			if c == '*' && prevWord && nextWord {
				i = end
				continue
			}

			// Check if this closes an open delimiter on the stack (innermost matching ch).
			matchIdx := -1
			for k := len(stack) - 1; k >= 0; k-- {
				if stack[k].ch == c {
					matchIdx = k
					break
				}
			}
			canClose := i > ls && !isASCIISpace(src[i-1])
			if matchIdx >= 0 && canClose {
				need := stack[matchIdx].n
				if n < need && end >= le && streamingTail {
					// Half-written closing delimiter (e.g. `**加粗*` or `~~删除~`): hold before `*`/`~`.
					return i
				}
				if n >= need {
					// Attach closing delimiter to the immediately preceding rune so pacer never
					// splits between the last bold char and its closing `**`.
					prevStart := prevRuneStart(src, stack[matchIdx].pos+need, i)
					addSpan(prevStart, i+need, max(i-prevStart, 1))
					stack = stack[:matchIdx]
					i += need
					continue
				}
			}

			// Otherwise check if this is a potential opening delimiter.
			// Single `~` is not strikethrough unless at the very end of a streaming line (could become `~~`).
			if c == '~' && n == 1 {
				if end >= le && streamingTail {
					return i
				}
				i = end
				continue
			}
			// Inline `$` followed by space is currency, not math; bare trailing `$` may start `$x$`.
			if c == '$' && end < le && isASCIISpace(src[end]) {
				i = end
				continue
			}
			// `*` or `_` followed by space is not an opener (e.g. `2 * 3`).
			if (c == '*' || c == '_') && end < le && isASCIISpace(src[end]) {
				i = end
				continue
			}
			// If at the very end of a streaming line, hold before the dangling opener (`本次优化了**` -> hold).
			if end >= le {
				if streamingTail {
					return i
				}
				break
			}
			// Opening delimiter with content following in src: bind opener + first visible unit
			// so the pacer never stops on bare `*` or `**` after CJK characters.
			stack = append(stack, openDelim{ch: c, n: n, pos: i})
			firstEnd := nextVisibleUnit(src, end, le)
			addSpan(i, firstEnd, max(firstEnd-end, 1))
			i = end
			continue
		}

		// Proprietary agent Markdown directives (`:codex-file-citation{...}`, `::codex-...{...}`, `:file-citation{...}`).
		// Hold back incomplete directives (including multi-line attribute blocks) while streaming so raw syntax never flashes.
		if c == ':' {
			if streamingDoc && isPartialDirectivePrefix(src, ls, i, len(src)) {
				return i
			}
			if _, end, ok := matchCompleteMarkdownDirective(src, ls, i); ok {
				if end <= le {
					addSpan(i, end, 12)
					i = end
					continue
				}
			}
		}

		// Bare trailing `!` at end of streaming line could start `![alt](img)`.
		if c == '!' && i+1 >= le && streamingTail {
			// Only hold if preceded by start-of-line or space (don't stall normal exclamation marks "完成!").
			if i == ls || isASCIISpace(src[i-1]) {
				return i
			}
		}

		_, sz := utf8.DecodeRuneInString(src[i:le])
		if sz <= 0 {
			sz = 1
		}
		i += sz
	}

	return -1
}

// --- Table helpers ---

func countTableCells(trim string) int {
	s := strings.TrimSpace(trim)
	if s == "" || !strings.Contains(s, "|") {
		return 0
	}
	if strings.HasPrefix(s, "|") {
		s = s[1:]
	}
	if strings.HasSuffix(s, "|") && !isEscapedAt(s, len(s)-1) {
		s = s[:len(s)-1]
	}
	cells := 1
	inCode := false
	codeTicks := 0
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && !inCode {
			i++
			continue
		}
		if s[i] == '`' {
			n := countLeadingByte(s[i:], '`')
			if !inCode {
				inCode, codeTicks = true, n
			} else if n == codeTicks {
				inCode, codeTicks = false, 0
			}
			i += n - 1
			continue
		}
		if !inCode && s[i] == '|' {
			cells++
		}
	}
	return cells
}

func isTableDelimiterRow(trim string, expectedCols int) bool {
	s := strings.TrimSpace(trim)
	if s == "" || !strings.Contains(s, "-") {
		return false
	}
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '|', '-', ':', ' ', '\t':
		default:
			return false
		}
	}
	if strings.HasPrefix(s, "|") {
		s = s[1:]
	}
	if strings.HasSuffix(s, "|") {
		s = s[:len(s)-1]
	}
	parts := strings.Split(s, "|")
	if expectedCols > 0 && len(parts) != expectedCols {
		return false
	}
	for _, p := range parts {
		cell := strings.TrimSpace(p)
		if cell == "" {
			return false
		}
		cell = strings.TrimPrefix(cell, ":")
		cell = strings.TrimSuffix(cell, ":")
		if len(cell) == 0 {
			return false
		}
		for i := 0; i < len(cell); i++ {
			if cell[i] != '-' {
				return false
			}
		}
	}
	return true
}

func isCompleteTableDelimiterRow(trim string, expectedCols int) bool {
	s := strings.TrimSpace(trim)
	if !strings.HasSuffix(s, "|") {
		return false
	}
	return isTableDelimiterRow(s, expectedCols)
}

func looksLikePartialTableDelimiter(trim string) bool {
	s := strings.TrimSpace(trim)
	if s == "" {
		return false
	}
	hasDelim := false
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '|', '-', ':':
			hasDelim = true
		case ' ', '\t':
		default:
			return false
		}
	}
	return hasDelim
}

// isCompletePipeTableRow reports whether an unterminated table body row (no trailing \n,
// e.g. because chat.go trimmed trailing newlines) already has its closing `|`, all expected
// columns, and no unclosed inline constructs inside any cell.
func isCompletePipeTableRow(trim string, expectedCols int) bool {
	s := strings.TrimSpace(trim)
	if len(s) < 2 || !strings.HasPrefix(s, "|") || !strings.HasSuffix(s, "|") || isEscapedAt(s, len(s)-1) {
		return false
	}
	if countTableCells(s) < expectedCols {
		return false
	}
	// Verify every cell has balanced inline syntax (no unclosed links, code, bold, directives, etc.).
	if hold := scanInlineLine(s, 0, len(s), true, true, func(int, int, int) {}); hold >= 0 {
		return false
	}
	return true
}

// visibleTableRowBytes estimates the rendered text weight of a table row (stripping
// hidden Markdown link destinations and structural pipe/padding characters).
func visibleTableRowBytes(line string) int {
	vis := 0
	for i := 0; i < len(line); {
		c := line[i]
		if c == '|' || c == '\r' || c == '\n' {
			i++
			continue
		}
		if c == '[' || (c == '!' && i+1 < len(line) && line[i+1] == '[') {
			bp := i
			if c == '!' {
				bp = i + 1
			}
			if rb := findMatchingRightBracket(line, bp, len(line)); rb >= 0 && rb+1 < len(line) && line[rb+1] == '(' {
				if rp, ok := findLinkDestClose(line, rb+1, len(line)); ok {
					vis += max(rb-(bp+1), 2)
					i = rp + 1
					continue
				}
			}
		}
		if c == ' ' || c == '\t' {
			for i < len(line) && (line[i] == ' ' || line[i] == '\t') {
				i++
			}
			vis++
			continue
		}
		_, sz := utf8.DecodeRuneInString(line[i:])
		if sz <= 0 {
			sz = 1
		}
		vis += sz
		i += sz
	}
	if vis < 4 {
		vis = 4
	}
	return vis
}

// --- Block-prefix helpers ---

func isBareRuleOrMarkerLine(trim string, prevWasProse bool) bool {
	if trim == "" {
		return false
	}
	first := trim[0]
	if first != '-' && first != '=' && first != '*' && first != '_' {
		return false
	}
	if first == '=' && !prevWasProse {
		return false
	}
	for i := 0; i < len(trim); i++ {
		if trim[i] != first && trim[i] != ' ' && trim[i] != '\t' {
			return false
		}
	}
	return true
}

func isHorizontalRuleLine(trim string) bool {
	if trim == "" {
		return false
	}
	ch := trim[0]
	if ch != '-' && ch != '*' && ch != '_' {
		return false
	}
	count := 0
	for i := 0; i < len(trim); i++ {
		if trim[i] == ch {
			count++
		} else if trim[i] != ' ' && trim[i] != '\t' {
			return false
		}
	}
	return count >= 3
}

var githubAlertTags = []string{"[!NOTE]", "[!TIP]", "[!IMPORTANT]", "[!WARNING]", "[!CAUTION]"}

func looksLikePartialAlertMarker(after string) bool {
	if !strings.HasPrefix(after, "[") {
		return false
	}
	up := strings.ToUpper(strings.TrimSpace(after))
	for _, tag := range githubAlertTags {
		if strings.HasPrefix(tag, up) {
			return true
		}
	}
	return false
}

func isCompleteAlertMarker(after string) bool {
	up := strings.ToUpper(strings.TrimSpace(after))
	for _, tag := range githubAlertTags {
		if up == tag {
			return true
		}
	}
	return false
}

// matchListMarker detects an unordered (`- `, `* `, `+ `), ordered (`1. `, `1) `), or task
// (`- [ ] `, `- [x] `) list marker at the start of trim. Returns the byte offset right
// after the marker (and spaces) and whether no item content follows yet.
func matchListMarker(trim string) (end int, empty bool) {
	if trim == "" {
		return 0, false
	}
	i := 0
	switch trim[0] {
	case '-', '*', '+':
		if len(trim) == 1 {
			return 1, true
		}
		if trim[1] != ' ' && trim[1] != '\t' {
			return 0, false
		}
		i = 1
	default:
		if trim[0] < '0' || trim[0] > '9' {
			return 0, false
		}
		for i < len(trim) && i < 9 && trim[i] >= '0' && trim[i] <= '9' {
			i++
		}
		if i >= len(trim) || (trim[i] != '.' && trim[i] != ')') {
			return 0, false
		}
		i++
		if i < len(trim) && trim[i] != ' ' && trim[i] != '\t' {
			return 0, false
		}
	}
	for i < len(trim) && (trim[i] == ' ' || trim[i] == '\t') {
		i++
	}
	if i >= len(trim) {
		return i, true
	}
	// Task list checkbox: `[ ] `, `[x] `, `[X] `, or partial `[`, `[ `, `[x`, `[x]`.
	rest := trim[i:]
	if strings.HasPrefix(rest, "[") {
		switch {
		case rest == "[" || rest == "[ " || rest == "[x" || rest == "[X" || rest == "[ ]" || rest == "[x]" || rest == "[X]":
			return len(trim), true
		case len(rest) >= 4 && rest[2] == ']' && (rest[1] == ' ' || rest[1] == 'x' || rest[1] == 'X') && (rest[3] == ' ' || rest[3] == '\t'):
			j := i + 3
			for j < len(trim) && (trim[j] == ' ' || trim[j] == '\t') {
				j++
			}
			return j, j >= len(trim)
		}
	}
	return i, false
}

// --- Inline scanning helpers ---

func countLeadingByte(s string, b byte) int {
	n := 0
	for n < len(s) && s[n] == b {
		n++
	}
	return n
}

func countTrailingByte(s string, b byte) int {
	n := 0
	for n < len(s) && s[len(s)-1-n] == b {
		n++
	}
	return n
}

func isEscapedAt(s string, i int) bool {
	bs := 0
	for j := i - 1; j >= 0 && s[j] == '\\'; j-- {
		bs++
	}
	return bs%2 == 1
}

func isASCIISpace(b byte) bool { return b == ' ' || b == '\t' || b == '\r' || b == '\n' }

func isASCIIAlpha(b byte) bool { return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') }

func firstRuneAt(s string, i, limit int) rune {
	r, _ := utf8.DecodeRuneInString(s[i:limit])
	return r
}

func lastRuneBefore(s string, floor, i int) rune {
	r, _ := utf8.DecodeLastRuneInString(s[floor:i])
	return r
}

func prevRuneStart(s string, floor, i int) int {
	if i <= floor {
		return floor
	}
	_, sz := utf8.DecodeLastRuneInString(s[floor:i])
	if sz <= 0 {
		return floor
	}
	return i - sz
}

func nextVisibleUnit(s string, i, limit int) int {
	if i >= limit {
		return limit
	}
	r, sz := utf8.DecodeRuneInString(s[i:limit])
	if sz <= 0 {
		return limit
	}
	end := i + sz
	if isStreamASCIIWordByte(r) {
		for end < limit && end-i < 16 {
			nr, nsz := utf8.DecodeRuneInString(s[end:limit])
			if !isStreamASCIIWordByte(nr) {
				break
			}
			end += nsz
		}
	}
	return end
}

func findClosingBackticks(s string, from, limit, ticks int) (int, int) {
	for i := from; i < limit; i++ {
		if s[i] == '`' {
			n := countLeadingByte(s[i:limit], '`')
			if n == ticks {
				return i, i + n
			}
			i += n - 1
		}
	}
	return -1, -1
}

// findMatchingRightBracket finds the `]` closing the `[` at openPos, respecting escapes,
// inline code spans, and nested brackets.
func findMatchingRightBracket(s string, openPos, limit int) int {
	depth := 0
	for i := openPos + 1; i < limit; i++ {
		switch s[i] {
		case '\\':
			i++
		case '`':
			n := countLeadingByte(s[i:limit], '`')
			_, closeEnd := findClosingBackticks(s, i+n, limit, n)
			if closeEnd > 0 {
				i = closeEnd - 1
			} else {
				return -1
			}
		case '[':
			depth++
		case ']':
			if depth == 0 {
				return i
			}
			depth--
		}
	}
	return -1
}

// findLinkDestClose finds the `)` closing the `(` at openPos of a Markdown inline link
// `[label](dest "optional title")`, handling `<...>` angle-bracket destinations, balanced
// parentheses in URLs, backslash escapes, and quoted titles.
func findLinkDestClose(s string, openPos, limit int) (int, bool) {
	i := openPos + 1
	for i < limit && (s[i] == ' ' || s[i] == '\t') {
		i++
	}
	if i >= limit {
		return -1, false
	}
	if s[i] == '<' {
		i++
		for i < limit {
			if s[i] == '\\' {
				i += 2
				continue
			}
			if s[i] == '>' {
				i++
				break
			}
			if s[i] == '<' || s[i] == '\n' {
				return -1, false
			}
			i++
		}
		if i > limit || i == 0 || s[i-1] != '>' {
			return -1, false
		}
	} else {
		depth := 0
		for i < limit {
			c := s[i]
			if c == '\\' {
				i += 2
				continue
			}
			if c == '(' {
				depth++
				i++
				continue
			}
			if c == ')' {
				if depth == 0 {
					return i, true
				}
				depth--
				i++
				continue
			}
			if isASCIISpace(c) {
				break
			}
			i++
		}
		if i >= limit {
			return -1, false
		}
	}
	// Optional whitespace + optional quoted title + closing `)`.
	for i < limit && (s[i] == ' ' || s[i] == '\t') {
		i++
	}
	if i < limit && (s[i] == '"' || s[i] == '\'') {
		q := s[i]
		i++
		for i < limit {
			if s[i] == '\\' {
				i += 2
				continue
			}
			if s[i] == q {
				i++
				break
			}
			i++
		}
		for i < limit && (s[i] == ' ' || s[i] == '\t') {
			i++
		}
	}
	if i < limit && s[i] == ')' {
		return i, true
	}
	return -1, false
}
