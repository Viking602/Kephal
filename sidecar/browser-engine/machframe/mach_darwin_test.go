package machframe

import (
	"errors"
	"testing"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/ebitengine/purego/objc"
)

func createTestIOSurface(t *testing.T, w, h uint32) uintptr {
	t.Helper()
	ioLib, err := purego.Dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", purego.RTLD_NOW|purego.RTLD_GLOBAL)
	if err != nil {
		t.Fatalf("dlopen IOSurface: %v", err)
	}
	var create func(objc.ID) uintptr
	sym, err := purego.Dlsym(ioLib, "IOSurfaceCreate")
	if err != nil {
		t.Fatalf("dlsym IOSurfaceCreate: %v", err)
	}
	purego.RegisterFunc(&create, sym)

	var keys [4]uintptr
	for i, name := range [...]string{"kIOSurfaceWidth", "kIOSurfaceHeight", "kIOSurfaceBytesPerElement", "kIOSurfacePixelFormat"} {
		p, err := purego.Dlsym(ioLib, name)
		if err != nil {
			t.Fatalf("dlsym %s: %v", name, err)
		}
		keys[i] = *(*uintptr)(unsafe.Pointer(p))
	}
	dict := objc.ID(objc.GetClass("NSMutableDictionary")).Send(objc.RegisterName("dictionary"))
	num := objc.ID(objc.GetClass("NSNumber"))
	setSel := objc.RegisterName("setObject:forKey:")
	numSel := objc.RegisterName("numberWithUnsignedInt:")
	for i, v := range [...]uint32{w, h, 4, 0x42475241} {
		dict.Send(setSel, num.Send(numSel, v), keys[i])
	}
	surf := create(dict)
	if surf == 0 {
		t.Fatal("IOSurfaceCreate returned 0")
	}
	t.Cleanup(func() { Release(surf) })
	return surf
}

func TestMachPortHandlesBurstAndReportsQueueFull(t *testing.T) {
	if !Available() {
		t.Skip("Mach surface transport unavailable")
	}
	ln, err := Listen()
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	defer ln.Close()

	sender, err := Dial(ln.Name())
	if err != nil {
		t.Fatalf("Dial: %v", err)
	}
	defer sender.Close()

	surf := createTestIOSurface(t, 16, 16)

	// Send 32 frames without draining — previously failed on #6 (MACH_PORT_QLIMIT_DEFAULT=5).
	const burst = 32
	for i := uint64(1); i <= burst; i++ {
		if err := sender.Send(surf, 100+i, i); err != nil {
			t.Fatalf("burst send #%d failed: %v", i, err)
		}
	}
	for i := uint64(1); i <= burst; i++ {
		got, err := ln.Receive(100+i, i)
		if err != nil {
			t.Fatalf("burst receive #%d failed: %v", i, err)
		}
		Release(got)
	}

	// Fill up to the raised queue limit and verify overflow returns ErrQueueFull.
	var sent uint64
	var fullErr error
	for i := uint64(1); i <= portQueueLimit+4; i++ {
		if err := sender.Send(surf, 200+i, i); err != nil {
			fullErr = err
			break
		}
		sent = i
	}
	if sent < portQueueLimit {
		t.Fatalf("expected at least %d queued messages before backpressure, got %d (err=%v)", portQueueLimit, sent, fullErr)
	}
	if !errors.Is(fullErr, ErrQueueFull) {
		t.Fatalf("expected ErrQueueFull when Mach port queue fills, got %v", fullErr)
	}
	for i := uint64(1); i <= sent; i++ {
		got, err := ln.Receive(200+i, i)
		if err != nil {
			t.Fatalf("drain receive #%d failed: %v", i, err)
		}
		Release(got)
	}
}
