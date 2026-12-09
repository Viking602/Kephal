//go:build linux

package app

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"kephal/internal/tern"
)

// escapingShellWorkflow is one real shell node whose grandchild leaves the
// node's process group, like `sh kd-unit.sh` -> `timeout 1800 nix develop`
// (GNU timeout moves itself into its own group).
func escapingShellWorkflow(pidFile string, timeoutSec int) tern.ResolvedWorkflow {
	return tern.ResolvedWorkflow{
		Workflow: tern.DAGWorkflow{ID: "cancel_kill_test", Name: "cancel kill test"},
		Nodes: []tern.ResolvedNode{{
			ID: "n1", Title: "sleep", Kind: "shell", Runner: "shell", RunnerKind: "exec",
			Outputs:    []string{"done"},
			TimeoutSec: timeoutSec,
			Prompt:     "timeout 900 sleep 600 & echo $! > " + pidFile + "; wait",
		}},
	}
}

func waitPIDFile(t *testing.T, path string) int {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if raw, err := os.ReadFile(path); err == nil {
			if pid, err := strconv.Atoi(strings.TrimSpace(string(raw))); err == nil && pid > 0 {
				return pid
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("node never wrote %s", path)
	return 0
}

// waitPIDGone treats a zombie as gone: it is dead, only not reaped yet.
func waitPIDGone(t *testing.T, pid int, within time.Duration) {
	t.Helper()
	deadline := time.Now().Add(within)
	for time.Now().Before(deadline) {
		raw, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(pid), "stat"))
		if err != nil {
			return
		}
		if s := string(raw); strings.HasPrefix(strings.TrimSpace(s[strings.LastIndexByte(s, ')')+1:]), "Z") {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	_ = syscall.Kill(pid, syscall.SIGKILL)
	t.Fatalf("node grandchild pid %d still alive %s after the node was stopped", pid, within)
}

// Cancel, node timeout and daemon shutdown all stop a node through the same
// process-tree kill, so none of them may leave the escaped grandchild behind.
func TestDAGStopKillsShellNodeProcessTree(t *testing.T) {
	cases := []struct {
		name       string
		timeoutSec int
		stop       func(t *testing.T, application *App, runID string)
		want       tern.DAGRunExecState
	}{
		{name: "cancel", want: tern.RunCancelled, stop: func(t *testing.T, application *App, runID string) {
			if _, err := application.dag.CancelRun(t.Context(), runID, "test"); err != nil {
				t.Fatalf("CancelRun: %v", err)
			}
		}},
		{name: "node timeout", timeoutSec: 1, want: tern.RunFailed},
		{name: "daemon shutdown", stop: func(t *testing.T, application *App, runID string) {
			application.dag.Shutdown()
		}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ctx, application := newDAGResumeTestApp(t)
			pidFile := filepath.Join(t.TempDir(), "sleep.pid")
			snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: escapingShellWorkflow(pidFile, tc.timeoutSec), Cwd: t.TempDir(), Goal: "g"})
			if err != nil {
				t.Fatalf("StartRun: %v", err)
			}
			pid := waitPIDFile(t, pidFile)
			if tc.stop != nil {
				tc.stop(t, application, snap.Run.ID)
			}
			if tc.want != "" {
				waitDAGRunState(t, ctx, application, snap.Run.ID, tc.want)
			}
			waitPIDGone(t, pid, 10*time.Second)
		})
	}
}
