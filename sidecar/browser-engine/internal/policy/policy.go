package policy

import (
	"net/url"
	"strings"
)

// IsNavigationAllowed enforces the sidecar-side URL policy matching Kephal's
// Go policy (`internal/browser/policy`): only http, https, about:blank, and
// kephal-preview are allowed; raw file://, javascript:, and credentialed URLs
// are unconditionally refused.
func IsNavigationAllowed(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || strings.EqualFold(trimmed, "about:blank") {
		return true
	}
	low := strings.ToLower(trimmed)
	if strings.HasPrefix(low, "file:") || strings.Contains(low, ":file:") {
		return false
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return false
	}
	switch strings.ToLower(u.Scheme) {
	case "http", "https":
		if u.User != nil || u.Host == "" {
			return false
		}
		return true
	case "kephal-preview":
		return u.Host != ""
	default:
		return false
	}
}
