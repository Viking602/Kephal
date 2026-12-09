//go:build windows

package browser

import (
	"fmt"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32DLL       = windows.NewLazySystemDLL("kernel32.dll")
	procOpenFileMapW  = kernel32DLL.NewProc("OpenFileMappingW")
)

const fileMapRead = windows.FILE_MAP_READ

func addrToBytes(addr uintptr, n int) []byte {
	var ptr unsafe.Pointer
	*(*uintptr)(unsafe.Pointer(&ptr)) = addr
	return unsafe.Slice((*byte)(ptr), n)
}

// OpenShmPool opens an existing Windows named shared memory mapping created by the
// CEF sidecar (CreateFileMappingW) in read-only mode with zero CGO.
func OpenShmPool(id uint64, name string, width, height, stride, slots, slotBytes int, pixelFmt string) (*ShmPool, error) {
	total := slots * slotBytes
	if total <= 0 {
		return nil, fmt.Errorf("invalid shm size %d", total)
	}
	namePtr, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}
	h, _, callErr := procOpenFileMapW.Call(uintptr(fileMapRead), 0, uintptr(unsafe.Pointer(namePtr)))
	if h == 0 {
		return nil, fmt.Errorf("OpenFileMappingW(%q): %w", name, callErr)
	}
	handle := windows.Handle(h)
	addr, err := windows.MapViewOfFile(handle, fileMapRead, 0, 0, uintptr(total))
	if err != nil {
		_ = windows.CloseHandle(handle)
		return nil, fmt.Errorf("MapViewOfFile(%q): %w", name, err)
	}
	data := addrToBytes(addr, total)
	closer := func() error {
		e1 := windows.UnmapViewOfFile(addr)
		e2 := windows.CloseHandle(handle)
		if e1 != nil {
			return e1
		}
		return e2
	}
	return initShmPool(id, name, width, height, stride, slots, slotBytes, pixelFmt, data, closer)
}

// CreateShmPool creates a read/write named shared memory pool on Windows (used by
// tests and Go-side producers).
func CreateShmPool(id uint64, name string, width, height, stride, slots, slotBytes int, pixelFmt string) (*ShmPool, error) {
	total := uint64(slots * slotBytes)
	if total == 0 {
		return nil, fmt.Errorf("invalid shm size %d", total)
	}
	namePtr, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}
	hi := uint32(total >> 32)
	lo := uint32(total & 0xFFFFFFFF)
	handle, err := windows.CreateFileMapping(windows.InvalidHandle, nil, windows.PAGE_READWRITE, hi, lo, namePtr)
	if err != nil {
		return nil, fmt.Errorf("CreateFileMapping(%q): %w", name, err)
	}
	addr, err := windows.MapViewOfFile(handle, windows.FILE_MAP_WRITE|windows.FILE_MAP_READ, 0, 0, uintptr(total))
	if err != nil {
		_ = windows.CloseHandle(handle)
		return nil, fmt.Errorf("MapViewOfFile(%q): %w", name, err)
	}
	data := addrToBytes(addr, int(total))
	closer := func() error {
		e1 := windows.UnmapViewOfFile(addr)
		e2 := windows.CloseHandle(handle)
		if e1 != nil {
			return e1
		}
		return e2
	}
	return initShmPool(id, name, width, height, stride, slots, slotBytes, pixelFmt, data, closer)
}
