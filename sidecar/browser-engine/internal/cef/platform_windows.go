//go:build windows

package cef

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"unsafe"

	"golang.org/x/sys/windows"
)

// MainArgs matches Windows cef_main_args_t.
type MainArgs struct {
	Instance uintptr // HINSTANCE
}

// WindowInfo matches Windows cef_window_info_t for CEF 158.
type WindowInfo struct {
	Size                       uintptr
	ExStyle                    uint32
	WindowName                 StringUTF16
	Style                      uint32
	Bounds                     Rect
	ParentWindow               uintptr
	Menu                       uintptr
	WindowlessRenderingEnabled int32
	SharedTextureEnabled       int32
	ExternalBeginFrameEnabled  int32
	Window                     uintptr
	RuntimeStyle               int32
}

func newWindowlessInfo() WindowInfo {
	return WindowInfo{
		Size:                       unsafe.Sizeof(WindowInfo{}),
		WindowlessRenderingEnabled: 1,
		SharedTextureEnabled:       0,
		RuntimeStyle:               RuntimeStyleAlloy,
	}
}

func makeMainArgs(_ []string) (MainArgs, *runtime.Pinner) {
	var h windows.Handle
	_ = windows.GetModuleHandleEx(0, nil, &h)
	return MainArgs{Instance: uintptr(h)}, nil
}

func libraryCandidatePaths(cefDir string) []string {
	if cefDir == "" {
		return []string{"libcef.dll"}
	}
	return []string{
		filepath.Join(cefDir, "libcef.dll"),
		filepath.Join(cefDir, "Release", "libcef.dll"),
	}
}

func openLibCEF(cefDir string) (handle uintptr, resolvedDir string, err error) {
	var tried []string
	for _, cand := range libraryCandidatePaths(cefDir) {
		if cand != "libcef.dll" {
			if info, serr := os.Stat(cand); serr != nil || info.IsDir() {
				tried = append(tried, cand)
				continue
			}
		}
		dir := filepath.Dir(cand)
		if dir != "" && dir != "." {
			_ = windows.SetDllDirectory(dir)
		}
		h, lerr := windows.LoadLibraryEx(cand, 0, windows.LOAD_WITH_ALTERED_SEARCH_PATH)
		if lerr != nil {
			h, lerr = windows.LoadLibrary(cand)
		}
		if lerr == nil && h != 0 {
			return uintptr(h), dir, nil
		}
		tried = append(tried, fmt.Sprintf("%s (%v)", cand, lerr))
	}
	return 0, "", fmt.Errorf("failed to load libcef.dll (tried %v)", tried)
}

func platformResourceDirs(cefDir string) (resDir, locDir string) {
	// Support both flat layout (<dir>/resources.pak + <dir>/locales) and
	// Spotify minimal archive layout (<root>/Release + <root>/Resources).
	check := func(d string) (string, string, bool) {
		if d == "" {
			return "", "", false
		}
		if _, err := os.Stat(filepath.Join(d, "resources.pak")); err == nil {
			loc := filepath.Join(d, "locales")
			if info, lerr := os.Stat(loc); lerr == nil && info.IsDir() {
				return d, loc, true
			}
			return d, "", true
		}
		return "", "", false
	}
	if r, l, ok := check(cefDir); ok {
		return r, l
	}
	if r, l, ok := check(filepath.Join(filepath.Dir(cefDir), "Resources")); ok {
		return r, l
	}
	if r, l, ok := check(filepath.Join(cefDir, "Resources")); ok {
		return r, l
	}
	return "", ""
}
