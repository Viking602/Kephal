package shm

import (
	"encoding/base64"
	"image"
	"image/draw"
	"sync"
	"sync/atomic"

	"vortex-browser-engine/internal/output"
	"vortex-browser-engine/internal/wire"
)

const RingSlots = 3

var nextPoolID atomic.Uint64

type region struct {
	name  string
	data  []byte
	close func() error
}

type activePool struct {
	poolID    uint64
	width     uint32
	height    uint32
	stride    uint32
	format    string
	slotBytes int
	reg       *region
	inFlight  [RingSlots]uint64
	nextSlot  int
}

// TabRing manages a per-tab 3-slot shared memory pixel ring
// compatible with `kephal/internal/browser/shm*.go`.
type TabRing struct {
	tabID  uint64
	shmDir string

	mu       sync.Mutex
	pool     *activePool
	prevPool *activePool
}

func NewTabRing(tabID uint64, shmDir string) *TabRing {
	return &TabRing{tabID: tabID, shmDir: shmDir}
}

func (r *TabRing) AnnounceTo(clientID uint64, hub *output.Hub) {
	r.mu.Lock()
	p := r.pool
	if p == nil {
		r.mu.Unlock()
		return
	}
	msg := wire.EngineMsg{
		Type:      "shm_pool",
		TabID:     r.tabID,
		Pool:      p.poolID,
		ShmName:   p.reg.name,
		Slots:     RingSlots,
		Width:     p.width,
		Height:    p.height,
		Stride:    p.stride,
		SlotBytes: uint64(p.slotBytes),
		PixelFmt:  p.format,
	}
	r.mu.Unlock()
	hub.SendTo(clientID, msg)
}

func (r *TabRing) ForgetReads() {
	r.mu.Lock()
	if r.pool != nil {
		r.pool.inFlight = [RingSlots]uint64{}
	}
	r.mu.Unlock()
}

func (r *TabRing) MarkRead(poolID, frameID uint64) {
	var retired *activePool
	r.mu.Lock()
	if r.pool != nil && r.pool.poolID == poolID {
		for i := range r.pool.inFlight {
			if r.pool.inFlight[i] == frameID {
				r.pool.inFlight[i] = 0
			}
		}
		if r.prevPool != nil {
			retired = r.prevPool
			r.prevPool = nil
		}
	}
	r.mu.Unlock()
	if retired != nil && retired.reg != nil && retired.reg.close != nil {
		_ = retired.reg.close()
	}
}

// Release immediately unmaps and frees the 3-slot SHM buffer (~16-24 MiB)
// when a tab becomes hidden or closes.
func (r *TabRing) Release() {
	r.mu.Lock()
	p := r.pool
	prev := r.prevPool
	r.pool = nil
	r.prevPool = nil
	r.mu.Unlock()
	if p != nil && p.reg != nil && p.reg.close != nil {
		_ = p.reg.close()
	}
	if prev != nil && prev.reg != nil && prev.reg.close != nil {
		_ = prev.reg.close()
	}
}

func (r *TabRing) ensurePoolLocked(width, height uint32, format string, hub *output.Hub) *activePool {
	stride := width * 4
	slotBytes := int(stride) * int(height)
	if slotBytes <= 0 {
		return nil
	}
	if r.pool != nil && r.pool.width == width && r.pool.height == height && r.pool.format == format {
		return r.pool
	}
	if r.prevPool != nil {
		if r.prevPool.reg != nil && r.prevPool.reg.close != nil {
			_ = r.prevPool.reg.close()
		}
		r.prevPool = nil
	}
	if r.pool != nil {
		// Keep the immediately preceding pool open until the GUI acknowledges
		// the new pool (MarkRead) or another resize supersedes it, avoiding
		// ENOENT races on Unix when rapid drags recreate SHM files.
		r.prevPool = r.pool
		r.pool = nil
	}
	poolID := nextPoolID.Add(1)
	reg, err := createRegion(r.shmDir, poolID, slotBytes*RingSlots)
	if err != nil {
		return nil
	}
	p := &activePool{
		poolID:    poolID,
		width:     width,
		height:    height,
		stride:    stride,
		format:    format,
		slotBytes: slotBytes,
		reg:       reg,
	}
	r.pool = p
	hub.SendFrame(wire.EngineMsg{
		Type:      "shm_pool",
		TabID:     r.tabID,
		Pool:      poolID,
		ShmName:   reg.name,
		Slots:     RingSlots,
		Width:     width,
		Height:    height,
		Stride:    stride,
		SlotBytes: uint64(slotBytes),
		PixelFmt:  format,
	})
	return p
}

func pickSlotLocked(p *activePool, frameID uint64) (int, []byte) {
	for offset := 0; offset < RingSlots; offset++ {
		idx := (p.nextSlot + offset) % RingSlots
		if p.inFlight[idx] == 0 {
			p.nextSlot = (idx + 1) % RingSlots
			p.inFlight[idx] = frameID
			start := idx * p.slotBytes
			return idx, p.reg.data[start : start+p.slotBytes]
		}
	}
	// All slots are still being read. Drop this capture instead of tearing
	// pixels from a frame that was already handed to the GUI.
	return 0, nil
}

// PaintBGRA copies CEF's pixels with their original channel order. The GUI
// converts them while copying the slot out, leaving only memcpy on CEF's UI thread.
func (r *TabRing) PaintBGRA(frameID uint64, width, height uint32, scale float32, bgra []byte, hub *output.Hub) {
	slotBytes := int(width) * int(height) * 4
	if slotBytes <= 0 || len(bgra) < slotBytes {
		return
	}
	r.mu.Lock()
	p := r.ensurePoolLocked(width, height, "bgra", hub)
	if p != nil {
		slot, dst := pickSlotLocked(p, frameID)
		if dst == nil {
			r.mu.Unlock()
			return
		}
		copy(dst, bgra[:slotBytes])
		poolID := p.poolID
		r.mu.Unlock()
		hub.SendFrame(wire.EngineMsg{
			Type:    "shm_frame",
			TabID:   r.tabID,
			Pool:    poolID,
			Slot:    uint32(slot),
			FrameID: frameID,
			Width:   width,
			Height:  height,
			Scale:   scale,
		})
		return
	}
	r.mu.Unlock()

	hub.SendFrame(wire.EngineMsg{
		Type:    "cpu_frame",
		TabID:   r.tabID,
		FrameID: frameID,
		Width:   width,
		Height:  height,
		Scale:   scale,
		BgraB64: base64.StdEncoding.EncodeToString(bgra[:slotBytes]),
	})
}

// PaintImage draws any decoded Go `image.Image` (e.g. from CDP screencast)
// directly into a free mapped SHM RGBA slot with zero intermediate RGBA copy.
func (r *TabRing) PaintImage(frameID uint64, scale float32, img image.Image, hub *output.Hub) {
	if img == nil {
		return
	}
	b := img.Bounds()
	w, h := uint32(b.Dx()), uint32(b.Dy())
	if w == 0 || h == 0 {
		return
	}
	r.mu.Lock()
	p := r.ensurePoolLocked(w, h, "rgba", hub)
	if p != nil {
		slot, dst := pickSlotLocked(p, frameID)
		if dst == nil {
			r.mu.Unlock()
			return
		}
		dstImg := &image.RGBA{
			Pix:    dst,
			Stride: int(p.stride),
			Rect:   image.Rect(0, 0, int(w), int(h)),
		}
		if srcRGBA, ok := img.(*image.RGBA); ok && srcRGBA.Stride == dstImg.Stride && srcRGBA.Rect == dstImg.Rect {
			copy(dst, srcRGBA.Pix)
		} else {
			draw.Draw(dstImg, dstImg.Rect, img, b.Min, draw.Src)
		}
		poolID := p.poolID
		r.mu.Unlock()
		hub.SendFrame(wire.EngineMsg{
			Type:    "shm_frame",
			TabID:   r.tabID,
			Pool:    poolID,
			Slot:    uint32(slot),
			FrameID: frameID,
			Width:   w,
			Height:  h,
			Scale:   scale,
		})
		return
	}
	r.mu.Unlock()

	// Fallback to base64 BGRA frame
	tmp := image.NewRGBA(image.Rect(0, 0, int(w), int(h)))
	draw.Draw(tmp, tmp.Rect, img, b.Min, draw.Src)
	bgra := make([]byte, len(tmp.Pix))
	bgraToRGBA(tmp.Pix, bgra) // RGBA <-> BGRA swizzle is symmetric
	hub.SendFrame(wire.EngineMsg{
		Type:    "cpu_frame",
		TabID:   r.tabID,
		FrameID: frameID,
		Width:   w,
		Height:  h,
		Scale:   scale,
		BgraB64: base64.StdEncoding.EncodeToString(bgra),
	})
}

func bgraToRGBA(src, dst []byte) {
	for i := 0; i+3 < len(src) && i+3 < len(dst); i += 4 {
		dst[i] = src[i+2]
		dst[i+1] = src[i+1]
		dst[i+2] = src[i]
		dst[i+3] = src[i+3]
	}
}
