package ui

import (
	"encoding/json"
	"fmt"
	"path"
	"regexp"
	"strconv"
	"strings"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/code"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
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

type parsedTool struct {
	Category      toolCategory
	Icon          *ui.SVG
	Label         string
	RawCommand    string
	FileKey       string
	IsDiff        bool
	IsRunning     bool
	IsInterrupted bool
	IsRealError   bool
	ExitCode      *int
}

var (
	shellLauncherPrefixRe = regexp.MustCompile(`^(?:/usr/bin/env\s+)?(?:(?:/[^\s]*/)?(?:zsh|bash|sh|fish|dash)|powershell(?:\.exe)?|pwsh(?:\.exe)?|cmd(?:\.exe)?)\s+(?:-(?:l?c|Command)|/c)\s+`)
	exitCodeParenRe       = regexp.MustCompile(`\((\-?\d+)\)\s*$`)
)

// unwrapShellCommand strips only an authentic leading shell launcher wrapper
// (e.g. `/bin/zsh -lc "..."` or `powershell -Command "..."`) without accidentally
// splitting mid-command flags like `wc -c` or `rg -c`.
func unwrapShellCommand(raw string) string {
	s := strings.TrimSpace(raw)
	if loc := shellLauncherPrefixRe.FindStringIndex(s); loc != nil {
		inner := strings.TrimSpace(s[loc[1]:])
		if len(inner) >= 2 {
			first, last := inner[0], inner[len(inner)-1]
			if first == '\'' && last == '\'' {
				inner = inner[1 : len(inner)-1]
			} else if first == '"' && last == '"' {
				inner = unescapeShellDoubleQuoted(inner[1 : len(inner)-1])
			} else if first == '"' || first == '\'' {
				// Occasionally truncated shell wrappers omit the closing quote.
				inner = inner[1:]
			}
		}
		return strings.TrimSpace(inner)
	}
	if len(s) >= 2 {
		first, last := s[0], s[len(s)-1]
		if (first == '\'' && last == '\'') || (first == '"' && last == '"') {
			s = s[1 : len(s)-1]
		}
	}
	return strings.TrimSpace(s)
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
			if trimmed == heredocDelim {
				heredocDelim = ""
			}
			continue
		}
		if !inSingle && !inDouble {
			if trimmed == "" || strings.HasPrefix(trimmed, "#") {
				continue
			}
			count++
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
		return ""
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

func extractChangedFileNames(diffText string) []string {
	var files []string
	seen := make(map[string]struct{}, 4)
	for _, block := range strings.Split(diffText, "\n\n") {
		line := strings.TrimSpace(block)
		if idx := strings.IndexByte(line, '\n'); idx >= 0 {
			line = strings.TrimSpace(line[:idx])
		}
		if line == "" || strings.HasPrefix(line, "+") || strings.HasPrefix(line, "-") || strings.HasPrefix(line, "@@") {
			continue
		}
		if _, dup := seen[line]; !dup {
			seen[line] = struct{}{}
			files = append(files, line)
		}
	}
	return files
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

	pt := parsedTool{
		Category:   toolCatCommand,
		Icon:       lucide.Terminal(),
		RawCommand: unwrapped,
		IsRunning:  running,
		ExitCode:   exitCode,
	}
	if len(tokens) == 0 {
		if running {
			pt.Label = s.tr("Running command…")
		} else {
			pt.Label = s.tr("Ran command")
		}
		return pt
	}

	tool := strings.ToLower(path.Base(tokens[0]))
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

	switch tool {
	case "cat", "nl", "head", "tail", "less", "more", "bat":
		pt.Category = toolCatRead
		pt.Icon = lucide.FileText()
		pos := positionals("nbcw")
		target := ""
		if len(pos) > 0 {
			pt.FileKey = pos[len(pos)-1]
			target = shortBasePath(pt.FileKey)
		}
		if target == "" {
			if zh {
				if running {
					pt.Label = "正在读取文件"
				} else {
					pt.Label = "读取文件"
				}
			} else if running {
				pt.Label = "Reading file"
			} else {
				pt.Label = "Read file"
			}
		} else if zh {
			if running {
				pt.Label = "正在读取 " + target
			} else {
				pt.Label = "读取 " + target
			}
		} else if running {
			pt.Label = "Reading " + target
		} else {
			pt.Label = "Read " + target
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
		} else if len(pos) == 1 && (strings.Contains(pos[0], "/") || strings.Contains(pos[0], ".")) {
			fileArg = pos[0]
		}
		if !isInPlace && fileArg != "" {
			pt.Category = toolCatRead
			pt.Icon = lucide.FileText()
			pt.FileKey = fileArg
			target := shortBasePath(fileArg)
			if zh {
				if running {
					pt.Label = "正在读取 " + target
				} else {
					pt.Label = "读取 " + target
				}
			} else if running {
				pt.Label = "Reading " + target
			} else {
				pt.Label = "Read " + target
			}
			return pt
		}

	case "rg", "grep", "egrep", "fgrep", "ag", "ack":
		pt.Category = toolCatSearch
		pt.Icon = lucide.Search()
		isFilesMode := false
		for _, a := range args {
			if a == "--files" || a == "-l" || a == "--files-with-matches" {
				isFilesMode = true
				break
			}
		}
		pos := positionals("gtemABCGf")
		if isFilesMode && tool == "rg" {
			scope := ""
			if len(pos) > 0 {
				scope = compactPathTail(pos[0])
			}
			if zh {
				if running {
					pt.Label = strings.TrimSpace("正在查找文件 " + scope)
				} else {
					pt.Label = strings.TrimSpace("查找文件 " + scope)
				}
			} else if running {
				pt.Label = strings.TrimSpace("Listing files " + scope)
			} else {
				pt.Label = strings.TrimSpace("Listed files " + scope)
			}
			return pt
		}
		pattern, scope := "", ""
		if len(pos) > 0 {
			pattern = cleanSearchPattern(pos[0])
		}
		if len(pos) > 1 {
			scope = compactPathTail(pos[len(pos)-1])
		}
		if zh {
			verb := "搜索"
			if running {
				verb = "正在搜索"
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
			verb := "Searched"
			if running {
				verb = "Searching"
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
		return pt

	case "ls", "tree", "dir":
		pt.Category = toolCatSearch
		pt.Icon = lucide.Folder()
		pos := positionals("")
		scope := ""
		if len(pos) > 0 {
			scope = compactPathTail(pos[len(pos)-1])
		}
		if zh {
			verb := "列出目录"
			if running {
				verb = "正在列出目录"
			}
			pt.Label = strings.TrimSpace(verb + " " + scope)
		} else {
			verb := "Listed"
			if running {
				verb = "Listing"
			}
			if scope == "" {
				scope = "directory"
			}
			pt.Label = verb + " " + scope
		}
		return pt

	case "find", "fd":
		pt.Category = toolCatSearch
		pt.Icon = lucide.Search()
		pos := positionals("")
		scope := ""
		if len(pos) > 0 {
			scope = compactPathTail(pos[0])
		}
		if zh {
			verb := "查找文件"
			if running {
				verb = "正在查找文件"
			}
			pt.Label = strings.TrimSpace(verb + " " + scope)
		} else {
			verb := "Found files"
			if running {
				verb = "Finding files"
			}
			if scope != "" {
				pt.Label = verb + " in " + scope
			} else {
				pt.Label = verb
			}
		}
		return pt

	case "git":
		pt.Category = toolCatCommand
		pt.Icon = lucide.GitBranch()
		sub := ""
		if len(args) > 0 {
			sub = args[0]
		}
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
		return pt

	case "python", "python3", "node", "bun", "deno", "ruby", "perl":
		pt.Category = toolCatCommand
		pt.Icon = lucide.Terminal()
		inline := false
		for _, a := range args {
			if a == "-e" || a == "-c" || a == "-" || strings.HasPrefix(a, "<<") {
				inline = true
				break
			}
		}
		if inline || strings.Contains(unwrapped, "\n") {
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
	compact := cleanInlineCommandPreview(seg, 46)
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

func (s *desktop) classifyToolEntry(e domain.Entry) parsedTool {
	title := strings.TrimSpace(e.Title)
	lowerStatus := strings.ToLower(strings.TrimSpace(e.Status))
	rawInFlight := lowerStatus == "inprogress" || lowerStatus == "running"
	runState := s.runStateFor(e.RunID)
	runLive := runState == domain.Dispatching || runState == domain.Running || runState == domain.Cancelling
	running := runLive && rawInFlight
	interrupted := lowerStatus == "interrupted" || (!runLive && rawInFlight && runState != domain.Completed)
	exitCode := parseExitCode(lowerStatus)
	isErr := strings.HasPrefix(lowerStatus, "failed") || strings.HasPrefix(lowerStatus, "declined")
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
		return parsedTool{
			Category:      toolCatSubagent,
			Icon:          ic,
			Label:         info.Role,
			IsRunning:     info.IsRunning,
			IsInterrupted: info.IsInterrupted,
			IsRealError:   info.IsError,
		}
	}

	// 1. Codex Shell commands (`Shell · ...`)
	if rawCmd, ok := strings.CutPrefix(title, "Shell · "); ok {
		pt := s.classifyShellCommand(rawCmd, running, exitCode)
		// For grep/rg, exit code 1 means "no matches found", which is normal rather than an error.
		if isErr && pt.Category == toolCatSearch && exitCode != nil && *exitCode == 1 {
			isErr = false
		}
		pt.IsRealError = isErr
		pt.IsInterrupted = interrupted
		return pt
	}

	// 2. File changes (`File changes` / `Edit` / `Write` / `edit_file`)
	lowerTitle := strings.ToLower(title)
	if title == "File changes" || lowerTitle == "edit" || lowerTitle == "write" || lowerTitle == "multiedit" ||
		lowerTitle == "edit_file" || lowerTitle == "write_file" || lowerTitle == "replace_file_content" || lowerTitle == "multi_replace_file_content" {
		var files []string
		if title == "File changes" || !strings.HasPrefix(strings.TrimSpace(e.Text), "{") {
			files = extractChangedFileNames(e.Text)
		}
		if fp := extractJSONField(e.Text, "file_path", "filePath", "path", "targetFile", "target_file"); fp != "" && len(files) == 0 {
			files = []string{fp}
		}
		pt := parsedTool{
			Category:      toolCatEdit,
			Icon:          lucide.Pencil(),
			IsDiff:        title == "File changes" || strings.Contains(e.Text, "\n+") || strings.Contains(e.Text, "\n-"),
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
			ExitCode:      exitCode,
		}
		switch len(files) {
		case 0:
			if zh {
				if running {
					pt.Label = "正在编辑文件"
				} else {
					pt.Label = "编辑文件"
				}
			} else if running {
				pt.Label = "Editing file"
			} else {
				pt.Label = "Edited file"
			}
		case 1:
			pt.FileKey = files[0]
			name := shortBasePath(files[0])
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
			pt.FileKey = files[0]
			if zh {
				pt.Label = fmt.Sprintf("编辑 %s 等 %d 个文件", shortBasePath(files[0]), len(files))
			} else {
				pt.Label = fmt.Sprintf("Edited %d files", len(files))
			}
		}
		return pt
	}

	// 3. Claude / AGY Read, Grep, Glob, Bash
	switch lowerTitle {
	case "read", "read_file", "view_file":
		fp := extractJSONField(e.Text, "file_path", "filePath", "path", "absolutePath", "targetFile", "uri")
		name := shortBasePath(fp)
		lbl := s.tr("Read file")
		if name == "" && running {
			if zh {
				lbl = "正在读取文件"
			} else {
				lbl = "Reading file"
			}
		} else if name != "" {
			if zh {
				if running {
					lbl = "正在读取 " + name
				} else {
					lbl = "读取 " + name
				}
			} else if running {
				lbl = "Reading " + name
			} else {
				lbl = "Read " + name
			}
		}
		return parsedTool{
			Category:      toolCatRead,
			Icon:          lucide.FileText(),
			Label:         lbl,
			FileKey:       fp,
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
		}
	case "grep", "grep_search", "search":
		pat := truncateInline(extractJSONField(e.Text, "pattern", "query"), 28)
		scope := compactPathTail(extractJSONField(e.Text, "path", "directory", "searchPath", "search_path"))
		lbl := s.tr("Searched codebase")
		if zh {
			verb := "搜索"
			if running {
				verb = "正在搜索"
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
			verb := "Searched"
			if running {
				verb = "Searching"
			}
			if pat != "" {
				lbl = fmt.Sprintf("%s %q", verb, pat)
			}
		}
		return parsedTool{
			Category:      toolCatSearch,
			Icon:          lucide.Search(),
			Label:         lbl,
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
		}
	case "glob", "find_by_name", "list_dir":
		pat := truncateInline(extractJSONField(e.Text, "pattern", "path", "directory", "searchDirectory", "directoryPath"), 32)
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
		return parsedTool{
			Category:      toolCatSearch,
			Icon:          lucide.Search(),
			Label:         lbl,
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
		}
	case "bash", "run_command", "shell":
		if cmd := extractJSONField(e.Text, "command", "cmd", "commandLine", "command_line"); cmd != "" {
			pt := s.classifyShellCommand(cmd, running, exitCode)
			if isErr && pt.Category == toolCatSearch && exitCode != nil && *exitCode == 1 {
				isErr = false
			}
			pt.IsRealError = isErr
			pt.IsInterrupted = interrupted
			return pt
		}
	}

	// 4. Web search / WebFetch
	if q, ok := strings.CutPrefix(title, "Web search"); ok {
		q = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(q), "·"))
		lbl := s.tr("Web search")
		if q != "" {
			lbl += " · " + truncateInline(q, 38)
		}
		return parsedTool{
			Category:      toolCatWeb,
			Icon:          lucide.Globe(),
			Label:         lbl,
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
		}
	}
	if lowerTitle == "webfetch" || lowerTitle == "web_fetch" {
		u := truncateInline(extractJSONField(e.Text, "url", "uri"), 42)
		lbl := s.tr("Fetched page")
		if u != "" {
			lbl = lbl + " · " + u
		}
		return parsedTool{
			Category:      toolCatWeb,
			Icon:          lucide.Globe(),
			Label:         lbl,
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
		}
	}

	if title == "" {
		title = s.tr("Tool output")
	}
	return parsedTool{
		Category:      toolCatTool,
		Icon:          lucide.Wrench(),
		Label:         s.tr(title),
		IsRunning:     running,
		IsInterrupted: interrupted,
		IsRealError:   isErr,
		ExitCode:      exitCode,
	}
}

func (s *desktop) summarizeToolGroup(parsed []parsedTool) (label string, icon *ui.SVG, errorCount int, interruptedCount int) {
	if len(parsed) == 0 {
		return s.tr("Tool activity"), lucide.Wrench(), 0, 0
	}
	icon = parsed[0].Icon
	counts := map[toolCategory]int{}
	distinctFiles := map[toolCategory]map[string]struct{}{}
	for _, pt := range parsed {
		if pt.IsRealError {
			errorCount++
		}
		if pt.IsInterrupted {
			interruptedCount++
		}
		if (pt.Category == toolCatRead || pt.Category == toolCatEdit) && pt.FileKey != "" {
			if distinctFiles[pt.Category] == nil {
				distinctFiles[pt.Category] = make(map[string]struct{}, 4)
			}
			distinctFiles[pt.Category][pt.FileKey] = struct{}{}
			continue
		}
		counts[pt.Category]++
	}
	for cat, set := range distinctFiles {
		counts[cat] += len(set)
	}

	zh := s.isZH()
	order := []toolCategory{toolCatSubagent, toolCatRead, toolCatSearch, toolCatEdit, toolCatCommand, toolCatWeb, toolCatTool}
	var parts []string
	for _, cat := range order {
		n := counts[cat]
		if n <= 0 {
			continue
		}
		if zh {
			switch cat {
			case toolCatSubagent:
				parts = append(parts, fmt.Sprintf("调度了 %d 个子代理", n))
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
		return fmt.Sprintf("%s · %d", s.tr("Tool activity"), len(parsed)), icon, errorCount, interruptedCount
	}
	return strings.Join(parts, sep), icon, errorCount, interruptedCount
}

type disclosureOpenState struct {
	open bool
	last bool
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

// toolGroup renders a T3 Code × Synara semantic disclosure row for a consecutive run of
// tool calls: settled runs fold into a quiet natural-language summary ("读取了 6 个文件、搜索了 9 次"),
// while live runs shimmer with the latest active call via Lobe UI's Shiny text.
func (s *desktop) toolGroup(c *ui.Context, p palette, v *sessionView, items []domain.Entry) {
	if len(items) == 0 {
		return
	}
	parsed := make([]parsedTool, len(items))
	var liveEntry *parsedTool
	for i, it := range items {
		parsed[i] = s.classifyToolEntry(it)
		if parsed[i].IsRunning {
			pt := parsed[i]
			liveEntry = &pt
		}
	}

	key := items[0].ID + "/group"
	summaryLabel, leadIcon, errCount, interruptedCount := s.summarizeToolGroup(parsed)

	acc := ui.AccordionBase(c.Key(key + "/acc"))
	openPtr := syncDisclosureState(acc.Root, v.expanded, key)
	open := *openPtr
	acc.Root.FillWidth().Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()

		tr := sec.Trigger.AlignSelf(ui.Start).MaxWidth(760).Height(26).Padding(0, 6, 0, 2).
			Gap(6).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if tr.Hovered() {
			tr.Background(p.SurfaceHover.Alpha(0.65))
		}
		fg := p.TextMuted
		icCol := p.IconMuted
		if tr.Hovered() || open {
			fg = p.Text
			icCol = p.TextMuted
		}

		tr.Children(func() {
			if liveEntry != nil {
				spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(13).TextColor(p.TextMuted).Shrink(0)
				spin.Rotate(spin.Loop("spin", 1100*time.Millisecond, ui.Linear) * 360)
				display.Text(c, liveEntry.Label, display.TextProps{
					FontSize: 12.5,
					Type:     display.TextSecondary,
					Rows:     1,
					Shiny:    true,
				}).Ellipsis("…").MinWidth(0)
				if len(items) > 1 {
					ui.Text(c, fmt.Sprintf("· %d", len(items))).Font("monospace").FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
			} else {
				ui.Icon(c, leadIcon).FontSize(13).TextColor(icCol).Shrink(0)
				ui.Text(c, summaryLabel).FontSize(12.5).FontWeight(480).TextColor(fg).
					SingleLine().Ellipsis("…").MinWidth(0)
				if errCount > 0 {
					errText := fmt.Sprintf("· %d %s", errCount, s.tr("failed"))
					ui.Text(c, errText).FontSize(11.5).TextColor(p.Danger.Alpha(0.85)).SingleLine().Shrink(0)
				}
				if interruptedCount > 0 {
					ui.Text(c, "· "+s.tr("stopped")).FontSize(11.5).TextColor(p.Warning.Alpha(0.85)).SingleLine().Shrink(0)
				}
			}
			ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
		})

		panel := sec.Panel(func() {
			// Quiet Synara-style vertical rail timeline — no boxed table, no noisy green pills
			ui.Column(c).FillWidth().Margin(3, 0, 2, 7).Padding(2, 0, 2, 12).
				BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Gap(2).Children(func() {
				for i, item := range items {
					s.toolEntryRow(c, p, v, item, parsed[i])
				}
			})
		})
		if panel != (ui.Element{}) {
			panel.Opacity(prog)
		}
	})
}

func (s *desktop) toolItem(c *ui.Context, p palette, v *sessionView, e domain.Entry) {
	s.toolEntryRow(c, p, v, e, s.classifyToolEntry(e))
}

func (s *desktop) toolEntryRow(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool) {
	hasDetails := strings.TrimSpace(e.Text) != "" || pt.RawCommand != ""

	acc := ui.AccordionBase(c.Key("tool-acc-" + e.ID))
	openPtr := syncDisclosureState(acc.Root, v.expanded, e.ID)
	expanded := *openPtr
	acc.Root.FillWidth().Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()

		row := sec.Trigger.AlignSelf(ui.Start).MaxWidth(720).MinHeight(26).Padding(2, 6, 2, 4).Radius(6).
			Gap(6).AlignItems(ui.Center).Justify(ui.Start).Transition(uiButtonTransition)
		if hasDetails {
			row.Cursor(ui.CursorPointer)
			if row.Hovered() {
				row.Background(p.SurfaceHover.Alpha(0.65))
			}
		} else {
			row.Disabled(true)
		}

		fg := p.TextMuted
		icCol := p.IconMuted
		if row.Hovered() || expanded {
			fg = p.Text
			icCol = p.TextMuted
		}
		if pt.IsRealError {
			icCol = p.Danger.Alpha(0.85)
		} else if pt.IsInterrupted {
			icCol = p.Warning.Alpha(0.82)
		}

		row.Children(func() {
			if pt.IsRunning {
				spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(12.5).TextColor(p.TextMuted).Shrink(0)
				spin.Rotate(spin.Loop("spin", 1100*time.Millisecond, ui.Linear) * 360)
				display.Text(c, pt.Label, display.TextProps{
					FontSize: 12.5,
					Type:     display.TextSecondary,
					Rows:     1,
					Shiny:    true,
				}).Ellipsis("…").MinWidth(0)
			} else {
				if pt.FileKey != "" && (pt.Category == toolCatRead || pt.Category == toolCatEdit) {
					fileIconView(c, pt.FileKey, 13.5)
				} else {
					ui.Icon(c, pt.Icon).FontSize(12.5).TextColor(icCol).Shrink(0)
				}
				ui.Text(c, pt.Label).FontSize(12.5).FontWeight(460).TextColor(fg).
					SingleLine().Ellipsis("…").MinWidth(0)
			}

			if pt.IsRealError {
				errLbl := s.tr("failed")
				if pt.ExitCode != nil && *pt.ExitCode != 0 {
					errLbl = fmt.Sprintf("%s (%d)", s.tr("failed"), *pt.ExitCode)
				}
				ui.Text(c, "· "+errLbl).FontSize(11).TextColor(p.Danger.Alpha(0.85)).SingleLine().Shrink(0)
			} else if pt.IsInterrupted {
				ui.Text(c, "· "+s.tr("stopped")).FontSize(11).TextColor(p.Warning.Alpha(0.85)).SingleLine().Shrink(0)
			}

			if hasDetails && (row.Hovered() || expanded) {
				ui.Icon(c, lucide.ChevronRight()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
			}
		})

		if pt.RawCommand != "" && !expanded {
			overlay.Tooltip(c, row, truncateInline(pt.RawCommand, 160), overlay.TooltipProps{})
		}

		if hasDetails {
			outText := strings.Trim(e.Text, "\r\n")
			hasCmd := strings.TrimSpace(pt.RawCommand) != ""
			hasOut := strings.TrimSpace(outText) != ""
			cmdHeaderBg := p.Surface
			if p.Dark {
				cmdHeaderBg = p.SurfaceRaised.Alpha(0.55)
			}

			panel := sec.Panel(func() {
				ui.Column(c).FillWidth().Padding(4, 2, 8, 18).Children(func() {
					// Single unified terminal/inspector card (never double-stacked or line-clipped)
					card := ui.Column(c.Key("tool-card-"+e.ID)).FillWidth().Radius(10).
						Background(p.CodeBg).Border(1, p.CodeBorder).Clip()
					if !p.Dark {
						card.Shadow(0, 1, 3, 0, ui.RGBA(15, 23, 42, 0.04))
					}
					card.Children(func() {
						if hasCmd {
							cmdText := strings.Trim(pt.RawCommand, "\r\n")
							cmdDisplay := "$ " + cmdText
							cmdBar := ui.Row(c.Key("tool-cmd-bar-"+e.ID)).FillWidth().AlignItems(ui.Start).
								Background(cmdHeaderBg)
							if hasOut {
								cmdBar.BorderWidth(0, 0, 1, 0).BorderColor(p.CodeBorder)
							}
							cmdBar.Children(func() {
								ui.Scroll(c.Key("tool-cmd-"+e.ID)).MaxHeight(132).Grow(1).MinWidth(0).Children(func() {
									code.Highlighter(c.Key("cmd-hl-"+e.ID), cmdDisplay, code.HighlighterProps{
										Language:     "bash",
										Variant:      code.Borderless,
										Wrap:         true,
										HideLanguage: true,
										NoCopy:       true,
										FontSize:     11.5,
									})
								})
								ui.Box(c).Padding(6, 6, 4, 2).Shrink(0).Children(func() {
									action.CopyButton(c.Key("copy-cmd-"+e.ID), cmdText, action.CopyButtonProps{Size: ltheme.Small})
								})
							})
						}
						if hasOut {
							lang := ""
							if pt.IsDiff {
								lang = "diff"
							}
							outWrap := ui.Box(c.Key("tool-out-wrap-"+e.ID)).FillWidth()
							outWrap.Children(func() {
								ui.Scroll(c.Key("tool-output-"+e.ID)).MaxHeight(240).FillWidth().Children(func() {
									code.Highlighter(c.Key("hl-"+e.ID), outText, code.HighlighterProps{
										Language:     lang,
										Variant:      code.Borderless,
										Wrap:         true,
										HideLanguage: lang == "",
										NoCopy:       true,
										FontSize:     11.5,
									})
								})
								showOutCopy := outWrap.Hovered() || outWrap.FocusWithin()
								outCopyOp := outWrap.Animate("out-copy-op", boolToF32(showOutCopy), 130*time.Millisecond)
								copyWrap := ui.Box(c).Absolute().Top(6).Right(6).Radius(6).
									Background(p.CodeBg.Alpha(0.92)).Opacity(outCopyOp)
								if !showOutCopy {
									copyWrap.PassThrough()
								}
								copyWrap.Children(func() {
									action.CopyButton(c.Key("copy-out-"+e.ID), outText, action.CopyButtonProps{Size: ltheme.Small})
								})
							})
						}
					})
				})
			})
			if panel != (ui.Element{}) {
				panel.Opacity(prog)
			}
		}
	})
}

func boolToF32(v bool) float32 {
	if v {
		return 1
	}
	return 0
}

func cleanReasoningTitle(body string) string {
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
	return truncateInline(strings.TrimSpace(line), 64)
}

// reasoningEntry renders collapsible agent reasoning / thinking trace using Lobe UI's
// Shiny text while live and quiet Accordion disclosure once settled.
func (s *desktop) reasoningEntry(c *ui.Context, p palette, t domain.Thread, v *sessionView, e domain.Entry, isRunActive bool) {
	body := strings.TrimSpace(e.Text)
	if body == "" {
		return
	}
	live := isRunActive && e.Status != "completed" && e.Status != "failed" && e.Status != "interrupted"
	key := e.ID + "/reasoning"

	firstLine := cleanReasoningTitle(body)

	acc := ui.AccordionBase(c.Key(key + "/acc"))
	openPtr := syncDisclosureState(acc.Root, v.expanded, key)
	open := *openPtr
	acc.Root.FillWidth().Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()

		tr := sec.Trigger.AlignSelf(ui.Start).MaxWidth(760).Height(26).Padding(0, 6, 0, 2).
			Gap(6).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if tr.Hovered() {
			tr.Background(p.SurfaceHover.Alpha(0.65))
		}
		fg := p.TextMuted
		if tr.Hovered() || open {
			fg = p.Text
		}

		tr.Children(func() {
			ui.Icon(c, lucide.Lightbulb()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
			if live {
				lbl := s.tr("Thinking…")
				if firstLine != "" {
					lbl = firstLine
				}
				display.Text(c, lbl, display.TextProps{
					FontSize: 12.5,
					Type:     display.TextSecondary,
					Rows:     1,
					Shiny:    true,
				}).Ellipsis("…").MinWidth(0)
			} else {
				lbl := s.tr("Thought process")
				if firstLine != "" {
					lbl = firstLine
				}
				ui.Text(c, lbl).FontSize(12.5).FontWeight(460).TextColor(fg).
					SingleLine().Ellipsis("…").MinWidth(0)
			}
			ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
		})

		panel := sec.Panel(func() {
			ui.Column(c).FillWidth().Margin(3, 0, 2, 7).Padding(4, 4, 4, 12).
				BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
				s.chatMarkdown(c, t, e.ID+"/think-md", body, lmarkdown.MarkdownProps{
					Variant:     lmarkdown.Chat,
					FontSize:    12.5,
					LineHeight:  1.5,
					Animated:    live,
					Smoothing:   lmarkdown.Balanced,
					Granularity: lmarkdown.ByChar,
				})
			})
		})
		if panel != (ui.Element{}) {
			panel.Opacity(prog)
		}
	})
}
