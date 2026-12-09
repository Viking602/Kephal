package ipc

import (
	"context"
	"errors"
	"testing"
	"time"
)

func TestDisconnectCancelsOrdinaryRequest(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	dir := t.TempDir()
	ln, err := Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	started, stopped := make(chan struct{}), make(chan struct{})
	serverDone := make(chan error, 1)
	go func() {
		serverDone <- Serve(ctx, ln, func(ctx context.Context, _ Request) (any, error) {
			close(started)
			<-ctx.Done()
			close(stopped)
			return nil, ctx.Err()
		})
	}()

	callCtx, stopCall := context.WithCancel(ctx)
	defer stopCall()
	clientDone := make(chan error, 1)
	go func() { clientDone <- (Client{DataDir: dir}).Call(callCtx, "ordinary", "", nil, nil) }()
	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("request never reached the handler")
	}
	stopCall()
	if err := <-clientDone; !errors.Is(err, context.Canceled) {
		t.Fatalf("client returned %v, want cancellation", err)
	}
	select {
	case <-stopped:
	case <-time.After(time.Second):
		t.Fatal("the disconnected client's request kept running")
	}
	cancel()
	if err := <-serverDone; err != nil {
		t.Fatal(err)
	}
}

func TestStreamStopsWhenListenerCloses(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	dir := t.TempDir()
	ln, err := Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	done := make(chan error, 1)
	go func() {
		done <- Serve(ctx, ln, func(_ context.Context, req Request) (any, error) {
			if req.Method == "ping" {
				return true, nil
			}
			return Stream(func(ctx context.Context, write func(any) error) error {
				if err := write("ready"); err != nil {
					return err
				}
				<-ctx.Done()
				return ctx.Err()
			}), nil
		})
	}()
	client := Client{DataDir: dir}
	first := make(chan string, 1)
	ended := make(chan error, 1)
	go func() {
		ended <- client.Subscribe(ctx, "updates", nil, func(payload []byte) error {
			first <- string(payload)
			return nil
		})
	}()
	select {
	case payload := <-first:
		if payload != `"ready"` {
			t.Fatalf("initial update: %s", payload)
		}
	case err := <-ended:
		t.Fatalf("stream ended before first update: %v", err)
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	var pong bool
	if err := client.Call(ctx, "ping", "", nil, &pong); err != nil || !pong {
		t.Fatalf("regular calls while stream is open: %v, %v", pong, err)
	}
	_ = ln.Close()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("closing the listener left the server waiting on its stream")
	}
	select {
	case <-ended:
	case <-ctx.Done():
		t.Fatal("stream client remained connected after server shutdown")
	}
}
