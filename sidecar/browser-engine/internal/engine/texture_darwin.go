package engine

import (
	"errors"
	"fmt"
	"image"
	"runtime"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/ebitengine/purego/objc"
	"kephal-browser-engine/internal/output"
	"kephal.dev/machframe"
)

const textureFormat = "iosurface"

// MyGo keeps a displayed IOSurface and three previous Metal frames in
// flight (4 total). Leave room for a 2-frame GUI queue plus 2 producer slots
// so 120 Hz ProMotion bursts do not hit errTextureBusy backpressure.
const textureSlots = 8

const macBGRA = 0x42475241
const macRGBA = 0x52474241

type mtlOrigin struct{ x, y, z uint }
type mtlSize struct{ w, h, d uint }

var (
	macRelease    = objc.RegisterName("release")
	macDesc       = objc.RegisterName("texture2DDescriptorWithPixelFormat:width:height:mipmapped:")
	macTexture    = objc.RegisterName("newTextureWithDescriptor:iosurface:plane:")
	macCommand    = objc.RegisterName("commandBuffer")
	macBlit       = objc.RegisterName("blitCommandEncoder")
	macCopy       = objc.RegisterName("copyFromTexture:toTexture:")
	macCopyRegion = objc.RegisterName("copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:")
	macEnd        = objc.RegisterName("endEncoding")
	macCommit     = objc.RegisterName("commit")
	macWait       = objc.RegisterName("waitUntilCompleted")
	macStatus     = objc.RegisterName("status")
	macDict       = objc.RegisterName("dictionary")
	macSet        = objc.RegisterName("setObject:forKey:")
	macNumber     = objc.RegisterName("numberWithUnsignedInt:")
	macQueue      = objc.RegisterName("newCommandQueue")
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
	msgSend               uintptr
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
	msgSend, err := purego.Dlsym(obj, "objc_msgSend")
	if err != nil {
		return nil
	}
	s.msgSend = msgSend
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

func (s *cefMetal) slotWritable(handle uintptr) bool {
	return handle == 0 || !s.inUse(handle)
}

func (s *cefMetal) close() {
	s.sender.Close()
	s.queue.Send(macRelease)
	s.device.Send(macRelease)
}

func (s *cefMetal) info(info uintptr) (uintptr, uint32, uint32, image.Rectangle, error) {
	if info == 0 {
		return 0, 0, 0, image.Rectangle{}, fmt.Errorf("missing CEF accelerated paint info")
	}
	paint := (*cefAcceleratedPaintInfo)(unsafe.Pointer(info))
	surface := paint.handle
	if surface == 0 {
		return 0, 0, 0, image.Rectangle{}, fmt.Errorf("CEF paint without IOSurface")
	}
	w, h := s.width(surface), s.height(surface)
	if w == 0 || h == 0 || w > 16384 || h > 16384 {
		return 0, 0, 0, image.Rectangle{}, fmt.Errorf("invalid CEF IOSurface size %dx%d", w, h)
	}
	return surface, w, h, paint.contentArea(w, h), nil
}

func (s *cefMetal) copyPaintArea(blit objc.ID, dst, src objc.ID, srcW, srcH uint32, area image.Rectangle) {
	if area.Min.X == 0 && area.Min.Y == 0 && area.Dx() == int(srcW) && area.Dy() == int(srcH) {
		blit.Send(macCopy, src, dst)
		return
	}
	srcOrigin := mtlOrigin{x: uint(area.Min.X), y: uint(area.Min.Y), z: 0}
	srcSize := mtlSize{w: uint(area.Dx()), h: uint(area.Dy()), d: 1}
	dstOrigin := mtlOrigin{x: 0, y: 0, z: 0}
	if runtime.GOARCH == "arm64" {
		// On Darwin ARM64 (AAPCS64), non-HFA structs > 16 bytes (MTLOrigin and
		// MTLSize are 24 bytes each) are passed indirectly by 8-byte pointer in
		// both registers (x5, x6) and spilled stack slots ([sp+16]). Calling
		// objc_msgSend directly via SyscallN avoids purego v0.11.1's
		// bundleStackArgs bug (which copies spilled >16-byte structs by value)
		// and eliminates per-frame reflection allocations.
		purego.SyscallN(
			s.msgSend,
			uintptr(blit),
			uintptr(macCopyRegion),
			uintptr(src), 0, 0,
			uintptr(unsafe.Pointer(&srcOrigin)),
			uintptr(unsafe.Pointer(&srcSize)),
			uintptr(dst), 0, 0,
			uintptr(unsafe.Pointer(&dstOrigin)),
		)
		runtime.KeepAlive(&srcOrigin)
		runtime.KeepAlive(&srcSize)
		runtime.KeepAlive(&dstOrigin)
		return
	}
	// On Darwin amd64 (System V AMD64 ABI), >16-byte structs are classified as
	// MEMORY and passed by value in contiguous 8-byte stack slots, while the
	// 6 scalar/pointer args (blit, sel, src, srcSlice, srcLevel, dst) occupy
	// rdi..r9.
	purego.SyscallN(
		s.msgSend,
		uintptr(blit),
		uintptr(macCopyRegion),
		uintptr(src), 0, 0,
		uintptr(dst),
		uintptr(srcOrigin.x), uintptr(srcOrigin.y), uintptr(srcOrigin.z),
		uintptr(srcSize.w), uintptr(srcSize.h), uintptr(srcSize.d),
		0, 0,
		uintptr(dstOrigin.x), uintptr(dstOrigin.y), uintptr(dstOrigin.z),
	)
}

func (s *cefMetal) publish(info uintptr, peer output.TextureSurface, ring *textureRing, frameID uint64) (*textureSlot, error) {
	src, srcW, srcH, area, err := s.info(info)
	if err != nil {
		return nil, err
	}
	if s.format(src) != macBGRA {
		return nil, fmt.Errorf("CEF IOSurface is not BGRA")
	}
	w, h := uint32(area.Dx()), uint32(area.Dy())
	if w == 0 || h == 0 {
		return nil, fmt.Errorf("empty CEF IOSurface content area")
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
	slot, err := ring.acquire(w, h, s.slotWritable)
	if err != nil {
		return nil, err
	}
	pool := s.pushPool()
	defer s.popPool(pool)
	dstDesc := objc.ID(objc.GetClass("MTLTextureDescriptor")).Send(macDesc, 80, w, h, false)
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
		dst := s.device.Send(macTexture, dstDesc, handle, 0)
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
	srcDesc := dstDesc
	if srcW != w || srcH != h {
		srcDesc = objc.ID(objc.GetClass("MTLTextureDescriptor")).Send(macDesc, 80, srcW, srcH, false)
	}
	input := s.device.Send(macTexture, srcDesc, src, 0)
	if input == 0 {
		return nil, fmt.Errorf("open CEF IOSurface in Metal")
	}
	defer input.Send(macRelease)
	command := s.queue.Send(macCommand)
	blit := command.Send(macBlit)
	if blit == 0 {
		return nil, fmt.Errorf("create Metal browser blit command")
	}
	s.copyPaintArea(blit, objc.ID(slot.resource), input, srcW, srcH, area)
	blit.Send(macEnd)
	command.Send(macCommit)
	command.Send(macWait)
	if command.Send(macStatus) != 4 {
		return nil, fmt.Errorf("Metal browser blit did not complete")
	}
	if err := s.sender.Send(slot.handle, slot.id, frameID); err != nil {
		if errors.Is(err, machframe.ErrQueueFull) {
			ring.blocked = true
			return nil, errTextureBusy
		}
		return nil, err
	}
	slot.frame = frameID
	return slot, nil
}

func (s *cefMetal) pixels(info uintptr, paint func([]byte, int, int)) error {
	src, srcW, srcH, area, err := s.info(info)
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
	sw, sh := int(srcW), int(srcH)
	x0, y0 := area.Min.X, area.Min.Y
	w, h := area.Dx(), area.Dy()
	if base == 0 || pitch < sw*4 || w <= 0 || h <= 0 || x0 < 0 || y0 < 0 || x0+w > sw || y0+h > sh {
		return fmt.Errorf("invalid browser IOSurface pitch")
	}
	pix := unsafe.Slice((*byte)(unsafe.Pointer(base)), (sh-1)*pitch+sw*4)
	if x0 == 0 && y0 == 0 && w == sw && h == sh && pitch == w*4 && format == macBGRA {
		paint(pix, w, h)
		return nil
	}
	if cap(s.scratch) < w*h*4 {
		s.scratch = make([]byte, w*h*4)
	}
	bgra := s.scratch[:w*h*4]
	for y := range h {
		srcOff := (y0+y)*pitch + x0*4
		copy(bgra[y*w*4:(y+1)*w*4], pix[srcOff:srcOff+w*4])
	}
	if format == macRGBA {
		for i := 0; i < len(bgra); i += 4 {
			bgra[i], bgra[i+2] = bgra[i+2], bgra[i]
		}
	}
	paint(bgra, w, h)
	return nil
}
