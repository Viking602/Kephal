package entry

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"vortex-browser-engine/internal/engine"
	"vortex-browser-engine/internal/output"
	"vortex-browser-engine/internal/wire"
)

type stubBackend struct {
	hub     *output.Hub
	started atomic.Bool
	closed  atomic.Bool
}

func (s *stubBackend) Start() error          { s.started.Store(true); return nil }
func (s *stubBackend) PumpWork()             {}
func (s *stubBackend) IsEmpty() bool         { return true }
func (s *stubBackend) HasAwakeTabs() bool    { return false }
func (s *stubBackend) WaitsForTexture() bool { return false }
func (s *stubBackend) PollFrames()           {}
func (s *stubBackend) Close()                { s.closed.Store(true) }
func (s *stubBackend) Handle(clientID uint64, msg wire.HostMsg) bool {
	switch msg.Type {
	case "hello":
		s.hub.SendTo(clientID, wire.EngineMsg{
			Type:          "ready",
			ChromiumMajor: 158,
			PID:           uint32(os.Getpid()),
			ShmFrames:     true,
		})
	case "shutdown":
		return false
	}
	return true
}

func TestStartInProcessStaysAliveAndClosesCleanly(t *testing.T) {
	// Keep AF_UNIX path short for Windows 107-byte sun_path limit.
	dir, err := os.MkdirTemp("", "vxip")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	sock := filepath.Join(dir, "e.sock")

	var stub *stubBackend
	factory := func(_ string, hub *output.Hub, _ func(int64)) engine.Backend {
		stub = &stubBackend{hub: hub}
		return stub
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	srv, err := StartInProcess(ctx, InProcessOptions{
		SocketPath:     sock,
		ProfileDir:     filepath.Join(dir, "p"),
		BackendFactory: factory,
	})
	if err != nil {
		t.Fatalf("StartInProcess: %v", err)
	}
	defer srv.Close()

	if !stub.started.Load() {
		t.Fatal("expected backend Start to have been called")
	}

	// Second StartInProcess returns the already-active server instead of double-init.
	srv2, err := StartInProcess(ctx, InProcessOptions{
		SocketPath:     sock,
		ProfileDir:     filepath.Join(dir, "p"),
		BackendFactory: factory,
	})
	if err != nil || srv2 != srv {
		t.Fatalf("expected active in-process server reuse, got (%v, %v)", srv2, err)
	}

	// Verify client handshake works over the AF_UNIX socket and reports current PID.
	conn, err := net.DialTimeout("unix", sock, 2*time.Second)
	if err != nil {
		t.Fatalf("dial unix: %v", err)
	}
	b, _ := json.Marshal(wire.HostMsg{Type: "hello", Role: "control"})
	_, _ = conn.Write(append(b, '\n'))
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	_ = conn.Close()
	if err != nil {
		t.Fatalf("read ready: %v", err)
	}
	var ready wire.EngineMsg
	if err := json.Unmarshal(line, &ready); err != nil {
		t.Fatalf("unmarshal ready: %v", err)
	}
	if ready.Type != "ready" || int(ready.PID) != os.Getpid() {
		t.Fatalf("unexpected ready msg: %+v (want pid %d)", ready, os.Getpid())
	}

	// Close stops server cleanly and invokes backend.Close().
	srv.Close()
	select {
	case <-srv.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("in-process server did not exit after Close")
	}
	if !stub.closed.Load() {
		t.Fatal("expected backend Close to be invoked on shutdown")
	}
}
