package cua

import (
	"fmt"
	"io"
	"regexp"
	"sort"
	"strings"

	"github.com/MoeForge/moego/json"
)

// ShellDesktopInputDenialCode is the canonical error code returned when an agent
// attempts to synthesize desktop keyboard/mouse input through a shell command.
const ShellDesktopInputDenialCode = "SHELL_DESKTOP_INPUT_NOT_ALLOWED"

// DesktopState describes host OS input/lock conditions checked before CUA writes.
type DesktopState struct {
	IdleSeconds        float64 `json:"idle_seconds"`
	IdleKnown          bool    `json:"idle_known"`
	ScreenLocked       bool    `json:"screen_locked"`
	SecureInputEnabled bool    `json:"secure_input_enabled"`
}

var (
	shellDesktopInputPatterns = []*regexp.Regexp{
		regexp.MustCompile(`(?i)\b(?:System Events|com\.apple\.systemevents)\b[\s\S]*?\b(?:keystroke|key code|key down|key up|click|set\s+(?:the\s+)?value|perform\s+action|set\s+selected|increment|decrement)\b`),
		regexp.MustCompile(`(?i)\bosascript\b[\s\S]*?\b(?:keystroke|key code|key down|key up)\b`),
		regexp.MustCompile(`(?i)(?:^|[\s|&;(` + "`" + `$'"=])(?:\S*/)?cliclick(?:[\s'"]|$)`),
		regexp.MustCompile(`(?i)\bCGEventPost\b|\bCGEventCreate(?:Mouse|Keyboard|ScrollWheel)Event\b|\bCGEvent\s*\(\s*(?:mouseEventSource|keyboardEventSource|scrollWheelEvent2Source)`),
		regexp.MustCompile(`(?i)(?:^|[\s|&;(` + "`" + `$'"=])(?:\S*/)?(?:xdotool|ydotool|xte)\s+(?:key|type|click|mousemove|mousedown|mouseup)\b`),
		regexp.MustCompile(`(?i)\bSendKeys\b|\bSendInput\b|\bmouse_event\b|\bkeybd_event\b`),
		regexp.MustCompile(`(?i)\b(?:pyautogui|pynput|pydirectinput|robotjs|nut-js|autohotkey)\b|@nut-tree\b`),
		regexp.MustCompile(`(?i)(?:^|[\s|&;(` + "`" + `$'"=])(?:\S*/)?(?:wtype|dotoolc?|xvkbd|nircmdc?)(?:\.exe)?(?:[\s'"]|$)`),
		// Block cua-driver subcommands other than read-only version/status/health checks.
		regexp.MustCompile(`(?i)(?:^|[\s|&;(` + "`" + `$/'"=])cua-driver(?:\.exe)?\s+([a-z-][a-z0-9-]*)`),
	}
	cuaDriverAllowedSubcmds = map[string]bool{
		"--version": true,
		"-v":        true,
		"version":   true,
		"status":    true,
		"health":    true,
		"--help":    true,
		"-h":        true,
		"help":      true,
	}
	readOnlyShellHeads = map[string]bool{
		"rg": true, "grep": true, "egrep": true, "fgrep": true, "zgrep": true,
		"ag": true, "ack": true, "head": true, "tail": true, "less": true, "more": true,
		"bat": true, "wc": true, "nl": true, "cut": true, "sort": true, "uniq": true,
		"diff": true, "jq": true, "ls": true, "stat": true, "file": true, "xxd": true,
		"od": true, "strings": true,
	}
	packageManagerHeads = map[string]bool{
		"pip": true, "pip3": true, "pipx": true, "uv": true,
		"brew": true, "npm": true, "pnpm": true, "yarn": true,
	}
	packageManagerSafeSubcmds = map[string]bool{
		"install": true, "add": true, "i": true, "info": true, "show": true,
		"view": true, "search": true, "list": true, "ls": true, "uninstall": true,
		"remove": true, "outdated": true,
	}
	readOnlyGitSubcmds = map[string]bool{
		"grep": true, "log": true, "show": true, "diff": true, "blame": true, "commit": true, "tag": true,
	}
	shellCommandWrappers = map[string]bool{
		"sudo": true, "command": true, "env": true, "time": true, "nohup": true, "nice": true, "exec": true,
	}
	envAssignRe      = regexp.MustCompile(`^\w+=\S*$`)
	executingFlagsRe = regexp.MustCompile(`^--(?:pre|pre-glob|hostname-bin|pager|ext-diff|textconv|compress-program|exec-path|exec|upload-pack|receive-pack)(?:=|$)`)
	gitConfigFlagRe  = regexp.MustCompile(`^-c(?:$|\S)`)
	sedFlagOnlyRe    = regexp.MustCompile(`^-[nEr]+$`)
	sedRegexStripRe  = regexp.MustCompile(`/(?:\\.|[^/\\])*/`)
	sedSafeScriptRe  = regexp.MustCompile(`^[\s0-9,;$!{}pPdDqQnN=~+\-^]*$`)
	substitutionRe   = regexp.MustCompile(`\$\(([^()]*(?:\([^()]*\)[^()]*)*)\)|` + "`" + `([^` + "`" + `]*)` + "`" + `|[<>]\(([^()]*)\)`)
	lineContinueRe   = regexp.MustCompile(`\\\r?\n`)
)

// IsShellDesktopInputCommand reports whether a shell command string attempts to
// synthesize desktop keyboard/mouse input or bypass Vortex by calling cua-driver CLI directly.
func IsShellDesktopInputCommand(command string) bool {
	if strings.TrimSpace(command) == "" {
		return false
	}
	cleaned := lineContinueRe.ReplaceAllString(command, "")
	var active []string
	for _, seg := range splitShellSegments(cleaned) {
		if isReadOnlyShellSegment(seg) {
			active = append(active, extractSubstitutionBodies(seg)...)
		} else {
			active = append(active, seg)
		}
	}
	if len(active) == 0 {
		return false
	}
	joined := strings.Join(active, " ; ")
	for i, re := range shellDesktopInputPatterns {
		if i == len(shellDesktopInputPatterns)-1 {
			// cua-driver subcommand pattern: allow version/status/health/help
			matches := re.FindAllStringSubmatch(joined, -1)
			for _, m := range matches {
				if len(m) >= 2 && !cuaDriverAllowedSubcmds[strings.ToLower(m[1])] {
					return true
				}
			}
			continue
		}
		if re.MatchString(joined) {
			return true
		}
	}
	return false
}

// ShellDesktopInputDenialReason returns the actionable refusal message shown to the agent.
func ShellDesktopInputDenialReason(computerUseEnabled bool) string {
	if computerUseEnabled {
		return ShellDesktopInputDenialCode + ": desktop keyboard and mouse input goes only through the kephal_computer tools (set_value, type_text, click, press_key, hotkey). Shell-synthesized input (osascript System Events keystroke/click, clipboard paste via keystroke, cliclick, CGEvent scripts, or the cua-driver CLI) is not allowed: it ignores the target window, secure fields, and the user actively using this computer. If kephal_computer refused or could not deliver the input, report that result and stop instead of simulating keys."
	}
	return ShellDesktopInputDenialCode + ": desktop automation is currently disabled in Kephal Settings > Automation, and shell-synthesized desktop keyboard/mouse input (osascript System Events, cliclick, CGEvent, cua-driver CLI, xdotool, SendKeys) is not allowed. Ask the user to enable Computer Automation in Kephal Settings > Automation or perform the UI step themselves."
}

func isReadOnlyShellSegment(seg string) bool {
	trimmed := strings.TrimLeft(strings.TrimSpace(seg), "({\t\r\n ")
	if trimmed == "" {
		return true
	}
	words := strings.Fields(trimmed)
	if len(words) == 0 {
		return false
	}
	idx := 0
	hasEnvAssign := false
	for idx < len(words) && (envAssignRe.MatchString(words[idx]) || shellCommandWrappers[words[idx]]) {
		if envAssignRe.MatchString(words[idx]) {
			hasEnvAssign = true
		}
		idx++
	}
	if hasEnvAssign || idx >= len(words) {
		return false
	}
	head := words[idx]
	if slash := strings.LastIndexByte(head, '/'); slash >= 0 {
		head = head[slash+1:]
	}
	rest := words[idx+1:]
	for _, w := range rest {
		if executingFlagsRe.MatchString(w) {
			return false
		}
		if head == "git" && gitConfigFlagRe.MatchString(w) && w != "-C" {
			return false
		}
	}
	if readOnlyShellHeads[head] {
		return true
	}
	if head == "cat" {
		return !strings.Contains(seg, ">") && !strings.Contains(seg, "<<")
	}
	if head == "sed" {
		sw := shellWords(trimmed)
		if len(sw) > 1 {
			return isPrintOnlySed(sw[1:])
		}
		return false
	}
	if packageManagerHeads[head] {
		for _, w := range rest {
			if !strings.HasPrefix(w, "-") {
				return packageManagerSafeSubcmds[w]
			}
		}
		return false
	}
	if head == "git" {
		for _, w := range rest {
			if !strings.HasPrefix(w, "-") && !strings.Contains(w, "/") {
				return readOnlyGitSubcmds[w]
			}
		}
		return false
	}
	return false
}

func splitShellSegments(s string) []string {
	var out []string
	var cur strings.Builder
	var quote byte
	parenDepth := 0
	inBacktick := false
	flush := func() {
		if strings.TrimSpace(cur.String()) != "" {
			out = append(out, cur.String())
		}
		cur.Reset()
	}
	for i := 0; i < len(s); i++ {
		ch := s[i]
		var next byte
		if i+1 < len(s) {
			next = s[i+1]
		}
		if ch == '\\' && quote != '\'' {
			cur.WriteByte(ch)
			if i+1 < len(s) {
				cur.WriteByte(next)
				i++
			}
			continue
		}
		if quote != 0 {
			if ch == quote {
				quote = 0
			} else if quote == '"' && ch == '$' && next == '(' {
				parenDepth++
				cur.WriteString("$(")
				i++
				continue
			} else if quote == '"' && ch == ')' && parenDepth > 0 {
				parenDepth--
			}
			cur.WriteByte(ch)
			continue
		}
		if ch == '\'' || ch == '"' {
			quote = ch
			cur.WriteByte(ch)
			continue
		}
		if ch == '`' {
			inBacktick = !inBacktick
			cur.WriteByte(ch)
			continue
		}
		if ch == '(' || (ch == '$' && next == '(') {
			parenDepth++
			if ch == '$' {
				cur.WriteString("$(")
				i++
			} else {
				cur.WriteByte(ch)
			}
			continue
		}
		if ch == ')' && parenDepth > 0 {
			parenDepth--
			cur.WriteByte(ch)
			continue
		}
		if parenDepth == 0 && !inBacktick && (ch == ';' || ch == '|' || ch == '&' || ch == '\n') {
			if (ch == '|' || ch == '&') && next == ch {
				i++
			}
			flush()
			continue
		}
		cur.WriteByte(ch)
	}
	flush()
	return out
}

func shellWords(s string) []string {
	var words []string
	var cur strings.Builder
	var quote byte
	inWord := false
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if ch == '\\' && quote != '\'' {
			if i+1 < len(s) {
				cur.WriteByte(s[i+1])
				i++
			}
			inWord = true
			continue
		}
		if quote != 0 {
			if ch == quote {
				quote = 0
			} else {
				cur.WriteByte(ch)
			}
			continue
		}
		if ch == '\'' || ch == '"' {
			quote = ch
			inWord = true
			continue
		}
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			if inWord {
				words = append(words, cur.String())
				cur.Reset()
				inWord = false
			}
			continue
		}
		cur.WriteByte(ch)
		inWord = true
	}
	if inWord {
		words = append(words, cur.String())
	}
	return words
}

func isPrintOnlySed(args []string) bool {
	var flags []string
	var pos []string
	for _, a := range args {
		if strings.HasPrefix(a, "-") && len(a) > 1 {
			flags = append(flags, a)
		} else {
			pos = append(pos, a)
		}
	}
	if len(flags) == 0 {
		return false
	}
	hasN := false
	for _, f := range flags {
		if !sedFlagOnlyRe.MatchString(f) {
			return false
		}
		if strings.ContainsRune(f, 'n') {
			hasN = true
		}
	}
	if !hasN || len(pos) == 0 {
		return false
	}
	stripped := sedRegexStripRe.ReplaceAllString(pos[0], "")
	return sedSafeScriptRe.MatchString(stripped)
}

func extractSubstitutionBodies(s string) []string {
	var bodies []string
	for _, m := range substitutionRe.FindAllStringSubmatch(s, -1) {
		for i := 1; i < len(m); i++ {
			if m[i] != "" {
				bodies = append(bodies, m[i])
				break
			}
		}
	}
	if len(bodies) == 0 && (strings.Contains(s, "$(") || strings.Contains(s, "`") || strings.Contains(s, "<(") || strings.Contains(s, ">(")) {
		bodies = append(bodies, s)
	}
	return bodies
}

// --- Session-level Hotkey Blocklist ---

var hotkeyAliases = map[string]string{
	"command": "cmd",
	"meta":    "cmd",
	"super":   "win",
	"windows": "win",
	"control": "ctrl",
	"option":  "alt",
	"opt":     "alt",
	"del":     "delete",
	"escape":  "esc",
}

var sessionHotkeyBlocklist = func() map[string]bool {
	raw := [][]string{
		{"cmd", "ctrl", "q"},
		{"cmd", "shift", "q"},
		{"alt", "cmd", "shift", "q"},
		{"alt", "cmd", "eject"},
		{"alt", "cmd", "power"},
		{"ctrl", "shift", "eject"},
		{"ctrl", "shift", "power"},
		{"ctrl", "cmd", "eject"},
		{"ctrl", "cmd", "power"},
		{"alt", "ctrl", "cmd", "eject"},
		{"alt", "ctrl", "cmd", "power"},
		{"ctrl", "eject"},
		{"ctrl", "power"},
		{"win", "l"},
		{"ctrl", "alt", "delete"},
	}
	m := make(map[string]bool, len(raw))
	for _, chord := range raw {
		m[NormalizeHotkeyChord(chord)] = true
	}
	return m
}()

// NormalizeHotkeyChord canonicalizes a list of key tokens into a sorted "+" chord.
func NormalizeHotkeyChord(keys []string) string {
	seen := make(map[string]struct{}, len(keys))
	out := make([]string, 0, len(keys))
	for _, raw := range keys {
		for _, part := range strings.Split(raw, "+") {
			tok := strings.ToLower(strings.TrimSpace(part))
			if tok == "" {
				continue
			}
			if alias, ok := hotkeyAliases[tok]; ok {
				tok = alias
			}
			if _, dup := seen[tok]; dup {
				continue
			}
			seen[tok] = struct{}{}
			out = append(out, tok)
		}
	}
	sort.Strings(out)
	return strings.Join(out, "+")
}

// BlockedSessionHotkey returns the normalized chord if a hotkey/press_key call
// would lock the screen, log out, sleep, or reboot the machine.
func BlockedSessionHotkey(toolName string, args map[string]any) (string, bool) {
	var keys []string
	switch toolName {
	case "hotkey":
		keys = stringSliceArg(args["keys"])
	case "press_key":
		k, _ := args["key"].(string)
		if strings.TrimSpace(k) == "" {
			return "", false
		}
		keys = append(keys, stringSliceArg(args["modifiers"])...)
		keys = append(keys, k)
	default:
		return "", false
	}
	if len(keys) == 0 {
		return "", false
	}
	chord := NormalizeHotkeyChord(keys)
	if sessionHotkeyBlocklist[chord] {
		return chord, true
	}
	return "", false
}

func stringSliceArg(v any) []string {
	switch s := v.(type) {
	case []string:
		return s
	case []any:
		out := make([]string, 0, len(s))
		for _, item := range s {
			str, ok := item.(string)
			if !ok {
				return nil
			}
			out = append(out, str)
		}
		return out
	default:
		return nil
	}
}

// --- PreToolUse Hook Runner for `vortex guard-desktop-input` ---

// RunShellGuardHook evaluates a PreToolUse hook payload from stdin across Claude,
// Codex, and AGY, returning exit code and writing runtime-appropriate output.
func RunShellGuardHook(runtimeName string, computerUseEnabled bool, stdin io.Reader, stdout, stderr io.Writer) int {
	raw, _ := io.ReadAll(io.LimitReader(stdin, 1<<20))
	cmdText := extractShellCommandFromHookPayload(raw)
	blocked := IsShellDesktopInputCommand(cmdText)

	rt := strings.ToLower(strings.TrimSpace(runtimeName))
	if !blocked {
		if rt == "agy" {
			_, _ = io.WriteString(stdout, `{"decision":"allow"}`+"\n")
		}
		return 0
	}

	reason := ShellDesktopInputDenialReason(computerUseEnabled)
	switch rt {
	case "agy":
		resp, _ := json.Marshal(map[string]any{
			"decision": "deny",
			"reason":   reason,
		})
		_, _ = stdout.Write(append(resp, '\n'))
		return 0
	default:
		// Claude Code & Codex: exit 2 blocks PreToolUse and feeds stderr back to the model.
		_, _ = fmt.Fprintln(stderr, reason)
		return 2
	}
}

func extractShellCommandFromHookPayload(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return ""
	}
	// Check common PreToolUse shapes across Claude Code, Codex, and AGY:
	// 1. Claude / Codex: {"tool_name":"Bash","tool_input":{"command":"..."}}
	// 2. AGY: {"toolCall":{"name":"run_command","args":{"CommandLine":"..."}}} or {"tool_input":{"CommandLine":"..."}}
	// 3. Nested input / arguments / command fields
	var candidates []map[string]any
	for _, key := range []string{"tool_input", "toolInput", "input", "arguments", "args"} {
		if m, ok := obj[key].(map[string]any); ok {
			candidates = append(candidates, m)
		}
	}
	if tc, ok := obj["toolCall"].(map[string]any); ok {
		candidates = append(candidates, tc)
		for _, key := range []string{"args", "arguments", "input", "tool_input"} {
			if m, ok := tc[key].(map[string]any); ok {
				candidates = append(candidates, m)
			}
		}
	}
	candidates = append(candidates, obj)

	for _, m := range candidates {
		for _, field := range []string{"command", "CommandLine", "cmd", "script", "shell_command"} {
			if s, ok := m[field].(string); ok && strings.TrimSpace(s) != "" {
				return s
			}
		}
	}
	return ""
}
