//go:build windows

package platform

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/windows"
)

func TestWindowsProcessHidingFlags(t *testing.T) {
	cmd := exec.Command("cmd.exe", "/c", "echo hi")
	Hide(cmd)
	if cmd.SysProcAttr == nil {
		t.Fatal("Hide must initialize SysProcAttr")
	}
	if !cmd.SysProcAttr.HideWindow {
		t.Fatal("Hide must set HideWindow=true")
	}
	if cmd.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("Hide must set CREATE_NO_WINDOW, got 0x%x", cmd.SysProcAttr.CreationFlags)
	}

	detached := exec.Command("cmd.exe", "/c", "echo hi")
	Detach(detached)
	if detached.SysProcAttr == nil {
		t.Fatal("Detach must initialize SysProcAttr")
	}
	if !detached.SysProcAttr.HideWindow {
		t.Fatal("Detach must set HideWindow=true")
	}
	if detached.SysProcAttr.CreationFlags&windows.DETACHED_PROCESS == 0 {
		t.Fatalf("Detach must set DETACHED_PROCESS, got 0x%x", detached.SysProcAttr.CreationFlags)
	}
	if detached.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW != 0 {
		t.Fatalf("Detach must not combine CREATE_NO_WINDOW with DETACHED_PROCESS, got 0x%x", detached.SysProcAttr.CreationFlags)
	}

	// Start must enforce HideWindow + CREATE_NO_WINDOW even when the caller did not call Hide first.
	owned := exec.Command("cmd.exe", "/c", "exit 0")
	proc, err := Start(owned)
	if err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	_ = proc.Wait()
	if owned.SysProcAttr == nil || !owned.SysProcAttr.HideWindow || owned.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("Start must enforce HideWindow and CREATE_NO_WINDOW, got %+v", owned.SysProcAttr)
	}

	// Silent must enforce HideWindow + CREATE_NO_WINDOW and clear CREATE_NEW_CONSOLE / DETACHED_PROCESS.
	silenced := exec.Command("cmd.exe", "/c", "echo hi")
	Detach(silenced)
	silenced.SysProcAttr.CreationFlags |= windows.CREATE_NEW_CONSOLE
	Silent(silenced)
	if silenced.SysProcAttr == nil || !silenced.SysProcAttr.HideWindow {
		t.Fatalf("Silent must set HideWindow=true, got %+v", silenced.SysProcAttr)
	}
	if silenced.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("Silent must set CREATE_NO_WINDOW, got 0x%x", silenced.SysProcAttr.CreationFlags)
	}
	if silenced.SysProcAttr.CreationFlags&(windows.CREATE_NEW_CONSOLE|windows.DETACHED_PROCESS) != 0 {
		t.Fatalf("Silent must clear CREATE_NEW_CONSOLE and DETACHED_PROCESS, got 0x%x", silenced.SysProcAttr.CreationFlags)
	}
}

func TestDisableBackgroundThrottling(t *testing.T) {
	if err := DisableBackgroundThrottling(); err != nil {
		t.Fatalf("DisableBackgroundThrottling() failed on Windows: %v", err)
	}
}

func TestCanonicalPathRestoresWindowsNTFSCasing(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "MixedCaseDir")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(dir, "Claude.exe")
	if err := os.WriteFile(exe, []byte("stub"), 0o644); err != nil {
		t.Fatal(err)
	}
	lower := strings.ToLower(exe)
	got := CanonicalPath(lower)
	if !strings.HasSuffix(got, `MixedCaseDir\Claude.exe`) {
		t.Fatalf("expected canonical NTFS casing for %q, got %q", lower, got)
	}
	if len(got) >= 2 && got[1] == ':' && (got[0] < 'A' || got[0] > 'Z') {
		t.Fatalf("expected uppercase drive letter, got %q", got)
	}
}
