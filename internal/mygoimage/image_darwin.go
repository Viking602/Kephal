//go:build darwin

package kephalimage

import (
	"runtime"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/ebitengine/purego/objc"
	"github.com/egoist/mygo/internal/imagesrc"
	"github.com/egoist/mygo/internal/scene"
)

// metalInFlight keeps previously displayed IOSurfaces retained and marked
// in-use while MyGo's triple-buffered Metal command buffers finish reading them.
const metalInFlight = 3

var ioSurfaceAPI struct {
	once                                           sync.Once
	retain, release                                uintptr
	lock, unlock, base, bytesPerRow, width, height uintptr
	pixelFormat                                    uintptr
	incrementUse, decrementUse                     uintptr
}

func loadIOSurface() bool {
	s := &ioSurfaceAPI
	s.once.Do(func() {
		cf, err := purego.Dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", purego.RTLD_NOW|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		io, err := purego.Dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", purego.RTLD_NOW|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		for _, f := range []struct {
			lib  uintptr
			name string
			p    *uintptr
		}{
			{cf, "CFRetain", &s.retain},
			{cf, "CFRelease", &s.release},
			{io, "IOSurfaceLock", &s.lock},
			{io, "IOSurfaceUnlock", &s.unlock},
			{io, "IOSurfaceGetBaseAddress", &s.base},
			{io, "IOSurfaceGetBytesPerRow", &s.bytesPerRow},
			{io, "IOSurfaceGetWidth", &s.width},
			{io, "IOSurfaceGetHeight", &s.height},
			{io, "IOSurfaceGetPixelFormat", &s.pixelFormat},
			{io, "IOSurfaceIncrementUseCount", &s.incrementUse},
			{io, "IOSurfaceDecrementUseCount", &s.decrementUse},
		} {
			if *f.p, err = purego.Dlsym(f.lib, f.name); err != nil {
				*f.p = 0
			}
		}
	})
	return s.retain != 0 && s.release != 0 && s.width != 0 && s.height != 0
}

func retainIOSurface(surface uintptr) {
	if surface != 0 && loadIOSurface() {
		purego.SyscallN(ioSurfaceAPI.retain, surface)
		if ioSurfaceAPI.incrementUse != 0 {
			purego.SyscallN(ioSurfaceAPI.incrementUse, surface)
		}
	}
}

func releaseIOSurface(surface uintptr) {
	if surface != 0 && loadIOSurface() {
		if ioSurfaceAPI.decrementUse != 0 {
			purego.SyscallN(ioSurfaceAPI.decrementUse, surface)
		}
		purego.SyscallN(ioSurfaceAPI.release, surface)
	}
}

func ioSurfaceSize(surface uintptr) (int, int) {
	if surface == 0 || !loadIOSurface() {
		return 0, 0
	}
	w, _, _ := purego.SyscallN(ioSurfaceAPI.width, surface)
	h, _, _ := purego.SyscallN(ioSurfaceAPI.height, surface)
	return int(w), int(h)
}

const ioSurfaceFormatBGRA = 0x42475241

// readIOSurface copies a BGRA IOSurface into premultiplied RGBA rows as a
// fallback for MyGo's software renderer or window Capture().
func readIOSurface(surface uintptr) []byte {
	if surface == 0 || !loadIOSurface() {
		return nil
	}
	w, h := ioSurfaceSize(surface)
	if f, _, _ := purego.SyscallN(ioSurfaceAPI.pixelFormat, surface); f != ioSurfaceFormatBGRA || w <= 0 || h <= 0 {
		return make([]byte, max(0, 4*w*h))
	}
	const readOnly = 1
	purego.SyscallN(ioSurfaceAPI.lock, surface, readOnly, 0)
	defer purego.SyscallN(ioSurfaceAPI.unlock, surface, readOnly, 0)
	base, _, _ := purego.SyscallN(ioSurfaceAPI.base, surface)
	stride, _, _ := purego.SyscallN(ioSurfaceAPI.bytesPerRow, surface)
	if base == 0 || int(stride) < 4*w {
		return make([]byte, 4*w*h)
	}
	src := unsafe.Slice(*(**byte)(unsafe.Pointer(&base)), int(stride)*h)
	out := make([]byte, 4*w*h)
	for y := range h {
		row, dst := src[y*int(stride):], out[4*w*y:]
		for x := range w {
			dst[4*x], dst[4*x+1], dst[4*x+2], dst[4*x+3] = row[4*x+2], row[4*x+1], row[4*x], row[4*x+3]
		}
	}
	return out
}

var (
	selMTLDesc    = objc.RegisterName("texture2DDescriptorWithPixelFormat:width:height:mipmapped:")
	selMTLUsage   = objc.RegisterName("setUsage:")
	selMTLTexture = objc.RegisterName("newTextureWithDescriptor:iosurface:plane:")
)

func wrapMetalIOSurface(device, surface uintptr, w, h int) uintptr {
	if device == 0 || surface == 0 || w <= 0 || h <= 0 {
		return 0
	}
	const pixelFormatBGRA8Unorm, usageShaderRead = 80, 1
	desc := objc.ID(objc.GetClass("MTLTextureDescriptor")).Send(selMTLDesc, pixelFormatBGRA8Unorm, w, h, false)
	if desc == 0 {
		return 0
	}
	desc.Send(selMTLUsage, usageShaderRead)
	return uintptr(objc.ID(device).Send(selMTLTexture, desc, surface, 0))
}

type ioSurfaceState struct {
	shown uintptr
	past  [metalInFlight]uintptr
	w, h  int
}

func (st *ioSurfaceState) GPUTexture(api scene.GPUAPI, device uintptr) uintptr {
	if api != scene.Metal || st.shown == 0 || st.w <= 0 || st.h <= 0 {
		return 0
	}
	return wrapMetalIOSurface(device, st.shown, st.w, st.h)
}

func (st *ioSurfaceState) release() {
	releaseIOSurface(st.shown)
	st.shown = 0
	for i, s := range st.past {
		releaseIOSurface(s)
		st.past[i] = 0
	}
}

// SharedIOSurface adapts a CEF IOSurfaceRef to MyGo's retained scene image on
// the UI thread without calling Services.Invalidate(), avoiding full s.view()
// rebuilds on every video/scroll frame.
type SharedIOSurface struct {
	imagesrc.Mark
	img   *scene.Image
	state *ioSurfaceState
}

func NewSharedIOSurface() *SharedIOSurface {
	imagesrc.Enable()
	st := &ioSurfaceState{}
	s := &SharedIOSurface{state: st}
	runtime.AddCleanup(s, func(st *ioSurfaceState) { st.release() }, st)
	return s
}

func (s *SharedIOSurface) Update(surface uintptr, w, h int) bool {
	if s == nil || surface == 0 || !loadIOSurface() {
		return false
	}
	if w <= 0 || h <= 0 {
		w, h = ioSurfaceSize(surface)
		if w <= 0 || h <= 0 {
			return false
		}
	}
	retainIOSurface(surface)
	st := s.state
	releaseIOSurface(st.past[0])
	copy(st.past[:], st.past[1:])
	st.past[metalInFlight-1] = st.shown
	st.shown, st.w, st.h = surface, w, h
	if s.img == nil {
		s.img = scene.NewImageRGBA(w, h, nil)
		s.img.Restore = func() []byte { return readIOSurface(st.shown) }
		s.img.GPU = st
	} else {
		s.img.W, s.img.H = w, h
		s.img.Pix = nil
		s.img.Changed()
	}
	return true
}

func (s *SharedIOSurface) SizeMatches(w, h int) bool {
	return s != nil && s.img != nil && s.img.W == w && s.img.H == h
}

func (s *SharedIOSurface) Size() (float32, float32) {
	if s == nil || s.img == nil {
		return 0, 0
	}
	return float32(s.img.W), float32(s.img.H)
}

func (s *SharedIOSurface) Frame(any, func()) *scene.Image {
	if s == nil {
		return nil
	}
	return s.img
}
