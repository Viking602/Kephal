package policy

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
)

// RefusalCode matches the stable machine-readable refusal codes emitted by the
// browser engine and rendered in the browser refusal notice bar.
type RefusalCode string

const (
	RefusalNone        RefusalCode = ""
	RefusalCredentials RefusalCode = "browser.address.credentials"
	RefusalWorkspace   RefusalCode = "browser.address.workspace"
	RefusalWeb         RefusalCode = "browser.address.web"
	RefusalBlocked     RefusalCode = "ERR_BLOCKED_BY_CLIENT"
)

func (r RefusalCode) Message(hasWorkspace bool) string {
	switch r {
	case RefusalCredentials:
		return "URLs with embedded username or password are not supported."
	case RefusalWorkspace:
		return "Only HTTP, HTTPS, about:blank, and sandboxed workspace previews are supported."
	case RefusalWeb, RefusalBlocked:
		if hasWorkspace {
			return "Only HTTP, HTTPS, about:blank, and sandboxed workspace previews are supported."
		}
		return "Only HTTP, HTTPS, and about:blank URLs are supported."
	default:
		return ""
	}
}

// PreviewScheme is the isolated sandboxed preview URL scheme replacing raw file://.
const PreviewScheme = "vortex-preview"

// IsPortShorthand reports whether s is a ":port" or ":port/path" local dev shorthand.
func IsPortShorthand(s string) bool {
	if !strings.HasPrefix(s, ":") {
		return false
	}
	rest := s[1:]
	if idx := strings.IndexAny(rest, "/?#"); idx >= 0 {
		rest = rest[:idx]
	}
	p, err := strconv.Atoi(rest)
	return err == nil && p > 0 && p <= 65535
}

// IsLoopbackHost reports whether host refers to localhost or a loopback IP.
func IsLoopbackHost(host string) bool {
	h := strings.TrimSpace(strings.ToLower(host))
	h = strings.TrimPrefix(h, "[")
	h = strings.TrimSuffix(h, "]")
	if h == "" {
		return false
	}
	if h == "localhost" || strings.HasSuffix(h, ".localhost") {
		return true
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

// WithScheme adds http:// for loopback/:port or https:// for regular hosts.
func WithScheme(input string) string {
	v := strings.TrimSpace(input)
	if v == "" || strings.EqualFold(v, "about:blank") {
		return "about:blank"
	}
	if IsPortShorthand(v) {
		return "http://localhost" + v
	}
	if strings.Contains(v, "://") || hasOpaqueScheme(v) {
		return v
	}
	host := v
	if idx := strings.IndexAny(host, "/?#"); idx >= 0 {
		host = host[:idx]
	}
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	if IsLoopbackHost(host) {
		return "http://" + v
	}
	return "https://" + v
}

// ShouldSearch reports whether raw address bar input should trigger a web search.
func ShouldSearch(input string) bool {
	v := strings.TrimSpace(input)
	if v == "" || strings.EqualFold(v, "about:blank") {
		return false
	}
	if !strings.ContainsAny(v, " \t\r\n") && hasOpaqueScheme(v) {
		return false
	}
	if strings.Contains(v, "://") {
		if strings.ContainsAny(v, " \t\r\n") {
			return true
		}
		u, err := url.Parse(v)
		if err != nil {
			return true
		}
		scheme := strings.ToLower(u.Scheme)
		if scheme == "file" || scheme == PreviewScheme || scheme == "workspace" {
			return u.Host == "" && u.Path == ""
		}
		return u.Host == ""
	}
	if strings.ContainsAny(v, " \t\r\n") {
		return true
	}
	if IsPortShorthand(v) {
		return false
	}
	authority := v
	if idx := strings.IndexAny(authority, "/?#"); idx >= 0 {
		authority = authority[:idx]
	}
	if authority == "" || strings.Contains(authority, "@") {
		return true
	}
	host := authority
	hasPort := false
	if h, p, err := net.SplitHostPort(authority); err == nil {
		n, perr := strconv.Atoi(p)
		if perr != nil || n <= 0 || n > 65535 {
			return true
		}
		host = h
		hasPort = true
	}
	if IsLoopbackHost(host) || hasPort {
		return false
	}
	if net.ParseIP(strings.Trim(host, "[]")) != nil {
		return false
	}
	if !strings.Contains(host, ".") || strings.HasPrefix(host, ".") || strings.HasSuffix(host, ".") || strings.Contains(host, "..") {
		return true
	}
	return false
}

// ResolveAddress resolves user-typed address bar input into either a URL or search query.
func ResolveAddress(input string) string {
	v := strings.TrimSpace(input)
	if v == "" || strings.EqualFold(v, "about:blank") {
		return "about:blank"
	}
	if ShouldSearch(v) {
		return "https://www.google.com/search?q=" + url.QueryEscape(v)
	}
	return WithScheme(v)
}

// CheckNavigation enforces Vortex's URL security policy identically across Go and CEF.
// Raw file://, embedded credentials, and internal chrome/devtools schemes are refused.
func CheckNavigation(rawURL string, isMainFrame bool, allowPreview bool) RefusalCode {
	v := strings.TrimSpace(rawURL)
	if v == "" || strings.EqualFold(v, "about:blank") {
		return RefusalNone
	}
	low := strings.ToLower(v)
	if strings.HasPrefix(low, "file:") || strings.Contains(low, ":file:") {
		return RefusalWorkspace
	}
	if strings.HasPrefix(low, "view-source:") {
		return RefusalWeb
	}
	if strings.HasPrefix(low, PreviewScheme+"://") {
		if allowPreview {
			return RefusalNone
		}
		return RefusalWorkspace
	}
	u, err := url.Parse(v)
	if err != nil {
		return RefusalWeb
	}
	scheme := strings.ToLower(u.Scheme)
	switch scheme {
	case "http", "https":
		if u.User != nil {
			return RefusalCredentials
		}
		if u.Host == "" || strings.ContainsAny(u.Host, "\\ \t\r\n") {
			return RefusalWeb
		}
		return RefusalNone
	case "about":
		if strings.EqualFold(v, "about:blank") || (!isMainFrame && strings.EqualFold(v, "about:srcdoc")) {
			return RefusalNone
		}
		return RefusalWeb
	case "data", "blob":
		if !isMainFrame && !strings.Contains(low, "file://") {
			return RefusalNone
		}
		return RefusalWeb
	case "chrome", "devtools", "chrome-untrusted", "javascript", "vbscript":
		return RefusalWeb
	default:
		return RefusalWeb
	}
}

// NormalizeAgentURL normalizes and validates a programmatic/agent navigation target.
func NormalizeAgentURL(raw string, allowPreview bool) (string, error) {
	u := WithScheme(raw)
	if code := CheckNavigation(u, true, allowPreview); code != RefusalNone {
		return "", fmt.Errorf("%s: %s", code, code.Message(allowPreview))
	}
	return u, nil
}

// DestinationOrigin returns "scheme://host[:port]" for a valid credential-free HTTP(S) URL.
func DestinationOrigin(raw string) (string, bool) {
	if CheckNavigation(raw, true, false) != RefusalNone {
		return "", false
	}
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return "", false
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" || u.Host == "" {
		return "", false
	}
	return scheme + "://" + strings.ToLower(u.Host), true
}

// ElideHostLeft splits an HTTP(S) URL into scheme, host (left-elided if longer than
// maxHostChars so spoofed left subdomain prefixes never push the registrable domain off),
// and path/query suffix.
func ElideHostLeft(raw string, maxHostChars int) (scheme, host, rest string, elided bool) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return "", raw, "", false
	}
	scheme = strings.ToLower(u.Scheme) + "://"
	host = strings.ToLower(u.Host)
	rest = u.EscapedPath()
	if rest == "/" && u.RawQuery == "" && u.Fragment == "" {
		rest = ""
	}
	if u.RawQuery != "" {
		rest += "?" + u.RawQuery
	}
	if u.Fragment != "" {
		rest += "#" + u.Fragment
	}
	if maxHostChars > 4 && len(host) > maxHostChars {
		host = "…" + host[len(host)-(maxHostChars-1):]
		elided = true
	}
	return scheme, host, rest, elided
}

// AllowedCDPMethods is the strict allow-list of DevTools Protocol methods exposed
// through Vortex's controlled browser agent interface (matching opencode-rune's safety stance).
var allowedCDPMethods = map[string]bool{
	"Accessibility.enable":                true,
	"Accessibility.getFullAXTree":         true,
	"Accessibility.getPartialAXTree":      true,
	"DOM.enable":                          true,
	"DOM.getDocument":                     true,
	"DOM.describeNode":                    true,
	"DOM.getBoxModel":                     true,
	"DOM.resolveNode":                     true,
	"DOM.focus":                           true,
	"DOM.scrollIntoViewIfNeeded":          true,
	"DOM.querySelector":                   true,
	"DOM.querySelectorAll":                true,
	"Page.enable":                         true,
	"Page.captureScreenshot":              true,
	"Page.getLayoutMetrics":               true,
	"Page.getFrameTree":                   true,
	"Page.setWebLifecycleState":           true,
	"Page.navigate":                       true,
	"Page.reload":                         true,
	"Page.stopLoading":                    true,
	"Runtime.enable":                      true,
	"Runtime.evaluate":                    true,
	"Runtime.callFunctionOn":              true,
	"Input.dispatchMouseEvent":            true,
	"Input.dispatchKeyEvent":              true,
	"Input.insertText":                    true,
	"Emulation.setDeviceMetricsOverride":  true,
	"Emulation.clearDeviceMetricsOverride": true,
	"Emulation.setEmulatedMedia":          true,
	"Network.enable":                      true,
	"Network.clearBrowserCache":           true,
	"Log.enable":                          true,
	"Overlay.highlightNode":               true,
	"Overlay.hideHighlight":               true,
	"Memory.simulatePressureNotification": true,
}

// CheckCDP verifies that a CDP call is on the strict allow-list and contains no forbidden URLs.
func CheckCDP(method string, params map[string]any) error {
	m := strings.TrimSpace(method)
	if !allowedCDPMethods[m] {
		return fmt.Errorf("CDP method %q is not allowed by browser policy", m)
	}
	if m == "Page.navigate" && params != nil {
		if raw, ok := params["url"].(string); ok {
			if code := CheckNavigation(raw, true, false); code != RefusalNone {
				return fmt.Errorf("%s: %s", code, code.Message(false))
			}
		}
	}
	return nil
}

// IsWindowsDeviceName reports whether name (with or without extension) is a reserved Windows DOS device name.
func IsWindowsDeviceName(name string) bool {
	s := strings.ToLower(strings.TrimRight(name, " ."))
	if dot := strings.IndexByte(s, '.'); dot >= 0 {
		s = s[:dot]
	}
	switch s {
	case "con", "conin$", "conout$", "prn", "aux", "nul":
		return true
	}
	if (strings.HasPrefix(s, "com") || strings.HasPrefix(s, "lpt")) && len(s) == 4 {
		c := s[3]
		return c >= '0' && c <= '9'
	}
	return false
}

// VerifyWorkspacePath verifies that rel resolves physically inside worktree (preventing
// symlink escapes, traversal, dotfiles/secrets, and Windows device names) for vortex-preview://.
func VerifyWorkspacePath(worktree, rel string) (string, error) {
	if strings.TrimSpace(worktree) == "" {
		return "", errors.New("workspace root is empty")
	}
	if strings.ContainsRune(rel, 0) {
		return "", errors.New("invalid NUL byte in preview path")
	}
	cleanRel := filepath.ToSlash(strings.TrimPrefix(strings.ReplaceAll(rel, "\\", "/"), "/"))
	if cleanRel == "" {
		return "", errors.New("preview path is empty")
	}
	for _, seg := range strings.Split(cleanRel, "/") {
		if seg == "" || seg == "." || seg == ".." {
			return "", fmt.Errorf("forbidden path segment %q", seg)
		}
		if strings.HasPrefix(seg, ".") {
			return "", fmt.Errorf("hidden or secret path segment %q is blocked in preview", seg)
		}
		stem := seg
		if dot := strings.IndexByte(seg, '.'); dot >= 0 {
			stem = seg[:dot]
		}
		if IsWindowsDeviceName(stem) {
			return "", fmt.Errorf("reserved Windows device name %q", seg)
		}
	}
	rootReal, err := filepath.EvalSymlinks(worktree)
	if err != nil {
		return "", fmt.Errorf("resolve workspace root: %w", err)
	}
	rootReal = filepath.Clean(rootReal)
	candidate := filepath.Join(rootReal, filepath.FromSlash(cleanRel))
	targetReal, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		return "", err
	}
	targetReal = filepath.Clean(targetReal)
	relCheck, err := filepath.Rel(rootReal, targetReal)
	if err != nil || relCheck == ".." || strings.HasPrefix(relCheck, ".."+string(os.PathSeparator)) || filepath.IsAbs(relCheck) {
		return "", errors.New("preview target escapes workspace root")
	}
	if runtime.GOOS == "windows" {
		if !strings.EqualFold(filepath.VolumeName(rootReal), filepath.VolumeName(targetReal)) {
			return "", errors.New("preview target escapes workspace volume")
		}
	}
	return targetReal, nil
}

func hasOpaqueScheme(s string) bool {
	idx := strings.IndexByte(s, ':')
	if idx <= 0 {
		return false
	}
	switch strings.ToLower(s[:idx]) {
	case "about", "data", "javascript", "vbscript", "blob", "file", "mailto", "tel", "view-source", "chrome", "chrome-extension", "devtools", "ws", "wss", PreviewScheme, "workspace":
		return true
	default:
		return false
	}
}
