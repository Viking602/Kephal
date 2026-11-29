package shm

import "testing"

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
