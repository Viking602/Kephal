package shm

import (
	"testing"

	"kephal-browser-engine/internal/output"
)

func TestPickSlotPreservesFramesUntilRead(t *testing.T) {
	pool := &activePool{poolID: 1, slotBytes: 4, reg: &region{data: make([]byte, 4*RingSlots)}}
	for i := range RingSlots {
		slot, dst := pickSlotLocked(pool, uint64(i+1))
		if slot != i || len(dst) != pool.slotBytes {
			t.Fatalf("expected free slot %d, got %d with %d bytes", i, slot, len(dst))
		}
	}
	occupied := pool.inFlight
	if _, dst := pickSlotLocked(pool, 10); dst != nil || pool.inFlight != occupied {
		t.Fatal("a producer must never overwrite slots already announced to the reader")
	}
	ring := &TabRing{pool: pool}
	ring.MarkRead(pool.poolID, 2)
	if slot, dst := pickSlotLocked(pool, 11); slot != 1 || len(dst) != pool.slotBytes {
		t.Fatalf("expected to reuse the acknowledged slot, got %d with %d bytes", slot, len(dst))
	}
}

func TestTabRingDefersClosingPreviousPoolUntilNewPoolRead(t *testing.T) {
	hub := output.NewHub()
	ring := NewTabRing(1, t.TempDir())
	defer ring.Release()

	ring.PaintBGRA(1, 4, 4, 1, make([]byte, 4*4*4), hub)
	ring.mu.Lock()
	first := ring.pool
	closedFirst := false
	origClose := first.reg.close
	first.reg.close = func() error {
		closedFirst = true
		return origClose()
	}
	ring.mu.Unlock()

	// Resizing to 8x4 must keep the first pool alive so an in-flight OpenShmPool does not hit ENOENT.
	ring.PaintBGRA(2, 8, 4, 1, make([]byte, 8*4*4), hub)
	if closedFirst {
		t.Fatal("expected previous SHM pool to remain open until new pool is acknowledged")
	}

	ring.mu.Lock()
	secondID := ring.pool.poolID
	ring.mu.Unlock()

	// Once the reader acknowledges a frame from the new pool, the previous pool is immediately closed.
	ring.MarkRead(secondID, 2)
	if !closedFirst {
		t.Fatal("expected previous SHM pool to close once the new pool was acknowledged")
	}
}
