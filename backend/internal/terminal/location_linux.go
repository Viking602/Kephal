//go:build linux

package terminal

import (
	"bytes"
	"fmt"
	"os"
)

type foregroundPTY interface {
	foregroundPGID() (int, bool)
	shellPID() int
}

func probePTYForeground(proc ptyProcess, needCwd bool) (fgSSH string, atLocalShell bool, probedCwd string, ok bool) {
	fp, supported := proc.(foregroundPTY)
	if !supported {
		return "", false, "", false
	}
	shellPID := fp.shellPID()
	if shellPID <= 0 {
		return "", false, "", false
	}
	fgPID, hasFG := fp.foregroundPGID()
	if !hasFG || fgPID <= 0 {
		return "", false, "", false
	}
	if fgPID == shellPID {
		var cwd string
		if needCwd {
			if target, err := os.Readlink(fmt.Sprintf("/proc/%d/cwd", shellPID)); err == nil {
				cwd = cleanLocalPath(target)
			}
		}
		return "", true, cwd, true
	}
	if raw, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", fgPID)); err == nil && len(raw) > 0 {
		parts := bytes.Split(bytes.TrimRight(raw, "\x00"), []byte{0})
		argv := make([]string, 0, len(parts))
		for _, p := range parts {
			if len(p) > 0 {
				argv = append(argv, string(p))
			}
		}
		if target, isSSH := parseSSHArgv(argv); isSSH {
			return target, false, "", true
		}
	}
	return "", false, "", true
}
