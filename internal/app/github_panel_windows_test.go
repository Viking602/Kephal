//go:build windows

package app

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/windows"
)

func TestSilentGHAndGitCommandsHideWindowOnWindows(t *testing.T) {
	ghCmd := buildSilentGHCommand(context.Background(), `C:\Program Files\GitHub CLI\gh.exe`, "", nil, "pr", "list")
	if ghCmd.SysProcAttr == nil || !ghCmd.SysProcAttr.HideWindow {
		t.Fatalf("buildSilentGHCommand must set HideWindow=true on Windows, got %+v", ghCmd.SysProcAttr)
	}
	if ghCmd.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("buildSilentGHCommand must set CREATE_NO_WINDOW on Windows, got 0x%x", ghCmd.SysProcAttr.CreationFlags)
	}
	if ghCmd.SysProcAttr.CreationFlags&(windows.CREATE_NEW_CONSOLE|windows.DETACHED_PROCESS) != 0 {
		t.Fatalf("buildSilentGHCommand must not set CREATE_NEW_CONSOLE or DETACHED_PROCESS, got 0x%x", ghCmd.SysProcAttr.CreationFlags)
	}

	gitCmd := buildSilentGitCommand(context.Background(), t.TempDir(), "rev-parse", "--abbrev-ref", "HEAD")
	if gitCmd.SysProcAttr == nil || !gitCmd.SysProcAttr.HideWindow {
		t.Fatalf("buildSilentGitCommand must set HideWindow=true on Windows, got %+v", gitCmd.SysProcAttr)
	}
	if gitCmd.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("buildSilentGitCommand must set CREATE_NO_WINDOW on Windows, got 0x%x", gitCmd.SysProcAttr.CreationFlags)
	}
	if gitCmd.SysProcAttr.CreationFlags&(windows.CREATE_NEW_CONSOLE|windows.DETACHED_PROCESS) != 0 {
		t.Fatalf("buildSilentGitCommand must not set CREATE_NEW_CONSOLE or DETACHED_PROCESS, got 0x%x", gitCmd.SysProcAttr.CreationFlags)
	}
}

func TestBuildSilentGHCommandUnwrapsWindowsBatchShim(t *testing.T) {
	dir := t.TempDir()
	realExe := filepath.Join(dir, "gh.exe")
	if err := os.WriteFile(realExe, []byte("stub"), 0o644); err != nil {
		t.Fatal(err)
	}
	shim := filepath.Join(dir, "gh.cmd")
	if err := os.WriteFile(shim, []byte("@echo off\r\n\"%~dp0gh.exe\" %*\r\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	cmd := buildSilentGHCommand(context.Background(), shim, "", nil, "auth", "status")
	if !strings.EqualFold(filepath.Clean(cmd.Path), filepath.Clean(realExe)) {
		t.Fatalf("expected .cmd shim to unwrap to %q, got %q", realExe, cmd.Path)
	}
	if cmd.SysProcAttr == nil || !cmd.SysProcAttr.HideWindow || cmd.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("unwrapped shim cmd must still hide console window, got %+v", cmd.SysProcAttr)
	}
}
