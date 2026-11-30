package engine

import (
	"errors"
	"sync/atomic"

	"vortex-browser-engine/internal/output"
)

// These frames are produced and acknowledged on the CEF UI thread. A slot is
// leased until the GUI replaces or drops the image that samples it.
var errTextureBusy = errors.New("no free browser texture")
var nextTextureSlot atomic.Uint64

type textureSlot struct {
	handle   uintptr
	id       uint64
	width    uint32
	height   uint32
	frame    uint64
	usedSeq  uint64
	release  func()
	resource uintptr
	mutex    uintptr
}

type textureRing struct {
	slots   [textureSlots]textureSlot
	reader  uint64
	seq     uint64
	blocked bool
}

func (r *textureRing) useReader(id uint64) {
	if id != 0 && id != r.reader {
		r.clear()
		r.reader = id
	}
}

func (r *textureRing) releaseIdle() {
	for i := range r.slots {
		if r.slots[i].frame == 0 {
			r.slots[i].close()
		}
	}
}

func (r *textureRing) hasFree() bool {
	return r.hasFreeExcluding(0)
}

func (r *textureRing) hasWritable(writable func(uintptr) bool) bool {
	for i := range r.slots {
		slot := &r.slots[i]
		if slot.frame == 0 && (slot.handle == 0 || writable == nil || writable(slot.handle)) {
			return true
		}
	}
	return false
}

func (r *textureRing) hasFreeExcluding(skipMask uint32) bool {
	for i := range r.slots {
		if skipMask&(1<<uint(i)) == 0 && r.slots[i].frame == 0 {
			return true
		}
	}
	return false
}

func (r *textureRing) acquire(w, h uint32, writable func(uintptr) bool) (*textureSlot, error) {
	slot, _, err := r.acquireFiltered(w, h, writable, 0)
	return slot, err
}

func (r *textureRing) acquireFiltered(w, h uint32, writable func(uintptr) bool, skipMask uint32) (*textureSlot, int, error) {
	bestEmptyIdx := -1
	bestMatchIdx := -1
	bestOtherIdx := -1
	for i := range r.slots {
		if skipMask&(1<<uint(i)) != 0 {
			continue
		}
		slot := &r.slots[i]
		if slot.frame != 0 || (slot.handle != 0 && writable != nil && !writable(slot.handle)) {
			continue
		}
		if slot.handle == 0 {
			if bestEmptyIdx < 0 {
				bestEmptyIdx = i
			}
			continue
		}
		if slot.width == w && slot.height == h {
			if bestMatchIdx < 0 || slot.usedSeq < r.slots[bestMatchIdx].usedSeq {
				bestMatchIdx = i
			}
			continue
		}
		if bestOtherIdx < 0 || slot.usedSeq < r.slots[bestOtherIdx].usedSeq {
			bestOtherIdx = i
		}
	}
	if bestEmptyIdx >= 0 {
		slot := &r.slots[bestEmptyIdx]
		r.seq++
		slot.usedSeq = r.seq
		slot.id, slot.width, slot.height = nextTextureSlot.Add(1), w, h
		return slot, bestEmptyIdx, nil
	}
	if bestMatchIdx >= 0 {
		slot := &r.slots[bestMatchIdx]
		r.seq++
		slot.usedSeq = r.seq
		return slot, bestMatchIdx, nil
	}
	if bestOtherIdx >= 0 {
		slot := &r.slots[bestOtherIdx]
		slot.close()
		r.seq++
		slot.usedSeq = r.seq
		slot.id, slot.width, slot.height = nextTextureSlot.Add(1), w, h
		return slot, bestOtherIdx, nil
	}
	r.blocked = true
	return nil, -1, errTextureBusy
}

func (r *textureRing) read(client, pool, frame uint64) bool {
	if client != r.reader || frame == 0 {
		return false
	}
	for i := range r.slots {
		slot := &r.slots[i]
		if slot.id == pool && slot.frame == frame {
			slot.frame = 0
			wasBlocked := r.blocked
			r.blocked = false
			return wasBlocked
		}
	}
	return false
}

func (s *textureSlot) close() {
	if s.release != nil {
		s.release()
	}
	*s = textureSlot{}
}

func (r *textureRing) clear() {
	for i := range r.slots {
		r.slots[i].close()
	}
	r.blocked = false
}

type acceleratedSource interface {
	adapterLUID() string
	slotWritable(handle uintptr) bool
	publish(info uintptr, peer output.TextureSurface, ring *textureRing, frameID uint64) (*textureSlot, error)
	pixels(info uintptr, paint func(bgra []byte, w, h int)) error
	close()
}
