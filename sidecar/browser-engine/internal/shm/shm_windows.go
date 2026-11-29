//go:build windows

package shm

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

func addrToBytes(addr uintptr, n int) []byte {
	var ptr unsafe.Pointer
	*(*uintptr)(unsafe.Pointer(&ptr)) = addr
	return unsafe.Slice((*byte)(ptr), n)
}

func createRegion(_ string, poolID uint64, totalBytes int) (*region, error) {
	if totalBytes <= 0 {
		return nil, fmt.Errorf("invalid shm size %d", totalBytes)
	}
	name := fmt.Sprintf("Local\\vortex-cef-%d-%d", os.Getpid(), poolID)
	namePtr, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}
	sz := uint64(totalBytes)
	hi := uint32(sz >> 32)
	lo := uint32(sz & 0xFFFFFFFF)
	handle, err := windows.CreateFileMapping(
		windows.InvalidHandle,
		nil,
		windows.PAGE_READWRITE,
		hi,
		lo,
		namePtr,
	)
	if err != nil {
		return nil, fmt.Errorf("CreateFileMapping(%q): %w", name, err)
	}
	addr, err := windows.MapViewOfFile(
		handle,
		windows.FILE_MAP_WRITE|windows.FILE_MAP_READ,
		0,
		0,
		uintptr(totalBytes),
	)
	if err != nil {
		_ = windows.CloseHandle(handle)
		return nil, fmt.Errorf("MapViewOfFile(%q): %w", name, err)
	}
	return &region{
		name: name,
		data: addrToBytes(addr, totalBytes),
		close: func() error {
			e1 := windows.UnmapViewOfFile(addr)
			e2 := windows.CloseHandle(handle)
			if e1 != nil {
				return e1
			}
			return e2
		},
	}, nil
}
