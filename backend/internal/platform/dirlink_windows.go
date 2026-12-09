//go:build windows

package platform

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unicode/utf16"
)

const (
	fsctlSetReparsePoint    = 0x000900A4
	ioReparseTagMountPoint  = 0xA0000003
	fileFlagOpenReparsePt   = 0x00200000
	fileFlagBackupSemantics = 0x02000000
)

// LinkDirectory creates a directory symlink or an NTFS junction when symlink privileges are unavailable.
func LinkDirectory(target, linkPath string) error {
	absTarget, err := filepath.Abs(target)
	if err != nil {
		return err
	}
	if err := os.Symlink(absTarget, linkPath); err == nil {
		return nil
	}
	return createWindowsJunction(absTarget, linkPath)
}

func createWindowsJunction(absTarget, linkPath string) error {
	cleanTarget := strings.TrimPrefix(filepath.Clean(absTarget), `\\?\`)
	cleanTarget = strings.TrimPrefix(cleanTarget, `\??\`)

	subName := `\??\` + cleanTarget
	if strings.HasPrefix(cleanTarget, `\\`) {
		subName = `\??\UNC\` + strings.TrimPrefix(cleanTarget, `\\`)
	}
	printName := cleanTarget

	subUnits := utf16.Encode([]rune(subName))
	printUnits := utf16.Encode([]rune(printName))
	subByteLen := len(subUnits) * 2
	printByteLen := len(printUnits) * 2
	// PathBuffer = SubstituteName + UTF-16 NUL + PrintName + UTF-16 NUL
	pathBufLen := subByteLen + 2 + printByteLen + 2
	// ReparseDataLength = MountPoint header (8 bytes) + PathBuffer
	reparseDataLen := 8 + pathBufLen
	buf := make([]byte, 8+reparseDataLen)

	binary.LittleEndian.PutUint32(buf[0:4], ioReparseTagMountPoint)
	binary.LittleEndian.PutUint16(buf[4:6], uint16(reparseDataLen))
	binary.LittleEndian.PutUint16(buf[6:8], 0)
	binary.LittleEndian.PutUint16(buf[8:10], 0)                     // SubstituteNameOffset
	binary.LittleEndian.PutUint16(buf[10:12], uint16(subByteLen))   // SubstituteNameLength
	binary.LittleEndian.PutUint16(buf[12:14], uint16(subByteLen+2)) // PrintNameOffset
	binary.LittleEndian.PutUint16(buf[14:16], uint16(printByteLen)) // PrintNameLength

	off := 16
	for _, u := range subUnits {
		binary.LittleEndian.PutUint16(buf[off:off+2], u)
		off += 2
	}
	off += 2 // NUL terminator
	for _, u := range printUnits {
		binary.LittleEndian.PutUint16(buf[off:off+2], u)
		off += 2
	}
	// trailing 2 bytes are already zero (NUL terminator)

	if err := os.Mkdir(linkPath, 0o700); err != nil {
		return fmt.Errorf("create junction dir %s: %w", linkPath, err)
	}

	linkPtr, err := syscall.UTF16PtrFromString(linkPath)
	if err != nil {
		_ = os.Remove(linkPath)
		return err
	}
	handle, err := syscall.CreateFile(
		linkPtr,
		syscall.GENERIC_WRITE,
		0,
		nil,
		syscall.OPEN_EXISTING,
		fileFlagBackupSemantics|fileFlagOpenReparsePt,
		0,
	)
	if err != nil {
		_ = os.Remove(linkPath)
		return fmt.Errorf("open junction dir %s: %w", linkPath, err)
	}

	var bytesReturned uint32
	err = syscall.DeviceIoControl(
		handle,
		fsctlSetReparsePoint,
		&buf[0],
		uint32(len(buf)),
		nil,
		0,
		&bytesReturned,
		nil,
	)
	closeErr := syscall.CloseHandle(handle)
	if err != nil {
		_ = os.Remove(linkPath)
		return fmt.Errorf("set junction %s -> %s: %w", linkPath, cleanTarget, err)
	}
	if closeErr != nil {
		return closeErr
	}
	return nil
}
