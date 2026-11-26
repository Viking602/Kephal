//go:build windows

package extensions

import (
	"encoding/binary"
	"fmt"
	"io"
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

// ensureSymlink links linkPath -> target without requiring Windows Administrator or
// Developer Mode privileges:
//   - Tries native os.Symlink first (succeeds when Developer Mode or elevation is active).
//   - For directories: falls back to an NTFS Directory Junction (IO_REPARSE_TAG_MOUNT_POINT),
//     which standard unprivileged Windows users can create natively even across local drives.
//   - For regular files: falls back to an NTFS hardlink (os.Link), and across different volumes
//     to an atomic file copy.
func ensureSymlink(target, linkPath string) error {
	absTarget, err := filepath.Abs(target)
	if err != nil {
		absTarget = filepath.Clean(target)
	}

	// Fast-path idempotency: already pointing to the same target (symlink, junction, or hardlink).
	if isSameLinkedTarget(absTarget, linkPath) {
		return nil
	}

	if err := removeStagedEntry(linkPath); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(linkPath), 0o700); err != nil {
		return err
	}

	// 1. Try native symlink first (works if Developer Mode / Admin is enabled).
	if err := os.Symlink(absTarget, linkPath); err == nil {
		return nil
	}

	// 2. Fall back based on target type without requiring SeCreateSymbolicLinkPrivilege.
	info, statErr := os.Stat(absTarget)
	if statErr != nil {
		return statErr
	}
	if info.IsDir() {
		return createWindowsJunction(absTarget, linkPath)
	}

	// Regular file: try NTFS hardlink first (shares live writes like auth.json / session_index.jsonl).
	if err := os.Link(absTarget, linkPath); err == nil {
		return nil
	}
	// Cross-volume fallback: atomic copy.
	return copyFileAtomic(absTarget, linkPath, info.Mode())
}

func isSameLinkedTarget(absTarget, linkPath string) bool {
	if existing, err := os.Readlink(linkPath); err == nil {
		cleanExisting := normalizeWindowsLinkTarget(existing)
		cleanTarget := normalizeWindowsLinkTarget(absTarget)
		if strings.EqualFold(cleanExisting, cleanTarget) {
			return true
		}
	}
	srcInfo, err1 := os.Stat(absTarget)
	dstInfo, err2 := os.Lstat(linkPath)
	if err1 == nil && err2 == nil && !srcInfo.IsDir() && !dstInfo.IsDir() && os.SameFile(srcInfo, dstInfo) {
		return true
	}
	return false
}

func normalizeWindowsLinkTarget(p string) string {
	s := strings.TrimSpace(p)
	s = strings.TrimPrefix(s, `\??\`)
	s = strings.TrimPrefix(s, `\\?\`)
	if abs, err := filepath.Abs(s); err == nil {
		return filepath.Clean(abs)
	}
	return filepath.Clean(s)
}

func isWindowsReparsePoint(path string) bool {
	ptr, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return false
	}
	attrs, err := syscall.GetFileAttributes(ptr)
	if err != nil {
		return false
	}
	return attrs&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0
}

// removeStagedEntry safely removes a staged symlink, directory junction, file, or directory
// WITHOUT ever recursing through Windows reparse points into target directories.
func removeStagedEntry(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 || isWindowsReparsePoint(path) {
		return os.Remove(path)
	}
	if !info.IsDir() {
		return os.Remove(path)
	}
	// Recursively detach any nested junctions/symlinks before removing the directory itself.
	entries, err := os.ReadDir(path)
	if err == nil {
		for _, e := range entries {
			if err := removeStagedEntry(filepath.Join(path, e.Name())); err != nil {
				return err
			}
		}
	}
	return os.Remove(path)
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
	binary.LittleEndian.PutUint16(buf[8:10], 0)                      // SubstituteNameOffset
	binary.LittleEndian.PutUint16(buf[10:12], uint16(subByteLen))    // SubstituteNameLength
	binary.LittleEndian.PutUint16(buf[12:14], uint16(subByteLen+2))  // PrintNameOffset
	binary.LittleEndian.PutUint16(buf[14:16], uint16(printByteLen))  // PrintNameLength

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

func copyFileAtomic(src, dst string, mode os.FileMode) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	data, err := io.ReadAll(in)
	if err != nil {
		return err
	}
	if mode == 0 {
		mode = 0o600
	}
	return writeFileAtomic(dst, data, mode)
}
