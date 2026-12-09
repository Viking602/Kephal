//go:build darwin || linux

package platform

import (
	"os"
	"os/exec"
	"syscall"
	"time"
)

// processTreeGrace is how long an owned process tree gets to exit after
// SIGTERM before the survivors are sent SIGKILL.
var processTreeGrace = 3 * time.Second

func ShutdownSignals() []os.Signal {
	return []os.Signal{os.Interrupt, syscall.SIGTERM}
}

func startOwned(cmd *exec.Cmd) (func(), error) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	pid := cmd.Process.Pid
	return func() { terminateTree(pid, processTreeGrace) }, nil
}

// terminateTree stops root's process group and every descendant that left it
// (own group or session), SIGTERM first and SIGKILL after grace. The
// descendant snapshot is taken before any signal so reparented orphans are
// still covered.
func terminateTree(root int, grace time.Duration) {
	procs := descendantProcs(root)
	groups := []int{root}
	for _, p := range procs {
		if p.pgid == p.pid {
			groups = append(groups, p.pid)
		}
	}
	signal := func(sig syscall.Signal) {
		for _, g := range groups {
			_ = syscall.Kill(-g, sig)
		}
		for _, p := range procs {
			if procAlive(p) {
				_ = syscall.Kill(p.pid, sig)
			}
		}
	}
	alive := func() bool {
		if groupsAlive(groups) {
			return true
		}
		for _, p := range procs {
			if procAlive(p) {
				return true
			}
		}
		return false
	}
	signal(syscall.SIGTERM)
	for deadline := time.Now().Add(grace); time.Now().Before(deadline) && alive(); {
		time.Sleep(25 * time.Millisecond)
	}
	signal(syscall.SIGKILL)
}

func hide(*exec.Cmd) {}

func silent(cmd *exec.Cmd) {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	if !cmd.SysProcAttr.Setpgid && !cmd.SysProcAttr.Setctty {
		cmd.SysProcAttr.Setsid = true
	}
}

func Detach(cmd *exec.Cmd) { cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true} }
