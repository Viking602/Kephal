//go:build darwin

package cef

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"unsafe"

	"github.com/ebitengine/purego"
)

// MainArgs matches macOS cef_main_args_t.
type MainArgs struct {
	Argc int32
	Argv uintptr // **byte
}

// WindowInfo matches macOS cef_window_info_t for CEF 158.
type WindowInfo struct {
	Size                       uintptr
	WindowName                 StringUTF16
	Bounds                     Rect
	Hidden                     int32
	ParentView                 uintptr
	WindowlessRenderingEnabled int32
	SharedTextureEnabled       int32
	ExternalBeginFrameEnabled  int32
	View                       uintptr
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
		args = []string{"vortex-browser-engine"}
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
	const fwRel = "Chromium Embedded Framework.framework/Chromium Embedded Framework"
	if cefDir == "" {
		return []string{
			filepath.Join("..", "Frameworks", fwRel),
			fwRel,
		}
	}
	return []string{
		filepath.Join(cefDir, fwRel),
		filepath.Join(cefDir, "Release", fwRel),
		filepath.Join(cefDir, "Chromium Embedded Framework"),
	}
}

func openLibCEF(cefDir string) (handle uintptr, resolvedDir string, err error) {
	var tried []string
	for _, cand := range libraryCandidatePaths(cefDir) {
		if info, serr := os.Stat(cand); serr != nil || info.IsDir() {
			tried = append(tried, cand)
			continue
		}
		h, lerr := purego.Dlopen(cand, purego.RTLD_LAZY|purego.RTLD_LOCAL)
		if lerr == nil && h != 0 {
			return h, filepath.Dir(cand), nil
		}
		tried = append(tried, fmt.Sprintf("%s (%v)", cand, lerr))
	}
	return 0, "", fmt.Errorf("failed to dlopen Chromium Embedded Framework (tried %v)", tried)
}

func platformResourceDirs(_ string) (resDir, locDir string) {
	// On macOS, resources live inside Chromium Embedded Framework.framework/Resources.
	return "", ""
}
