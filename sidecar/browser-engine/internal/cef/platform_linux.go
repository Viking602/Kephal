//go:build linux

package cef

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"unsafe"

	"github.com/ebitengine/purego"
)

// MainArgs matches Linux cef_main_args_t.
type MainArgs struct {
	Argc int32
	Argv uintptr // **byte
}

// WindowInfo matches Linux cef_window_info_t for CEF 158 (64-bit LP64).
type WindowInfo struct {
	Size                       uintptr
	WindowName                 StringUTF16
	Bounds                     Rect
	ParentWindow               uintptr // unsigned long (8 bytes on LP64)
	WindowlessRenderingEnabled int32
	SharedTextureEnabled       int32
	ExternalBeginFrameEnabled  int32
	Window                     uintptr // unsigned long (8 bytes on LP64)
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

func makeMainArgs(args []string) (MainArgs, *runtime.Pinner) {
	if len(args) == 0 {
		args = []string{"kephal-browser-engine"}
	}
	var p runtime.Pinner
	ptrs := make([]uintptr, len(args)+1)
	for i, a := range args {
		b := append([]byte(a), 0)
		p.Pin(&b[0])
		ptrs[i] = uintptr(unsafe.Pointer(&b[0]))
	}
	p.Pin(&ptrs[0])
	return MainArgs{
		Argc: int32(len(args)),
		Argv: uintptr(unsafe.Pointer(&ptrs[0])),
	}, &p
}

func libraryCandidatePaths(cefDir string) []string {
	if cefDir == "" {
		return []string{"libcef.so"}
	}
	return []string{
		filepath.Join(cefDir, "libcef.so"),
		filepath.Join(cefDir, "Release", "libcef.so"),
	}
}

func openLibCEF(cefDir string) (handle uintptr, resolvedDir string, err error) {
	var tried []string
	for _, cand := range libraryCandidatePaths(cefDir) {
		if cand != "libcef.so" {
			if info, serr := os.Stat(cand); serr != nil || info.IsDir() {
				tried = append(tried, cand)
				continue
			}
		}
		h, lerr := purego.Dlopen(cand, purego.RTLD_LAZY|purego.RTLD_LOCAL)
		if lerr == nil && h != 0 {
			return h, filepath.Dir(cand), nil
		}
		tried = append(tried, fmt.Sprintf("%s (%v)", cand, lerr))
	}
	return 0, "", fmt.Errorf("failed to dlopen libcef.so (tried %v)", tried)
}

func platformResourceDirs(cefDir string) (resDir, locDir string) {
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
