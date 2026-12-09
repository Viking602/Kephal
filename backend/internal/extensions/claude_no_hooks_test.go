package extensions

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"kephal/internal/domain"
)

// Regression: an empty Kephal hook set used to write {"disableAllHooks": true}
// into Claude's isolated --settings file, which makes Claude Code refuse /goal
// ("can't run while hooks are restricted").
func TestClaudeEmptyHookSetDoesNotWriteDisableAllHooks(t *testing.T) {
	tmp := t.TempDir()
	prof, _, err := Materialize(MaterializeOptions{
		DataDir:  filepath.Join(tmp, "data"),
		HomeDir:  filepath.Join(tmp, "home"),
		Worktree: filepath.Join(tmp, "work"),
		Runtime:  "claude",
		Settings: domain.DefaultExtensionSettings(),
	})
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(prof.WorkDir, "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "disableAllHooks") {
		t.Fatalf("settings.json must not set disableAllHooks:\n%s", raw)
	}
}
