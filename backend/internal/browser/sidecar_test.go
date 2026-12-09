package browser

import (
	"errors"
	"net"
	"testing"
	"time"
)

func TestSurfaceOutboxReservesRoomForInputAndFrameAcks(t *testing.T) {
	client, peer := net.Pipe()
	defer peer.Close()
	sc := newSidecarConn("", "surface", client, nil, SidecarCallbacks{})
	defer sc.Close(false)

	// Keep the writer parked so the outbox fills deterministically.
	for range cap(sc.outbox) * 7 / 8 {
		if err := sc.Send(HostMsg{Type: "mouse_move"}); err != nil {
			t.Fatal(err)
		}
	}
	if err := sc.Send(HostMsg{Type: "resize"}); !errors.Is(err, errSidecarBacklog) {
		t.Fatalf("resize at the transient limit returned %v", err)
	}
	if err := sc.Send(HostMsg{Type: "key", Down: false}); err != nil {
		t.Fatalf("could not enqueue a key release: %v", err)
	}
	for len(sc.outbox) < cap(sc.outbox) {
		if err := sc.Send(HostMsg{Type: "texture_read"}); err != nil {
			t.Fatalf("could not enqueue a frame acknowledgement: %v", err)
		}
	}
	result := make(chan error, 1)
	go func() { result <- sc.Send(HostMsg{Type: "texture_read"}) }()
	select {
	case err := <-result:
		if !errors.Is(err, errSidecarBacklog) {
			t.Fatalf("full outbox returned %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("sending to the full outbox blocked")
	}
	select {
	case <-sc.Done():
	case <-time.After(time.Second):
		t.Fatal("surface connection stayed open with a lost frame acknowledgement")
	}
}
