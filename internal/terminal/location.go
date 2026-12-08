package terminal

import (
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const maxSSHStackDepth = 8

var (
	localHostOnce  sync.Once
	localHostFull  string
	localHostShort string
)

func localHostNames() (full, short string) {
	localHostOnce.Do(func() {
		if h, err := os.Hostname(); err == nil {
			h = strings.ToLower(strings.TrimSpace(h))
			localHostFull = h
			if dot := strings.IndexByte(h, '.'); dot > 0 {
				localHostShort = h[:dot]
			} else {
				localHostShort = h
			}
		}
	})
	return localHostFull, localHostShort
}

func isGenericHostname(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	switch h {
	case "", "localhost", "localhost.localdomain", "127.0.0.1", "::1", "bogon":
		return true
	default:
		return false
	}
}

// isLocalHost reports whether host refers to the local machine (for OSC 7 and prompts).
func isLocalHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if h == "" || h == "localhost" || h == "localhost.localdomain" || h == "127.0.0.1" || h == "::1" {
		return true
	}
	full, short := localHostNames()
	if full != "" && h == full {
		return true
	}
	if short != "" && h == short {
		return true
	}
	if dot := strings.IndexByte(h, '.'); dot > 0 && short != "" && h[:dot] == short {
		// e.g. "MacBook-Pro.local" vs "MacBook-Pro.lan" on the same host.
		if strings.HasSuffix(h, ".local") || (full != "" && strings.HasSuffix(full, ".local")) {
			return true
		}
	}
	return false
}

// isActualLocalMachineHost reports whether host matches the non-generic OS hostname
// of this machine (excluding generic "localhost" which remote containers may also use).
func isActualLocalMachineHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if isGenericHostname(h) {
		return false
	}
	return isLocalHost(h)
}

type sshHop struct {
	target        string
	promptUser    string
	promptHost    string
	promptDir     string
	remoteCwdHost string
	remoteCwdPath string
	oscTitle      string
}

type locationTracker struct {
	cwd            string
	osc7Seen       bool
	titleSetInSSH  bool
	sshStack       []sshHop
	fgSSH          string
	remoteUser     string
	remoteHost     string
	remoteDir      string
	remoteCwdHost  string
	remoteCwdPath  string
	lastSubmitAt   time.Time
	probeRequested bool
}

// PaneLocationSnapshot captures a pane's live OSC title, local CWD, and active
// remote location metadata for tab/sidebar display.
type PaneLocationSnapshot struct {
	Title        string
	Cwd          string
	Location     string
	RemoteTarget string
}

func (t *locationTracker) initCwd(dir string) {
	if clean := cleanLocalPath(dir); clean != "" {
		t.cwd = clean
	}
}

func (t *locationTracker) noteUserSubmit() {
	t.lastSubmitAt = time.Now()
}

func (t *locationTracker) userSubmittedRecently() bool {
	return !t.lastSubmitAt.IsZero() && time.Since(t.lastSubmitAt) <= 5*time.Second
}

func (t *locationTracker) consumeProbeNeeded() bool {
	if !t.probeRequested {
		return false
	}
	t.probeRequested = false
	return true
}

func (t *locationTracker) inRemoteSession() bool {
	return len(t.sshStack) > 0 || t.fgSSH != "" || t.remoteHost != "" || t.remoteCwdHost != ""
}

func (t *locationTracker) clearRemote(s *screen) {
	t.sshStack = nil
	t.fgSSH = ""
	t.remoteUser = ""
	t.remoteHost = ""
	t.remoteDir = ""
	t.remoteCwdHost = ""
	t.remoteCwdPath = ""
	if t.titleSetInSSH && s != nil {
		s.title = ""
		t.titleSetInSSH = false
	}
}

func (t *locationTracker) pushSSHHop(s *screen, target string) {
	target = strings.TrimSpace(target)
	if target == "" {
		return
	}
	// If we already observed a remote prompt without an sshStack entry (e.g. entered
	// via a jump script or alias), preserve that parent host as the base hop so
	// exiting the nested hop restores it cleanly.
	if len(t.sshStack) == 0 && t.remoteHost != "" {
		parentTitle := ""
		if s != nil && t.titleSetInSSH {
			parentTitle = s.title
		}
		t.sshStack = append(t.sshStack, sshHop{
			target:        t.fgSSH,
			promptUser:    t.remoteUser,
			promptHost:    t.remoteHost,
			promptDir:     t.remoteDir,
			remoteCwdHost: t.remoteCwdHost,
			remoteCwdPath: t.remoteCwdPath,
			oscTitle:      parentTitle,
		})
	} else if len(t.sshStack) > 0 && s != nil && t.titleSetInSSH && s.title != "" {
		t.sshStack[len(t.sshStack)-1].oscTitle = s.title
	}
	if len(t.sshStack) >= maxSSHStackDepth {
		copy(t.sshStack, t.sshStack[1:])
		t.sshStack = t.sshStack[:maxSSHStackDepth-1]
	}
	t.sshStack = append(t.sshStack, sshHop{target: target})
	t.remoteUser, t.remoteHost, t.remoteDir = "", "", ""
	t.remoteCwdHost, t.remoteCwdPath = "", ""
	if s != nil && t.titleSetInSSH {
		// Clear the parent host's OSC title until the new hop sets its own.
		s.title = ""
	}
	t.probeRequested = true
}

func (t *locationTracker) popSSHHop(s *screen, closedHost string) {
	t.probeRequested = true
	if len(t.sshStack) == 0 {
		t.clearRemote(s)
		return
	}
	closedNorm := strings.ToLower(strings.TrimSpace(closedHost))
	popIdx := len(t.sshStack) - 1
	if closedNorm != "" {
		for i := len(t.sshStack) - 1; i >= 0; i-- {
			if hopMatchesClosedHost(t.sshStack[i], closedNorm) {
				popIdx = i
				break
			}
		}
	}
	t.sshStack = t.sshStack[:popIdx]
	if len(t.sshStack) == 0 {
		t.clearRemote(s)
		return
	}
	parent := t.sshStack[len(t.sshStack)-1]
	t.remoteUser = parent.promptUser
	t.remoteHost = parent.promptHost
	t.remoteDir = parent.promptDir
	t.remoteCwdHost = parent.remoteCwdHost
	t.remoteCwdPath = parent.remoteCwdPath
	if s != nil && t.titleSetInSSH {
		s.title = parent.oscTitle
	}
}

func hopMatchesClosedHost(h sshHop, closedNorm string) bool {
	if closedNorm == "" {
		return false
	}
	targetHost := strings.ToLower(stripUserFromTarget(h.target))
	if targetHost != "" && (targetHost == closedNorm || strings.HasPrefix(targetHost, closedNorm+":")) {
		return true
	}
	if h.promptHost != "" && strings.EqualFold(h.promptHost, closedNorm) {
		return true
	}
	return false
}

func stripUserFromTarget(target string) string {
	if at := strings.LastIndexByte(target, '@'); at >= 0 && at+1 < len(target) {
		return target[at+1:]
	}
	return target
}

func (s *screen) handleOSCTitle(value string) {
	s.title = value
	if s.loc.inRemoteSession() {
		s.loc.titleSetInSSH = true
		if len(s.loc.sshStack) > 0 {
			s.loc.sshStack[len(s.loc.sshStack)-1].oscTitle = value
		}
		return
	}
	if user, host, dir, ok := parseRemoteTitle(value); ok && !isLocalHost(host) {
		s.loc.titleSetInSSH = true
		s.loc.remoteUser = user
		s.loc.remoteHost = host
		s.loc.remoteDir = dir
		return
	}
	s.loc.titleSetInSSH = false
}

func (s *screen) handleOSC7(value string) {
	host, path, ok := parseOSC7URI(value)
	if !ok {
		return
	}
	if isLocalHost(host) {
		s.loc.cwd = path
		s.loc.osc7Seen = true
		if len(s.loc.sshStack) == 0 || isActualLocalMachineHost(host) {
			s.loc.clearRemote(s)
		}
		return
	}
	s.loc.remoteCwdHost = host
	s.loc.remoteCwdPath = path
	if len(s.loc.sshStack) > 0 {
		top := &s.loc.sshStack[len(s.loc.sshStack)-1]
		top.remoteCwdHost = host
		top.remoteCwdPath = path
	}
}

// observeCompletedLine inspects a main-buffer line right before a line feed.
// A fast zero-allocation pre-check skips ordinary output lines.
func (s *screen) observeCompletedLine(l *line) {
	if l == nil || l.used == 0 || s.altActive {
		return
	}
	if !lineMayCarryLocationEvent(l) {
		return
	}
	text := linePlainText(l)
	if text == "" {
		return
	}
	if closedHost, ok := parseSSHDisconnect(text); ok {
		s.loc.popSSHHop(s, closedHost)
		return
	}
	if s.loc.inRemoteSession() {
		trimmed := strings.TrimSpace(text)
		if trimmed == "logout" || trimmed == "登出" {
			s.loc.probeRequested = true
		}
	}
	if user, host, dir, cmd, ok := parseShellPrompt(text); ok {
		s.applyObservedPrompt(user, host, dir)
		if cmd != "" {
			if target, isSSH := parseSSHCommand(cmd); isSSH {
				s.loc.pushSSHHop(s, target)
			} else if s.loc.inRemoteSession() && (cmd == "exit" || cmd == "logout" || strings.HasPrefix(cmd, "exit ")) {
				s.loc.probeRequested = true
			}
		}
		return
	}
	// Support custom/oh-my-zsh prompts that omit user@host when the user just pressed Enter.
	if s.loc.userSubmittedRecently() {
		if cmd, ok := extractCommandAfterGenericPrompt(text); ok {
			if target, isSSH := parseSSHCommand(cmd); isSSH {
				s.loc.pushSSHHop(s, target)
			}
		}
	}
}

// observeCursorLine inspects the main-buffer cursor line once per PTY read chunk
// to recognize active remote or local shell prompts.
func (s *screen) observeCursorLine(l *line) {
	if l == nil || l.used == 0 || s.altActive {
		return
	}
	if !lineContainsByte(l, '@') {
		return
	}
	text := linePlainText(l)
	if text == "" {
		return
	}
	user, host, dir, _, ok := parseShellPrompt(text)
	if !ok {
		return
	}
	s.applyObservedPrompt(user, host, dir)
}

func (s *screen) applyObservedPrompt(user, host, dir string) {
	if isActualLocalMachineHost(host) {
		s.loc.clearRemote(s)
		return
	}
	if isGenericHostname(host) {
		// Generic hostnames like "localhost" can appear inside remote containers/VMs;
		// keep the active SSH hop's target address while recording the remote user/dir.
		if len(s.loc.sshStack) > 0 {
			top := &s.loc.sshStack[len(s.loc.sshStack)-1]
			top.promptUser = user
			top.promptHost = host
			top.promptDir = dir
		}
		return
	}
	if isLocalHost(host) {
		if len(s.loc.sshStack) == 0 {
			s.loc.clearRemote(s)
		}
		return
	}
	s.loc.remoteUser = user
	s.loc.remoteHost = host
	s.loc.remoteDir = dir
	if len(s.loc.sshStack) > 0 {
		top := &s.loc.sshStack[len(s.loc.sshStack)-1]
		top.promptUser = user
		top.promptHost = host
		top.promptDir = dir
	}
}

// applyForegroundProbe reconciles OS-level foreground process & CWD probing with
// screen-observed SSH/location state. Returns true when any exported snapshot field changed.
func (s *screen) applyForegroundProbe(fgSSH string, atLocalShell bool, probedCwd string) bool {
	before := s.locationSnapshot()
	fgSSH = strings.TrimSpace(fgSSH)
	probedCwd = cleanLocalPath(probedCwd)

	if atLocalShell {
		s.loc.clearRemote(s)
		if !s.loc.osc7Seen && probedCwd != "" {
			s.loc.cwd = probedCwd
		}
	} else if fgSSH != "" {
		s.loc.fgSSH = fgSSH
		if len(s.loc.sshStack) == 0 {
			s.loc.sshStack = append(s.loc.sshStack, sshHop{
				target:        fgSSH,
				promptUser:    s.loc.remoteUser,
				promptHost:    s.loc.remoteHost,
				promptDir:     s.loc.remoteDir,
				remoteCwdHost: s.loc.remoteCwdHost,
				remoteCwdPath: s.loc.remoteCwdPath,
			})
		} else if s.loc.sshStack[0].target == "" {
			s.loc.sshStack[0].target = fgSSH
		}
	}
	return s.locationSnapshot() != before
}

func (s *screen) locationSnapshot() PaneLocationSnapshot {
	return PaneLocationSnapshot{
		Title:        s.title,
		Cwd:          s.loc.cwd,
		Location:     s.loc.liveLocation(),
		RemoteTarget: s.loc.liveRemoteTarget(),
	}
}

func (t *locationTracker) liveLocation() string {
	if len(t.sshStack) > 0 {
		top := t.sshStack[len(t.sshStack)-1]
		if top.promptHost != "" && !isGenericHostname(top.promptHost) {
			return formatUserHostDir(top.promptUser, top.promptHost, top.promptDir)
		}
		if top.remoteCwdHost != "" && !isGenericHostname(top.remoteCwdHost) {
			return formatUserHostDir(top.promptUser, top.remoteCwdHost, compactRemoteDir(top.remoteCwdPath))
		}
		if top.target != "" {
			if top.promptUser != "" && !strings.Contains(top.target, "@") {
				return top.promptUser + "@" + top.target
			}
			return top.target
		}
	}
	if t.remoteHost != "" && !isGenericHostname(t.remoteHost) {
		return formatUserHostDir(t.remoteUser, t.remoteHost, t.remoteDir)
	}
	if t.remoteCwdHost != "" && !isGenericHostname(t.remoteCwdHost) {
		return formatUserHostDir("", t.remoteCwdHost, compactRemoteDir(t.remoteCwdPath))
	}
	if t.fgSSH != "" {
		return t.fgSSH
	}
	return ""
}

func (t *locationTracker) liveRemoteTarget() string {
	if len(t.sshStack) > 0 {
		if target := strings.TrimSpace(t.sshStack[len(t.sshStack)-1].target); target != "" {
			return target
		}
	}
	return strings.TrimSpace(t.fgSSH)
}

func formatUserHostDir(user, host, dir string) string {
	host = strings.TrimSpace(host)
	if host == "" {
		return ""
	}
	out := host
	if u := strings.TrimSpace(user); u != "" {
		out = u + "@" + host
	}
	if d := strings.TrimSpace(dir); d != "" {
		out += ":" + d
	}
	return out
}

func compactRemoteDir(p string) string {
	p = strings.TrimSpace(p)
	if p == "" || p == "/" || p == "~" {
		return p
	}
	p = strings.TrimRight(p, "/")
	if p == "" {
		return "/"
	}
	return p
}

func lineContainsByte(l *line, want uint32) bool {
	limit := min(l.used, len(l.cells))
	for i := range limit {
		if l.cells[i].ch == want {
			return true
		}
	}
	return false
}

func lineMayCarryLocationEvent(l *line) bool {
	limit := min(l.used, len(l.cells))
	if limit < 4 {
		return false
	}
	first := l.cells[0].ch
	if first == 'C' || first == 'S' || first == 's' || first == '[' || first == '(' {
		return true
	}
	for i := range limit {
		ch := l.cells[i].ch
		if ch == '@' || ch == '$' || ch == '#' || ch == '%' || ch == 0x276f || ch == 0x279c {
			return true
		}
	}
	return false
}

func linePlainText(l *line) string {
	limit := min(l.used, len(l.cells))
	if limit <= 0 {
		return ""
	}
	var b strings.Builder
	b.Grow(limit)
	for i := 0; i < limit; i++ {
		c := l.cells[i]
		if c.span == trailing {
			continue
		}
		if c.ch == 0 {
			b.WriteByte(' ')
			continue
		}
		if c.ch < 0x80 {
			b.WriteByte(byte(c.ch))
			continue
		}
		b.WriteString(l.cellText(c))
	}
	return strings.TrimRight(b.String(), " \t")
}

// parseOSC7URI parses an OSC 7 working directory URI such as
// "file://hostname/Users/alice/project%201" or "file:///tmp/work".
func parseOSC7URI(raw string) (host, path string, ok bool) {
	raw = strings.TrimSpace(raw)
	if len(raw) < 8 || len(raw) > 2048 || !strings.EqualFold(raw[:7], "file://") {
		return "", "", false
	}
	rest := raw[7:]
	slash := strings.IndexByte(rest, '/')
	if slash < 0 {
		return "", "", false
	}
	host = strings.TrimSpace(rest[:slash])
	escapedPath := rest[slash:]
	decoded, err := url.PathUnescape(escapedPath)
	if err != nil || decoded == "" {
		return "", "", false
	}
	if !utf8.ValidString(host) || !utf8.ValidString(decoded) || hasControlChars(host) || hasControlChars(decoded) {
		return "", "", false
	}
	// Windows file:///C:/Users/... -> C:/Users/...
	if len(decoded) >= 3 && decoded[0] == '/' && isASCIIAlpha(decoded[1]) && decoded[2] == ':' {
		decoded = decoded[1:]
	}
	decoded = cleanLocalPath(decoded)
	if decoded == "" {
		return "", "", false
	}
	return host, decoded, true
}

func cleanLocalPath(p string) string {
	p = strings.TrimSpace(p)
	if p == "" {
		return ""
	}
	if len(p) == 1 && (p[0] == '/' || p[0] == '\\') {
		return p
	}
	// Preserve Windows root like "C:/" or "C:\".
	if len(p) == 3 && isASCIIAlpha(p[0]) && p[1] == ':' && (p[2] == '/' || p[2] == '\\') {
		return p
	}
	return strings.TrimRight(p, "/\\")
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func isASCIIAlpha(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

func validPromptUser(u string) bool {
	if len(u) == 0 || len(u) > 32 {
		return false
	}
	for i := 0; i < len(u); i++ {
		c := u[i]
		ok := isASCIIAlpha(c) || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.'
		if !ok {
			return false
		}
		if i == 0 && !isASCIIAlpha(c) && c != '_' {
			return false
		}
	}
	return true
}

func validPromptHost(h string) bool {
	if len(h) == 0 || len(h) > 128 {
		return false
	}
	hasAlphaNum := false
	for i := 0; i < len(h); i++ {
		c := h[i]
		if isASCIIAlpha(c) || (c >= '0' && c <= '9') {
			hasAlphaNum = true
			continue
		}
		if c == '-' || c == '.' || c == '_' {
			continue
		}
		return false
	}
	return hasAlphaNum && h[0] != '-' && h[0] != '.'
}

func parseRemoteTitle(raw string) (user, host, dir string, ok bool) {
	s := strings.TrimSpace(raw)
	if s == "" || strings.Contains(s, "://") {
		return "", "", "", false
	}
	at := strings.IndexByte(s, '@')
	if at <= 0 {
		return "", "", "", false
	}
	user = s[:at]
	if !validPromptUser(user) {
		return "", "", "", false
	}
	rest := s[at+1:]
	col := strings.IndexByte(rest, ':')
	if col <= 0 {
		return "", "", "", false
	}
	host = strings.TrimSpace(rest[:col])
	if !validPromptHost(host) {
		return "", "", "", false
	}
	dir = strings.TrimSpace(rest[col+1:])
	if dir == "" {
		return "", "", "", false
	}
	return user, host, dir, true
}

// parseShellPrompt recognizes standard Unix shell prompts at column 0:
//   - RHEL/CentOS/Rocky/Fedora: "[maintain@shark-26-73 ~]$ [cmd]"
//   - Ubuntu/Debian/bash/zsh:   "ubuntu@ip-10-0-1-5:~/app$ [cmd]"
//   - macOS default zsh:        "viking@MacBook-Pro Akivili % [cmd]"
func parseShellPrompt(line string) (user, host, dir, cmd string, ok bool) {
	s := strings.TrimRight(line, " \t")
	if s == "" || strings.Contains(s, "://") {
		return "", "", "", "", false
	}
	// Optional leading virtualenv/conda prefix: "(venv) "
	if s[0] == '(' {
		if end := strings.IndexByte(s, ')'); end > 1 && end < 40 && end+1 < len(s) && s[end+1] == ' ' {
			if !strings.ContainsAny(s[1:end], " \t@:/") {
				s = strings.TrimLeft(s[end+2:], " ")
			}
		}
	}
	if s == "" {
		return "", "", "", "", false
	}

	// 1. Bracketed prompt: [user@host dir]$ or [user@host:dir]#
	if s[0] == '[' {
		closeIdx := strings.IndexByte(s, ']')
		if closeIdx <= 3 || closeIdx+1 >= len(s) {
			return "", "", "", "", false
		}
		sigil := s[closeIdx+1]
		if sigil != '$' && sigil != '#' && sigil != '%' {
			return "", "", "", "", false
		}
		rest := s[closeIdx+2:]
		if rest != "" && rest[0] != ' ' {
			return "", "", "", "", false
		}
		inside := strings.TrimSpace(s[1:closeIdx])
		at := strings.IndexByte(inside, '@')
		if at <= 0 {
			return "", "", "", "", false
		}
		user = inside[:at]
		if !validPromptUser(user) {
			return "", "", "", "", false
		}
		afterAt := inside[at+1:]
		if sp := strings.IndexByte(afterAt, ' '); sp > 0 {
			host = afterAt[:sp]
			dir = strings.TrimSpace(afterAt[sp+1:])
		} else if col := strings.IndexByte(afterAt, ':'); col > 0 {
			host = afterAt[:col]
			dir = strings.TrimSpace(afterAt[col+1:])
		} else {
			host = afterAt
		}
		if !validPromptHost(host) || hasControlChars(dir) {
			return "", "", "", "", false
		}
		return user, host, dir, strings.TrimSpace(rest), true
	}

	// 2. Unbracketed user@host:dir$ or user@host dir %
	at := strings.IndexByte(s, '@')
	if at <= 0 || at > 32 {
		return "", "", "", "", false
	}
	user = s[:at]
	if !validPromptUser(user) {
		return "", "", "", "", false
	}
	afterAt := s[at+1:]

	// 2a. user@host:dir$ [cmd]
	col := strings.IndexByte(afterAt, ':')
	sp := strings.IndexByte(afterAt, ' ')
	if col > 0 && (sp < 0 || col < sp) {
		host = afterAt[:col]
		if !validPromptHost(host) {
			return "", "", "", "", false
		}
		rest := afterAt[col+1:]
		sigIdx, sigLen := findPromptSigil(rest)
		if sigIdx < 0 {
			return "", "", "", "", false
		}
		dir = strings.TrimSpace(rest[:sigIdx])
		if dir == "" || strings.Contains(dir, " ") || isAllDigits(dir) || hasControlChars(dir) {
			return "", "", "", "", false
		}
		cmd = strings.TrimSpace(rest[sigIdx+sigLen:])
		return user, host, dir, cmd, true
	}

	// 2b. macOS default zsh: user@host dir % [cmd]
	if sp > 0 {
		host = afterAt[:sp]
		if !validPromptHost(host) {
			return "", "", "", "", false
		}
		rest := strings.TrimLeft(afterAt[sp+1:], " ")
		if rest == "" {
			return "", "", "", "", false
		}
		sp2 := strings.IndexByte(rest, ' ')
		if sp2 <= 0 {
			return "", "", "", "", false
		}
		dir = rest[:sp2]
		if strings.ContainsAny(dir, "@:") || hasControlChars(dir) {
			return "", "", "", "", false
		}
		tail := strings.TrimLeft(rest[sp2+1:], " ")
		sigLen := leadingPromptSigilLen(tail)
		if sigLen == 0 {
			return "", "", "", "", false
		}
		afterSig := tail[sigLen:]
		if afterSig != "" && afterSig[0] != ' ' {
			return "", "", "", "", false
		}
		return user, host, dir, strings.TrimSpace(afterSig), true
	}

	return "", "", "", "", false
}

func findPromptSigil(s string) (idx, length int) {
	for i := 0; i < len(s); {
		r, w := utf8.DecodeRuneInString(s[i:])
		if r == '$' || r == '#' || r == '%' || r == '❯' {
			after := s[i+w:]
			if after == "" || after[0] == ' ' {
				return i, w
			}
		}
		i += w
	}
	return -1, 0
}

func leadingPromptSigilLen(s string) int {
	if s == "" {
		return 0
	}
	r, w := utf8.DecodeRuneInString(s)
	if r == '%' || r == '$' || r == '#' || r == '❯' {
		return w
	}
	return 0
}

func isAllDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func extractCommandAfterGenericPrompt(line string) (string, bool) {
	s := strings.TrimSpace(line)
	if s == "" {
		return "", false
	}
	// Bare command line (no prompt prefix), e.g. pasted or multiline.
	for _, pfx := range []string{"ssh ", "sftp ", "mosh ", "telnet ", "autossh ", "sshpass "} {
		if strings.HasPrefix(s, pfx) {
			return s, true
		}
	}
	// Prompt sigils followed by space (e.g. "➜  Akivili git:(main) ✗ ssh 1.2.3.4" or "❯ ssh 1.2.3.4" or "$ ssh 1.2.3.4").
	for _, sep := range []string{"$ ", "# ", "% ", "❯ ", "✗ ", "✔ ", "➜ "} {
		if idx := strings.LastIndex(s, sep); idx >= 0 {
			if cmd := strings.TrimSpace(s[idx+len(sep):]); cmd != "" {
				return cmd, true
			}
		}
	}
	return "", false
}

// parseSSHDisconnect recognizes standard OpenSSH disconnect & failure lines.
func parseSSHDisconnect(line string) (string, bool) {
	s := strings.TrimSpace(line)
	if s == "" {
		return "", false
	}
	for _, pfx := range []string{"Connection to ", "Shared connection to "} {
		if rest, ok := strings.CutPrefix(s, pfx); ok {
			fields := strings.Fields(rest)
			if len(fields) >= 2 && (strings.HasPrefix(fields[1], "closed") || (len(fields) >= 4 && fields[1] == "port" && strings.HasPrefix(fields[3], "closed"))) {
				return strings.Trim(fields[0], "[]"), true
			}
		}
	}
	if rest, ok := strings.CutPrefix(s, "ssh: connect to host "); ok {
		fields := strings.Fields(rest)
		if len(fields) >= 1 {
			return strings.Trim(fields[0], "[]"), true
		}
	}
	if rest, ok := strings.CutPrefix(s, "ssh: Could not resolve hostname "); ok {
		host, _, _ := strings.Cut(rest, ":")
		host = strings.TrimSpace(host)
		if host != "" {
			return host, true
		}
	}
	return "", false
}

// parseSSHCommand extracts the destination target (e.g. "172.28.25.249" or
// "maintain@172.28.25.249") from an ssh/sftp/mosh/telnet command line without
// leaking passwords, key paths, or flags.
func parseSSHCommand(cmdLine string) (string, bool) {
	args := splitShellTokens(cmdLine)
	if len(args) < 2 {
		return "", false
	}
	// If chained with && or ;, inspect the last segment (e.g. "clear && ssh host").
	lastStart := 0
	for i, tok := range args {
		if tok == "&&" || tok == ";" || tok == "||" {
			lastStart = i + 1
		}
	}
	args = args[lastStart:]
	return parseSSHArgv(args)
}

func parseSSHArgv(args []string) (string, bool) {
	// Skip leading KEY=VAL env assignments and wrapper commands (sudo, env, sshpass, exec, command).
	i := 0
	for i < len(args) {
		tok := args[i]
		if eq := strings.IndexByte(tok, '='); eq > 0 && validEnvName(tok[:eq]) {
			i++
			continue
		}
		base := strings.ToLower(filepath.Base(tok))
		switch base {
		case "exec", "command":
			i++
			continue
		case "env":
			i++
			for i < len(args) && (strings.HasPrefix(args[i], "-") || strings.Contains(args[i], "=")) {
				if args[i] == "-u" && i+1 < len(args) {
					i += 2
					continue
				}
				i++
			}
			continue
		case "sudo":
			i++
			for i < len(args) && strings.HasPrefix(args[i], "-") {
				if (args[i] == "-u" || args[i] == "-g" || args[i] == "-p" || args[i] == "-h") && i+1 < len(args) {
					i += 2
					continue
				}
				i++
			}
			continue
		case "sshpass":
			i++
			for i < len(args) && strings.HasPrefix(args[i], "-") {
				// Skip -p <password>, -f <file>, -d <fd>, -P <prompt> cleanly without reading values.
				if (args[i] == "-p" || args[i] == "-f" || args[i] == "-d" || args[i] == "-P") && i+1 < len(args) {
					i += 2
					continue
				}
				i++
			}
			continue
		}
		break
	}
	if i >= len(args) {
		return "", false
	}
	cmd := strings.ToLower(filepath.Base(args[i]))
	rest := args[i+1:]
	switch cmd {
	case "ssh", "autossh", "sftp":
		return extractOpenSSHTarget(cmd, rest)
	case "mosh":
		return extractMoshTarget(rest)
	case "telnet":
		return extractTelnetTarget(rest)
	default:
		return "", false
	}
}

func extractOpenSSHTarget(cmd string, args []string) (string, bool) {
	const valueFlags = "BbcDEeFIiJLlmoOPpQRSWw"
	var flagUser string
	var dest string

	for i := 0; i < len(args); i++ {
		tok := args[i]
		if tok == "" {
			continue
		}
		if tok == "--" {
			if i+1 < len(args) {
				dest = args[i+1]
			}
			break
		}
		if tok == ";" || tok == "&&" || tok == "||" || tok == "|" || tok == "&" {
			break
		}
		if len(tok) >= 2 && tok[0] == '-' {
			// Scan bundled short flags (e.g. -tt, -vA, -luser, -p2222, -oFoo=Bar).
			j := 1
			for j < len(tok) {
				f := tok[j]
				if cmd == "autossh" && f == 'M' {
					if j+1 == len(tok) {
						i++
					}
					break
				}
				if strings.IndexByte(valueFlags, f) >= 0 {
					var val string
					if j+1 < len(tok) {
						val = tok[j+1:]
					} else if i+1 < len(args) {
						i++
						val = args[i]
					}
					if f == 'l' && val != "" {
						flagUser = val
					}
					break
				}
				j++
			}
			continue
		}
		dest = tok
		break
	}
	return normalizeRemoteTarget(cmd, dest, flagUser)
}

func extractMoshTarget(args []string) (string, bool) {
	for i := 0; i < len(args); i++ {
		tok := args[i]
		if tok == "--" {
			if i+1 < len(args) {
				return normalizeRemoteTarget("mosh", args[i+1], "")
			}
			return "", false
		}
		if strings.HasPrefix(tok, "-") {
			if (tok == "-p" || tok == "--port" || tok == "--ssh" || tok == "--bind-server" || tok == "--predict" || tok == "--family") && i+1 < len(args) {
				i++
			}
			continue
		}
		return normalizeRemoteTarget("mosh", tok, "")
	}
	return "", false
}

func extractTelnetTarget(args []string) (string, bool) {
	var flagUser string
	for i := 0; i < len(args); i++ {
		tok := args[i]
		if strings.HasPrefix(tok, "-") {
			if (tok == "-l" || tok == "-b" || tok == "-e" || tok == "-n") && i+1 < len(args) {
				if tok == "-l" {
					flagUser = args[i+1]
				}
				i++
			}
			continue
		}
		return normalizeRemoteTarget("telnet", tok, flagUser)
	}
	return "", false
}

func normalizeRemoteTarget(cmd, rawDest, flagUser string) (string, bool) {
	dest := strings.TrimSpace(rawDest)
	if dest == "" {
		return "", false
	}
	// Strip ssh:// or sftp:// scheme.
	for _, scheme := range []string{"ssh://", "sftp://"} {
		if len(dest) > len(scheme) && strings.EqualFold(dest[:len(scheme)], scheme) {
			dest = dest[len(scheme):]
			if slash := strings.IndexByte(dest, '/'); slash >= 0 {
				dest = dest[:slash]
			}
			break
		}
	}
	// For sftp user@host:/path -> strip :/path (preserve bracketed IPv6 [::1]).
	if cmd == "sftp" {
		if strings.HasPrefix(dest, "[") {
			if end := strings.IndexByte(dest, ']'); end > 0 {
				dest = dest[:end+1]
			}
		} else if col := strings.IndexByte(dest, ':'); col > 0 {
			dest = dest[:col]
		}
	}
	if !validRemoteTarget(dest) {
		return "", false
	}
	if flagUser != "" && validPromptUser(flagUser) && !strings.Contains(dest, "@") {
		dest = flagUser + "@" + dest
	}
	return dest, true
}

func validRemoteTarget(dest string) bool {
	if len(dest) == 0 || len(dest) > 128 {
		return false
	}
	userPart := ""
	hostPart := dest
	if at := strings.LastIndexByte(dest, '@'); at >= 0 {
		userPart = dest[:at]
		hostPart = dest[at+1:]
		if !validPromptUser(userPart) {
			return false
		}
	}
	if hostPart == "" {
		return false
	}
	// Strip optional bracketed IPv6 or :port.
	if strings.HasPrefix(hostPart, "[") {
		end := strings.IndexByte(hostPart, ']')
		if end <= 1 {
			return false
		}
		hostPart = hostPart[1:end]
		for i := 0; i < len(hostPart); i++ {
			c := hostPart[i]
			if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') || c == ':' || c == '.') {
				return false
			}
		}
		return true
	}
	if col := strings.LastIndexByte(hostPart, ':'); col > 0 && isAllDigits(hostPart[col+1:]) {
		hostPart = hostPart[:col]
	}
	return validPromptHost(hostPart)
}

func validEnvName(name string) bool {
	if name == "" {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		ok := isASCIIAlpha(c) || c == '_' || (i > 0 && c >= '0' && c <= '9')
		if !ok {
			return false
		}
	}
	return true
}

func splitShellTokens(s string) []string {
	var out []string
	var cur strings.Builder
	var quote byte
	escaped := false

	flush := func() {
		if cur.Len() > 0 {
			out = append(out, cur.String())
			cur.Reset()
		}
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if escaped {
			cur.WriteByte(c)
			escaped = false
			continue
		}
		if quote != 0 {
			if c == quote {
				quote = 0
			} else if c == '\\' && quote == '"' && i+1 < len(s) {
				escaped = true
			} else {
				cur.WriteByte(c)
			}
			continue
		}
		switch c {
		case '\\':
			escaped = true
		case '\'', '"':
			quote = c
		case ' ', '\t':
			flush()
		case ';':
			flush()
			out = append(out, ";")
		case '&', '|':
			flush()
			if i+1 < len(s) && s[i+1] == c {
				out = append(out, string([]byte{c, c}))
				i++
			} else {
				out = append(out, string(c))
			}
		default:
			cur.WriteByte(c)
		}
	}
	flush()
	return out
}
