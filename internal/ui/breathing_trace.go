package ui

import (
	"encoding/json"
	"fmt"
	"math"
	"path"
	"regexp"
	"sort"
	"strings"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/code"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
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
	for _, raw := range strings.Split(output, "\n") {
		line := strings.TrimRight(raw, "\r")
		if goTestOkPkgRe.MatchString(line) {
			ts.Pass++
		} else if strings.HasPrefix(line, "FAIL\t") || strings.HasPrefix(line, "FAIL ") {
			ts.Fail++
		} else if strings.HasPrefix(line, "?\t") && strings.Contains(line, "[no test files]") {
			ts.Skip++
		} else if m := goTestFailLineRe.FindStringSubmatch(line); len(m) == 2 {
			name := m[1]
			if _, dup := seenFailed[name]; !dup {
				seenFailed[name] = struct{}{}
				ts.Failed = append(ts.Failed, name)
			}
		}
	}
	if ts.Pass == 0 {
		// Single `-run TestXxx` invocation may only emit `--- PASS:`.
		for _, raw := range strings.Split(output, "\n") {
			if goTestPassLineRe.MatchString(strings.TrimRight(raw, "\r")) {
				ts.Pass++
			}
		}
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

// ============================================================================
// V1 Breathing Trace Motion & Visual Primitives (SPEC §5.1–§5.13)
// ============================================================================

func traceRowEnterTransition(p palette, reduceMotion, liveRun bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion || !liveRun {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration: 180 * time.Millisecond,
		Ease:     motion.SoftEase,
		Colors:   true,
		Enter:    &ui.Motion{Opacity: 0},
	}
}

func traceIconCrossfadeTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 {
		return p.Transition
	}
	if reduceMotion {
		return ui.ElementTransition{
			Duration:     120 * time.Millisecond,
			ExitDuration: 100 * time.Millisecond,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     190 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 140 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Enter:        &ui.Motion{Opacity: 0, Scale: 0.72},
		Exit:         &ui.Motion{Opacity: 0, Scale: 0.72},
	}
}

func traceCollapseTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration:     210 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 160 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Colors:       true,
		Enter:        &ui.Motion{Opacity: 0, Collapse: true},
		Exit:         &ui.Motion{Opacity: 0, Collapse: true},
	}
}

func traceStopBtnTransition(p palette, reduceMotion bool) ui.ElementTransition {
	if p.Transition.Duration < 0 || reduceMotion {
		return ui.ElementTransition{Duration: -1}
	}
	return ui.ElementTransition{
		Duration:     180 * time.Millisecond,
		Ease:         motion.SoftEase,
		ExitDuration: 140 * time.Millisecond,
		ExitEase:     motion.SoftEase,
		Enter:        &ui.Motion{Opacity: 0, Scale: 0.94},
		Exit:         &ui.Motion{Opacity: 0, Scale: 0.94},
	}
}

func traceTextMorph(reduceMotion bool, _ bool) ui.ContentTransition {
	if reduceMotion {
		return ui.ContentTransition{Animation: &ui.Animation{Duration: -1}}
	}
	// Pure in-place cross-fade (never unclipped vertical Numeric roll that bleeds stray digits).
	return ui.ContentTransition{
		Animation: &ui.Animation{Duration: 160 * time.Millisecond, Ease: ui.EaseOut},
	}
}

// v1LiveStepIcon renders a crisp monochrome/accent Lucide vector icon inside a 20×20
// trace slot with a gentle breathing pulse while active (0 FPS under ReduceMotion).
func v1LiveStepIcon(c *ui.Context, key string, icon *ui.SVG, size float32, color ui.Color, reduceMotion bool) {
	if icon == nil {
		icon = lucide.Terminal()
	}
	box := ui.Box(c.Key(key)).Size(20, 20).Center().Shrink(0)
	op := float32(1.0)
	if !reduceMotion {
		// Shared clock (live_shimmer.go): every live glyph breathes in phase with the
		// shimmering verbs instead of on its own mount-relative loop.
		op = liveBreath(c)
	}
	box.Opacity(op).Children(func() {
		ui.Icon(c, icon).Size(size, size).FontSize(size).TextColor(color).Shrink(0)
	})
}

// v1SpinningLoaderIcon renders a crisp 14px smoothly rotating vector loader inside a
// 20×20 slot for the bottom live status line (0 FPS under ReduceMotion).
func v1SpinningLoaderIcon(c *ui.Context, key string, size float32, color ui.Color, reduceMotion bool) {
	box := ui.Box(c.Key(key)).Size(20, 20).Center().Shrink(0)
	var deg float32
	if !reduceMotion {
		deg = box.Loop("v1-spin", 1100*time.Millisecond, ui.Linear) * 360
	}
	box.Children(func() {
		ui.Icon(c, lucide.Loader()).Size(size, size).FontSize(size).TextColor(color).Shrink(0).Rotate(deg)
	})
}

// v1StepGlyph renders the 20×20 icon slot for any V1 StepLine state (SPEC §5.2, §5.10).
// Both active and settled steps share a persistent 20×20 slot with smooth in-place crossfade.
func v1StepGlyph(c *ui.Context, p palette, key string, pt parsedTool, reduceMotion bool) {
	icTr := traceIconCrossfadeTransition(p, reduceMotion)
	ui.Box(c.Key(key+"/slot")).Size(20, 20).Center().Shrink(0).Children(func() {
		switch {
		case pt.IsRunning:
			ui.Box(c.Key(key+"/live-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
				v1LiveStepIcon(c, key+"/live-ic", pt.Icon, 13.5, p.RunAccent, reduceMotion)
			})
		case pt.IsRealError:
			ui.Box(c.Key(key+"/fail-ic")).Size(20, 20).Center().Transition(icTr).Children(func() {
				ui.Icon(c, lucide.X()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.FailAccent).Shrink(0)
			})
		case pt.IsInterrupted:
			ui.Box(c.Key(key+"/cancel-ic")).Size(20, 20).Center().Transition(icTr).Children(func() {
				ui.Icon(c, lucide.Ban()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.TextSubtle).Shrink(0)
			})
		default:
			col := p.IconMuted
			if pt.IsBenign {
				col = p.TextSubtle.Alpha(0.75)
			}
			ic := pt.Icon
			if ic == nil {
				ic = lucide.Terminal()
			}
			ui.Box(c.Key(key+"/ok-ic")).Size(20, 20).Center().Transition(icTr).Children(func() {
				ui.Icon(c, ic).Size(13.5, 13.5).FontSize(13.5).TextColor(col).Shrink(0)
			})
		}
	})
}

// v1VerbText renders the V1 step verb (13px weight 600; Shiny while running; smooth morph on settle).
func v1VerbText(c *ui.Context, p palette, key string, pt parsedTool, reduceMotion bool) {
	verb := pt.VerbDone
	if pt.IsRunning {
		verb = pt.VerbRunning
	}
	if verb == "" {
		verb = pt.Label
	}
	fg := p.Text
	if !pt.IsRunning && (pt.IsInterrupted || pt.IsBenign) {
		fg = p.TextMuted
	}
	// One element for running and settled: the shimmer fades out in place and the verb
	// morphs ("正在测试" → "运行测试") instead of a shiny label being swapped for a plain one.
	el := liveText(c, key+"/verb", verb, pt.IsRunning, reduceMotion).
		FontSize(13).FontWeight(600).TextColor(fg).SingleLine().Shrink(0)
	if !reduceMotion {
		el.ContentTransition(traceTextMorph(false, false))
	}
}

// v1ObjectSpan renders the V1 step object (mono 12px --muted; highlight pill for search/web;
// python script chip; repeat ×n badge).
func v1ObjectSpan(c *ui.Context, p palette, key string, pt parsedTool, repeatCount int, reduceMotion bool) {
	obj := strings.TrimSpace(pt.Object)
	if obj != "" {
		if pt.Category == toolCatSearch || pt.Category == toolCatWeb {
			ui.Box(c).Padding(0.5, 5).Radius(4).Background(p.HighlightBg).Shrink(1).MinWidth(0).Children(func() {
				ui.Text(c, obj).Font(defaultAppFont).FontSize(12).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
			})
		} else {
			fg := p.TextMuted
			if pt.Category == toolCatScript || pt.Category == toolCatSubagent {
				fg = p.Text
			}
			if pt.IsInterrupted {
				fg = p.TextSubtle
			}
			txt := ui.Text(c, obj).FontSize(12).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
			if pt.Category != toolCatScript && pt.Category != toolCatSubagent {
				txt.Font(defaultAppFont)
			}
		}
	}
	if sub := strings.TrimSpace(pt.ObjectSub); sub != "" {
		ui.Text(c, sub).Font(defaultAppFont).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
	}
	if pt.Chip != "" {
		ui.Text(c, pt.Chip).Font(defaultAppFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}
	if repeatCount > 1 {
		rep := ui.Text(c.Key(key+"/rep"), fmt.Sprintf("×%d", repeatCount)).Font(defaultAppFont).FontFeatures("tnum").
			FontSize(11).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		if !reduceMotion {
			rep.ContentTransition(traceTextMorph(false, true)).Transition(traceStopBtnTransition(p, false))
		}
	}
}

// v1StepRightMeta renders right-aligned result summary, diff stats, verify check,
// failure badge, and duration (shown ONLY when ≥1s per SPEC §5.2).
func (s *desktop) v1StepRightMeta(c *ui.Context, p palette, key string, pt parsedTool, dur time.Duration, narrow bool) {
	zh := s.isZH()
	switch {
	case pt.IsRunning:
		if (pt.Category == toolCatEdit || pt.Category == toolCatScript) && (pt.Added > 0 || pt.Removed > 0) {
			animatedDiffStats(c, p, key+"/diff", pt.Added, pt.Removed, true)
		} else if pt.Category == toolCatTest && pt.TestInfo.Pass > 0 {
			lbl := fmt.Sprintf("%d 通过", pt.TestInfo.Pass)
			if !zh {
				lbl = fmt.Sprintf("%d passed", pt.TestInfo.Pass)
			}
			ui.Text(c, lbl).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
		}
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(defaultAppFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.RunAccent).SingleLine().Shrink(0)
		}
		return

	case pt.IsInterrupted:
		ui.Text(c, s.tr("Interrupted")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(defaultAppFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		return

	case pt.IsRealError:
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(defaultAppFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		return

	case pt.IsBenign:
		if pt.ResultText != "" {
			ui.Text(c, pt.ResultText).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		if dur >= time.Second && !narrow {
			ui.Text(c, fmtTraceDur(dur, zh)).Font(defaultAppFont).FontFeatures("tnum").
				FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		return
	}

	if (pt.Category == toolCatEdit || pt.Category == toolCatScript) && (pt.Added > 0 || pt.Removed > 0) {
		animatedDiffStats(c, p, key+"/diff", pt.Added, pt.Removed, pt.IsRunning)
	} else if pt.IsVerify && pt.ResultText != "" {
		ui.Row(c).AlignItems(ui.Center).Gap(3).Shrink(0).Children(func() {
			ui.Icon(c, lucide.Check()).Size(12, 12).FontSize(12).TextColor(p.OkText).Shrink(0)
			ui.Text(c, pt.ResultText).FontSize(11.5).FontWeight(560).FontFeatures("tnum").TextColor(p.OkText).SingleLine()
		})
	} else if pt.ResultText != "" {
		ui.Text(c, pt.ResultText).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}
	if dur >= time.Second && !narrow {
		ui.Text(c, fmtTraceDur(dur, zh)).Font(defaultAppFont).FontFeatures("tnum").
			FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}
}

// v1LiveSlice renders a borderless 3-line real-time output stream along the left
// trace rail for commands running ≥3s (no card box; smooth unfold/fold).
func v1LiveSlice(c *ui.Context, p palette, key string, lines []string, reduceMotion bool) {
	if len(lines) == 0 {
		return
	}
	if len(lines) > 3 {
		lines = lines[len(lines)-3:]
	}
	rail := ui.Column(c.Key(key)).FillWidth().Margin(1, 0, 4, 13.5).Padding(2, 0, 2, 17).Gap(1).
		BorderWidth(0, 0, 0, 1.5).BorderColor(p.RunAccent.Alpha(0.45)).Clip().
		Transition(traceCollapseTransition(p, reduceMotion))
	rail.Children(func() {
		for i, line := range lines {
			fg := p.TextMuted
			if i == len(lines)-1 {
				fg = p.Text
			}
			el := ui.Text(c.Key(fmt.Sprintf("%s/l%d", key, i)), line).Font(defaultAppFont).FontSize(11.5).LineHeight(1.42).
				TextColor(fg).SingleLine().Ellipsis("…").FillWidth()
			if !reduceMotion {
				el.ContentTransition(traceTextMorph(false, false))
			}
		}
	})
}

// v1ErrorCard renders a flat borderless red left-rail diagnostic block directly beneath
// a failed step with extracted key lines and ghost action links (no card box, no redundant error banner).
func (s *desktop) v1ErrorCard(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool, totalLines int) {
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	rawOut := strings.Trim(platform.RepairMojibake(e.Text), "\r\n")
	keyLines := pt.ErrorKeyLines
	if len(keyLines) == 0 && rawOut != "" {
		keyLines = fallbackTailLines(nil, nonEmptyTrimmedLines(rawOut), 3)
	}
	if len(keyLines) == 0 && totalLines == 0 {
		return
	}

	ui.Column(c.Key("v1-err-"+e.ID)).FillWidth().Margin(2, 0, 6, 13.5).Padding(2, 0, 3, 16.5).Gap(4).
		BorderWidth(0, 0, 0, 2).BorderColor(p.FailAccent.Alpha(0.75)).
		Transition(traceCollapseTransition(p, reduceMotion)).Children(func() {
		// Up to 3 extracted key error lines directly on the canvas
		if len(keyLines) > 0 {
			ui.Column(c).FillWidth().Gap(1).Padding(1, 0, 2, 0).Children(func() {
				for i, line := range keyLines {
					fg := p.TextMuted
					low := strings.ToLower(line)
					if strings.Contains(low, "fail") || strings.Contains(low, "error") || strings.Contains(low, "fatal") || strings.Contains(low, "denied") {
						fg = p.FailAccent
					} else if goFileLocRe.MatchString(line) {
						fg = p.Text
					}
					ui.Text(c.Key(fmt.Sprintf("v1-err-l-%s-%d", e.ID, i)), line).
						Font(defaultAppFont).FontSize(11.5).LineHeight(1.48).TextColor(fg).
						SingleLine().Ellipsis("…").FillWidth().Selectable()
				}
			})
		}

		// Borderless ghost action links
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			outLbl := s.tr("Full output")
			if totalLines > 3 {
				if zh {
					outLbl = fmt.Sprintf("完整输出 · %d 行", totalLines)
				} else {
					outLbl = fmt.Sprintf("Full output · %d lines", totalLines)
				}
			}
			open := v.expanded[e.ID]
			outBtn := ui.ButtonBase(c.Key("v1-err-out-"+e.ID)).Label(outLbl).
				Height(22).Padding(0, 6).Gap(5).Radius(5).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if outBtn.Hovered() || open {
				outBtn.Background(p.SurfaceHover.Alpha(0.72))
			}
			outBtn.Children(func() {
				ui.Icon(c, lucide.ScrollText()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
				ui.Text(c, outLbl).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine()
			}).OnClick(func() {
				v.toggleTimelineDetails(e.ID)
			})

			copyPayload := strings.Join(keyLines, "\n")
			if copyPayload == "" {
				copyPayload = rawOut
			}
			if copyPayload != "" {
				action.CopyButton(c.Key("v1-err-copy-"+e.ID), copyPayload, action.CopyButtonProps{Size: ltheme.Small})
			}
		})
	})
}

// v1FileChips renders flat borderless inline file links with +added/-removed counts along
// the left trace rail under multi-file edit or python script steps.
func (s *desktop) v1FileChips(c *ui.Context, p palette, v *sessionView, e domain.Entry, files []fileEditStat, running bool) {
	if len(files) == 0 {
		return
	}
	const maxChips = 6
	visible := files
	extra := 0
	if len(files) > maxChips {
		visible = files[:5]
		extra = len(files) - 5
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	ui.Row(c.Key("v1-fchips-"+e.ID)).FillWidth().Wrap().Margin(1, 0, 4, 13.5).Padding(1, 0, 1, 17).Gap(10).
		AlignItems(ui.Center).BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).
		Transition(traceCollapseTransition(p, reduceMotion)).Children(func() {
		for i, f := range visible {
			item := f
			chip := ui.ButtonBase(c.Key(fmt.Sprintf("v1-fc-%s-%d", e.ID, i))).Label(shortBasePath(item.Path)).
				Height(20).Padding(0, 4).Gap(5).Radius(4).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if chip.Hovered() {
				chip.Background(p.SurfaceHover.Alpha(0.70))
			}
			chip.Children(func() {
				fileIconView(c, item.Path, 12)
				ui.Text(c, shortBasePath(item.Path)).Font(defaultAppFont).FontSize(11.5).FontWeight(500).
					TextColor(p.TextMuted).SingleLine()
				if item.Added > 0 || item.Removed > 0 {
					animatedDiffStats(c, p, fmt.Sprintf("v1-fcd-%s-%d", e.ID, i), item.Added, item.Removed, running)
				}
			}).OnClick(func() {
				v.toggleTimelineDetails(e.ID)
			})
		}
		if extra > 0 {
			moreLbl := fmt.Sprintf("+%d", extra)
			if s.isZH() {
				moreLbl = fmt.Sprintf("还有 %d 个", extra)
			}
			ui.Text(c, moreLbl).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
	})
}

// ============================================================================
// FlipSlot (SPEC §5.12): In-place 24px odometer flip with dwell & burst folding
// ============================================================================

const (
	flipSlotDur   = 220 * time.Millisecond
	flipSlotDwell = 400 * time.Millisecond
	flipSlotBurst = 300 * time.Millisecond
)

type flipSlotState struct {
	initialized bool
	curKey      string
	prevKey     string
	curLabel    string
	prevLabel   string
	curIdx      int
	prevIdx     int
	shownAt     time.Time
	flipStart   time.Time
	skipped     int
	pendingIdx  int
	pendingKey  string
	pendingAt   time.Time
	hasPending  bool
}

// v1FlipSlot renders a fixed-height (24px) slot that flips smoothly in place
// whenever the active step changes, enforcing a 400ms minimum dwell and folding
// <300ms rapid bursts into a `+n` accent badge (SPEC §5.12).
func v1FlipSlot(c *ui.Context, p palette, key string, h float32, latestIdx int, latestKey string, reduceMotion bool, render func(idx int, burstCap int)) {
	slot := ui.Box(c.Key(key)).FillWidth().Height(h).Clip()
	st := ui.Local(slot, "flip-st", func() flipSlotState { return flipSlotState{} })
	now := c.Now()

	if !st.initialized {
		st.initialized = true
		st.curIdx = latestIdx
		st.curKey = latestKey
		st.shownAt = now
	} else if latestKey != st.curKey {
		elapsedDwell := now.Sub(st.shownAt)
		if elapsedDwell < flipSlotDwell {
			// Still within minimum dwell window: queue latest and fold <300ms bursts into +n.
			if st.hasPending && st.pendingKey != latestKey && now.Sub(st.pendingAt) < flipSlotBurst {
				st.skipped++
			}
			st.pendingIdx = latestIdx
			st.pendingKey = latestKey
			st.pendingAt = now
			st.hasPending = true
			c.After(flipSlotDwell - elapsedDwell)
		} else {
			st.prevIdx = st.curIdx
			st.prevKey = st.curKey
			st.curIdx = latestIdx
			st.curKey = latestKey
			st.shownAt = now
			st.flipStart = now
			st.hasPending = false
		}
	} else if st.hasPending && now.Sub(st.shownAt) >= flipSlotDwell {
		st.prevIdx = st.curIdx
		st.prevKey = st.curKey
		st.curIdx = st.pendingIdx
		st.curKey = st.pendingKey
		st.shownAt = now
		st.flipStart = now
		st.hasPending = false
	}

	dur := flipSlotDur
	if reduceMotion {
		dur = 150 * time.Millisecond
	}
	flipping := !st.flipStart.IsZero() && st.prevKey != "" && now.Sub(st.flipStart) < dur
	var progress float32 = 1
	if flipping {
		raw := clamp01(float32(now.Sub(st.flipStart)) / float32(dur))
		if reduceMotion {
			progress = raw
		} else {
			progress = v1EaseOutStrong(raw)
		}
		c.AnimationFrame()
	}

	curIdx := st.curIdx
	prevIdx := st.prevIdx
	burstCap := st.skipped

	slot.Children(func() {
		if !flipping {
			render(curIdx, burstCap)
			return
		}
		// Outgoing line slides up and foreshortens (rotateX 0 -> 72deg) while fading out.
		outWrap := ui.Box(c.Key(key + "/out")).Absolute().Top(0).Left(0).Right(0).Height(h).Opacity(1 - progress)
		if !reduceMotion {
			outWrap.Translate(0, -progress*h).Scale(1, max(0.35, 1-progress*0.65))
		}
		outWrap.Children(func() {
			render(prevIdx, 0)
		})

		// Incoming line rises from below and unfolds into place.
		inWrap := ui.Box(c.Key(key + "/in")).Absolute().Top(0).Left(0).Right(0).Height(h).Opacity(progress)
		if !reduceMotion {
			inWrap.Translate(0, (1-progress)*h).Scale(1, max(0.35, 0.35+progress*0.65))
		}
		inWrap.Children(func() {
			render(curIdx, burstCap)
		})
	})
}

// ============================================================================
// V1 ExploreGroup (SPEC §5.1, §5.4, §5.12)
// ============================================================================

type exploreGroupStats struct {
	Files    int
	Searches int
	Lists    int
	Gits     int
	Benign   int
	Fails    int
	RunningN int
	Duration time.Duration
}

func computeExploreGroupStats(entries []domain.Entry, parsed []parsedTool, now time.Time) exploreGroupStats {
	var st exploreGroupStats
	fileSet := make(map[string]struct{}, len(parsed))
	var minStart, maxEnd time.Time
	for i, pt := range parsed {
		if pt.IsRunning {
			st.RunningN++
		}
		if pt.IsBenign {
			st.Benign++
		}
		if pt.IsRealError {
			st.Fails++
		}
		switch pt.Category {
		case toolCatRead:
			if pt.FileKey != "" {
				fileSet[normalizeEditFileKey(pt.FileKey)] = struct{}{}
			} else {
				st.Files++
			}
		case toolCatSearch:
			st.Searches++
		case toolCatList:
			st.Lists++
		case toolCatGit:
			st.Gits++
		}
		if i < len(entries) && !entries[i].StartedAt.IsZero() {
			sAt := entries[i].StartedAt
			if minStart.IsZero() || sAt.Before(minStart) {
				minStart = sAt
			}
			eAt := entries[i].EndedAt
			if pt.IsRunning || eAt.IsZero() {
				eAt = now
			}
			if eAt.After(maxEnd) {
				maxEnd = eAt
			}
		}
	}
	st.Files += len(fileSet)
	if !minStart.IsZero() && maxEnd.After(minStart) {
		st.Duration = maxEnd.Sub(minStart)
	}
	return st
}

func formatExploreCounts(st exploreGroupStats, zh bool) string {
	var parts []string
	if zh {
		if st.Files > 0 {
			parts = append(parts, fmt.Sprintf("%d 个文件", st.Files))
		}
		if st.Searches > 0 {
			parts = append(parts, fmt.Sprintf("%d 次搜索", st.Searches))
		}
		if st.Lists > 0 {
			parts = append(parts, fmt.Sprintf("列目录 %d", st.Lists))
		}
		if st.Gits > 0 {
			parts = append(parts, fmt.Sprintf("git %d", st.Gits))
		}
		if len(parts) == 0 {
			return "工作区"
		}
		return strings.Join(parts, " · ")
	}
	if st.Files > 0 {
		parts = append(parts, fmt.Sprintf("%d files", st.Files))
	}
	if st.Searches > 0 {
		parts = append(parts, fmt.Sprintf("%d searches", st.Searches))
	}
	if st.Lists > 0 {
		parts = append(parts, fmt.Sprintf("%d lists", st.Lists))
	}
	if st.Gits > 0 {
		parts = append(parts, fmt.Sprintf("%d git", st.Gits))
	}
	if len(parts) == 0 {
		return "workspace"
	}
	return strings.Join(parts, " · ")
}

func (s *desktop) v1ExploreGroup(c *ui.Context, p palette, v *sessionView, row *timelineRow) {
	summary := s.toolSummary(row)
	key := row.key + "/group"
	open := v.expanded[key]
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	now := c.Now()
	width, _ := c.Size()
	narrow := width < 520

	stats := computeExploreGroupStats(row.tools, summary.tools, now)
	live := stats.RunningN > 0
	if live {
		c.After(250 * time.Millisecond)
	}
	countDesc := formatExploreCounts(stats, zh)

	isRunActive := false
	if run, ok := s.run(row.runID); ok && (run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling) {
		isRunActive = true
	}

	wrap := ui.Column(c.Key(key + "/wrap")).FillWidth().Gap(0).
		Transition(traceRowEnterTransition(p, reduceMotion, isRunActive))

	icTr := traceIconCrossfadeTransition(p, reduceMotion)
	wrap.Children(func() {
		tr := ui.ButtonBase(c.Key(key+"/toggle")).Expanded(open).
			FillWidth().Height(26).Padding(0, 6, 0, 4).Gap(8).Radius(7).
			AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition).
			OnClick(func() { v.toggleTimelineDetails(key) })
		if tr.Hovered() {
			tr.Background(p.SurfaceHover.Alpha(0.70))
		}
		prog := tr.Animate("fold", boolToF32(open), 220*time.Millisecond)

		tr.Children(func() {
			ui.Box(c.Key(key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
				if live {
					ui.Box(c.Key(key+"/live-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
						v1LiveStepIcon(c, key+"/live-ic", lucide.Layers(), 13.5, p.RunAccent, reduceMotion)
					})
				} else {
					ui.Box(c.Key(key+"/ok-wrap")).Size(20, 20).Center().Transition(icTr).Children(func() {
						ui.Icon(c, lucide.Layers()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
					})
				}
			})

			ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
				verb := s.tr("Explored")
				if zh {
					verb = "探索"
				}
				if live {
					verb = s.tr("Exploring")
					if zh {
						verb = "正在探索"
					}
				}
				vEl := liveText(c, key+"/verb", verb, live, reduceMotion).
					FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine().Shrink(0)
				if !reduceMotion {
					vEl.ContentTransition(traceTextMorph(false, false))
				}
				cntEl := ui.Text(c.Key(key+"/cnt"), countDesc).FontSize(12.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
				if !reduceMotion {
					cntEl.ContentTransition(traceTextMorph(false, false))
				}
				if stats.RunningN > 1 {
					parLbl := fmt.Sprintf("并行 %d", stats.RunningN)
					if !zh {
						parLbl = fmt.Sprintf("parallel %d", stats.RunningN)
					}
					ui.Box(c.Key(key+"/par")).Height(18).Padding(0, 5).Radius(4).Center().Shrink(0).
						Background(p.RunAccent.Alpha(0.14)).Transition(traceStopBtnTransition(p, reduceMotion)).Children(func() {
						ui.Text(c, parLbl).FontSize(10.5).FontWeight(600).TextColor(p.RunAccent).SingleLine()
					})
				}
			})

			// Right meta: benign note + duration + chevron
			ui.Row(c).AlignItems(ui.Center).Gap(7).Shrink(0).Children(func() {
				if stats.Benign > 0 && !narrow {
					bLbl := fmt.Sprintf("%d 次无匹配", stats.Benign)
					if !zh {
						bLbl = fmt.Sprintf("%d empty", stats.Benign)
					}
					ui.Text(c, bLbl).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
				}
				if stats.Duration >= time.Second && !narrow {
					dCol := p.TextSubtle
					if live {
						dCol = p.RunAccent
					}
					ui.Text(c, fmtTraceDur(stats.Duration, zh)).Font(defaultAppFont).FontFeatures("tnum").
						FontSize(11).TextColor(dCol).SingleLine()
				}
				ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
			})
		})
	})
}

// ============================================================================
// V1 StepLine + LiveSlice + ErrorCard + FileChips + Expanded Inspector
// ============================================================================

func (s *desktop) v1StepRow(c *ui.Context, p palette, v *sessionView, row *timelineRow) {
	if len(row.tools) == 0 {
		return
	}
	// Latest entry holds the final state & output; repeatCount > 1 merges identical consecutive steps.
	e := row.tools[len(row.tools)-1]
	pt := s.classifyToolEntry(e)
	repeatCount := len(row.tools)

	// Sum durations across merged consecutive runs if StartedAt/EndedAt exist,
	// and aggregate +added/-removed line counts across merged consecutive edits (e.g. `编辑 foo.go ×2`).
	now := c.Now()
	totalDur := time.Duration(0)
	if repeatCount > 1 && pt.Category == toolCatEdit {
		totalAdded, totalRemoved := 0, 0
		var mergedFiles []fileEditStat
		fileIdx := make(map[string]int, 2)
		for _, item := range row.tools {
			itemPT := s.classifyToolEntry(item)
			totalDur += entryDuration(item, now, item.ID == e.ID && pt.IsRunning)
			totalAdded += itemPT.Added
			totalRemoved += itemPT.Removed
			if itemPT.IsDiff {
				pt.IsDiff = true
			}
			for _, f := range itemPT.EditFiles {
				key := strings.ToLower(strings.TrimSpace(f.Path))
				if idx, ok := fileIdx[key]; ok {
					mergedFiles[idx].Added += f.Added
					mergedFiles[idx].Removed += f.Removed
				} else {
					fileIdx[key] = len(mergedFiles)
					mergedFiles = append(mergedFiles, f)
				}
			}
		}
		pt.Added = totalAdded
		pt.Removed = totalRemoved
		if len(mergedFiles) > 0 {
			pt.EditFiles = mergedFiles
		}
	} else {
		for _, item := range row.tools {
			d := entryDuration(item, now, item.ID == e.ID && pt.IsRunning)
			totalDur += d
		}
	}
	if pt.IsRunning {
		c.After(250 * time.Millisecond)
	}

	s.v1RenderStepTools(c, p, v, row.tools, e, pt, repeatCount, totalDur, row.parallelTotal, row.parallelIndex, false)
}

func (s *desktop) v1RenderStep(c *ui.Context, p palette, v *sessionView, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup bool) {
	s.v1RenderStepTools(c, p, v, []domain.Entry{e}, e, pt, repeatCount, dur, parallelTotal, parallelIndex, inGroup)
}

func (s *desktop) v1RenderStepTools(c *ui.Context, p palette, v *sessionView, tools []domain.Entry, e domain.Entry, pt parsedTool, repeatCount int, dur time.Duration, parallelTotal, parallelIndex int, inGroup bool) {
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	width, _ := c.Size()
	narrow := width < 480

	hasDetails := strings.TrimSpace(e.Text) != "" || pt.RawCommand != "" || e.OutputLines > 0
	if !hasDetails {
		for _, item := range tools {
			if strings.TrimSpace(item.Text) != "" || item.OutputLines > 0 {
				hasDetails = true
				break
			}
		}
	}
	var imagePath string
	var imageSrc ui.ImageSource
	if pt.Category == toolCatRead || pt.Category == toolCatImage {
		filePath := pt.FileKey
		if strings.Contains(filePath, "://") {
			parsed, _ := parseFileLinkDest(filePath)
			filePath = parsed.Path
		}
		if isPreviewableImagePath(filePath) {
			t, _ := s.current()
			imagePath, _, _ = resolveFilePathForThread(filePath, t.Worktree)
			imageSrc, _, _ = loadPreviewImageSource(imagePath)
		}
	}

	totalLines := e.OutputLines
	if totalLines == 0 && strings.TrimSpace(e.Text) != "" {
		totalLines = countTextLines(e.Text)
	}

	rowH := float32(26)
	if inGroup {
		rowH = 24
	}

	acc := ui.AccordionBase(c.Key("v1-step-" + e.ID))
	openPtr := syncDisclosureState(acc.Root, v.expanded, e.ID)
	expanded := *openPtr

	isRunActive := false
	if !inGroup {
		if run, ok := s.run(e.RunID); ok && (run.State == domain.Running || run.State == domain.Dispatching || run.State == domain.Cancelling) {
			isRunActive = true
		}
	}

	outer := acc.Root.FillWidth().Transition(traceRowEnterTransition(p, reduceMotion, isRunActive))

	outer.Children(func() {
		sec := acc.Item(openPtr)
		prog := sec.Progress()

		tr := sec.Trigger.FillWidth().MinHeight(rowH).Padding(0, 6, 0, 4).Radius(7).
			Gap(8).AlignItems(ui.Center).Justify(ui.Start).Transition(p.Transition)
		if hasDetails {
			tr.Cursor(ui.CursorPointer)
			if tr.Hovered() || expanded {
				tr.Background(p.SurfaceHover.Alpha(0.72))
			}
		} else {
			tr.Disabled(true)
		}
		if pt.IsRunning && !tr.Hovered() && p.Nebula {
			tr.Background(p.RunAccent.Alpha(0.055))
		}

		tr.Children(func() {
			v1StepGlyph(c, p, "g-"+e.ID, pt, reduceMotion)

			ui.Row(c).Grow(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
				v1VerbText(c, p, "vb-"+e.ID, pt, reduceMotion)
				v1ObjectSpan(c, p, "ob-"+e.ID, pt, repeatCount, reduceMotion)
				if parallelTotal > 1 && parallelIndex == 0 && pt.IsRunning {
					parLbl := fmt.Sprintf("并行 %d", parallelTotal)
					if !zh {
						parLbl = fmt.Sprintf("parallel %d", parallelTotal)
					}
					ui.Text(c, "· "+parLbl).FontSize(11).FontWeight(560).TextColor(p.RunAccent).SingleLine().Shrink(0)
				}
			})

			ui.Row(c).AlignItems(ui.Center).Gap(7).Shrink(0).Children(func() {
				if imagePath != "" && imageSrc == nil {
					prevChip := ui.ButtonBase(c.Key("tool-img-preview-"+e.ID)).Label(s.tr("Preview image")).
						Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorZoomIn).Transition(p.Transition)
					if prevChip.Hovered() {
						prevChip.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					prevChip.Children(func() {
						ui.Icon(c, lucide.Eye()).Size(10.5, 10.5).FontSize(10.5).TextColor(p.IconMuted).Shrink(0)
						ui.Text(c, s.tr("Preview image")).FontSize(10.5).FontWeight(520).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() { s.openImageFile(imagePath, "") })
				}
				s.v1StepRightMeta(c, p, "rm-"+e.ID, pt, dur, narrow)
				if hasDetails && (tr.Hovered() || expanded) {
					ui.Icon(c, lucide.ChevronRight()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			})
		})

		if pt.RawCommand != "" && !expanded {
			tr.Tooltip(truncateInline(pt.RawCommand, 160))
		}

		// Image thumbnail (SPEC §5.3: 168×104 preview for viewed images).
		if imageSrc != nil {
			w, h := ui.ImageSize(imageSrc)
			const maxW, maxH = 168, 104
			if w <= 0 || h <= 0 {
				w, h = maxW, maxH
			}
			scale := min(1, maxW/w, maxH/h)
			preview := ui.ButtonBase(c.Key("tool-img-preview-"+e.ID)).
				Label(s.tr("Preview image")).AlignSelf(ui.Start).Margin(3, 0, 5, 28).
				Size(max(24, w*scale), max(24, h*scale)).MaxWidthPercent(92).
				Radius(7).Background(p.Surface).Border(1, p.BorderSubtle).Clip().
				Cursor(ui.CursorZoomIn).Transition(p.Transition)
			if preview.Hovered() || preview.FocusVisible() {
				preview.BorderColor(p.Border)
			}
			preview.Children(func() {
				ui.Image(c, imageSrc).Fill().Fit(ui.Contain).Label(shortBasePath(imagePath))
			}).OnClick(func() { s.openImageFile(imagePath, "") })
		}

		// Expanded inspector panel (SPEC §5.6)
		if hasDetails {
			panel := sec.Panel(func() {
				s.v1ExpandedInspector(c, p, acc.Root, tools, e, pt, totalLines)
			})
			if panel != (ui.Element{}) {
				panel.Opacity(prog)
			}
		}
	})
}

type inspectorViewState struct {
	filterErrOnly bool
	rawJSON       bool
	showAllFolded bool
}

// v1ExpandedInspector renders the upgraded SPEC §5.6 expanded view:
// - Output viewer with All / Errors-only filter, long-output head+tail folding bar, copy command & copy output
// - Search results grouped by file with hit counts
// - MCP structured key-value view with sensitive token/email redaction + Raw JSON toggle
// - Diff file chips header for multi-file edits
func (s *desktop) v1ExpandedInspector(c *ui.Context, p palette, owner ui.Element, tools []domain.Entry, e domain.Entry, pt parsedTool, totalLines int) {
	zh := s.isZH()
	st := ui.Local(owner, "insp-st:"+e.ID, func() inspectorViewState {
		return inspectorViewState{}
	})
	rawOutText := strings.Trim(e.Text, "\r\n")
	hasCmd := strings.TrimSpace(pt.RawCommand) != ""
	hasOut := strings.TrimSpace(rawOutText) != ""
	formattedEditDiff := false

	outText := rawOutText
	if hasOut {
		cache := ui.Local(owner, "mojibake:"+e.ID, func() repairedTextCache { return repairedTextCache{} })
		if cache.raw != rawOutText {
			cache.raw = rawOutText
			cache.fixed = platform.RepairMojibake(rawOutText)
		}
		outText = cache.fixed
	}
	if pt.Category == toolCatEdit && !st.filterErrOnly {
		if diffOut, ok := formatEditEntriesAsDiff(tools); ok && strings.TrimSpace(diffOut) != "" {
			outText = diffOut
			hasOut = true
			pt.IsDiff = true
			formattedEditDiff = true
		} else if obj, trailing := splitLeadingJSONObject(outText); obj != nil && strings.TrimSpace(trailing) != "" {
			outText = strings.TrimSpace(trailing)
			hasOut = true
		}
	}

	ui.Column(c.Key("tool-rail-"+e.ID)).FillWidth().Margin(2, 0, 6, 13.5).Padding(2, 0, 4, 17).Gap(6).
		BorderWidth(0, 0, 0, 1.5).BorderColor(p.BorderSubtle).Children(func() {
		// Multi-file edit flat inline links (no card or bordered chips)
		if (pt.Category == toolCatEdit || pt.Category == toolCatScript) && len(pt.EditFiles) > 1 {
			ui.Row(c.Key("tool-edit-files-" + e.ID)).FillWidth().Wrap().Gap(10).AlignItems(ui.Center).Children(func() {
				for i, f := range pt.EditFiles {
					ui.Row(c.Key(fmt.Sprintf("edit-f-%s-%d", e.ID, i))).Height(20).Gap(5).
						AlignItems(ui.Center).Children(func() {
						fileIconView(c, f.Path, 12)
						ui.Text(c, shortBasePath(f.Path)).Font(defaultAppFont).FontSize(11).FontWeight(520).
							TextColor(p.TextMuted).SingleLine()
						if f.Added > 0 || f.Removed > 0 {
							animatedDiffStats(c, p, fmt.Sprintf("fdiff-%s-%d", e.ID, i), f.Added, f.Removed, pt.IsRunning)
						}
					})
				}
			})
		}

		// Command line directly on the trace rail (no card header strip)
		if hasCmd {
			cmdText := strings.Trim(pt.RawCommand, "\r\n")
			cmdDisplay := "$ " + cmdText
			cmdBar := ui.Row(c.Key("tool-cmd-bar-" + e.ID)).FillWidth().AlignItems(ui.Start).Gap(6)
			cmdBar.Children(func() {
				ui.Scroll(c.Key("tool-cmd-" + e.ID)).MaxHeight(120).Grow(1).MinWidth(0).Children(func() {
					code.Highlighter(c.Key("cmd-hl-"+e.ID), cmdDisplay, code.HighlighterProps{
						Language:     "bash",
						Variant:      code.Borderless,
						Wrap:         true,
						HideLanguage: true,
						NoCopy:       true,
						FontSize:     11.5,
					}).Font(defaultAppFont)
				})
				ui.Row(c).Padding(3, 2, 2, 4).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
					if pt.ExitCode != nil && *pt.ExitCode != 0 {
						ecCol := p.TextSubtle
						if pt.IsRealError {
							ecCol = p.FailAccent
						}
						ecLbl := fmt.Sprintf("exit %d", *pt.ExitCode)
						if zh {
							ecLbl = fmt.Sprintf("退出码 %d", *pt.ExitCode)
						}
						ui.Text(c, ecLbl).Font(defaultAppFont).FontSize(10.5).FontWeight(600).TextColor(ecCol).SingleLine()
					}
					action.CopyButton(c.Key("copy-cmd-"+e.ID), cmdText, action.CopyButtonProps{Size: ltheme.Small})
				})
			})
			if hasOut {
				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle.Alpha(0.75))
			}
		}

		// Flat text filter links (no boxed toolbar or bordered pills)
		showErrFilter := hasOut && (pt.IsRealError || pt.Category == toolCatTest || pt.Category == toolCatBuild)
		showMCPToggle := hasOut && pt.Category == toolCatMCP
		if showErrFilter || showMCPToggle {
			ui.Row(c.Key("insp-bar-" + e.ID)).FillWidth().Height(22).Gap(10).AlignItems(ui.Center).Children(func() {
				tabBtn := func(k, label string, active bool, onClick func()) {
					btn := ui.ButtonBase(c.Key(k)).Label(label).Height(20).Padding(0, 4).Radius(4).
						AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
					fg := p.TextSubtle
					fw := 500
					if active {
						fg = p.Text
						fw = 620
					} else if btn.Hovered() {
						fg = p.TextMuted
					}
					btn.Children(func() {
						ui.Text(c, label).FontSize(11).FontWeight(fw).TextColor(fg).SingleLine()
					}).OnClick(onClick)
				}
				if showErrFilter {
					allLbl := s.tr("All")
					if totalLines > 0 {
						allLbl = fmt.Sprintf("%s %d", allLbl, totalLines)
					}
					errLbl := s.tr("Errors only")
					if zh {
						errLbl = "只看错误"
					}
					tabBtn("f-all-"+e.ID, allLbl, !st.filterErrOnly, func() { st.filterErrOnly = false })
					tabBtn("f-err-"+e.ID, errLbl, st.filterErrOnly, func() { st.filterErrOnly = true })
				}
				if showMCPToggle {
					structLbl := "结构化"
					rawLbl := "原始 JSON"
					if !zh {
						structLbl = "Structured"
						rawLbl = "Raw JSON"
					}
					tabBtn("mcp-st-"+e.ID, structLbl, !st.rawJSON, func() { st.rawJSON = false })
					tabBtn("mcp-raw-"+e.ID, rawLbl, st.rawJSON, func() { st.rawJSON = true })
				}
				ui.Spacer(c)
				if e.OutputBytes > 64*1024 {
					kb := float64(e.OutputBytes) / 1024.0
					lbl := fmt.Sprintf("超过 64 KB (%.0f KB)", kb)
					if !zh {
						lbl = fmt.Sprintf(">64 KB (%.0f KB)", kb)
					}
					ui.Text(c, lbl).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
				}
			})
		}

		// Structured MCP view directly on the rail
		if showMCPToggle && !st.rawJSON {
			if obj, _ := splitLeadingJSONObject(outText); len(obj) > 0 {
				keys := make([]string, 0, len(obj))
				for k := range obj {
					keys = append(keys, k)
				}
				sort.Strings(keys)
				ui.Column(c.Key("mcp-kv-" + e.ID)).FillWidth().Gap(4).Children(func() {
					limit := min(len(keys), 12)
					for _, k := range keys[:limit] {
						valBytes, _ := json.Marshal(obj[k])
						valStr := redactSensitiveText(truncateInline(strings.Trim(string(valBytes), `"`), 120))
						ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Start).Children(func() {
							ui.Text(c, k).Font(defaultAppFont).FontSize(11).FontWeight(580).TextColor(p.TextSubtle).Width(116).SingleLine().Ellipsis("…").Shrink(0)
							ui.Text(c, valStr).Font(defaultAppFont).FontSize(11.5).TextColor(p.Text).Grow(1).MinWidth(0).Selectable()
						})
					}
				})
				return
			}
		}

		// Long-output Head + Folded Middle + Tail view (borderless hairline divider)
		if hasOut && !formattedEditDiff && !st.filterErrOnly && e.OutputHead != "" && e.OutputTail != "" && e.OutputLines > 400 && !st.showAllFolded {
			omitted := max(1, e.OutputLines-400)
			foldLbl := fmt.Sprintf("中间 %d 行已折叠 · 只保留头 200 行和尾 200 行 (共 %.0f KB)", omitted, float64(max(e.OutputBytes, len(outText)))/1024.0)
			if !zh {
				foldLbl = fmt.Sprintf("%d middle lines folded · head 200 & tail 200 kept (%.0f KB)", omitted, float64(max(e.OutputBytes, len(outText)))/1024.0)
			}
			ui.Scroll(c.Key("tool-output-ht-" + e.ID)).MaxHeight(260).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Gap(4).Children(func() {
					code.Highlighter(c.Key("hl-head-"+e.ID), platform.RepairMojibake(e.OutputHead), code.HighlighterProps{
						Variant: code.Borderless, Wrap: true, HideLanguage: true, NoCopy: true, FontSize: 11.5,
					}).Font(defaultAppFont)
					ui.Row(c).FillWidth().Height(22).Gap(8).AlignItems(ui.Center).Children(func() {
						ui.Box(c).Width(16).Height(1).Background(p.BorderSubtle).Shrink(0)
						ui.Text(c, foldLbl).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
						ui.Box(c).Grow(1).Height(1).Background(p.BorderSubtle)
					})
					code.Highlighter(c.Key("hl-tail-"+e.ID), platform.RepairMojibake(e.OutputTail), code.HighlighterProps{
						Variant: code.Borderless, Wrap: true, HideLanguage: true, NoCopy: true, FontSize: 11.5,
					}).Font(defaultAppFont)
				})
			})
			return
		}

		// Standard output or Errors-only filtered output directly on the rail
		if hasOut {
			displayOut := outText
			if st.filterErrOnly {
				var filtered []string
				for _, raw := range strings.Split(strings.ReplaceAll(outText, "\r\n", "\n"), "\n") {
					low := strings.ToLower(raw)
					if strings.Contains(low, "fail") || strings.Contains(low, "error") ||
						strings.Contains(low, "panic") || strings.Contains(low, "fatal") ||
						goFileLocRe.MatchString(raw) {
						filtered = append(filtered, raw)
					}
				}
				if len(filtered) > 0 {
					displayOut = strings.Join(filtered, "\n")
				} else if zh {
					displayOut = "(未匹配到错误行)"
				} else {
					displayOut = "(No matching error lines)"
				}
			}
			lang := ""
			if pt.IsDiff {
				lang = "diff"
			}
			outWrap := ui.Box(c.Key("tool-out-wrap-" + e.ID)).FillWidth()
			outWrap.Children(func() {
				ui.Scroll(c.Key("tool-output-" + e.ID)).MaxHeight(240).FillWidth().Children(func() {
					code.Highlighter(c.Key("hl-"+e.ID), displayOut, code.HighlighterProps{
						Language:     lang,
						Variant:      code.Borderless,
						Wrap:         true,
						HideLanguage: lang == "",
						NoCopy:       true,
						FontSize:     11.5,
					}).Font(defaultAppFont)
				})
				showOutCopy := outWrap.Hovered() || outWrap.FocusWithin()
				outCopyOp := outWrap.Animate("out-copy-op", boolToF32(showOutCopy), 130*time.Millisecond)
				copyWrap := ui.Box(c).Absolute().Top(2).Right(2).Radius(5).
					Background(p.Canvas.Alpha(0.88)).Opacity(outCopyOp)
				if !showOutCopy {
					copyWrap.PassThrough()
				}
				copyWrap.Children(func() {
					action.CopyButton(c.Key("copy-out-"+e.ID), displayOut, action.CopyButtonProps{Size: ltheme.Small})
				})
			})
		}
	})
}

// ============================================================================
// V1 NowLine (Bottom sole live status bar, SPEC §5.5, `13-V1-anatomy` G)
// ============================================================================

type nowLineKind string

const (
	nowKindExec    nowLineKind = "exec"
	nowKindThink   nowLineKind = "think"
	nowKindWrite   nowLineKind = "write"
	nowKindWait    nowLineKind = "wait"
	nowKindWaitSub nowLineKind = "waitsub"
	nowKindQueued  nowLineKind = "queued"
)

type nowLineInfo struct {
	kind        nowLineKind
	subText     string
	phase       orbPhase
	runningSubs []subagentPanelItem
	toolIcon    *ui.SVG
	verbRunning string
}

// isReasoningEntryLive reports whether a reasoning entry is currently streaming
// (not explicitly finished and not already superseded by a later work entry in the run).
func isReasoningEntryLive(e domain.Entry, history []domain.Entry, isRunActive bool) bool {
	if !isRunActive || e.Kind != "reasoning" {
		return false
	}
	lowSt := strings.ToLower(strings.TrimSpace(e.Status))
	if lowSt == "completed" || lowSt == "failed" || lowSt == "interrupted" || lowSt == "cancelled" {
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
		if cand.Kind == "usage" || cand.Kind == "diagnostic" {
			continue
		}
		// A later tool/assistant/reasoning/result entry exists in this run.
		return false
	}
	return true
}

func (s *desktop) hasOtherActiveRun(threadID, excludeRunID string) bool {
	if threadID == "" {
		return false
	}
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != threadID || r.ID == excludeRunID {
			continue
		}
		switch r.State {
		case domain.Running, domain.Dispatching, domain.Cancelling, domain.NeedsReconcile:
			return true
		}
	}
	return false
}

func (s *desktop) deriveNowLineInfo(t domain.Thread, run domain.Run, history []domain.Entry, now time.Time) nowLineInfo {
	zh := s.isZH()
	pendingApprovals := 0
	for _, a := range s.snapshot.Approvals {
		if a.ThreadID == t.ID && a.Decision == "" {
			pendingApprovals++
		}
	}
	subItems, _ := s.collectSubagentsForRun(history, run.ID, t.Runtime)
	var runningSubs []subagentPanelItem
	for _, it := range subItems {
		if it.Info.IsRunning {
			runningSubs = append(runningSubs, it)
		}
	}

	if pendingApprovals > 0 {
		sub := fmt.Sprintf("%d 个待批准", pendingApprovals)
		if !zh {
			sub = fmt.Sprintf("%d pending approval", pendingApprovals)
		}
		return nowLineInfo{kind: nowKindWait, subText: sub, phase: phaseApproval, runningSubs: runningSubs}
	}

	if run.State == domain.Dispatching {
		// Dispatching runs are already claimed and launching the runtime session
		// (e.g. cold-starting AGY ACP / Codex / Claude); never mislabel initial startup as "排队中".
		return nowLineInfo{kind: nowKindThink, phase: phaseThinking, runningSubs: runningSubs}
	}
	if run.State == domain.Queued {
		if s.hasOtherActiveRun(t.ID, run.ID) {
			return nowLineInfo{kind: nowKindQueued, phase: phaseThinking, runningSubs: runningSubs}
		}
		return nowLineInfo{kind: nowKindThink, phase: phaseThinking, runningSubs: runningSubs}
	}

	// Scan running regular tools, active assistant streaming, and in-flight reasoning.
	var runningTools []domain.Entry
	var longTool *domain.Entry
	var liveThinkHeading string
	var streamingAsst bool
	for i := range history {
		e := history[i]
		if e.RunID != run.ID {
			continue
		}
		lowSt := strings.ToLower(strings.TrimSpace(e.Status))
		inFlight := lowSt == "" || lowSt == "inprogress" || lowSt == "running"
		switch e.Kind {
		case "tool":
			if isSubagentToolEntry(e) {
				continue
			}
			if inFlight {
				runningTools = append(runningTools, e)
				if longTool == nil && entryDuration(e, now, true) >= 3*time.Second {
					ee := e
					longTool = &ee
				}
			}
		case "reasoning":
			if isReasoningEntryLive(e, history, true) {
				body := strings.TrimSpace(e.Text)
				if body != "" || entryDuration(e, now, true) >= 2500*time.Millisecond {
					liveThinkHeading = cleanReasoningTitle(body)
				}
			}
		case "assistant":
			if inFlight && strings.TrimSpace(e.Text) != "" {
				streamingAsst = true
			}
		}
	}

	if len(runningTools) > 0 {
		var parts []string
		if len(runningTools) > 1 {
			if zh {
				parts = append(parts, fmt.Sprintf("%d 个并行步骤", len(runningTools)))
			} else {
				parts = append(parts, fmt.Sprintf("%d parallel steps", len(runningTools)))
			}
		}
		target := runningTools[len(runningTools)-1]
		if longTool != nil {
			target = *longTool
		}
		pt := s.classifyToolEntry(target)
		if len(runningSubs) > 0 {
			if zh {
				parts = append(parts, fmt.Sprintf("另有 %d 个子智能体在后台", len(runningSubs)))
			} else {
				parts = append(parts, fmt.Sprintf("%d subagents in background", len(runningSubs)))
			}
		}
		return nowLineInfo{
			kind:        nowKindExec,
			subText:     strings.Join(parts, " · "),
			phase:       toolCategoryOrbPhase(pt),
			runningSubs: runningSubs,
			toolIcon:    pt.Icon,
			verbRunning: pt.VerbRunning,
		}
	}

	if len(runningSubs) > 0 {
		var subParts []string
		for _, it := range runningSubs {
			name := subagentDisplayName(it.Info)
			steps := max(it.Info.ChildCount, len(it.Info.ChildSteps))
			what := ""
			if len(it.Info.ChildSteps) > 0 {
				lbl, _ := s.formatChildStepLabel(it.Info.ChildSteps[len(it.Info.ChildSteps)-1])
				what = truncateInline(lbl, 28)
			}
			if zh {
				if steps > 0 && what != "" {
					subParts = append(subParts, fmt.Sprintf("%s 第 %d 步 · %s", name, steps, what))
				} else if what != "" {
					subParts = append(subParts, fmt.Sprintf("%s · %s", name, what))
				} else {
					subParts = append(subParts, name)
				}
			} else if steps > 0 {
				subParts = append(subParts, fmt.Sprintf("%s step %d", name, steps))
			} else {
				subParts = append(subParts, name)
			}
		}
		return nowLineInfo{
			kind:        nowKindWaitSub,
			subText:     strings.Join(subParts, " · "),
			phase:       phaseThinking,
			runningSubs: runningSubs,
		}
	}

	if streamingAsst {
		return nowLineInfo{kind: nowKindWrite, phase: phaseStreaming, runningSubs: runningSubs}
	}

	return nowLineInfo{
		kind:        nowKindThink,
		subText:     liveThinkHeading,
		phase:       phaseThinking,
		runningSubs: runningSubs,
	}
}

func (s *desktop) deriveNowLineState(t domain.Thread, run domain.Run, history []domain.Entry, now time.Time) (nowLineKind, string, orbPhase, []subagentPanelItem) {
	info := s.deriveNowLineInfo(t, run, history, now)
	return info.kind, info.subText, info.phase, info.runningSubs
}

func (s *desktop) liveBarVerbLabel(info nowLineInfo, zh bool) string {
	switch info.kind {
	case nowKindExec:
		if v := strings.TrimSpace(info.verbRunning); v != "" {
			return v
		}
		switch info.phase {
		case phaseToolSearch:
			if zh {
				return "正在搜索"
			}
			return s.tr("Searching")
		case phaseToolEdit:
			if zh {
				return "正在编辑"
			}
			return s.tr("Editing")
		case phaseToolTest:
			if zh {
				return "正在测试"
			}
			return s.tr("Testing")
		case phaseToolWeb:
			if zh {
				return "正在检索"
			}
			return s.tr("Fetching")
		default:
			if zh {
				return "正在运行"
			}
			return s.tr("Running")
		}
	case nowKindThink:
		if zh {
			return "思考中"
		}
		return s.tr("Thinking")
	case nowKindWrite:
		if zh {
			return "正在回复"
		}
		return s.tr("Replying")
	case nowKindWait:
		if zh {
			return "等待你批准"
		}
		return s.tr("Waiting for your approval")
	case nowKindWaitSub:
		if zh {
			if len(info.runningSubs) > 1 {
				return fmt.Sprintf("等待 %d 个子智能体", len(info.runningSubs))
			}
			return "等待子智能体"
		}
		if len(info.runningSubs) > 1 {
			return fmt.Sprintf("Waiting for %d subagents", len(info.runningSubs))
		}
		return "Waiting for subagent"
	default:
		if zh {
			return "排队中"
		}
		return s.tr("Queued")
	}
}

func (s *desktop) v1InterruptButton(c *ui.Context, p palette, runID string, zh bool) {
	stopLbl := s.tr("Interrupt")
	if zh {
		stopLbl = "中断"
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	escBtn := ui.ButtonBase(c.Key("v1-now-stop-"+runID)).Label(stopLbl).
		Height(22).Padding(0, 6).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(traceStopBtnTransition(p, reduceMotion)).
		OnClick(func() { s.changeRun("run.cancel", runID) })
	if escBtn.Hovered() {
		escBtn.Background(p.FailAccent.Alpha(0.09))
	}
	escBtn.Children(func() {
		capBg := p.Surface.Alpha(0.85)
		capBd := p.Border.Alpha(0.75)
		if escBtn.Hovered() {
			capBg = p.FailAccent.Alpha(0.10)
			capBd = p.FailAccent.Alpha(0.28)
		}
		ui.Box(c).Height(16).Padding(0, 4.5).Radius(4).Center().
			Background(capBg).Border(1, capBd).Children(func() {
			capFg := p.TextSubtle.Alpha(0.85)
			if escBtn.Hovered() {
				capFg = p.FailAccent
			}
			ui.Text(c, "Esc").Font(defaultAppFont).FontSize(9.5).FontWeight(540).TextColor(capFg).SingleLine()
		})
		stopFg := p.TextSubtle
		if escBtn.Hovered() {
			stopFg = p.FailAccent
		}
		ui.Text(c, stopLbl).FontSize(11.5).FontWeight(500).TextColor(stopFg).SingleLine()
	})
}

// segmentLiveDuration returns the elapsed wall time since the earliest tool in a live
// segment started, so mid-turn tool segments show their own duration rather than
// repeating the whole turn's elapsed clock.
func segmentLiveDuration(rows []timelineRow, now time.Time) time.Duration {
	var minStart time.Time
	for _, r := range rows {
		for _, tool := range r.tools {
			if !tool.StartedAt.IsZero() && (minStart.IsZero() || tool.StartedAt.Before(minStart)) {
				minStart = tool.StartedAt
			}
		}
		if !r.entry.StartedAt.IsZero() && (minStart.IsZero() || r.entry.StartedAt.Before(minStart)) {
			minStart = r.entry.StartedAt
		}
	}
	if minStart.IsZero() || now.Before(minStart) {
		return 0
	}
	return now.Sub(minStart)
}

// segmentLeadEntryID returns the stable entry ID of the first tool/entry inside a folded
// segment, used to drive a smooth once-per-segment entrance animation when tools arrive live.
func segmentLeadEntryID(row timelineRow) string {
	for _, f := range row.folded {
		if len(f.tools) > 0 && f.tools[0].ID != "" {
			return f.tools[0].ID
		}
		if f.entry.ID != "" {
			return f.entry.ID
		}
	}
	return ""
}

// liveSegmentAppearProgress returns a 0→1 ease-out entrance progress over 240ms for a
// newly arriving live tool segment, working reliably across ui.List row boundaries where
// MyGo's ElementTransition.Enter does not trigger on newly mounted parents.
func (s *desktop) liveSegmentAppearProgress(c *ui.Context, v *sessionView, row timelineRow, reduceMotion bool) float32 {
	if reduceMotion || v == nil || len(row.folded) == 0 {
		return 1
	}
	leadID := segmentLeadEntryID(row)
	if leadID == "" {
		return 1
	}
	arrived := v.liveArrived[leadID]
	key := "tool-appear/" + leadID
	if s.msgAppear == nil || len(s.msgAppear) > 4096 {
		s.msgAppear = make(map[string]time.Time, 64)
	}
	at, ok := s.msgAppear[key]
	if !ok {
		if arrived {
			at = c.Now()
		}
		s.msgAppear[key] = at
	}
	if at.IsZero() {
		return 1
	}
	const dur = 240 * time.Millisecond
	el := c.Now().Sub(at)
	if el >= dur {
		return 1
	}
	c.AnimationFrame()
	return ui.EaseOut(clamp01(float32(el) / float32(dur)))
}

// v1LiveWorkBar renders the unified collapsed-by-default live progress bar for an active turn.
// Shares row.key ("work-hdr/" + runID) with settled v1TurnSummary so turn completion morphs in
// place with zero height jump. Intermediate steps remain folded until the user clicks to inspect.
func (s *desktop) v1LiveWorkBar(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	if run.State != domain.Running && run.State != domain.Dispatching && run.State != domain.Cancelling {
		return
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	width, _ := c.Size()
	narrow := width < 480
	now := c.Now()

	info := s.deriveNowLineInfo(t, run, v.history, now)
	subItems, subs := s.subagentsForWorkRow(v.history, t.Runtime, row)
	elapsed, hasElapsed := liveRunElapsed(c, run)
	stats := row.traceStats
	expandable := len(row.folded) > 0
	open := expandable && v.expanded[row.key]
	// Tool segments track their own elapsed duration (since the live turn header above
	// already shows total turn time); pure thinking/waiting indicators omit redundant timers.
	var shownDur time.Duration
	showDur := false
	if stats.Steps > 0 {
		if segDur := segmentLiveDuration(row.folded, now); segDur >= 2*time.Second {
			shownDur = segDur
			showDur = true
		} else if !row.isSegment && hasElapsed && elapsed >= 2*time.Second {
			shownDur = elapsed
			showDur = true
		}
	}

	targetKind := info.kind
	targetVerb := s.liveBarVerbLabel(info, zh)
	targetSub := info.subText
	targetIcon := info.toolIcon

	appearK := s.liveSegmentAppearProgress(c, v, row, reduceMotion)
	appearBox := ui.Box(c.Key(row.key + "/appear")).FillWidth()
	if appearK < 0.999 && !open {
		appearBox.ClipY().Height(26 * appearK).Opacity(appearK)
	}

	appearBox.Children(func() {
		wrapTr := traceRowEnterTransition(p, reduceMotion, true)
		if row.isSegment || row.afterReasoning || row.afterToolSeg {
			wrapTr = traceCollapseTransition(p, reduceMotion)
		}
		wrap := ui.Row(c.Key(row.key + "/wrap")).FillWidth().AlignItems(ui.Center).Gap(6).
			Transition(wrapTr)
		if appearK < 0.999 && !open {
			wrap.Translate(0, (1-appearK)*-5)
		}

		// Anti-strobe 320ms dwell so rapid back-to-back commands morph smoothly without flickering,
		// and brief empty-thinking gaps between tools don't flash "思考中".
		type liveBarDwellState struct {
			initialized bool
			kind        nowLineKind
			verb        string
			subText     string
			toolIcon    *ui.SVG
			switchedAt  time.Time
			dipSince    time.Time
		}
		st := ui.Local(wrap, "live-bar-dwell:"+run.ID, func() liveBarDwellState {
			return liveBarDwellState{}
		})
		const minDwell = 320 * time.Millisecond
		const thinkDipDwell = 280 * time.Millisecond
		if !st.initialized || reduceMotion || targetKind == nowKindWait {
			st.initialized = true
			st.kind = targetKind
			st.verb = targetVerb
			st.subText = targetSub
			st.toolIcon = targetIcon
			st.switchedAt = now
			st.dipSince = time.Time{}
		} else if st.kind != targetKind || st.verb != targetVerb || st.subText != targetSub {
			since := now.Sub(st.switchedAt)
			if since < minDwell {
				c.After(minDwell - since)
			} else if st.kind == nowKindExec && targetKind == nowKindThink && targetSub == "" {
				if st.dipSince.IsZero() {
					st.dipSince = now
					c.After(thinkDipDwell)
				} else if rem := thinkDipDwell - now.Sub(st.dipSince); rem > 0 {
					c.After(rem)
				} else {
					st.kind = targetKind
					st.verb = targetVerb
					st.subText = targetSub
					st.toolIcon = targetIcon
					st.switchedAt = now
					st.dipSince = time.Time{}
				}
			} else {
				st.kind = targetKind
				st.verb = targetVerb
				st.subText = targetSub
				st.toolIcon = targetIcon
				st.switchedAt = now
				st.dipSince = time.Time{}
			}
		} else {
			st.dipSince = time.Time{}
		}

		shownKind := st.kind
		shownVerb := st.verb
		shownSub := st.subText
		shownIcon := st.toolIcon

		// When the user expands the live bar to watch steps below, switch the header to a
		// neutral turn-level "正在工作" label + spinner so the live step's verb ("思考中" / "正在测试")
		// is never duplicated across the header and the active child row right below it.
		barVerb := shownVerb
		barIconKind := shownKind
		if open && shownKind != nowKindWait {
			if zh {
				barVerb = "正在工作"
			} else {
				barVerb = s.tr("Working")
			}
			barIconKind = nowKindWrite
		}

		if shownKind == nowKindWait {
			wrap.Padding(0, 0, 0, 8).BorderWidth(0, 0, 0, 2).BorderColor(p.WaitAccent)
		}

		icTr := traceIconCrossfadeTransition(p, reduceMotion)
		wrap.Children(func() {
			renderContents := func(prog float32) {
				// 1. Persistent 20x20 icon slot aligned on the same vertical gutter as reasoning & tool steps.
				// When sitting directly beneath a settled reasoning block with no tools yet, use the calm
				// loader instead of repeating the Sparkles glyph right under "✨ 思考了 N 秒".
				ui.Box(c.Key(row.key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					switch barIconKind {
					case nowKindWait:
						ui.Box(c.Key(row.key+"/ic-wait")).Size(20, 20).Center().Transition(icTr).Children(func() {
							ui.Icon(c, lucide.Clock()).Size(13.5, 13.5).FontSize(13.5).TextColor(p.WaitAccent).Shrink(0)
						})
					case nowKindThink:
						if (row.afterReasoning || row.afterToolSeg) && !expandable {
							ui.Box(c.Key(row.key+"/ic-spin")).Size(20, 20).Center().Transition(icTr).Children(func() {
								v1SpinningLoaderIcon(c, row.key+"/ic-spin-v", 12.5, p.RunAccent.Alpha(0.85), reduceMotion)
							})
						} else {
							ui.Box(c.Key(row.key+"/ic-think")).Size(20, 20).Center().Transition(icTr).Children(func() {
								v1LiveStepIcon(c, row.key+"/ic-think-v", lucide.Sparkles(), 13, p.RunAccent, reduceMotion)
							})
						}
					case nowKindExec:
						ic := shownIcon
						if ic == nil {
							ic = lucide.Terminal()
						}
						ui.Box(c.Key(row.key+"/ic-exec")).Size(20, 20).Center().Transition(icTr).Children(func() {
							v1LiveStepIcon(c, row.key+"/ic-exec-v", ic, 13, p.RunAccent, reduceMotion)
						})
					default:
						ui.Box(c.Key(row.key+"/ic-spin")).Size(20, 20).Center().Transition(icTr).Children(func() {
							v1SpinningLoaderIcon(c, row.key+"/ic-spin-v", 13, p.RunAccent, reduceMotion)
						})
					}
				})

				// 2. Status verb — calm editorial medium weight matching reasoning & settled receipts,
				// shimmering subtly while active and solid amber while awaiting approval.
				waiting := shownKind == nowKindWait
				lblFg := p.TextMuted
				if waiting {
					lblFg = p.WaitAccent
				}
				lblEl := liveText(c, row.key+"/live-lbl", barVerb, !waiting, reduceMotion).
					FontSize(12).FontWeight(540).TextColor(lblFg).SingleLine().Shrink(0)
				if !reduceMotion {
					lblEl.ContentTransition(traceTextMorph(false, false))
				}

				// 2b. Tabular elapsed timer + high-level tool/edit summary counts (never raw commands/paths).
				metaSep := func() {
					ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.65)).SingleLine().Shrink(0)
				}
				if showDur {
					metaSep()
					ui.Text(c.Key(row.key+"/live-dur"), formatWorkDuration(shownDur, zh, true)).
						FontSize(11.5).FontWeight(480).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
				if stats.Steps > 0 {
					metaSep()
					toolTxt := fmt.Sprintf("调用了 %d 个工具", stats.Steps)
					if !zh {
						if stats.Steps == 1 {
							toolTxt = "1 tool call"
						} else {
							toolTxt = fmt.Sprintf("%d tool calls", stats.Steps)
						}
					}
					ui.Text(c.Key(row.key+"/live-steps"), toolTxt).FontSize(11.5).FontWeight(480).
						FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
				if stats.EditCalls > 0 {
					metaSep()
					editTxt := fmt.Sprintf("编辑了 %d 次", stats.EditCalls)
					if !zh {
						if stats.EditCalls == 1 {
							editTxt = "1 edit"
						} else {
							editTxt = fmt.Sprintf("%d edits", stats.EditCalls)
						}
					}
					ui.Text(c.Key(row.key+"/live-edits"), editTxt).FontSize(11.5).FontWeight(480).
						FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}

				// 3. Mini subagent avatars when waiting on subagents
				if shownKind == nowKindWaitSub && len(info.runningSubs) > 0 {
					ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
						limit := min(len(info.runningSubs), 3)
						for _, it := range info.runningSubs[:limit] {
							v1SubagentAvatar(c, p, "livebar-sav-"+it.Entry.ID, it.Spec.Executor, it.Info, 18, reduceMotion)
						}
					})
				}

				// 4. Concise non-tool inline hint (approval/subagent/parallel summary only).
				if !open && shownSub != "" && !narrow {
					metaSep()
					subEl := ui.Text(c.Key(row.key+"/live-sub"), shownSub).FontSize(11.5).
						TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
					if !reduceMotion {
						subEl.ContentTransition(traceTextMorph(false, false))
					}
				}

				// 5. Expand chevron sits right beside the summary counts.
				if expandable {
					ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			}

			if expandable {
				bar := ui.ButtonBase(c.Key(row.key+"/toggle")).Expanded(open).
					Shrink(1).MinWidth(0).Height(26).Padding(0, 8, 0, 2).Gap(6).Radius(7).
					AlignItems(ui.Center).Justify(ui.Start).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					OnClick(func() {
						v.toggleTimelineDetails(row.key)
					})
				if bar.Hovered() {
					bar.Background(p.SurfaceHover.Alpha(0.55))
				} else if shownKind == nowKindExec && p.Spring {
					bar.Background(p.RunAccent.Alpha(0.045))
				}
				prog := bar.Animate("fold", boolToF32(open), 220*time.Millisecond)
				bar.Children(func() { renderContents(prog) })
			} else {
				ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
					AlignItems(ui.Center).Justify(ui.Start).
					Children(func() { renderContents(0) })
			}

			ui.Spacer(c)

			// Right sibling controls (never nested inside toggle button)
			s.turnSubagentsChip(c, p, row.key, subItems, subs)
			s.turnHooks(c, p, row.key, row.hooks, true)
			s.turnWarnings(c, p, row.key, row.warnings)
			s.v1InterruptButton(c, p, run.ID, zh)
		})
	})
}

// turnSubagentsChip renders a unified, whisper-quiet subagent summary chip on both
// live work bars and settled turn receipts. Clicking opens the dedicated right-side
// subagentPanel focused on this turn's subagents while keeping main prose unobstructed.
func (s *desktop) turnSubagentsChip(c *ui.Context, p palette, key string, items []subagentPanelItem, subs []satOrbSpec) {
	if len(items) == 0 || len(subs) == 0 {
		return
	}
	zh := s.isZH()
	runningCount, errCount := 0, 0
	viewingThisRun := false
	focusID := items[0].Entry.ID
	pickedFocus := false
	for _, it := range items {
		if it.Entry.ID == s.selectedSubagentID {
			viewingThisRun = true
		}
		if it.Info.IsRunning {
			runningCount++
			if !pickedFocus {
				focusID = it.Entry.ID
				pickedFocus = true
			}
		} else if it.Info.IsError {
			errCount++
		}
	}
	if !pickedFocus {
		for _, it := range items {
			if it.Info.IsError {
				focusID = it.Entry.ID
				break
			}
		}
	}

	subTxt := fmt.Sprintf("%d %s", len(items), s.tr("subagents"))
	if zh {
		subTxt = fmt.Sprintf("%d 个子智能体", len(items))
	} else if len(items) == 1 {
		subTxt = "1 subagent"
	}

	activeOpen := s.subagentPanelOpen && viewingThisRun
	subBtn := ui.ButtonBase(c.Key(key+"/subs-toggle")).Label(s.tr("Toggle subagents panel")).
		Height(22).Padding(0, 7, 0, 5).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)

	txtCol := p.TextMuted
	switch {
	case activeOpen:
		acc := subagentPanelAccent(p)
		subBtn.Background(acc.Alpha(0.13)).Border(1, acc.Alpha(0.32))
		txtCol = acc
	case errCount > 0:
		subBtn.Background(p.FailAccent.Alpha(0.10))
		txtCol = p.FailAccent
	case runningCount > 0:
		subBtn.Background(p.RunAccent.Alpha(0.09))
		txtCol = p.RunAccent
	case subBtn.Hovered():
		subBtn.Background(p.SurfaceHover)
		txtCol = p.Text
	}
	if !activeOpen && subBtn.Hovered() {
		subBtn.Background(p.SurfaceHover)
	}

	subBtn.Children(func() {
		// Show deduplicated executor logos (max 3, no redundant "+N" count badge since
		// the exact count is already printed right beside the logos).
		var uniqExecs []string
		for _, it := range items {
			exec := it.Spec.Executor
			if exec == "" {
				continue
			}
			seen := false
			for _, ex := range uniqExecs {
				if ex == exec {
					seen = true
					break
				}
			}
			if !seen {
				uniqExecs = append(uniqExecs, exec)
				if len(uniqExecs) >= 3 {
					break
				}
			}
		}
		if len(uniqExecs) > 0 {
			ui.Row(c.Key(key + "/subs-logos")).AlignItems(ui.Center).Shrink(0).Children(func() {
				for i, exec := range uniqExecs {
					mLeft := float32(0)
					if i > 0 {
						mLeft = -4
					}
					ui.Box(c).Size(15, 15).Radius(7.5).Center().Margin(0, 0, 0, mLeft).
						Background(p.PanelOpaque).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
						runtimeLogo(c, exec, 10)
					})
				}
			})
		}
		ui.Text(c, subTxt).FontSize(11).FontWeight(570).FontFeatures("tnum").TextColor(txtCol).SingleLine()
		if errCount > 0 {
			errTxt := fmt.Sprintf("· %d", errCount)
			ui.Text(c, errTxt).FontSize(10.5).FontWeight(600).FontFeatures("tnum").TextColor(p.FailAccent).SingleLine()
		}
	}).OnClick(func() {
		if activeOpen {
			s.subagentPanelOpen = false
			return
		}
		s.selectedSubagentID = focusID
		s.subagentPanelOpen = true
	})
	overlay.Tooltip(c, subBtn, s.tr("Toggle subagents panel"), overlay.TooltipProps{})
}

// v1NowLine renders a fallback standalone live status bar when explicitly emitted.
func (s *desktop) v1NowLine(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	run, ok := s.run(row.runID)
	if !ok {
		return
	}
	if run.State != domain.Running && run.State != domain.Dispatching && run.State != domain.Cancelling {
		return
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	width, _ := c.Size()
	narrow := width < 480
	now := c.Now()

	info := s.deriveNowLineInfo(t, run, v.history, now)
	kind, subText, _, runningSubs := info.kind, info.subText, info.phase, info.runningSubs

	elapsed, hasElapsed := liveRunElapsed(c, run)
	label := s.liveBarVerbLabel(info, zh)

	line := ui.Row(c.Key("v1-now-"+run.ID)).FillWidth().Height(32).Padding(0, 6, 0, 4).Gap(8).
		AlignItems(ui.Center).Transition(traceCollapseTransition(p, reduceMotion))
	if kind == nowKindWait {
		line.Padding(0, 6, 0, 10).BorderWidth(0, 0, 0, 2).BorderColor(p.WaitAccent)
	}

	icTr := traceIconCrossfadeTransition(p, reduceMotion)
	line.Children(func() {
		// Crisp 14px vector status glyph inside persistent 20×20 slot with smooth crossfade
		ui.Box(c.Key("v1-now-ic-slot-"+run.ID)).Size(20, 20).Center().Shrink(0).Children(func() {
			switch kind {
			case nowKindWait:
				ui.Box(c.Key("v1-now-ic-wait-"+run.ID)).Size(20, 20).Center().Transition(icTr).Children(func() {
					ui.Icon(c, lucide.Clock()).Size(14, 14).FontSize(14).TextColor(p.WaitAccent).Shrink(0)
				})
			case nowKindThink:
				ui.Box(c.Key("v1-now-ic-think-"+run.ID)).Size(20, 20).Center().Transition(icTr).Children(func() {
					v1LiveStepIcon(c, "v1-now-ic-"+run.ID, lucide.Sparkles(), 14, p.RunAccent, reduceMotion)
				})
			default:
				ui.Box(c.Key("v1-now-ic-spin-"+run.ID)).Size(20, 20).Center().Transition(icTr).Children(func() {
					v1SpinningLoaderIcon(c, "v1-now-ic-"+run.ID, 14, p.RunAccent, reduceMotion)
				})
			}
		})

		// Status label: one element in every state (shimmer while active, solid amber while
		// awaiting approval) so state changes morph instead of remounting.
		waiting := kind == nowKindWait
		lblFg := p.Text
		if waiting {
			lblFg = p.WaitAccent
		}
		lblEl := liveText(c, "v1-now-lbl-"+run.ID, label, !waiting, reduceMotion).
			FontSize(12.5).FontWeight(600).TextColor(lblFg).SingleLine().Shrink(0)
		if !reduceMotion {
			lblEl.ContentTransition(traceTextMorph(false, false))
		}

		// Subagent mini avatars when in waitsub mode
		if kind == nowKindWaitSub && len(runningSubs) > 0 {
			ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
				limit := min(len(runningSubs), 3)
				for _, it := range runningSubs[:limit] {
					v1SubagentAvatar(c, p, "now-sav-"+it.Entry.ID, it.Spec.Executor, it.Info, 18, reduceMotion)
				}
			})
		}

		// Supplementary text (cross-faded on change)
		if subText != "" && !narrow {
			stEl := ui.Text(c.Key("v1-now-sub-"+run.ID), subText).FontSize(12.5).
				TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			if !reduceMotion {
				stEl.ContentTransition(traceTextMorph(false, false))
			}
		} else {
			ui.Spacer(c)
		}

		// Right side: continuous turn timer (same formatter as the sidebar card and
		// composer telemetry, always shown so the row never changes width) + [Esc] 中断
		if hasElapsed && !narrow {
			ui.Text(c, formatWorkDuration(elapsed, zh, true)).FontFeatures("tnum").
				FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}
		s.v1InterruptButton(c, p, run.ID, zh)
	})
}

// ============================================================================
// V1 TurnSummary Receipt & Interrupted / Failed Turn Bars (SPEC §5.7, §5.8)
// ============================================================================

type turnTraceStats struct {
	Steps          int
	EditCalls      int
	EditedFiles    int
	HasVerify      bool
	VerifyPassed   bool
	VerifyLabel    string
	RealFailures   int
	FailuresFixed  bool
	Subagents      int
	SubagentFailed int
	ThoughtCount   int
}

func (s *desktop) collectTurnTraceStats(rows []timelineRow, turnChanges *domain.TurnChanges) turnTraceStats {
	var st turnTraceStats
	fileSet := make(map[string]struct{}, 8)
	if turnChanges != nil {
		for _, f := range turnChanges.Files {
			fileSet[normalizeEditFileKey(f.Path)] = struct{}{}
		}
	}
	for _, r := range rows {
		switch r.kind {
		case timelineRowToolGroup, timelineRowToolStep:
			for _, e := range r.tools {
				pt := s.classifyToolEntry(e)
				st.Steps++
				if pt.Category == toolCatEdit || (pt.Category == toolCatScript && (len(pt.EditFiles) > 0 || pt.FileKey != "")) {
					st.EditCalls++
				}
				if pt.Category == toolCatEdit || pt.Category == toolCatScript {
					for _, f := range pt.EditFiles {
						if k := normalizeEditFileKey(f.Path); k != "" {
							fileSet[k] = struct{}{}
						}
					}
					if pt.FileKey != "" {
						fileSet[normalizeEditFileKey(pt.FileKey)] = struct{}{}
					}
				}
				if pt.IsRealError {
					st.RealFailures++
				}
				if pt.IsVerify && !pt.IsRunning && !pt.IsInterrupted {
					st.HasVerify = true
					st.VerifyPassed = !pt.IsRealError
					if pt.Category == toolCatTest {
						st.VerifyLabel = "test"
					} else {
						st.VerifyLabel = "build"
					}
				}
			}
		case timelineRowSubagentGroup:
			for _, e := range r.tools {
				info := s.parseSubagentEntry(e)
				st.Steps++
				st.Subagents++
				if info.IsError {
					st.SubagentFailed++
				}
			}
		case timelineRowEntry:
			if r.entry.Kind == "reasoning" {
				if len(r.tools) > 1 {
					st.ThoughtCount += len(r.tools)
				} else if strings.TrimSpace(r.entry.Text) != "" {
					st.ThoughtCount++
				}
			}
		}
	}
	st.EditedFiles = len(fileSet)
	if st.RealFailures > 0 && st.HasVerify && st.VerifyPassed {
		st.FailuresFixed = true
	}
	return st
}

// subagentsForWorkRow returns the subagents relevant to a work header or interrupted bar.
// Whole-turn bars report the full run's subagents; interleaved segment bars only report
// subagents that belong to that segment so chips never duplicate across segments.
func (s *desktop) subagentsForWorkRow(history []domain.Entry, parentRuntime string, row timelineRow) ([]subagentPanelItem, []satOrbSpec) {
	items, sats := s.collectSubagentsForRun(history, row.runID, parentRuntime)
	if !row.isSegment || len(items) == 0 {
		return items, sats
	}
	want := make(map[string]struct{}, 4)
	for _, f := range row.folded {
		if f.kind == timelineRowSubagentGroup {
			for _, tool := range f.tools {
				want[tool.ID] = struct{}{}
			}
		}
	}
	if len(want) == 0 {
		return nil, nil
	}
	var outItems []subagentPanelItem
	var outSats []satOrbSpec
	for i, it := range items {
		if _, ok := want[it.Entry.ID]; ok {
			outItems = append(outItems, it)
			outSats = append(outSats, sats[i])
		}
	}
	return outItems, outSats
}

// segmentPreviewHint returns a concise count-only inline hint for a collapsed tool/thought
// segment bar (e.g. aggregate explore counts or reasoning headline), never exposing individual
// raw tool commands or file paths while collapsed.
func (s *desktop) segmentPreviewHint(folded []timelineRow) string {
	if len(folded) == 0 {
		return ""
	}
	if len(folded) == 1 {
		f := folded[0]
		switch f.kind {
		case timelineRowToolGroup:
			if sum := s.toolSummary(&f); sum != nil {
				if desc := formatExploreCounts(computeExploreGroupStats(f.tools, sum.tools, time.Now()), s.isZH()); desc != "" {
					return truncateInline(desc, 48)
				}
				if sum.label != "" {
					return truncateInline(sum.label, 48)
				}
			}
		case timelineRowEntry:
			if f.entry.Kind == "reasoning" {
				if len(f.tools) > 1 {
					return truncateInline(pickReasoningGroupHeadline(f.tools), 48)
				}
				return truncateInline(cleanReasoningFirstLine(f.entry.Text), 48)
			}
		}
		return ""
	}
	var lastGroupHint string
	toolRowCount := 0
	for _, f := range folded {
		switch f.kind {
		case timelineRowToolStep:
			toolRowCount++
		case timelineRowToolGroup:
			toolRowCount++
			if sum := s.toolSummary(&f); sum != nil {
				if desc := formatExploreCounts(computeExploreGroupStats(f.tools, sum.tools, time.Now()), s.isZH()); desc != "" {
					lastGroupHint = truncateInline(desc, 44)
				} else if sum.label != "" {
					lastGroupHint = truncateInline(sum.label, 44)
				}
			}
		}
	}
	if toolRowCount == 1 {
		return lastGroupHint
	}
	return ""
}

// segmentLeadIcon picks a calm semantic Lucide icon for an interleaved tool/thought segment bar
// instead of repeating the agent brand mark on every intermediate segment within one turn.
func (s *desktop) segmentLeadIcon(folded []timelineRow) *ui.SVG {
	var found *ui.SVG
	distinct := 0
	allExplore := true
	consider := func(ic *ui.SVG) {
		if ic == nil {
			return
		}
		if found == nil {
			found = ic
			distinct = 1
		} else if ic != found {
			distinct++
		}
	}
	for _, f := range folded {
		switch f.kind {
		case timelineRowToolStep:
			allExplore = false
			if len(f.tools) > 0 {
				consider(s.classifyToolEntry(f.tools[len(f.tools)-1]).Icon)
			}
		case timelineRowToolGroup:
			for _, tool := range f.tools {
				consider(s.classifyToolEntry(tool).Icon)
			}
		case timelineRowSubagentGroup:
			allExplore = false
			consider(lucide.GitFork())
		}
	}
	if distinct == 1 && found != nil {
		return found
	}
	if allExplore && distinct > 1 {
		return lucide.Layers()
	}
	return lucide.Wrench()
}

func turnHeaderDividerColor(p palette) ui.Color {
	if p.Spring && !p.Dark {
		return ui.Hex("#E5E0D3").Alpha(0.82)
	}
	if p.Dark {
		return p.Border.Alpha(0.62)
	}
	return p.Border.Alpha(0.68)
}

func renderTurnHeaderDivider(c *ui.Context, p palette) {
	ui.Box(c).FillWidth().Height(1).Margin(5, 0, 0, 0).Background(turnHeaderDividerColor(p))
}

// v1LiveTurnHeader renders the calm top turn header ("已工作 N 秒") with a crisp full-width
// 1px divider line directly beneath it, matching settled v1TurnSummary in exact 32px geometry
// so the divider line stays anchored from live execution through settle with zero vertical jump.
func (s *desktop) v1LiveTurnHeader(c *ui.Context, p palette, t domain.Thread, row timelineRow) {
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	live := row.isLive
	dur := row.duration
	if live {
		if run, ok := s.run(row.runID); ok {
			if el, ok := liveRunElapsed(c, run); ok {
				dur = el
			}
		} else if !row.startedAt.IsZero() {
			el := c.Now().Sub(row.startedAt)
			if el < 0 {
				el = 0
			}
			dur = el
			c.After(time.Second)
		}
	}
	var lbl string
	if zh {
		lbl = "已工作 " + formatWorkDuration(dur, true, live)
	} else if live {
		lbl = "Working for " + formatWorkDuration(dur, false, true)
	} else {
		lbl = "Worked for " + formatWorkDuration(dur, false, false)
	}

	ui.Column(c.Key(row.key + "/wrap")).FillWidth().Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
				AlignItems(ui.Center).Justify(ui.Start).Children(func() {
				ui.Box(c.Key(row.key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					runtimeLogo(c, t.Runtime, 13.5)
				})
				liveText(c, row.key+"/live-lbl", lbl, live, reduceMotion).
					FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
			})
			ui.Spacer(c)
		})
		renderTurnHeaderDivider(c, p)
	})
}

// v1TurnSummary renders a flat horizontal disclosure header for completed, interrupted,
// failed, or interleaved tool/thought segment bars. Top-level settled turn headers keep
// label + chevron grouped on the left with a full-width 1px divider directly underneath.
func (s *desktop) v1TurnSummary(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	zh := s.isZH()
	runState := s.runStateFor(row.runID)
	stats := row.traceStats
	open := v.expanded[row.key]
	expandable := len(row.folded) > 0
	showTurnDivider := !row.isSegment && !s.isRunActiveState(row.runID)
	subItems, subs := s.subagentsForWorkRow(v.history, t.Runtime, row)

	leadLbl := s.workHeaderLabel(row.duration, false)
	titleCol := p.TextMuted
	segHint := ""
	showStepMeta := stats.Steps > 0
	if row.isSegment {
		segHint = s.segmentPreviewHint(row.folded)
		switch {
		case stats.Steps > 0 && stats.ThoughtCount > 0:
			if zh {
				leadLbl = fmt.Sprintf("思考并调用了 %d 个工具", stats.Steps)
			} else if stats.Steps == 1 {
				leadLbl = "Thought · 1 tool"
			} else {
				leadLbl = fmt.Sprintf("Thought · %d tools", stats.Steps)
			}
			showStepMeta = false
		case stats.Steps > 0:
			if zh {
				leadLbl = fmt.Sprintf("调用了 %d 个工具", stats.Steps)
			} else if stats.Steps == 1 {
				leadLbl = "1 tool call"
			} else {
				leadLbl = fmt.Sprintf("%d tool calls", stats.Steps)
			}
			showStepMeta = false
		case stats.ThoughtCount > 0:
			if row.duration >= time.Second {
				if zh {
					leadLbl = "思考了 " + formatWorkDuration(row.duration, true, false)
				} else {
					leadLbl = "Thought for " + formatWorkDuration(row.duration, false, false)
				}
			} else if zh {
				leadLbl = "已思考"
			} else {
				leadLbl = "Thought"
			}
		}
	} else if runState == domain.Failed {
		if zh {
			if row.duration > 0 {
				leadLbl = "运行失败 " + formatWorkDuration(row.duration, zh, false)
			} else {
				leadLbl = "运行失败"
			}
		} else {
			leadLbl = "Run failed"
		}
		titleCol = p.FailAccent
	} else if runState == domain.Interrupted {
		if zh {
			if row.duration > 0 {
				leadLbl = "已中断 " + formatWorkDuration(row.duration, zh, false)
			} else {
				leadLbl = "已中断"
			}
		} else {
			leadLbl = "Interrupted"
		}
		titleCol = p.TextMuted
	}

	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	renderRow := func(headerRow ui.Element) {
		headerRow.Children(func() {
			metaSep := func() {
				ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Shrink(0)
			}
			metaItem := func(icon *ui.SVG, text string, fg ui.Color) {
				metaSep()
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					if icon != nil {
						ui.Icon(c, icon).Size(11.5, 11.5).FontSize(11.5).TextColor(fg).Shrink(0)
					}
					ui.Text(c, text).FontSize(11.5).FontWeight(500).FontFeatures("tnum").TextColor(fg).SingleLine()
				})
			}

			icTr := traceIconCrossfadeTransition(p, reduceMotion)

			renderContents := func(prog float32) {
				// Shared ic-slot & live-lbl keys with v1LiveWorkBar so a live tool segment morphs
				// smoothly in place (190ms icon crossfade + 280ms shimmer ease-out + verb crossfade)
				// instead of remounting and flashing when its command finishes.
				ui.Box(c.Key(row.key+"/ic-slot")).Size(20, 20).Center().Shrink(0).Children(func() {
					ui.Box(c.Key(row.key+"/ic-done")).Size(20, 20).Center().Transition(icTr).Children(func() {
						if row.isSegment {
							if stats.Steps == 0 && stats.ThoughtCount > 0 {
								ui.Icon(c, lucide.Sparkles()).Size(12.5, 12.5).FontSize(12.5).TextColor(reasoningNarrationIcon(p)).Shrink(0)
							} else {
								ui.Icon(c, s.segmentLeadIcon(row.folded)).Size(12.5, 12.5).FontSize(12.5).TextColor(p.IconMuted).Shrink(0)
							}
						} else {
							runtimeLogo(c, t.Runtime, 13.5)
						}
					})
				})

				lblEl := liveText(c, row.key+"/live-lbl", leadLbl, false, reduceMotion).
					FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(titleCol).SingleLine().Shrink(0)
				if !reduceMotion {
					lblEl.ContentTransition(traceTextMorph(false, false))
				}

				if showStepMeta {
					stepTxt := fmt.Sprintf("%d 步", stats.Steps)
					if !zh {
						stepTxt = fmt.Sprintf("%d steps", stats.Steps)
					}
					metaItem(nil, stepTxt, p.TextSubtle)
				}

				if row.isSegment && stats.Steps > 0 && row.duration >= 2*time.Second {
					metaItem(nil, formatWorkDuration(row.duration, zh, false), p.TextSubtle)
				}

				if row.isSegment {
					if stats.EditCalls > 0 {
						lbl := fmt.Sprintf("编辑了 %d 次", stats.EditCalls)
						if !zh {
							if stats.EditCalls == 1 {
								lbl = "1 edit"
							} else {
								lbl = fmt.Sprintf("%d edits", stats.EditCalls)
							}
						}
						metaItem(nil, lbl, p.TextSubtle)
					}
				} else if stats.EditedFiles > 0 {
					lbl := fmt.Sprintf("编辑 %d 个文件", stats.EditedFiles)
					if !zh {
						lbl = fmt.Sprintf("Edited %d files", stats.EditedFiles)
					}
					metaItem(nil, lbl, p.TextSubtle)
				} else if stats.EditCalls > 0 {
					lbl := fmt.Sprintf("编辑了 %d 次", stats.EditCalls)
					if !zh {
						if stats.EditCalls == 1 {
							lbl = "1 edit"
						} else {
							lbl = fmt.Sprintf("%d edits", stats.EditCalls)
						}
					}
					metaItem(nil, lbl, p.TextSubtle)
				}
				if stats.RealFailures > 0 {
					if stats.FailuresFixed {
						lbl := fmt.Sprintf("%d 次失败 · 已修复", stats.RealFailures)
						if !zh {
							lbl = fmt.Sprintf("%d failed · fixed", stats.RealFailures)
						}
						metaItem(lucide.RotateCw(), lbl, p.TextSubtle)
					} else {
						lbl := fmt.Sprintf("%d 次失败", stats.RealFailures)
						if !zh {
							lbl = fmt.Sprintf("%d failed", stats.RealFailures)
						}
						metaItem(lucide.X(), lbl, p.FailAccent)
					}
				}
				if stats.Subagents > 0 && len(subItems) == 0 {
					lbl := fmt.Sprintf("%d 个子智能体", stats.Subagents)
					if stats.SubagentFailed > 0 {
						lbl = fmt.Sprintf("子智能体 %d 个 · %d 失败", stats.Subagents, stats.SubagentFailed)
					} else if !zh {
						lbl = fmt.Sprintf("%d subagents", stats.Subagents)
					}
					fg := subagentPanelAccent(p)
					if stats.SubagentFailed > 0 {
						fg = p.FailAccent
					}
					metaItem(nil, lbl, fg)
				}
				if !row.isSegment && stats.ThoughtCount > 0 && stats.Steps == 0 {
					s.thoughtCountChip(c, p, t.Runtime, row.key+"/thoughts", stats.ThoughtCount)
				}

				if !open && segHint != "" {
					metaSep()
					subEl := ui.Text(c.Key(row.key+"/live-sub"), segHint).FontSize(11.5).TextColor(p.TextSubtle).
						SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
					if !reduceMotion {
						subEl.ContentTransition(traceTextMorph(false, false))
					}
				}

				if expandable {
					ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			}

			if expandable {
				bar := ui.ButtonBase(c.Key(row.key+"/toggle")).Expanded(open).
					Shrink(1).MinWidth(0).Height(26).Padding(0, 8, 0, 2).Gap(6).Radius(7).
					AlignItems(ui.Center).Justify(ui.Start).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					OnClick(func() {
						v.toggleTimelineDetails(row.key)
					})
				if bar.Hovered() {
					bar.Background(p.SurfaceHover.Alpha(0.55))
				}
				prog := bar.Animate("fold", boolToF32(open), 220*time.Millisecond)
				bar.Children(func() { renderContents(prog) })
			} else {
				ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
					AlignItems(ui.Center).Justify(ui.Start).
					Children(func() { renderContents(0) })
			}

			ui.Spacer(c)

			s.turnSubagentsChip(c, p, row.key, subItems, subs)
			s.turnHooks(c, p, row.key, row.hooks, false)
			s.turnWarnings(c, p, row.key, row.warnings)
		})
	}

	if showTurnDivider {
		ui.Column(c.Key(row.key + "/wrap")).FillWidth().Children(func() {
			renderRow(ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6))
			renderTurnHeaderDivider(c, p)
		})
		return
	}

	appearK := s.liveSegmentAppearProgress(c, v, row, reduceMotion)
	appearBox := ui.Box(c.Key(row.key + "/appear")).FillWidth()
	if appearK < 0.999 && !open {
		appearBox.ClipY().Height(26 * appearK).Opacity(appearK)
	}
	appearBox.Children(func() {
		wrap := ui.Row(c.Key(row.key + "/wrap")).FillWidth().AlignItems(ui.Center).Gap(6)
		if row.isSegment {
			wrap.Transition(traceCollapseTransition(p, reduceMotion))
		}
		if appearK < 0.999 && !open {
			wrap.Translate(0, (1-appearK)*-5)
		}
		renderRow(wrap)
	})
}

// v1InterruptedBar renders a single unified bar for an interrupted turn matching the
// turn-header grammar (label + chevron on left, chips/Continue on right, 1px divider below).
func (s *desktop) v1InterruptedBar(c *ui.Context, p palette, t domain.Thread, v *sessionView, row timelineRow) {
	zh := s.isZH()
	st := row.traceStats
	open := v.expanded[row.key]
	expandable := len(row.folded) > 0
	subItems, subs := s.subagentsForWorkRow(v.history, t.Runtime, row)

	leadLbl := s.tr("Interrupted")
	if row.duration > 0 {
		leadLbl = fmt.Sprintf("%s %s", leadLbl, formatWorkDuration(row.duration, zh, false))
	}

	var noteParts []string
	// The runtime's own confirmation ("已中断当前回合", "Codex confirmed interruption.")
	// only repeats the lead label, so it is dropped rather than shown twice in one line.
	if detail := strings.TrimRight(strings.TrimSpace(s.tr(strings.TrimSpace(row.entry.Text))), "。."); detail != "" && !isRedundantInterruptNote(detail, s.tr("Interrupted")) {
		noteParts = append(noteParts, detail)
	}
	if st.Steps > 0 {
		if zh {
			noteParts = append(noteParts, fmt.Sprintf("已完成 %d 步", st.Steps))
		} else {
			noteParts = append(noteParts, fmt.Sprintf("%d steps completed", st.Steps))
		}
	}
	if st.EditedFiles > 0 {
		if zh {
			noteParts = append(noteParts, "已完成的改动保留在工作区")
		} else {
			noteParts = append(noteParts, "completed edits preserved in worktree")
		}
	}
	note := strings.Join(noteParts, " · ")
	if note == "" && !expandable {
		if zh {
			note = "你在执行中途按了 Esc"
		} else {
			note = "Stopped before completion"
		}
	}

	ui.Column(c.Key("v1-intr-bar-" + row.runID)).FillWidth().Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			renderContents := func(prog float32) {
				ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
					runtimeLogo(c, t.Runtime, 13.5)
				})
				ui.Text(c, leadLbl).FontSize(12).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
				if note != "" {
					ui.Text(c, "·").FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Shrink(0)
					ui.Text(c, note).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
				}
				if expandable {
					ui.Icon(c, lucide.ChevronRight()).Size(12, 12).FontSize(12).TextColor(p.TextSubtle).Shrink(0).Rotate(90 * prog)
				}
			}

			if expandable {
				bar := ui.ButtonBase(c.Key(row.key+"/toggle")).Expanded(open).
					Shrink(1).MinWidth(0).Height(26).Padding(0, 8, 0, 2).Gap(6).Radius(7).
					AlignItems(ui.Center).Justify(ui.Start).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					OnClick(func() {
						v.toggleTimelineDetails(row.key)
					})
				if bar.Hovered() {
					bar.Background(p.SurfaceHover.Alpha(0.55))
				}
				prog := bar.Animate("fold", boolToF32(open), 220*time.Millisecond)
				bar.Children(func() { renderContents(prog) })
			} else {
				ui.Row(c.Key(row.key+"/bar")).Shrink(1).MinWidth(0).Height(26).Padding(0, 6, 0, 2).Gap(6).
					AlignItems(ui.Center).Justify(ui.Start).
					Children(func() { renderContents(0) })
			}

			ui.Spacer(c)

			s.turnSubagentsChip(c, p, row.key, subItems, subs)
			s.turnHooks(c, p, row.key, row.hooks, false)
			s.turnWarnings(c, p, row.key, row.warnings)

			if row.showContinue {
				contLbl := s.tr("Continue")
				if zh {
					contLbl = "继续"
				}
				contBtn := ui.ButtonBase(c.Key("v1-intr-cont-"+row.runID)).Label(contLbl).
					Height(24).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition).
					Disabled(!s.connected)
				if contBtn.Hovered() {
					contBtn.Background(p.SurfaceHover)
				}
				contBtn.Children(func() {
					ui.Icon(c, lucide.RotateCw()).Size(11.5, 11.5).FontSize(11.5).TextColor(p.Text).Shrink(0)
					ui.Text(c, contLbl).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine()
				}).OnClick(func() {
					v.draft = contLbl
					s.send(t.ID)
				})
			}
		})
		renderTurnHeaderDivider(c, p)
	})
}

// v1SubagentAvatar renders the 24px/20px/34px V1 subagent avatar:
// running -> particle orb + 0.9s rotating cyan ring; settled -> brand mark + corner status badge (SPEC §5.13).
func v1SubagentAvatar(c *ui.Context, p palette, key, executor string, info subagentInfo, size float32, reduceMotion bool) {
	live := info.IsRunning
	wrap := ui.Box(c.Key(key)).Size(size, size).Center().Shrink(0)
	if live {
		var angle float64
		if !reduceMotion {
			angle = float64(wrap.Loop("sav-ring", 900*time.Millisecond, ui.Linear)) * 2 * math.Pi
		}
		wrap.DrawOver(func(pt *ui.Painter, r ui.Rect) {
			cx := r.X + r.W*0.5
			cy := r.Y + r.H*0.5
			rad := min(r.W, r.H)*0.5 - 1.1
			pt.Stroke(ui.Rect{X: cx - rad, Y: cy - rad, W: rad * 2, H: rad * 2}, p.RunAccent.Alpha(0.20), rad, 1.4)
			const segs = 16
			pts := make([][2]float32, segs+1)
			startA := angle - math.Pi*0.5
			for i := 0; i <= segs; i++ {
				a := startA + (math.Pi*0.55)*float64(i)/float64(segs)
				pts[i] = [2]float32{cx + float32(math.Cos(a))*rad, cy + float32(math.Sin(a))*rad}
			}
			pt.StrokePolyline(pts, 1.6, p.RunAccent)
		})
	}

	wrap.Children(func() {
		coreSz := max(14, size-4)
		if live {
			ui.Box(c).Size(coreSz, coreSz).Radius(coreSz * 0.5).Center().Children(func() {
				runtimeLogo(c, executor, coreSz*0.68)
			})
			return
		}
		ui.Box(c).Size(coreSz, coreSz).Radius(coreSz*0.30).Center().
			Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
			runtimeLogo(c, executor, coreSz*0.66)
		})

		// Corner status badge (✓ / × / ⊘)
		badgeSz := max(9, size*0.42)
		var bgCol ui.Color
		var ic *ui.SVG
		switch {
		case info.IsError:
			bgCol = p.FailAccent
			ic = lucide.X()
		case info.IsInterrupted:
			bgCol = p.TextSubtle
			ic = lucide.Ban()
		default:
			bgCol = p.OkText
			ic = lucide.Check()
		}
		ui.Box(c).Absolute().Bottom(-1).Right(-1).Size(badgeSz, badgeSz).Radius(badgeSz*0.5).Center().
			Background(bgCol).Border(1, p.PanelOpaque).Children(func() {
			ui.Icon(c, ic).Size(badgeSz*0.65, badgeSz*0.65).FontSize(badgeSz * 0.65).TextColor(ui.Hex("#FFFFFF")).Shrink(0)
		})
	})
}

// isRedundantInterruptNote reports whether a runtime's interruption detail only restates
// the "已中断" / "Interrupted" lead label of the interrupted bar.
func isRedundantInterruptNote(detail, lead string) bool {
	d := strings.ToLower(strings.TrimSpace(detail))
	if d == "" {
		return true
	}
	if l := strings.ToLower(strings.TrimSpace(lead)); l != "" && d == l {
		return true
	}
	if strings.Contains(d, "中断") || strings.Contains(d, "interrupt") {
		// Keep genuinely informative notes (e.g. a reason after the verb) when they are long.
		return len([]rune(d)) <= 32
	}
	return false
}
