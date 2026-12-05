package engine

import (
	"testing"
	"unsafe"

	"github.com/ebitengine/purego/objc"
	"kephal-browser-engine/internal/cef"
	"kephal-browser-engine/internal/output"
	"kephal.dev/machframe"
)

func TestMacMetalPublishAndPixelsCropLetterboxContentArea(t *testing.T) {
	src := newAcceleratedSource()
	if src == nil {
		t.Skip("Metal / IOSurface accelerated source unavailable")
	}
	defer src.close()
	m := src.(*cefMetal)

	const (
		fullW, fullH = 120, 80
		cntX, cntY   = 20, 10
		cntW, cntH   = 60, 40
	)
	// Allocate a BGRA IOSurface with black letterbox borders around a solid teal-orange content rect.
	pool := m.pushPool()
	dict := objc.ID(objc.GetClass("NSMutableDictionary")).Send(macDict)
	num := objc.ID(objc.GetClass("NSNumber"))
	for i, v := range [...]uint32{fullW, fullH, 4, macBGRA} {
		dict.Send(macSet, num.Send(macNumber, v), m.keys[i])
	}
	ioSurf := m.create(dict)
	m.popPool(pool)
	if ioSurf == 0 {
		t.Fatal("IOSurfaceCreate returned 0")
	}
	defer machframe.Release(ioSurf)

	if st := m.lock(ioSurf, 0, 0); st != 0 {
		t.Fatalf("IOSurfaceLock write: %d", st)
	}
	base, pitch := m.base(ioSurf), int(m.stride(ioSurf))
	pix := unsafe.Slice((*byte)(unsafe.Pointer(base)), fullH*pitch)
	for y := range fullH {
		for x := range fullW {
			off := y*pitch + x*4
			if x >= cntX && x < cntX+cntW && y >= cntY && y < cntY+cntH {
				// BGRA = (0x88, 0xCC, 0x33, 0xFF)
				pix[off+0], pix[off+1], pix[off+2], pix[off+3] = 0x88, 0xCC, 0x33, 0xFF
			} else {
				// Black letterbox bar
				pix[off+0], pix[off+1], pix[off+2], pix[off+3] = 0x00, 0x00, 0x00, 0xFF
			}
		}
	}
	m.unlock(ioSurf, 0, 0)

	var paintInfo cefAcceleratedPaintInfo
	paintInfo.size = unsafe.Sizeof(paintInfo)
	paintInfo.handle = ioSurf
	paintInfo.format = 1
	paintInfo.extra.size = unsafe.Sizeof(paintInfo.extra)
	paintInfo.extra.codedSize = cef.Size{Width: fullW, Height: fullH}
	paintInfo.extra.visible = cef.Rect{Width: fullW, Height: fullH}
	paintInfo.extra.content = cef.Rect{X: cntX, Y: cntY, Width: cntW, Height: cntH}

	// 1. Verify Metal GPU publish crops to exact contentArea (60x40) with zero black letterbox pixels.
	ln, err := machframe.Listen()
	if err != nil {
		t.Fatalf("machframe.Listen: %v", err)
	}
	defer ln.Close()

	var ring textureRing
	ring.useReader(1)
	defer ring.clear()

	slot, err := m.publish(uintptr(unsafe.Pointer(&paintInfo)), output.TextureSurface{ID: 1, Port: ln.Name()}, &ring, 1)
	if err != nil {
		t.Fatalf("publish cropped IOSurface: %v", err)
	}
	if slot.width != cntW || slot.height != cntH {
		t.Fatalf("published slot size = %dx%d, want %dx%d", slot.width, slot.height, cntW, cntH)
	}
	gotSurf, err := ln.Receive(slot.id, 1)
	if err != nil {
		t.Fatalf("Receive cropped IOSurface: %v", err)
	}
	defer machframe.Release(gotSurf)

	if gw, gh := m.width(gotSurf), m.height(gotSurf); gw != cntW || gh != cntH {
		t.Fatalf("received IOSurface size = %dx%d, want %dx%d", gw, gh, cntW, cntH)
	}
	if st := m.lock(gotSurf, 1, 0); st != 0 {
		t.Fatalf("IOSurfaceLock read: %d", st)
	}
	dstBase, dstPitch := m.base(gotSurf), int(m.stride(gotSurf))
	dstPix := unsafe.Slice((*byte)(unsafe.Pointer(dstBase)), cntH*dstPitch)
	for y := range cntH {
		for x := range cntW {
			off := y*dstPitch + x*4
			if dstPix[off] != 0x88 || dstPix[off+1] != 0xCC || dstPix[off+2] != 0x33 || dstPix[off+3] != 0xFF {
				m.unlock(gotSurf, 1, 0)
				t.Fatalf("cropped GPU pixel (%d,%d) = %02x,%02x,%02x,%02x, want 88,cc,33,ff",
					x, y, dstPix[off], dstPix[off+1], dstPix[off+2], dstPix[off+3])
			}
		}
	}
	m.unlock(gotSurf, 1, 0)

	// 2. Verify CPU readback pixels() also crops identically to contentArea (60x40).
	var gotCPUW, gotCPUH int
	if err := m.pixels(uintptr(unsafe.Pointer(&paintInfo)), func(bgra []byte, w, h int) {
		gotCPUW, gotCPUH = w, h
		for i := 0; i < len(bgra); i += 4 {
			if bgra[i] != 0x88 || bgra[i+1] != 0xCC || bgra[i+2] != 0x33 || bgra[i+3] != 0xFF {
				t.Fatalf("cropped CPU pixel #%d = %02x,%02x,%02x,%02x, want 88,cc,33,ff",
					i/4, bgra[i], bgra[i+1], bgra[i+2], bgra[i+3])
			}
		}
	}); err != nil {
		t.Fatalf("pixels() readback failed: %v", err)
	}
	if gotCPUW != cntW || gotCPUH != cntH {
		t.Fatalf("pixels() size = %dx%d, want %dx%d", gotCPUW, gotCPUH, cntW, cntH)
	}
}
