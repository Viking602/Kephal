package output

import (
	"bufio"
	"encoding/json"
	"net"
	"testing"
	"time"

	"vortex-browser-engine/internal/wire"
)

func TestHubAsyncOrderedBurstAndRemove(t *testing.T) {
	hub := NewHub()
	serverConn, clientConn := net.Pipe()
	defer serverConn.Close()
	defer clientConn.Close()

	hub.Add(1, serverConn)
	hub.SetRole(1, RoleSurface)

	const count = 64
	// Enqueue a burst before client starts reading; SendTo must not block the caller.
	doneSend := make(chan struct{})
	go func() {
		for i := 1; i <= count; i++ {
			hub.SendTo(1, wire.EngineMsg{Type: "texture_frame", TabID: 7, FrameID: uint64(i)})
		}
		close(doneSend)
	}()

	select {
	case <-doneSend:
	case <-time.After(time.Second):
		t.Fatal("SendTo blocked caller instead of enqueueing asynchronously")
	}

	sc := bufio.NewScanner(clientConn)
	for i := 1; i <= count; i++ {
		if !sc.Scan() {
			t.Fatalf("reader stopped early at %d: %v", i, sc.Err())
		}
		var got wire.EngineMsg
		if err := json.Unmarshal(sc.Bytes(), &got); err != nil {
			t.Fatalf("unmarshal frame %d: %v", i, err)
		}
		if got.FrameID != uint64(i) {
			t.Fatalf("out-of-order frame at %d: got %d", i, got.FrameID)
		}
	}

	if n := hub.Remove(1); n != 0 {
		t.Fatalf("expected 0 remaining clients after Remove, got %d", n)
	}
}
