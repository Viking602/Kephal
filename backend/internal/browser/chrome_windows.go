//go:build windows

package browser

import (
	"os"
	"path/filepath"

	"golang.org/x/sys/windows/registry"
)

func chromePaths() []string {
	var paths []string
	for _, location := range []registry.Key{registry.CURRENT_USER, registry.LOCAL_MACHINE} {
		key, err := registry.OpenKey(location, `Software\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe`, registry.QUERY_VALUE)
		if err != nil {
			continue
		}
		path, kind, err := key.GetStringValue("")
		_ = key.Close()
		if kind == registry.EXPAND_SZ {
			path, err = registry.ExpandString(path)
		}
		if err == nil && filepath.IsAbs(path) {
			paths = append(paths, path)
		}
	}
	for _, name := range []string{"ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"} {
		if dir := os.Getenv(name); filepath.IsAbs(dir) {
			paths = append(paths, filepath.Join(dir, "Google", "Chrome", "Application", "chrome.exe"))
		}
	}
	return paths
}
