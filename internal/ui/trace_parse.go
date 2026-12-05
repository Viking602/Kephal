package ui

import (
	"fmt"
	"math"
	"path"
	"regexp"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
	"kephal/internal/platform"
)

// Additional V1 Breathing Trace tool categories (tool-calls-v3 §5.3).
const (
	toolCatList   toolCategory = "list"
	toolCatGit    toolCategory = "git"
	toolCatScript toolCategory = "script"
	toolCatBuild  toolCategory = "build"
	toolCatTest   toolCategory = "test"
	toolCatMCP    toolCategory = "mcp"
	toolCatImage  toolCategory = "image"
)

type testSummary struct {
	Pass   int
	Fail   int
	Skip   int
	Failed []string
}

var (
	// Handles quoted Windows executable paths ("C:\WINDOWS\...\powershell.exe" -Command ...)
	// as well as POSIX /bin/zsh -lc and double-escaped backslashes (SPEC §5.8, §7.1 #10).
	quotedShellLauncherRe = regexp.MustCompile(`(?i)^(?:"[^"]*(?:powershell|pwsh|cmd|bash|zsh|sh)(?:\.exe)?"|'[^']*(?:powershell|pwsh|cmd|bash|zsh|sh)(?:\.exe)?'|(?:[a-z]:[\\/]+|/)(?:[^\s]*[\\/]+)?(?:powershell|pwsh|cmd|bash|zsh|sh)(?:\.exe)?)\s+(?:(?:-NoProfile|-NoLogo|-NonInteractive|-ExecutionPolicy\s+\S+|-WindowStyle\s+\S+)\s+)*(?:-(?:l?c|Command|EncodedCommand)|/[cCkK])\s+`)
	psUTF8BoilerplateRe   = regexp.MustCompile(`(?i)^(?:\[Console\]::(?:Output|Input)Encoding\s*=\s*[^;\n]+[;\s]*|\$OutputEncoding\s*=\s*[^;\n]+[;\s]*|\$ErrorActionPreference\s*=\s*[^;\n]+[;\s]*|chcp\s+65001(?:\s*(?:>\s*\$null|\|\s*Out-Null))?[;\s]*)+`)
	goTestFailLineRe      = regexp.MustCompile(`^\s*---\s+FAIL:\s+(\S+)`)
	goTestOkPkgRe         = regexp.MustCompile(`^ok\s+\S+`)
	goTestPassLineRe      = regexp.MustCompile(`^\s*---\s+PASS:\s+\S+`)
	goFileLocRe           = regexp.MustCompile(`([A-Za-z0-9_./\\-]+\.(?:go|ts|tsx|js|jsx|py|rs|java|c|cpp|h|md|json|yaml|yml):\d+(?::\d+)?)`)
	pyFileWriteRe         = regexp.MustCompile(`(?i)(?:write_text|write_bytes|open\([^)]*['"][wa]\+?b?['"]|os\.replace|shutil\.move|Set-Content|Out-File)`)
	scriptFileRefRe       = regexp.MustCompile(`['"]([A-Za-z0-9_./\\-]+\.(?:go|ts|tsx|js|jsx|py|rs|md|json|yaml|yml|css|html|ps1|sh))['"]`)
	sedRangeRe            = regexp.MustCompile(`^(\d+),(\d+)p$`)
	psSkipFirstRe         = regexp.MustCompile(`(?i)-Skip\s+(\d+).*-First\s+(\d+)`)
	psTotalCountRe        = regexp.MustCompile(`(?i)-TotalCount\s+(\d+)`)
	sensitiveRedactRe     = regexp.MustCompile(`(?i)(?:sk-[a-z0-9_-]{12,}|ghp_[a-z0-9]{12,}|gho_[a-z0-9]{12,}|Bearer\s+[A-Za-z0-9._-]{16,}|[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})`)
	v1EaseOutStrong       = ui.CubicBezier(0.22, 1, 0.36, 1)
)

// stripPSBoilerplate removes leading Windows PowerShell UTF-8 encoding / chcp
// preamble statements so the user sees the actual command body (SPEC §5.8).
func stripPSBoilerplate(s string) string {
	s = strings.TrimSpace(s)
	for {
		next := strings.TrimSpace(psUTF8BoilerplateRe.ReplaceAllString(s, ""))
		if next == s {
			break
		}
		s = next
	}
	return s
}

// unwrapShellCommandV3 cleans shell launcher wrappers including quoted Windows
// paths, double-escaped backslashes, and UTF-8 PowerShell preambles.
func unwrapShellCommandV3(raw string) string {
	s := strings.TrimSpace(raw)
	// Collapse doubled backslashes inside quoted Windows executable paths at the start.
	if strings.HasPrefix(s, `"`) && strings.Contains(s, `\\`) {
		if end := strings.IndexByte(s[1:], '"'); end > 0 {
			head := strings.ReplaceAll(s[:end+2], `\\`, `\`)
			s = head + s[end+2:]
		}
	}
	if loc := quotedShellLauncherRe.FindStringIndex(s); loc != nil {
		inner := strings.TrimSpace(s[loc[1]:])
		if len(inner) >= 2 {
			first, last := inner[0], inner[len(inner)-1]
			if first == '\'' && last == '\'' {
				inner = strings.ReplaceAll(inner[1:len(inner)-1], "''", "'")
			} else if first == '"' && last == '"' {
				inner = unescapeShellDoubleQuoted(inner[1 : len(inner)-1])
			} else if first == '"' || first == '\'' {
				inner = inner[1:]
			}
		}
		return stripPSBoilerplate(inner)
	}
	if loc := shellLauncherPrefixRe.FindStringIndex(s); loc != nil {
		inner := strings.TrimSpace(s[loc[1]:])
		if len(inner) >= 2 {
			first, last := inner[0], inner[len(inner)-1]
			if first == '\'' && last == '\'' {
				inner = strings.ReplaceAll(inner[1:len(inner)-1], "''", "'")
			} else if first == '"' && last == '"' {
				inner = unescapeShellDoubleQuoted(inner[1 : len(inner)-1])
			} else if first == '"' || first == '\'' {
				inner = inner[1:]
			}
		}
		return stripPSBoilerplate(inner)
	}
	if len(s) >= 2 {
		first, last := s[0], s[len(s)-1]
		if (first == '\'' && last == '\'') || (first == '"' && last == '"') {
			s = s[1 : len(s)-1]
		}
	}
	return stripPSBoilerplate(s)
}

// splitChainedReadOnlyStatements splits `;` or `&&` top-level segments (outside quotes)
// so compound PowerShell exploration commands like `git status; Get-Content foo.go`
// can be detected as read-only exploration groups (SPEC §5.4).
func splitTopLevelShellSegments(cmd string) []string {
	s := strings.TrimSpace(cmd)
	if s == "" {
		return nil
	}
	var out []string
	var cur strings.Builder
	var inSingle, inDouble, escaped bool
	flush := func() {
		if t := strings.TrimSpace(cur.String()); t != "" {
			out = append(out, t)
		}
		cur.Reset()
	}
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if escaped {
			cur.WriteByte(ch)
			escaped = false
			continue
		}
		if ch == '\\' && !inSingle {
			cur.WriteByte(ch)
			escaped = true
			continue
		}
		if ch == '\'' && !inDouble {
			inSingle = !inSingle
			cur.WriteByte(ch)
			continue
		}
		if ch == '"' && !inSingle {
			inDouble = !inDouble
			cur.WriteByte(ch)
			continue
		}
		if !inSingle && !inDouble {
			if ch == ';' || ch == '\n' {
				flush()
				continue
			}
			if ch == '&' && i+1 < len(s) && s[i+1] == '&' {
				flush()
				i++
				continue
			}
		}
		cur.WriteByte(ch)
	}
	flush()
	return out
}

func isReadOnlyGitSubcommand(sub string) bool {
	switch strings.ToLower(strings.TrimSpace(sub)) {
	case "", "status", "diff", "log", "show", "branch", "rev-parse", "ls-files", "describe", "shortlog", "blame", "grep", "tag", "remote", "config", "reflog", "ls-tree":
		return true
	default:
		return false
	}
}

func isExploreToolCategory(cat toolCategory) bool {
	return cat == toolCatRead || cat == toolCatSearch || cat == toolCatList || cat == toolCatGit
}

func fmtTraceDur(d time.Duration, zh bool) string {
	if d < 0 {
		d = 0
	}
	secs := d.Seconds()
	if secs < 10 {
		return fmt.Sprintf("%.1fs", secs)
	}
	if secs < 60 {
		return fmt.Sprintf("%ds", int(math.Round(secs)))
	}
	total := int(math.Round(secs))
	m := total / 60
	rem := total % 60
	if zh {
		return fmt.Sprintf("%d分%02d秒", m, rem)
	}
	return fmt.Sprintf("%dm%02ds", m, rem)
}

func entryDuration(e domain.Entry, now time.Time, running bool) time.Duration {
	if e.StartedAt.IsZero() {
		return 0
	}
	end := e.EndedAt
	if running || end.IsZero() {
		if !running {
			return 0
		}
		end = now
	}
	d := end.Sub(e.StartedAt)
	if d < 0 {
		return 0
	}
	return d
}

// isBenignNonZero implements SPEC §5.4 benign non-zero rules so expected probe /
// empty-search / diff-check exit codes show calm gray text instead of red failure.
func classifyBenignNonZero(cat toolCategory, rawCmd, output string, exitCode *int, zh bool) (bool, string) {
	if exitCode == nil || *exitCode == 0 {
		return false, ""
	}
	lowCmd := strings.ToLower(strings.TrimSpace(rawCmd))
	lowOut := strings.ToLower(output)
	code := *exitCode

	// 1. Explicit `|| true` or `; exit 0`
	if strings.Contains(lowCmd, "|| true") || strings.Contains(lowCmd, "; exit 0") {
		if zh {
			return true, "已忽略"
		}
		return true, "ignored"
	}

	// 2. rg / grep / findstr / Select-String exit 1 without regex/parse error
	if cat == toolCatSearch && code == 1 {
		if !strings.Contains(lowOut, "regex parse error") &&
			!strings.Contains(lowOut, "invalid regex") &&
			!strings.Contains(lowOut, "syntax error") &&
			!strings.Contains(lowOut, "unrecognized option") {
			if zh {
				return true, "无匹配"
			}
			return true, "no matches"
		}
	}

	// 3. git diff --exit-code or --quiet exit 1
	if cat == toolCatGit && code == 1 && (strings.Contains(lowCmd, "--exit-code") || strings.Contains(lowCmd, "--quiet")) {
		if zh {
			return true, "有差异"
		}
		return true, "has diff"
	}

	// 4. Test-Path returning False
	if strings.Contains(lowCmd, "test-path") {
		if strings.TrimSpace(lowOut) == "false" || code == 1 {
			if zh {
				return true, "不存在"
			}
			return true, "not found"
		}
	}

	// 5. Probe commands (where / which / Get-Command / command -v) not found
	seg := firstShellSegment(rawCmd)
	toks := tokenizeShellWords(seg)
	if len(toks) > 0 {
		base := strings.ToLower(path.Base(strings.ReplaceAll(toks[0], `\`, `/`)))
		switch base {
		case "where", "where.exe", "which", "get-command", "gcm":
			if zh {
				return true, "未找到"
			}
			return true, "not found"
		case "command":
			if len(toks) > 1 && toks[1] == "-v" {
				if zh {
					return true, "未找到"
				}
				return true, "not found"
			}
		}
	}

	// 6. Read probe when command explicitly tests existence or silently ignores missing file
	if cat == toolCatRead && (strings.Contains(lowCmd, "-erroraction silentlycontinue") || strings.Contains(lowCmd, "2>/dev/null")) {
		if zh {
			return true, "文件不存在"
		}
		return true, "not found"
	}

	return false, ""
}

// parseTestOutputSummary extracts package pass/fail counts and failed test names
// from Go test / pytest / generic test output (SPEC §5.3, §7.1 #7).
func parseTestOutputSummary(output string) testSummary {
	var ts testSummary
	if strings.TrimSpace(output) == "" {
		return ts
	}
	seenFailed := make(map[string]struct{}, 4)
	passedTests := 0
	for raw := range strings.SplitSeq(output, "\n") {
		line := strings.TrimRight(raw, "\r")
		if strings.HasPrefix(line, "ok") && goTestOkPkgRe.MatchString(line) {
			ts.Pass++
		} else if strings.HasPrefix(line, "FAIL\t") || strings.HasPrefix(line, "FAIL ") {
			ts.Fail++
		} else if strings.HasPrefix(line, "?\t") && strings.Contains(line, "[no test files]") {
			ts.Skip++
		} else if strings.HasPrefix(strings.TrimLeft(line, " \t\f\r"), "---") {
			if goTestPassLineRe.MatchString(line) {
				passedTests++
			} else if m := goTestFailLineRe.FindStringSubmatch(line); len(m) == 2 {
				if _, dup := seenFailed[m[1]]; !dup {
					seenFailed[m[1]] = struct{}{}
					ts.Failed = append(ts.Failed, m[1])
				}
			}
		}
	}
	if ts.Pass == 0 {
		// Single `-run TestXxx` invocation may only emit `--- PASS:`.
		ts.Pass = passedTests
	}
	return ts
}

// extractErrorDetails extracts a clear failure title and up to 3 key error lines
// per tool category (SPEC §5.6-3).
func extractErrorDetails(pt parsedTool, output string, zh bool) (string, []string) {
	lines := nonEmptyTrimmedLines(output)
	var keyLines []string

	switch pt.Category {
	case toolCatTest:
		rawLines := strings.Split(strings.ReplaceAll(output, "\r\n", "\n"), "\n")
		for i, raw := range rawLines {
			line := strings.TrimSpace(raw)
			if goTestFailLineRe.MatchString(line) {
				// Include up to 2 preceding file:line context lines before `--- FAIL:`.
				start := max(0, i-2)
				for j := start; j <= i; j++ {
					l := strings.TrimSpace(rawLines[j])
					if l != "" && !strings.HasPrefix(l, "=== RUN") {
						keyLines = append(keyLines, l)
					}
				}
				if len(keyLines) >= 3 {
					keyLines = keyLines[:3]
					break
				}
			}
		}
		if len(pt.TestInfo.Failed) > 0 {
			name := pt.TestInfo.Failed[0]
			if len(pt.TestInfo.Failed) > 1 {
				if zh {
					return fmt.Sprintf("%s 等 %d 个测试失败", name, len(pt.TestInfo.Failed)), fallbackTailLines(keyLines, lines, 3)
				}
				return fmt.Sprintf("%s (+%d failed)", name, len(pt.TestInfo.Failed)-1), fallbackTailLines(keyLines, lines, 3)
			}
			if zh {
				return name + " 失败", fallbackTailLines(keyLines, lines, 3)
			}
			return name + " failed", fallbackTailLines(keyLines, lines, 3)
		}
		if zh {
			return "测试失败", fallbackTailLines(keyLines, lines, 3)
		}
		return "Tests failed", fallbackTailLines(keyLines, lines, 3)

	case toolCatBuild:
		for _, l := range lines {
			if goFileLocRe.MatchString(l) || strings.Contains(strings.ToLower(l), "error") {
				keyLines = append(keyLines, l)
				if len(keyLines) >= 3 {
					break
				}
			}
		}
		if zh {
			if len(keyLines) > 0 {
				return fmt.Sprintf("编译失败 · %d 处错误", len(keyLines)), keyLines
			}
			return "编译失败", fallbackTailLines(keyLines, lines, 3)
		}
		return "Build failed", fallbackTailLines(keyLines, lines, 3)

	case toolCatScript:
		for i := len(lines) - 1; i >= 0; i-- {
			l := lines[i]
			if strings.HasPrefix(l, "File ") || strings.Contains(l, "Error:") || strings.Contains(l, "Exception:") {
				keyLines = append([]string{l}, keyLines...)
				if len(keyLines) >= 3 {
					break
				}
			}
		}
		if zh {
			return "脚本出错", fallbackTailLines(keyLines, lines, 3)
		}
		return "Script failed", fallbackTailLines(keyLines, lines, 3)
	}

	title := "命令失败"
	if !zh {
		title = "Command failed"
	}
	switch pt.Category {
	case toolCatRead:
		if zh {
			title = "找不到文件"
		} else {
			title = "File not found"
		}
	case toolCatSearch:
		if zh {
			title = "搜索表达式有误"
		} else {
			title = "Invalid search pattern"
		}
	case toolCatList:
		if zh {
			title = "没有权限"
		} else {
			title = "Access denied"
		}
	case toolCatGit:
		if zh {
			title = "git 命令失败"
		} else {
			title = "git command failed"
		}
	case toolCatEdit:
		if zh {
			title = "补丁没有应用"
		} else {
			title = "Patch failed"
		}
	case toolCatMCP:
		if zh {
			title = "MCP 调用失败"
		} else {
			title = "MCP call failed"
		}
	case toolCatWeb:
		if zh {
			title = "抓取失败"
		} else {
			title = "Fetch failed"
		}
	case toolCatImage:
		if zh {
			title = "图片打不开"
		} else {
			title = "Cannot open image"
		}
	case toolCatSubagent:
		if zh {
			title = "子智能体没有完成"
		} else {
			title = "Subagent failed"
		}
	}
	return title, fallbackTailLines(keyLines, lines, 3)
}

func nonEmptyTrimmedLines(s string) []string {
	var out []string
	for _, raw := range strings.Split(strings.ReplaceAll(s, "\r\n", "\n"), "\n") {
		if t := strings.TrimSpace(raw); t != "" {
			out = append(out, t)
		}
	}
	return out
}

func fallbackTailLines(primary, all []string, maxN int) []string {
	if len(primary) > 0 {
		if len(primary) > maxN {
			return primary[:maxN]
		}
		return primary
	}
	if len(all) <= maxN {
		return all
	}
	return all[len(all)-maxN:]
}

func redactSensitiveText(s string) string {
	return sensitiveRedactRe.ReplaceAllStringFunc(s, func(match string) string {
		if strings.Contains(match, "@") {
			parts := strings.SplitN(match, "@", 2)
			if len(parts[0]) > 2 {
				return parts[0][:2] + "***@" + parts[1]
			}
			return "***@" + parts[1]
		}
		if len(match) > 8 {
			return match[:4] + "••••" + match[len(match)-4:]
		}
		return "••••"
	})
}

func extractScriptTouchedFiles(cmd string) []fileEditStat {
	matches := scriptFileRefRe.FindAllStringSubmatch(cmd, -1)
	if len(matches) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(matches))
	var out []fileEditStat
	for _, m := range matches {
		fp := strings.TrimSpace(m[1])
		if fp == "" {
			continue
		}
		key := normalizeEditFileKey(fp)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, fileEditStat{Path: fp})
		if len(out) >= 12 {
			break
		}
	}
	return out
}

func liveSliceLines(e domain.Entry) []string {
	src := e.OutputTail
	if strings.TrimSpace(src) == "" {
		src = e.Text
	}
	lines := nonEmptyTrimmedLines(platform.RepairMojibake(src))
	if len(lines) > 3 {
		lines = lines[len(lines)-3:]
	}
	return lines
}
