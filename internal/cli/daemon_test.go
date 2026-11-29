package cli

import (
	"context"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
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
