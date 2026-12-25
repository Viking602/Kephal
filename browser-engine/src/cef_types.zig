//! Pure-Zig CEF 158 (CEF_API_VERSION = 15800) C-API ABI definitions.
//! Matches Spotify's official CEF 158.0.6+g23f1736+chromium-158.0.8127.89
//! C headers on 64-bit macOS, Linux, and Windows with direct `extern struct` layouts.
const std = @import("std");
const builtin = @import("builtin");

pub const api_version: c_int = 15800;
pub const chromium_major: u32 = 158;

// cef_transition_type_t qualifiers from include/internal/cef_types.h.
pub const tt_forward_back_flag: c_uint = 0x01000000;
pub const tt_direct_load_flag: c_uint = 0x02000000;
pub const tt_is_redirect_mask: c_uint = 0xC0000000;

// cef_log_severity_t
pub const log_severity_default: c_int = 0;
pub const log_severity_verbose: c_int = 1;
pub const log_severity_info: c_int = 2;
pub const log_severity_warning: c_int = 3;
pub const log_severity_error: c_int = 4;
pub const log_severity_fatal: c_int = 5;
pub const log_severity_disable: c_int = 99;

// cef_paint_element_type_t
pub const pet_view: c_int = 0;
pub const pet_popup: c_int = 1;

// cef_mouse_button_type_t
pub const mouse_button_none: c_int = -1;
pub const mbt_left: c_int = 0;
pub const mbt_middle: c_int = 1;
pub const mbt_right: c_int = 2;

// cef_mouse_input_event_type_t (CEF_API_ADDED(15800))
pub const mouse_event_down: c_int = 0;
pub const mouse_event_up: c_int = 1;
pub const mouse_event_move: c_int = 2;
pub const mouse_event_enter: c_int = 3;
pub const mouse_event_leave: c_int = 4;
pub const mouse_event_context_menu: c_int = 5;

// cef_pointer_type_t
pub const pointer_type_touch: c_int = 0;
pub const pointer_type_mouse: c_int = 1;
pub const pointer_type_pen: c_int = 2;
pub const pointer_type_eraser: c_int = 3;
pub const pointer_type_unknown: c_int = 4;

// cef_key_event_type_t
pub const key_event_raw_key_down: c_int = 0;
pub const key_event_key_down: c_int = 1;
pub const key_event_key_up: c_int = 2;
pub const key_event_char: c_int = 3;

// cef_runtime_style_t
pub const runtime_style_default: c_int = 0;
pub const runtime_style_chrome: c_int = 1;
pub const runtime_style_alloy: c_int = 2;

// cef_event_flags_t
pub const event_flag_none: u32 = 0;
pub const event_flag_shift_down: u32 = 1 << 1;
pub const event_flag_control_down: u32 = 1 << 2;
pub const event_flag_alt_down: u32 = 1 << 3;
pub const event_flag_left_mouse_button: u32 = 1 << 4;
pub const event_flag_middle_mouse_button: u32 = 1 << 5;
pub const event_flag_right_mouse_button: u32 = 1 << 6;
pub const event_flag_command_down: u32 = 1 << 7;
pub const event_flag_is_left: u32 = 1 << 10;
pub const event_flag_is_right: u32 = 1 << 11;
pub const event_flag_is_repeat: u32 = 1 << 13;

// cef_gesture_scroll_units_t
pub const gesture_scroll_precise_pixel: c_int = 0;
pub const gesture_scroll_pixel: c_int = 1;

// cef_wheel_event_phase_t
pub const wheel_phase_none: c_int = 0;

// cef_composition_underline_style_t
pub const composition_underline_solid: c_int = 0;

// Chromium net error
pub const err_aborted: c_int = -3;

pub const StringUtf16 = extern struct {
    str: ?[*]u16 = null,
    length: usize = 0,
    dtor: ?*const fn (?[*]u16) callconv(.c) void = null,
};

pub const StringUtf8 = extern struct {
    str: ?[*]u8 = null,
    length: usize = 0,
    dtor: ?*const fn (?[*]u8) callconv(.c) void = null,
};

pub const Point = extern struct {
    x: i32 = 0,
    y: i32 = 0,
};

pub const Rect = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
};

pub const Range = extern struct {
    from: u32 = 0,
    to: u32 = 0,
};

pub const ScreenInfo = extern struct {
    size: usize = @sizeOf(ScreenInfo),
    device_scale_factor: f32 = 1.0,
    depth: i32 = 32,
    depth_per_component: i32 = 8,
    is_monochrome: c_int = 0,
    rect: Rect = .{},
    available_rect: Rect = .{},
};

pub const MouseEvent = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    modifiers: u32 = 0,
};

pub const MouseInputEvent = extern struct {
    size: usize = @sizeOf(MouseInputEvent),
    type: i32 = mouse_event_move,
    modifiers: u32 = 0,
    timestamp: i64 = 0,
    x: f32 = 0,
    y: f32 = 0,
    screen_x: f32 = 0,
    screen_y: f32 = 0,
    button: i32 = mouse_button_none,
    click_count: i32 = 0,
    pointer_type: i32 = pointer_type_mouse,
    pointer_id: i32 = std.math.maxInt(i32),
    pressure: f32 = std.math.nan(f32),
    tilt_x: f64 = 0,
    tilt_y: f64 = 0,
    tangential_pressure: f32 = 0,
    twist: i32 = 0,
    movement_x: i32 = 0,
    movement_y: i32 = 0,
    is_raw_movement_event: i32 = 0,
    device_id: i32 = -1,
    menu_source_type: i32 = 0,
};

pub const WheelInputEvent = extern struct {
    size: usize = @sizeOf(WheelInputEvent),
    modifiers: u32 = 0,
    timestamp: i64 = 0,
    x: f32 = 0,
    y: f32 = 0,
    screen_x: f32 = 0,
    screen_y: f32 = 0,
    delta_x: f32 = 0,
    delta_y: f32 = 0,
    wheel_ticks_x: f32 = 0,
    wheel_ticks_y: f32 = 0,
    delta_units: i32 = 0,
    phase: i32 = 0,
    momentum_phase: i32 = 0,
    rails_mode: i32 = 0,
    acceleration_ratio_x: f32 = 1.0,
    acceleration_ratio_y: f32 = 1.0,
};

pub const KeyEvent = extern struct {
    size: usize = @sizeOf(KeyEvent),
    type: i32 = 0,
    modifiers: u32 = 0,
    windows_key_code: i32 = 0,
    native_key_code: i32 = 0,
    is_system_key: c_int = 0,
    character: u16 = 0,
    unmodified_character: u16 = 0,
    focus_on_editable_field: c_int = 0,
};

pub const KeyboardInputEvent = extern struct {
    size: usize = @sizeOf(KeyboardInputEvent),
    type: i32 = 0,
    modifiers: u32 = 0,
    timestamp: i64 = 0,
    dom_code: u32 = 0,
    dom_key: u32 = 0,
    windows_key_code: i32 = 0,
    is_system_key: c_int = 0,
    text: [4]u16 = .{ 0, 0, 0, 0 },
    unmodified_text: [4]u16 = .{ 0, 0, 0, 0 },
};

pub const CompositionUnderline = extern struct {
    size: usize = @sizeOf(CompositionUnderline),
    range: Range = .{},
    color: u32 = 0,
    background_color: u32 = 0,
    thick: i32 = 0,
    style: i32 = 0,
};

pub const MainArgs = if (builtin.os.tag == .windows) extern struct {
    instance: ?*anyopaque = null,
} else extern struct {
    argc: c_int = 0,
    argv: ?[*]?[*:0]u8 = null,
};

pub const WindowInfo = switch (builtin.os.tag) {
    .macos => extern struct {
        size: usize = @sizeOf(WindowInfo),
        window_name: StringUtf16 = .{},
        bounds: Rect = .{},
        hidden: c_int = 0,
        parent_view: ?*anyopaque = null,
        windowless_rendering_enabled: c_int = 0,
        shared_texture_enabled: c_int = 0,
        external_begin_frame_enabled: c_int = 0,
        view: ?*anyopaque = null,
        runtime_style: c_int = runtime_style_alloy,
    },
    .windows => extern struct {
        size: usize = @sizeOf(WindowInfo),
        ex_style: u32 = 0,
        window_name: StringUtf16 = .{},
        style: u32 = 0,
        bounds: Rect = .{},
        parent_window: ?*anyopaque = null,
        menu: ?*anyopaque = null,
        windowless_rendering_enabled: c_int = 0,
        shared_texture_enabled: c_int = 0,
        external_begin_frame_enabled: c_int = 0,
        window: ?*anyopaque = null,
        runtime_style: c_int = runtime_style_alloy,
    },
    else => extern struct {
        size: usize = @sizeOf(WindowInfo),
        window_name: StringUtf16 = .{},
        bounds: Rect = .{},
        parent_window: usize = 0,
        windowless_rendering_enabled: c_int = 0,
        shared_texture_enabled: c_int = 0,
        external_begin_frame_enabled: c_int = 0,
        window: usize = 0,
        runtime_style: c_int = runtime_style_alloy,
    },
};

pub fn windowlessInfo() WindowInfo {
    var wi: WindowInfo = .{};
    wi.size = @sizeOf(WindowInfo);
    wi.windowless_rendering_enabled = 1;
    wi.shared_texture_enabled = 0;
    wi.runtime_style = runtime_style_alloy;
    return wi;
}

pub const Settings = extern struct {
    size: usize = @sizeOf(Settings),
    no_sandbox: c_int = 0,
    browser_subprocess_path: StringUtf16 = .{},
    framework_dir_path: StringUtf16 = .{},
    main_bundle_path: StringUtf16 = .{},
    multi_threaded_message_loop: c_int = 0,
    external_message_pump: c_int = 0,
    windowless_rendering_enabled: c_int = 0,
    command_line_args_disabled: c_int = 0,
    cache_path: StringUtf16 = .{},
    root_cache_path: StringUtf16 = .{},
    persist_session_cookies: c_int = 0,
    user_agent: StringUtf16 = .{},
    user_agent_product: StringUtf16 = .{},
    locale: StringUtf16 = .{},
    log_file: StringUtf16 = .{},
    log_severity: c_int = log_severity_warning,
    log_items: c_int = 0,
    javascript_flags: StringUtf16 = .{},
    resources_dir_path: StringUtf16 = .{},
    locales_dir_path: StringUtf16 = .{},
    remote_debugging_port: c_int = 0,
    uncaught_exception_stack_size: c_int = 0,
    background_color: u32 = 0,
    accept_language_list: StringUtf16 = .{},
    cookieable_schemes_list: StringUtf16 = .{},
    cookieable_schemes_exclude_defaults: c_int = 0,
    chrome_policy_id: StringUtf16 = .{},
    chrome_app_icon_id: c_int = 0,
    disable_signal_handlers: c_int = 0,
    use_views_default_popup: c_int = 0, // CEF_API_ADDED(14600)
    keychain_service_name: StringUtf16 = .{}, // CEF_API_ADDED(15600)
    keychain_account_name: StringUtf16 = .{}, // CEF_API_ADDED(15600)
};

pub const RequestContextSettings = extern struct {
    size: usize = @sizeOf(RequestContextSettings),
    cache_path: StringUtf16 = .{},
    persist_session_cookies: c_int = 0,
    accept_language_list: StringUtf16 = .{},
    cookieable_schemes_list: StringUtf16 = .{},
    cookieable_schemes_exclude_defaults: c_int = 0,
};

pub const BrowserSettings = extern struct {
    size: usize = @sizeOf(BrowserSettings),
    windowless_frame_rate: c_int = 60,
    standard_font_family: StringUtf16 = .{},
    fixed_font_family: StringUtf16 = .{},
    serif_font_family: StringUtf16 = .{},
    sans_serif_font_family: StringUtf16 = .{},
    cursive_font_family: StringUtf16 = .{},
    fantasy_font_family: StringUtf16 = .{},
    default_font_size: c_int = 0,
    default_fixed_font_size: c_int = 0,
    minimum_font_size: c_int = 0,
    minimum_logical_font_size: c_int = 0,
    default_encoding: StringUtf16 = .{},
    remote_fonts: c_int = 0,
    javascript: c_int = 0,
    javascript_close_windows: c_int = 0,
    javascript_access_clipboard: c_int = 0,
    javascript_dom_paste: c_int = 0,
    image_loading: c_int = 0,
    image_shrink_standalone_to_fit: c_int = 0,
    text_area_resize: c_int = 0,
    tab_to_links: c_int = 0,
    local_storage: c_int = 0,
    databases_deprecated: c_int = 0,
    webgl: c_int = 0,
    background_color: u32 = 0xFFFFFFFF,
    chrome_status_bubble: c_int = 0,
    chrome_zoom_bubble: c_int = 0,
};

pub const BaseRefCounted = extern struct {
    size: usize = 0,
    add_ref: ?*const fn (*BaseRefCounted) callconv(.c) void = null,
    release: ?*const fn (*BaseRefCounted) callconv(.c) c_int = null,
    has_one_ref: ?*const fn (*BaseRefCounted) callconv(.c) c_int = null,
    has_at_least_one_ref: ?*const fn (*BaseRefCounted) callconv(.c) c_int = null,
};

pub const App = extern struct {
    base: BaseRefCounted = .{},
    on_before_command_line_processing: ?*const fn (*App, ?*const StringUtf16, ?*CommandLine) callconv(.c) void = null,
    on_register_custom_schemes: ?*anyopaque = null,
    get_resource_bundle_handler: ?*anyopaque = null,
    get_browser_process_handler: ?*const fn (*App) callconv(.c) ?*BrowserProcessHandler = null,
    get_render_process_handler: ?*anyopaque = null,
};

pub const BrowserProcessHandler = extern struct {
    base: BaseRefCounted = .{},
    on_register_custom_preferences: ?*anyopaque = null,
    on_context_initialized: ?*anyopaque = null,
    on_before_child_process_launch: ?*anyopaque = null,
    on_already_running_app_relaunch: ?*anyopaque = null,
    on_schedule_message_pump_work: ?*const fn (*BrowserProcessHandler, i64) callconv(.c) void = null,
    get_default_client: ?*anyopaque = null,
    get_default_request_context_handler: ?*anyopaque = null,
};

pub const CommandLine = extern struct {
    base: BaseRefCounted = .{},
    is_valid: ?*anyopaque = null,
    is_read_only: ?*anyopaque = null,
    copy: ?*anyopaque = null,
    init_from_argv: ?*anyopaque = null,
    init_from_string: ?*anyopaque = null,
    reset: ?*anyopaque = null,
    get_argv: ?*anyopaque = null,
    get_command_line_string: ?*anyopaque = null,
    get_program: ?*anyopaque = null,
    set_program: ?*anyopaque = null,
    has_switches: ?*anyopaque = null,
    has_switch: ?*anyopaque = null,
    get_switch_value: ?*anyopaque = null,
    get_switches: ?*anyopaque = null,
    append_switch: ?*const fn (*CommandLine, *const StringUtf16) callconv(.c) void = null,
    append_switch_with_value: ?*const fn (*CommandLine, *const StringUtf16, *const StringUtf16) callconv(.c) void = null,
    has_arguments: ?*anyopaque = null,
    get_arguments: ?*anyopaque = null,
    append_argument: ?*anyopaque = null,
    prepend_wrapper: ?*anyopaque = null,
    remove_switch: ?*const fn (*CommandLine, *const StringUtf16) callconv(.c) void = null, // CEF_API_ADDED(14100)
};

pub const Client = extern struct {
    base: BaseRefCounted = .{},
    get_audio_handler: ?*anyopaque = null,
    get_command_handler: ?*anyopaque = null,
    get_context_menu_handler: ?*const fn (*Client) callconv(.c) ?*ContextMenuHandler = null,
    get_dialog_handler: ?*const fn (*Client) callconv(.c) ?*DialogHandler = null,
    get_display_handler: ?*const fn (*Client) callconv(.c) ?*DisplayHandler = null,
    get_download_handler: ?*const fn (*Client) callconv(.c) ?*DownloadHandler = null,
    get_drag_handler: ?*anyopaque = null,
    get_find_handler: ?*const fn (*Client) callconv(.c) ?*FindHandler = null,
    get_focus_handler: ?*anyopaque = null,
    get_frame_handler: ?*anyopaque = null,
    get_permission_handler: ?*const fn (*Client) callconv(.c) ?*PermissionHandler = null,
    get_jsdialog_handler: ?*const fn (*Client) callconv(.c) ?*JSDialogHandler = null,
    get_keyboard_handler: ?*anyopaque = null,
    get_life_span_handler: ?*const fn (*Client) callconv(.c) ?*LifeSpanHandler = null,
    get_load_handler: ?*const fn (*Client) callconv(.c) ?*LoadHandler = null,
    get_print_handler: ?*anyopaque = null,
    get_render_handler: ?*const fn (*Client) callconv(.c) ?*RenderHandler = null,
    get_request_handler: ?*const fn (*Client) callconv(.c) ?*RequestHandler = null,
    on_process_message_received: ?*anyopaque = null,
    get_input_handler: ?*anyopaque = null, // CEF_API_ADDED(15800)
};

pub const RenderHandler = extern struct {
    base: BaseRefCounted = .{},
    get_accessibility_handler: ?*anyopaque = null,
    get_root_screen_rect: ?*anyopaque = null,
    get_view_rect: ?*const fn (*RenderHandler, ?*Browser, ?*Rect) callconv(.c) void = null,
    get_screen_point: ?*anyopaque = null,
    get_screen_info: ?*const fn (*RenderHandler, ?*Browser, ?*ScreenInfo) callconv(.c) c_int = null,
    on_popup_show: ?*anyopaque = null,
    on_popup_size: ?*anyopaque = null,
    on_paint: ?*const fn (*RenderHandler, ?*Browser, c_int, usize, ?*const Rect, ?*const u8, c_int, c_int) callconv(.c) void = null,
    on_accelerated_paint: ?*anyopaque = null,
    get_touch_handle_size: ?*anyopaque = null,
    on_touch_handle_state_changed: ?*anyopaque = null,
    start_dragging: ?*anyopaque = null,
    update_drag_cursor: ?*anyopaque = null,
    on_scroll_offset_changed: ?*anyopaque = null,
    on_ime_composition_range_changed: ?*anyopaque = null,
    on_text_selection_changed: ?*anyopaque = null,
    on_virtual_keyboard_requested: ?*anyopaque = null,
};

pub const DisplayHandler = extern struct {
    base: BaseRefCounted = .{},
    on_address_change: ?*const fn (*DisplayHandler, ?*Browser, ?*Frame, ?*const StringUtf16) callconv(.c) void = null,
    on_title_change: ?*const fn (*DisplayHandler, ?*Browser, ?*const StringUtf16) callconv(.c) void = null,
    on_favicon_urlchange: ?*const fn (*DisplayHandler, ?*Browser, ?*anyopaque) callconv(.c) void = null,
    on_fullscreen_mode_change: ?*const fn (*DisplayHandler, ?*Browser, c_int) callconv(.c) void = null,
    on_tooltip: ?*anyopaque = null,
    on_status_message: ?*anyopaque = null,
    on_console_message: ?*anyopaque = null,
    on_auto_resize: ?*anyopaque = null,
    on_loading_progress_change: ?*anyopaque = null,
    on_cursor_change: ?*const fn (*DisplayHandler, ?*Browser, ?*anyopaque, c_int, ?*const anyopaque) callconv(.c) c_int = null,
    on_media_access_change: ?*anyopaque = null,
    on_contents_bounds_change: ?*anyopaque = null, // CEF_API_ADDED(13700)
    get_root_window_screen_rect: ?*anyopaque = null, // CEF_API_ADDED(13700)
};

pub const LoadHandler = extern struct {
    base: BaseRefCounted = .{},
    on_loading_state_change: ?*const fn (*LoadHandler, ?*Browser, c_int, c_int, c_int) callconv(.c) void = null,
    on_load_start: ?*const fn (*LoadHandler, ?*Browser, ?*Frame, c_int) callconv(.c) void = null,
    on_load_end: ?*anyopaque = null,
    on_load_error: ?*const fn (*LoadHandler, ?*Browser, ?*Frame, c_int, ?*const StringUtf16, ?*const StringUtf16) callconv(.c) void = null,
};

pub const RequestHandler = extern struct {
    base: BaseRefCounted = .{},
    on_before_browse: ?*const fn (*RequestHandler, ?*Browser, ?*Frame, ?*Request, c_int, c_int) callconv(.c) c_int = null,
    on_open_urlfrom_tab: ?*anyopaque = null,
    get_resource_request_handler: ?*anyopaque = null,
    get_auth_credentials: ?*anyopaque = null,
    on_certificate_error: ?*anyopaque = null,
    on_select_client_certificate: ?*anyopaque = null,
    on_render_view_ready: ?*anyopaque = null,
    on_render_process_unresponsive: ?*anyopaque = null,
    on_render_process_responsive: ?*anyopaque = null,
    on_render_process_terminated: ?*const fn (*RequestHandler, ?*Browser, c_int, c_int, ?*const StringUtf16) callconv(.c) void = null,
    on_document_available_in_main_frame: ?*anyopaque = null,
};

pub const LifeSpanHandler = extern struct {
    base: BaseRefCounted = .{},
    on_before_popup: ?*const fn (
        *LifeSpanHandler,
        ?*Browser,
        ?*Frame,
        c_int,
        ?*const StringUtf16,
        ?*const StringUtf16,
        c_int,
        c_int,
        ?*const anyopaque,
        ?*WindowInfo,
        ?*?*Client,
        ?*BrowserSettings,
        ?*?*anyopaque,
        ?*c_int,
    ) callconv(.c) c_int = null,
    on_before_popup_aborted: ?*const fn (*LifeSpanHandler, ?*Browser, c_int) callconv(.c) void = null,
    on_before_dev_tools_popup: ?*anyopaque = null,
    on_after_created: ?*const fn (*LifeSpanHandler, ?*Browser) callconv(.c) void = null,
    do_close: ?*anyopaque = null,
    on_before_close: ?*const fn (*LifeSpanHandler, ?*Browser) callconv(.c) void = null,
};

pub const JSDialogCallback = extern struct {
    base: BaseRefCounted = .{},
    cont: ?*const fn (*JSDialogCallback, c_int, ?*const StringUtf16) callconv(.c) void = null,
};

pub const JSDialogHandler = extern struct {
    base: BaseRefCounted = .{},
    on_jsdialog: ?*const fn (
        *JSDialogHandler,
        ?*Browser,
        ?*const StringUtf16,
        c_int,
        ?*const StringUtf16,
        ?*const StringUtf16,
        ?*JSDialogCallback,
        ?*c_int,
    ) callconv(.c) c_int = null,
    on_before_unload_dialog: ?*const fn (*JSDialogHandler, ?*Browser, ?*const StringUtf16, c_int, ?*JSDialogCallback) callconv(.c) c_int = null,
    on_reset_dialog_state: ?*anyopaque = null,
    on_dialog_closed: ?*anyopaque = null,
};

pub const FindHandler = extern struct {
    base: BaseRefCounted = .{},
    on_find_result: ?*const fn (*FindHandler, ?*Browser, c_int, c_int, ?*const Rect, c_int, c_int) callconv(.c) void = null,
};

pub const DevToolsMessageObserver = extern struct {
    base: BaseRefCounted = .{},
    on_dev_tools_message: ?*anyopaque = null,
    on_dev_tools_method_result: ?*const fn (*DevToolsMessageObserver, ?*Browser, c_int, c_int, ?*const u8, usize) callconv(.c) void = null,
    on_dev_tools_event: ?*const fn (*DevToolsMessageObserver, ?*Browser, ?*const StringUtf16, ?*const u8, usize) callconv(.c) void = null,
    on_dev_tools_agent_attached: ?*anyopaque = null,
    on_dev_tools_agent_detached: ?*anyopaque = null,
};

pub const MediaAccessCallback = extern struct {
    base: BaseRefCounted = .{},
    cont: ?*const fn (*MediaAccessCallback, u32) callconv(.c) void = null,
    cancel: ?*const fn (*MediaAccessCallback) callconv(.c) void = null,
};

pub const PermissionPromptCallback = extern struct {
    base: BaseRefCounted = .{},
    cont: ?*const fn (*PermissionPromptCallback, c_int) callconv(.c) void = null,
};

pub const PermissionHandler = extern struct {
    base: BaseRefCounted = .{},
    on_request_media_access_permission: ?*const fn (*PermissionHandler, ?*Browser, ?*Frame, ?*const StringUtf16, u32, ?*MediaAccessCallback) callconv(.c) c_int = null,
    on_show_permission_prompt: ?*const fn (*PermissionHandler, ?*Browser, u64, ?*const StringUtf16, u32, ?*PermissionPromptCallback) callconv(.c) c_int = null,
    on_dismiss_permission_prompt: ?*const fn (*PermissionHandler, ?*Browser, u64, c_int) callconv(.c) void = null,
};

pub const BeforeDownloadCallback = extern struct {
    base: BaseRefCounted = .{},
    cont: ?*const fn (*BeforeDownloadCallback, ?*const StringUtf16, c_int) callconv(.c) void = null,
};

pub const DownloadItemCallback = extern struct {
    base: BaseRefCounted = .{},
    cancel: ?*const fn (*DownloadItemCallback) callconv(.c) void = null,
    pause: ?*const fn (*DownloadItemCallback) callconv(.c) void = null,
    resume_fn: ?*const fn (*DownloadItemCallback) callconv(.c) void = null,
};

pub const DownloadItem = extern struct {
    base: BaseRefCounted = .{},
    is_valid: ?*const fn (*DownloadItem) callconv(.c) c_int = null,
    is_in_progress: ?*const fn (*DownloadItem) callconv(.c) c_int = null,
    is_complete: ?*const fn (*DownloadItem) callconv(.c) c_int = null,
    is_canceled: ?*const fn (*DownloadItem) callconv(.c) c_int = null,
    is_interrupted: ?*const fn (*DownloadItem) callconv(.c) c_int = null,
    get_interrupt_reason: ?*anyopaque = null,
    get_current_speed: ?*anyopaque = null,
    get_percent_complete: ?*anyopaque = null,
    get_total_bytes: ?*const fn (*DownloadItem) callconv(.c) i64 = null,
    get_received_bytes: ?*const fn (*DownloadItem) callconv(.c) i64 = null,
    get_start_time: ?*anyopaque = null,
    get_end_time: ?*anyopaque = null,
    get_full_path: ?*const fn (*DownloadItem) callconv(.c) ?*StringUtf16 = null,
    get_id: ?*const fn (*DownloadItem) callconv(.c) u32 = null,
    get_url: ?*const fn (*DownloadItem) callconv(.c) ?*StringUtf16 = null,
    get_original_url: ?*anyopaque = null,
    get_suggested_file_name: ?*const fn (*DownloadItem) callconv(.c) ?*StringUtf16 = null,
    get_content_disposition: ?*anyopaque = null,
    get_mime_type: ?*const fn (*DownloadItem) callconv(.c) ?*StringUtf16 = null,
    is_paused: ?*const fn (*DownloadItem) callconv(.c) c_int = null, // CEF_API_ADDED(14400)
};

pub const DownloadHandler = extern struct {
    base: BaseRefCounted = .{},
    can_download: ?*const fn (*DownloadHandler, ?*Browser, ?*const StringUtf16, ?*const StringUtf16) callconv(.c) c_int = null,
    on_before_download: ?*const fn (*DownloadHandler, ?*Browser, ?*DownloadItem, ?*const StringUtf16, ?*BeforeDownloadCallback) callconv(.c) c_int = null,
    on_download_updated: ?*const fn (*DownloadHandler, ?*Browser, ?*DownloadItem, ?*DownloadItemCallback) callconv(.c) void = null,
};

pub const ContextMenuParams = extern struct {
    base: BaseRefCounted = .{},
    get_xcoord: ?*const fn (*ContextMenuParams) callconv(.c) c_int = null,
    get_ycoord: ?*const fn (*ContextMenuParams) callconv(.c) c_int = null,
    get_type_flags: ?*anyopaque = null,
    get_link_url: ?*const fn (*ContextMenuParams) callconv(.c) ?*StringUtf16 = null,
    get_unfiltered_link_url: ?*anyopaque = null,
    get_source_url: ?*const fn (*ContextMenuParams) callconv(.c) ?*StringUtf16 = null,
    has_image_contents: ?*anyopaque = null,
    get_title_text: ?*anyopaque = null,
    get_page_url: ?*anyopaque = null,
    get_frame_url: ?*anyopaque = null,
    get_frame_charset: ?*anyopaque = null,
    get_media_type: ?*const fn (*ContextMenuParams) callconv(.c) c_int = null,
    get_media_state_flags: ?*anyopaque = null,
    get_selection_text: ?*const fn (*ContextMenuParams) callconv(.c) ?*StringUtf16 = null,
    get_misspelled_word: ?*anyopaque = null,
    get_dictionary_suggestions: ?*anyopaque = null,
    is_editable: ?*const fn (*ContextMenuParams) callconv(.c) c_int = null,
    is_spell_check_enabled: ?*anyopaque = null,
    get_edit_state_flags: ?*const fn (*ContextMenuParams) callconv(.c) u32 = null,
};

pub const MenuModelPrefix = extern struct {
    base: BaseRefCounted = .{},
    is_sub_menu: ?*anyopaque = null,
    clear: ?*const fn (*MenuModelPrefix) callconv(.c) c_int = null,
};

pub const ContextMenuHandler = extern struct {
    base: BaseRefCounted = .{},
    on_before_context_menu: ?*const fn (*ContextMenuHandler, ?*Browser, ?*Frame, ?*ContextMenuParams, ?*MenuModelPrefix) callconv(.c) void = null,
    run_context_menu: ?*anyopaque = null,
    on_context_menu_command: ?*anyopaque = null,
    on_context_menu_dismissed: ?*anyopaque = null,
    run_quick_menu: ?*anyopaque = null,
    on_quick_menu_command: ?*anyopaque = null,
    on_quick_menu_dismissed: ?*anyopaque = null,
};

pub const FileDialogCallback = extern struct {
    base: BaseRefCounted = .{},
    cont: ?*const fn (*FileDialogCallback, ?*anyopaque) callconv(.c) void = null,
    cancel: ?*const fn (*FileDialogCallback) callconv(.c) void = null,
};

pub const DialogHandler = extern struct {
    base: BaseRefCounted = .{},
    on_file_dialog: ?*const fn (
        *DialogHandler,
        ?*Browser,
        c_int,
        ?*const StringUtf16,
        ?*const StringUtf16,
        ?*anyopaque,
        ?*anyopaque,
        ?*anyopaque,
        ?*FileDialogCallback,
    ) callconv(.c) c_int = null,
};

pub const RequestContextSettingsApi = extern struct {
    base: BaseRefCounted = .{},
    has_preference: ?*anyopaque = null,
    get_preference: ?*anyopaque = null,
    get_all_preferences: ?*anyopaque = null,
    can_set_preference: ?*anyopaque = null,
    set_preference: ?*anyopaque = null,
    add_preference_observer: ?*anyopaque = null,
    is_same: ?*anyopaque = null,
    is_sharing_with: ?*anyopaque = null,
    is_global: ?*anyopaque = null,
    get_handler: ?*anyopaque = null,
    get_cache_path: ?*anyopaque = null,
    get_cookie_manager: ?*anyopaque = null,
    register_scheme_handler_factory: ?*anyopaque = null,
    clear_scheme_handler_factories: ?*anyopaque = null,
    clear_certificate_exceptions: ?*anyopaque = null,
    clear_http_auth_credentials: ?*anyopaque = null,
    close_all_connections: ?*anyopaque = null,
    resolve_host: ?*anyopaque = null,
    get_media_router: ?*anyopaque = null,
    get_website_setting: ?*anyopaque = null,
    set_website_setting: ?*anyopaque = null,
    get_content_setting: ?*const fn (*RequestContextSettingsApi, *const StringUtf16, *const StringUtf16, c_int) callconv(.c) c_int = null,
    set_content_setting: ?*const fn (*RequestContextSettingsApi, *const StringUtf16, *const StringUtf16, c_int, c_int) callconv(.c) void = null,
};

pub const Browser = extern struct {
    base: BaseRefCounted = .{},
    is_valid: ?*const fn (*Browser) callconv(.c) c_int = null,
    get_host: ?*const fn (*Browser) callconv(.c) ?*BrowserHost = null,
    can_go_back: ?*const fn (*Browser) callconv(.c) c_int = null,
    go_back: ?*const fn (*Browser) callconv(.c) void = null,
    can_go_forward: ?*const fn (*Browser) callconv(.c) c_int = null,
    go_forward: ?*const fn (*Browser) callconv(.c) void = null,
    is_loading: ?*const fn (*Browser) callconv(.c) c_int = null,
    reload: ?*const fn (*Browser) callconv(.c) void = null,
    reload_ignore_cache: ?*const fn (*Browser) callconv(.c) void = null,
    stop_load: ?*const fn (*Browser) callconv(.c) void = null,
    get_identifier: ?*const fn (*Browser) callconv(.c) c_int = null,
    is_same: ?*anyopaque = null,
    is_popup: ?*anyopaque = null,
    has_document: ?*anyopaque = null,
    get_main_frame: ?*const fn (*Browser) callconv(.c) ?*Frame = null,
    get_focused_frame: ?*const fn (*Browser) callconv(.c) ?*Frame = null,
    get_frame_by_identifier: ?*anyopaque = null,
    get_frame_by_name: ?*anyopaque = null,
    get_frame_count: ?*anyopaque = null,
    get_frame_identifiers: ?*anyopaque = null,
    get_frame_names: ?*anyopaque = null,
};

pub const DownloadImageCallback = extern struct {
    base: BaseRefCounted,
    on_download_image_finished: *const fn (*DownloadImageCallback, ?*const StringUtf16, c_int, ?*Image) callconv(.c) void,
};

pub const Image = extern struct {
    base: BaseRefCounted,
    is_empty: ?*anyopaque,
    is_same: ?*anyopaque,
    add_bitmap: ?*anyopaque,
    add_png: ?*anyopaque,
    add_jpeg: ?*anyopaque,
    get_width: ?*anyopaque,
    get_height: ?*anyopaque,
    has_representation: ?*anyopaque,
    remove_representation: ?*anyopaque,
    get_representation_info: ?*anyopaque,
    get_as_bitmap: ?*anyopaque,
    get_as_png: *const fn (*Image, f32, c_int, *c_int, *c_int) callconv(.c) ?*BinaryValue,
    get_as_jpeg: ?*anyopaque,
};

pub const BinaryValue = extern struct {
    base: BaseRefCounted,
    is_valid: ?*anyopaque,
    is_owned: ?*anyopaque,
    is_same: ?*anyopaque,
    is_equal: ?*anyopaque,
    copy: ?*anyopaque,
    get_raw_data: *const fn (*BinaryValue) callconv(.c) ?[*]const u8,
    get_size: *const fn (*BinaryValue) callconv(.c) usize,
    get_data: ?*anyopaque,
};

pub const BrowserHost = extern struct {
    base: BaseRefCounted = .{},
    get_browser: ?*anyopaque = null,
    close_browser: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    try_close_browser: ?*anyopaque = null,
    is_ready_to_be_closed: ?*anyopaque = null,
    set_focus: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    get_window_handle: ?*anyopaque = null,
    get_opener_window_handle: ?*anyopaque = null,
    get_opener_identifier: ?*anyopaque = null,
    has_view: ?*anyopaque = null,
    get_client: ?*anyopaque = null,
    get_request_context: ?*const fn (*BrowserHost) callconv(.c) ?*RequestContextSettingsApi = null,
    can_zoom: ?*anyopaque = null,
    zoom: ?*anyopaque = null,
    get_default_zoom_level: ?*anyopaque = null,
    get_zoom_level: ?*anyopaque = null,
    set_zoom_level: ?*const fn (*BrowserHost, f64) callconv(.c) void = null,
    run_file_dialog: ?*anyopaque = null,
    start_download: ?*const fn (*BrowserHost, *const StringUtf16) callconv(.c) void = null,
    download_image: ?*const fn (*BrowserHost, *const StringUtf16, c_int, u32, c_int, *DownloadImageCallback) callconv(.c) void = null,
    print: ?*const fn (*BrowserHost) callconv(.c) void = null,
    print_to_pdf: ?*anyopaque = null,
    find: ?*const fn (*BrowserHost, *const StringUtf16, c_int, c_int, c_int) callconv(.c) void = null,
    stop_finding: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    show_dev_tools: ?*const fn (*BrowserHost, ?*const WindowInfo, ?*Client, ?*const BrowserSettings, ?*const Point) callconv(.c) void = null,
    close_dev_tools: ?*anyopaque = null,
    has_dev_tools: ?*anyopaque = null,
    send_dev_tools_message: ?*const fn (*BrowserHost, [*]const u8, usize) callconv(.c) c_int = null,
    execute_dev_tools_method: ?*anyopaque = null,
    add_dev_tools_message_observer: ?*const fn (*BrowserHost, *DevToolsMessageObserver) callconv(.c) ?*BaseRefCounted = null,
    get_navigation_entries: ?*anyopaque = null,
    replace_misspelling: ?*anyopaque = null,
    add_word_to_dictionary: ?*anyopaque = null,
    is_window_rendering_disabled: ?*anyopaque = null,
    was_resized: ?*const fn (*BrowserHost) callconv(.c) void = null,
    was_hidden: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    notify_screen_info_changed: ?*const fn (*BrowserHost) callconv(.c) void = null,
    invalidate: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    send_external_begin_frame: ?*anyopaque = null,
    send_key_event: ?*const fn (*BrowserHost, *const KeyEvent) callconv(.c) void = null,
    send_mouse_click_event: ?*const fn (*BrowserHost, *const MouseEvent, c_int, c_int, c_int) callconv(.c) void = null,
    send_mouse_move_event: ?*const fn (*BrowserHost, *const MouseEvent, c_int) callconv(.c) void = null,
    send_mouse_wheel_event: ?*const fn (*BrowserHost, *const MouseEvent, c_int, c_int) callconv(.c) void = null,
    send_touch_event: ?*anyopaque = null,
    send_capture_lost_event: ?*anyopaque = null,
    notify_move_or_resize_started: ?*anyopaque = null,
    get_windowless_frame_rate: ?*anyopaque = null,
    set_windowless_frame_rate: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    ime_set_composition: ?*const fn (*BrowserHost, *const StringUtf16, usize, ?*const CompositionUnderline, *const Range, *const Range) callconv(.c) void = null,
    ime_commit_text: ?*const fn (*BrowserHost, *const StringUtf16, *const Range, c_int) callconv(.c) void = null,
    ime_finish_composing_text: ?*anyopaque = null,
    ime_cancel_composition: ?*const fn (*BrowserHost) callconv(.c) void = null,
    drag_target_drag_enter: ?*anyopaque = null,
    drag_target_drag_over: ?*anyopaque = null,
    drag_target_drag_leave: ?*anyopaque = null,
    drag_target_drop: ?*anyopaque = null,
    drag_source_ended_at: ?*anyopaque = null,
    drag_source_system_drag_ended: ?*anyopaque = null,
    get_visible_navigation_entry: ?*anyopaque = null,
    set_accessibility_state: ?*anyopaque = null,
    set_auto_resize_enabled: ?*anyopaque = null,
    set_audio_muted: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    is_audio_muted: ?*anyopaque = null,
    is_fullscreen: ?*anyopaque = null,
    exit_fullscreen: ?*const fn (*BrowserHost, c_int) callconv(.c) void = null,
    can_execute_chrome_command: ?*anyopaque = null,
    execute_chrome_command: ?*anyopaque = null,
    is_render_process_unresponsive: ?*anyopaque = null,
    get_runtime_style: ?*anyopaque = null,
    send_keyboard_event: ?*const fn (*BrowserHost, *const KeyboardInputEvent) callconv(.c) void = null, // CEF_API_ADDED(15800)
    send_mouse_event: ?*const fn (*BrowserHost, *const MouseInputEvent) callconv(.c) void = null, // CEF_API_ADDED(15800)
    send_gesture_event: ?*anyopaque = null, // CEF_API_ADDED(15800)
    send_wheel_event: ?*const fn (*BrowserHost, *const WheelInputEvent) callconv(.c) void = null, // CEF_API_ADDED(15800)
};

pub const Frame = extern struct {
    base: BaseRefCounted = .{},
    is_valid: ?*const fn (*Frame) callconv(.c) c_int = null,
    undo: ?*const fn (*Frame) callconv(.c) void = null,
    redo: ?*const fn (*Frame) callconv(.c) void = null,
    cut: ?*const fn (*Frame) callconv(.c) void = null,
    copy: ?*const fn (*Frame) callconv(.c) void = null,
    paste: ?*const fn (*Frame) callconv(.c) void = null,
    paste_and_match_style: ?*anyopaque = null,
    del: ?*anyopaque = null,
    select_all: ?*const fn (*Frame) callconv(.c) void = null,
    view_source: ?*anyopaque = null,
    get_source: ?*anyopaque = null,
    get_text: ?*anyopaque = null,
    load_request: ?*anyopaque = null,
    load_url: ?*const fn (*Frame, *const StringUtf16) callconv(.c) void = null,
    execute_java_script: ?*anyopaque = null,
    is_main: ?*const fn (*Frame) callconv(.c) c_int = null,
    is_focused: ?*anyopaque = null,
    get_name: ?*anyopaque = null,
    get_identifier: ?*anyopaque = null,
    get_parent: ?*anyopaque = null,
    get_url: ?*anyopaque = null,
    get_browser: ?*anyopaque = null,
    get_v8context: ?*anyopaque = null,
    visit_dom: ?*anyopaque = null,
    create_urlrequest: ?*anyopaque = null,
    send_process_message: ?*anyopaque = null,
};

pub const Request = extern struct {
    base: BaseRefCounted = .{},
    is_read_only: ?*anyopaque = null,
    get_url: ?*const fn (*Request) callconv(.c) ?*StringUtf16 = null,
    set_url: ?*anyopaque = null,
    get_method: ?*anyopaque = null,
    set_method: ?*anyopaque = null,
    set_referrer: ?*anyopaque = null,
    get_referrer_url: ?*anyopaque = null,
    get_referrer_policy: ?*anyopaque = null,
    get_post_data: ?*anyopaque = null,
    set_post_data: ?*anyopaque = null,
    get_header_map: ?*anyopaque = null,
    set_header_map: ?*anyopaque = null,
    get_header_by_name: ?*anyopaque = null,
    set_header_by_name: ?*anyopaque = null,
    set: ?*anyopaque = null,
    get_flags: ?*anyopaque = null,
    set_flags: ?*anyopaque = null,
    get_first_party_for_cookies: ?*anyopaque = null,
    set_first_party_for_cookies: ?*anyopaque = null,
    get_resource_type: ?*anyopaque = null,
    get_transition_type: ?*const fn (*Request) callconv(.c) c_uint = null,
    get_identifier: ?*anyopaque = null,
};

pub fn addRef(ptr: anytype) void {
    const p = if (@typeInfo(@TypeOf(ptr)) == .optional) (ptr orelse return) else ptr;
    const b: *BaseRefCounted = @ptrCast(@alignCast(p));
    if (b.add_ref) |fn_ptr| fn_ptr(b);
}

pub fn release(ptr: anytype) void {
    const p = if (@typeInfo(@TypeOf(ptr)) == .optional) (ptr orelse return) else ptr;
    const b: *BaseRefCounted = @ptrCast(@alignCast(p));
    if (b.release) |fn_ptr| _ = fn_ptr(b);
}

test "CEF 158 64-bit ABI struct sizes and offsets match official headers" {
    if (@sizeOf(usize) != 8) return;
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(BaseRefCounted));
    try std.testing.expectEqual(48, @sizeOf(DownloadImageCallback));
    try std.testing.expectEqual(128, @offsetOf(Image, "get_as_png"));
    try std.testing.expectEqual(80, @offsetOf(BinaryValue, "get_raw_data"));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Rect));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(WheelInputEvent));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(WheelInputEvent, "size"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(WheelInputEvent, "modifiers"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(WheelInputEvent, "timestamp"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(WheelInputEvent, "x"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(WheelInputEvent, "delta_x"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(WheelInputEvent, "delta_units"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(WheelInputEvent, "acceleration_ratio_x"));

    try std.testing.expectEqual(@as(usize, 112), @sizeOf(MouseInputEvent));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(MouseInputEvent, "size"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(MouseInputEvent, "type"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(MouseInputEvent, "modifiers"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(MouseInputEvent, "timestamp"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(MouseInputEvent, "x"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(MouseInputEvent, "button"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(MouseInputEvent, "pointer_type"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(MouseInputEvent, "pressure"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(MouseInputEvent, "tilt_x"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(MouseInputEvent, "tangential_pressure"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(MouseInputEvent, "is_raw_movement_event"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(MouseInputEvent, "menu_source_type"));

    try std.testing.expectEqual(@as(usize, 32), @sizeOf(CompositionUnderline));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(CompositionUnderline, "size"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(CompositionUnderline, "range"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(CompositionUnderline, "color"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(CompositionUnderline, "thick"));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(CompositionUnderline, "style"));
}
