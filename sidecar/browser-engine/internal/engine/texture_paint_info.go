package engine

import (
	"image"
	"unsafe"

	"vortex-browser-engine/internal/cef"
)

// cefAcceleratedPaintInfo matches the prefix of CEF 158's
// cef_accelerated_paint_info_t through extra.content_rect on 64-bit
// Windows (HANDLE) and macOS (IOSurfaceRef).
type cefAcceleratedPaintInfo struct {
	size   uintptr
	handle uintptr
	format int32
	extra  struct {
		size      uintptr
		timestamp uint64
		codedSize cef.Size
		visible   cef.Rect
		content   cef.Rect
	}
}

// CEF can letterbox the captured page into a new texture while its compositor
// catches up to a viewport resize. Copy the page area so those bars never reach the GUI.
func (p *cefAcceleratedPaintInfo) contentArea(width, height uint32) image.Rectangle {
	bounds := image.Rect(0, 0, int(width), int(height))
	if p == nil || p.size < unsafe.Sizeof(*p) || p.extra.size < unsafe.Sizeof(p.extra) {
		return bounds
	}
	area := func(r cef.Rect) image.Rectangle {
		x, y := int(r.X), int(r.Y)
		return image.Rectangle{Min: image.Pt(x, y), Max: image.Pt(x+int(r.Width), y+int(r.Height))}
	}
	visible := area(p.extra.visible).Intersect(bounds)
	if visible.Empty() {
		visible = bounds
	}
	if content := area(p.extra.content).Intersect(visible); !content.Empty() {
		return content
	}
	return visible
}
