//go:build windows

package extensions

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"kephal/internal/platform"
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
		return platform.LinkDirectory(absTarget, linkPath)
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

func isReparseOrSymlink(path string) (bool, os.FileInfo, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return false, nil, err
	}
	return info.Mode()&os.ModeSymlink != 0 || isWindowsReparsePoint(path), info, nil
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
