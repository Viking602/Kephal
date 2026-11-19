//go:build windows

package platform

import (
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/windows/registry"
)

// FreshPathDirs returns PATH directories combining the current process PATH,
// live Windows User/System registry PATH entries (so newly installed CLIs are
// found without restarting the daemon), and well-known agent CLI install folders.
func FreshPathDirs() []string {
	var raw []string
	if envPath := os.Getenv("PATH"); envPath != "" {
		raw = append(raw, filepath.SplitList(envPath)...)
	}
	for _, src := range []struct {
		root registry.Key
		path string
	}{
		{registry.CURRENT_USER, `Environment`},
		{registry.LOCAL_MACHINE, `SYSTEM\CurrentControlSet\Control\Session Manager\Environment`},
	} {
		k, err := registry.OpenKey(src.root, src.path, registry.QUERY_VALUE)
		if err != nil {
			continue
		}
		val, _, err := k.GetStringValue("Path")
		_ = k.Close()
		if err != nil || val == "" {
			continue
		}
		if expanded, err := registry.ExpandString(val); err == nil && expanded != "" {
			val = expanded
		}
		raw = append(raw, filepath.SplitList(val)...)
	}

	home, _ := os.UserHomeDir()
	localAppData := os.Getenv("LOCALAPPDATA")
	appData := os.Getenv("APPDATA")

	if home != "" {
		raw = append(raw,
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".antigravity", "bin"),
			filepath.Join(home, ".gemini", "antigravity-cli", "bin"),
			filepath.Join(home, ".claude", "local"),
			filepath.Join(home, ".cargo", "bin"),
			filepath.Join(home, "scoop", "shims"),
		)
	}
	if localAppData != "" {
		raw = append(raw,
			filepath.Join(localAppData, "Programs", "OpenAI", "Codex", "bin"),
			filepath.Join(localAppData, "Programs", "Claude"),
			filepath.Join(localAppData, "Programs", "Antigravity", "bin"),
			filepath.Join(localAppData, "antigravity", "bin"),
			filepath.Join(localAppData, "Microsoft", "WinGet", "Links"),
		)
		for _, pat := range []string{
			filepath.Join(localAppData, "Microsoft", "WinGet", "Packages", "Anthropic.ClaudeCode*"),
			filepath.Join(localAppData, "Microsoft", "WinGet", "Packages", "OpenAI.Codex*"),
		} {
			if matches, err := filepath.Glob(pat); err == nil {
				raw = append(raw, matches...)
			}
		}
	}
	if appData != "" {
		raw = append(raw, filepath.Join(appData, "npm"))
	}

	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, dir := range raw {
		dir = strings.TrimSpace(strings.Trim(dir, `"`))
		if dir == "" {
			continue
		}
		clean := filepath.Clean(dir)
		key := strings.ToLower(clean)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, clean)
	}
	return out
}
