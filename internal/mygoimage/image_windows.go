package kephalimage

import (
	"fmt"
	"sync/atomic"
	"syscall"
	"unsafe"

	"github.com/egoist/mygo/internal/gpu/d3d11/device"
	"github.com/egoist/mygo/internal/imagesrc"
	"github.com/egoist/mygo/internal/scene"
	"golang.org/x/sys/windows"
)

// MyGo v0.10 uses a low, increasing NativeID counter for Media Foundation.
// Kephal uses the upper half of the namespace for its own shared textures.
var nextTextureStream atomic.Uint64

func NewTextureStream() uint64 { return nextTextureStream.Add(1)<<32 | (1 << 63) }

// SharedBGRA adapts a keyed-mutex D3D11 texture to MyGo's image source.
// It is updated on the UI thread, and its caller owns the texture handle.
type SharedBGRA struct {
	imagesrc.Mark
	img      scene.Image
	surface  scene.Surface
	fallback func()
}

func (s *SharedBGRA) Update(handle uintptr, id uint64, w, h int, fallback func()) {
	imagesrc.Enable()
	s.img.W, s.img.H = w, h
	s.surface = scene.Surface{Format: scene.SurfaceBGRA, Native: handle, NativeID: id}
	s.img.Surface = &s.surface
	s.fallback = fallback
	if s.img.Restore == nil {
		s.img.Restore = func() []byte {
			if s.fallback != nil {
				s.fallback()
			}
			return nil
		}
	}
	s.img.Changed()
}

func (s *SharedBGRA) SizeMatches(w, h int) bool {
	return s != nil && s.img.W == w && s.img.H == h
}

func (s *SharedBGRA) Size() (float32, float32) {
	return float32(s.img.W), float32(s.img.H)
}

func (s *SharedBGRA) Frame(any, func()) *scene.Image { return &s.img }

// TextureProbe uses the same default adapter selection as MyGo's renderer.
// The surface connection uses it once per new handle to detect unsupported
// cross-adapter sharing before displaying the first frame.
type TextureProbe struct {
	device uintptr
	seen   [32]uint64
	next   int
}

var iidDevice1 = windows.GUID{Data1: 0xa04bfb29, Data2: 0x08ef, Data3: 0x43d6, Data4: [8]byte{0xa4, 0x9c, 0xa9, 0xbd, 0xbd, 0xcb, 0xe6, 0x86}}
var iidTexture2D = windows.GUID{Data1: 0x6f15aaf2, Data2: 0xd208, Data3: 0x4e89, Data4: [8]byte{0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c}}

func NewTextureProbe() *TextureProbe {
	dev, context, _, err := device.New()
	if err != nil {
		return nil
	}
	defer d3dCall(dev, 2)
	defer d3dCall(context, 2)
	probe := &TextureProbe{}
	d3dCall(dev, 0, uintptr(unsafe.Pointer(&iidDevice1)), uintptr(unsafe.Pointer(&probe.device)))
	if probe.device == 0 {
		return nil
	}
	return probe
}

func (p *TextureProbe) Check(handle uintptr, id uint64) error {
	for _, old := range p.seen {
		if old == id {
			return nil
		}
	}
	var texture uintptr
	status := d3dCall(p.device, 48, handle, uintptr(unsafe.Pointer(&iidTexture2D)), uintptr(unsafe.Pointer(&texture)))
	if int32(status) < 0 || texture == 0 {
		return fmt.Errorf("cannot import browser D3D11 texture on the GUI adapter (%#x)", uint32(status))
	}
	d3dCall(texture, 2)
	p.seen[p.next] = id
	p.next = (p.next + 1) % len(p.seen)
	return nil
}

func (p *TextureProbe) Close() { d3dCall(p.device, 2) }

//go:uintptrescapes
func d3dCall(obj, slot uintptr, args ...uintptr) uintptr {
	vtable := *(*uintptr)(unsafe.Pointer(obj))
	fn := *(*uintptr)(unsafe.Pointer(vtable + slot*unsafe.Sizeof(uintptr(0))))
	r, _, _ := syscall.SyscallN(fn, append([]uintptr{obj}, args...)...)
	return r
}
