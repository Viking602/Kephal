//go:build !windows

package browser

import (
	"os"
	"path/filepath"
	"runtime"
)

func chromePaths() []string {
	if runtime.GOOS == "darwin" {
		const rel = "Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
		if home, err := os.UserHomeDir(); err == nil && filepath.IsAbs(home) {
			return []string{"/" + rel, filepath.Join(home, rel)}
		}
		return []string{"/" + rel}
	}
	return nil
}
