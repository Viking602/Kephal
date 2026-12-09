//go:build !windows

package platform

import (
	"os"
	"path/filepath"
	"strings"
)

// FreshPathDirs returns PATH directories plus common user-local install folders
// so newly installed CLIs are discovered immediately without restarting the daemon.
func FreshPathDirs() []string {
	var raw []string
	if envPath := os.Getenv("PATH"); envPath != "" {
		raw = append(raw, filepath.SplitList(envPath)...)
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		raw = append(raw,
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".claude", "local"),
			filepath.Join(home, ".antigravity", "bin"),
			filepath.Join(home, ".gemini", "antigravity-cli", "bin"),
			filepath.Join(home, ".pi", "agent", "bin"),
			filepath.Join(home, ".cargo", "bin"),
			filepath.Join(home, ".npm-global", "bin"),
		)
	}
	raw = append(raw, "/opt/homebrew/bin", "/usr/local/bin")

	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, dir := range raw {
		dir = strings.TrimSpace(dir)
		if dir == "" {
			continue
		}
		clean := filepath.Clean(dir)
		if _, dup := seen[clean]; dup {
			continue
		}
		seen[clean] = struct{}{}
		out = append(out, clean)
	}
	return out
}

// CanonicalPath returns p unchanged on case-sensitive Unix filesystems.
func CanonicalPath(p string) string { return p }
