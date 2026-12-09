package embedded

import (
	"image"
	"math"
	"runtime"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	wicCOM = windows.NewLazySystemDLL("ole32.dll")
	wicDLL = windows.NewLazySystemDLL("windowscodecs.dll")

	wicCoInitialize        = wicCOM.NewProc("CoInitializeEx")
	wicCoUninitialize      = wicCOM.NewProc("CoUninitialize")
	wicCoCreateInstance    = wicCOM.NewProc("CoCreateInstance")
	wicConvertBitmapSource = wicDLL.NewProc("WICConvertBitmapSource")

	wicFactoryClass = windows.GUID{Data1: 0xcacaf262, Data2: 0x9370, Data3: 0x4615,
		Data4: [8]byte{0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a}}
	wicFactoryInterface = windows.GUID{Data1: 0xec5ec8a9, Data2: 0xc395, Data3: 0x4314,
		Data4: [8]byte{0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70}}
	wicPixelFormatRGBA = windows.GUID{Data1: 0xf5c7ad2d, Data2: 0x6a8d, Data3: 0x43dd,
		Data4: [8]byte{0xa7, 0xa8, 0xa2, 0x99, 0x35, 0x26, 0x1a, 0xe9}}
)

// Vtable slots from wincodec.h and IUnknown.
const (
	wicRelease                        = 2
	wicFactoryCreateDecoderFromStream = 4
	wicFactoryCreateStream            = 14
	wicStreamInitializeFromMemory     = 16
	wicDecoderGetFrame                = 13
	wicBitmapGetSize                  = 3
	wicBitmapCopyPixels               = 7
)

type wicObject struct {
	methods *[17]uintptr
}

func (obj *wicObject) release() {
	syscall.SyscallN(obj.methods[wicRelease], uintptr(unsafe.Pointer(obj)))
}

func init() {
	decodeNativeScreencastJPEG = decodeWICJPEG
}

// decodeWICJPEG decodes a Chromium JPEG directly to reusable RGBA pixels.
// COM is initialized only for the duration of the call, so sleeping tabs do
// not leave decoder goroutines pinned to Windows threads.
func decodeWICJPEG(raw []byte, dst *image.RGBA) bool {
	if len(raw) < 2 || raw[0] != 0xff || raw[1] != 0xd8 || uint64(len(raw)) > math.MaxUint32 {
		return false
	}
	if wicConvertBitmapSource.Find() != nil {
		return false
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	hr, _, _ := wicCoInitialize.Call(0, 0) // COINIT_MULTITHREADED
	if int32(hr) < 0 {
		return false
	}
	defer wicCoUninitialize.Call()

	var factory, stream, decoder, frame, rgba *wicObject
	hr, _, _ = wicCoCreateInstance.Call(uintptr(unsafe.Pointer(&wicFactoryClass)), 0, 1,
		uintptr(unsafe.Pointer(&wicFactoryInterface)), uintptr(unsafe.Pointer(&factory)))
	if int32(hr) < 0 {
		return false
	}
	defer factory.release()

	// The stream borrows the compressed bytes until all of its COM references
	// are released. Leave the memory pinned through the deferred releases.
	var pin runtime.Pinner
	pin.Pin(&raw[0])
	defer pin.Unpin()
	hr, _, _ = syscall.SyscallN(factory.methods[wicFactoryCreateStream], uintptr(unsafe.Pointer(factory)), uintptr(unsafe.Pointer(&stream)))
	if int32(hr) < 0 {
		return false
	}
	defer stream.release()
	hr, _, _ = syscall.SyscallN(stream.methods[wicStreamInitializeFromMemory], uintptr(unsafe.Pointer(stream)),
		uintptr(unsafe.Pointer(&raw[0])), uintptr(len(raw)))
	if int32(hr) < 0 {
		return false
	}
	hr, _, _ = syscall.SyscallN(factory.methods[wicFactoryCreateDecoderFromStream], uintptr(unsafe.Pointer(factory)),
		uintptr(unsafe.Pointer(stream)), 0, 0, uintptr(unsafe.Pointer(&decoder)))
	if int32(hr) < 0 {
		return false
	}
	defer decoder.release()
	hr, _, _ = syscall.SyscallN(decoder.methods[wicDecoderGetFrame], uintptr(unsafe.Pointer(decoder)), 0, uintptr(unsafe.Pointer(&frame)))
	if int32(hr) < 0 {
		return false
	}
	defer frame.release()
	hr, _, _ = wicConvertBitmapSource.Call(uintptr(unsafe.Pointer(&wicPixelFormatRGBA)),
		uintptr(unsafe.Pointer(frame)), uintptr(unsafe.Pointer(&rgba)))
	if int32(hr) < 0 {
		return false
	}
	defer rgba.release()

	var width, height uint32
	hr, _, _ = syscall.SyscallN(rgba.methods[wicBitmapGetSize], uintptr(unsafe.Pointer(rgba)),
		uintptr(unsafe.Pointer(&width)), uintptr(unsafe.Pointer(&height)))
	pixels := uint64(width) * uint64(height)
	if int32(hr) < 0 || pixels == 0 || pixels > min(math.MaxUint32, math.MaxInt)/4 {
		return false
	}
	dst.Rect = image.Rect(0, 0, int(width), int(height))
	dst.Stride = int(width) * 4
	n := int(pixels) * 4
	if cap(dst.Pix) < n {
		dst.Pix = make([]byte, n)
	} else {
		dst.Pix = dst.Pix[:n]
	}
	hr, _, _ = syscall.SyscallN(rgba.methods[wicBitmapCopyPixels], uintptr(unsafe.Pointer(rgba)), 0,
		uintptr(dst.Stride), uintptr(n), uintptr(unsafe.Pointer(&dst.Pix[0])))
	return int32(hr) >= 0
}
