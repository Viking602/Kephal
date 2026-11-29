package engine

import (
	"errors"
	"testing"
)

func TestTextureRingKeepsLeasesAcrossResize(t *testing.T) {
	if textureSlots == 0 {
		t.Skip("no native browser textures on this platform")
	}
	var ring textureRing
	ring.useReader(1)
	released := 0
	var firstID uint64
	for i := range textureSlots {
		slot, err := ring.acquire(500, 400, nil)
		if err != nil {
			t.Fatal(err)
		}
		slot.handle, slot.frame = uintptr(i+1), uint64(i+1)
		slot.release = func() { released++ }
		if i == 0 {
			firstID = slot.id
		}
	}
	if _, err := ring.acquire(700, 400, nil); !errors.Is(err, errTextureBusy) {
		t.Fatalf("expected backpressure while all leases are live, got %v", err)
	}
	if ring.read(2, firstID, 1) || ring.read(1, firstID, 2) || released != 0 {
		t.Fatal("stale acknowledgements released a live texture")
	}
	if !ring.read(1, firstID, 1) {
		t.Fatal("reader did not wake the producer after backpressure")
	}
	slot, err := ring.acquire(700, 400, nil)
	if err != nil || slot.id == firstID || released != 1 {
		t.Fatalf("resize reused stale texture identity, released=%d got %v", released, err)
	}
	ring.useReader(2)
	if released != textureSlots {
		t.Fatalf("switching reader released %d of %d old textures", released, textureSlots)
	}
}

func TestTextureRingLRURotationAndSkipMask(t *testing.T) {
	if textureSlots < 2 {
		t.Skip("requires multi-slot texture ring")
	}
	var ring textureRing
	ring.useReader(1)

	slotIDs := make([]uint64, textureSlots)
	for i := range textureSlots {
		slot, idx, err := ring.acquireFiltered(640, 480, nil, 0)
		if err != nil {
			t.Fatalf("initial acquire %d: %v", i, err)
		}
		if idx != i {
			t.Fatalf("expected initial fill order slot %d, got %d", i, idx)
		}
		slot.handle = uintptr(100 + i)
		slot.frame = uint64(i + 1)
		slotIDs[i] = slot.id
	}

	// Acknowledge frames in order so all slots become free in LRU order 0..N-1.
	for i := range textureSlots {
		ring.read(1, slotIDs[i], uint64(i+1))
	}

	// Re-acquiring with matching size must rotate oldest-used slots first.
	for i := range textureSlots {
		slot, idx, err := ring.acquireFiltered(640, 480, nil, 0)
		if err != nil {
			t.Fatalf("LRU acquire %d: %v", i, err)
		}
		if idx != i || slot.id != slotIDs[i] {
			t.Fatalf("expected LRU slot %d (id=%d), got %d (id=%d)", i, slotIDs[i], idx, slot.id)
		}
	}

	// Skipping slot 0 must pick the next oldest free slot (1).
	_, idx, err := ring.acquireFiltered(640, 480, nil, 1<<0)
	if err != nil || idx != 1 {
		t.Fatalf("expected slot 1 when skipping 0, got idx=%d err=%v", idx, err)
	}

	// Masking all slots yields errTextureBusy and marks blocked while hasFree remains true.
	allMask := uint32((1 << textureSlots) - 1)
	if _, _, err := ring.acquireFiltered(640, 480, nil, allMask); !errors.Is(err, errTextureBusy) {
		t.Fatalf("expected errTextureBusy when all candidates skipped, got %v", err)
	}
	if !ring.blocked || !ring.hasFree() {
		t.Fatalf("expected blocked=true and hasFree=true, got blocked=%v hasFree=%v", ring.blocked, ring.hasFree())
	}
}
