//go:build !windows

package cua

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func processAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || err == syscall.EPERM
}

func hideCmdWindow(_ *exec.Cmd) {}

func lookupPlatformProcessInfos(ctx context.Context, pids []int, _ bool) map[int]procInfo {
	result := make(map[int]procInfo, len(pids))
	if len(pids) == 0 {
		return result
	}
	pidArgs := make([]string, 0, len(pids))
	for _, pid := range pids {
		if pid > 0 {
			pidArgs = append(pidArgs, strconv.Itoa(pid))
		}
	}
	if len(pidArgs) == 0 {
		return result
	}
	cctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, "ps", "-o", "pid=,ppid=,command=", "-p", strings.Join(pidArgs, ","))
	cmd.WaitDelay = 2 * time.Second
	out, err := cmd.Output()
	if err != nil {
		return result
	}
	for _, line := range strings.Split(string(out), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 3 {
			continue
		}
		pid, perr := strconv.Atoi(fields[0])
		if perr != nil || pid <= 0 {
			continue
		}
		ppid, _ := strconv.Atoi(fields[1])
		// Slice original command string after pid & ppid to preserve spaces in .app paths.
		rest := strings.TrimSpace(line[len(fields[0]):])
		rest = strings.TrimSpace(rest[len(fields[1]):])
		exe := extractCommandExecutable(rest)
		name := filepath.Base(exe)
		if name == "" || name == "." || name == "/" {
			name = filepath.Base(fields[2])
		}
		cmdStr := rest
		if len(cmdStr) > 600 {
			cmdStr = cmdStr[:600]
		}
		cwd := ""
		if runtime.GOOS == "linux" {
			if target, lerr := os.Readlink("/proc/" + strconv.Itoa(pid) + "/cwd"); lerr == nil {
				cwd = target
			}
		}
		result[pid] = procInfo{
			PID:        pid,
			ParentPID:  ppid,
			Name:       name,
			Executable: exe,
			Command:    cmdStr,
			Cwd:        cwd,
		}
	}
	return result
}

func listWindowsFallbackPlatform(_ context.Context) (map[string]any, bool) {
	return nil, false
}
