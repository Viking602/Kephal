package cef

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"unicode/utf16"
	"unsafe"

	"github.com/ebitengine/purego"
)

// Lib holds dynamically resolved CEF 158 C-API entry points loaded via purego (zero CGO).
type Lib struct {
	handle      uintptr
	resolvedDir string

	apiHash           func(version, entry int32) uintptr
	executeProcess    func(args, app, windowsSandboxInfo uintptr) int32
	initialize        func(args, settings, app, windowsSandboxInfo uintptr) int32
	doMessageLoopWork func()
	shutdown          func()
	createBrowserSync func(windowInfo, client, url, settings, extraInfo, requestContext uintptr) uintptr
	createReqCtx      func(settings, handler uintptr) uintptr
	utf8ToUTF16       func(src uintptr, srcLen uintptr, output uintptr) int32
	utf16Clear        func(str uintptr)
	userfreeUTF16Free func(str uintptr)
	stringListAlloc   func() uintptr
	stringListFree    func(uintptr)
	stringListSize    func(uintptr) uintptr
	stringListValue   func(uintptr, uintptr, uintptr) int32
	stringListAppend  func(uintptr, uintptr)
}

var (
	libMu  sync.Mutex
	global *Lib

	zoomMu    sync.Mutex
	zoomFnPtr uintptr
	zoomCall  func(self uintptr, level float64)
)

// ResolveCEFDir locates the CEF runtime directory in priority order.
func ResolveCEFDir() string {
	if d := strings.TrimSpace(os.Getenv("CEF_PATH")); d != "" {
		return d
	}
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		candidates := []string{
			dir,
			filepath.Join(dir, "Kephal Browser Engine"),
			filepath.Join(dir, "browser-engine"),
			filepath.Join(dir, "cef"),
			filepath.Join(dir, "Release"),
		}
		if runtime.GOOS == "darwin" {
			candidates = append(candidates,
				filepath.Join(dir, "..", "Helpers", "Kephal Browser Engine.app", "Contents", "Frameworks"),
				filepath.Join(dir, "..", "Frameworks"),
				filepath.Join(dir, "..", "..", ".."),
			)
		}
		for _, c := range candidates {
			if HasLibrary(c) {
				return c
			}
		}
		return dir
	}
	return "."
}

// HasLibrary checks whether a CEF shared library exists under cefDir.
func HasLibrary(cefDir string) bool {
	if strings.TrimSpace(cefDir) == "" {
		return false
	}
	for _, cand := range libraryCandidatePaths(cefDir) {
		if info, err := os.Stat(cand); err == nil && !info.IsDir() {
			return true
		}
	}
	return false
}

// Load loads libcef once and pins the CEF runtime ABI to APIVersion (15800).
func Load(cefDir string) (*Lib, error) {
	libMu.Lock()
	defer libMu.Unlock()
	if global != nil {
		return global, nil
	}
	handle, resolvedDir, err := openLibCEF(cefDir)
	if err != nil {
		return nil, err
	}
	l := &Lib{handle: handle, resolvedDir: resolvedDir}
	if err := l.bindSymbols(); err != nil {
		return nil, err
	}
	// Configure CEF runtime API version to 15800 before any other CEF call.
	if l.apiHash != nil {
		l.apiHash(APIVersion, 0)
	}
	global = l
	return l, nil
}

func (l *Lib) ResolvedDir() string { return l.resolvedDir }

func registerOptional(fptr any, handle uintptr, name string) (ok bool) {
	defer func() {
		if recover() != nil {
			ok = false
		}
	}()
	purego.RegisterLibFunc(fptr, handle, name)
	return true
}

func (l *Lib) bindSymbols() error {
	registerOptional(&l.apiHash, l.handle, "cef_api_hash")
	if !registerOptional(&l.executeProcess, l.handle, "cef_execute_process") {
		return errors.New("libcef missing cef_execute_process")
	}
	if !registerOptional(&l.initialize, l.handle, "cef_initialize") {
		return errors.New("libcef missing cef_initialize")
	}
	if !registerOptional(&l.doMessageLoopWork, l.handle, "cef_do_message_loop_work") {
		return errors.New("libcef missing cef_do_message_loop_work")
	}
	if !registerOptional(&l.shutdown, l.handle, "cef_shutdown") {
		return errors.New("libcef missing cef_shutdown")
	}
	if !registerOptional(&l.createBrowserSync, l.handle, "cef_browser_host_create_browser_sync") {
		return errors.New("libcef missing cef_browser_host_create_browser_sync")
	}
	registerOptional(&l.createReqCtx, l.handle, "cef_request_context_create_context")
	if !registerOptional(&l.utf8ToUTF16, l.handle, "cef_string_utf8_to_utf16") {
		return errors.New("libcef missing cef_string_utf8_to_utf16")
	}
	if !registerOptional(&l.utf16Clear, l.handle, "cef_string_utf16_clear") {
		return errors.New("libcef missing cef_string_utf16_clear")
	}
	registerOptional(&l.userfreeUTF16Free, l.handle, "cef_string_userfree_utf16_free")
	registerOptional(&l.stringListAlloc, l.handle, "cef_string_list_alloc")
	registerOptional(&l.stringListFree, l.handle, "cef_string_list_free")
	registerOptional(&l.stringListSize, l.handle, "cef_string_list_size")
	registerOptional(&l.stringListValue, l.handle, "cef_string_list_value")
	registerOptional(&l.stringListAppend, l.handle, "cef_string_list_append")
	return nil
}

// ToCEFString allocates a CEF-owned UTF-16 string from a Go UTF-8 string.
// Caller MUST release it with ClearCEFString after passing it to CEF.
func (l *Lib) ToCEFString(s string) StringUTF16 {
	var out StringUTF16
	if len(s) == 0 {
		return out
	}
	b := []byte(s)
	l.utf8ToUTF16(uintptr(unsafe.Pointer(&b[0])), uintptr(len(b)), uintptr(unsafe.Pointer(&out)))
	runtime.KeepAlive(b)
	return out
}

// ClearCEFString frees the C buffer owned by a StringUTF16.
func (l *Lib) ClearCEFString(s *StringUTF16) {
	if s != nil && s.Str != 0 && l.utf16Clear != nil {
		l.utf16Clear(uintptr(unsafe.Pointer(s)))
	}
}

// FreeUserfreeString releases a cef_string_userfree_utf16_t returned by CEF.
func (l *Lib) FreeUserfreeString(ptr uintptr) {
	if ptr != 0 && l.userfreeUTF16Free != nil {
		l.userfreeUTF16Free(ptr)
	}
}

// FromCEFString reads a CEF UTF-16 string pointer directly into a Go string
// with zero C allocations.
func FromCEFString(ptr uintptr) string {
	if ptr == 0 {
		return ""
	}
	s := (*StringUTF16)(unsafe.Pointer(ptr))
	if s.Str == 0 || s.Length == 0 {
		return ""
	}
	u16 := unsafe.Slice((*uint16)(unsafe.Pointer(s.Str)), int(s.Length))
	return string(utf16.Decode(u16))
}

// Call0..Call6 invoke a C vtable function pointer taking only pointer/int arguments.
func Call0(fn uintptr) uintptr {
	if fn == 0 {
		return 0
	}
	r, _, _ := purego.SyscallN(fn)
	return r
}

func Call1(fn, a1 uintptr) uintptr {
	if fn == 0 {
		return 0
	}
	r, _, _ := purego.SyscallN(fn, a1)
	return r
}

func Call2(fn, a1, a2 uintptr) uintptr {
	if fn == 0 {
		return 0
	}
	r, _, _ := purego.SyscallN(fn, a1, a2)
	return r
}

func Call3(fn, a1, a2, a3 uintptr) uintptr {
	if fn == 0 {
		return 0
	}
	r, _, _ := purego.SyscallN(fn, a1, a2, a3)
	return r
}

func Call4(fn, a1, a2, a3, a4 uintptr) uintptr {
	if fn == 0 {
		return 0
	}
	r, _, _ := purego.SyscallN(fn, a1, a2, a3, a4)
	return r
}

func Call5(fn, a1, a2, a3, a4, a5 uintptr) uintptr {
	if fn == 0 {
		return 0
	}
	r, _, _ := purego.SyscallN(fn, a1, a2, a3, a4, a5)
	return r
}

func Call6(fn, a1, a2, a3, a4, a5, a6 uintptr) uintptr {
	if fn == 0 {
		return 0
	}
	r, _, _ := purego.SyscallN(fn, a1, a2, a3, a4, a5, a6)
	return r
}

// CallSetZoomLevel calls host->set_zoom_level(host, level) with proper float64 ABI
// across Windows, macOS, and Linux (amd64 & arm64).
func CallSetZoomLevel(fnPtr, hostPtr uintptr, level float64) {
	if fnPtr == 0 || hostPtr == 0 {
		return
	}
	zoomMu.Lock()
	if zoomFnPtr != fnPtr || zoomCall == nil {
		var fn func(self uintptr, level float64)
		purego.RegisterFunc(&fn, fnPtr)
		zoomFnPtr = fnPtr
		zoomCall = fn
	}
	fn := zoomCall
	zoomMu.Unlock()
	fn(hostPtr, level)
}

// AddRef increments a CEF ref-counted object's reference count.
func AddRef(obj uintptr) {
	if obj == 0 {
		return
	}
	b := (*BaseRefCounted)(unsafe.Pointer(obj))
	if b.AddRef != 0 {
		Call1(b.AddRef, obj)
	}
}

// Release decrements a CEF ref-counted object's reference count.
func Release(obj uintptr) {
	if obj == 0 {
		return
	}
	b := (*BaseRefCounted)(unsafe.Pointer(obj))
	if b.Release != 0 {
		Call1(b.Release, obj)
	}
}

// MaybeExecuteSubprocess checks whether this process was spawned by CEF as a
// renderer/GPU/utility child process (`--type=...`). If so, it runs
// cef_execute_process and returns (true, exitCode). Call at the very top of main().
func MaybeExecuteSubprocess() (bool, int) {
	for _, a := range os.Args[1:] {
		if strings.HasPrefix(a, "--type=") {
			return true, ExecuteSubprocess()
		}
	}
	return false, 0
}

// ExecuteSubprocess loads libcef and executes CEF's subprocess entry point.
func ExecuteSubprocess() int {
	l, err := Load(ResolveCEFDir())
	if err != nil {
		fmt.Fprintf(os.Stderr, "kephal-browser-engine subprocess: %v\n", err)
		return 1
	}
	initCallbacks()
	mainArgs, pinner := makeMainArgs(os.Args)
	if pinner != nil {
		defer pinner.Unpin()
	}
	app := buildGlobalApp()
	code := l.executeProcess(uintptr(unsafe.Pointer(&mainArgs)), uintptr(unsafe.Pointer(app)), 0)
	return int(code)
}

// InitOptions configures CEF browser-process initialization.
type InitOptions struct {
	CEFDir          string
	ProfileDir      string
	SubprocessPath  string
	NoSandbox       bool
	GPUCompositor   bool
	AdapterLUID     string
	Language        string
	AcceptLanguages string
}

// Initialize initializes CEF in off-screen windowless mode with external message pump.
func Initialize(opts InitOptions) (*Lib, error) {
	l, err := Load(opts.CEFDir)
	if err != nil {
		return nil, err
	}
	// Ensure child processes spawned by CEF always find libcef via CEF_PATH.
	if l.resolvedDir != "" {
		_ = os.Setenv("CEF_PATH", l.resolvedDir)
	}
	initCallbacks()
	if opts.GPUCompositor {
		// CEF child processes run the same command-line callback.
		_ = os.Setenv("KEPHAL_CEF_GPU_COMPOSITOR", "1")
	}
	if opts.AdapterLUID != "" {
		_ = os.Setenv("KEPHAL_CEF_ADAPTER_LUID", opts.AdapterLUID)
	}

	_ = os.MkdirAll(opts.ProfileDir, 0o700)
	cacheDir := filepath.Join(opts.ProfileDir, "cache")
	_ = os.MkdirAll(cacheDir, 0o700)
	logFile := filepath.Join(opts.ProfileDir, "cef-debug.log")

	mainArgs, pinner := makeMainArgs(os.Args[:1])
	if pinner != nil {
		defer pinner.Unpin()
	}

	var settings Settings
	settings.Size = unsafe.Sizeof(settings)
	if opts.NoSandbox {
		settings.NoSandbox = 1
	}
	settings.ExternalMessagePump = 1
	settings.WindowlessRenderingEnabled = 1
	settings.PersistSessionCookies = 1
	settings.LogSeverity = LogSeverityWarning

	rootS := l.ToCEFString(opts.ProfileDir)
	cacheS := l.ToCEFString(cacheDir)
	logS := l.ToCEFString(logFile)
	settings.RootCachePath = rootS
	settings.CachePath = cacheS
	settings.LogFile = logS
	if opts.Language != "" {
		settings.Locale = l.ToCEFString(opts.Language)
		settings.AcceptLanguageList = l.ToCEFString(opts.AcceptLanguages)
	}

	var subS, fwS, mbS, resS, locS StringUTF16
	if opts.SubprocessPath != "" {
		subS = l.ToCEFString(opts.SubprocessPath)
		settings.BrowserSubprocessPath = subS
	}
	if runtime.GOOS == "darwin" {
		if strings.HasSuffix(l.resolvedDir, ".framework") {
			fwS = l.ToCEFString(l.resolvedDir)
			settings.FrameworkDirPath = fwS
		}
		if exe, eerr := os.Executable(); eerr == nil {
			contentsDir := filepath.Dir(filepath.Dir(exe))
			appBundle := filepath.Dir(contentsDir)
			if filepath.Base(contentsDir) == "Contents" && strings.HasSuffix(appBundle, ".app") {
				mbS = l.ToCEFString(appBundle)
				settings.MainBundlePath = mbS
			}
		}
	}
	if resDir, locDir := platformResourceDirs(l.resolvedDir); resDir != "" {
		resS = l.ToCEFString(resDir)
		settings.ResourcesDirPath = resS
		if locDir != "" {
			locS = l.ToCEFString(locDir)
			settings.LocalesDirPath = locS
		}
	}

	app := buildGlobalApp()
	ok := l.initialize(
		uintptr(unsafe.Pointer(&mainArgs)),
		uintptr(unsafe.Pointer(&settings)),
		uintptr(unsafe.Pointer(app)),
		0,
	)

	l.ClearCEFString(&rootS)
	l.ClearCEFString(&cacheS)
	l.ClearCEFString(&logS)
	l.ClearCEFString(&settings.Locale)
	l.ClearCEFString(&settings.AcceptLanguageList)
	l.ClearCEFString(&subS)
	l.ClearCEFString(&fwS)
	l.ClearCEFString(&mbS)
	l.ClearCEFString(&resS)
	l.ClearCEFString(&locS)

	if ok == 0 {
		return nil, errors.New("cef_initialize failed (check cef-debug.log in profile directory)")
	}
	return l, nil
}

func (l *Lib) DoMessageLoopWork() {
	if l != nil && l.doMessageLoopWork != nil {
		pumpNativeWindowMessages()
		l.doMessageLoopWork()
	}
}

func (l *Lib) Shutdown() {
	if l != nil && l.shutdown != nil {
		l.shutdown()
	}
}

func (l *Lib) CreatePrivateRequestContext() uintptr {
	if l == nil || l.createReqCtx == nil {
		return 0
	}
	var rcs RequestContextSettings
	rcs.Size = unsafe.Sizeof(rcs)
	rcs.PersistSessionCookies = 0
	return l.createReqCtx(uintptr(unsafe.Pointer(&rcs)), 0)
}

func WindowlessInfo(sharedTexture bool) WindowInfo {
	winfo := newWindowlessInfo()
	if sharedTexture {
		winfo.SharedTextureEnabled = 1
	}
	return winfo
}

func (l *Lib) CreateBrowserSync(clientPtr uintptr, url string, fps int32, reqCtx uintptr, sharedTexture bool) uintptr {
	winfo := WindowlessInfo(sharedTexture)
	var bs BrowserSettings
	bs.Size = unsafe.Sizeof(bs)
	if fps < 1 {
		fps = 1
	}
	bs.WindowlessFrameRate = fps
	bs.BackgroundColor = 0xFFFFFFFF

	urlS := l.ToCEFString(url)
	defer l.ClearCEFString(&urlS)

	// Transfer a reference to CEF and retain the caller's request context.
	AddRef(reqCtx)
	return l.createBrowserSync(
		uintptr(unsafe.Pointer(&winfo)),
		clientPtr,
		uintptr(unsafe.Pointer(&urlS)),
		uintptr(unsafe.Pointer(&bs)),
		0,
		reqCtx,
	)
}
