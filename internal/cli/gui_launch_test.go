package cli

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"testing"

	"kephal/internal/ipc"
)

// The test executable doubles as the GUI child, including on Windows where a
// shell script cannot be started directly by CreateProcess.
func TestMain(m *testing.M) {
	if os.Getenv("KEPHAL_TEST_GUI_CHILD") == "yes" && len(os.Args) == 5 && os.Args[1] == "--data-dir" {
		self, err := os.Executable()
		if err != nil || os.Args[3] != "--daemon-exe" || os.Args[4] != self || os.Args[2] != os.Getenv("KEPHAL_DATA_DIR") {
			os.Exit(88)
		}
		os.Exit(37)
	}
	os.Exit(m.Run())
}

func TestFindNativeGUI(t *testing.T) {
	dir := t.TempDir()
	file := func(name string) string {
		if runtime.GOOS == "windows" {
			name += ".exe"
		}
		return filepath.Join(dir, name)
	}
	self := file("kephal")
	preferred, fallback, override := file("kephal-gui"), file("kephal-zig"), file("override gui")
	t.Setenv("KEPHAL_GUI_EXE", "")
	if _, err := findNativeGUI(self); err == nil || err.Error() != missingNativeGUI {
		t.Fatalf("missing GUI: %v", err)
	}
	check := func(want string) {
		t.Helper()
		got, err := findNativeGUI(self)
		if err != nil || got != want {
			t.Fatalf("got %q, %v; want %q", got, err, want)
		}
	}
	for _, path := range []string{fallback, preferred, override} {
		if err := os.WriteFile(path, []byte("fixture"), 0700); err != nil {
			t.Fatal(err)
		}
		if path == override {
			t.Setenv("KEPHAL_GUI_EXE", override)
		}
		check(path)
	}
	t.Setenv("KEPHAL_GUI_EXE", file("missing"))
	check(preferred)
	t.Setenv("KEPHAL_GUI_EXE", dir)
	check(preferred)
}

func TestNativeGUIArguments(t *testing.T) {
	cmd := nativeGUICommand(context.Background(), "native gui", "go launcher", "data with spaces")
	if want := []string{"native gui", "--data-dir", "data with spaces", "--daemon-exe", "go launcher"}; !slices.Equal(cmd.Args, want) {
		t.Fatalf("arguments %q", cmd.Args)
	}
}

func TestRunNativeGUIEnsuresDaemonAndReturnsChildExit(t *testing.T) {
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("KEPHAL_GUI_EXE", self)
	t.Setenv("KEPHAL_TEST_GUI_CHILD", "yes")
	t.Setenv("KEPHAL_DATA_DIR", "old value")
	dir := t.TempDir()
	calls := 0
	ds := &daemonSession{client: ipc.Client{DataDir: dir}, noAutoRestart: true, ensure: func(_ context.Context, c ipc.Client) error {
		calls++
		if c.DataDir != dir {
			t.Fatalf("data dir %q", c.DataDir)
		}
		return nil
	}}
	err = runNativeGUI(context.Background(), dir, ds)
	var exit *ExitError
	if calls != 1 || !errors.As(err, &exit) || exit.Code != 37 {
		t.Fatalf("ensure calls=%d; exit=%v", calls, err)
	}
	sentinel := errors.New("daemon unavailable")
	ds.ensure = func(context.Context, ipc.Client) error { return sentinel }
	if err = runNativeGUI(context.Background(), dir, ds); !errors.Is(err, sentinel) {
		t.Fatalf("daemon failure: %v", err)
	}
}
