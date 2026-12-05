package engine

import (
	"testing"

	"kephal-browser-engine/internal/shm"
)

func TestCDPScreencastRejectsLateDecodedFrames(t *testing.T) {
	tab := &cdpTab{ring: shm.NewTabRing(1, t.TempDir())}
	tab.awake.Store(true)
	tab.paintFrame(3, 1, nil, nil)
	tab.paintFrame(2, 1, nil, nil)
	if tab.lastPaintID != 3 {
		t.Fatal("a late decoder must not replace a newer frame")
	}
	tab.frameSeq.Store(4)
	tab.awake.Store(false)
	tab.releaseFrames()
	if tab.lastPaintID != 4 {
		t.Fatal("releasing the pool should discard all queued captures")
	}
	tab.awake.Store(true)
	tab.paintFrame(4, 1, nil, nil)
	tab.paintFrame(5, 1, nil, nil)
	if tab.lastPaintID != 5 {
		t.Fatal("only frames from after the wake should be accepted")
	}
}
