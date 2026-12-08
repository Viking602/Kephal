//go:build linux

package platform

import (
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Stop must reach a grandchild that moved to its own session and ignores
// SIGTERM: it gets SIGKILL once the grace period is over.
func TestStopKillsDetachedGrandchildThatIgnoresSIGTERM(t *testing.T) {
	old := processTreeGrace
	processTreeGrace = 300 * time.Millisecond
	t.Cleanup(func() { processTreeGrace = old })

	pidFile := t.TempDir() + "/pid"
	cmd := exec.Command("/bin/sh", "-c",
		`setsid sh -c 'trap "" TERM; echo $$ > `+pidFile+`; while :; do sleep 1; done' & wait`)
	p, err := Start(cmd)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	var pid int
	for deadline := time.Now().Add(5 * time.Second); pid == 0 && time.Now().Before(deadline); {
		if raw, err := os.ReadFile(pidFile); err == nil {
			pid, _ = strconv.Atoi(strings.TrimSpace(string(raw)))
		}
		time.Sleep(10 * time.Millisecond)
	}
	if pid == 0 {
		t.Fatal("grandchild never started")
	}
	grandchild, ok := readProcStat(pid)
	if !ok {
		t.Fatalf("no /proc entry for grandchild %d", pid)
	}

	start := time.Now()
	p.Stop()
	_ = p.Wait()
	took := time.Since(start)
	for deadline := time.Now().Add(2 * time.Second); procAlive(grandchild); {
		if time.Now().After(deadline) {
			t.Fatalf("detached grandchild %d survived Stop", pid)
		}
		time.Sleep(10 * time.Millisecond)
	}
	if took < processTreeGrace {
		t.Fatalf("Stop returned after %s, before the SIGTERM grace %s", took, processTreeGrace)
	}
}

// A tree that exits on SIGTERM must not wait out the grace period.
func TestStopReturnsEarlyWhenTreeExitsOnSIGTERM(t *testing.T) {
	cmd := exec.Command("/bin/sh", "-c", "sleep 600 & wait")
	p, err := Start(cmd)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	time.Sleep(100 * time.Millisecond)
	start := time.Now()
	p.Stop()
	_ = p.Wait()
	if took := time.Since(start); took > processTreeGrace/2 {
		t.Fatalf("Stop took %s for a tree that exits on SIGTERM", took)
	}
}
