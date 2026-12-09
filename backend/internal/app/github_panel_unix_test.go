//go:build darwin || linux

package app

import (
	"context"
	"testing"
)

func TestSilentGHAndGitCommandsDetachTTYOnUnix(t *testing.T) {
	ghCmd := buildSilentGHCommand(context.Background(), "/opt/homebrew/bin/gh", "", nil, "pr", "list")
	if ghCmd.SysProcAttr == nil || !ghCmd.SysProcAttr.Setsid {
		t.Fatalf("buildSilentGHCommand must set Setsid=true on Unix, got %+v", ghCmd.SysProcAttr)
	}

	gitCmd := buildSilentGitCommand(context.Background(), t.TempDir(), "rev-parse", "--abbrev-ref", "HEAD")
	if gitCmd.SysProcAttr == nil || !gitCmd.SysProcAttr.Setsid {
		t.Fatalf("buildSilentGitCommand must set Setsid=true on Unix, got %+v", gitCmd.SysProcAttr)
	}
}
