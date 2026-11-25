package ui

import (
	"encoding/json"
	"fmt"
	"math"
	"path"
	"regexp"
	"strconv"
	"strings"
	"time"

	"vortex/internal/domain"
	"vortex/internal/platform"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/motion"
)

type toolCategory string

const (
	toolCatRead     toolCategory = "read"
	toolCatSearch   toolCategory = "search"
	toolCatEdit     toolCategory = "edit"
	toolCatCommand  toolCategory = "command"
	toolCatWeb      toolCategory = "web"
	toolCatSubagent toolCategory = "subagent"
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
	var tokens []string
	var cur strings.Builder
	var inSingle, inDouble, escaped bool
	flush := func() {
		if cur.Len() > 0 {
			tokens = append(tokens, cur.String())
			cur.Reset()
		}
	}
	for i := 0; i < len(segment); i++ {
		ch := segment[i]
		if escaped {
			cur.WriteByte(ch)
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
		if !inSingle && !inDouble && (ch == ' ' || ch == '\t') {
			flush()
			continue
		}
		cur.WriteByte(ch)
	}
	flush()
	// Drop leading KEY=VALUE env assignments
	start := 0
	for start < len(tokens) && strings.Contains(tokens[start], "=") && !strings.HasPrefix(tokens[start], "-") {
		start++
	}
	if start > 0 && start < len(tokens) {
		tokens = tokens[start:]
	}
	return tokens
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
		case strings.HasPrefix(line, "diff --git "),
			strings.HasPrefix(line, "index "),
			strings.HasPrefix(line, "new file mode"),
			strings.HasPrefix(line, "deleted file mode"),
			strings.HasPrefix(line, "old mode"),
			strings.HasPrefix(line, "new mode"),
			strings.HasPrefix(line, "rename from "),
			strings.HasPrefix(line, "rename to "),
			strings.HasPrefix(line, "similarity index "),
			strings.HasPrefix(line, "Binary files "),
			strings.HasPrefix(line, "--- "),
			strings.HasPrefix(line, "@@"),
			strings.HasPrefix(line, `\ No newline`):
			prevBlank = false
			continue
		case strings.HasPrefix(line, "+++ "):
			if curIdx < 0 {
				p := strings.TrimSpace(line[4:])
				p = strings.TrimPrefix(p, "b/")
				if p != "" && p != "/dev/null" {
					ensureFile(p)
				}
			}
			prevBlank = false
			continue
		case strings.HasPrefix(line, "+"):
			totalAdded++
			if curIdx >= 0 {
				files[curIdx].Added++
			}
			prevBlank = false
			continue
		case strings.HasPrefix(line, "-"):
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
		// Partial streaming JSON fallback (e.g. Claude `input_json_delta` mid-edit).
		fp := strings.TrimSpace(extractPartialJSONString(trimmed, "file_path", "filePath", "path", "targetFile", "target_file"))
		oldStr := extractPartialJSONString(trimmed, "old_string", "oldString", "Target", "TargetContent")
		newStr := extractPartialJSONString(trimmed, "new_string", "newString", "Replacement", "ReplacementContent")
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
				oldStr, _ := jsonRawStringField(m, "old_string", "oldString", "target")
				newStr, _ := jsonRawStringField(m, "new_string", "newString", "replacement")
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
		oldStr, hasOld := jsonRawStringField(obj, "old_string", "oldString", "Target", "TargetContent", "targetContent")
		newStr, hasNew := jsonRawStringField(obj, "new_string", "newString", "Replacement", "ReplacementContent", "replacementContent")
		if hasOld || hasNew {
			hasStructuredEdit = true
			added, removed = diffBlockLines(oldStr, newStr)
		} else if content, hasContent := jsonRawStringField(obj, "content", "Content", "CodeContent", "codeContent"); hasContent {
			hasStructuredEdit = true
			added = countTextLines(content)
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
			oldStr, _ := jsonRawStringField(m, "old_string", "oldString", "target")
			newStr, _ := jsonRawStringField(m, "new_string", "newString", "replacement")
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
		oldStr, hasOld := jsonRawStringField(obj, "old_string", "oldString", "Target", "TargetContent", "targetContent")
		newStr, hasNew := jsonRawStringField(obj, "new_string", "newString", "Replacement", "ReplacementContent", "replacementContent")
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
		extra := len(lines) - maxDiffLines
		lines = append(lines[:maxDiffLines], fmt.Sprintf("... (+%d more lines)", extra))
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

func (s *desktop) classifyShellCommand(rawCmd string, running bool, exitCode *int) parsedTool {
	unwrapped := unwrapShellCommand(rawCmd)
	seg := firstShellSegment(unwrapped)
	tokens := tokenizeShellWords(seg)
	cmdLines := countShellCommandLines(unwrapped)
	zh := s.isZH()
	withMultiSuffix := func(label string) string {
		if cmdLines < 2 || label == "" {
			return label
		}
		if zh {
			return fmt.Sprintf("%s 等 %d 条命令", label, cmdLines)
		}
		return fmt.Sprintf("%s (+%d cmds)", label, cmdLines-1)
	}
	attachMultiSub := func(p *parsedTool) {
		if cmdLines < 2 {
			return
		}
		note := fmt.Sprintf("+%d cmds", cmdLines-1)
		if zh {
			note = fmt.Sprintf("等 %d 条命令", cmdLines)
		}
		if p.ObjectSub != "" {
			p.ObjectSub += " · " + note
		} else {
			p.ObjectSub = note
		}
	}

	pt := parsedTool{
		Category:    toolCatCommand,
		Icon:        lucide.Terminal(),
		RawCommand:  unwrapped,
		IsRunning:   running,
		ExitCode:    exitCode,
		VerbRunning: "正在运行",
		VerbDone:    "运行",
	}
	if !zh {
		pt.VerbRunning = "Running"
		pt.VerbDone = "Ran"
	}
	// Detect PowerShell here-string inline scripts (`@' ... '@ | python -`, `$code = @' ... '@`, etc.)
	// so we never leak raw `@'` / `@'"'` as the command summary.
	trimmedSeg := strings.TrimSpace(seg)
	if strings.HasPrefix(trimmedSeg, "@'") || strings.HasPrefix(trimmedSeg, `@"`) ||
		strings.HasSuffix(trimmedSeg, "@'") || strings.HasSuffix(trimmedSeg, `@"`) {
		lowFull := strings.ToLower(unwrapped)
		runner := "PowerShell"
		chip := "pwsh"
		switch {
		case strings.Contains(lowFull, "python") || strings.Contains(lowFull, "py -"):
			runner = "python"
			chip = "python"
		case strings.Contains(lowFull, "node ") || strings.Contains(lowFull, "| node"):
			runner = "node"
			chip = "node"
		case strings.Contains(lowFull, "sqlite3"):
			runner = "sqlite3"
			chip = "sql"
		case strings.Contains(lowFull, "go run"):
			runner = "go"
			chip = "go"
		}
		pt.Category = toolCatScript
		pt.Icon = lucide.Terminal()
		pt.Chip = chip
		touched := extractScriptTouchedFiles(unwrapped)
		pt.EditFiles = touched
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在运行脚本", "运行脚本"
			if len(touched) == 1 {
				pt.Object = shortBasePath(touched[0].Path)
			} else if len(touched) > 1 {
				pt.Object = fmt.Sprintf("%d 个文件", len(touched))
			} else {
				pt.Object = runner + " 内联脚本"
			}
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
		} else {
			pt.VerbRunning, pt.VerbDone = "Running script", "Ran script"
			if len(touched) == 1 {
				pt.Object = shortBasePath(touched[0].Path)
			} else if len(touched) > 1 {
				pt.Object = fmt.Sprintf("%d files", len(touched))
			} else {
				pt.Object = runner + " inline script"
			}
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
		}
		return pt
	}
	if len(tokens) == 0 {
		if running {
			pt.Label = s.tr("Running command…")
		} else {
			pt.Label = s.tr("Ran command")
		}
		return pt
	}

	rawTool := strings.ToLower(path.Base(strings.ReplaceAll(tokens[0], `\`, `/`)))
	tool := strings.TrimSuffix(rawTool, ".exe")
	args := tokens[1:]

	// Pick non-flag positional arguments (skipping option values for common short flags)
	positionals := func(skipValueFlags string) []string {
		var out []string
		for i := 0; i < len(args); i++ {
			a := args[i]
			if a == "--" {
				out = append(out, args[i+1:]...)
				break
			}
			if strings.HasPrefix(a, "-") && len(a) > 1 {
				if len(a) == 2 && strings.ContainsRune(skipValueFlags, rune(a[1])) && i+1 < len(args) {
					i++
				}
				continue
			}
			out = append(out, a)
		}
		return out
	}

	// PowerShell named parameter extractor (case-insensitive, e.g. -Path foo or positional)
	psParam := func(names ...string) string {
		for i := 0; i < len(args); i++ {
			low := strings.ToLower(args[i])
			for _, name := range names {
				if low == "-"+name && i+1 < len(args) {
					return strings.Trim(args[i+1], `"'`)
				}
			}
		}
		return ""
	}
	psPositional := func() string {
		skipNext := false
		for i := 0; i < len(args); i++ {
			a := args[i]
			if skipNext {
				skipNext = false
				continue
			}
			low := strings.ToLower(a)
			if strings.HasPrefix(low, "-") {
				switch low {
				case "-path", "-literalpath", "-encoding", "-totalcount", "-head", "-tail",
					"-pattern", "-filter", "-depth", "-include", "-exclude", "-erroraction",
					"-ea", "-delimiter", "-readcount":
					skipNext = true
				}
				continue
			}
			return strings.Trim(a, `"'`)
		}
		return ""
	}

	// Detect PowerShell line range flags in full command string.
	detectPSRange := func(full string) string {
		if m := psSkipFirstRe.FindStringSubmatch(full); len(m) == 3 {
			skip, _ := strconv.Atoi(m[1])
			first, _ := strconv.Atoi(m[2])
			if first > 0 {
				return fmt.Sprintf("L%d–%d", skip+1, skip+first)
			}
		}
		if m := psTotalCountRe.FindStringSubmatch(full); len(m) == 2 {
			total, _ := strconv.Atoi(m[1])
			if total > 0 {
				return fmt.Sprintf("L1–%d", total)
			}
		}
		return ""
	}

	// Check chained commands: if multiple top-level segments exist and any mutates state,
	// avoid treating the entire chain as a read-only ExploreGroup step.
	allSegmentsReadOnly := func() bool {
		segs := splitTopLevelShellSegments(unwrapped)
		if len(segs) <= 1 {
			return true
		}
		for _, sg := range segs {
			toks := tokenizeShellWords(firstShellSegment(sg))
			if len(toks) == 0 {
				continue
			}
			t0 := strings.TrimSuffix(strings.ToLower(path.Base(strings.ReplaceAll(toks[0], `\`, `/`))), ".exe")
			switch t0 {
			case "cat", "nl", "head", "tail", "less", "more", "bat", "get-content", "gc", "type",
				"rg", "grep", "egrep", "fgrep", "ag", "ack", "findstr", "select-string", "sls",
				"ls", "tree", "dir", "find", "fd", "get-childitem", "gci", "pwd", "wc", "stat",
				"test-path", "where", "which", "get-command", "gcm":
				continue
			case "sed":
				for _, a := range toks[1:] {
					if a == "-i" || strings.HasPrefix(a, "-i") {
						return false
					}
				}
				continue
			case "git":
				sub := ""
				if len(toks) > 1 {
					sub = toks[1]
				}
				if !isReadOnlyGitSubcommand(sub) {
					return false
				}
				continue
			default:
				return false
			}
		}
		return true
	}

	switch tool {
	case "cat", "nl", "head", "tail", "less", "more", "bat", "get-content", "gc", "type":
		pt.Category = toolCatRead
		pt.Icon = lucide.FileText()
		pt.IsExplore = allSegmentsReadOnly()
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在读取", "读取"
		} else {
			pt.VerbRunning, pt.VerbDone = "Reading", "Read"
		}
		if tool == "get-content" || tool == "gc" || tool == "type" {
			fp := psParam("path", "literalpath")
			if fp == "" {
				fp = psPositional()
			}
			pt.FileKey = fp
			pt.ObjectSub = detectPSRange(unwrapped)
		} else {
			pos := positionals("nbcw")
			if len(pos) > 0 {
				pt.FileKey = pos[len(pos)-1]
			}
			for i := 0; i < len(args); i++ {
				if args[i] == "-n" && i+1 < len(args) {
					if n, err := strconv.Atoi(strings.TrimPrefix(args[i+1], "+")); err == nil && n > 0 {
						if tool == "head" {
							pt.ObjectSub = fmt.Sprintf("L1–%d", n)
						} else if tool == "tail" {
							pt.ObjectSub = fmt.Sprintf("末尾 %d 行", n)
							if !zh {
								pt.ObjectSub = fmt.Sprintf("last %d", n)
							}
						}
					}
				}
			}
		}
		target := shortBasePath(pt.FileKey)
		pt.Object = target
		if target == "" {
			if zh {
				pt.Object = "文件"
				if running {
					pt.Label = "正在读取文件"
				} else {
					pt.Label = "读取文件"
				}
			} else {
				pt.Object = "file"
				if running {
					pt.Label = "Reading file"
				} else {
					pt.Label = "Read file"
				}
			}
		} else {
			if running {
				pt.Label = pt.VerbRunning + " " + target
			} else {
				pt.Label = pt.VerbDone + " " + target
			}
		}
		return pt

	case "sed":
		// `sed -n '1,200p' path/to/file` is a read; `sed -i` is an edit
		isInPlace := false
		for _, a := range args {
			if a == "-i" || strings.HasPrefix(a, "-i") {
				isInPlace = true
				break
			}
		}
		pos := positionals("ef")
		fileArg := ""
		if len(pos) >= 2 {
			fileArg = pos[len(pos)-1]
			if m := sedRangeRe.FindStringSubmatch(strings.Trim(pos[0], `"'`)); len(m) == 3 {
				pt.ObjectSub = fmt.Sprintf("L%s–%s", m[1], m[2])
			}
		} else if len(pos) == 1 && (strings.Contains(pos[0], "/") || strings.Contains(pos[0], ".")) {
			fileArg = pos[0]
		}
		if !isInPlace && fileArg != "" {
			pt.Category = toolCatRead
			pt.Icon = lucide.FileText()
			pt.IsExplore = allSegmentsReadOnly()
			pt.FileKey = fileArg
			target := shortBasePath(fileArg)
			pt.Object = target
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在读取", "读取"
			} else {
				pt.VerbRunning, pt.VerbDone = "Reading", "Read"
			}
			if running {
				pt.Label = pt.VerbRunning + " " + target
			} else {
				pt.Label = pt.VerbDone + " " + target
			}
			return pt
		}

	case "rg", "grep", "egrep", "fgrep", "ag", "ack", "findstr", "select-string", "sls":
		isFilesMode := false
		for _, a := range args {
			if a == "--files" || a == "-l" || a == "--files-with-matches" {
				isFilesMode = true
				break
			}
		}
		if isFilesMode && tool == "rg" {
			pt.Category = toolCatList
			pt.Icon = lucide.FolderTree()
			pt.IsExplore = allSegmentsReadOnly()
			pos := positionals("gtemABCGf")
			scope := ""
			if len(pos) > 0 {
				scope = compactPathTail(pos[0])
			}
			if scope == "" {
				scope = "."
			}
			pt.Object = scope
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在列目录", "列目录"
				if running {
					pt.Label = strings.TrimSpace("正在查找文件 " + scope)
				} else {
					pt.Label = strings.TrimSpace("查找文件 " + scope)
				}
			} else {
				pt.VerbRunning, pt.VerbDone = "Listing", "Listed"
				if running {
					pt.Label = strings.TrimSpace("Listing files " + scope)
				} else {
					pt.Label = strings.TrimSpace("Listed files " + scope)
				}
			}
			return pt
		}
		pt.Category = toolCatSearch
		pt.Icon = lucide.Search()
		pt.IsExplore = allSegmentsReadOnly()
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在搜索", "搜索"
		} else {
			pt.VerbRunning, pt.VerbDone = "Searching", "Searched"
		}
		pattern, scope := "", ""
		if tool == "select-string" || tool == "sls" {
			pattern = cleanSearchPattern(psParam("pattern"))
			scope = compactPathTail(psParam("path"))
			if pattern == "" {
				pattern = cleanSearchPattern(psPositional())
			}
		} else {
			pos := positionals("gtemABCGf")
			if len(pos) > 0 {
				pattern = cleanSearchPattern(pos[0])
			}
			if len(pos) > 1 {
				scope = compactPathTail(pos[len(pos)-1])
			}
		}
		pt.Object = pattern
		pt.ObjectSub = scope
		if zh {
			verb := pt.VerbDone
			if running {
				verb = pt.VerbRunning
			}
			switch {
			case pattern != "" && scope != "":
				pt.Label = fmt.Sprintf(`%s "%s" · %s`, verb, pattern, scope)
			case pattern != "":
				pt.Label = fmt.Sprintf(`%s "%s"`, verb, pattern)
			default:
				pt.Label = verb + "代码"
			}
		} else {
			verb := pt.VerbDone
			if running {
				verb = pt.VerbRunning
			}
			switch {
			case pattern != "" && scope != "":
				pt.Label = fmt.Sprintf(`%s "%s" in %s`, verb, pattern, scope)
			case pattern != "":
				pt.Label = fmt.Sprintf(`%s "%s"`, verb, pattern)
			default:
				pt.Label = verb + " codebase"
			}
		}
		pt.Label = withMultiSuffix(pt.Label)
		attachMultiSub(&pt)
		return pt

	case "ls", "tree", "dir", "find", "fd", "get-childitem", "gci":
		pt.Category = toolCatList
		pt.Icon = lucide.FolderTree()
		pt.IsExplore = allSegmentsReadOnly()
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在列目录", "列目录"
		} else {
			pt.VerbRunning, pt.VerbDone = "Listing", "Listed"
		}
		scope := ""
		if tool == "get-childitem" || tool == "gci" {
			scope = compactPathTail(psParam("path", "literalpath"))
			if scope == "" {
				scope = compactPathTail(psPositional())
			}
		} else {
			pos := positionals("")
			if len(pos) > 0 {
				if tool == "find" || tool == "fd" {
					scope = compactPathTail(pos[0])
				} else {
					scope = compactPathTail(pos[len(pos)-1])
				}
			}
		}
		if scope == "" {
			scope = "."
		}
		pt.Object = scope
		if zh {
			if running {
				pt.Label = strings.TrimSpace("正在列出目录 " + scope)
			} else {
				pt.Label = strings.TrimSpace("列出目录 " + scope)
			}
		} else {
			if running {
				pt.Label = "Listing " + scope
			} else {
				pt.Label = "Listed " + scope
			}
		}
		return pt

	case "git":
		pt.Category = toolCatGit
		pt.Icon = lucide.GitBranch()
		subIdx := 0
		for subIdx+1 < len(args) && (args[subIdx] == "-C" || args[subIdx] == "-c") {
			subIdx += 2
		}
		sub := ""
		if subIdx < len(args) {
			sub = args[subIdx]
		}
		ro := isReadOnlyGitSubcommand(sub)
		pt.IsExplore = ro && allSegmentsReadOnly()
		pt.VerbRunning = "正在查 git"
		pt.VerbDone = "git"
		if !zh {
			pt.VerbRunning = "Checking git"
			pt.VerbDone = "git"
		}
		if !ro {
			if zh {
				pt.VerbRunning = "正在运行"
				pt.VerbDone = "git"
			} else {
				pt.VerbRunning = "Running"
				pt.VerbDone = "git"
			}
		}
		restObj := ""
		if subIdx < len(args) {
			restObj = strings.Join(args[subIdx:], " ")
		} else {
			restObj = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(seg), tokens[0]))
		}
		if restObj == "" {
			restObj = sub
		}
		pt.Object = cleanInlineCommandPreview(restObj, 48)
		if zh {
			switch sub {
			case "status":
				pt.Label = "检查 Git 状态"
			case "diff":
				pt.Label = "查看 Git 变更"
			case "log":
				pt.Label = "查看 Git 提交记录"
			default:
				verb := "运行"
				if running {
					verb = "正在运行"
				}
				pt.Label = verb + " " + cleanInlineCommandPreview(seg, 44)
			}
		} else {
			verb := "Ran"
			if running {
				verb = "Running"
			}
			pt.Label = verb + " " + cleanInlineCommandPreview(seg, 46)
		}
		pt.Label = withMultiSuffix(pt.Label)
		attachMultiSub(&pt)
		return pt

	case "go":
		sub := ""
		if len(args) > 0 {
			sub = strings.ToLower(args[0])
		}
		rest := strings.TrimSpace(strings.Join(args[min(1, len(args)):], " "))
		switch sub {
		case "test":
			pt.Category = toolCatTest
			pt.Icon = lucide.FlaskConical()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
			} else {
				pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
			}
			pt.Object = cleanInlineCommandPreview("go test "+rest, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		case "build", "vet", "install":
			pt.Category = toolCatBuild
			pt.Icon = lucide.Hammer()
			pt.IsVerify = true
			if sub == "vet" {
				if zh {
					pt.VerbRunning, pt.VerbDone = "正在检查", "检查"
				} else {
					pt.VerbRunning, pt.VerbDone = "Checking", "Checked"
				}
			} else if zh {
				pt.VerbRunning, pt.VerbDone = "正在编译", "编译"
			} else {
				pt.VerbRunning, pt.VerbDone = "Building", "Built"
			}
			pt.Object = cleanInlineCommandPreview("go "+sub+" "+rest, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}

	case "gofmt", "tsc", "eslint", "clippy", "golangci-lint", "cmake", "make":
		pt.Category = toolCatBuild
		pt.Icon = lucide.Hammer()
		pt.IsVerify = true
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在检查", "检查"
		} else {
			pt.VerbRunning, pt.VerbDone = "Checking", "Checked"
		}
		if tool == "cmake" || tool == "make" {
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在编译", "编译"
			} else {
				pt.VerbRunning, pt.VerbDone = "Building", "Built"
			}
		}
		pt.Object = cleanInlineCommandPreview(seg, 54)
		pt.Label = pt.VerbDone + " " + pt.Object
		if running {
			pt.Label = pt.VerbRunning + " " + pt.Object
		}
		return pt

	case "pytest", "vitest", "jest":
		pt.Category = toolCatTest
		pt.Icon = lucide.FlaskConical()
		pt.IsVerify = true
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
		} else {
			pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
		}
		pt.Object = cleanInlineCommandPreview(seg, 54)
		pt.Label = pt.VerbDone + " " + pt.Object
		if running {
			pt.Label = pt.VerbRunning + " " + pt.Object
		}
		return pt

	case "cargo", "npm", "pnpm", "yarn", "dotnet", "mvn", "gradle":
		joined := strings.ToLower(strings.Join(args, " "))
		if strings.HasPrefix(joined, "test") || strings.Contains(joined, " run test") {
			pt.Category = toolCatTest
			pt.Icon = lucide.FlaskConical()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
			} else {
				pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
			}
			pt.Object = cleanInlineCommandPreview(seg, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}
		if strings.HasPrefix(joined, "build") || strings.HasPrefix(joined, "check") || strings.HasPrefix(joined, "clippy") || strings.Contains(joined, " run build") || strings.HasPrefix(joined, "compile") {
			pt.Category = toolCatBuild
			pt.Icon = lucide.Hammer()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在编译", "编译"
			} else {
				pt.VerbRunning, pt.VerbDone = "Building", "Built"
			}
			pt.Object = cleanInlineCommandPreview(seg, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}

	case "python", "python3", "py", "node", "bun", "deno", "ruby", "perl":
		// Check `python -m pytest`
		if strings.Contains(strings.ToLower(seg), "-m pytest") || strings.Contains(strings.ToLower(seg), "-m unittest") {
			pt.Category = toolCatTest
			pt.Icon = lucide.FlaskConical()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
			} else {
				pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
			}
			pt.Object = cleanInlineCommandPreview(seg, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}
		inline := false
		for _, a := range args {
			if a == "-e" || a == "-c" || a == "-" || strings.HasPrefix(a, "<<") {
				inline = true
				break
			}
		}
		if inline || strings.Contains(unwrapped, "\n") {
			pt.Category = toolCatScript
			pt.Icon = lucide.WandSparkles()
			chipName := tool
			if chipName == "python3" || chipName == "py" {
				chipName = "python"
			}
			pt.Chip = chipName
			touched := extractScriptTouchedFiles(unwrapped)
			pt.EditFiles = touched
			isWriteScript := pyFileWriteRe.MatchString(unwrapped)
			if isWriteScript && len(touched) > 0 {
				if zh {
					pt.VerbRunning, pt.VerbDone = "正在脚本修改", "脚本修改"
					if len(touched) == 1 {
						pt.Object = shortBasePath(touched[0].Path)
					} else {
						pt.Object = fmt.Sprintf("%d 个文件", len(touched))
					}
				} else {
					pt.VerbRunning, pt.VerbDone = "Script editing", "Script edited"
					if len(touched) == 1 {
						pt.Object = shortBasePath(touched[0].Path)
					} else {
						pt.Object = fmt.Sprintf("%d files", len(touched))
					}
				}
			} else if zh {
				pt.VerbRunning, pt.VerbDone = "正在运行脚本", "运行脚本"
				if len(touched) == 1 {
					pt.Object = shortBasePath(touched[0].Path)
				} else if len(touched) > 1 {
					pt.Object = fmt.Sprintf("%d 个文件", len(touched))
				}
			} else {
				pt.VerbRunning, pt.VerbDone = "Running script", "Ran script"
				if len(touched) == 1 {
					pt.Object = shortBasePath(touched[0].Path)
				} else if len(touched) > 1 {
					pt.Object = fmt.Sprintf("%d files", len(touched))
				}
			}
			if zh {
				if running {
					pt.Label = "正在运行 " + tool + " 脚本"
				} else {
					pt.Label = "运行 " + tool + " 脚本"
				}
			} else if running {
				pt.Label = "Running " + tool + " script"
			} else {
				pt.Label = "Ran " + tool + " script"
			}
			return pt
		}
	}

	// Default shell command
	compact := cleanInlineCommandPreview(seg, 52)
	pt.Object = compact
	if zh {
		if running {
			pt.Label = "正在运行 " + compact
		} else {
			pt.Label = "运行 " + compact
		}
	} else if running {
		pt.Label = "Running " + compact
	} else {
		pt.Label = "Ran " + compact
	}
	pt.Label = withMultiSuffix(pt.Label)
	attachMultiSub(&pt)
	return pt
}

func (s *desktop) runStateFor(runID string) domain.State {
	if runID == "" {
		return ""
	}
	if r, ok := s.run(runID); ok {
		return r.State
	}
	return ""
}

func (s *desktop) enrichToolResult(e domain.Entry, pt *parsedTool, isErr bool, exitCode *int) {
	zh := s.isZH()
	rawOut := platform.RepairMojibake(e.Text)

	if isErr {
		if benign, reason := classifyBenignNonZero(pt.Category, pt.RawCommand, rawOut, exitCode, zh); benign {
			pt.IsBenign = true
			pt.IsRealError = false
			pt.ResultText = reason
		} else {
			pt.IsRealError = true
		}
	}

	if pt.Category == toolCatTest {
		pt.TestInfo = parseTestOutputSummary(rawOut)
		if !pt.IsRunning && !pt.IsInterrupted {
			if pt.IsRealError {
				if len(pt.TestInfo.Failed) > 0 {
					if zh {
						if pt.TestInfo.Pass > 0 {
							pt.ResultText = fmt.Sprintf("%d 通过 · %d 失败", pt.TestInfo.Pass, len(pt.TestInfo.Failed))
						} else {
							pt.ResultText = fmt.Sprintf("%d 失败", len(pt.TestInfo.Failed))
						}
					} else {
						pt.ResultText = fmt.Sprintf("%d failed", len(pt.TestInfo.Failed))
					}
				} else if pt.TestInfo.Fail > 0 {
					if zh {
						pt.ResultText = fmt.Sprintf("%d 失败", pt.TestInfo.Fail)
					} else {
						pt.ResultText = fmt.Sprintf("%d failed", pt.TestInfo.Fail)
					}
				}
			} else if pt.TestInfo.Pass > 0 {
				if zh {
					pt.ResultText = fmt.Sprintf("%d 通过", pt.TestInfo.Pass)
				} else {
					pt.ResultText = fmt.Sprintf("%d passed", pt.TestInfo.Pass)
				}
			} else if zh {
				pt.ResultText = "通过"
			} else {
				pt.ResultText = "passed"
			}
		}
	} else if pt.Category == toolCatBuild && !pt.IsRunning && !pt.IsRealError && !pt.IsInterrupted {
		if zh {
			pt.ResultText = "通过"
		} else {
			pt.ResultText = "ok"
		}
	}

	// Lightweight right-side factual summary for settled read/search/list/git steps
	if !pt.IsRunning && !pt.IsRealError && !pt.IsBenign && !pt.IsInterrupted && pt.ResultText == "" {
		totalLines := e.OutputLines
		if totalLines == 0 && strings.TrimSpace(rawOut) != "" {
			totalLines = countTextLines(rawOut)
		}
		switch pt.Category {
		case toolCatRead:
			if totalLines > 0 {
				if zh {
					pt.ResultText = fmt.Sprintf("%d 行", totalLines)
				} else {
					pt.ResultText = fmt.Sprintf("%d lines", totalLines)
				}
			}
		case toolCatSearch:
			if totalLines == 0 {
				if zh {
					pt.ResultText = "无匹配"
				} else {
					pt.ResultText = "0 hits"
				}
			} else if zh {
				pt.ResultText = fmt.Sprintf("%d 处命中", totalLines)
			} else {
				pt.ResultText = fmt.Sprintf("%d hits", totalLines)
			}
		case toolCatList:
			if totalLines > 0 {
				if zh {
					pt.ResultText = fmt.Sprintf("%d 项", totalLines)
				} else {
					pt.ResultText = fmt.Sprintf("%d items", totalLines)
				}
			}
		case toolCatGit:
			if totalLines == 0 && strings.Contains(strings.ToLower(pt.Object), "status") {
				if zh {
					pt.ResultText = "工作区干净"
				} else {
					pt.ResultText = "clean"
				}
			}
		}
	}

	if pt.IsRealError {
		pt.ErrorTitle, pt.ErrorKeyLines = extractErrorDetails(*pt, rawOut, zh)
	}
}

func (s *desktop) classifyToolEntry(e domain.Entry) parsedTool {
	title := strings.TrimSpace(e.Title)
	lowerStatus := strings.ToLower(strings.TrimSpace(e.Status))
	rawInFlight := lowerStatus == "inprogress" || lowerStatus == "running"
	runState := s.runStateFor(e.RunID)
	runLive := runState == domain.Dispatching || runState == domain.Running || runState == domain.Cancelling
	running := runLive && rawInFlight
	interrupted := lowerStatus == "interrupted" || (!runLive && rawInFlight && runState != domain.Completed)
	exitCode := e.ExitCode
	if exitCode == nil {
		exitCode = parseExitCode(lowerStatus)
	}
	isErr := strings.HasPrefix(lowerStatus, "failed") || strings.HasPrefix(lowerStatus, "declined") || strings.HasPrefix(lowerStatus, "error")
	zh := s.isZH()

	// 0. Subagent / multi-agent delegation calls (Codex collab, Claude Agent/Task, AGY invoke_subagent/swarm, MCP delegate_task)
	if isSubagentToolEntry(e) {
		info := s.parseSubagentEntry(e)
		ic := lucide.Bot()
		switch info.Action {
		case subActionWait:
			ic = lucide.Clock()
		case subActionMessage:
			ic = lucide.MessageSquare()
		case subActionManage:
			ic = lucide.GitFork()
		}
		verbRun, verbDone := "正在委派", "委派"
		if !zh {
			verbRun, verbDone = "Delegating", "Delegated"
		}
		return parsedTool{
			Category:      toolCatSubagent,
			Icon:          ic,
			Label:         info.Role,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        info.Role,
			IsRunning:     info.IsRunning,
			IsInterrupted: info.IsInterrupted,
			IsRealError:   info.IsError,
			Duration:      entryDuration(e, time.Now(), info.IsRunning),
		}
	}

	// 1. Codex Shell commands (`Shell · ...`)
	if rawCmd, ok := strings.CutPrefix(title, "Shell · "); ok {
		pt := s.classifyShellCommand(rawCmd, running, exitCode)
		pt.IsInterrupted = interrupted
		pt.Duration = entryDuration(e, time.Now(), running)
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	// 2. File changes (`File changes` / `Edit` / `Write` / `edit_file`)
	lowerTitle := strings.ToLower(title)
	if title == "File changes" || lowerTitle == "edit" || lowerTitle == "write" || lowerTitle == "multiedit" ||
		lowerTitle == "edit_file" || lowerTitle == "write_file" || lowerTitle == "write_to_file" ||
		lowerTitle == "replace_file_content" || lowerTitle == "multi_replace_file_content" {
		stats := s.cachedEditStatsFor(e, title == "File changes")
		files := stats.files
		verbRun, verbDone := "正在编辑", "编辑"
		if !zh {
			verbRun, verbDone = "Editing", "Edited"
		}
		pt := parsedTool{
			Category:      toolCatEdit,
			Icon:          lucide.FilePenLine(),
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			EditFiles:     files,
			Added:         stats.added,
			Removed:       stats.removed,
			IsDiff:        stats.isDiff,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		switch len(files) {
		case 0:
			if zh {
				pt.Object = "文件"
				if running {
					pt.Label = "正在编辑文件"
				} else {
					pt.Label = "编辑文件"
				}
			} else {
				pt.Object = "file"
				if running {
					pt.Label = "Editing file"
				} else {
					pt.Label = "Edited file"
				}
			}
		case 1:
			pt.FileKey = files[0].Path
			name := shortBasePath(files[0].Path)
			pt.Object = name
			if zh {
				if running {
					pt.Label = "正在编辑 " + name
				} else {
					pt.Label = "编辑 " + name
				}
			} else if running {
				pt.Label = "Editing " + name
			} else {
				pt.Label = "Edited " + name
			}
		default:
			pt.FileKey = files[0].Path
			if zh {
				pt.Object = fmt.Sprintf("%d 个文件", len(files))
				if running {
					pt.Label = fmt.Sprintf("正在编辑 %s 等 %d 个文件", shortBasePath(files[0].Path), len(files))
				} else {
					pt.Label = fmt.Sprintf("编辑 %s 等 %d 个文件", shortBasePath(files[0].Path), len(files))
				}
			} else {
				pt.Object = fmt.Sprintf("%d files", len(files))
				if running {
					pt.Label = fmt.Sprintf("Editing %d files", len(files))
				} else {
					pt.Label = fmt.Sprintf("Edited %d files", len(files))
				}
			}
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	// 3. Claude / AGY Read, Grep, Glob, Bash
	switch lowerTitle {
	case "read", "read_file", "view_file":
		fp := extractJSONField(e.Text, "file_path", "filePath", "path", "absolutePath", "targetFile", "uri")
		name := shortBasePath(fp)
		verbRun, verbDone := "正在读取", "读取"
		if !zh {
			verbRun, verbDone = "Reading", "Read"
		}
		lbl := s.tr("Read file")
		if name == "" && running {
			if zh {
				lbl = "正在读取文件"
			} else {
				lbl = "Reading file"
			}
		} else if name != "" {
			if running {
				lbl = verbRun + " " + name
			} else {
				lbl = verbDone + " " + name
			}
		}
		pt := parsedTool{
			Category:      toolCatRead,
			Icon:          lucide.FileText(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        name,
			ObjectSub:     extractLineRangeFromJSON(e.Text),
			FileKey:       fp,
			IsExplore:     true,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		if pt.Object == "" {
			if zh {
				pt.Object = "文件"
			} else {
				pt.Object = "file"
			}
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt

	case "grep", "grep_search", "search":
		pat := truncateInline(extractJSONField(e.Text, "pattern", "query"), 30)
		scope := compactPathTail(extractJSONField(e.Text, "path", "directory", "searchPath", "search_path"))
		verbRun, verbDone := "正在搜索", "搜索"
		if !zh {
			verbRun, verbDone = "Searching", "Searched"
		}
		lbl := s.tr("Searched codebase")
		if zh {
			verb := verbDone
			if running {
				verb = verbRun
			}
			switch {
			case pat != "" && scope != "":
				lbl = fmt.Sprintf("%s %q · %s", verb, pat, scope)
			case pat != "":
				lbl = fmt.Sprintf("%s %q", verb, pat)
			default:
				lbl = verb + "代码"
			}
		} else {
			verb := verbDone
			if running {
				verb = verbRun
			}
			if pat != "" {
				lbl = fmt.Sprintf("%s %q", verb, pat)
			}
		}
		pt := parsedTool{
			Category:      toolCatSearch,
			Icon:          lucide.Search(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        pat,
			ObjectSub:     scope,
			IsExplore:     true,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt

	case "glob", "find_by_name", "list_dir":
		pat := truncateInline(extractJSONField(e.Text, "pattern", "path", "directory", "searchDirectory", "directoryPath"), 34)
		verbRun, verbDone := "正在列目录", "列目录"
		if !zh {
			verbRun, verbDone = "Listing", "Listed"
		}
		lbl := s.tr("Found files")
		if zh {
			verb := "查找文件"
			if running {
				verb = "正在查找文件"
			}
			lbl = strings.TrimSpace(verb + " " + pat)
		} else if pat != "" {
			lbl = "Found " + pat
		}
		pt := parsedTool{
			Category:      toolCatList,
			Icon:          lucide.FolderTree(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        pat,
			IsExplore:     true,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		if pt.Object == "" {
			pt.Object = "."
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt

	case "bash", "run_command", "shell":
		if cmd := extractJSONField(e.Text, "command", "cmd", "commandLine", "command_line"); cmd != "" {
			pt := s.classifyShellCommand(cmd, running, exitCode)
			pt.IsInterrupted = interrupted
			pt.Duration = entryDuration(e, time.Now(), running)
			s.enrichToolResult(e, &pt, isErr, exitCode)
			return pt
		}
	}

	// 4. Web search / WebFetch / Image view & generation / Sleep / MCP
	if imgPath, ok := strings.CutPrefix(title, "Image · "); ok {
		name := shortBasePath(strings.TrimSpace(imgPath))
		verbRun, verbDone := "正在查看图片", "查看图片"
		if !zh {
			verbRun, verbDone = "Viewing image", "Viewed image"
		}
		lbl := s.tr("Viewed image")
		if name != "" {
			if zh {
				lbl = "查看图片 " + name
			} else {
				lbl = "Viewed " + name
			}
		}
		pt := parsedTool{
			Category:      toolCatImage,
			Icon:          lucide.Image(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        name,
			FileKey:       strings.TrimSpace(imgPath),
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}
	if lowerTitle == "image generation" || lowerTitle == "image_generation" || lowerTitle == "generate_image" {
		verbRun, verbDone := "正在生成图片", "生成图片"
		if !zh {
			verbRun, verbDone = "Generating image", "Generated image"
		}
		lbl := s.tr("Generated image")
		if running {
			lbl = s.tr("Generating image…")
		}
		pt := parsedTool{
			Category:      toolCatImage,
			Icon:          lucide.Image(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}
	if lowerTitle == "sleep" {
		dur := strings.TrimSpace(e.Text)
		verbRun, verbDone := "正在等待", "等待"
		if !zh {
			verbRun, verbDone = "Waiting", "Waited"
		}
		lbl := s.tr("Waited")
		if running {
			lbl = s.tr("Waiting")
		}
		if dur != "" {
			lbl += " " + dur
		}
		return parsedTool{
			Category:      toolCatTool,
			Icon:          lucide.Clock(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        dur,
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
			Duration:      entryDuration(e, time.Now(), running),
		}
	}
	if q, ok := strings.CutPrefix(title, "Web search"); ok {
		q = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(q), "·"))
		verbRun, verbDone := "正在搜索网页", "搜索网页"
		if !zh {
			verbRun, verbDone = "Searching web", "Web search"
		}
		lbl := s.tr("Web search")
		if q != "" {
			lbl += " · " + truncateInline(q, 38)
		}
		pt := parsedTool{
			Category:      toolCatWeb,
			Icon:          lucide.Globe(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        truncateInline(q, 42),
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}
	if lowerTitle == "webfetch" || lowerTitle == "web_fetch" || lowerTitle == "search_web" || lowerTitle == "websearch" || lowerTitle == "web_search" {
		u := truncateInline(extractJSONField(e.Text, "url", "uri", "query"), 44)
		verbRun, verbDone := "正在抓取", "抓取"
		if lowerTitle == "search_web" || lowerTitle == "websearch" || lowerTitle == "web_search" {
			verbRun, verbDone = "正在搜索网页", "搜索网页"
		}
		if !zh {
			verbRun, verbDone = "Fetching", "Fetched"
			if lowerTitle == "search_web" {
				verbRun, verbDone = "Searching web", "Web search"
			}
		}
		lbl := s.tr("Fetched page")
		if u != "" {
			lbl = lbl + " · " + u
		}
		pt := parsedTool{
			Category:      toolCatWeb,
			Icon:          lucide.Globe(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        u,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	if mcpObj, isMCP := formatMCPObjectTitle(title); isMCP {
		verbRun, verbDone := "正在调用", "调用"
		if !zh {
			verbRun, verbDone = "Calling", "Called"
		}
		pt := parsedTool{
			Category:      toolCatMCP,
			Icon:          lucide.Plug(),
			Label:         mcpObj,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        mcpObj,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	if title == "" {
		title = s.tr("Tool output")
	}
	verbRun, verbDone := "正在执行", "执行"
	if !zh {
		verbRun, verbDone = "Running", "Ran"
	}
	pt := parsedTool{
		Category:      toolCatTool,
		Icon:          lucide.Plug(),
		Label:         s.tr(title),
		VerbRunning:   verbRun,
		VerbDone:      verbDone,
		Object:        s.tr(title),
		IsRunning:     running,
		IsInterrupted: interrupted,
		ExitCode:      exitCode,
		Duration:      entryDuration(e, time.Now(), running),
	}
	s.enrichToolResult(e, &pt, isErr, exitCode)
	return pt
}

func (s *desktop) summarizeToolGroup(parsed []parsedTool) (label string, icon *ui.SVG, totalAdded int, totalRemoved int, interruptedCount int) {
	if len(parsed) == 0 {
		return s.tr("Tool activity"), lucide.Plug(), 0, 0, 0
	}
	icon = parsed[0].Icon
	counts := map[toolCategory]int{}
	distinctFiles := map[toolCategory]map[string]struct{}{}
	for _, pt := range parsed {
		if pt.IsInterrupted {
			interruptedCount++
		}
		if pt.Category == toolCatEdit {
			totalAdded += pt.Added
			totalRemoved += pt.Removed
			if len(pt.EditFiles) > 0 {
				if distinctFiles[toolCatEdit] == nil {
					distinctFiles[toolCatEdit] = make(map[string]struct{}, len(pt.EditFiles))
				}
				for _, f := range pt.EditFiles {
					if key := normalizeEditFileKey(f.Path); key != "" {
						distinctFiles[toolCatEdit][key] = struct{}{}
					}
				}
				continue
			}
		}
		if (pt.Category == toolCatRead || pt.Category == toolCatEdit) && pt.FileKey != "" {
			if distinctFiles[pt.Category] == nil {
				distinctFiles[pt.Category] = make(map[string]struct{}, 4)
			}
			distinctFiles[pt.Category][normalizeEditFileKey(pt.FileKey)] = struct{}{}
			continue
		}
		cat := pt.Category
		switch cat {
		case toolCatList:
			cat = toolCatSearch
		case toolCatGit, toolCatScript, toolCatBuild, toolCatTest:
			cat = toolCatCommand
		}
		counts[cat]++
	}
	for cat, set := range distinctFiles {
		counts[cat] += len(set)
	}

	zh := s.isZH()
	order := []toolCategory{toolCatSubagent, toolCatRead, toolCatSearch, toolCatEdit, toolCatCommand, toolCatWeb, toolCatMCP, toolCatImage, toolCatTool}
	var parts []string
	for _, cat := range order {
		n := counts[cat]
		if n <= 0 {
			continue
		}
		if zh {
			switch cat {
			case toolCatSubagent:
				parts = append(parts, fmt.Sprintf("调度了 %d 个子智能体", n))
			case toolCatRead:
				parts = append(parts, fmt.Sprintf("读取了 %d 个文件", n))
			case toolCatSearch:
				parts = append(parts, fmt.Sprintf("搜索了 %d 次", n))
			case toolCatEdit:
				parts = append(parts, fmt.Sprintf("编辑了 %d 个文件", n))
			case toolCatCommand:
				parts = append(parts, fmt.Sprintf("运行了 %d 条命令", n))
			case toolCatWeb:
				parts = append(parts, fmt.Sprintf("联网检索 %d 次", n))
			default:
				parts = append(parts, fmt.Sprintf("调用了 %d 次工具", n))
			}
		} else {
			plural := func(n int, sg, pl string) string {
				if n == 1 {
					return fmt.Sprintf("%d %s", n, sg)
				}
				return fmt.Sprintf("%d %s", n, pl)
			}
			switch cat {
			case toolCatSubagent:
				parts = append(parts, "Ran "+plural(n, "subagent", "subagents"))
			case toolCatRead:
				parts = append(parts, "Read "+plural(n, "file", "files"))
			case toolCatSearch:
				parts = append(parts, "Searched "+plural(n, "time", "times"))
			case toolCatEdit:
				parts = append(parts, "Edited "+plural(n, "file", "files"))
			case toolCatCommand:
				parts = append(parts, "Ran "+plural(n, "command", "commands"))
			case toolCatWeb:
				parts = append(parts, "Web searched "+plural(n, "time", "times"))
			default:
				parts = append(parts, "Used "+plural(n, "tool", "tools"))
			}
		}
	}
	sep := ", "
	if zh {
		sep = "、"
	}
	if len(parts) == 0 {
		return fmt.Sprintf("%s · %d", s.tr("Tool activity"), len(parsed)), icon, totalAdded, totalRemoved, interruptedCount
	}
	return strings.Join(parts, sep), icon, totalAdded, totalRemoved, interruptedCount
}

type disclosureOpenState struct {
	open bool
	last bool
}

type repairedTextCache struct {
	raw   string
	fixed string
}

type diffCounterAnimState struct {
	initialized bool
	wasLive     bool
	lastAdded   int
	lastRemoved int
}

func clamp01(v float32) float32 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

// animatedDiffStats renders crisp tabular +added / -removed line counts.
// While an edit is actively streaming (or transitioning from live -> settled),
// counts roll smoothly between updates with an upward spring hop and subtle
// surface glow; already-settled historical entries render statically without bounce.
func animatedDiffStats(c *ui.Context, p palette, key string, added, removed int, running bool) {
	if added <= 0 && removed <= 0 {
		return
	}
	row := ui.Row(c.Key(key)).AlignItems(ui.Center).Gap(3).Shrink(0)
	st := ui.Local(row, "diff-anim", func() diffCounterAnimState {
		return diffCounterAnimState{}
	})
	if !st.initialized {
		st.initialized = true
		st.wasLive = running
		if running {
			row.Jump("add-val", 0)
			row.Jump("del-val", 0)
			if added > 0 {
				row.Jump("add-hop", 1)
			}
			if removed > 0 {
				row.Jump("del-hop", 1)
			}
		} else {
			row.Jump("add-val", float32(added))
			row.Jump("del-val", float32(removed))
			row.Jump("add-hop", 0)
			row.Jump("del-hop", 0)
		}
		st.lastAdded, st.lastRemoved = added, removed
	} else {
		if running {
			st.wasLive = true
		}
		if st.wasLive || running {
			if added != st.lastAdded {
				row.Jump("add-hop", 1)
				st.lastAdded = added
			}
			if removed != st.lastRemoved {
				row.Jump("del-hop", 1)
				st.lastRemoved = removed
			}
		} else {
			row.Jump("add-val", float32(added))
			row.Jump("del-val", float32(removed))
			st.lastAdded, st.lastRemoved = added, removed
		}
	}

	addF := row.AnimateTo("add-val", float32(added), motion.Smooth(340*time.Millisecond))
	delF := row.AnimateTo("del-val", float32(removed), motion.Smooth(340*time.Millisecond))
	addHop := row.AnimateTo("add-hop", 0, motion.Bouncy(380*time.Millisecond))
	delHop := row.AnimateTo("del-hop", 0, motion.Bouncy(380*time.Millisecond))
	liveF := row.AnimateTo("live-glow", boolToF32(running), ui.Animation{Duration: 220 * time.Millisecond, NonMotion: true})

	pulse := float32(1)
	if running {
		phase := row.Loop("diff-pulse", 1300*time.Millisecond, ui.Linear)
		pulse = 0.82 + 0.18*float32(0.5+0.5*math.Sin(float64(phase)*2*math.Pi))
	}

	dispAdded := max(0, int(math.Round(float64(addF))))
	dispRemoved := max(0, int(math.Round(float64(delF))))

	row.Children(func() {
		if added > 0 || dispAdded > 0 {
			glow := clamp01(addHop)
			bgAlpha := clamp01(0.52*liveF*pulse + 0.42*glow)
			chip := ui.Box(c.Key(key+"/add")).Padding(0, 3.5).Radius(4).Shrink(0)
			if bgAlpha > 0.01 {
				chip.Background(p.SuccessSurface.Alpha(bgAlpha))
			}
			if addHop != 0 {
				chip.Translate(0, -3.0*addHop)
			}
			if glow > 0.005 {
				sc := 1 + 0.07*glow
				chip.Scale(sc, sc)
			}
			chip.Children(func() {
				ui.Text(c, fmt.Sprintf("+%d", dispAdded)).Font(defaultAppFont).FontFeatures("tnum").
					FontSize(11.5).FontWeight(620).TextColor(p.DiffAdd).SingleLine()
			})
		}
		if removed > 0 || dispRemoved > 0 {
			glow := clamp01(delHop)
			bgAlpha := clamp01(0.52*liveF*pulse + 0.42*glow)
			chip := ui.Box(c.Key(key+"/del")).Padding(0, 3.5).Radius(4).Shrink(0)
			if bgAlpha > 0.01 {
				chip.Background(p.DangerSurface.Alpha(bgAlpha))
			}
			if delHop != 0 {
				chip.Translate(0, -3.0*delHop)
			}
			if glow > 0.005 {
				sc := 1 + 0.07*glow
				chip.Scale(sc, sc)
			}
			chip.Children(func() {
				ui.Text(c, fmt.Sprintf("-%d", dispRemoved)).Font(defaultAppFont).FontFeatures("tnum").
					FontSize(11.5).FontWeight(620).TextColor(p.DiffDel).SingleLine()
			})
		}
	})
}

func syncDisclosureState(el ui.Element, expanded map[string]bool, key string) *bool {
	st := ui.Local(el, "open:"+key, func() disclosureOpenState {
		cur := expanded[key]
		return disclosureOpenState{open: cur, last: cur}
	})
	if st.open != st.last {
		expanded[key] = st.open
	}
	cur := expanded[key]
	st.open, st.last = cur, cur
	return &st.open
}

type toolGroupSummary struct {
	language         string
	tools            []parsedTool
	live             *parsedTool
	label            string
	icon             *ui.SVG
	added, removed   int
	interruptedCount int
}

func (s *desktop) toolSummary(row *timelineRow) *toolGroupSummary {
	if summary := row.toolSummary; summary != nil && summary.language == s.prefs.Language {
		return summary
	}
	summary := &toolGroupSummary{
		language: s.prefs.Language,
		tools:    make([]parsedTool, len(row.tools)),
	}
	for i, item := range row.tools {
		summary.tools[i] = s.classifyToolEntry(item)
		if summary.tools[i].IsRunning {
			summary.live = &summary.tools[i]
		}
	}
	summary.label, summary.icon, summary.added, summary.removed, summary.interruptedCount = s.summarizeToolGroup(summary.tools)
	row.toolSummary = summary
	return summary
}

func toolCategoryOrbPhase(pt parsedTool) orbPhase {
	switch pt.Category {
	case toolCatRead, toolCatSearch, toolCatList, toolCatImage:
		return phaseToolSearch
	case toolCatEdit, toolCatScript:
		return phaseToolEdit
	case toolCatWeb, toolCatMCP:
		return phaseToolWeb
	case toolCatTest, toolCatBuild:
		return phaseToolTest
	case toolCatCommand, toolCatGit:
		low := strings.ToLower(pt.RawCommand + " " + pt.Label)
		if strings.Contains(low, "test") || strings.Contains(low, "vet") || strings.Contains(low, "build") || strings.Contains(low, "pytest") {
			return phaseToolTest
		}
		return phaseToolShell
	default:
		return phaseToolShell
	}
}

func (s *desktop) toolGroup(c *ui.Context, p palette, v *sessionView, row *timelineRow) {
	s.v1ExploreGroup(c, p, v, row)
}

func (s *desktop) toolGroupEntry(c *ui.Context, p palette, v *sessionView, row *timelineRow, index int) {
	top, bottom := float32(0), float32(0)
	if index == 0 {
		top = 2
	}
	if index == len(row.tools)-1 {
		bottom = 2
	}
	summary := s.toolSummary(row)
	e := row.tools[index]
	pt := summary.tools[index]
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	if pt.IsRunning {
		c.After(250 * time.Millisecond)
	}
	ui.Column(c).FillWidth().Margin(top, 0, bottom, 13).Padding(1, 0, bottom, 12).
		BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
		s.v1RenderStep(c, p, v, e, pt, 1, dur, 0, 0, true)
	})
}

func (s *desktop) toolItem(c *ui.Context, p palette, v *sessionView, e domain.Entry) {
	pt := s.classifyToolEntry(e)
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	if pt.IsRunning {
		c.After(250 * time.Millisecond)
	}
	s.v1RenderStep(c, p, v, e, pt, 1, dur, 0, 0, false)
}

func (s *desktop) toolEntryRow(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool) {
	dur := entryDuration(e, c.Now(), pt.IsRunning)
	s.v1RenderStep(c, p, v, e, pt, 1, dur, 0, 0, false)
}

func boolToF32(v bool) float32 {
	if v {
		return 1
	}
	return 0
}

func cleanReasoningFirstLine(body string) string {
	line := ""
	for _, raw := range strings.Split(body, "\n") {
		if t := strings.TrimSpace(raw); t != "" {
			line = t
			break
		}
	}
	if line == "" {
		return ""
	}
	line = strings.TrimLeft(line, "#>- ")
	line = strings.TrimSpace(line)
	line = strings.ReplaceAll(line, "**", "")
	line = strings.ReplaceAll(line, "__", "")
	line = strings.ReplaceAll(line, "`", "")
	line = strings.Trim(line, "*_ ")
	return strings.TrimSpace(line)
}

func cleanReasoningTitle(body string) string {
	return truncateInline(cleanReasoningFirstLine(body), 64)
}

// reasoningBodyWithoutHeadline strips a leading heading line that is already shown
// on the live thinking header so the same sentence is not rendered twice back-to-back.
func reasoningBodyWithoutHeadline(body, headline string) string {
	trimmed := strings.TrimSpace(body)
	if trimmed == "" || headline == "" {
		return trimmed
	}
	lines := strings.Split(strings.ReplaceAll(trimmed, "\r\n", "\n"), "\n")
	firstIdx := -1
	for i, raw := range lines {
		if strings.TrimSpace(raw) != "" {
			firstIdx = i
			break
		}
	}
	if firstIdx < 0 {
		return ""
	}
	if cleanReasoningFirstLine(lines[firstIdx]) != headline {
		return trimmed
	}
	rest := strings.TrimSpace(strings.Join(lines[firstIdx+1:], "\n"))
	if rest != "" {
		return rest
	}
	// Single-line thought: only show body while live if the line is long enough to truncate.
	if len([]rune(headline)) > 48 {
		return trimmed
	}
	return ""
}

func syncLiveReasoningDisclosure(el ui.Element, expanded map[string]bool, key string, live bool) *bool {
	type reasoningDisclosureState struct {
		open    bool
		last    bool
		userSet bool
	}
	st := ui.Local(el, "open:"+key, func() reasoningDisclosureState {
		// Reasoning stays open and visible by default (matching FlowDown / Lakr233 style);
		// users can click the header to fold or unfold any thought block on demand.
		cur := true
		if explicit, ok := expanded[key]; ok {
			cur = explicit
		}
		return reasoningDisclosureState{open: cur, last: cur}
	})
	if st.open != st.last {
		st.userSet = true
		expanded[key] = st.open
	}
	if explicit, ok := expanded[key]; ok {
		st.open = explicit
	} else if st.userSet {
		st.userSet = false
		st.open = true
	}
	st.last = st.open
	return &st.open
}

// pickReasoningGroupHeadline chooses the most informative summary line across a
// merged group of consecutive settled reasoning blocks (preferring real analytical
// headings over routine "Polling..." / "Waiting..." filler).
func pickReasoningGroupHeadline(entries []domain.Entry) string {
	fallback := ""
	for i := len(entries) - 1; i >= 0; i-- {
		h := cleanReasoningFirstLine(entries[i].Text)
		if h == "" {
			continue
		}
		if fallback == "" {
			fallback = h
		}
		low := strings.ToLower(h)
		if strings.HasPrefix(low, "polling") || strings.HasPrefix(low, "waiting") || strings.HasPrefix(low, "awaiting") {
			continue
		}
		return h
	}
	return fallback
}

// normalizeReasoningMarkdown promotes a standalone bold heading line ("**Title**\nBody")
// into a clean paragraph break ("**Title**\n\nBody") so reasoning summaries don't mash
// their heading and explanation onto one cramped line.
func normalizeReasoningMarkdown(src string) string {
	trimmed := strings.TrimSpace(src)
	if !strings.Contains(trimmed, "\n") {
		return trimmed
	}
	lines := strings.Split(strings.ReplaceAll(trimmed, "\r\n", "\n"), "\n")
	var out strings.Builder
	out.Grow(len(trimmed) + 8)
	for i, line := range lines {
		if i > 0 {
			out.WriteByte('\n')
		}
		out.WriteString(line)
		t := strings.TrimSpace(line)
		if len(t) >= 5 && strings.HasPrefix(t, "**") && strings.HasSuffix(t, "**") &&
			!strings.Contains(t[2:len(t)-2], "**") &&
			i+1 < len(lines) && strings.TrimSpace(lines[i+1]) != "" {
			out.WriteByte('\n')
		}
	}
	return out.String()
}

// isTailTimelineEntry reports whether e is the latest substantive entry in its run
// (ignoring routine usage/diagnostic/event telemetry).
func isTailTimelineEntry(e domain.Entry, history []domain.Entry) bool {
	if e.RunID == "" {
		return false
	}
	for i := len(history) - 1; i >= 0; i-- {
		cand := history[i]
		if cand.RunID != e.RunID {
			continue
		}
		if cand.ID == e.ID {
			return true
		}
		switch cand.Kind {
		case "usage", "diagnostic", "event":
			continue
		default:
			return false
		}
	}
	return true
}

// reasoningBlock renders one or more consecutive reasoning entries inside ONE persistent
// header and continuous vertical editorial rail (both while streaming and after settling).
// Keeping a single stable widget tree across 1 -> 2 -> N segments eliminates the abrupt
// unmount/remount snap when multi-segment thinking completes:
//   - live: breathing Sparkles + shimmering "思考中" + right-side [Esc 中断] + segments unfolding
//     smoothly beneath each other inside the same continuous rail with silky 680ms ink reveal.
//   - settled: calm Sparkles + "思考了 N 秒" (or "思考了 N 秒 · M 段") morphing cleanly in place
//     with zero layout shift (click header to fold/unfold on demand).
func (s *desktop) reasoningBlock(c *ui.Context, p palette, t domain.Thread, v *sessionView, entries []domain.Entry, isRunActive bool) {
	if len(entries) == 0 {
		return
	}
	lead := entries[0]
	tail := entries[len(entries)-1]
	now := c.Now()

	var totalDur time.Duration
	nonEmpty := make([]domain.Entry, 0, len(entries))
	rawLive := false
	anyRevealing := false
	for _, item := range entries {
		itemLive := isReasoningEntryLive(item, v.history, isRunActive)
		if itemLive {
			rawLive = true
		}
		totalDur += entryDuration(item, now, itemLive)
		if strings.TrimSpace(item.Text) != "" {
			nonEmpty = append(nonEmpty, item)
		}
		if v != nil && v.entryRevealing[item.ID] {
			anyRevealing = true
		}
	}
	isTail := isTailTimelineEntry(tail, v.history)
	graceHold := !rawLive && isRunActive && isTail && v != nil &&
		(anyRevealing || v.liveReasonGraceActive[lead.ID])
	live := rawLive || graceHold
	if len(nonEmpty) == 0 && !live && totalDur < 2500*time.Millisecond {
		// SPEC §5.3: Hide empty settled reasoning blocks shorter than 2.5s.
		return
	}
	if rawLive {
		c.After(250 * time.Millisecond)
	}

	key := lead.ID + "/reasoning"
	zh := s.isZH()
	headline := pickReasoningGroupHeadline(entries)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	hasBody := len(nonEmpty) > 0
	icTr := traceIconCrossfadeTransition(p, reduceMotion)

	appearK, seenLive := s.messageAppear(c, lead.ID+"/think", live, reduceMotion)
	root := ui.Column(c.Key(key + "/root")).FillWidth()
	openPtr := syncLiveReasoningDisclosure(root, v.expanded, key, live)
	open := *openPtr
	if appearK < 1 {
		root.Opacity(appearK)
	}
	foldDur := 200 * time.Millisecond
	foldEase := ui.EaseInOut
	if open {
		foldDur = 240 * time.Millisecond
		foldEase = ui.EaseOut
	}
	prog := root.AnimateWith("fold", boolToF32(open), foldDur, foldEase)
	if v != nil && prog > 0.001 && prog < 0.999 {
		v.list.HoldPlace()
	}
	root.Children(func() {
		hdrRow := ui.Row(c.Key(key + "/hdr-row")).FillWidth().AlignItems(ui.Center).Gap(6)
		if seenLive && !reduceMotion {
			hdrRow.Transition(traceCollapseTransition(p, false))
		}
		hdrRow.Children(func() {
			tr := ui.ButtonBase(c.Key(key+"/toggle")).Expanded(open).Grow(1).MinWidth(0).
				Height(24).Padding(0, 6, 0, 2).Gap(6).Radius(6).
				AlignItems(ui.Center).Justify(ui.Start).Transition(p.Transition)
			if hasBody {
				tr.Cursor(ui.CursorPointer).OnClick(func() {
					*openPtr = !*openPtr
					if v != nil {
						v.list.HoldPlace()
					}
				})
				if tr.Hovered() {
					tr.Background(p.SurfaceHover.Alpha(0.55))
				}
			} else {
				tr.Disabled(true)
			}

			tr.Children(func() {
				ui.Box(c.Key(key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					if live {
						ui.Box(c.Key(key+"/live-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
							v1LiveStepIcon(c, key+"/live-ic", lucide.Sparkles(), 12.5, p.RunAccent, reduceMotion)
						})
					} else {
						ui.Box(c.Key(key+"/ok-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
							ui.Icon(c, lucide.Sparkles()).Size(12, 12).FontSize(12).TextColor(reasoningNarrationIcon(p)).Shrink(0)
						})
					}
				})

				ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
					var label string
					if live {
						if zh {
							label = "思考中"
						} else {
							label = s.tr("Thinking…")
						}
					} else if len(entries) > 1 {
						if totalDur >= time.Second {
							if zh {
								label = fmt.Sprintf("思考了 %s · %d 段", formatWorkDuration(totalDur, true, false), len(entries))
							} else {
								label = fmt.Sprintf("Thought for %s · %d notes", formatWorkDuration(totalDur, false, false), len(entries))
							}
						} else if zh {
							label = fmt.Sprintf("已思考 · %d 段", len(entries))
						} else {
							label = fmt.Sprintf("Thought · %d notes", len(entries))
						}
					} else if totalDur >= time.Second {
						if zh {
							label = "思考了 " + formatWorkDuration(totalDur, true, false)
						} else {
							label = "Thought for " + formatWorkDuration(totalDur, false, false)
						}
					} else if zh {
						label = "已思考"
					} else {
						label = "Thought"
					}
					fg := p.TextSubtle
					if live {
						fg = p.TextMuted
					}
					hdrEl := liveText(c, key+"/hdr-lbl", label, live, reduceMotion).
						FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(fg).SingleLine().Shrink(0)
					if !reduceMotion {
						hdrEl.ContentTransition(traceTextMorph(false, false))
					}

					if live && totalDur >= 2*time.Second {
						ui.Text(c.Key(key+"/live-dur"), formatWorkDuration(totalDur, zh, true)).
							FontSize(11.5).FontWeight(480).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0).
							Transition(traceStopBtnTransition(p, reduceMotion))
					}

					if (!open || prog < 0.85) && headline != "" {
						prevOp := clamp01((1 - prog) * 1.45)
						if prevOp > 0.01 {
							ui.Row(c.Key(key + "/prev-wrap")).Gap(6).AlignItems(ui.Center).MinWidth(0).Shrink(1).Opacity(prevOp).Children(func() {
								ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Shrink(0)
								ui.Text(c.Key(key+"/headline"), headline).FontSize(12).TextColor(p.TextSubtle).
									SingleLine().Ellipsis("…").MinWidth(0)
							})
						}
					}
				})

				if hasBody && (tr.Hovered() || !open || prog < 0.999) {
					ui.Icon(c, lucide.ChevronRight()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			})

			if live && isRunActive && lead.RunID != "" {
				s.v1InterruptButton(c, p, lead.RunID, zh)
			}
		})

		if hasBody && (open || prog > 0.001) {
			clip := ui.Column(c.Key(key + "/body-clip")).FillWidth().Shrink(0)
			var inner ui.Element
			clip.Children(func() {
				inner = ui.Column(c.Key(key+"/body-inner")).FillWidth().Shrink(0).Padding(0, 0, 2, 11.25)
				if prog < 0.999 {
					opScale := float32(1.45)
					if !open {
						opScale = 1.35
					}
					inner.Opacity(clamp01(prog*opScale)).Translate(0, -(1-prog)*6)
				}
				inner.Children(func() {
					bodyCol := ui.Column(c.Key(key+"/body")).FillWidth().Gap(6).
						Padding(2, 4, 4, 16).
						BorderWidth(0, 0, 0, 1.5).BorderColor(traceSpineColor(p, live))
					if !reduceMotion {
						bodyCol.Transition(ui.ElementTransition{
							Duration: 220 * time.Millisecond,
							Ease:     motion.SoftEase,
							Colors:   true,
						})
					}
					bodyCol.Children(func() {
						for idx, item := range nonEmpty {
							itemRawLive := isReasoningEntryLive(item, v.history, isRunActive)
							itemArrived := v != nil && v.liveArrived[item.ID]
							itemLiveAnim := itemRawLive || itemArrived
							seg := ui.Box(c.Key(item.ID + "/seg")).FillWidth()
							if !reduceMotion && idx > 0 && (itemLiveAnim || live || seenLive) {
								seg.Transition(traceCollapseTransition(p, false))
							}
							seg.Children(func() {
								mdEl := s.chatMarkdownNarration(c, t, item.ID+"/think-md", normalizeReasoningMarkdown(item.Text), lmarkdown.MarkdownProps{
									Variant:     lmarkdown.Chat,
									FontSize:    12.5,
									LineHeight:  1.55,
									Animated:    itemLiveAnim && !reduceMotion,
									Smoothing:   lmarkdown.Silky,
									Granularity: lmarkdown.ByWord,
								})
								if itemArrived {
									delete(v.liveArrived, item.ID)
								}
								if isRunActive && open && v != nil {
									revealed := !itemRawLive && chatMarkdownRevealed(mdEl)
									if v.entryRevealing == nil {
										v.entryRevealing = make(map[string]bool, 16)
									}
									if revealed {
										delete(v.entryRevealing, item.ID)
									} else if itemLiveAnim || v.entryRevealing[item.ID] {
										v.entryRevealing[item.ID] = true
									}
								} else if v != nil {
									delete(v.entryRevealing, item.ID)
								}
							})
						}
					})
				})
			})
			measuredH := ui.Local(root, "body-h:"+key, func() *float32 { h := float32(0); return &h })
			if bh := inner.Bounds().H; bh > 0 {
				**measuredH = bh
			}
			if prog < 0.999 {
				clip.ClipY().Height(prog * **measuredH)
			}
		} else if v != nil {
			for _, item := range entries {
				delete(v.entryRevealing, item.ID)
			}
		}
	})
}
