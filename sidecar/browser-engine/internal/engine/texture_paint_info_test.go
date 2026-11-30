package engine

import (
	"image"
	"testing"
	"unsafe"

	"vortex-browser-engine/internal/cef"
)

func TestCEFAcceleratedPaintInfoContentAreaCrossPlatform(t *testing.T) {
	var info cefAcceleratedPaintInfo
	if unsafe.Sizeof(uintptr(0)) == 8 && (unsafe.Sizeof(info) != 80 ||
		unsafe.Offsetof(info.extra)+unsafe.Offsetof(info.extra.content) != 64) {
		t.Fatalf("unexpected CEF 158 accelerated paint ABI: size=%d contentOffset=%d",
			unsafe.Sizeof(info), unsafe.Offsetof(info.extra)+unsafe.Offsetof(info.extra.content))
	}
	info.size = unsafe.Sizeof(info)
	info.extra.size = unsafe.Sizeof(info.extra)
	info.extra.visible = cef.Rect{Width: 1942, Height: 2140}
	info.extra.content = cef.Rect{X: 120, Y: 0, Width: 1702, Height: 2140}
	if got, want := info.contentArea(1942, 2140), image.Rect(120, 0, 1822, 2140); got != want {
		t.Fatalf("letterboxed resize contentArea = %v, want %v", got, want)
	}
	info.extra.content = cef.Rect{X: 1900, Width: 100, Height: 2140}
	if got, want := info.contentArea(1942, 2140), image.Rect(1900, 0, 1942, 2140); got != want {
		t.Fatalf("clamped contentArea = %v, want %v", got, want)
	}
	info.extra.content = cef.Rect{}
	if got, want := info.contentArea(1942, 2140), image.Rect(0, 0, 1942, 2140); got != want {
		t.Fatalf("empty content fallback = %v, want %v", got, want)
	}
	info.size = unsafe.Offsetof(info.extra)
	if got, want := info.contentArea(1942, 2140), image.Rect(0, 0, 1942, 2140); got != want {
		t.Fatalf("truncated info fallback = %v, want %v", got, want)
	}
}

func TestTextureRingHasWritableRespectsPredicate(t *testing.T) {
	var ring textureRing
	ring.useReader(1)
	for i := range ring.slots {
		ring.slots[i].handle = uintptr(i + 1)
		ring.slots[i].id = uint64(i + 1)
		if i < 4 {
			ring.slots[i].frame = uint64(i + 1) // leased to GUI
		}
	}
	// Remaining 4 un-leased slots are still marked in-use by Metal: must NOT report writable.
	if ring.hasWritable(func(uintptr) bool { return false }) {
		t.Fatal("expected hasWritable=false when all un-leased slots are in-use")
	}
	// Once one un-leased slot becomes writable, hasWritable reports true.
	if !ring.hasWritable(func(h uintptr) bool { return h == 6 }) {
		t.Fatal("expected hasWritable=true once an un-leased slot becomes writable")
	}
}
