//go:build darwin

package terminal

import (
	"context"
	"os/exec"
	"strconv"
	"strings"
	"time"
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
			cwd = darwinProcessCwd(shellPID)
		}
		return "", true, cwd, true
	}
	cmdLine := darwinProcessArgs(fgPID)
	if cmdLine != "" {
		if target, isSSH := parseSSHCommand(cmdLine); isSSH {
			return target, false, "", true
		}
	}
	return "", false, "", true
}

func darwinProcessArgs(pid int) string {
	ctx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, "ps", "-o", "args=", "-p", strconv.Itoa(pid))
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func darwinProcessCwd(pid int) string {
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, "lsof", "-a", "-d", "cwd", "-p", strconv.Itoa(pid), "-Fn")
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(out), "\n") {
		if strings.HasPrefix(line, "n/") {
			return cleanLocalPath(line[1:])
		}
	}
	return ""
}
