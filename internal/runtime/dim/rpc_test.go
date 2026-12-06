package dim

import (
	"context"
	"errors"
	"net"
	"testing"
	"time"
)

type observedWriteConn struct {
	net.Conn
	writing chan struct{}
}

func (c observedWriteConn) Write(p []byte) (int, error) {
	close(c.writing)
	return c.Conn.Write(p)
}

func TestRPCCancelWhileSocketWriteIsBlocked(t *testing.T) {
	front, back := net.Pipe()
	defer back.Close()
	conn := observedWriteConn{Conn: front, writing: make(chan struct{})}
	rpc := newRPCClient(conn)
	defer rpc.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	result := make(chan error, 1)
	go func() { result <- rpc.Call(ctx, "first", nil, nil) }()
	select {
	case <-conn.writing:
	case <-time.After(time.Second):
		t.Fatal("RPC write did not start")
	}

	queued, stopQueued := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer stopQueued()
	if err := rpc.Call(queued, "second", nil, nil); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("queued RPC returned %v, want deadline exceeded", err)
	}
	cancel()
	select {
	case err := <-result:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("writing RPC returned %v, want cancellation", err)
		}
	case <-time.After(time.Second):
		t.Fatal("RPC write remained blocked after cancellation")
	}
	rpc.pendingMu.Lock()
	defer rpc.pendingMu.Unlock()
	if len(rpc.pending) != 0 {
		t.Fatalf("%d pending RPCs after cancellation", len(rpc.pending))
	}
}
