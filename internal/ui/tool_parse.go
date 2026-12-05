package ui

import (
	"fmt"
	"path"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
	"kephal/internal/platform"
)

type toolCategory string

const (
	toolCatRead     toolCategory = "read"
	toolCatSearch   toolCategory = "search"
	toolCatEdit     toolCategory = "edit"
	toolCatCommand  toolCategory = "command"
	toolCatWeb      toolCategory = "web"
	toolCatSubagent toolCategory = "subagent"
	toolCatWait     toolCategory = "wait"
	toolCatTool     toolCategory = "tool"
)

type fileEditStat struct {
	Path    string
	Added   int
	Removed int
}

type cachedEditStats struct {
	raw     string
	files   []fileEditStat
	added   int
	removed int
	isDiff  bool
}

type cachedParsedTool struct {
	runID    string
	runState domain.State
	title    string
	status   string
	text     string
	lang     string
	exitCode *int
	parsed   parsedTool
}

type parsedTool struct {
	Category      toolCategory
	Icon          *ui.SVG
	Label         string
	VerbRunning   string
	VerbDone      string
	Object        string
	ObjectSub     string
	Chip          string
	ResultText    string
	ErrorTitle    string
	ErrorKeyLines []string
	RawCommand    string
	FileKey       string
	ReadFiles     []string
	EditFiles     []fileEditStat
	Added         int
	Removed       int
	IsDiff        bool
	IsVerify      bool
	IsExplore     bool
	IsBenign      bool
	IsRunning     bool
	IsInterrupted bool
	IsRealError   bool
	ExitCode      *int
	Duration      time.Duration
	TestInfo      testSummary
}

func (pt parsedTool) multiFileEdits() []fileEditStat {
	if pt.Category == toolCatEdit && !pt.IsRealError && !pt.IsInterrupted && len(pt.EditFiles) > 1 {
		return pt.EditFiles
	}
	return nil
}

var (
	shellLauncherPrefixRe = regexp.MustCompile(`^(?:/usr/bin/env\s+)?(?:(?:/[^\s]*/)?(?:zsh|bash|sh|fish|dash)|powershell(?:\.exe)?|pwsh(?:\.exe)?|cmd(?:\.exe)?)\s+(?:-(?:l?c|Command)|/c)\s+`)
	exitCodeParenRe       = regexp.MustCompile(`\((\-?\d+)\)\s*$`)
)

// unwrapShellCommand strips authentic leading shell launcher wrappers including
// quoted Windows paths, doubled backslashes, and PowerShell UTF-8 preambles.
func unwrapShellCommand(raw string) string {
	return unwrapShellCommandV3(raw)
}

func unescapeShellDoubleQuoted(s string) string {
	if !strings.ContainsRune(s, '\\') {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) {
			switch s[i+1] {
			case '"', '\\', '$', '`':
				b.WriteByte(s[i+1])
				i++
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// countShellCommandLines counts distinct top-level non-empty command lines
// outside quotes and heredocs so compound multi-command scripts are labeled cleanly.
func countShellCommandLines(cmd string) int {
	lines := strings.Split(cmd, "\n")
	count := 0
	var inSingle, inDouble bool
	heredocDelim := ""
	for _, raw := range lines {
		trimmed := strings.TrimSpace(raw)
		if heredocDelim != "" {
			if trimmed == heredocDelim || strings.HasPrefix(trimmed, heredocDelim+" ") || strings.HasPrefix(trimmed, heredocDelim+"|") || strings.HasPrefix(trimmed, heredocDelim+";") {
				heredocDelim = ""
			}
			continue
		}
		if !inSingle && !inDouble {
			if trimmed == "" || strings.HasPrefix(trimmed, "#") {
				continue
			}
			count++
			// PowerShell here-strings (`@'` ... `'@` and `@"` ... `"@`)
			if strings.HasSuffix(trimmed, "@'") {
				heredocDelim = "'@"
				continue
			}
			if strings.HasSuffix(trimmed, `@"`) {
				heredocDelim = `"@`
				continue
			}
			if idx := strings.Index(trimmed, "<<"); idx >= 0 {
				rest := strings.TrimSpace(trimmed[idx+2:])
				rest = strings.TrimLeft(rest, "-")
				rest = strings.TrimSpace(rest)
				if fields := strings.Fields(rest); len(fields) > 0 {
					delim := strings.Trim(fields[0], `"'`)
					if delim != "" {
						heredocDelim = delim
						continue
					}
				}
			}
		}
		escaped := false
		for i := 0; i < len(raw); i++ {
			ch := raw[i]
			if escaped {
				escaped = false
				continue
			}
			if ch == '\\' && !inSingle {
				escaped = true
				continue
			}
			if ch == '\'' && !inDouble {
				inSingle = !inSingle
			} else if ch == '"' && !inSingle {
				inDouble = !inDouble
			}
		}
	}
	return count
}

func cleanSearchPattern(raw string) string {
	s := strings.TrimSpace(raw)
	for strings.Contains(s, `\\`) {
		s = strings.ReplaceAll(s, `\\`, `\`)
	}
	s = strings.Trim(s, `"'`)
	return truncateInline(s, 30)
}

func cleanInlineCommandPreview(seg string, maxRunes int) string {
	s := strings.TrimSpace(seg)
	s = strings.TrimLeft(s, `"'`)
	s = truncateInline(s, maxRunes)
	// Avoid leaving a dangling unclosed quote right before the ellipsis.
	if strings.HasSuffix(s, "…") {
		body := strings.TrimSuffix(s, "…")
		if strings.Count(body, "'")%2 == 1 {
			if idx := strings.LastIndexByte(body, '\''); idx > 0 {
				body = strings.TrimSpace(body[:idx])
			}
		}
		if strings.Count(body, `"`)%2 == 1 {
			if idx := strings.LastIndexByte(body, '"'); idx > 0 {
				body = strings.TrimSpace(body[:idx])
			}
		}
		if body != "" {
			s = body + "…"
		}
	}
	return s
}

// firstShellSegment returns the primary executable segment of a shell command
// (ignoring leading env assignments and trailing pipes/heredocs).
func firstShellSegment(cmd string) string {
	s := strings.TrimSpace(cmd)
	if idx := strings.IndexByte(s, '\n'); idx >= 0 {
		s = strings.TrimSpace(s[:idx])
	}
	// Strip leading `cd <dir> &&` or `cd <dir> ;`
	if strings.HasPrefix(s, "cd ") {
		if idx := strings.Index(s, "&&"); idx >= 0 {
			s = strings.TrimSpace(s[idx+2:])
		} else if idx := strings.IndexByte(s, ';'); idx >= 0 {
			s = strings.TrimSpace(s[idx+1:])
		}
	}
	// Take first segment before unquoted pipe `|` or `&&` or `;`
	var inSingle, inDouble, escaped bool
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if escaped {
			escaped = false
			continue
		}
		if ch == '\\' && !inSingle {
			escaped = true
			continue
		}
		if ch == '\'' && !inDouble {
			inSingle = !inSingle
			continue
		}
		if ch == '"' && !inSingle {
			inDouble = !inDouble
			continue
		}
		if inSingle || inDouble {
			continue
		}
		if ch == '|' || ch == ';' {
			return strings.TrimSpace(s[:i])
		}
		if ch == '&' && i+1 < len(s) && s[i+1] == '&' {
			return strings.TrimSpace(s[:i])
		}
	}
	return s
}

func tokenizeShellWords(segment string) []string {
	words, _ := shellSummaryWords(segment, false)
	return words
}

// Read summaries can resolve static brace lists. Keep quote and escape
// information until that point so a literal "{a,b}" remains one filename.
func shellSummaryWords(segment string, readPaths bool) ([]string, bool) {
	var tokens []string
	var cur strings.Builder
	var braces []int
	var inSingle, inDouble, escaped bool
	var redirectTarget, quotedWord bool
	flush := func() bool {
		if cur.Len() > 0 || readPaths && quotedWord {
			word := cur.String()
			if redirectTarget {
				redirectTarget = false
			} else if len(braces) != 0 {
				alts, ok := expandReadBraces(word, braces)
				if !ok || len(tokens)+len(alts) > 256 {
					return false
				}
				tokens = append(tokens, alts...)
			} else {
				tokens = append(tokens, word)
			}
			braces = braces[:0]
			cur.Reset()
		}
		quotedWord = false
		return true
	}
	for i := 0; i < len(segment); i++ {
		ch := segment[i]
		if escaped {
			cur.WriteByte(ch)
			escaped = false
			continue
		}
		if ch == '\\' && !inSingle {
			quotedWord = true
			if readPaths && inDouble && i+1 < len(segment) && !strings.ContainsRune("\\\"$`\n", rune(segment[i+1])) {
				cur.WriteByte(ch)
				continue
			}
			escaped = true
			continue
		}
		if ch == '\'' && !inDouble {
			quotedWord = true
			inSingle = !inSingle
			continue
		}
		if ch == '"' && !inSingle {
			quotedWord = true
			inDouble = !inDouble
			continue
		}
		if !inSingle && !inDouble && (ch == ' ' || ch == '\t') {
			if !flush() {
				return nil, false
			}
			continue
		}
		if readPaths && !inSingle && !inDouble && ch == '>' {
			// An adjacent, unquoted decimal number is a file descriptor.
			if fd := cur.String(); fd != "" && !quotedWord && strings.Trim(fd, "0123456789") == "" {
				cur.Reset()
			} else if !flush() {
				return nil, false
			}
			if i+1 < len(segment) && strings.ContainsRune(">&|", rune(segment[i+1])) {
				i++
			}
			redirectTarget = true
			continue
		}
		if readPaths && !inSingle && !redirectTarget {
			if ch == '$' || ch == '`' {
				return nil, false
			}
			if !inDouble {
				switch ch {
				case '{', '}', ',':
					braces = append(braces, cur.Len())
				case '*', '?', '[', '<':
					return nil, false
				}
			}
		}
		cur.WriteByte(ch)
	}
	if readPaths && (inSingle || inDouble || escaped) || !flush() || readPaths && redirectTarget {
		return nil, false
	}
	// Drop leading KEY=VALUE env assignments
	start := 0
	for start < len(tokens) && strings.Contains(tokens[start], "=") && !strings.HasPrefix(tokens[start], "-") {
		start++
	}
	if start > 0 && start < len(tokens) {
		tokens = tokens[start:]
	}
	return tokens, true
}

// marks are offsets of unquoted punctuation in this word. Each open brace
// saves its prefix, and each comma starts a new alternative at that level.
func expandReadBraces(word string, marks []int) ([]string, bool) {
	const limit = 64
	if len(word) > 4096 || len(marks) > 128 {
		return nil, false
	}
	type group struct{ prefix, choices []string }
	var stack []group
	paths := []string{""}
	appendText := func(s string) {
		for i := range paths {
			paths[i] += s
		}
	}
	start := 0
	for _, i := range marks {
		appendText(word[start:i])
		start = i + 1
		switch word[i] {
		case '{':
			stack = append(stack, group{prefix: paths})
			paths = []string{""}
		case ',':
			if len(stack) == 0 {
				appendText(",")
				continue
			}
			g := &stack[len(stack)-1]
			if len(g.choices)+len(paths) > limit {
				return nil, false
			}
			g.choices = append(g.choices, paths...)
			paths = []string{""}
		case '}':
			if len(stack) == 0 {
				appendText("}")
				continue
			}
			g := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			if len(g.choices) == 0 {
				for i, p := range paths {
					if strings.Contains(p, "..") {
						return nil, false // Range expansion depends on the shell.
					}
					paths[i] = "{" + p + "}"
				}
			}
			choices := append(g.choices, paths...)
			if len(g.prefix)*len(choices) > limit {
				return nil, false
			}
			paths = make([]string, 0, len(g.prefix)*len(choices))
			for _, prefix := range g.prefix {
				for _, choice := range choices {
					paths = append(paths, prefix+choice)
				}
			}
		}
	}
	if len(stack) != 0 {
		return nil, false
	}
	appendText(word[start:])
	return paths, true
}

func shortBasePath(raw string) string {
	s := strings.TrimSpace(strings.Trim(raw, `"'`))
	s = strings.ReplaceAll(s, `\`, `/`)
	s = strings.TrimRight(s, "/")
	if s == "" || s == "." {
		return ""
	}
	return path.Base(s)
}

func compactPathTail(raw string) string {
	s := strings.TrimSpace(strings.Trim(raw, `"'`))
	s = strings.ReplaceAll(s, `\`, `/`)
	s = strings.TrimRight(s, "/")
	if s == "" || s == "." {
		return ""
	}
	parts := strings.Split(s, "/")
	if len(parts) <= 2 {
		return s
	}
	return strings.Join(parts[len(parts)-2:], "/")
}

func truncateInline(s string, maxRunes int) string {
	s = strings.TrimSpace(strings.ReplaceAll(strings.ReplaceAll(s, "\r", " "), "\n", " "))
	for strings.Contains(s, "  ") {
		s = strings.ReplaceAll(s, "  ", " ")
	}
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	return strings.TrimSpace(string(runes[:max(1, maxRunes-1)])) + "…"
}

func parseExitCode(status string) *int {
	m := exitCodeParenRe.FindStringSubmatch(status)
	if len(m) != 2 {
		return nil
	}
	v, err := strconv.Atoi(m[1])
	if err != nil {
		return nil
	}
	return &v
}

func extractJSONField(raw string, keys ...string) string {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(trimmed, "{") {
		return ""
	}
	var obj map[string]any
	if err := json.NewDecoder(strings.NewReader(trimmed)).Decode(&obj); err != nil {
		return strings.TrimSpace(extractPartialJSONString(trimmed, keys...))
	}
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			if str, ok := v.(string); ok && strings.TrimSpace(str) != "" {
				return strings.TrimSpace(str)
			}
		}
	}
	lowerObj := make(map[string]string, len(obj))
	for k, v := range obj {
		if str, ok := v.(string); ok && strings.TrimSpace(str) != "" {
			lowerObj[strings.ToLower(k)] = strings.TrimSpace(str)
		}
	}
	for _, k := range keys {
		if str := lowerObj[strings.ToLower(k)]; str != "" {
			return str
		}
	}
	return ""
}

// extractPartialJSONString extracts a string property from incomplete streaming
// JSON (such as Anthropic `input_json_delta` chunks before the closing `}`).
func extractPartialJSONString(raw string, keys ...string) string {
	lowerRaw := strings.ToLower(raw)
	for _, key := range keys {
		needle := `"` + strings.ToLower(key) + `"`
		idx := strings.Index(lowerRaw, needle)
		if idx < 0 {
			continue
		}
		rest := raw[idx+len(needle):]
		colon := strings.IndexByte(rest, ':')
		if colon < 0 {
			continue
		}
		rest = strings.TrimLeft(rest[colon+1:], " \t\r\n")
		if !strings.HasPrefix(rest, `"`) {
			continue
		}
		var out strings.Builder
		escaped := false
		for i := 1; i < len(rest); i++ {
			ch := rest[i]
			if escaped {
				switch ch {
				case 'n':
					out.WriteByte('\n')
				case 'r':
					out.WriteByte('\r')
				case 't':
					out.WriteByte('\t')
				case '"', '\\', '/':
					out.WriteByte(ch)
				default:
					out.WriteByte(ch)
				}
				escaped = false
				continue
			}
			if ch == '\\' {
				escaped = true
				continue
			}
			if ch == '"' {
				break
			}
			out.WriteByte(ch)
		}
		if out.Len() > 0 {
			return out.String()
		}
	}
	return ""
}

func extractChangedFileNames(diffText string) []string {
	stats, _, _ := parseUnifiedDiffEditStats(diffText)
	if len(stats) == 0 {
		return nil
	}
	files := make([]string, 0, len(stats))
	for _, st := range stats {
		if st.Path != "" {
			files = append(files, st.Path)
		}
	}
	return files
}

func normalizeEditFileKey(raw string) string {
	s := strings.TrimSpace(strings.Trim(raw, `"'`))
	s = strings.ReplaceAll(s, `\`, `/`)
	return s
}

func unifiedDiffHeaderPath(header, prefix string) string {
	name, _, _ := strings.Cut(header[4:], "\t")
	name = strings.TrimSpace(name)
	if strings.HasPrefix(name, "\"") {
		if unquoted, err := strconv.Unquote(name); err == nil {
			name = unquoted
		}
	}
	if name == "/dev/null" {
		return ""
	}
	return strings.TrimPrefix(name, prefix)
}

// parseUnifiedDiffEditStats parses Codex `File changes` blocks (path header + unified diff)
// as well as standard git unified diffs into per-file +added/-removed line counts.
func parseUnifiedDiffEditStats(diffText string) ([]fileEditStat, int, int) {
	if strings.TrimSpace(diffText) == "" {
		return nil, 0, 0
	}
	var files []fileEditStat
	indexByPath := make(map[string]int, 4)
	curIdx := -1
	totalAdded, totalRemoved := 0, 0
	prevBlank := true
	bareHeader := false
	oldPath := ""

	ensureFile := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		key := normalizeEditFileKey(p)
		if idx, ok := indexByPath[key]; ok {
			curIdx = idx
			return
		}
		indexByPath[key] = len(files)
		curIdx = len(files)
		files = append(files, fileEditStat{Path: p})
	}

	for _, rawLine := range strings.Split(diffText, "\n") {
		line := strings.TrimSuffix(rawLine, "\r")
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			prevBlank = true
			continue
		}
		switch {
		case strings.HasPrefix(line, "diff --git "):
			if !bareHeader {
				curIdx = -1
			}
			oldPath, prevBlank = "", false
			continue
		case strings.HasPrefix(line, "--- "):
			oldPath, prevBlank = unifiedDiffHeaderPath(line, "a/"), false
			continue
		case strings.HasPrefix(line, "index "),
			strings.HasPrefix(line, "new file mode"),
			strings.HasPrefix(line, "deleted file mode"),
			strings.HasPrefix(line, "old mode"),
			strings.HasPrefix(line, "new mode"),
			strings.HasPrefix(line, "rename from "),
			strings.HasPrefix(line, "rename to "),
			strings.HasPrefix(line, "similarity index "),
			strings.HasPrefix(line, "Binary files "),
			strings.HasPrefix(line, `\ No newline`):
			prevBlank = false
			continue
		case strings.HasPrefix(line, "@@"):
			bareHeader, prevBlank = false, false
			continue
		case strings.HasPrefix(line, "+++ "):
			if curIdx < 0 {
				p := unifiedDiffHeaderPath(line, "b/")
				if p == "" {
					p = oldPath
				}
				ensureFile(p)
			}
			prevBlank = false
			continue
		case strings.HasPrefix(line, "+"):
			bareHeader = false
			totalAdded++
			if curIdx >= 0 {
				files[curIdx].Added++
			}
			prevBlank = false
			continue
		case strings.HasPrefix(line, "-"):
			bareHeader = false
			totalRemoved++
			if curIdx >= 0 {
				files[curIdx].Removed++
			}
			prevBlank = false
			continue
		case strings.HasPrefix(line, " "):
			prevBlank = false
			continue
		}
		if prevBlank || curIdx < 0 {
			ensureFile(trimmed)
			bareHeader, oldPath = true, ""
		}
		prevBlank = false
	}
	return files, totalAdded, totalRemoved
}

func splitDiffLines(s string) []string {
	if s == "" {
		return nil
	}
	norm := strings.ReplaceAll(s, "\r\n", "\n")
	norm = strings.TrimSuffix(norm, "\n")
	if norm == "" {
		return []string{""}
	}
	return strings.Split(norm, "\n")
}

func countTextLines(s string) int {
	return len(splitDiffLines(s))
}

// diffBlockLines estimates minimal added/removed lines between oldStr and newStr by
// stripping common prefix/suffix lines and running LCS on bounded hunks so context
// lines around a 1-line edit do not inflate the line count.
func diffBlockLines(oldStr, newStr string) (added, removed int) {
	a := splitDiffLines(oldStr)
	b := splitDiffLines(newStr)
	if len(a) == 0 {
		return len(b), 0
	}
	if len(b) == 0 {
		return 0, len(a)
	}
	for len(a) > 0 && len(b) > 0 && a[0] == b[0] {
		a = a[1:]
		b = b[1:]
	}
	for len(a) > 0 && len(b) > 0 && a[len(a)-1] == b[len(b)-1] {
		a = a[:len(a)-1]
		b = b[:len(b)-1]
	}
	if len(a) == 0 {
		return len(b), 0
	}
	if len(b) == 0 {
		return 0, len(a)
	}
	if len(a)*len(b) <= 40_000 {
		prev := make([]int, len(b)+1)
		curr := make([]int, len(b)+1)
		for i := 1; i <= len(a); i++ {
			clear(curr)
			for j := 1; j <= len(b); j++ {
				if a[i-1] == b[j-1] {
					curr[j] = prev[j-1] + 1
				} else if prev[j] >= curr[j-1] {
					curr[j] = prev[j]
				} else {
					curr[j] = curr[j-1]
				}
			}
			prev, curr = curr, prev
		}
		lcs := prev[len(b)]
		return len(b) - lcs, len(a) - lcs
	}
	// Multiset fallback for very large edits.
	counts := make(map[string]int, len(a))
	for _, line := range a {
		counts[line]++
	}
	common := 0
	for _, line := range b {
		if counts[line] > 0 {
			counts[line]--
			common++
		}
	}
	return len(b) - common, len(a) - common
}

func jsonRawStringField(obj map[string]any, keys ...string) (string, bool) {
	if len(obj) == 0 {
		return "", false
	}
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			if s, ok := v.(string); ok {
				return s, true
			}
		}
	}
	for k, v := range obj {
		lk := strings.ToLower(k)
		for _, want := range keys {
			if lk == strings.ToLower(want) {
				if s, ok := v.(string); ok {
					return s, true
				}
			}
		}
	}
	return "", false
}

var agyEditSummaryRe = regexp.MustCompile(`\(\+(\d+)\s*/\s*-(\d+)\s+lines?\)`)

func retainedEditPath(raw string) string {
	dec := json.NewDecoder(strings.NewReader(raw))
	if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
		return ""
	}
	for dec.More() {
		key, err := dec.Token()
		if err != nil {
			break
		}
		name, _ := key.(string)
		switch strings.ToLower(name) {
		case "path", "file_path", "filepath", "targetfile", "target_file":
			var path string
			if dec.Decode(&path) == nil {
				return strings.TrimSpace(path)
			}
			return ""
		default:
			var value json.RawMessage
			if dec.Decode(&value) != nil {
				return ""
			}
		}
	}
	return ""
}

// extractJSONEditStats computes file path and +added/-removed line counts for
// Claude (`Edit`, `Write`, `MultiEdit`) and AGY (`edit_file`, `write_file`,
// `replace_file_content`, `multi_replace_file_content`) JSON payloads, including
// partial streaming JSON chunks (`input_json_delta`).
func extractJSONEditStats(raw string) ([]fileEditStat, int, int, bool) {
	obj, trailing := splitLeadingJSONObject(raw)
	if obj == nil {
		trimmed := strings.TrimSpace(raw)
		if !strings.HasPrefix(trimmed, "{") {
			return nil, 0, 0, false
		}
		if strings.HasSuffix(trimmed, domain.TruncatedOutputSuffix) {
			// A clipped journal entry cannot provide complete line totals.
			if fp := retainedEditPath(trimmed); fp != "" {
				return []fileEditStat{{Path: fp}}, 0, 0, false
			}
			return nil, 0, 0, false
		}
		// Partial streaming JSON fallback (e.g. Claude `input_json_delta` mid-edit).
		fp := strings.TrimSpace(extractPartialJSONString(trimmed, "file_path", "filePath", "path", "targetFile", "target_file"))
		oldStr := extractPartialJSONString(trimmed, "old_string", "oldString", "oldText", "Target", "TargetContent")
		newStr := extractPartialJSONString(trimmed, "new_string", "newString", "newText", "Replacement", "ReplacementContent")
		added, removed := 0, 0
		if oldStr != "" || newStr != "" {
			added, removed = diffBlockLines(oldStr, newStr)
		} else if content := extractPartialJSONString(trimmed, "content", "Content", "CodeContent"); content != "" {
			added = countTextLines(content)
		}
		var files []fileEditStat
		if fp != "" {
			files = []fileEditStat{{Path: fp, Added: added, Removed: removed}}
		}
		return files, added, removed, false
	}
	fp := jsonStringField(obj, "file_path", "filePath", "path", "targetFile", "target_file")
	added, removed := 0, 0
	hasStructuredEdit := false

	if edits, ok := obj["edits"].([]any); ok && len(edits) > 0 {
		hasStructuredEdit = true
		for _, item := range edits {
			if m, ok := item.(map[string]any); ok {
				oldStr, _ := jsonRawStringField(m, "old_string", "oldString", "oldText", "target")
				newStr, _ := jsonRawStringField(m, "new_string", "newString", "newText", "replacement")
				a, r := diffBlockLines(oldStr, newStr)
				added += a
				removed += r
			}
		}
	} else if chunks, ok := obj["ReplacementChunks"].([]any); ok && len(chunks) > 0 {
		hasStructuredEdit = true
		for _, item := range chunks {
			if m, ok := item.(map[string]any); ok {
				oldStr, _ := jsonRawStringField(m, "TargetContent", "targetContent", "target")
				newStr, _ := jsonRawStringField(m, "ReplacementContent", "replacementContent", "replacement")
				a, r := diffBlockLines(oldStr, newStr)
				added += a
				removed += r
			}
		}
	} else {
		oldStr, hasOld := jsonRawStringField(obj, "old_string", "oldString", "oldText", "Target", "TargetContent", "targetContent")
		newStr, hasNew := jsonRawStringField(obj, "new_string", "newString", "newText", "Replacement", "ReplacementContent", "replacementContent")
		if hasOld || hasNew {
			hasStructuredEdit = true
			added, removed = diffBlockLines(oldStr, newStr)
		} else if content, hasContent := jsonRawStringField(obj, "content", "Content", "CodeContent", "codeContent"); hasContent {
			hasStructuredEdit = true
			added = max(countTextLines(content), jsonIntField(obj, domain.WritePreviewLinesKey))
		}
	}

	trailingHasDiff := strings.Contains(trailing, "\n+") || strings.Contains(trailing, "\n-")
	if added == 0 && removed == 0 && trailing != "" {
		if trailingHasDiff {
			tFiles, ta, tr := parseUnifiedDiffEditStats(trailing)
			if ta > 0 || tr > 0 {
				if len(tFiles) > 0 && fp == "" {
					return tFiles, ta, tr, true
				}
				added, removed = ta, tr
			}
		}
		if added == 0 && removed == 0 {
			if m := agyEditSummaryRe.FindStringSubmatch(trailing); len(m) == 3 {
				if a, err := strconv.Atoi(m[1]); err == nil {
					added = a
				}
				if r, err := strconv.Atoi(m[2]); err == nil {
					removed = r
				}
			}
		}
	}

	isDiff := hasStructuredEdit || trailingHasDiff
	var files []fileEditStat
	if fp != "" {
		files = []fileEditStat{{Path: fp, Added: added, Removed: removed}}
	}
	return files, added, removed, isDiff
}

// buildUnifiedDiffLines produces compact unified diff lines (` `, `-`, `+`, and `@@`
// separators) between oldStr and newStr with up to 3 lines of surrounding context.
func buildUnifiedDiffLines(oldStr, newStr string) []string {
	a := splitDiffLines(oldStr)
	b := splitDiffLines(newStr)
	if len(a) == 0 && len(b) == 0 {
		return nil
	}
	if len(a) == 0 {
		out := make([]string, 0, len(b))
		for _, line := range b {
			out = append(out, "+"+line)
		}
		return out
	}
	if len(b) == 0 {
		out := make([]string, 0, len(a))
		for _, line := range a {
			out = append(out, "-"+line)
		}
		return out
	}

	prefix := 0
	for prefix < len(a) && prefix < len(b) && a[prefix] == b[prefix] {
		prefix++
	}
	suffix := 0
	for suffix < len(a)-prefix && suffix < len(b)-prefix && a[len(a)-1-suffix] == b[len(b)-1-suffix] {
		suffix++
	}
	if prefix+suffix == len(a) && prefix+suffix == len(b) {
		return nil
	}

	type diffOp struct {
		kind byte // ' ', '-', '+'
		line string
	}
	midA := a[prefix : len(a)-suffix]
	midB := b[prefix : len(b)-suffix]

	ops := make([]diffOp, 0, len(a)+len(b))
	for i := 0; i < prefix; i++ {
		ops = append(ops, diffOp{kind: ' ', line: a[i]})
	}

	if len(midA) == 0 {
		for _, line := range midB {
			ops = append(ops, diffOp{kind: '+', line: line})
		}
	} else if len(midB) == 0 {
		for _, line := range midA {
			ops = append(ops, diffOp{kind: '-', line: line})
		}
	} else if len(midA)*len(midB) <= 40_000 {
		m, n := len(midA), len(midB)
		dp := make([][]int, m+1)
		for i := range dp {
			dp[i] = make([]int, n+1)
		}
		for i := m - 1; i >= 0; i-- {
			for j := n - 1; j >= 0; j-- {
				if midA[i] == midB[j] {
					dp[i][j] = dp[i+1][j+1] + 1
				} else if dp[i+1][j] >= dp[i][j+1] {
					dp[i][j] = dp[i+1][j]
				} else {
					dp[i][j] = dp[i][j+1]
				}
			}
		}
		i, j := 0, 0
		for i < m && j < n {
			if midA[i] == midB[j] {
				ops = append(ops, diffOp{kind: ' ', line: midA[i]})
				i++
				j++
			} else if dp[i+1][j] >= dp[i][j+1] {
				ops = append(ops, diffOp{kind: '-', line: midA[i]})
				i++
			} else {
				ops = append(ops, diffOp{kind: '+', line: midB[j]})
				j++
			}
		}
		for i < m {
			ops = append(ops, diffOp{kind: '-', line: midA[i]})
			i++
		}
		for j < n {
			ops = append(ops, diffOp{kind: '+', line: midB[j]})
			j++
		}
	} else {
		for _, line := range midA {
			ops = append(ops, diffOp{kind: '-', line: line})
		}
		for _, line := range midB {
			ops = append(ops, diffOp{kind: '+', line: line})
		}
	}

	for i := len(a) - suffix; i < len(a); i++ {
		ops = append(ops, diffOp{kind: ' ', line: a[i]})
	}

	// Keep up to 3 context lines around changes and insert `@@` between distant hunks.
	const ctxLines = 3
	keep := make([]bool, len(ops))
	for i, op := range ops {
		if op.kind == ' ' {
			continue
		}
		lo := max(0, i-ctxLines)
		hi := min(len(ops)-1, i+ctxLines)
		for k := lo; k <= hi; k++ {
			keep[k] = true
		}
	}
	out := make([]string, 0, len(ops))
	inHunk := false
	for i, op := range ops {
		if !keep[i] {
			if inHunk {
				inHunk = false
			}
			continue
		}
		if !inHunk && len(out) > 0 {
			out = append(out, "@@")
		}
		inHunk = true
		out = append(out, string(op.kind)+op.line)
	}
	return out
}

func jsonIntField(obj map[string]any, keys ...string) int {
	if len(obj) == 0 {
		return 0
	}
	for _, k := range keys {
		if v, ok := obj[k]; ok {
			if f, ok := v.(float64); ok && f > 0 {
				return int(f)
			}
		}
	}
	return 0
}

// formatJSONEditAsDiff converts structured JSON edit/write tool payloads (AGY edit_file /
// write_file / replace_file_content / multi_replace_file_content, Claude Edit / Write /
// MultiEdit) into clean unified diff text suitable for syntax-highlighted inspection.
func formatJSONEditAsDiff(raw string) (string, bool) {
	const maxDiffLines = 400
	obj, trailing := splitLeadingJSONObject(raw)
	if obj == nil {
		return "", false
	}
	fp := jsonStringField(obj, "file_path", "filePath", "path", "targetFile", "target_file")
	var lines []string
	omitted := 0

	appendHunk := func(header string, hunk []string) {
		if len(hunk) == 0 {
			return
		}
		if header != "" {
			lines = append(lines, header)
		}
		lines = append(lines, hunk...)
	}

	if edits, ok := obj["edits"].([]any); ok && len(edits) > 0 {
		for idx, item := range edits {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			oldStr, _ := jsonRawStringField(m, "old_string", "oldString", "oldText", "target")
			newStr, _ := jsonRawStringField(m, "new_string", "newString", "newText", "replacement")
			hdr := ""
			if len(edits) > 1 {
				hdr = fmt.Sprintf("@@ #%d @@", idx+1)
			}
			appendHunk(hdr, buildUnifiedDiffLines(oldStr, newStr))
		}
	} else if chunks, ok := obj["ReplacementChunks"].([]any); ok && len(chunks) > 0 {
		for idx, item := range chunks {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			oldStr, _ := jsonRawStringField(m, "TargetContent", "targetContent", "target")
			newStr, _ := jsonRawStringField(m, "ReplacementContent", "replacementContent", "replacement")
			start := jsonIntField(m, "StartLine", "start_line", "startLine")
			end := jsonIntField(m, "EndLine", "end_line", "endLine")
			hdr := ""
			if start > 0 && end >= start {
				hdr = fmt.Sprintf("@@ L%d-%d @@", start, end)
			} else if len(chunks) > 1 {
				hdr = fmt.Sprintf("@@ #%d @@", idx+1)
			}
			appendHunk(hdr, buildUnifiedDiffLines(oldStr, newStr))
		}
	} else {
		oldStr, hasOld := jsonRawStringField(obj, "old_string", "oldString", "oldText", "Target", "TargetContent", "targetContent")
		newStr, hasNew := jsonRawStringField(obj, "new_string", "newString", "newText", "Replacement", "ReplacementContent", "replacementContent")
		if hasOld || hasNew {
			start := jsonIntField(obj, "StartLine", "start_line", "startLine")
			end := jsonIntField(obj, "EndLine", "end_line", "endLine")
			hdr := ""
			if start > 0 && end >= start {
				hdr = fmt.Sprintf("@@ L%d-%d @@", start, end)
			}
			appendHunk(hdr, buildUnifiedDiffLines(oldStr, newStr))
		} else if content, hasContent := jsonRawStringField(obj, "content", "Content", "CodeContent", "codeContent"); hasContent {
			if fp != "" {
				lines = append(lines, "+++ b/"+shortBasePath(fp))
			}
			for _, l := range splitDiffLines(content) {
				lines = append(lines, "+"+l)
			}
			omitted = max(0, jsonIntField(obj, domain.WritePreviewLinesKey)-countTextLines(content))
		}
	}

	if len(lines) == 0 {
		trimmedTrail := strings.TrimSpace(trailing)
		if trimmedTrail != "" && (strings.Contains(trailing, "\n+") || strings.Contains(trailing, "\n-")) {
			return trimmedTrail, true
		}
		return "", false
	}

	if len(lines) > maxDiffLines {
		omitted += len(lines) - maxDiffLines
		lines = lines[:maxDiffLines]
	}
	if omitted > 0 {
		lines = append(lines, fmt.Sprintf("... (+%d more lines)", omitted))
	}
	return strings.Join(lines, "\n"), true
}

// formatEditEntriesAsDiff merges one or more edit entries (such as consecutive edits merged
// into a `×N` step) into a unified diff suitable for the expanded inspector.
func formatEditEntriesAsDiff(entries []domain.Entry) (string, bool) {
	if len(entries) == 0 {
		return "", false
	}
	var sections []string
	for idx, entry := range entries {
		fixed := strings.Trim(platform.RepairMojibake(entry.Text), "\r\n")
		if strings.TrimSpace(fixed) == "" {
			continue
		}
		var sec string
		if strings.HasPrefix(strings.TrimSpace(fixed), "{") {
			d, ok := formatJSONEditAsDiff(fixed)
			if !ok {
				continue
			}
			sec = d
			if strings.HasPrefix(strings.ToLower(strings.TrimSpace(entry.Status)), "failed") {
				if _, trailing := splitLeadingJSONObject(fixed); strings.TrimSpace(trailing) != "" {
					sec += "\n" + strings.TrimSpace(trailing)
				}
			}
		} else if strings.Contains(fixed, "\n+") || strings.Contains(fixed, "\n-") || strings.HasPrefix(fixed, "+++ ") || strings.HasPrefix(fixed, "--- ") || strings.HasPrefix(fixed, "diff --git ") {
			sec = fixed
		} else {
			continue
		}
		if len(entries) > 1 {
			_, a, r, _ := extractJSONEditStats(fixed)
			if a == 0 && r == 0 && !strings.HasPrefix(strings.TrimSpace(fixed), "{") {
				_, a, r = parseUnifiedDiffEditStats(fixed)
			}
			hdr := fmt.Sprintf("@@ #%d @@", idx+1)
			if a > 0 || r > 0 {
				hdr = fmt.Sprintf("@@ #%d (+%d -%d) @@", idx+1, a, r)
			}
			sec = hdr + "\n" + sec
		}
		sections = append(sections, sec)
	}
	if len(sections) == 0 {
		return "", false
	}
	return strings.Join(sections, "\n\n"), true
}

func (s *desktop) cachedEditStatsFor(e domain.Entry, isFileChanges bool) cachedEditStats {
	if e.ID != "" && s.editStatsCache != nil {
		if prev, ok := s.editStatsCache[e.ID]; ok && prev.raw == e.Text {
			return prev
		}
	}
	var res cachedEditStats
	res.raw = e.Text
	trimmed := strings.TrimSpace(e.Text)
	if isFileChanges || !strings.HasPrefix(trimmed, "{") {
		files, added, removed := parseUnifiedDiffEditStats(e.Text)
		res.files = files
		res.added = added
		res.removed = removed
		res.isDiff = isFileChanges || added > 0 || removed > 0 || strings.Contains(e.Text, "\n+") || strings.Contains(e.Text, "\n-")
	}
	if len(res.files) == 0 && res.added == 0 && res.removed == 0 && strings.HasPrefix(trimmed, "{") {
		files, added, removed, isDiff := extractJSONEditStats(e.Text)
		res.files = files
		res.added = added
		res.removed = removed
		res.isDiff = isDiff
	}
	if e.ID != "" {
		if s.editStatsCache == nil {
			s.editStatsCache = make(map[string]cachedEditStats, 32)
		}
		s.editStatsCache[e.ID] = res
	}
	return res
}

func extractLineRangeFromJSON(raw string) string {
	obj, _ := splitLeadingJSONObject(raw)
	if obj == nil {
		return ""
	}
	numField := func(keys ...string) (int, bool) {
		for _, k := range keys {
			if v, ok := obj[k]; ok {
				if f, ok := v.(float64); ok && f > 0 {
					return int(f), true
				}
			}
		}
		return 0, false
	}
	if start, ok := numField("StartLine", "start_line", "startLine"); ok {
		if end, ok2 := numField("EndLine", "end_line", "endLine"); ok2 && end >= start {
			return fmt.Sprintf("L%d–%d", start, end)
		}
		return fmt.Sprintf("L%d+", start)
	}
	if off, ok := numField("offset", "Offset"); ok {
		if lim, ok2 := numField("limit", "Limit"); ok2 && lim > 0 {
			return fmt.Sprintf("L%d–%d", off, off+lim-1)
		}
		return fmt.Sprintf("L%d+", off)
	}
	return ""
}

func formatMCPObjectTitle(title string) (string, bool) {
	t := strings.TrimSpace(title)
	if strings.Contains(t, " / ") {
		return t, true
	}
	low := strings.ToLower(t)
	if rest, ok := strings.CutPrefix(low, "mcp_"); ok {
		if idx := strings.IndexByte(rest, '_'); idx > 0 && idx+1 < len(rest) {
			return rest[:idx] + " / " + rest[idx+1:], true
		}
		return rest, true
	}
	return "", false
}
