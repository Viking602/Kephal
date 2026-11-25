package main

import (
	"context"
	"os"
	"testing"
	"time"

	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
)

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
		done <- daemon(ctx, dir, map[string]agent.Adapter{}, pipeR)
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
