package engine

import (
	"fmt"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/ebitengine/purego/objc"
	"vortex-browser-engine/internal/output"
	"vortex.dev/machframe"
)

const textureFormat = "iosurface"

// MyGo keeps a displayed IOSurface and three previous Metal frames in
// flight (4 total). Leave room for a 2-frame GUI queue plus 2 producer slots
// so 120 Hz ProMotion bursts do not hit errTextureBusy backpressure.
const textureSlots = 8

const macBGRA = 0x42475241
const macRGBA = 0x52474241

var (
	macRelease = objc.RegisterName("release")
	macDesc    = objc.RegisterName("texture2DDescriptorWithPixelFormat:width:height:mipmapped:")
	macTexture = objc.RegisterName("newTextureWithDescriptor:iosurface:plane:")
	macCommand = objc.RegisterName("commandBuffer")
	macBlit    = objc.RegisterName("blitCommandEncoder")
	macCopy    = objc.RegisterName("copyFromTexture:toTexture:")
	macEnd     = objc.RegisterName("endEncoding")
	macCommit  = objc.RegisterName("commit")
	macWait    = objc.RegisterName("waitUntilCompleted")
	macStatus  = objc.RegisterName("status")
	macDict    = objc.RegisterName("dictionary")
	macSet     = objc.RegisterName("setObject:forKey:")
	macNumber  = objc.RegisterName("numberWithUnsignedInt:")
	macQueue   = objc.RegisterName("newCommandQueue")
)

type cefMetal struct {
	device, queue         objc.ID
	sender                machframe.Sender
	portName              string
	scratch               []byte
	keys                  [4]uintptr
	width, height, format func(uintptr) uint32
	stride                func(uintptr) uintptr
	base                  func(uintptr) uintptr
	inUse                 func(uintptr) bool
	create                func(objc.ID) uintptr
	lock, unlock          func(uintptr, uint32, uintptr) int32
	pushPool              func() uintptr
	popPool               func(uintptr)
}

func newAcceleratedSource() acceleratedSource {
	if !machframe.Available() {
		return nil
	}
	const root = "/System/Library/Frameworks/"
	metal, err := purego.Dlopen(root+"Metal.framework/Metal", purego.RTLD_NOW|purego.RTLD_GLOBAL)
	if err != nil {
		return nil
	}
	io, err := purego.Dlopen(root+"IOSurface.framework/IOSurface", purego.RTLD_NOW|purego.RTLD_GLOBAL)
	if err != nil {
		return nil
	}
	obj, err := purego.Dlopen("/usr/lib/libobjc.A.dylib", purego.RTLD_NOW|purego.RTLD_GLOBAL)
	if err != nil {
		return nil
	}
	s := &cefMetal{}
	var defaultDevice func() objc.ID
	for _, f := range []struct {
		lib    uintptr
		name   string
		target any
	}{
		{metal, "MTLCreateSystemDefaultDevice", &defaultDevice},
		{obj, "objc_autoreleasePoolPush", &s.pushPool},
		{obj, "objc_autoreleasePoolPop", &s.popPool},
		{io, "IOSurfaceCreate", &s.create},
		{io, "IOSurfaceGetWidth", &s.width},
		{io, "IOSurfaceGetHeight", &s.height},
		{io, "IOSurfaceGetPixelFormat", &s.format},
		{io, "IOSurfaceGetBaseAddress", &s.base},
		{io, "IOSurfaceGetBytesPerRow", &s.stride},
		{io, "IOSurfaceIsInUse", &s.inUse},
		{io, "IOSurfaceLock", &s.lock},
		{io, "IOSurfaceUnlock", &s.unlock},
	} {
		sym, err := purego.Dlsym(f.lib, f.name)
		if err != nil {
			return nil
		}
		purego.RegisterFunc(f.target, sym)
	}
	for i, name := range [...]string{"kIOSurfaceWidth", "kIOSurfaceHeight", "kIOSurfaceBytesPerElement", "kIOSurfacePixelFormat"} {
		p, err := purego.Dlsym(io, name)
		if err != nil {
			return nil
		}
		s.keys[i] = *(*uintptr)(unsafe.Pointer(p))
	}
	s.device = defaultDevice()
	s.queue = s.device.Send(macQueue)
	if s.queue == 0 {
		s.close()
		return nil
	}
	return s
}

func (s *cefMetal) adapterLUID() string { return "" }

func (s *cefMetal) close() {
	s.sender.Close()
	s.queue.Send(macRelease)
	s.device.Send(macRelease)
}

func (s *cefMetal) info(info uintptr) (uintptr, uint32, uint32, error) {
	// CEF 158 cef_accelerated_paint_info_t begins with size_t and IOSurfaceRef.
	surface := (*[2]uintptr)(unsafe.Pointer(info))[1]
	if surface == 0 {
		return 0, 0, 0, fmt.Errorf("CEF paint without IOSurface")
	}
	w, h := s.width(surface), s.height(surface)
	if w == 0 || h == 0 || w > 16384 || h > 16384 {
		return 0, 0, 0, fmt.Errorf("invalid CEF IOSurface size %dx%d", w, h)
	}
	return surface, w, h, nil
}

func (s *cefMetal) publish(info uintptr, peer output.TextureSurface, ring *textureRing, frameID uint64) (*textureSlot, error) {
	src, w, h, err := s.info(info)
	if err != nil {
		return nil, err
	}
	if s.format(src) != macBGRA {
		return nil, fmt.Errorf("CEF IOSurface is not BGRA")
	}
	if s.portName != peer.Port {
		s.sender.Close()
		s.sender, err = machframe.Dial(peer.Port)
		s.portName = ""
		if err != nil {
			return nil, err
		}
		s.portName = peer.Port
	}
	slot, err := ring.acquire(w, h, func(h uintptr) bool { return !s.inUse(h) })
	if err != nil {
		return nil, err
	}
	pool := s.pushPool()
	defer s.popPool(pool)
	desc := objc.ID(objc.GetClass("MTLTextureDescriptor")).Send(macDesc, 80, w, h, false)
	if slot.handle == 0 {
		dict := objc.ID(objc.GetClass("NSMutableDictionary")).Send(macDict)
		n := objc.ID(objc.GetClass("NSNumber"))
		for i, value := range [...]uint32{w, h, 4, macBGRA} {
			dict.Send(macSet, n.Send(macNumber, value), s.keys[i])
		}
		handle := s.create(dict)
		if handle == 0 {
			return nil, fmt.Errorf("allocate browser IOSurface")
		}
		dst := s.device.Send(macTexture, desc, handle, 0)
		if dst == 0 {
			machframe.Release(handle)
			return nil, fmt.Errorf("create Metal texture for browser IOSurface")
		}
		slot.handle, slot.resource = handle, uintptr(dst)
		slot.release = func() {
			dst.Send(macRelease)
			machframe.Release(handle)
		}
	}
	input := s.device.Send(macTexture, desc, src, 0)
	if input == 0 {
		return nil, fmt.Errorf("open CEF IOSurface in Metal")
	}
	defer input.Send(macRelease)
	command := s.queue.Send(macCommand)
	blit := command.Send(macBlit)
	if blit == 0 {
		return nil, fmt.Errorf("create Metal browser blit command")
	}
	blit.Send(macCopy, input, slot.resource)
	blit.Send(macEnd)
	command.Send(macCommit)
	command.Send(macWait)
	if command.Send(macStatus) != 4 {
		return nil, fmt.Errorf("Metal browser blit did not complete")
	}
	if err := s.sender.Send(slot.handle, slot.id, frameID); err != nil {
		return nil, err
	}
	slot.frame = frameID
	return slot, nil
}

func (s *cefMetal) pixels(info uintptr, paint func([]byte, int, int)) error {
	src, width, height, err := s.info(info)
	if err != nil {
		return err
	}
	format := s.format(src)
	if format != macBGRA && format != macRGBA {
		return fmt.Errorf("unsupported browser IOSurface format %#x", format)
	}
	const readOnly = 1
	if status := s.lock(src, readOnly, 0); status != 0 {
		return fmt.Errorf("lock browser IOSurface: %d", status)
	}
	defer s.unlock(src, readOnly, 0)
	base, pitch := s.base(src), int(s.stride(src))
	w, h := int(width), int(height)
	if base == 0 || pitch < w*4 {
		return fmt.Errorf("invalid browser IOSurface pitch")
	}
	pix := unsafe.Slice((*byte)(unsafe.Pointer(base)), (h-1)*pitch+w*4)
	if pitch == w*4 && format == macBGRA {
		paint(pix, w, h)
		return nil
	}
	if cap(s.scratch) < w*h*4 {
		s.scratch = make([]byte, w*h*4)
	}
	bgra := s.scratch[:w*h*4]
	for y := range h {
		copy(bgra[y*w*4:], pix[y*pitch:y*pitch+w*4])
	}
	if format == macRGBA {
		for i := 0; i < len(bgra); i += 4 {
			bgra[i], bgra[i+2] = bgra[i+2], bgra[i]
		}
	}
	paint(bgra, w, h)
	return nil
}
