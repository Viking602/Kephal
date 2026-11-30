package cef

import (
	"os"
	"runtime"
	"strings"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
)

// TabCallbacks receives CEF events for a single tab on the CEF UI thread.
type TabCallbacks interface {
	ViewSize() (widthPt, heightPt int32, scale float32)
	IsAwake() bool
	OnPaint(bgra []byte, width, height int)
	OnAddress(url string)
	OnTitle(title string)
	OnCursor(cursorType int32)
	OnFullscreen(fullscreen bool)
	OnLoading(loading, canBack, canForward bool)
	OnLoadStart()
	OnLoadError(errText string)
	AllowURL(url string) bool
	OnCrashed()
	OnPopupBlocked(url string)
	OnBeforePopup(id int32, url string, disposition int32, userGesture bool, info *WindowInfo, settings *BrowserSettings) uintptr
	OnPopupAborted(id int32)
	OnAfterCreated(browser uintptr)
	OnDialog(kind int32, origin, message, defaultPrompt string, callbackPtr uintptr) bool
	OnPermission(origin string, mask uint32, media bool, promptID uint64, callback uintptr) bool
	OnPermissionDismissed(promptID uint64)
	OnBeforeDownload(file Download, callback uintptr) bool
	OnDownloadUpdated(file Download, callback uintptr)
	OnContextMenu(menu ContextMenu)
	OnFileDialog(mode int32, name string, filters []string, callback uintptr) bool
	OnFindResult(count, active int32, finalUpdate bool)
	OnCDPResult(msgID int32, ok bool, payload []byte)
	OnCDPEvent(method string, payload []byte)
	OnBeforeClose()
}

// Wrap each CEF handler with a plain uint64 TabID (ZERO Go pointers inside
// any C-visible struct!) so pinned handler memory is 100% GC-safe.
type renderWrap struct {
	H     RenderHandler
	TabID uint64
}
type displayWrap struct {
	H     DisplayHandler
	TabID uint64
}
type loadWrap struct {
	H     LoadHandler
	TabID uint64
}
type reqWrap struct {
	H     RequestHandler
	TabID uint64
}
type lifeWrap struct {
	H     LifeSpanHandler
	TabID uint64
}
type jsdWrap struct {
	H     JSDialogHandler
	TabID uint64
}
type findWrap struct {
	H     FindHandler
	TabID uint64
}
type cdpWrap struct {
	H     DevToolsMessageObserver
	TabID uint64
}
type clientWrap struct {
	H     Client
	TabID uint64
}

// TabHandlers owns the pinned C-ABI vtable structs for a single CEF browser tab.
// None of its fields hold Go pointers; all callbacks dispatch via TabID.
type TabHandlers struct {
	Render  renderWrap
	Display displayWrap
	Load    loadWrap
	Req     reqWrap
	Life    lifeWrap
	JSD     jsdWrap
	Find    findWrap
	CDP     cdpWrap
	Client  clientWrap
	Site    siteHandlers
	Menu    contextMenuWrap
}

// PinnedTab keeps a tab's CEF handler block pinned until CEF finishes OnBeforeClose.
type PinnedTab struct {
	TabID    uint64
	Handlers *TabHandlers
	pinner   runtime.Pinner
	unpinned bool
}

func (pt *PinnedTab) ClientPtr() uintptr {
	return uintptr(unsafe.Pointer(&pt.Handlers.Client.H))
}

func (pt *PinnedTab) CDPObserverPtr() uintptr {
	return uintptr(unsafe.Pointer(&pt.Handlers.CDP.H))
}

func (pt *PinnedTab) Unpin() {
	if pt != nil && !pt.unpinned {
		pt.unpinned = true
		pt.pinner.Unpin()
	}
}

type tabEntry struct {
	cb       TabCallbacks
	handlers *TabHandlers
}

var (
	cbOnce sync.Once

	pumpMu      sync.RWMutex
	pumpHandler func(delayMs int64)

	tabsMu sync.RWMutex
	tabMap = make(map[uint64]*tabEntry)

	// Static global App + BrowserProcessHandler pinned for process lifetime.
	globalAppPinner runtime.Pinner
	globalApp       *App
	globalBPH       *BrowserProcessHandler

	// Static purego.NewCallback trampolines (allocated ONCE per process).
	cbNoopAddRef           uintptr
	cbNoopRelease          uintptr
	cbNoopHasOneRef        uintptr
	cbNoopHasAtLeastOneRef uintptr

	cbAppBeforeCmd uintptr
	cbAppGetBPH    uintptr
	cbBPHPump      uintptr

	cbClientRender   uintptr
	cbClientDisplay  uintptr
	cbClientLoad     uintptr
	cbClientRequest  uintptr
	cbClientLifeSpan uintptr
	cbClientJSDialog uintptr
	cbClientFind     uintptr

	cbRHViewRect           uintptr
	cbRHScreenInfo         uintptr
	cbRHOnPaint            uintptr
	cbRHOnAcceleratedPaint uintptr

	cbDHAddress    uintptr
	cbDHTitle      uintptr
	cbDHCursor     uintptr
	cbDHFullscreen uintptr

	cbLHLoading   uintptr
	cbLHLoadStart uintptr
	cbLHLoadError uintptr

	cbRQBeforeBrowse uintptr
	cbRQTerminated   uintptr

	cbLSBeforePopup  uintptr
	cbLSPopupAborted uintptr
	cbLSAfterCreated uintptr
	cbLSBeforeClose  uintptr

	cbJSDDialog       uintptr
	cbJSDBeforeUnload uintptr

	cbFHFindResult uintptr

	cbCDPMethodResult uintptr
	cbCDPEvent        uintptr
)

// SetPumpHandler registers the callback fired by CEF OnScheduleMessagePumpWork.
func SetPumpHandler(fn func(delayMs int64)) {
	pumpMu.Lock()
	pumpHandler = fn
	pumpMu.Unlock()
}

// RegisterTab pins a fresh set of CEF C-API handler vtables for tabID.
func RegisterTab(tabID uint64, cb TabCallbacks) *PinnedTab {
	initCallbacks()
	h := &TabHandlers{}
	initBase(&h.Render.H.Base, unsafe.Sizeof(h.Render.H))
	h.Render.TabID = tabID
	h.Render.H.GetViewRect = cbRHViewRect
	h.Render.H.GetScreenInfo = cbRHScreenInfo
	h.Render.H.OnPaint = cbRHOnPaint
	h.Render.H.OnAcceleratedPaint = cbRHOnAcceleratedPaint

	initBase(&h.Display.H.Base, unsafe.Sizeof(h.Display.H))
	h.Display.TabID = tabID
	h.Display.H.OnAddressChange = cbDHAddress
	h.Display.H.OnTitleChange = cbDHTitle
	h.Display.H.OnCursorChange = cbDHCursor
	h.Display.H.OnFullscreenModeChange = cbDHFullscreen

	initBase(&h.Load.H.Base, unsafe.Sizeof(h.Load.H))
	h.Load.TabID = tabID
	h.Load.H.OnLoadingStateChange = cbLHLoading
	h.Load.H.OnLoadStart = cbLHLoadStart
	h.Load.H.OnLoadError = cbLHLoadError

	initBase(&h.Req.H.Base, unsafe.Sizeof(h.Req.H))
	h.Req.TabID = tabID
	h.Req.H.OnBeforeBrowse = cbRQBeforeBrowse
	h.Req.H.OnRenderProcessTerminated = cbRQTerminated

	initBase(&h.Life.H.Base, unsafe.Sizeof(h.Life.H))
	h.Life.TabID = tabID
	h.Life.H.OnBeforePopup = cbLSBeforePopup
	h.Life.H.OnBeforePopupAborted = cbLSPopupAborted
	h.Life.H.OnAfterCreated = cbLSAfterCreated
	h.Life.H.OnBeforeClose = cbLSBeforeClose

	initBase(&h.JSD.H.Base, unsafe.Sizeof(h.JSD.H))
	h.JSD.TabID = tabID
	h.JSD.H.OnJSDialog = cbJSDDialog
	h.JSD.H.OnBeforeUnloadDialog = cbJSDBeforeUnload

	initBase(&h.Find.H.Base, unsafe.Sizeof(h.Find.H))
	h.Find.TabID = tabID
	h.Find.H.OnFindResult = cbFHFindResult

	initBase(&h.CDP.H.Base, unsafe.Sizeof(h.CDP.H))
	h.CDP.TabID = tabID
	h.CDP.H.OnDevToolsMethodResult = cbCDPMethodResult
	h.CDP.H.OnDevToolsEvent = cbCDPEvent

	initBase(&h.Client.H.Base, unsafe.Sizeof(h.Client.H))
	h.Client.TabID = tabID
	h.Client.H.GetRenderHandler = cbClientRender
	h.Client.H.GetDisplayHandler = cbClientDisplay
	h.Client.H.GetLoadHandler = cbClientLoad
	h.Client.H.GetRequestHandler = cbClientRequest
	h.Client.H.GetLifeSpanHandler = cbClientLifeSpan
	h.Client.H.GetJSDialogHandler = cbClientJSDialog
	h.Client.H.GetFindHandler = cbClientFind
	h.Site.init(tabID, &h.Client.H)
	initBase(&h.Menu.Base, unsafe.Offsetof(h.Menu.tabID))
	h.Menu.tabID = tabID
	h.Menu.Before = cbBeforeContextMenu
	h.Client.H.GetContextMenuHandler = cbContextMenu

	pt := &PinnedTab{TabID: tabID, Handlers: h}
	pt.pinner.Pin(h)

	tabsMu.Lock()
	tabMap[tabID] = &tabEntry{cb: cb, handlers: h}
	tabsMu.Unlock()
	return pt
}

// UnregisterTab removes tabID from callback dispatch. Call only after
// OnBeforeClose (or cef_shutdown) so CEF never invokes a freed handler.
func UnregisterTab(tabID uint64) {
	tabsMu.Lock()
	delete(tabMap, tabID)
	tabsMu.Unlock()
}

func lookupTab(tabID uint64) *tabEntry {
	tabsMu.RLock()
	e := tabMap[tabID]
	tabsMu.RUnlock()
	return e
}

func initBase(b *BaseRefCounted, sz uintptr) {
	b.Size = sz
	b.AddRef = cbNoopAddRef
	b.Release = cbNoopRelease
	b.HasOneRef = cbNoopHasOneRef
	b.HasAtLeastOneRef = cbNoopHasAtLeastOneRef
}

func buildGlobalApp() *App {
	initCallbacks()
	if globalApp != nil {
		return globalApp
	}
	bph := &BrowserProcessHandler{}
	initBase(&bph.Base, unsafe.Sizeof(*bph))
	bph.OnScheduleMessagePumpWork = cbBPHPump

	app := &App{}
	initBase(&app.Base, unsafe.Sizeof(*app))
	app.OnBeforeCommandLineProcessing = cbAppBeforeCmd
	app.GetBrowserProcessHandler = cbAppGetBPH

	globalAppPinner.Pin(bph)
	globalAppPinner.Pin(app)
	globalBPH = bph
	globalApp = app
	return app
}

func frameIsMain(framePtr uintptr) bool {
	if framePtr == 0 {
		return true
	}
	f := (*Frame)(unsafe.Pointer(framePtr))
	if f.IsMain == 0 {
		return true
	}
	return Call1(f.IsMain, framePtr) != 0
}

func initCallbacks() {
	cbOnce.Do(func() {
		// All callbacks use all-uintptr params + single uintptr return so they
		// work identically via purego.NewCallback on Windows, macOS, and Linux.
		cbNoopAddRef = purego.NewCallback(func(_ uintptr) uintptr { return 0 })
		cbNoopRelease = purego.NewCallback(func(_ uintptr) uintptr { return 0 })
		cbNoopHasOneRef = purego.NewCallback(func(_ uintptr) uintptr { return 1 })
		cbNoopHasAtLeastOneRef = purego.NewCallback(func(_ uintptr) uintptr { return 1 })
		initSiteCallbacks()
		initContextMenuCallbacks()
		cbDHFullscreen = purego.NewCallback(func(self, _, fullscreen uintptr) uintptr {
			if e := lookupTab((*displayWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnFullscreen(fullscreen != 0)
			}
			return 0
		})

		cbAppGetBPH = purego.NewCallback(func(_ uintptr) uintptr {
			if globalBPH == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(globalBPH))
		})

		cbBPHPump = purego.NewCallback(func(_, delayMs uintptr) uintptr {
			pumpMu.RLock()
			fn := pumpHandler
			pumpMu.RUnlock()
			if fn != nil {
				fn(int64(delayMs))
			}
			return 0
		})

		cbAppBeforeCmd = purego.NewCallback(func(_, processTypePtr, cmdPtr uintptr) uintptr {
			if cmdPtr == 0 {
				return 0
			}
			libMu.Lock()
			l := global
			libMu.Unlock()
			if l == nil {
				return 0
			}
			cmd := (*CommandLine)(unsafe.Pointer(cmdPtr))
			isBrowser := FromCEFString(processTypePtr) == ""
			if isBrowser && cmd.RemoveSwitch != 0 {
				for _, sw := range []string{
					"remote-debugging-port",
					"remote-debugging-pipe",
					"load-extension",
					"disable-web-security",
					"single-process",
					"allow-file-access-from-files",
					"ignore-certificate-errors",
					"component-updater",
					"enable-features",
				} {
					cs := l.ToCEFString(sw)
					Call2(cmd.RemoveSwitch, cmdPtr, uintptr(unsafe.Pointer(&cs)))
					l.ClearCEFString(&cs)
				}
			}
			if cmd.AppendSwitch != 0 {
				flags := []string{
					"disable-extensions",
					"disable-component-extensions-with-background-pages",
					"disable-chrome-login-prompt",
					"no-startup-window",
					"noerrdialogs",
					"hide-crash-restore-bubble",
					"disable-component-update",
					"disable-background-networking",
					"disable-client-side-phishing-detection",
					"safebrowsing-disable-auto-update",
					"disable-sync",
					"disable-variations-seed-fetch",
					"disable-stack-profiler",
					"disable-metrics",
					"disable-metrics-reporting",
					"process-per-site",
				}
				if runtime.GOOS == "darwin" {
					flags = append(flags, "use-mock-keychain")
				}
				// CPU OSR (shared_texture_enabled=0) uses Chromium's Viz software
				// compositor (CefHostDisplayClientOSR), delivering immediate BGRA
				// frames on every paint and resize without FrameSinkVideoCapturer stalls.
				if os.Getenv("VORTEX_CEF_GPU_COMPOSITOR") != "1" {
					flags = append(flags, "disable-gpu", "disable-gpu-compositing")
				}
				for _, sw := range flags {
					cs := l.ToCEFString(sw)
					Call2(cmd.AppendSwitch, cmdPtr, uintptr(unsafe.Pointer(&cs)))
					l.ClearCEFString(&cs)
				}
			}
			if cmd.AppendSwitchWithValue != 0 {
				kvs := [][2]string{
					{"component-updater", "url-source=http://127.0.0.1:9/"},
					{"autoplay-policy", "no-user-gesture-required"},
					{"force-webrtc-ip-handling-policy", "disable_non_proxied_udp"},
					{"renderer-process-limit", "4"},
					{"disable-features", "MediaRouter,DialMediaRouteProvider,CastMediaRouteProvider,WebRtcHideLocalIpsWithMdns,ConnectionAllowlists,AutofillServerCommunication,NetworkTimeServiceQuerying,SafeBrowsingHashPrefixRealTimeLookups,Translate,OptimizationHints,OnDeviceModelService,StackSamplingProfiler,ThreadProfiler,HeapProfiling,EnableHangWatcher,SpareRendererForSitePerProcess,AudioServiceOutOfProcess"},
				}
				if luid := strings.TrimSpace(os.Getenv("VORTEX_CEF_ADAPTER_LUID")); luid != "" && runtime.GOOS == "windows" {
					kvs = append(kvs, [2]string{"use-adapter-luid", luid})
				}
				if runtime.GOOS == "linux" {
					kvs = append(kvs, [2]string{"password-store", "basic"})
				}
				for _, kv := range kvs {
					k := l.ToCEFString(kv[0])
					v := l.ToCEFString(kv[1])
					Call3(cmd.AppendSwitchWithValue, cmdPtr, uintptr(unsafe.Pointer(&k)), uintptr(unsafe.Pointer(&v)))
					l.ClearCEFString(&k)
					l.ClearCEFString(&v)
				}
			}
			return 0
		})

		// cef_client_t getters
		cbClientRender = purego.NewCallback(func(self uintptr) uintptr {
			e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(&e.handlers.Render.H))
		})
		cbClientDisplay = purego.NewCallback(func(self uintptr) uintptr {
			e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(&e.handlers.Display.H))
		})
		cbClientLoad = purego.NewCallback(func(self uintptr) uintptr {
			e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(&e.handlers.Load.H))
		})
		cbClientRequest = purego.NewCallback(func(self uintptr) uintptr {
			e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(&e.handlers.Req.H))
		})
		cbClientLifeSpan = purego.NewCallback(func(self uintptr) uintptr {
			e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(&e.handlers.Life.H))
		})
		cbClientJSDialog = purego.NewCallback(func(self uintptr) uintptr {
			e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(&e.handlers.JSD.H))
		})
		cbClientFind = purego.NewCallback(func(self uintptr) uintptr {
			e := lookupTab((*clientWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			return uintptr(unsafe.Pointer(&e.handlers.Find.H))
		})

		// cef_render_handler_t callbacks
		cbRHViewRect = purego.NewCallback(func(self, _, rectPtr uintptr) uintptr {
			if rectPtr == 0 {
				return 0
			}
			r := (*Rect)(unsafe.Pointer(rectPtr))
			r.X, r.Y = 0, 0
			w, h := int32(1280), int32(800)
			if e := lookupTab((*renderWrap)(unsafe.Pointer(self)).TabID); e != nil {
				vw, vh, _ := e.cb.ViewSize()
				if vw > 0 {
					w = vw
				}
				if vh > 0 {
					h = vh
				}
			}
			r.Width, r.Height = w, h
			return 0
		})
		cbRHScreenInfo = purego.NewCallback(func(self, _, infoPtr uintptr) uintptr {
			if infoPtr == 0 {
				return 0
			}
			info := (*ScreenInfo)(unsafe.Pointer(infoPtr))
			w, h := int32(1280), int32(800)
			sc := float32(1.0)
			if e := lookupTab((*renderWrap)(unsafe.Pointer(self)).TabID); e != nil {
				vw, vh, vs := e.cb.ViewSize()
				if vw > 0 {
					w = vw
				}
				if vh > 0 {
					h = vh
				}
				if vs > 0 {
					sc = vs
				}
			}
			info.DeviceScaleFactor = sc
			info.Depth = 32
			info.DepthPerComponent = 8
			info.IsMonochrome = 0
			info.Rect = Rect{X: 0, Y: 0, Width: w, Height: h}
			info.AvailableRect = info.Rect
			return 1
		})
		cbRHOnPaint = purego.NewCallback(func(self, _, elemType, _, _, bufPtr, wU, hU uintptr) uintptr {
			if int32(elemType) != PETView || bufPtr == 0 {
				return 0
			}
			w, h := int(int32(wU)), int(int32(hU))
			if w <= 0 || h <= 0 {
				return 0
			}
			e := lookupTab((*renderWrap)(unsafe.Pointer(self)).TabID)
			if e == nil || !e.cb.IsAwake() {
				return 0
			}
			bgra := unsafe.Slice((*byte)(unsafe.Pointer(bufPtr)), w*h*4)
			e.cb.OnPaint(bgra, w, h)
			return 0
		})
		cbRHOnAcceleratedPaint = purego.NewCallback(func(self, _, elemType, _, _, info uintptr) uintptr {
			if int32(elemType) != PETView || info == 0 {
				return 0
			}
			e := lookupTab((*renderWrap)(unsafe.Pointer(self)).TabID)
			if e == nil || !e.cb.IsAwake() {
				return 0
			}
			if cb, ok := e.cb.(interface{ OnAcceleratedPaint(uintptr) }); ok {
				cb.OnAcceleratedPaint(info)
			}
			return 0
		})

		// cef_display_handler_t callbacks
		cbDHAddress = purego.NewCallback(func(self, _, framePtr, urlPtr uintptr) uintptr {
			if !frameIsMain(framePtr) {
				return 0
			}
			if e := lookupTab((*displayWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnAddress(FromCEFString(urlPtr))
			}
			return 0
		})
		cbDHTitle = purego.NewCallback(func(self, _, titlePtr uintptr) uintptr {
			if e := lookupTab((*displayWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnTitle(FromCEFString(titlePtr))
			}
			return 0
		})
		cbDHCursor = purego.NewCallback(func(self, _, _, cursorType, _ uintptr) uintptr {
			if e := lookupTab((*displayWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnCursor(int32(cursorType))
			}
			return 1
		})

		// cef_load_handler_t callbacks
		cbLHLoading = purego.NewCallback(func(self, _, loading, canBack, canFwd uintptr) uintptr {
			if e := lookupTab((*loadWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnLoading(int32(loading) != 0, int32(canBack) != 0, int32(canFwd) != 0)
			}
			return 0
		})
		cbLHLoadStart = purego.NewCallback(func(self, _, framePtr, _ uintptr) uintptr {
			if !frameIsMain(framePtr) {
				return 0
			}
			if e := lookupTab((*loadWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnLoadStart()
			}
			return 0
		})
		cbLHLoadError = purego.NewCallback(func(self, _, framePtr, errCode, errTextPtr, _ uintptr) uintptr {
			if !frameIsMain(framePtr) || int32(errCode) == ErrAborted {
				return 0
			}
			if e := lookupTab((*loadWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnLoadError(FromCEFString(errTextPtr))
			}
			return 0
		})

		// cef_request_handler_t callbacks
		cbRQBeforeBrowse = purego.NewCallback(func(self, _, framePtr, reqPtr, _, _ uintptr) uintptr {
			if !frameIsMain(framePtr) || reqPtr == 0 {
				return 0
			}
			e := lookupTab((*reqWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			req := (*Request)(unsafe.Pointer(reqPtr))
			if req.GetURL == 0 {
				return 0
			}
			uf := Call1(req.GetURL, reqPtr)
			u := FromCEFString(uf)
			libMu.Lock()
			l := global
			libMu.Unlock()
			if l != nil && uf != 0 {
				l.FreeUserfreeString(uf)
			}
			if e.cb.AllowURL(u) {
				return 0 // allow navigation
			}
			return 1 // cancel navigation
		})
		cbRQTerminated = purego.NewCallback(func(self, _, _, _, _ uintptr) uintptr {
			if e := lookupTab((*reqWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnCrashed()
			}
			return 0
		})

		// cef_life_span_handler_t callbacks (14 params — valid on Windows <= 15!)
		cbLSBeforePopup = purego.NewCallback(func(self, _, _, popupID, targetURLPtr, _, disposition, userGesture, _, info, client, settings, _, _ uintptr) uintptr {
			if e := lookupTab((*lifeWrap)(unsafe.Pointer(self)).TabID); e != nil {
				target := FromCEFString(targetURLPtr)
				if info != 0 && client != 0 && settings != 0 {
					ptr := e.cb.OnBeforePopup(int32(popupID), target, int32(disposition), userGesture != 0,
						(*WindowInfo)(unsafe.Pointer(info)), (*BrowserSettings)(unsafe.Pointer(settings)))
					if ptr != 0 {
						*(*uintptr)(unsafe.Pointer(client)) = ptr
						return 0
					}
				}
				e.cb.OnPopupBlocked(target)
			}
			return 1
		})
		cbLSPopupAborted = purego.NewCallback(func(self, _, popupID uintptr) uintptr {
			if e := lookupTab((*lifeWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnPopupAborted(int32(popupID))
			}
			return 0
		})
		cbLSAfterCreated = purego.NewCallback(func(self, browser uintptr) uintptr {
			if e := lookupTab((*lifeWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnAfterCreated(browser)
			}
			return 0
		})
		cbLSBeforeClose = purego.NewCallback(func(self, _ uintptr) uintptr {
			if e := lookupTab((*lifeWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnBeforeClose()
			}
			return 0
		})

		// cef_jsdialog_handler_t callbacks
		cbJSDDialog = purego.NewCallback(func(self, _, originPtr, dtype, msgPtr, defPtr, cbPtr, suppressPtr uintptr) uintptr {
			if cbPtr == 0 {
				return 0
			}
			if suppressPtr != 0 {
				*(*int32)(unsafe.Pointer(suppressPtr)) = 0
			}
			e := lookupTab((*jsdWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			if e.cb.OnDialog(int32(dtype), FromCEFString(originPtr), FromCEFString(msgPtr), FromCEFString(defPtr), cbPtr) {
				return 1
			}
			return 0
		})
		cbJSDBeforeUnload = purego.NewCallback(func(self, _, msgPtr, _, cbPtr uintptr) uintptr {
			if cbPtr == 0 {
				return 0
			}
			e := lookupTab((*jsdWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			if e.cb.OnDialog(99, "", FromCEFString(msgPtr), "", cbPtr) {
				return 1
			}
			return 0
		})

		// cef_find_handler_t callback
		cbFHFindResult = purego.NewCallback(func(self, _, _, count, _, active, finalUpdate uintptr) uintptr {
			if e := lookupTab((*findWrap)(unsafe.Pointer(self)).TabID); e != nil {
				e.cb.OnFindResult(int32(count), int32(active), int32(finalUpdate) != 0)
			}
			return 0
		})

		// cef_dev_tools_message_observer_t callbacks
		cbCDPMethodResult = purego.NewCallback(func(self, _, msgID, okU, resPtr, resSize uintptr) uintptr {
			e := lookupTab((*cdpWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			var cp []byte
			if resPtr != 0 && resSize > 0 {
				cp = make([]byte, int(resSize))
				copy(cp, unsafe.Slice((*byte)(unsafe.Pointer(resPtr)), int(resSize)))
			}
			e.cb.OnCDPResult(int32(msgID), int32(okU) != 0, cp)
			return 0
		})
		cbCDPEvent = purego.NewCallback(func(self, _, methodPtr, paramsPtr, paramsSize uintptr) uintptr {
			e := lookupTab((*cdpWrap)(unsafe.Pointer(self)).TabID)
			if e == nil {
				return 0
			}
			var cp []byte
			if paramsPtr != 0 && paramsSize > 0 {
				cp = make([]byte, int(paramsSize))
				copy(cp, unsafe.Slice((*byte)(unsafe.Pointer(paramsPtr)), int(paramsSize)))
			}
			e.cb.OnCDPEvent(FromCEFString(methodPtr), cp)
			return 0
		})
	})
}
