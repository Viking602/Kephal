package cli

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

func TestStripLaunchArgs(t *testing.T) {
	got := stripLaunchArgs([]string{"-psn_0_12345", "doctor", "--data-dir", "/tmp/x", "-psn_99"})
	want := []string{"doctor", "--data-dir", "/tmp/x"}
	if !slices.Equal(got, want) {
		t.Fatalf("stripLaunchArgs = %v, want %v", got, want)
	}
}

func TestRunUnknownMode(t *testing.T) {
	err := Run([]string{"bogus-mode", "--data-dir", t.TempDir()})
	if err == nil || !strings.Contains(err.Error(), `unknown mode "bogus-mode"`) {
		t.Fatalf("expected unknown mode error, got %v", err)
	}
}

func TestDaemonExitsWhenParentPipeCloses(t *testing.T) {
	dir := t.TempDir()
	pipeR, pipeW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer pipeR.Close()
	defer pipeW.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, dir, map[string]agent.Adapter{}, pipeR)
	}()

	client := ipc.Client{DataDir: dir}
	deadline := time.Now().Add(5 * time.Second)
	for {
		if ping(ctx, client) == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("daemon did not become ready")
		}
		time.Sleep(30 * time.Millisecond)
	}

	// Simulate parent GUI process exiting (including crash / SIGKILL).
	_ = pipeW.Close()

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("daemon returned error on parent exit: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("daemon did not exit after parent pipe closed")
	}

	if err := ping(context.Background(), client); err == nil {
		t.Fatal("expected daemon IPC endpoint to be closed after exit")
	}
}

func TestInProcessDaemonSessionEnsureAndStop(t *testing.T) {
	dir := t.TempDir()
	client := ipc.Client{DataDir: dir}
	ds := &daemonSession{
		client:   client,
		adapters: map[string]agent.Adapter{},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	if err := ds.Ensure(ctx); err != nil {
		t.Fatalf("in-process Ensure failed: %v", err)
	}
	if err := ping(ctx, client); err != nil {
		t.Fatalf("expected in-process daemon to answer IPC ping: %v", err)
	}
	// Second Ensure is idempotent and does not start another daemon.
	if err := ds.Ensure(ctx); err != nil {
		t.Fatalf("second Ensure failed: %v", err)
	}
	ds.Stop()
	if err := ping(context.Background(), client); err == nil {
		t.Fatal("expected IPC endpoint closed after in-process daemon Stop")
	}
}

func TestInProcessDaemonSessionRestart(t *testing.T) {
	dir := t.TempDir()
	client := ipc.Client{DataDir: dir}
	ds := &daemonSession{
		client:   client,
		adapters: map[string]agent.Adapter{},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	defer ds.Stop()

	if err := ds.Ensure(ctx); err != nil {
		t.Fatalf("initial Ensure failed: %v", err)
	}
	if err := ds.Restart(ctx); err != nil {
		t.Fatalf("Restart failed: %v", err)
	}
	info, err := pingConnectInfo(ctx, client)
	if err != nil {
		t.Fatalf("expected daemon to answer ping after Restart: %v", err)
	}
	if info.Backend != "kephal" {
		t.Fatalf("unexpected backend after Restart: %+v", info)
	}
}

func TestEnsureDaemonForGUIDoesNotAutoRestartOlderDaemon(t *testing.T) {
	dir := t.TempDir()
	client := ipc.Client{DataDir: dir}
	ds := &daemonSession{
		client:   client,
		adapters: map[string]agent.Adapter{},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	defer ds.Stop()

	if err := ds.Ensure(ctx); err != nil {
		t.Fatalf("start daemon: %v", err)
	}
	// Simulate a much newer GUI build connecting in headless mode (different ExePath):
	// it must reuse the existing daemon without silently replacing another installation.
	err := ensureDaemonWithConfig(ctx, client, ensureDaemonConfig{
		ExePath: "nonexistent-newer-binary",
		BuildID: "release:999999999:9999999999999999999",
		mode:    headlessClient,
	})
	if err != nil {
		t.Fatalf("ensureDaemonWithConfig should reuse older running daemon without failing: %v", err)
	}
	if err := ping(ctx, client); err != nil {
		t.Fatalf("daemon should still be running after NoAutoRestart ensure: %v", err)
	}
}

func isDaemonLockFree(dir string) bool {
	f, err := platform.Lock(filepath.Join(dir, "daemon.lock"))
	if err != nil {
		return false
	}
	_ = f.Close()
	return true
}

func TestDaemonLockFreeCheck(t *testing.T) {
	dir := t.TempDir()
	if !isDaemonLockFree(dir) {
		t.Fatal("expected absent daemon.lock to be reported free")
	}
	lockPath := filepath.Join(dir, "daemon.lock")
	f, err := platform.Lock(lockPath)
	if err != nil {
		t.Fatalf("Lock: %v", err)
	}
	if isDaemonLockFree(dir) {
		_ = f.Close()
		t.Fatal("expected held daemon.lock to be reported busy")
	}
	_ = f.Close()
	if !isDaemonLockFree(dir) {
		t.Fatal("expected released daemon.lock to be reported free")
	}
}
