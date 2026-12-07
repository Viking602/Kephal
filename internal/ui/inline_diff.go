package ui

import (
	"fmt"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/code"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/domain"
	"kephal/internal/platform"
)

type inlineDiffLineKind uint8

const (
	diffLineContext inlineDiffLineKind = iota
	diffLineDel
	diffLineAdd
	diffLineMeta
)

type inlineDiffLine struct {
	Kind      inlineDiffLineKind
	LineNo    int
	Text      string
	HlStart   int // byte offset within Text for intra-line highlight
	HlEnd     int // exclusive byte offset within Text
	Spans     []ui.Span
	SpansDark bool
	SpansSet  bool
}

type inlineDiffFile struct {
	FilePath string
	FileName string
	Lang     string
	Added    int
	Removed  int
	Lines    []inlineDiffLine
	RawDiff  string
}

type cachedInlineDiff struct {
	raw, fallback string
	files         []inlineDiffFile
}

var (
	inlineDiffCacheMu sync.Mutex
	inlineDiffCache   = map[string]*cachedInlineDiff{}
	unifiedHunkRe     = regexp.MustCompile(`^@@\s*-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s*@@`)
	jsonHunkStartRe   = regexp.MustCompile(`^@@\s*L(\d+)(?:-\d+)?\s*@@`)
)

func langForDiffPath(fp string) string {
	ext := strings.ToLower(filepath.Ext(strings.TrimSpace(fp)))
	switch ext {
	case ".go":
		return "go"
	case ".ts", ".mts", ".cts":
		return "ts"
	case ".tsx":
		return "tsx"
	case ".js", ".mjs", ".cjs":
		return "js"
	case ".jsx":
		return "jsx"
	case ".py":
		return "python"
	case ".rs":
		return "rust"
	case ".sh", ".bash", ".zsh":
		return "bash"
	case ".json":
		return "json"
	case ".yaml", ".yml":
		return "yaml"
	case ".toml":
		return "toml"
	case ".md", ".mdx":
		return "markdown"
	case ".css", ".scss":
		return "css"
	case ".html", ".htm":
		return "html"
	case ".sql":
		return "sql"
	case ".c", ".h":
		return "c"
	case ".cpp", ".cc", ".cxx", ".hpp":
		return "cpp"
	case ".java":
		return "java"
	case ".swift":
		return "swift"
	case ".kt", ".kts":
		return "kotlin"
	case ".rb":
		return "ruby"
	default:
		return ""
	}
}

// getCachedInlineDiff parses edit tool entries into structured Codex-style diff cards
// with line numbers and intra-line change highlights, cached by entry ID + raw content.
func getCachedInlineDiff(entries []domain.Entry, fallbackFile string) []inlineDiffFile {
	if len(entries) == 0 {
		return nil
	}
	cacheKey, rawKey := entries[0].ID, entries[0].Text
	if len(entries) > 1 {
		var keyBuf, rawBuf strings.Builder
		for i, e := range entries {
			if i > 0 {
				keyBuf.WriteByte('|')
				rawBuf.WriteString("\n---\n")
			}
			keyBuf.WriteString(e.ID)
			rawBuf.WriteString(e.Text)
		}
		cacheKey, rawKey = keyBuf.String(), rawBuf.String()
	}

	if cacheKey != "" {
		inlineDiffCacheMu.Lock()
		if hit, ok := inlineDiffCache[cacheKey]; ok && hit.raw == rawKey && hit.fallback == fallbackFile {
			inlineDiffCacheMu.Unlock()
			return hit.files
		}
		inlineDiffCacheMu.Unlock()
	}

	files := parseEditEntriesForInlineDiff(entries, fallbackFile)
	if cacheKey != "" {
		inlineDiffCacheMu.Lock()
		if len(inlineDiffCache) > 256 {
			clear(inlineDiffCache)
		}
		inlineDiffCache[cacheKey] = &cachedInlineDiff{raw: rawKey, fallback: fallbackFile, files: files}
		inlineDiffCacheMu.Unlock()
	}
	return files
}

func parseEditEntriesForInlineDiff(entries []domain.Entry, fallbackFile string) []inlineDiffFile {
	var rawFiles []inlineDiffFile
	for _, entry := range entries {
		fixed := strings.Trim(platform.RepairMojibake(entry.Text), "\r\n")
		if strings.TrimSpace(fixed) == "" {
			continue
		}
		if strings.HasPrefix(strings.TrimSpace(fixed), "{") {
			if parsed := parseJSONEditIntoDiffFiles(fixed, fallbackFile); len(parsed) > 0 {
				rawFiles = append(rawFiles, parsed...)
				continue
			}
		}
		if parsed := parseUnifiedDiffIntoFiles(fixed, fallbackFile); len(parsed) > 0 {
			rawFiles = append(rawFiles, parsed...)
		}
	}
	// Merge consecutive/multiple edit entries targeting the same file into one unified diff card
	// so repeated edits to a file accumulate cleanly under a single header & summed +/- counter.
	const maxMergedLines = 420
	out := make([]inlineDiffFile, 0, len(rawFiles))
	idxByKey := make(map[string]int, len(rawFiles))
	for _, f := range rawFiles {
		key := strings.ToLower(normalizeEditFileKey(f.FilePath))
		if key == "" {
			key = strings.ToLower(strings.TrimSpace(f.FileName))
		}
		if idx, ok := idxByKey[key]; ok && key != "" {
			dst := &out[idx]
			if len(f.FilePath) > len(dst.FilePath) {
				dst.FilePath = f.FilePath
			}
			if dst.FileName == "" && f.FileName != "" {
				dst.FileName = f.FileName
			}
			if dst.Lang == "" && f.Lang != "" {
				dst.Lang = f.Lang
			}
			dst.Added += f.Added
			dst.Removed += f.Removed
			if len(f.Lines) > 0 && len(dst.Lines) < maxMergedLines {
				if len(dst.Lines) > 0 && dst.Lines[len(dst.Lines)-1].Kind != diffLineMeta {
					dst.Lines = append(dst.Lines, inlineDiffLine{Kind: diffLineMeta, Text: "···"})
				}
				rem := maxMergedLines - len(dst.Lines)
				if len(f.Lines) > rem {
					dst.Lines = append(dst.Lines, f.Lines[:rem]...)
				} else {
					dst.Lines = append(dst.Lines, f.Lines...)
				}
			}
			if strings.TrimSpace(f.RawDiff) != "" {
				if dst.RawDiff != "" {
					dst.RawDiff += "\n"
				}
				dst.RawDiff += f.RawDiff
			}
			continue
		}
		if key != "" {
			idxByKey[key] = len(out)
		}
		out = append(out, f)
	}
	// Compute intra-line highlight ranges for adjacent del/add pairs on every file.
	for i := range out {
		computeIntraLineHighlights(out[i].Lines)
	}
	return out
}

func parseJSONEditIntoDiffFiles(raw, fallbackFile string) []inlineDiffFile {
	obj, trailing := splitLeadingJSONObject(raw)
	if obj == nil {
		return nil
	}
	fp := jsonStringField(obj, "file_path", "filePath", "path", "targetFile", "target_file", "Path")
	if fp == "" {
		fp = fallbackFile
	}
	var lines []inlineDiffLine
	added, removed := 0, 0
	const maxLines = 180

	appendPair := func(oldStr, newStr string, startLine int) {
		if len(lines) >= maxLines {
			return
		}
		hunkLines, a, r := buildStructuredEditLines(oldStr, newStr, startLine)
		added += a
		removed += r
		if len(lines) > 0 && len(hunkLines) > 0 {
			lines = append(lines, inlineDiffLine{Kind: diffLineMeta, Text: "···"})
		}
		lines = append(lines, hunkLines...)
	}

	if edits, ok := obj["edits"].([]any); ok && len(edits) > 0 {
		for _, item := range edits {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			oldStr, _ := jsonRawStringField(m, "old_string", "oldString", "target")
			newStr, _ := jsonRawStringField(m, "new_string", "newString", "replacement")
			start := jsonIntField(m, "StartLine", "start_line", "startLine")
			appendPair(oldStr, newStr, start)
		}
	} else if chunks, ok := obj["ReplacementChunks"].([]any); ok && len(chunks) > 0 {
		for _, item := range chunks {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			oldStr, _ := jsonRawStringField(m, "TargetContent", "targetContent", "target")
			newStr, _ := jsonRawStringField(m, "ReplacementContent", "replacementContent", "replacement")
			start := jsonIntField(m, "StartLine", "start_line", "startLine")
			appendPair(oldStr, newStr, start)
		}
	} else {
		oldStr, hasOld := jsonRawStringField(obj, "old_string", "oldString", "Target", "TargetContent", "targetContent")
		newStr, hasNew := jsonRawStringField(obj, "new_string", "newString", "Replacement", "ReplacementContent", "replacementContent")
		if hasOld || hasNew {
			start := jsonIntField(obj, "StartLine", "start_line", "startLine")
			if start == 0 && trailing != "" {
				if m := jsonHunkStartRe.FindStringSubmatch(trailing); len(m) == 2 {
					if n, err := strconv.Atoi(m[1]); err == nil && n > 0 {
						start = n
					}
				}
			}
			appendPair(oldStr, newStr, start)
		} else if content, hasContent := jsonRawStringField(obj, "content", "Content", "CodeContent", "codeContent"); hasContent {
			srcLines := splitDiffLines(content)
			for i, l := range srcLines {
				if len(lines) >= maxLines {
					break
				}
				lines = append(lines, inlineDiffLine{
					Kind:   diffLineAdd,
					LineNo: i + 1,
					Text:   l,
				})
			}
			added = max(len(srcLines), jsonIntField(obj, domain.WritePreviewLinesKey))
		}
	}

	if len(lines) == 0 && strings.TrimSpace(trailing) != "" {
		return parseUnifiedDiffIntoFiles(trailing, fp)
	}
	if len(lines) == 0 {
		return nil
	}
	if len(lines) > maxLines {
		extra := len(lines) - maxLines
		lines = append(lines[:maxLines], inlineDiffLine{Kind: diffLineMeta, Text: fmt.Sprintf("... (+%d more lines)", extra)})
	}

	rawDiff, _ := formatJSONEditAsDiff(raw)
	name := shortBasePath(fp)
	if name == "" {
		name = "file"
	}
	return []inlineDiffFile{{
		FilePath: fp,
		FileName: name,
		Lang:     langForDiffPath(fp),
		Added:    added,
		Removed:  removed,
		Lines:    lines,
		RawDiff:  rawDiff,
	}}
}

// buildStructuredEditLines computes a clean line-numbered hunk with up to 2 context lines
// around the changed lines (matching Codex's compact diff card).
func buildStructuredEditLines(oldStr, newStr string, startLine int) ([]inlineDiffLine, int, int) {
	a := splitDiffLines(oldStr)
	b := splitDiffLines(newStr)
	baseLine := startLine
	if baseLine <= 0 {
		baseLine = 1
	}

	prefix := 0
	for prefix < len(a) && prefix < len(b) && a[prefix] == b[prefix] {
		prefix++
	}
	suffix := 0
	for suffix < len(a)-prefix && suffix < len(b)-prefix && a[len(a)-1-suffix] == b[len(b)-1-suffix] {
		suffix++
	}

	const ctxKeep = 2
	ctxStart := max(0, prefix-ctxKeep)
	ctxEnd := min(suffix, ctxKeep)

	midA := a[prefix : len(a)-suffix]
	midB := b[prefix : len(b)-suffix]

	var out []inlineDiffLine
	for i := ctxStart; i < prefix; i++ {
		out = append(out, inlineDiffLine{
			Kind:   diffLineContext,
			LineNo: baseLine + i,
			Text:   a[i],
		})
	}
	for i, l := range midA {
		out = append(out, inlineDiffLine{
			Kind:   diffLineDel,
			LineNo: baseLine + prefix + i,
			Text:   l,
		})
	}
	for i, l := range midB {
		out = append(out, inlineDiffLine{
			Kind:   diffLineAdd,
			LineNo: baseLine + prefix + i,
			Text:   l,
		})
	}
	tailStartA := len(a) - suffix
	tailStartB := len(b) - suffix
	for i := 0; i < ctxEnd; i++ {
		out = append(out, inlineDiffLine{
			Kind:   diffLineContext,
			LineNo: baseLine + tailStartB + i,
			Text:   a[tailStartA+i],
		})
	}
	return out, len(midB), len(midA)
}

func parseUnifiedDiffIntoFiles(raw, fallbackFile string) []inlineDiffFile {
	rawLines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	var files []inlineDiffFile
	var cur *inlineDiffFile
	var curRaw []string
	oldNo, newNo := 1, 1
	prevBlank := true
	bareHeader := false
	oldPath := ""
	const maxLinesPerFile = 180

	flush := func() {
		if cur != nil && len(cur.Lines) > 0 {
			if cur.FileName == "" {
				cur.FileName = shortBasePath(cur.FilePath)
			}
			if cur.FileName == "" {
				cur.FileName = "file"
			}
			cur.Lang = langForDiffPath(cur.FilePath)
			if len(curRaw) > 0 {
				cur.RawDiff = strings.Join(curRaw, "\n")
			} else {
				cur.RawDiff = raw
			}
			files = append(files, *cur)
		}
		cur = nil
		curRaw = nil
		bareHeader, oldPath = false, ""
	}
	ensureFile := func(fp string) {
		if cur == nil {
			if fp == "" {
				fp = fallbackFile
			}
			cur = &inlineDiffFile{
				FilePath: fp,
				FileName: shortBasePath(fp),
			}
		} else if fp != "" && cur.FilePath == "" {
			cur.FilePath = fp
			cur.FileName = shortBasePath(fp)
		}
	}

	for _, line := range rawLines {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			prevBlank = true
			continue
		}
		switch {
		case strings.HasPrefix(line, "diff --git "):
			if !bareHeader {
				flush()
				cur = &inlineDiffFile{}
			}
			oldPath = ""
			curRaw = append(curRaw, line)
			oldNo, newNo = 1, 1
			prevBlank = false
		case strings.HasPrefix(line, "*** Update File: ") || strings.HasPrefix(line, "*** Add File: ") || strings.HasPrefix(line, "*** Delete File: "):
			flush()
			_, fp, _ := strings.Cut(line, ": ")
			ensureFile(strings.TrimSpace(fp))
			curRaw = append(curRaw, line)
			oldNo, newNo = 1, 1
			prevBlank = false
		case strings.HasPrefix(line, "+++ "):
			fp := unifiedDiffHeaderPath(line, "b/")
			if fp == "" {
				fp = oldPath
			}
			if fp != "" {
				if cur != nil && cur.FilePath != "" && cur.FilePath != fp && len(cur.Lines) > 0 {
					flush()
				}
				ensureFile(fp)
			}
			curRaw = append(curRaw, line)
			prevBlank = false
		case strings.HasPrefix(line, "--- "):
			oldPath = unifiedDiffHeaderPath(line, "a/")
			curRaw = append(curRaw, line)
			prevBlank = false
		case strings.HasPrefix(line, "index ") || strings.HasPrefix(line, "new file ") || strings.HasPrefix(line, "deleted file ") || strings.HasPrefix(line, "old mode") || strings.HasPrefix(line, "new mode") || strings.HasPrefix(line, "rename ") || strings.HasPrefix(line, "similarity ") || strings.HasPrefix(line, "Binary files ") || strings.HasPrefix(line, `\ No newline`) || strings.HasPrefix(line, "*** Begin Patch") || strings.HasPrefix(line, "*** End Patch"):
			if cur != nil {
				curRaw = append(curRaw, line)
			}
			prevBlank = false
			continue
		case strings.HasPrefix(line, "@@"):
			bareHeader = false
			ensureFile(fallbackFile)
			curRaw = append(curRaw, line)
			if m := unifiedHunkRe.FindStringSubmatch(line); len(m) == 3 {
				if n, err := strconv.Atoi(m[1]); err == nil && n > 0 {
					oldNo = n
				}
				if n, err := strconv.Atoi(m[2]); err == nil && n > 0 {
					newNo = n
				}
			} else if m := jsonHunkStartRe.FindStringSubmatch(line); len(m) == 2 {
				if n, err := strconv.Atoi(m[1]); err == nil && n > 0 {
					oldNo, newNo = n, n
				}
			}
			if len(cur.Lines) > 0 && len(cur.Lines) < maxLinesPerFile {
				cur.Lines = append(cur.Lines, inlineDiffLine{Kind: diffLineMeta, Text: "···"})
			}
			prevBlank = false
		case strings.HasPrefix(line, "+"):
			bareHeader = false
			ensureFile(fallbackFile)
			curRaw = append(curRaw, line)
			cur.Added++
			if len(cur.Lines) < maxLinesPerFile {
				cur.Lines = append(cur.Lines, inlineDiffLine{
					Kind:   diffLineAdd,
					LineNo: newNo,
					Text:   line[1:],
				})
			}
			newNo++
			prevBlank = false
		case strings.HasPrefix(line, "-"):
			bareHeader = false
			ensureFile(fallbackFile)
			curRaw = append(curRaw, line)
			cur.Removed++
			if len(cur.Lines) < maxLinesPerFile {
				cur.Lines = append(cur.Lines, inlineDiffLine{
					Kind:   diffLineDel,
					LineNo: oldNo,
					Text:   line[1:],
				})
			}
			oldNo++
			prevBlank = false
		case strings.HasPrefix(line, " "):
			if cur != nil {
				curRaw = append(curRaw, line)
				if len(cur.Lines) < maxLinesPerFile {
					cur.Lines = append(cur.Lines, inlineDiffLine{
						Kind:   diffLineContext,
						LineNo: newNo,
						Text:   line[1:],
					})
					oldNo++
					newNo++
				}
			}
			prevBlank = false
		default:
			// Bare file header lines in Codex `File changes` payloads
			// (e.g. "internal/ui/tool_activity.go\n@@ -1,2 +1,5 @@\n...").
			if prevBlank || cur == nil {
				if cur != nil && len(cur.Lines) > 0 {
					flush()
				}
				cur = &inlineDiffFile{
					FilePath: trimmed,
					FileName: shortBasePath(trimmed),
				}
				curRaw = []string{trimmed}
				oldNo, newNo = 1, 1
				bareHeader, oldPath = true, ""
			}
			prevBlank = false
		}
	}
	flush()
	return files
}

// computeIntraLineHighlights finds the exact changed character span between paired
// deleted/added lines (common prefix + common suffix) so Codex-style subtle word/char
// diff highlights render cleanly on lines like `[+-]?[0-9]*\.?[0-9]+`.
func computeIntraLineHighlights(lines []inlineDiffLine) {
	for i := 0; i < len(lines); {
		if lines[i].Kind != diffLineDel {
			i++
			continue
		}
		delStart := i
		for i < len(lines) && lines[i].Kind == diffLineDel {
			i++
		}
		delEnd := i
		addStart := i
		for i < len(lines) && lines[i].Kind == diffLineAdd {
			i++
		}
		addEnd := i
		pairs := min(delEnd-delStart, addEnd-addStart)
		for k := 0; k < pairs; k++ {
			dl := &lines[delStart+k]
			al := &lines[addStart+k]
			dS, dE, aS, aE := intraLineDiffSpan(dl.Text, al.Text)
			dl.HlStart, dl.HlEnd = dS, dE
			al.HlStart, al.HlEnd = aS, aE
		}
	}
}

func intraLineDiffSpan(oldText, newText string) (dS, dE, aS, aE int) {
	if oldText == newText || oldText == "" || newText == "" {
		return 0, 0, 0, 0
	}
	oldR := []rune(oldText)
	newR := []rune(newText)
	pref := 0
	for pref < len(oldR) && pref < len(newR) && oldR[pref] == newR[pref] {
		pref++
	}
	suf := 0
	for suf < len(oldR)-pref && suf < len(newR)-pref && oldR[len(oldR)-1-suf] == newR[len(newR)-1-suf] {
		suf++
	}
	// If almost the entire line changed, skip intra-line pill to keep full-line wash clean.
	if pref == 0 && suf == 0 {
		return 0, 0, 0, 0
	}
	dStartR, dEndR := pref, len(oldR)-suf
	aStartR, aEndR := pref, len(newR)-suf
	// For pure insertions/deletions where common prefix greedily matched an opening
	// delimiter (e.g. `[` in `[0-9]` matching `[` in `[+-]?[0-9]`), shift left while
	// the trailing rune of the changed span matches the rune right before it.
	if dStartR == dEndR {
		for aStartR > 0 && aEndR > aStartR && newR[aStartR-1] == newR[aEndR-1] {
			aStartR--
			aEndR--
		}
	} else if aStartR == aEndR {
		for dStartR > 0 && dEndR > dStartR && oldR[dStartR-1] == oldR[dEndR-1] {
			dStartR--
			dEndR--
		}
	}
	toByteIdx := func(s string, rIdx int) int {
		if rIdx <= 0 {
			return 0
		}
		n := 0
		for pos := range s {
			if n == rIdx {
				return pos
			}
			n++
		}
		return len(s)
	}
	if dStartR < dEndR {
		dS = toByteIdx(oldText, dStartR)
		dE = toByteIdx(oldText, dEndR)
	}
	if aStartR < aEndR {
		aS = toByteIdx(newText, aStartR)
		aE = toByteIdx(newText, aEndR)
	}
	return dS, dE, aS, aE
}

func buildHighlightedDiffLineSpans(lang string, line *inlineDiffLine, dark bool, hlBg style.Color) []ui.Span {
	if line.SpansSet && line.SpansDark == dark {
		return line.Spans
	}
	tk := ltheme.TokensOf()
	base := code.Spans(code.Theme(tk), lang, line.Text)
	if len(base) == 0 {
		base = []ui.Span{{Text: line.Text}}
	}
	if line.HlEnd > line.HlStart && hlBg.A > 0 {
		base = applySpanBackgroundRange(base, line.HlStart, line.HlEnd, hlBg)
	}
	line.Spans = base
	line.SpansDark = dark
	line.SpansSet = true
	return base
}

func applySpanBackgroundRange(spans []ui.Span, hlStart, hlEnd int, bg style.Color) []ui.Span {
	out := make([]ui.Span, 0, len(spans)+2)
	pos := 0
	for _, sp := range spans {
		spStart := pos
		spEnd := pos + len(sp.Text)
		pos = spEnd
		if spEnd <= hlStart || spStart >= hlEnd {
			out = append(out, sp)
			continue
		}
		// Left unhighlighted slice
		if spStart < hlStart {
			left := sp
			left.Text = sp.Text[:hlStart-spStart]
			out = append(out, left)
		}
		// Highlighted middle slice
		midStart := max(spStart, hlStart) - spStart
		midEnd := min(spEnd, hlEnd) - spStart
		if midEnd > midStart {
			mid := sp
			mid.Text = sp.Text[midStart:midEnd]
			mid.Style = style.Of(mid.Style, style.Background(bg), style.Radius(2.5))
			out = append(out, mid)
		}
		// Right unhighlighted slice
		if spEnd > hlEnd {
			right := sp
			right.Text = sp.Text[hlEnd-spStart:]
			out = append(out, right)
		}
	}
	return out
}

// renderCodexInlineDiffCards renders Codex-style rounded line-numbered diff cards
// with subtle header bars, solid 2.5px red/green left accent bars, soft line washes,
// syntax highlighting, and intra-line character diff highlights.
func (s *desktop) renderCodexInlineDiffCards(_ palette, key string, files []inlineDiffFile) {
	if len(files) == 0 {
		return
	}

	type diffCardColors struct {
		cardBg     style.Color
		hdrBg      style.Color
		cardBorder style.Color
		delRowBg   style.Color
		delAccent  style.Color
		delNumCol  style.Color
		delHlBg    style.Color
		addRowBg   style.Color
		addAccent  style.Color
		addNumCol  style.Color
		addHlBg    style.Color
	}
	colorsFor := func(p palette) diffCardColors {
		if p.Dark {
			return diffCardColors{
				cardBg:     p.PanelOpaque.Mix(style.Hex("#FFFFFF"), 0.025),
				hdrBg:      p.PanelOpaque.Mix(style.Hex("#FFFFFF"), 0.05),
				cardBorder: p.Border.Alpha(0.75),
				delRowBg:   style.RGBA(248, 113, 113, 0.12),
				delAccent:  style.Hex("#F87171"),
				delNumCol:  style.Hex("#FCA5A5"),
				delHlBg:    style.RGBA(248, 113, 113, 0.28),
				addRowBg:   style.RGBA(74, 222, 128, 0.12),
				addAccent:  style.Hex("#4ADE80"),
				addNumCol:  style.Hex("#86EFAC"),
				addHlBg:    style.RGBA(74, 222, 128, 0.26),
			}
		}
		return diffCardColors{
			cardBg:     style.Hex("#FFFFFF"),
			hdrBg:      style.Hex("#F7F7F8"),
			cardBorder: p.BorderSubtle,
			delRowBg:   style.RGBA(239, 68, 68, 0.095),
			delAccent:  style.Hex("#DC2626"),
			delNumCol:  style.Hex("#B91C1C"),
			delHlBg:    style.RGBA(239, 68, 68, 0.24),
			addRowBg:   style.RGBA(34, 197, 94, 0.105),
			addAccent:  style.Hex("#16A34A"),
			addNumCol:  style.Hex("#15803D"),
			addHlBg:    style.RGBA(34, 197, 94, 0.26),
		}
	}

	ui.Column().Key(key+"/diff-cards").Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
		for fi := range files {
			f := &files[fi]
			cardKey := fmt.Sprintf("%s/df-%d", key, fi)
			ui.Column().Key(cardKey).Style(
				style.Width(style.Fill),
				style.Radius(10),
				style.Overflow(style.Clip),
				style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					col := colorsFor(p)
					return style.Of(style.Background(col.cardBg), style.BorderColor(col.cardBorder))
				}),
			).Children(func() {
				// Header strip: `custom_ethtool.go  +1 -1                 [Copy]`
				ui.Row().Style(
					style.Width(style.Fill),
					style.Height(32),
					style.Padding(0, 10, 0, 12),
					style.Gap(8),
					style.Align(style.Center),
					style.BorderWidth(0, 0, 1, 0),
					s.palStyle(func(p palette) style.Attr {
						col := colorsFor(p)
						return style.Of(style.Background(col.hdrBg), style.BorderColor(col.cardBorder))
					}),
				).Children(func() {
					ui.Text(f.FileName).Style(
						style.FontSize(12),
						style.FontWeight(460),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.Shrink(1),
						style.MinWidth(0),
					)
					if f.Added > 0 || f.Removed > 0 {
						ui.Row().Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							if f.Added > 0 {
								ui.Textf("+%d", f.Added).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"),
									style.FontSize(11.5),
									style.FontWeight(500),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffAdd })),
									style.SingleLine(true),
								)
							}
							if f.Removed > 0 {
								ui.Textf("-%d", f.Removed).Style(
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontFeatures("tnum"),
									style.FontSize(11.5),
									style.FontWeight(500),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.DiffDel })),
									style.SingleLine(true),
								)
							}
						})
					}
					ui.Spacer()
					if f.RawDiff != "" {
						action.CopyButton(f.RawDiff, action.CopyButtonProps{Size: ltheme.Small}).Key(cardKey + "/copy")
					}
				})

				// Diff body (horizontally + vertically scrollable with bounded height)
				ui.ScrollView().Key(cardKey+"/scroll").Style(style.MaxHeight(320), style.Width(style.Fill)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Padding(4, 0, 5, 0)).Children(func() {
						for li := range f.Lines {
							ln := &f.Lines[li]
							if ln.Kind == diffLineMeta {
								ui.Row().Style(style.Width(style.Fill), style.Height(20), style.Padding(0, 14, 0, 12), style.Align(style.Center)).Children(func() {
									ui.Text(ln.Text).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(11),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										style.SingleLine(true),
									)
								})
								continue
							}
							row := ui.Row().Style(
								style.Width(style.Fill),
								style.MinHeight(22),
								style.Align(style.Stretch),
								s.palStyle(func(p palette) style.Attr {
									col := colorsFor(p)
									switch ln.Kind {
									case diffLineDel:
										return style.Background(col.delRowBg)
									case diffLineAdd:
										return style.Background(col.addRowBg)
									default:
										return style.Of()
									}
								}),
							)
							row.Children(func() {
								// 2.5px left accent stripe (solid red/green on changed lines, transparent on context)
								ui.Box().Style(
									style.Width(2.5),
									style.NoShrink(true),
									s.palStyle(func(p palette) style.Attr {
										col := colorsFor(p)
										switch ln.Kind {
										case diffLineDel:
											return style.Background(col.delAccent)
										case diffLineAdd:
											return style.Background(col.addAccent)
										default:
											return style.Of()
										}
									}),
								)
								// Line number gutter (right-aligned tabular monospace)
								numStr := ""
								if ln.LineNo > 0 {
									numStr = strconv.Itoa(ln.LineNo)
								}
								ui.Row().Style(style.Width(42), style.Padding(2, 10, 2, 6), style.Justify(style.End), style.Align(style.Center), style.NoShrink(true)).Children(func() {
									ui.Text(numStr).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontFeatures("tnum"),
										style.FontSize(11.5),
										style.TextColor(func() style.Color {
											p := s.pal()
											col := colorsFor(p)
											switch ln.Kind {
											case diffLineDel:
												return col.delNumCol
											case diffLineAdd:
												return col.addNumCol
											default:
												return p.TextSubtle
											}
										}),
										style.SingleLine(true),
									)
								})
								// Syntax-highlighted code line with intra-line diff highlight (left-aligned)
								ui.Row().Style(
									style.Grow(1),
									style.MinWidth(0),
									style.Padding(2, 14, 2, 2),
									style.Justify(style.Start),
									style.Align(style.Center),
									style.Font(func() string { return s.pal().CodeFont }),
									style.FontSize(12),
									style.LineHeight(1.48),
									style.TabSize(4),
								).Children(func() {
									ui.Spans(func() []ui.Span {
										p := s.pal()
										col := colorsFor(p)
										var hlBg style.Color
										switch ln.Kind {
										case diffLineDel:
											hlBg = col.delHlBg
										case diffLineAdd:
											hlBg = col.addHlBg
										}
										return buildHighlightedDiffLineSpans(f.Lang, ln, p.Dark, hlBg)
									}).Style(style.Shrink(1), style.MinWidth(0))
								})
							})
						}
					})
				})
			})
		}
	})
}
