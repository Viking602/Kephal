package browser

import (
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"sync"
)

// ShmPool is a zero-CGO cross-process shared memory ring buffer holding
// N contiguous frame slots (typically 3) for a single browser tab.
// Access to the OS-mapped backing slice is guarded by mu so Close() can
// never unmap memory concurrently with a slot copy.
type ShmPool struct {
	ID        uint64
	Name      string
	Width     int
	Height    int
	Stride    int
	Slots     int
	SlotBytes int
	PixelFmt  string // "rgba" (preferred) or "bgra"

	mu     sync.RWMutex
	data   []byte
	closer func() error

	// Preallocated per-slot image headers pointing directly into data (when RGBA)
	// or scratch conversion buffers (when BGRA fallback).
	rgbaHeaders []*image.RGBA
}

func initShmPool(id uint64, name string, width, height, stride, slots, slotBytes int, pixelFmt string, data []byte, closer func() error) (*ShmPool, error) {
	if width <= 0 || height <= 0 || slots <= 0 || slotBytes <= 0 {
		if closer != nil {
			_ = closer()
		}
		return nil, errors.New("invalid shared memory frame pool geometry")
	}
	if stride <= 0 {
		stride = width * 4
	}
	need := slots * slotBytes
	if stride < width*4 || slotBytes < stride*height || len(data) < need {
		if closer != nil {
			_ = closer()
		}
		return nil, fmt.Errorf("shared memory mapping too small: got %d, need %d", len(data), need)
	}
	if pixelFmt == "" {
		pixelFmt = "rgba"
	}
	p := &ShmPool{
		ID:          id,
		Name:        name,
		Width:       width,
		Height:      height,
		Stride:      stride,
		Slots:       slots,
		SlotBytes:   slotBytes,
		PixelFmt:    pixelFmt,
		data:        data,
		closer:      closer,
		rgbaHeaders: make([]*image.RGBA, slots),
	}
	rect := image.Rect(0, 0, width, height)
	if pixelFmt == "rgba" && stride == width*4 {
		for i := range slots {
			off := i * slotBytes
			p.rgbaHeaders[i] = &image.RGBA{
				Pix:    data[off : off+stride*height],
				Stride: stride,
				Rect:   rect,
			}
		}
	}
	return p, nil
}

// SlotImage returns a zero-allocation *image.RGBA view for slot.
// Callers passing pixels to async UI/GPU renderers (such as mygo's ui.Bitmap,
// which aliases Pix without copying) MUST use CopySlotTo instead so unmapping
// the SHM pool on resize/close cannot trigger an access violation.
func (p *ShmPool) SlotImage(slot int) (*image.RGBA, error) {
	if p == nil {
		return nil, errors.New("shared memory pool is closed")
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.data == nil {
		return nil, errors.New("shared memory pool is closed")
	}
	if slot < 0 || slot >= p.Slots {
		return nil, fmt.Errorf("slot %d out of range [0,%d)", slot, p.Slots)
	}
	if p.PixelFmt == "rgba" && p.Stride == p.Width*4 {
		return p.rgbaHeaders[slot], nil
	}
	if p.rgbaHeaders[slot] == nil {
		p.rgbaHeaders[slot] = image.NewRGBA(image.Rect(0, 0, p.Width, p.Height))
	}
	off := slot * p.SlotBytes
	dst := p.rgbaHeaders[slot].Pix
	rowBytes := p.Width * 4
	if p.PixelFmt == "bgra" {
		if p.Stride == rowBytes {
			swizzleBGRAToRGBA(dst[:rowBytes*p.Height], p.data[off:off+rowBytes*p.Height])
		} else {
			for y := 0; y < p.Height; y++ {
				srcRow := p.data[off+y*p.Stride : off+y*p.Stride+rowBytes]
				dstRow := dst[y*rowBytes : (y+1)*rowBytes]
				swizzleBGRAToRGBA(dstRow, srcRow)
			}
		}
	} else {
		for y := 0; y < p.Height; y++ {
			copy(dst[y*rowBytes:(y+1)*rowBytes], p.data[off+y*p.Stride:off+y*p.Stride+rowBytes])
		}
	}
	return p.rgbaHeaders[slot], nil
}

// CopySlotTo safely copies (and swizzles BGRA->RGBA if needed) slot pixels out of
// OS-mapped shared memory into a Go-heap-owned *image.RGBA while holding p.mu.RLock.
// If dst matches the slot dimensions it is reused in-place with zero allocations;
// otherwise a new *image.RGBA of the exact slot geometry is returned.
func (p *ShmPool) CopySlotTo(slot int, dst *image.RGBA) (*image.RGBA, error) {
	if p == nil {
		return nil, errors.New("shared memory pool is closed")
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.data == nil {
		return nil, errors.New("shared memory pool is closed")
	}
	if slot < 0 || slot >= p.Slots {
		return nil, fmt.Errorf("slot %d out of range [0,%d)", slot, p.Slots)
	}
	w, h := p.Width, p.Height
	rowBytes := w * 4
	need := rowBytes * h
	if dst == nil || dst.Rect.Dx() != w || dst.Rect.Dy() != h || dst.Stride != rowBytes || len(dst.Pix) < need {
		dst = image.NewRGBA(image.Rect(0, 0, w, h))
	}
	off := slot * p.SlotBytes
	if p.PixelFmt == "bgra" {
		if p.Stride == rowBytes {
			swizzleBGRAToRGBA(dst.Pix[:need], p.data[off:off+need])
		} else {
			for y := 0; y < h; y++ {
				srcRow := p.data[off+y*p.Stride : off+y*p.Stride+rowBytes]
				dstRow := dst.Pix[y*rowBytes : (y+1)*rowBytes]
				swizzleBGRAToRGBA(dstRow, srcRow)
			}
		}
	} else if p.Stride == rowBytes {
		copy(dst.Pix[:need], p.data[off:off+need])
	} else {
		for y := 0; y < h; y++ {
			copy(dst.Pix[y*rowBytes:(y+1)*rowBytes], p.data[off+y*p.Stride:off+y*p.Stride+rowBytes])
		}
	}
	return dst, nil
}

// swizzleBGRAToRGBA converts 32-bit BGRA pixels into RGBA (symmetric) using
// unrolled 64-bit word loads/stores (8 pixels / 32 bytes per iteration) in
// 100% safe pure Go with bounds-check elimination.
func swizzleBGRAToRGBA(dst, src []byte) {
	n := min(len(dst), len(src)) &^ 3
	if n == 0 {
		return
	}
	dst = dst[:n]
	src = src[:n]
	_ = dst[n-1]
	_ = src[n-1]

	const (
		maskGA = uint64(0xFF00FF00FF00FF00)
		maskR  = uint64(0x00FF000000FF0000)
		maskB  = uint64(0x000000FF000000FF)
	)
	i := 0
	for limit := n &^ 31; i < limit; i += 32 {
		v0 := binary.LittleEndian.Uint64(src[i:])
		v1 := binary.LittleEndian.Uint64(src[i+8:])
		v2 := binary.LittleEndian.Uint64(src[i+16:])
		v3 := binary.LittleEndian.Uint64(src[i+24:])
		binary.LittleEndian.PutUint64(dst[i:], (v0&maskGA)|((v0&maskR)>>16)|((v0&maskB)<<16))
		binary.LittleEndian.PutUint64(dst[i+8:], (v1&maskGA)|((v1&maskR)>>16)|((v1&maskB)<<16))
		binary.LittleEndian.PutUint64(dst[i+16:], (v2&maskGA)|((v2&maskR)>>16)|((v2&maskB)<<16))
		binary.LittleEndian.PutUint64(dst[i+24:], (v3&maskGA)|((v3&maskR)>>16)|((v3&maskB)<<16))
	}
	for ; i+8 <= n; i += 8 {
		v := binary.LittleEndian.Uint64(src[i:])
		binary.LittleEndian.PutUint64(dst[i:], (v&maskGA)|((v&maskR)>>16)|((v&maskB)<<16))
	}
	for ; i < n; i += 4 {
		b := src[i]
		g := src[i+1]
		r := src[i+2]
		a := src[i+3]
		dst[i] = r
		dst[i+1] = g
		dst[i+2] = b
		dst[i+3] = a
	}
}

// RawSlotBytes returns the writable backing slice of slot (used by producers & tests).
func (p *ShmPool) RawSlotBytes(slot int) ([]byte, error) {
	if p == nil {
		return nil, errors.New("shared memory pool is closed")
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.data == nil {
		return nil, errors.New("shared memory pool is closed")
	}
	if slot < 0 || slot >= p.Slots {
		return nil, fmt.Errorf("slot %d out of range [0,%d)", slot, p.Slots)
	}
	off := slot * p.SlotBytes
	return p.data[off : off+p.SlotBytes], nil
}

// Close unmaps the shared memory region and releases OS handles safely under p.mu.
func (p *ShmPool) Close() error {
	if p == nil {
		return nil
	}
	p.mu.Lock()
	c := p.closer
	p.closer = nil
	p.data = nil
	p.mu.Unlock()
	if c == nil {
		return nil
	}
	return c()
}
