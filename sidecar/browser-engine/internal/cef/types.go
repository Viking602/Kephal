package cef

// Pure-Go CEF 158 (CEF_API_VERSION = 15800) C-API ABI definitions.
// All struct layouts match Spotify's official CEF 158.0.6+g23f1736+chromium-158.0.8127.89
// C headers (`include/internal/cef_types*.h` and `include/capi/cef_*_capi.h`)
// on 64-bit Windows, macOS, and Linux with zero CGO.

const (
	// APIVersion pins the runtime ABI via cef_api_hash(15800, 0) so experimental
	// fields guarded by CEF_API_ADDED(CEF_EXPERIMENTAL) are excluded.
	APIVersion  int32  = 15800
	ChromeMajor uint32 = 158

	// cef_log_severity_t
	LogSeverityDefault int32 = 0
	LogSeverityVerbose int32 = 1
	LogSeverityInfo    int32 = 2
	LogSeverityWarning int32 = 3
	LogSeverityError   int32 = 4
	LogSeverityFatal   int32 = 5
	LogSeverityDisable int32 = 99

	// cef_state_t
	StateDefault  int32 = 0
	StateEnabled  int32 = 1
	StateDisabled int32 = 2

	// cef_paint_element_type_t
	PETView  int32 = 0
	PETPopup int32 = 1

	// cef_mouse_button_type_t
	MBTLeft   int32 = 0
	MBTMiddle int32 = 1
	MBTRight  int32 = 2

	// cef_key_event_type_t
	KeyEventRawKeyDown int32 = 0
	KeyEventKeyDown    int32 = 1
	KeyEventKeyUp      int32 = 2
	KeyEventChar       int32 = 3

	// cef_runtime_style_t
	RuntimeStyleDefault int32 = 0
	RuntimeStyleChrome  int32 = 1
	RuntimeStyleAlloy   int32 = 2

	// cef_event_flags_t
	EventFlagNone              uint32 = 0
	EventFlagShiftDown         uint32 = 1 << 1
	EventFlagControlDown       uint32 = 1 << 2
	EventFlagAltDown           uint32 = 1 << 3
	EventFlagLeftMouseButton   uint32 = 1 << 4
	EventFlagMiddleMouseButton uint32 = 1 << 5
	EventFlagRightMouseButton  uint32 = 1 << 6
	EventFlagCommandDown       uint32 = 1 << 7
	EventFlagIsLeft            uint32 = 1 << 10
	EventFlagIsRight           uint32 = 1 << 11
	EventFlagIsRepeat          uint32 = 1 << 13

	// Chromium net_error_list.h
	ErrAborted int32 = -3
)

// StringUTF16 matches cef_string_utf16_t (the default cef_string_t on Win/Mac/Linux).
type StringUTF16 struct {
	Str    uintptr // *uint16 (C-owned via cef_string_utf8_to_utf16)
	Length uintptr
	Dtor   uintptr
}

// StringUTF8 matches cef_string_utf8_t.
type StringUTF8 struct {
	Str    uintptr // *byte
	Length uintptr
	Dtor   uintptr
}

// Point matches cef_point_t.
type Point struct {
	X int32
	Y int32
}

// Rect matches cef_rect_t.
type Rect struct {
	X      int32
	Y      int32
	Width  int32
	Height int32
}

// Size matches cef_size_t.
type Size struct {
	Width  int32
	Height int32
}

// Range matches cef_range_t.
type Range struct {
	From uint32
	To   uint32
}

// ScreenInfo matches cef_screen_info_t.
type ScreenInfo struct {
	Size              uintptr
	DeviceScaleFactor float32
	Depth             int32
	DepthPerComponent int32
	IsMonochrome      int32
	Rect              Rect
	AvailableRect     Rect
}

// MouseEvent matches cef_mouse_event_t.
type MouseEvent struct {
	X         int32
	Y         int32
	Modifiers uint32
}

// Scroll granularity units matching cef_gesture_scroll_units_t.
const (
	GestureScrollPrecisePixel int32 = 0
	GestureScrollPixel        int32 = 1
	GestureScrollLine         int32 = 2
	GestureScrollPage         int32 = 3
	GestureScrollDocument     int32 = 4
)

// Wheel phase flags matching cef_wheel_event_phase_t.
const (
	WheelPhaseNone       int32 = 0
	WheelPhaseBegan      int32 = 1 << 0
	WheelPhaseStationary int32 = 1 << 1
	WheelPhaseChanged    int32 = 1 << 2
	WheelPhaseEnded      int32 = 1 << 3
	WheelPhaseCancelled  int32 = 1 << 4
	WheelPhaseMayBegin   int32 = 1 << 5
	WheelPhaseBlocked    int32 = 1 << 6
)

// WheelInputEvent matches cef_wheel_input_event_t (CEF API >= 15800).
// Positions and deltas are in DIPs; positive delta/ticks scroll up or left.
type WheelInputEvent struct {
	Size               uintptr
	Modifiers          uint32
	Timestamp          int64
	X                  float32
	Y                  float32
	ScreenX            float32
	ScreenY            float32
	DeltaX             float32
	DeltaY             float32
	WheelTicksX        float32
	WheelTicksY        float32
	DeltaUnits         int32
	Phase              int32
	MomentumPhase      int32
	RailsMode          int32
	AccelerationRatioX float32
	AccelerationRatioY float32
}

// KeyEvent matches cef_key_event_t.
type KeyEvent struct {
	Size                 uintptr
	Type                 int32
	Modifiers            uint32
	WindowsKeyCode       int32
	NativeKeyCode        int32
	IsSystemKey          int32
	Character            uint16
	UnmodifiedCharacter  uint16
	FocusOnEditableField int32
}

// KeyboardInputEvent matches cef_keyboard_input_event_t for CEF API 15800.
type KeyboardInputEvent struct {
	Size           uintptr
	Type           int32
	Modifiers      uint32
	Timestamp      int64
	DOMCode        uint32
	DOMKey         uint32
	WindowsKeyCode int32
	IsSystemKey    int32
	Text           [4]uint16
	UnmodifiedText [4]uint16
}

// Composition underline styles matching cef_composition_underline_style_t.
const (
	CompositionUnderlineStyleSolid int32 = 0
	CompositionUnderlineStyleDot   int32 = 1
	CompositionUnderlineStyleDash  int32 = 2
	CompositionUnderlineStyleNone  int32 = 3
)

// CompositionUnderline matches cef_composition_underline_t.
type CompositionUnderline struct {
	Size            uintptr
	Range           Range
	Color           uint32
	BackgroundColor uint32
	Thick           int32
	Style           int32
}

// Settings matches cef_settings_t for CEF API version 15800.
type Settings struct {
	Size                             uintptr
	NoSandbox                        int32
	BrowserSubprocessPath            StringUTF16
	FrameworkDirPath                 StringUTF16
	MainBundlePath                   StringUTF16
	MultiThreadedMessageLoop         int32
	ExternalMessagePump              int32
	WindowlessRenderingEnabled       int32
	CommandLineArgsDisabled          int32
	CachePath                        StringUTF16
	RootCachePath                    StringUTF16
	PersistSessionCookies            int32
	UserAgent                        StringUTF16
	UserAgentProduct                 StringUTF16
	Locale                           StringUTF16
	LogFile                          StringUTF16
	LogSeverity                      int32
	LogItems                         int32
	JavascriptFlags                  StringUTF16
	ResourcesDirPath                 StringUTF16
	LocalesDirPath                   StringUTF16
	RemoteDebuggingPort              int32
	UncaughtExceptionStackSize       int32
	BackgroundColor                  uint32
	AcceptLanguageList               StringUTF16
	CookieableSchemesList            StringUTF16
	CookieableSchemesExcludeDefaults int32
	ChromePolicyID                   StringUTF16
	ChromeAppIconID                  int32
	DisableSignalHandlers            int32
	UseViewsDefaultPopup             int32       // CEF_API_ADDED(14600)
	KeychainServiceName              StringUTF16 // CEF_API_ADDED(15600)
	KeychainAccountName              StringUTF16 // CEF_API_ADDED(15600)
}

// RequestContextSettings matches cef_request_context_settings_t.
type RequestContextSettings struct {
	Size                             uintptr
	CachePath                        StringUTF16
	PersistSessionCookies            int32
	AcceptLanguageList               StringUTF16
	CookieableSchemesList            StringUTF16
	CookieableSchemesExcludeDefaults int32
}

// BrowserSettings matches cef_browser_settings_t for CEF API version 15800
// (excludes ax_viewport_collapse which is guarded by CEF_EXPERIMENTAL).
type BrowserSettings struct {
	Size                         uintptr
	WindowlessFrameRate          int32
	StandardFontFamily           StringUTF16
	FixedFontFamily              StringUTF16
	SerifFontFamily              StringUTF16
	SansSerifFontFamily          StringUTF16
	CursiveFontFamily            StringUTF16
	FantasyFontFamily            StringUTF16
	DefaultFontSize              int32
	DefaultFixedFontSize         int32
	MinimumFontSize              int32
	MinimumLogicalFontSize       int32
	DefaultEncoding              StringUTF16
	RemoteFonts                  int32
	Javascript                   int32
	JavascriptCloseWindows       int32
	JavascriptAccessClipboard    int32
	JavascriptDomPaste           int32
	ImageLoading                 int32
	ImageShrinkStandaloneToFit   int32
	TextAreaResize               int32
	TabToLinks                   int32
	LocalStorage                 int32
	DatabasesDeprecated          int32
	WebGL                        int32
	BackgroundColor              uint32
	ChromeStatusBubble           int32
	ChromeZoomBubble             int32
}

// BaseRefCounted matches cef_base_ref_counted_t.
type BaseRefCounted struct {
	Size             uintptr
	AddRef           uintptr
	Release          uintptr
	HasOneRef        uintptr
	HasAtLeastOneRef uintptr
}

// App matches cef_app_t.
type App struct {
	Base                          BaseRefCounted
	OnBeforeCommandLineProcessing uintptr
	OnRegisterCustomSchemes       uintptr
	GetResourceBundleHandler      uintptr
	GetBrowserProcessHandler      uintptr
	GetRenderProcessHandler       uintptr
}

// BrowserProcessHandler matches cef_browser_process_handler_t.
type BrowserProcessHandler struct {
	Base                             BaseRefCounted
	OnRegisterCustomPreferences      uintptr
	OnContextInitialized             uintptr
	OnBeforeChildProcessLaunch       uintptr
	OnAlreadyRunningAppRelaunch      uintptr
	OnScheduleMessagePumpWork        uintptr
	GetDefaultClient                 uintptr
	GetDefaultRequestContextHandler  uintptr
}

// CommandLine matches cef_command_line_t for CEF API version 15800.
type CommandLine struct {
	Base                   BaseRefCounted
	IsValid                uintptr
	IsReadOnly             uintptr
	Copy                   uintptr
	InitFromArgv           uintptr
	InitFromString         uintptr
	Reset                  uintptr
	GetArgv                uintptr
	GetCommandLineString   uintptr
	GetProgram             uintptr
	SetProgram             uintptr
	HasSwitches            uintptr
	HasSwitch              uintptr
	GetSwitchValue         uintptr
	GetSwitches            uintptr
	AppendSwitch           uintptr
	AppendSwitchWithValue  uintptr
	HasArguments           uintptr
	GetArguments           uintptr
	AppendArgument         uintptr
	PrependWrapper         uintptr
	RemoveSwitch           uintptr // CEF_API_ADDED(14100)
}

// Client matches cef_client_t for CEF API version 15800.
type Client struct {
	Base                     BaseRefCounted
	GetAudioHandler          uintptr
	GetCommandHandler        uintptr
	GetContextMenuHandler    uintptr
	GetDialogHandler         uintptr
	GetDisplayHandler        uintptr
	GetDownloadHandler       uintptr
	GetDragHandler           uintptr
	GetFindHandler           uintptr
	GetFocusHandler          uintptr
	GetFrameHandler          uintptr
	GetPermissionHandler     uintptr
	GetJSDialogHandler       uintptr
	GetKeyboardHandler       uintptr
	GetLifeSpanHandler       uintptr
	GetLoadHandler           uintptr
	GetPrintHandler          uintptr
	GetRenderHandler         uintptr
	GetRequestHandler        uintptr
	OnProcessMessageReceived uintptr
	GetInputHandler          uintptr // CEF_API_ADDED(15800)
}

// RenderHandler matches cef_render_handler_t.
type RenderHandler struct {
	Base                         BaseRefCounted
	GetAccessibilityHandler      uintptr
	GetRootScreenRect            uintptr
	GetViewRect                  uintptr
	GetScreenPoint               uintptr
	GetScreenInfo                uintptr
	OnPopupShow                  uintptr
	OnPopupSize                  uintptr
	OnPaint                      uintptr
	OnAcceleratedPaint           uintptr
	GetTouchHandleSize           uintptr
	OnTouchHandleStateChanged    uintptr
	StartDragging                uintptr
	UpdateDragCursor             uintptr
	OnScrollOffsetChanged        uintptr
	OnIMECompositionRangeChanged uintptr
	OnTextSelectionChanged       uintptr
	OnVirtualKeyboardRequested   uintptr
}

// DisplayHandler matches cef_display_handler_t for CEF API version 15800.
type DisplayHandler struct {
	Base                    BaseRefCounted
	OnAddressChange         uintptr
	OnTitleChange           uintptr
	OnFaviconURLChange      uintptr
	OnFullscreenModeChange  uintptr
	OnTooltip               uintptr
	OnStatusMessage         uintptr
	OnConsoleMessage        uintptr
	OnAutoResize            uintptr
	OnLoadingProgressChange uintptr
	OnCursorChange          uintptr
	OnMediaAccessChange     uintptr
	OnContentsBoundsChange  uintptr // CEF_API_ADDED(13700)
	GetRootWindowScreenRect uintptr // CEF_API_ADDED(13700)
}

// LoadHandler matches cef_load_handler_t.
type LoadHandler struct {
	Base                 BaseRefCounted
	OnLoadingStateChange uintptr
	OnLoadStart          uintptr
	OnLoadEnd            uintptr
	OnLoadError          uintptr
}

// RequestHandler matches cef_request_handler_t.
type RequestHandler struct {
	Base                           BaseRefCounted
	OnBeforeBrowse                 uintptr
	OnOpenURLFromTab               uintptr
	GetResourceRequestHandler      uintptr
	GetAuthCredentials             uintptr
	OnCertificateError             uintptr
	OnSelectClientCertificate      uintptr
	OnRenderViewReady              uintptr
	OnRenderProcessUnresponsive    uintptr
	OnRenderProcessResponsive      uintptr
	OnRenderProcessTerminated      uintptr
	OnDocumentAvailableInMainFrame uintptr
}

// LifeSpanHandler matches cef_life_span_handler_t.
type LifeSpanHandler struct {
	Base                   BaseRefCounted
	OnBeforePopup          uintptr
	OnBeforePopupAborted   uintptr
	OnBeforeDevToolsPopup  uintptr
	OnAfterCreated         uintptr
	DoClose                uintptr
	OnBeforeClose          uintptr
}

// JSDialogCallback matches cef_jsdialog_callback_t.
type JSDialogCallback struct {
	Base BaseRefCounted
	Cont uintptr
}

// JSDialogHandler matches cef_jsdialog_handler_t.
type JSDialogHandler struct {
	Base                 BaseRefCounted
	OnJSDialog           uintptr
	OnBeforeUnloadDialog uintptr
	OnResetDialogState   uintptr
	OnDialogClosed       uintptr
}

// FindHandler matches cef_find_handler_t.
type FindHandler struct {
	Base         BaseRefCounted
	OnFindResult uintptr
}

// DevToolsMessageObserver matches cef_dev_tools_message_observer_t.
type DevToolsMessageObserver struct {
	Base                    BaseRefCounted
	OnDevToolsMessage       uintptr
	OnDevToolsMethodResult  uintptr
	OnDevToolsEvent         uintptr
	OnDevToolsAgentAttached uintptr
	OnDevToolsAgentDetached uintptr
}

// Browser matches cef_browser_t.
type Browser struct {
	Base                 BaseRefCounted
	IsValid              uintptr
	GetHost              uintptr
	CanGoBack            uintptr
	GoBack               uintptr
	CanGoForward         uintptr
	GoForward            uintptr
	IsLoading            uintptr
	Reload               uintptr
	ReloadIgnoreCache    uintptr
	StopLoad             uintptr
	GetIdentifier        uintptr
	IsSame               uintptr
	IsPopup              uintptr
	HasDocument          uintptr
	GetMainFrame         uintptr
	GetFocusedFrame      uintptr
	GetFrameByIdentifier uintptr
	GetFrameByName       uintptr
	GetFrameCount        uintptr
	GetFrameIdentifiers  uintptr
	GetFrameNames        uintptr
}

// BrowserHost matches cef_browser_host_t for CEF API version 15800.
type BrowserHost struct {
	Base                        BaseRefCounted
	GetBrowser                  uintptr
	CloseBrowser                uintptr
	TryCloseBrowser             uintptr
	IsReadyToBeClosed           uintptr
	SetFocus                    uintptr
	GetWindowHandle             uintptr
	GetOpenerWindowHandle       uintptr
	GetOpenerIdentifier         uintptr
	HasView                     uintptr
	GetClient                   uintptr
	GetRequestContext           uintptr
	CanZoom                     uintptr
	Zoom                        uintptr
	GetDefaultZoomLevel         uintptr
	GetZoomLevel                uintptr
	SetZoomLevel                uintptr
	RunFileDialog               uintptr
	StartDownload               uintptr
	DownloadImage               uintptr
	Print                       uintptr
	PrintToPDF                  uintptr
	Find                        uintptr
	StopFinding                 uintptr
	ShowDevTools                uintptr
	CloseDevTools               uintptr
	HasDevTools                 uintptr
	SendDevToolsMessage         uintptr
	ExecuteDevToolsMethod       uintptr
	AddDevToolsMessageObserver  uintptr
	GetNavigationEntries        uintptr
	ReplaceMisspelling          uintptr
	AddWordToDictionary         uintptr
	IsWindowRenderingDisabled   uintptr
	WasResized                  uintptr
	WasHidden                   uintptr
	NotifyScreenInfoChanged     uintptr
	Invalidate                  uintptr
	SendExternalBeginFrame      uintptr
	SendKeyEvent                uintptr
	SendMouseClickEvent         uintptr
	SendMouseMoveEvent          uintptr
	SendMouseWheelEvent         uintptr
	SendTouchEvent              uintptr
	SendCaptureLostEvent        uintptr
	NotifyMoveOrResizeStarted   uintptr
	GetWindowlessFrameRate      uintptr
	SetWindowlessFrameRate      uintptr
	IMESetComposition           uintptr
	IMECommitText               uintptr
	IMEFinishComposingText      uintptr
	IMECancelComposition        uintptr
	DragTargetDragEnter         uintptr
	DragTargetDragOver          uintptr
	DragTargetDragLeave         uintptr
	DragTargetDrop              uintptr
	DragSourceEndedAt           uintptr
	DragSourceSystemDragEnded   uintptr
	GetVisibleNavigationEntry   uintptr
	SetAccessibilityState       uintptr
	SetAutoResizeEnabled        uintptr
	SetAudioMuted               uintptr
	IsAudioMuted                uintptr
	IsFullscreen                uintptr
	ExitFullscreen              uintptr
	CanExecuteChromeCommand     uintptr
	ExecuteChromeCommand        uintptr
	IsRenderProcessUnresponsive uintptr
	GetRuntimeStyle             uintptr
	SendKeyboardEvent           uintptr // CEF_API_ADDED(15800)
	SendMouseEvent              uintptr // CEF_API_ADDED(15800)
	SendGestureEvent            uintptr // CEF_API_ADDED(15800)
	SendWheelEvent              uintptr // CEF_API_ADDED(15800)
}

// Frame matches cef_frame_t.
type Frame struct {
	Base               BaseRefCounted
	IsValid            uintptr
	Undo               uintptr
	Redo               uintptr
	Cut                uintptr
	Copy               uintptr
	Paste              uintptr
	PasteAndMatchStyle uintptr
	Del                uintptr
	SelectAll          uintptr
	ViewSource         uintptr
	GetSource          uintptr
	GetText            uintptr
	LoadRequest        uintptr
	LoadURL            uintptr
	ExecuteJavaScript  uintptr
	IsMain             uintptr
	IsFocused          uintptr
	GetName            uintptr
	GetIdentifier      uintptr
	GetParent          uintptr
	GetURL             uintptr
	GetBrowser         uintptr
	GetV8Context       uintptr
	VisitDOM           uintptr
	CreateURLRequest   uintptr
	SendProcessMessage uintptr
}

// Request matches cef_request_t.
type Request struct {
	Base                     BaseRefCounted
	IsReadOnly               uintptr
	GetURL                   uintptr
	SetURL                   uintptr
	GetMethod                uintptr
	SetMethod                uintptr
	SetReferrer              uintptr
	GetReferrerURL           uintptr
	GetReferrerPolicy        uintptr
	GetPostData              uintptr
	SetPostData              uintptr
	GetHeaderMap             uintptr
	SetHeaderMap             uintptr
	GetHeaderByName          uintptr
	SetHeaderByName          uintptr
	Set                      uintptr
	GetFlags                 uintptr
	SetFlags                 uintptr
	GetFirstPartyForCookies  uintptr
	SetFirstPartyForCookies  uintptr
	GetResourceType          uintptr
	GetTransitionType        uintptr
	GetIdentifier            uintptr
}
