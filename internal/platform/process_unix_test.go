//go:build darwin || linux

package platform

import (
	"os/exec"
	"syscall"
	"testing"
)

func TestUnixSilentDetachesControllingTTY(t *testing.T) {
	cmd := exec.Command("/bin/sh", "-c", "true")
	Silent(cmd)
	if cmd.SysProcAttr == nil || !cmd.SysProcAttr.Setsid {
		t.Fatalf("Silent must set Setsid=true on Unix, got %+v", cmd.SysProcAttr)
	}

	// Must not combine Setsid with an existing Setpgid=true configuration.
	pgidCmd := exec.Command("/bin/sh", "-c", "true")
	pgidCmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	Silent(pgidCmd)
	if pgidCmd.SysProcAttr.Setsid {
		t.Fatalf("Silent must not set Setsid when Setpgid is already set, got %+v", pgidCmd.SysProcAttr)
	}
}
