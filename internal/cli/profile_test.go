package cli

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"kephal/internal/buildinfo"
)

func TestDefaultProfileRecoversLegacySettings(t *testing.T) {
	home := t.TempDir()
	if runtime.GOOS == "windows" {
		t.Setenv("USERPROFILE", home)
	} else {
		t.Setenv("HOME", home)
	}
	current, err := buildinfo.DefaultDataDir()
	if err != nil {
		t.Fatal(err)
	}
	old := filepath.Join(home, strings.Replace(filepath.Base(current), ".kephal", ".vortex", 1))
	write := func(dir, name, value string) {
		t.Helper()
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(old, "vortex.sqlite", "")
	write(old, "settings.json", `{"old":true}`)
	write(old, "layout.json", `{"old":true}`)
	if dir, err := resolveDataDir(""); err != nil || dir != old {
		t.Fatalf("first launch chose %q, want existing profile %q: %v", dir, old, err)
	}

	write(current, "kephal.sqlite", "")
	write(current, "layout.json", `{"new":true}`)
	if dir, err := resolveDataDir(""); err != nil || dir != current {
		t.Fatalf("launch chose %q, want active profile %q: %v", dir, current, err)
	}
	if path, err := restoreLegacyProfileFiles(current); err != nil || path != filepath.Join(old, "vortex.sqlite") {
		t.Fatalf("history source is %q: %v", path, err)
	}
	for name, want := range map[string]string{"settings.json": `{"old":true}`, "layout.json": `{"new":true}`} {
		data, err := os.ReadFile(filepath.Join(current, name))
		if err != nil || string(data) != want {
			t.Fatalf("%s = %q, want %s: %v", name, data, want, err)
		}
	}
}
