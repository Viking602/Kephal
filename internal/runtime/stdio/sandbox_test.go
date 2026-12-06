package stdio

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"kephal/internal/sandbox"
)

func TestOpenSandboxedLaunchesThroughWrapper(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("posix wrapper")
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	log := filepath.Join(dir, "argv.log")
	jail := filepath.Join(dir, "fake-bwrap")
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > '" + log + "'\nwhile [ \"$1\" != \"--\" ]; do shift; done\nshift\nexec \"$@\"\n"
	if err := os.WriteFile(jail, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	pol := &sandbox.Policy{Backend: "bwrap", Exe: jail, Cwd: dir, Home: "/nonexistent-home"}
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	env := append(os.Environ(), "KEPHAL_STDIO_HELPER=1", "KEPHAL_STDIO_MODE=invalid-json")
	proc, err := OpenSandboxed(ctx, pol, exe, dir, nil, env)
	if err != nil {
		t.Fatal(err)
	}
	for range proc.Packets {
	}
	proc.Close()
	raw, err := os.ReadFile(log)
	if err != nil {
		t.Fatal("process must be launched through the sandbox wrapper")
	}
	if !strings.Contains(string(raw), "--ro-bind\n/\n/") || !strings.Contains(string(raw), exe) {
		t.Fatalf("wrapper argv = %s", raw)
	}

	if _, err := OpenSandboxed(ctx, sandbox.Failed("bwrap", "not installed"), exe, dir, nil, env); err == nil {
		t.Fatal("a failed sandbox policy must refuse to launch")
	}
}
