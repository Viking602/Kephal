package engine

import (
	"image"
	"testing"
	"unsafe"

	"vortex-browser-engine/internal/cef"
)

func TestWindowsDXGIAdapterDescSize(t *testing.T) {
	if unsafe.Sizeof(uintptr(0)) == 8 && unsafe.Sizeof(dxgiAdapterDesc{}) != 304 {
		t.Fatalf("expected 64-bit DXGI_ADAPTER_DESC size 304, got %d", unsafe.Sizeof(dxgiAdapterDesc{}))
	}
}

func TestCEFAcceleratedPaintContentArea(t *testing.T) {
	var info cefD3DPaintInfo
	if unsafe.Sizeof(uintptr(0)) == 8 && (unsafe.Sizeof(info) != 80 ||
		unsafe.Offsetof(info.extra)+unsafe.Offsetof(info.extra.content) != 64) {
		t.Fatal("unexpected CEF 158 accelerated paint ABI on Windows amd64")
	}
	info.size = unsafe.Sizeof(info)
	info.extra.size = unsafe.Sizeof(info.extra)
	info.extra.visible = cef.Rect{Width: 1000, Height: 800}
	info.extra.content = cef.Rect{X: 15, Y: 5, Width: 970, Height: 790}
	if got, want := info.contentArea(1024, 800), image.Rect(15, 5, 985, 795); got != want {
		t.Fatalf("expected only page pixels, got %v want %v", got, want)
	}
	info.extra.content = cef.Rect{X: 990, Width: 30, Height: 800}
	if got, want := info.contentArea(1024, 800), image.Rect(990, 0, 1000, 800); got != want {
		t.Fatalf("expected intersection with the visible region, got %v want %v", got, want)
	}
	info.extra.content = cef.Rect{}
	if got, want := info.contentArea(1024, 800), image.Rect(0, 0, 1000, 800); got != want {
		t.Fatalf("expected visible region without a content rect, got %v want %v", got, want)
	}
	info.size = unsafe.Offsetof(info.extra)
	if got, want := info.contentArea(1024, 800), image.Rect(0, 0, 1024, 800); got != want {
		t.Fatalf("expected full texture for truncated metadata, got %v want %v", got, want)
	}
}
