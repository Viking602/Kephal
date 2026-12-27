//! Pure-Zig CEF 158 Off-Screen Rendering (OSR) multi-tab backend.
//! Direct C-API vtable calls + static `callconv(.c)` callbacks (zero CGO, zero purego, zero GC).
const std = @import("std");
const shared = @import("shared");
const wire = @import("wire.zig");
const policy = @import("policy.zig");
const keys = @import("keys.zig");
const platform = @import("platform.zig");
const hub_mod = @import("hub.zig");
const shm = @import("shm.zig");
const t = @import("cef_types.zig");
const cef_lib = @import("cef_lib.zig");

const Allocator = std.mem.Allocator;

const site_permission_names = [_][]const u8{
    "augmented reality",       "camera controls",      "camera",
    "screen capture controls", "clipboard-read",       "storage access",
    "disk quota",              "local fonts",          "location",
    "hand tracking",           "identity provider",    "idle detection",
    "microphone",              "MIDI",                 "multiple downloads",
    "notifications",           "keyboard lock",        "pointer lock",
    "protected media",         "protocol handler",     "storage access",
    "virtual reality",         "app installation",     "window management",
    "file system access",      "local network access", "local network access",
    "loopback network access", "sensors",              "browser sign-in",
};

const RenderWrap = struct { h: t.RenderHandler = .{}, backend: *CefBackend, tab_id: u64 };
const DisplayWrap = struct { h: t.DisplayHandler = .{}, backend: *CefBackend, tab_id: u64 };
const LoadWrap = struct { h: t.LoadHandler = .{}, backend: *CefBackend, tab_id: u64 };
const ReqWrap = struct { h: t.RequestHandler = .{}, backend: *CefBackend, tab_id: u64 };
const LifeWrap = struct { h: t.LifeSpanHandler = .{}, backend: *CefBackend, tab_id: u64 };
const JsdWrap = struct { h: t.JSDialogHandler = .{}, backend: *CefBackend, tab_id: u64 };
const FindWrap = struct { h: t.FindHandler = .{}, backend: *CefBackend, tab_id: u64 };
const CdpWrap = struct { h: t.DevToolsMessageObserver = .{}, backend: *CefBackend, tab_id: u64 };
const PermWrap = struct { h: t.PermissionHandler = .{}, backend: *CefBackend, tab_id: u64 };
const DlWrap = struct { h: t.DownloadHandler = .{}, backend: *CefBackend, tab_id: u64 };
const MenuWrap = struct { h: t.ContextMenuHandler = .{}, backend: *CefBackend, tab_id: u64 };
const FileDlgWrap = struct { h: t.DialogHandler = .{}, backend: *CefBackend, tab_id: u64 };
const ClientWrap = struct { h: t.Client = .{}, backend: *CefBackend, tab_id: u64 };

const TabHandlers = struct {
    render: RenderWrap,
    display: DisplayWrap,
    load: LoadWrap,
    req: ReqWrap,
    life: LifeWrap,
    jsd: JsdWrap,
    find: FindWrap,
    cdp: CdpWrap,
    perm: PermWrap,
    dl: DlWrap,
    menu: MenuWrap,
    file_dlg: FileDlgWrap,
    client: ClientWrap,

    fn create(a: Allocator, backend: *CefBackend, tab_id: u64) !*TabHandlers {
        const th = try a.create(TabHandlers);
        th.* = .{
            .render = .{ .backend = backend, .tab_id = tab_id },
            .display = .{ .backend = backend, .tab_id = tab_id },
            .load = .{ .backend = backend, .tab_id = tab_id },
            .req = .{ .backend = backend, .tab_id = tab_id },
            .life = .{ .backend = backend, .tab_id = tab_id },
            .jsd = .{ .backend = backend, .tab_id = tab_id },
            .find = .{ .backend = backend, .tab_id = tab_id },
            .cdp = .{ .backend = backend, .tab_id = tab_id },
            .perm = .{ .backend = backend, .tab_id = tab_id },
            .dl = .{ .backend = backend, .tab_id = tab_id },
            .menu = .{ .backend = backend, .tab_id = tab_id },
            .file_dlg = .{ .backend = backend, .tab_id = tab_id },
            .client = .{ .backend = backend, .tab_id = tab_id },
        };

        cef_lib.initBase(&th.render.h.base, @sizeOf(t.RenderHandler));
        th.render.h.get_view_rect = cbGetViewRect;
        th.render.h.get_screen_info = cbGetScreenInfo;
        th.render.h.on_paint = cbOnPaint;

        cef_lib.initBase(&th.display.h.base, @sizeOf(t.DisplayHandler));
        th.display.h.on_address_change = cbOnAddressChange;
        th.display.h.on_title_change = cbOnTitleChange;
        th.display.h.on_favicon_urlchange = cbOnFaviconUrlChange;
        th.display.h.on_cursor_change = cbOnCursorChange;
        th.display.h.on_fullscreen_mode_change = cbOnFullscreenModeChange;

        cef_lib.initBase(&th.load.h.base, @sizeOf(t.LoadHandler));
        th.load.h.on_loading_state_change = cbOnLoadingStateChange;
        th.load.h.on_load_start = cbOnLoadStart;
        th.load.h.on_load_error = cbOnLoadError;

        cef_lib.initBase(&th.req.h.base, @sizeOf(t.RequestHandler));
        th.req.h.on_before_browse = cbOnBeforeBrowse;
        th.req.h.on_render_process_terminated = cbOnRenderProcessTerminated;

        cef_lib.initBase(&th.life.h.base, @sizeOf(t.LifeSpanHandler));
        th.life.h.on_before_popup = cbOnBeforePopup;
        th.life.h.on_before_popup_aborted = cbOnBeforePopupAborted;
        th.life.h.on_after_created = cbOnAfterCreated;
        th.life.h.on_before_close = cbOnBeforeClose;

        cef_lib.initBase(&th.jsd.h.base, @sizeOf(t.JSDialogHandler));
        th.jsd.h.on_jsdialog = cbOnJSDialog;
        th.jsd.h.on_before_unload_dialog = cbOnBeforeUnloadDialog;

        cef_lib.initBase(&th.find.h.base, @sizeOf(t.FindHandler));
        th.find.h.on_find_result = cbOnFindResult;

        cef_lib.initBase(&th.cdp.h.base, @sizeOf(t.DevToolsMessageObserver));
        th.cdp.h.on_dev_tools_method_result = cbOnCdpMethodResult;
        th.cdp.h.on_dev_tools_event = cbOnCdpEvent;

        cef_lib.initBase(&th.perm.h.base, @sizeOf(t.PermissionHandler));
        th.perm.h.on_request_media_access_permission = cbOnRequestMediaAccess;
        th.perm.h.on_show_permission_prompt = cbOnShowPermissionPrompt;
        th.perm.h.on_dismiss_permission_prompt = cbOnDismissPermissionPrompt;

        cef_lib.initBase(&th.dl.h.base, @sizeOf(t.DownloadHandler));
        th.dl.h.can_download = cbCanDownload;
        th.dl.h.on_before_download = cbOnBeforeDownload;
        th.dl.h.on_download_updated = cbOnDownloadUpdated;

        cef_lib.initBase(&th.menu.h.base, @sizeOf(t.ContextMenuHandler));
        th.menu.h.on_before_context_menu = cbOnBeforeContextMenu;

        cef_lib.initBase(&th.file_dlg.h.base, @sizeOf(t.DialogHandler));
        th.file_dlg.h.on_file_dialog = cbOnFileDialog;

        cef_lib.initBase(&th.client.h.base, @sizeOf(t.Client));
        th.client.h.get_render_handler = cbGetRenderHandler;
        th.client.h.get_display_handler = cbGetDisplayHandler;
        th.client.h.get_load_handler = cbGetLoadHandler;
        th.client.h.get_request_handler = cbGetRequestHandler;
        th.client.h.get_life_span_handler = cbGetLifeSpanHandler;
        th.client.h.get_jsdialog_handler = cbGetJSDialogHandler;
        th.client.h.get_find_handler = cbGetFindHandler;
        th.client.h.get_permission_handler = cbGetPermissionHandler;
        th.client.h.get_download_handler = cbGetDownloadHandler;
        th.client.h.get_context_menu_handler = cbGetContextMenuHandler;
        th.client.h.get_dialog_handler = cbGetDialogHandler;
        return th;
    }
};

const PopupKey = struct {
    opener: u64,
    id: i32,
};

const PendingPopupInfo = struct {
    key: PopupKey,
    background: bool,
};

const PendingPermission = struct {
    id: u64 = 0,
    prompt_id: u64 = 0,
    media_cb: ?*t.MediaAccessCallback = null,
    prompt_cb: ?*t.PermissionPromptCallback = null,
    mask: u32 = 0,
    media: bool = false,
};

const PendingFilePicker = struct {
    id: u64 = 0,
    cb: ?*t.FileDialogCallback = null,
    multiple: bool = false,
};

const ActiveDownload = struct {
    id: u32,
    tab_id: u64,
    name: []u8,
    mime: []u8,
    source_url: []u8,
    path: []u8,
    state: []const u8 = "waiting",
    bytes: u64 = 0,
    total: u64 = 0,
    before_cb: ?*t.BeforeDownloadCallback = null,
    control_cb: ?*t.DownloadItemCallback = null,

    fn deinit(self: *ActiveDownload, a: Allocator) void {
        a.free(self.name);
        a.free(self.mime);
        a.free(self.source_url);
        a.free(self.path);
        a.destroy(self);
    }
};

const StoredContextMenu = struct {
    id: u64 = 0,
    x: i32 = 0,
    y: i32 = 0,
    link: []u8 = &.{},
    image: []u8 = &.{},
    edit: bool = false,

    fn clear(self: *StoredContextMenu, a: Allocator) void {
        if (self.link.len > 0) a.free(self.link);
        if (self.image.len > 0) a.free(self.image);
        self.* = .{};
    }
};

const OwnedTabSnap = struct {
    tab_id: u64,
    url: []u8,
    title: []u8,
    favicon: []u8 = &.{},
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    zoom: f64 = 1.0,
    cursor: []const u8 = "default",
    load_error: []u8,
    context_kind: []u8,
    context_workspace: []u8,
    context_grant: []u8,
    agent_driven: bool = false,
    document: u64 = 0,
    audible: bool = false,
    fullscreen: bool = false,
    muted: bool = false,

    fn init(a: Allocator, tab_id: u64, url: []const u8, title: []const u8, zoom: f64, ctx: wire.ContextKind, agent_driven: bool, loading: bool) !OwnedTabSnap {
        return .{
            .tab_id = tab_id,
            .url = try a.dupe(u8, url),
            .title = try a.dupe(u8, title),
            .loading = loading,
            .zoom = zoom,
            .load_error = try a.dupe(u8, ""),
            .context_kind = try a.dupe(u8, if (ctx.kind.len > 0) ctx.kind else "default"),
            .context_workspace = try a.dupe(u8, ctx.workspace),
            .context_grant = try a.dupe(u8, ctx.grant),
            .agent_driven = agent_driven,
        };
    }

    fn deinit(self: *OwnedTabSnap, a: Allocator) void {
        a.free(self.url);
        a.free(self.title);
        a.free(self.favicon);
        a.free(self.load_error);
        a.free(self.context_kind);
        a.free(self.context_workspace);
        a.free(self.context_grant);
    }

    fn view(self: *const OwnedTabSnap) wire.TabSnapshot {
        return .{
            .tab_id = self.tab_id,
            .url = self.url,
            .title = self.title,
            .favicon = self.favicon,
            .loading = self.loading,
            .can_go_back = self.can_go_back,
            .can_go_forward = self.can_go_forward,
            .zoom = self.zoom,
            .cursor = self.cursor,
            .load_error = self.load_error,
            .context = .{
                .kind = self.context_kind,
                .workspace = self.context_workspace,
                .grant = self.context_grant,
            },
            .agent_driven = self.agent_driven,
            .document = self.document,
            .audible = self.audible,
            .fullscreen = self.fullscreen,
            .muted = self.muted,
        };
    }
};

pub const CefTab = struct {
    a: Allocator,
    backend: *CefBackend,
    tab_id: u64,
    handlers: *TabHandlers,
    browser: ?*t.Browser = null,
    host: ?*t.BrowserHost = null,
    cdp_reg: ?*t.BaseRefCounted = null,

    width_pt: f32,
    height_pt: f32,
    scale: f32,
    last_paint_w: u32 = 0,
    last_paint_h: u32 = 0,
    last_paint_scale: f32 = 0,
    awake: bool = true,
    keep_alive: bool = false,
    manual_input: policy.ManualInput = .inactive,
    frozen: bool = false,
    held_buttons: u32 = 0,
    frame_seq: u64 = 0,
    popup: ?PendingPopupInfo = null,

    snap: OwnedTabSnap,
    favicon_source: ?u64 = null,
    ring: shm.TabRing,

    next_dialog_id: u64 = 0,
    pending_dialog_id: u64 = 0,
    pending_dialog_cb: ?*t.JSDialogCallback = null,
    permission: PendingPermission = .{},
    file_picker: PendingFilePicker = .{},
    context_menu: StoredContextMenu = .{},
    downloads: std.AutoHashMapUnmanaged(u32, *ActiveDownload) = .empty,
    cdp_pending: std.AutoHashMapUnmanaged(i32, u64) = .empty,

    fn destroy(self: *CefTab) void {
        const a = self.a;
        self.ring.deinit();
        self.snap.deinit(a);
        self.context_menu.clear(a);
        var dit = self.downloads.valueIterator();
        while (dit.next()) |dp| dp.*.deinit(a);
        self.downloads.deinit(a);
        self.cdp_pending.deinit(a);
        a.destroy(self.handlers);
        a.destroy(self);
    }

    fn attachBrowser(self: *CefTab, br: *t.Browser) void {
        self.browser = br;
        if (br.get_host) |get_h| {
            self.host = get_h(br);
        }
        if (self.host) |h| {
            if (h.add_dev_tools_message_observer) |add_obs| {
                self.cdp_reg = add_obs(h, &self.handlers.cdp.h);
            }
            if (!self.awake and !self.keep_alive) {
                if (h.was_hidden) |wh| wh(h, 1);
            }
        }
    }

    fn releaseBrowser(self: *CefTab, close_browser: bool) void {
        self.awake = false;
        self.ring.release(self.backend.hub);
        if (self.pending_dialog_cb) |cb| {
            self.pending_dialog_cb = null;
            self.pending_dialog_id = 0;
            if (close_browser) {
                if (cb.cont) |c| c(cb, 0, null);
            }
            t.release(cb);
        }
        self.closeSiteFeatures();
        t.release(self.cdp_reg);
        self.cdp_reg = null;
        const h = self.host;
        const br = self.browser;
        self.host = null;
        self.browser = null;
        if (close_browser) {
            if (h) |host| {
                if (host.close_browser) |cb| cb(host, 1);
            }
        }
        t.release(h);
        t.release(br);
    }

    fn closeSiteFeatures(self: *CefTab) void {
        self.answerPermission(self.permission.id, false, true);
        self.answerFilePicker(self.file_picker.id, &.{});
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(self.a);
        var it = self.downloads.keyIterator();
        while (it.next()) |kp| ids.append(self.a, kp.*) catch {};
        for (ids.items) |id| {
            if (self.downloads.fetchRemove(id)) |kv| {
                const d = kv.value;
                t.release(d.before_cb);
                if (d.control_cb) |cb| {
                    if (d.before_cb == null) {
                        if (cb.cancel) |cancel_fn| cancel_fn(cb);
                    }
                    t.release(cb);
                }
                d.state = "canceled";
                self.emitDownload(d);
                d.deinit(self.a);
            }
        }
    }

    fn navigate(self: *CefTab, url: []const u8) void {
        const br = self.browser orelse return;
        const lib = self.backend.lib orelse return;
        const get_mf = br.get_main_frame orelse return;
        const fr = get_mf(br) orelse return;
        defer t.release(fr);
        if (fr.load_url) |load_fn| {
            var u = lib.toCefString(url);
            load_fn(fr, &u);
            lib.clearCefString(&u);
        }
    }

    fn goBack(self: *CefTab) void {
        if (self.browser) |br| {
            if (br.go_back) |f| f(br);
        }
    }

    fn goForward(self: *CefTab) void {
        if (self.browser) |br| {
            if (br.go_forward) |f| f(br);
        }
    }

    fn reload(self: *CefTab, ignore_cache: bool) void {
        const br = self.browser orelse return;
        if (ignore_cache) {
            if (br.reload_ignore_cache) |f| f(br);
        } else {
            if (br.reload) |f| f(br);
        }
    }

    fn stopLoad(self: *CefTab) void {
        if (self.browser) |br| {
            if (br.stop_load) |f| f(br);
        }
    }

    fn applyZoom(self: *CefTab, factor: f64) void {
        const h = self.host orelse return;
        const native_factor = @min(5.0, @max(0.25, factor));
        if (h.set_zoom_level) |f| {
            f(h, @log(native_factor) / @log(@as(f64, 1.2)));
        }
        const css_zoom = factor / native_factor;
        const expr = std.fmt.allocPrint(self.a,
            \\(() => {{
            \\  const root = document.documentElement;
            \\  if (!root) return;
            \\  const marker = Symbol.for("kephal.browser.pageZoom");
            \\  const previous = root[marker];
            \\  const zoom = {d};
            \\  if (zoom === 1) {{
            \\    if (!previous) return;
            \\    if (previous.value) root.style.setProperty("zoom", previous.value, previous.priority);
            \\    else root.style.removeProperty("zoom");
            \\    delete root[marker];
            \\    return;
            \\  }}
            \\  root[marker] ??= {{value: root.style.getPropertyValue("zoom"), priority: root.style.getPropertyPriority("zoom")}};
            \\  root.style.setProperty("zoom", zoom, "important");
            \\}})()
        , .{css_zoom}) catch return;
        defer self.a.free(expr);
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f1 = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f1, "expression", expr) catch return;
        rb.endObject(self.a) catch return;
        self.backend.sendInternalCdpRaw(self, "Runtime.evaluate", rb.bytes());
    }

    fn lastPaintMatches(self: *const CefTab) bool {
        if (self.last_paint_w == 0 or self.last_paint_h == 0) return false;
        const sc: f32 = if (self.scale < 1) 1 else self.scale;
        const want_w = @round(@as(f64, self.width_pt * sc));
        const want_h = @round(@as(f64, self.height_pt * sc));
        return @abs(@as(f64, @floatFromInt(self.last_paint_w)) - want_w) <= 4.0 and
            @abs(@as(f64, @floatFromInt(self.last_paint_h)) - want_h) <= 4.0 and
            @abs(@as(f64, self.last_paint_scale - sc)) <= 0.01;
    }

    fn notifyResized(self: *CefTab, scale_changed: bool) void {
        const h = self.host orelse return;
        if (scale_changed) {
            if (h.notify_screen_info_changed) |f| f(h);
        }
        if (h.was_resized) |f| f(h);
    }

    fn setAwake(self: *CefTab, awake: bool) void {
        const h = self.host orelse return;
        if (awake) {
            if (h.was_hidden) |wh| wh(h, 0);
            self.notifyResized(true);
            if (h.invalidate) |inv| inv(h, t.pet_view);
        } else if (!self.keep_alive) {
            if (h.was_hidden) |wh| wh(h, 1);
        }
    }

    fn setWindowlessFrameRate(self: *CefTab, fps: i32) void {
        const h = self.host orelse return;
        if (fps < 1) return;
        if (h.set_windowless_frame_rate) |f| f(h, fps);
    }

    fn invalidate(self: *CefTab) void {
        if (self.host) |h| {
            if (h.invalidate) |f| f(h, t.pet_view);
        }
    }

    fn setFocus(self: *CefTab, focused: bool) void {
        if (self.host) |h| {
            if (h.set_focus) |f| f(h, if (focused) 1 else 0);
        }
    }

    fn heldMouseButton(mods: u32) i32 {
        if ((mods & t.event_flag_left_mouse_button) != 0) return t.mbt_left;
        if ((mods & t.event_flag_right_mouse_button) != 0) return t.mbt_right;
        if ((mods & t.event_flag_middle_mouse_button) != 0) return t.mbt_middle;
        return t.mouse_button_none;
    }

    fn sendMouseMove(self: *CefTab, x_in: f32, y_in: f32, mods: u32, leave: bool) void {
        const h = self.host orelse return;
        const x = finiteF32(x_in);
        const y = finiteF32(y_in);
        if (h.send_mouse_event) |send_fn| {
            const ev: t.MouseInputEvent = .{
                .size = @sizeOf(t.MouseInputEvent),
                .type = if (leave) t.mouse_event_leave else t.mouse_event_move,
                .modifiers = mods,
                .timestamp = 0,
                .x = x,
                .y = y,
                .screen_x = x,
                .screen_y = y,
                .button = if (leave) t.mouse_button_none else heldMouseButton(mods),
                .click_count = 0,
                .pointer_type = t.pointer_type_mouse,
                .pointer_id = std.math.maxInt(i32),
                .pressure = std.math.nan(f32),
                .device_id = -1,
            };
            send_fn(h, &ev);
            return;
        }
        const ev: t.MouseEvent = .{
            .x = @intFromFloat(@round(x)),
            .y = @intFromFloat(@round(y)),
            .modifiers = mods,
        };
        if (h.send_mouse_move_event) |f| f(h, &ev, if (leave) 1 else 0);
    }

    fn sendMouseClick(self: *CefTab, x_in: f32, y_in: f32, btn: c_int, up: bool, clicks: c_int, mods: u32) void {
        const h = self.host orelse return;
        const x = finiteF32(x_in);
        const y = finiteF32(y_in);
        if (h.send_mouse_event) |send_fn| {
            const ev: t.MouseInputEvent = .{
                .size = @sizeOf(t.MouseInputEvent),
                .type = if (up) t.mouse_event_up else t.mouse_event_down,
                .modifiers = mods,
                .timestamp = 0,
                .x = x,
                .y = y,
                .screen_x = x,
                .screen_y = y,
                .button = btn,
                .click_count = @max(1, clicks),
                .pointer_type = t.pointer_type_mouse,
                .pointer_id = std.math.maxInt(i32),
                .pressure = std.math.nan(f32),
                .device_id = -1,
            };
            send_fn(h, &ev);
            return;
        }
        const ev: t.MouseEvent = .{
            .x = @intFromFloat(@round(x)),
            .y = @intFromFloat(@round(y)),
            .modifiers = mods,
        };
        if (h.send_mouse_click_event) |f| f(h, &ev, btn, if (up) 1 else 0, clicks);
    }

    fn sendWheel(self: *CefTab, x_in: f32, y_in: f32, dx_in: f32, dy_in: f32, precise: bool, mods: u32) void {
        const h = self.host orelse return;
        const x = finiteF32(x_in);
        const y = finiteF32(y_in);
        const dx = finiteF32(dx_in);
        const dy = finiteF32(dy_in);
        if (h.send_wheel_event) |send_fn| {
            const ticks = platform.wheelTicks(dx, dy);
            const ev: t.WheelInputEvent = .{
                .size = @sizeOf(t.WheelInputEvent),
                .modifiers = mods,
                .timestamp = 0,
                .x = x,
                .y = y,
                .screen_x = x,
                .screen_y = y,
                .delta_x = dx,
                .delta_y = dy,
                .wheel_ticks_x = finiteF32(ticks.x),
                .wheel_ticks_y = finiteF32(ticks.y),
                .delta_units = if (precise) t.gesture_scroll_precise_pixel else t.gesture_scroll_pixel,
                .phase = t.wheel_phase_none,
                .acceleration_ratio_x = 1.0,
                .acceleration_ratio_y = 1.0,
            };
            send_fn(h, &ev);
            return;
        }
        if (h.send_mouse_wheel_event) |legacy_fn| {
            const d = platform.wheelDelta(dx, dy);
            const ev: t.MouseEvent = .{
                .x = @intFromFloat(@round(x)),
                .y = @intFromFloat(@round(y)),
                .modifiers = mods,
            };
            legacy_fn(h, &ev, @intFromFloat(@round(d.x)), @intFromFloat(@round(d.y)));
        }
    }

    fn sendKey(self: *CefTab, ev_type: c_int, spec: keys.KeySpec, ch: u16, unmod: u16, mods_in: u32) void {
        const h = self.host orelse return;
        var mods = mods_in;
        if (h.send_keyboard_event) |send_kb| {
            if (spec.usb != 0) {
                if (spec.usb >= 0xE0 and spec.usb <= 0xE3) mods |= t.event_flag_is_left;
                if (spec.usb >= 0xE4 and spec.usb <= 0xE7) mods |= t.event_flag_is_right;
                const ev: t.KeyboardInputEvent = .{
                    .size = @sizeOf(t.KeyboardInputEvent),
                    .type = ev_type,
                    .modifiers = mods,
                    .dom_code = 0x70000 | @as(u32, spec.usb),
                    .dom_key = spec.dom_key,
                    .windows_key_code = spec.vk,
                    .text = .{ ch, 0, 0, 0 },
                    .unmodified_text = .{ unmod, 0, 0, 0 },
                };
                send_kb(h, &ev);
                return;
            }
        }
        if (h.send_key_event) |send_legacy| {
            const ev: t.KeyEvent = .{
                .size = @sizeOf(t.KeyEvent),
                .type = ev_type,
                .modifiers = mods,
                .windows_key_code = spec.vk,
                .native_key_code = keys.nativeKeyCode(spec.vk, spec.mac),
                .character = ch,
                .unmodified_character = unmod,
            };
            send_legacy(h, &ev);
        }
    }

    fn imeCommit(self: *CefTab, text: []const u8) void {
        const h = self.host orelse return;
        const lib = self.backend.lib orelse return;
        const f = h.ime_commit_text orelse return;
        self.setFocus(true);
        var s = lib.toCefString(text);
        defer lib.clearCefString(&s);
        const r: t.Range = .{ .from = std.math.maxInt(u32), .to = std.math.maxInt(u32) };
        f(h, &s, &r, 0);
    }

    fn imePreedit(self: *CefTab, text: []const u8, caret: ?i64) void {
        const h = self.host orelse return;
        const lib = self.backend.lib orelse return;
        if (text.len == 0) {
            if (h.ime_cancel_composition) |f| f(h);
            return;
        }
        const set_fn = h.ime_set_composition orelse return;
        self.setFocus(true);
        var s = lib.toCefString(text);
        defer lib.clearCefString(&s);
        const total: u32 = @intCast(s.length);
        var caret_pos: u32 = total;
        if (caret) |c| {
            if (c >= 0) {
                const pos = utf16OffsetForRune(text, @intCast(c));
                if (pos <= total) caret_pos = pos;
            }
        }
        const underline: t.CompositionUnderline = .{
            .size = @sizeOf(t.CompositionUnderline),
            .range = .{ .from = 0, .to = total },
            .color = 0xFF000000,
            .background_color = 0x00000000,
            .thick = 0,
            .style = t.composition_underline_solid,
        };
        const repl: t.Range = .{ .from = std.math.maxInt(u32), .to = std.math.maxInt(u32) };
        const sel: t.Range = .{ .from = caret_pos, .to = caret_pos };
        set_fn(h, &s, 1, &underline, &repl, &sel);
    }

    fn editCmd(self: *CefTab, cmd: []const u8) void {
        const br = self.browser orelse return;
        const fr: ?*t.Frame = blk: {
            if (br.get_focused_frame) |gf| {
                if (gf(br)) |f| break :blk f;
            }
            if (br.get_main_frame) |gm| break :blk gm(br);
            break :blk null;
        };
        const frame = fr orelse return;
        defer t.release(frame);
        if (std.mem.eql(u8, cmd, "copy")) {
            if (frame.copy) |f| f(frame);
        } else if (std.mem.eql(u8, cmd, "cut")) {
            if (frame.cut) |f| f(frame);
        } else if (std.mem.eql(u8, cmd, "paste")) {
            if (frame.paste) |f| f(frame);
        } else if (std.mem.eql(u8, cmd, "selectAll")) {
            if (frame.select_all) |f| f(frame);
        } else if (std.mem.eql(u8, cmd, "undo")) {
            if (frame.undo) |f| f(frame);
        } else if (std.mem.eql(u8, cmd, "redo")) {
            if (frame.redo) |f| f(frame);
        }
    }

    fn findText(self: *CefTab, query: []const u8, forward: bool, match_case: bool, find_next: bool) void {
        const h = self.host orelse return;
        const lib = self.backend.lib orelse return;
        const f = h.find orelse return;
        var q = lib.toCefString(query);
        defer lib.clearCefString(&q);
        f(h, &q, if (forward) 1 else 0, if (match_case) 1 else 0, if (find_next) 1 else 0);
    }

    fn stopFind(self: *CefTab, clear_selection: bool) void {
        const h = self.host orelse return;
        if (h.stop_finding) |f| f(h, if (clear_selection) 1 else 0);
    }

    fn answerDialog(self: *CefTab, dialog_id: u64, accept: bool, text: []const u8) bool {
        const cb = self.pending_dialog_cb orelse return false;
        if (self.pending_dialog_id != dialog_id) return false;
        self.pending_dialog_cb = null;
        self.pending_dialog_id = 0;
        const lib = self.backend.lib orelse {
            t.release(cb);
            return true;
        };
        var s = lib.toCefString(text);
        defer lib.clearCefString(&s);
        if (cb.cont) |c| c(cb, if (accept) 1 else 0, &s);
        t.release(cb);
        return true;
    }

    fn answerPermission(self: *CefTab, id: u64, allow: bool, dismiss: bool) void {
        const p = self.permission;
        if (p.id == 0 or p.id != id) return;
        if (p.media_cb == null and p.prompt_cb == null) return;
        self.permission = .{};
        if (p.media) {
            if (p.media_cb) |cb| {
                defer t.release(cb);
                if (allow and !dismiss) {
                    if (cb.cont) |c| c(cb, p.mask);
                } else {
                    if (cb.cancel) |c| c(cb);
                }
            }
        } else {
            if (p.prompt_cb) |cb| {
                defer t.release(cb);
                const result: c_int = if (dismiss) 2 else if (allow) 0 else 1;
                if (cb.cont) |c| c(cb, result);
            }
        }
        var buf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"type\":\"permission_dismissed\",\"tab_id\":{d},\"id\":{d}}}\n", .{ self.tab_id, id })) |line| {
            self.backend.hub.sendControl(line);
        } else |_| {}
    }

    fn answerFilePicker(self: *CefTab, id: u64, paths: []const []const u8) void {
        const picker = self.file_picker;
        const cb = picker.cb orelse return;
        if (picker.id != id) return;
        self.file_picker = .{};
        defer t.release(cb);
        var valid = true;
        if (paths.len > 1 and !picker.multiple) valid = false;
        if (valid) {
            for (paths) |p| {
                if (!std.fs.path.isAbsolute(p)) {
                    valid = false;
                    break;
                }
            }
        }
        if (self.backend.lib) |lib| {
            lib.completeFileDialog(cb, if (valid) paths else &.{});
        }
        var buf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"type\":\"file_picker_closed\",\"tab_id\":{d},\"id\":{d}}}\n", .{ self.tab_id, id })) |line| {
            self.backend.hub.sendControl(line);
        } else |_| {}
    }

    fn emitDownload(self: *CefTab, d: *const ActiveDownload) void {
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "type", "download") catch return;
        rb.fieldInt(self.a, &f, "tab_id", self.tab_id) catch return;
        rb.fieldKey(self.a, &f, "file") catch return;
        var df = true;
        rb.beginObject(self.a) catch return;
        var id_buf: [24]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{d.id}) catch "0";
        rb.fieldString(self.a, &df, "id", id_str) catch return;
        rb.fieldInt(self.a, &df, "tab_id", d.tab_id) catch return;
        rb.fieldString(self.a, &df, "name", d.name) catch return;
        rb.fieldString(self.a, &df, "mime", d.mime) catch return;
        rb.fieldInt(self.a, &df, "bytes", d.bytes) catch return;
        if (d.total > 0) rb.fieldInt(self.a, &df, "total", d.total) catch return;
        rb.fieldString(self.a, &df, "state", d.state) catch return;
        rb.fieldString(self.a, &df, "path", d.path) catch return;
        if (d.source_url.len > 0) rb.fieldString(self.a, &df, "source_url", d.source_url) catch return;
        rb.endObject(self.a) catch return;
        rb.endObject(self.a) catch return;
        rb.appendByte(self.a, '\n') catch return;
        self.backend.hub.sendControl(rb.bytes());
    }

    fn downloadAction(self: *CefTab, id: u32, action: []const u8, path: []const u8) void {
        const d = self.downloads.get(id) orelse return;
        if (d.before_cb) |cb| {
            if (std.mem.eql(u8, action, "save")) {
                if (!std.fs.path.isAbsolute(path)) return;
                d.before_cb = null;
                d.state = "pending";
                self.emitDownload(d);
                if (self.backend.lib) |lib| {
                    var s = lib.toCefString(path);
                    if (cb.cont) |cont| cont(cb, &s, 0);
                    lib.clearCefString(&s);
                }
                t.release(cb);
                return;
            } else if (std.mem.eql(u8, action, "cancel")) {
                _ = self.downloads.remove(id);
                d.before_cb = null;
                d.state = "canceled";
                self.emitDownload(d);
                t.release(d.control_cb);
                t.release(cb);
                d.deinit(self.a);
                return;
            }
            return;
        }
        if (d.control_cb) |cb| {
            t.addRef(cb);
            defer t.release(cb);
            if (std.mem.eql(u8, action, "cancel")) {
                if (cb.cancel) |f| f(cb);
            } else if (std.mem.eql(u8, action, "pause")) {
                if (cb.pause) |f| f(cb);
            } else if (std.mem.eql(u8, action, "resume")) {
                if (cb.resume_fn) |f| f(cb);
            }
        }
    }

    fn contextMenuAction(self: *CefTab, id: u64, action: []const u8) void {
        if (id == 0 or id != self.context_menu.id) return;
        const h = self.host orelse return;
        const x = self.context_menu.x;
        const y = self.context_menu.y;
        const edit = self.context_menu.edit;
        const link_copy = self.a.dupe(u8, self.context_menu.link) catch &.{};
        defer if (link_copy.len > 0) self.a.free(link_copy);
        const img_copy = self.a.dupe(u8, self.context_menu.image) catch &.{};
        defer if (img_copy.len > 0) self.a.free(img_copy);
        self.context_menu.clear(self.a);

        if (std.mem.eql(u8, action, "inspect")) {
            const pt: t.Point = .{ .x = x, .y = y };
            if (h.show_dev_tools) |f| f(h, null, null, null, &pt);
        } else if (std.mem.eql(u8, action, "save_link") or std.mem.eql(u8, action, "save_image")) {
            const raw = if (std.mem.eql(u8, action, "save_image")) img_copy else link_copy;
            if (policy.sitePermissionOrigin(raw).len == 0 or !policy.isNavigationAllowed(raw, false)) return;
            if (self.backend.lib) |lib| {
                if (h.start_download) |f| {
                    var s = lib.toCefString(raw);
                    f(h, &s);
                    lib.clearCefString(&s);
                }
            }
        } else if (edit and (std.mem.eql(u8, action, "undo") or std.mem.eql(u8, action, "redo") or
            std.mem.eql(u8, action, "cut") or std.mem.eql(u8, action, "paste") or std.mem.eql(u8, action, "selectAll")))
        {
            self.editCmd(action);
        }
    }

    fn nativeAction(self: *CefTab, action: []const u8, active: bool) void {
        const h = self.host orelse return;
        if (std.mem.eql(u8, action, "print")) {
            if (h.print) |f| f(h);
        } else if (std.mem.eql(u8, action, "dev_tools")) {
            if (h.show_dev_tools) |f| f(h, null, null, null, null);
        } else if (std.mem.eql(u8, action, "exit_fullscreen")) {
            if (h.exit_fullscreen) |f| f(h, 0);
        } else if (std.mem.eql(u8, action, "set_muted")) {
            if (h.set_audio_muted) |f| f(h, if (active) 1 else 0);
            self.snap.muted = active;
            self.backend.emitTabUpdate(self);
        }
    }

    fn sendCdp(self: *CefTab, raw: []const u8) void {
        if (raw.len == 0) return;
        const h = self.host orelse return;
        if (h.send_dev_tools_message) |f| _ = f(h, raw.ptr, raw.len);
    }
};

pub const CefBackend = struct {
    a: Allocator,
    io: std.Io,
    args: []const []const u8,
    profile_dir: []u8,
    language: []u8,
    hub: *hub_mod.Hub,

    lib: ?*cef_lib.CefLib = null,
    private_ctx: ?*t.RequestContextSettingsApi = null,
    initialized: bool = false,
    closed: bool = false,

    tabs: std.AutoHashMapUnmanaged(u64, *CefTab) = .empty,
    download_tabs: std.AutoHashMapUnmanaged(u64, *CefTab) = .empty,
    closing: std.AutoHashMapUnmanaged(u64, *CefTab) = .empty,
    retired_tabs: std.ArrayList(*CefTab) = .empty,
    pending_popups: std.AutoHashMapUnmanaged(PopupKey, *CefTab) = .empty,
    visible_tabs: std.AutoHashMapUnmanaged(u64, void) = .empty,
    unthrottled_tabs: std.AutoHashMapUnmanaged(u64, void) = .empty,
    focused_tab: u64 = 0,
    pane_fps: i32 = 60,
    dark: ?bool = null,
    next_cdp_id: i32 = 100,
    next_popup_id: u64 = @as(u64, 1) << 52,

    pub fn init(a: Allocator, io: std.Io, args: []const []const u8, profile_dir: []const u8, language: []const u8, hub: *hub_mod.Hub) !CefBackend {
        return .{
            .a = a,
            .io = io,
            .args = args,
            .profile_dir = try a.dupe(u8, profile_dir),
            .language = try a.dupe(u8, language),
            .hub = hub,
            .pane_fps = platform.clampPaneFps(platform.displayRefreshRate()),
        };
    }

    pub fn start(self: *CefBackend, pump_cb: cef_lib.PumpCallback, pump_ctx: *anyopaque) !void {
        const cef_dir = try cef_lib.resolveCefDirAlloc(self.a, self.io);
        defer self.a.free(cef_dir);
        cef_lib.setPumpHandler(pump_cb, pump_ctx);

        const sub_path = try cef_lib.resolveSubprocessPathAlloc(self.a, self.io, cef_dir);
        defer self.a.free(sub_path);

        const accept_langs = try acceptLanguagesAlloc(self.a, self.language);
        defer self.a.free(accept_langs);

        self.lib = try cef_lib.initialize(self.a, self.io, self.args, .{
            .cef_dir = cef_dir,
            .profile_dir = self.profile_dir,
            .subprocess_path = sub_path,
            .no_sandbox = true,
            .language = self.language,
            .accept_languages = accept_langs,
        });
        self.initialized = true;
    }

    pub fn pumpWork(self: *CefBackend) void {
        if (!self.initialized) return;
        self.sweepRetiredTabs();
        if (self.lib) |lib| {
            lib.doMessageLoopWork();
            var done_ids: std.ArrayList(u64) = .empty;
            defer done_ids.deinit(self.a);
            var it = self.download_tabs.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.*.downloads.count() == 0) done_ids.append(self.a, kv.key_ptr.*) catch {};
            }
            for (done_ids.items) |id| self.closeTab(id, false);
        }
    }

    fn sweepRetiredTabs(self: *CefBackend) void {
        if (self.retired_tabs.items.len == 0) return;
        for (self.retired_tabs.items) |tab| tab.destroy();
        self.retired_tabs.clearRetainingCapacity();
    }

    pub fn isEmpty(self: *const CefBackend) bool {
        return self.tabs.count() == 0 and self.download_tabs.count() == 0;
    }

    pub fn hasAwakeTabs(self: *const CefBackend) bool {
        var it = self.tabs.valueIterator();
        while (it.next()) |tp| {
            if (tp.*.awake or tp.*.keep_alive) return true;
        }
        return false;
    }

    pub fn close(self: *CefBackend) void {
        if (self.closed) return;
        self.closed = true;

        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(self.a);
        {
            var it = self.tabs.keyIterator();
            while (it.next()) |k| ids.append(self.a, k.*) catch {};
        }
        {
            var it = self.download_tabs.keyIterator();
            while (it.next()) |k| ids.append(self.a, k.*) catch {};
        }
        for (ids.items) |id| self.closeTab(id, false);

        if (self.initialized) {
            if (self.lib) |lib| {
                const deadline = platform.nowMs(self.io) + 1500;
                while (platform.nowMs(self.io) < deadline and self.closing.count() > 0) {
                    lib.doMessageLoopWork();
                    self.io.sleep(.fromMilliseconds(5), .awake) catch {};
                }
                if (self.private_ctx) |rc| {
                    t.release(rc);
                    self.private_ctx = null;
                }
                lib.shutdownCef();
            }
            self.initialized = false;
        }

        // Safe to free any remaining closing/retired/pending tab allocations after cef_shutdown.
        self.sweepRetiredTabs();
        self.retired_tabs.deinit(self.a);
        {
            var it = self.closing.valueIterator();
            while (it.next()) |tp| tp.*.destroy();
            self.closing.deinit(self.a);
        }
        {
            var it = self.pending_popups.valueIterator();
            while (it.next()) |tp| tp.*.destroy();
            self.pending_popups.deinit(self.a);
        }
        self.tabs.deinit(self.a);
        self.download_tabs.deinit(self.a);
        self.visible_tabs.deinit(self.a);
        self.unthrottled_tabs.deinit(self.a);
        self.a.free(self.profile_dir);
        self.a.free(self.language);
        cef_lib.setPumpHandler(null, null);
    }

    fn lookupTab(self: *CefBackend, tab_id: u64) ?*CefTab {
        if (self.tabs.get(tab_id)) |tab| return tab;
        if (self.download_tabs.get(tab_id)) |tab| return tab;
        if (self.closing.get(tab_id)) |tab| return tab;
        var pit = self.pending_popups.valueIterator();
        while (pit.next()) |tp| {
            if (tp.*.tab_id == tab_id) return tp.*;
        }
        return null;
    }

    pub fn handle(self: *CefBackend, client_id: u64, msg: wire.HostMsg) bool {
        if (std.mem.eql(u8, msg.type, "hello")) {
            const role: hub_mod.Role = if (std.mem.eql(u8, msg.role, "surface")) .surface else .control;
            self.hub.setRole(client_id, role);
            platform.debugLog(self.a, "hello cid={d} role={s} pid={d} tabs={d}", .{ client_id, @tagName(role), msg.pid, self.tabs.count() });
            var buf: [256]u8 = undefined;
            if (std.fmt.bufPrint(
                &buf,
                "{{\"type\":\"ready\",\"chromium_major\":{d},\"pid\":{d},\"revision\":{d},\"shm_frames\":true,\"tab_lifecycle\":true,\"tab_hibernation\":true,\"cef\":true}}\n",
                .{ t.chromium_major, platform.currentPid(), wire.engine_revision },
            )) |line| {
                self.hub.sendTo(client_id, line);
            } else |_| {}

            if (self.tabs.count() > 0) {
                self.emitTabListTo(client_id);
                if (role == .surface) {
                    var it = self.tabs.valueIterator();
                    while (it.next()) |tp| {
                        const tab = tp.*;
                        tab.ring.forgetReads();
                        tab.ring.announceTo(client_id, self.hub);
                        if (tab.awake) {
                            tab.notifyResized(true);
                            tab.invalidate();
                        }
                    }
                }
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "open_tab")) {
            self.openTab(msg);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "close_tab")) {
            if (!self.keepDownloadsAfterClose(msg.tab_id)) {
                self.closeTab(msg.tab_id, true);
            }
            self.releaseUnusedPrivateContext();
            return true;
        }
        if (std.mem.eql(u8, msg.type, "focus_tab")) {
            const focused = msg.focused orelse true;
            if (focused) {
                self.focused_tab = msg.tab_id;
            } else if (self.focused_tab == msg.tab_id) {
                self.focused_tab = 0;
            }
            platform.debugLog(self.a, "focus_tab cid={d} tab={d} focused={}", .{ client_id, msg.tab_id, focused });
            if (self.tabs.get(msg.tab_id)) |tab| tab.setFocus(focused);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "set_visible_tabs")) {
            self.visible_tabs.clearRetainingCapacity();
            if (msg.tab_ids) |ids| {
                for (ids) |id| self.visible_tabs.put(self.a, id, {}) catch {};
            }
            self.reconcileResidency();
            return true;
        }
        if (std.mem.eql(u8, msg.type, "set_human_control")) {
            if (self.hub.hasRole(client_id, .control)) {
                if (self.tabs.get(msg.tab_id)) |tab| tab.manual_input.set(msg.active);
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "set_tab_unthrottled")) {
            if (msg.active) {
                self.unthrottled_tabs.put(self.a, msg.tab_id, {}) catch {};
            } else {
                _ = self.unthrottled_tabs.remove(msg.tab_id);
            }
            self.reconcileResidency();
            return true;
        }
        if (std.mem.eql(u8, msg.type, "freeze_tab")) {
            self.setFrozen(msg.tab_id, msg.frozen);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "hibernate_tab")) {
            self.closeTab(msg.tab_id, false);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "navigate")) {
            if (!policy.isNavigationAllowed(msg.url, !msg.agent_driven)) {
                self.emitRefused(msg.tab_id, "blocked_scheme");
                return true;
            }
            self.setFrozen(msg.tab_id, false);
            if (self.tabs.get(msg.tab_id)) |tab| {
                if (msg.agent_driven) tab.snap.agent_driven = true;
                tab.navigate(msg.url);
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "back")) {
            self.setFrozen(msg.tab_id, false);
            if (self.tabs.get(msg.tab_id)) |tab| tab.goBack();
            return true;
        }
        if (std.mem.eql(u8, msg.type, "forward")) {
            self.setFrozen(msg.tab_id, false);
            if (self.tabs.get(msg.tab_id)) |tab| tab.goForward();
            return true;
        }
        if (std.mem.eql(u8, msg.type, "reload")) {
            self.setFrozen(msg.tab_id, false);
            if (self.tabs.get(msg.tab_id)) |tab| tab.reload(msg.ignore_cache);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "stop")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.stopLoad();
            return true;
        }
        if (std.mem.eql(u8, msg.type, "set_zoom")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                if (msg.factor > 0) {
                    tab.snap.zoom = msg.factor;
                    tab.applyZoom(msg.factor);
                    self.emitTabUpdate(tab);
                }
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "set_color_scheme")) {
            self.dark = msg.dark;
            var it = self.tabs.valueIterator();
            while (it.next()) |tp| self.sendColorScheme(tp.*, msg.dark);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "set_language")) {
            if (msg.language.len > 0 and !std.mem.eql(u8, msg.language, self.language)) {
                if (self.a.dupe(u8, msg.language)) |next_lang| {
                    self.a.free(self.language);
                    self.language = next_lang;
                    var it = self.tabs.valueIterator();
                    while (it.next()) |tp| self.applyPageLanguage(tp.*);
                } else |_| {}
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "set_frame_rate")) {
            const fps = platform.clampPaneFps(@intCast(msg.fps));
            if (self.pane_fps != fps) {
                self.pane_fps = fps;
                var it = self.tabs.valueIterator();
                while (it.next()) |tp| tp.*.setWindowlessFrameRate(fps);
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "resize")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                const w = msg.effectiveWidthPt();
                const h = msg.effectiveHeightPt();
                const sc: f32 = if (msg.scale < 1) 1 else msg.scale;
                const scale_changed = @abs(tab.scale - sc) > 0.01;
                const changed = @abs(tab.width_pt - w) > 0.5 or @abs(tab.height_pt - h) > 0.5 or scale_changed;
                if (changed) {
                    tab.width_pt = w;
                    tab.height_pt = h;
                    tab.scale = sc;
                    tab.notifyResized(scale_changed);
                } else if (tab.awake and !tab.lastPaintMatches()) {
                    tab.notifyResized(true);
                    tab.invalidate();
                }
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "mouse_move")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                tab.sendMouseMove(msg.x, msg.y, cefMods(msg.mods) | tab.held_buttons, msg.leave);
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "mouse_button")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                var mbt: c_int = t.mbt_left;
                var flag: u32 = t.event_flag_left_mouse_button;
                if (std.mem.eql(u8, msg.button, "secondary")) {
                    mbt = t.mbt_right;
                    flag = t.event_flag_right_mouse_button;
                } else if (std.mem.eql(u8, msg.button, "middle")) {
                    mbt = t.mbt_middle;
                    flag = t.event_flag_middle_mouse_button;
                }
                if (msg.up) {
                    tab.held_buttons &= ~flag;
                } else {
                    tab.held_buttons |= flag;
                    if (tab.manual_input == .awaiting and self.hub.hasRole(client_id, .surface)) tab.manual_input.note();
                    tab.setFocus(true);
                }
                const clicks: c_int = if (msg.clicks == 0) 1 else @intCast(msg.clicks);
                platform.debugLog(self.a, "mouse_button cid={d} tab={d} btn={s} up={} clicks={d} pos=({d:.1},{d:.1}) view=({d:.0}x{d:.0}@{d:.2}) host={}", .{
                    client_id, msg.tab_id, msg.button, msg.up, clicks, msg.x, msg.y, tab.width_pt, tab.height_pt, tab.scale, tab.host != null,
                });
                tab.sendMouseClick(msg.x, msg.y, mbt, msg.up, clicks, cefMods(msg.mods) | tab.held_buttons);
            } else {
                platform.debugLog(self.a, "mouse_button DROPPED unknown tab={d} cid={d}", .{ msg.tab_id, client_id });
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "wheel")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                tab.sendWheel(msg.x, msg.y, msg.dx, msg.dy, msg.precise, cefMods(msg.mods) | tab.held_buttons);
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "key") or std.mem.eql(u8, msg.type, "key_char")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                if (tab.manual_input == .awaiting and self.hub.hasRole(client_id, .surface)) tab.manual_input.note();
                self.sendCefKey(tab, msg);
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "ime")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                if (msg.commit.len > 0) tab.imeCommit(msg.commit) else tab.imePreedit(msg.preedit, msg.caret);
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "edit_cmd")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.editCmd(msg.cmd);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "find")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.findText(msg.query, msg.forward, msg.match_case, msg.find_next);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "stop_find")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.stopFind(msg.clear_selection);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "answer_dialog")) {
            if (self.tabs.get(msg.tab_id)) |tab| {
                if (tab.answerDialog(msg.id, msg.accept, msg.text)) {
                    var buf: [128]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "{{\"type\":\"dialog_closed\",\"tab_id\":{d},\"id\":{d}}}\n", .{ msg.tab_id, msg.id })) |line| {
                        self.hub.sendControl(line);
                    } else |_| {}
                }
            }
            return true;
        }
        if (std.mem.eql(u8, msg.type, "answer_permission")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.answerPermission(msg.id, msg.allow, msg.dismiss);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "download_action")) {
            const tab = self.tabs.get(msg.tab_id) orelse self.download_tabs.get(msg.tab_id);
            if (tab) |tb| tb.downloadAction(@intCast(msg.id), msg.cmd, msg.path);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "context_menu_action")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.contextMenuAction(msg.id, msg.cmd);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "answer_file_picker")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.answerFilePicker(msg.id, msg.paths orelse &.{});
            return true;
        }
        if (std.mem.eql(u8, msg.type, "print") or std.mem.eql(u8, msg.type, "dev_tools") or
            std.mem.eql(u8, msg.type, "exit_fullscreen") or std.mem.eql(u8, msg.type, "set_muted"))
        {
            if (self.tabs.get(msg.tab_id)) |tab| tab.nativeAction(msg.type, msg.active);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "cdp_call")) {
            self.handleCdpCall(msg);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "frame_read")) {
            if (self.tabs.get(msg.tab_id)) |tab| tab.ring.markRead(msg.pool, msg.frame_id);
            return true;
        }
        if (std.mem.eql(u8, msg.type, "shutdown")) {
            self.close();
            return false;
        }
        return true;
    }

    fn openTab(self: *CefBackend, msg: wire.HostMsg) void {
        if (!policy.isNavigationAllowed(msg.url, !msg.agent_driven)) {
            self.emitRefused(msg.tab_id, "blocked_scheme");
            return;
        }
        if (self.tabs.contains(msg.tab_id) or self.closing.contains(msg.tab_id)) return;
        const lib = self.lib orelse return;

        var w = msg.effectiveWidthPt();
        var h = msg.effectiveHeightPt();
        var sc = msg.scale;
        if (w < 1) w = 1280;
        if (h < 1) h = 800;
        if (sc < 1) sc = 1;

        var ctx = msg.context orelse wire.ContextKind{};
        const is_private = std.mem.eql(u8, ctx.kind, "private") or msg.isolated;
        var req_ctx: ?*anyopaque = null;
        if (is_private) {
            ctx.kind = "private";
            if (self.private_ctx == null) self.private_ctx = lib.createPrivateRequestContext();
            if (self.private_ctx == null) {
                self.emitTabError(msg.tab_id, msg.url, ctx, "Could not create a private browser session");
                return;
            }
            req_ctx = self.private_ctx;
        }
        const zoom: f64 = if (msg.factor > 0) msg.factor else 1.0;
        const trimmed_url = std.mem.trim(u8, msg.url, " \t\r\n");
        const is_blank = trimmed_url.len == 0 or std.ascii.eqlIgnoreCase(trimmed_url, "about:blank");
        const is_focused = msg.focused orelse false;
        const is_awake = is_focused or self.visible_tabs.contains(msg.tab_id) or self.unthrottled_tabs.contains(msg.tab_id);

        const shm_dir = std.fs.path.join(self.a, &.{ self.profile_dir, "shm" }) catch return;
        defer self.a.free(shm_dir);

        const handlers = TabHandlers.create(self.a, self, msg.tab_id) catch return;
        const tab = self.a.create(CefTab) catch {
            self.a.destroy(handlers);
            return;
        };
        tab.* = .{
            .a = self.a,
            .backend = self,
            .tab_id = msg.tab_id,
            .handlers = handlers,
            .width_pt = w,
            .height_pt = h,
            .scale = sc,
            .awake = is_awake,
            .keep_alive = msg.keep_alive,
            .snap = OwnedTabSnap.init(self.a, msg.tab_id, msg.url, "", zoom, ctx, msg.agent_driven, !is_blank) catch {
                self.a.destroy(handlers);
                self.a.destroy(tab);
                return;
            },
            .ring = shm.TabRing.init(self.a, self.io, msg.tab_id, shm_dir) catch {
                tab.snap.deinit(self.a);
                self.a.destroy(handlers);
                self.a.destroy(tab);
                return;
            },
        };

        self.tabs.put(self.a, msg.tab_id, tab) catch {
            tab.destroy();
            return;
        };
        if (is_focused) self.focused_tab = msg.tab_id;

        const init_url = if (self.language.len > 0 and !is_blank) "" else msg.url;
        const br = lib.createBrowserSync(&handlers.client.h, init_url, self.pane_fps, req_ctx);
        if (br == null) {
            _ = self.tabs.remove(msg.tab_id);
            tab.destroy();
            self.releaseUnusedPrivateContext();
            self.emitTabError(msg.tab_id, msg.url, ctx, "Could not create a browser tab");
            return;
        }
        tab.attachBrowser(br.?);
        if (is_focused and is_awake) tab.setFocus(true);
        self.applyPageLanguage(tab);
        self.sendInternalCdpRaw(tab, "Runtime.enable", "{}");
        self.sendInternalCdpRaw(tab, "Log.enable", "{}");
        if (self.dark) |d| self.sendColorScheme(tab, d);
        if (!std.mem.eql(u8, init_url, msg.url)) {
            tab.navigate(msg.url);
        } else if (zoom != 1.0) {
            tab.applyZoom(zoom);
        }
        self.emitTabUpdate(tab);
    }

    fn closeTab(self: *CefBackend, tab_id: u64, notify: bool) void {
        _ = self.visible_tabs.remove(tab_id);
        _ = self.unthrottled_tabs.remove(tab_id);
        if (self.focused_tab == tab_id) self.focused_tab = 0;

        const tab_opt = if (self.tabs.fetchRemove(tab_id)) |kv| kv.value else if (self.download_tabs.fetchRemove(tab_id)) |kv| kv.value else null;
        if (tab_opt) |tab| {
            self.closing.put(self.a, tab_id, tab) catch {};
            tab.releaseBrowser(true);
        }
        if (notify) {
            var buf: [96]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"tab_closed\",\"tab_id\":{d}}}\n", .{tab_id})) |line| {
                self.hub.sendControl(line);
            } else |_| {}
        }
    }

    fn keepDownloadsAfterClose(self: *CefBackend, tab_id: u64) bool {
        const tab = self.tabs.get(tab_id) orelse return false;
        if (std.mem.eql(u8, tab.snap.context_kind, "private")) return false;
        var cancel_ids: std.ArrayList(u32) = .empty;
        defer cancel_ids.deinit(self.a);
        var it = tab.downloads.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.*.before_cb != null) cancel_ids.append(self.a, kv.key_ptr.*) catch {};
        }
        for (cancel_ids.items) |did| tab.downloadAction(did, "cancel", "");
        if (tab.downloads.count() == 0) return false;

        _ = self.tabs.remove(tab_id);
        _ = self.visible_tabs.remove(tab_id);
        _ = self.unthrottled_tabs.remove(tab_id);
        if (self.focused_tab == tab_id) self.focused_tab = 0;
        self.download_tabs.put(self.a, tab_id, tab) catch return false;

        tab.keep_alive = false;
        tab.awake = false;
        tab.setFocus(false);
        tab.setAwake(false);
        tab.ring.release(self.hub);
        tab.answerPermission(tab.permission.id, false, true);
        if (tab.host) |h| {
            if (h.set_audio_muted) |f| f(h, 1);
        }
        tab.answerFilePicker(tab.file_picker.id, &.{});
        self.sendInternalCdpRaw(tab, "Page.setWebLifecycleState", "{\"state\":\"frozen\"}");
        var buf: [96]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"type\":\"tab_closed\",\"tab_id\":{d}}}\n", .{tab_id})) |line| {
            self.hub.sendControl(line);
        } else |_| {}
        return true;
    }

    fn releaseUnusedPrivateContext(self: *CefBackend) void {
        if (self.private_ctx == null) return;
        var it = self.tabs.valueIterator();
        while (it.next()) |tp| {
            if (std.mem.eql(u8, tp.*.snap.context_kind, "private")) return;
        }
        t.release(self.private_ctx);
        self.private_ctx = null;
    }

    fn reconcileResidency(self: *CefBackend) void {
        var it = self.tabs.iterator();
        while (it.next()) |kv| {
            const id = kv.key_ptr.*;
            const tab = kv.value_ptr.*;
            const want = self.visible_tabs.contains(id) or self.unthrottled_tabs.contains(id);
            if (want == tab.awake) continue;
            tab.awake = want;
            if (want) {
                if (tab.frozen) {
                    tab.frozen = false;
                    self.sendInternalCdpRaw(tab, "Page.setWebLifecycleState", "{\"state\":\"active\"}");
                }
                tab.setAwake(true);
            } else {
                tab.setAwake(false);
                tab.ring.release(self.hub);
            }
        }
    }

    fn setFrozen(self: *CefBackend, tab_id: u64, frozen: bool) void {
        const tab = self.tabs.get(tab_id) orelse return;
        if (tab.frozen == frozen) return;
        tab.frozen = frozen;
        self.sendInternalCdpRaw(tab, "Page.setWebLifecycleState", if (frozen) "{\"state\":\"frozen\"}" else "{\"state\":\"active\"}");
    }

    fn sendColorScheme(self: *CefBackend, tab: *CefTab, dark: bool) void {
        const params = if (dark)
            "{\"features\":[{\"name\":\"prefers-color-scheme\",\"value\":\"dark\"}]}"
        else
            "{\"features\":[{\"name\":\"prefers-color-scheme\",\"value\":\"light\"}]}";
        self.sendInternalCdpRaw(tab, "Emulation.setEmulatedMedia", params);
    }

    fn applyPageLanguage(self: *CefBackend, tab: *CefTab) void {
        if (self.language.len == 0) return;
        const accept = acceptLanguagesAlloc(self.a, self.language) catch return;
        defer self.a.free(accept);
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "userAgent", "") catch return;
        rb.fieldString(self.a, &f, "acceptLanguage", accept) catch return;
        rb.endObject(self.a) catch return;
        self.sendInternalCdpRaw(tab, "Emulation.setUserAgentOverride", rb.bytes());

        const loc = self.a.dupe(u8, self.language) catch return;
        defer self.a.free(loc);
        for (loc) |*c| if (c.* == '-') {
            c.* = '_';
        };
        rb.reset(self.a);
        f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "locale", loc) catch return;
        rb.endObject(self.a) catch return;
        self.sendInternalCdpRaw(tab, "Emulation.setLocaleOverride", rb.bytes());
    }

    fn sendInternalCdpRaw(self: *CefBackend, tab: *CefTab, method: []const u8, params_json: []const u8) void {
        self.next_cdp_id += 1;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldInt(self.a, &f, "id", self.next_cdp_id) catch return;
        rb.fieldString(self.a, &f, "method", method) catch return;
        rb.fieldRaw(self.a, &f, "params", params_json) catch return;
        rb.endObject(self.a) catch return;
        tab.sendCdp(rb.bytes());
    }

    fn handleCdpCall(self: *CefBackend, msg: wire.HostMsg) void {
        self.setFrozen(msg.tab_id, false);
        const tab = self.tabs.get(msg.tab_id) orelse {
            self.emitCdpResponse(msg.tab_id, msg.request_id, false, "{\"message\":\"tab not open in engine\"}");
            return;
        };
        if (std.mem.eql(u8, msg.method, "Kephal.sitePermissions")) {
            var origin: []const u8 = "";
            var reset = false;
            if (msg.params) |pv| {
                if (pv == .object) {
                    if (pv.object.get("origin")) |ov| {
                        if (ov == .string) origin = ov.string;
                    }
                    if (pv.object.get("reset")) |rv| {
                        if (rv == .bool) reset = rv.bool;
                    }
                }
            }
            if (tab.host != null and origin.len > 0 and std.mem.eql(u8, origin, policy.sitePermissionOrigin(tab.snap.url))) {
                if (self.lib) |lib| {
                    if (lib.sitePermissionsJsonAlloc(self.a, tab.host.?, origin, reset)) |res| {
                        defer self.a.free(res);
                        self.emitCdpResponse(msg.tab_id, msg.request_id, true, res);
                        return;
                    } else |_| {}
                }
            }
            self.emitCdpResponse(msg.tab_id, msg.request_id, false, "{\"message\":\"The tab has left this site\"}");
            return;
        }

        self.next_cdp_id += 1;
        const cdp_id = self.next_cdp_id;
        tab.cdp_pending.put(self.a, cdp_id, msg.request_id) catch {};

        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldInt(self.a, &f, "id", cdp_id) catch return;
        rb.fieldString(self.a, &f, "method", msg.method) catch return;
        if (msg.params) |pv| {
            const p_str = std.json.Stringify.valueAlloc(self.a, pv, .{}) catch "{}";
            defer self.a.free(p_str);
            rb.fieldRaw(self.a, &f, "params", p_str) catch return;
        }
        if (msg.session_id.len > 0) rb.fieldString(self.a, &f, "sessionId", msg.session_id) catch return;
        rb.endObject(self.a) catch return;
        tab.sendCdp(rb.bytes());
    }

    fn sendCefKey(self: *CefBackend, tab: *CefTab, msg: wire.HostMsg) void {
        _ = self;
        var mods = cefMods(msg.mods);
        if (msg.repeat) mods |= t.event_flag_is_repeat;
        const ev_type: c_int = if (msg.down) t.key_event_raw_key_down else t.key_event_key_up;

        if (msg.text.len > 0) {
            var view = std.unicode.Utf8View.initUnchecked(msg.text);
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| {
                const phys = keys.physicalChar(msg.physical, cp);
                const key_cp = if (msg.raw and (msg.mods & wire.mod_shift) != 0) keys.shiftAscii(cp) else cp;
                var spec: keys.KeySpec = .{
                    .vk = keys.asciiVk(cp),
                    .mac = keys.macKeyCode(phys),
                    .usb = keys.asciiUsbCode(phys),
                    .dom_key = (1 << 22) | @as(u32, key_cp),
                };
                const ch16: u16 = if (cp <= 0xFFFF) @intCast(cp) else 0;
                const key16: u16 = if (key_cp <= 0xFFFF) @intCast(key_cp) else 0;
                if (!std.mem.eql(u8, msg.type, "key_char")) {
                    tab.sendKey(ev_type, spec, key16, ch16, mods);
                }
                if (std.mem.eql(u8, msg.type, "key_char") or (msg.down and !msg.raw)) {
                    spec.vk = @intCast(cp);
                    tab.sendKey(t.key_event_char, spec, ch16, ch16, mods);
                }
            }
            return;
        }
        if (keys.lookupNamed(msg.named)) |spec| {
            tab.sendKey(ev_type, spec, spec.char, spec.char, mods);
            if (msg.down and spec.char != 0) {
                tab.sendKey(t.key_event_char, spec, spec.char, spec.char, mods);
            }
        } else if (msg.named.len == 1) {
            const cp: u21 = msg.named[0];
            const phys = keys.physicalChar(msg.physical, cp);
            const key_cp = if ((msg.mods & wire.mod_shift) != 0) keys.shiftAscii(cp) else cp;
            const spec: keys.KeySpec = .{
                .vk = keys.asciiVk(cp),
                .mac = keys.macKeyCode(phys),
                .usb = keys.asciiUsbCode(phys),
                .dom_key = (1 << 22) | @as(u32, key_cp),
            };
            const ch16: u16 = @intCast(key_cp);
            tab.sendKey(ev_type, spec, ch16, @intCast(cp), mods);
        }
    }

    fn emitTabUpdate(self: *CefBackend, tab: *const CefTab) void {
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "type", "tab_update") catch return;
        rb.fieldKey(self.a, &f, "tab") catch return;
        wire.appendTabSnapshot(&rb, self.a, tab.snap.view()) catch return;
        rb.endObject(self.a) catch return;
        rb.appendByte(self.a, '\n') catch return;
        self.hub.sendControl(rb.bytes());
    }

    fn emitTabError(self: *CefBackend, tab_id: u64, url: []const u8, ctx: wire.ContextKind, err_msg: []const u8) void {
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "type", "tab_update") catch return;
        rb.fieldKey(self.a, &f, "tab") catch return;
        wire.appendTabSnapshot(&rb, self.a, .{
            .tab_id = tab_id,
            .url = url,
            .context = ctx,
            .load_error = err_msg,
        }) catch return;
        rb.endObject(self.a) catch return;
        rb.appendByte(self.a, '\n') catch return;
        self.hub.sendControl(rb.bytes());
    }

    fn emitTabListTo(self: *CefBackend, client_id: u64) void {
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "type", "tab_list") catch return;
        rb.fieldKey(self.a, &f, "tabs") catch return;
        rb.beginArray(self.a) catch return;
        var idx: usize = 0;
        var it = self.tabs.valueIterator();
        while (it.next()) |tp| {
            if (idx > 0) rb.appendByte(self.a, ',') catch return;
            wire.appendTabSnapshot(&rb, self.a, tp.*.snap.view()) catch return;
            idx += 1;
        }
        rb.endArray(self.a) catch return;
        rb.endObject(self.a) catch return;
        rb.appendByte(self.a, '\n') catch return;
        self.hub.sendTo(client_id, rb.bytes());
    }

    fn emitRefused(self: *CefBackend, tab_id: u64, reason: []const u8) void {
        var buf: [160]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"type\":\"refused\",\"tab_id\":{d},\"reason\":\"{s}\"}}\n", .{ tab_id, reason })) |line| {
            self.hub.sendControl(line);
        } else |_| {}
    }

    fn emitCdpResponse(self: *CefBackend, tab_id: u64, req_id: u64, ok: bool, result_json: []const u8) void {
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "type", "cdp_response") catch return;
        rb.fieldInt(self.a, &f, "tab_id", tab_id) catch return;
        rb.fieldInt(self.a, &f, "request_id", req_id) catch return;
        rb.fieldBool(self.a, &f, "ok", ok) catch return;
        rb.fieldRaw(self.a, &f, "result", if (result_json.len > 0) result_json else "{}") catch return;
        rb.endObject(self.a) catch return;
        rb.appendByte(self.a, '\n') catch return;
        self.hub.sendControl(rb.bytes());
    }
};

// ---------------- Static CEF C-ABI Callbacks ----------------

fn frameIsMain(frame_opt: ?*t.Frame) bool {
    const fr = frame_opt orelse return true;
    const f = fr.is_main orelse return true;
    return f(fr) != 0;
}

fn cbGetRenderHandler(self: *t.Client) callconv(.c) ?*t.RenderHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.render.h;
}
fn cbGetDisplayHandler(self: *t.Client) callconv(.c) ?*t.DisplayHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.display.h;
}
fn cbGetLoadHandler(self: *t.Client) callconv(.c) ?*t.LoadHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.load.h;
}
fn cbGetRequestHandler(self: *t.Client) callconv(.c) ?*t.RequestHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.req.h;
}
fn cbGetLifeSpanHandler(self: *t.Client) callconv(.c) ?*t.LifeSpanHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.life.h;
}
fn cbGetJSDialogHandler(self: *t.Client) callconv(.c) ?*t.JSDialogHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.jsd.h;
}
fn cbGetFindHandler(self: *t.Client) callconv(.c) ?*t.FindHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.find.h;
}
fn cbGetPermissionHandler(self: *t.Client) callconv(.c) ?*t.PermissionHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.perm.h;
}
fn cbGetDownloadHandler(self: *t.Client) callconv(.c) ?*t.DownloadHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.dl.h;
}
fn cbGetContextMenuHandler(self: *t.Client) callconv(.c) ?*t.ContextMenuHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    return &th.menu.h;
}
fn cbGetDialogHandler(self: *t.Client) callconv(.c) ?*t.DialogHandler {
    const cw: *ClientWrap = @fieldParentPtr("h", self);
    const th: *TabHandlers = @fieldParentPtr("client", cw);
    const lib = cw.backend.lib orelse return null;
    if (lib.string_list_alloc == null or lib.string_list_free == null or lib.string_list_append == null) return null;
    return &th.file_dlg.h;
}

fn cbGetViewRect(self: *t.RenderHandler, _: ?*t.Browser, rect_opt: ?*t.Rect) callconv(.c) void {
    const rect = rect_opt orelse return;
    const rw: *RenderWrap = @fieldParentPtr("h", self);
    var w: i32 = 1280;
    var h: i32 = 800;
    if (rw.backend.lookupTab(rw.tab_id)) |tab| {
        const vw: i32 = @intFromFloat(@round(tab.width_pt));
        const vh: i32 = @intFromFloat(@round(tab.height_pt));
        if (vw > 0) w = vw;
        if (vh > 0) h = vh;
    }
    rect.* = .{ .x = 0, .y = 0, .width = w, .height = h };
}

fn cbGetScreenInfo(self: *t.RenderHandler, _: ?*t.Browser, info_opt: ?*t.ScreenInfo) callconv(.c) c_int {
    const info = info_opt orelse return 0;
    const rw: *RenderWrap = @fieldParentPtr("h", self);
    var w: i32 = 1280;
    var h: i32 = 800;
    var sc: f32 = 1.0;
    if (rw.backend.lookupTab(rw.tab_id)) |tab| {
        const vw: i32 = @intFromFloat(@round(tab.width_pt));
        const vh: i32 = @intFromFloat(@round(tab.height_pt));
        if (vw > 0) w = vw;
        if (vh > 0) h = vh;
        if (tab.scale > 0) sc = tab.scale;
    }
    info.device_scale_factor = sc;
    info.depth = 32;
    info.depth_per_component = 8;
    info.is_monochrome = 0;
    info.rect = .{ .x = 0, .y = 0, .width = w, .height = h };
    info.available_rect = info.rect;
    return 1;
}

fn cbOnPaint(self: *t.RenderHandler, _: ?*t.Browser, elem_type: c_int, _: usize, _: ?*const t.Rect, buf_opt: ?*const u8, w_in: c_int, h_in: c_int) callconv(.c) void {
    if (elem_type != t.pet_view or w_in <= 0 or h_in <= 0) return;
    const buf = buf_opt orelse return;
    const rw: *RenderWrap = @fieldParentPtr("h", self);
    const tab = rw.backend.lookupTab(rw.tab_id) orelse return;
    if (!tab.awake) return;

    const w: u32 = @intCast(w_in);
    const h: u32 = @intCast(h_in);
    const total = std.math.mul(usize, @as(usize, w) * 4, h) catch return;
    const sc: f32 = if (tab.scale > 0) tab.scale else 1.0;
    tab.last_paint_w = w;
    tab.last_paint_h = h;
    tab.last_paint_scale = sc;
    tab.frame_seq += 1;
    const bgra = @as([*]const u8, @ptrCast(buf))[0..total];
    tab.ring.paintBgra(tab.frame_seq, w, h, sc, bgra, rw.backend.hub);
}

fn cbOnAddressChange(self: *t.DisplayHandler, _: ?*t.Browser, frame: ?*t.Frame, url_ptr: ?*const t.StringUtf16) callconv(.c) void {
    if (!frameIsMain(frame)) return;
    const dw: *DisplayWrap = @fieldParentPtr("h", self);
    const tab = dw.backend.lookupTab(dw.tab_id) orelse return;
    const next_url = cef_lib.CefLib.fromCefStringAlloc(tab.a, url_ptr);
    if (std.mem.eql(u8, tab.snap.url, next_url)) {
        tab.a.free(next_url);
        return;
    }
    tab.a.free(tab.snap.url);
    tab.snap.url = next_url;
    if (tab.snap.load_error.len > 0) {
        tab.a.free(tab.snap.load_error);
        tab.snap.load_error = tab.a.dupe(u8, "") catch &.{};
    }
    dw.backend.emitTabUpdate(tab);
}

fn cbOnTitleChange(self: *t.DisplayHandler, _: ?*t.Browser, title_ptr: ?*const t.StringUtf16) callconv(.c) void {
    const dw: *DisplayWrap = @fieldParentPtr("h", self);
    const tab = dw.backend.lookupTab(dw.tab_id) orelse return;
    const next_title = cef_lib.CefLib.fromCefStringAlloc(tab.a, title_ptr);
    tab.a.free(tab.snap.title);
    tab.snap.title = next_title;
    dw.backend.emitTabUpdate(tab);
}

// CEF can finish after a navigation or tab close. The request owns its
// callback until CEF releases it and never retains a pointer to the tab.
const FaviconRequest = struct {
    callback: t.DownloadImageCallback = .{
        .base = .{
            .size = @sizeOf(t.DownloadImageCallback),
            .add_ref = addRef,
            .release = release,
            .has_one_ref = hasOneRef,
            .has_at_least_one_ref = hasRef,
        },
        .on_download_image_finished = finished,
    },
    refs: std.atomic.Value(u32) = .init(1),
    backend: *CefBackend,
    tab_id: u64,
    document: u64,
    source: u64,

    fn fromBase(base: *t.BaseRefCounted) *FaviconRequest {
        const cb: *t.DownloadImageCallback = @fieldParentPtr("base", base);
        return @fieldParentPtr("callback", cb);
    }
    fn addRef(base: *t.BaseRefCounted) callconv(.c) void {
        _ = fromBase(base).refs.fetchAdd(1, .monotonic);
    }
    fn release(base: *t.BaseRefCounted) callconv(.c) c_int {
        const req = fromBase(base);
        if (req.refs.fetchSub(1, .acq_rel) != 1) return 0;
        std.heap.c_allocator.destroy(req);
        return 1;
    }
    fn hasOneRef(base: *t.BaseRefCounted) callconv(.c) c_int {
        return @intFromBool(fromBase(base).refs.load(.acquire) == 1);
    }
    fn hasRef(base: *t.BaseRefCounted) callconv(.c) c_int {
        return @intFromBool(fromBase(base).refs.load(.acquire) != 0);
    }

    fn start(tab: *CefTab, url: []const u8) void {
        const host = tab.host orelse return;
        const download = host.download_image orelse return;
        const lib = tab.backend.lib orelse return;
        const source = std.hash.Wyhash.hash(0, url);
        if (tab.favicon_source == source) return;
        const req = std.heap.c_allocator.create(FaviconRequest) catch return;
        req.* = .{ .backend = tab.backend, .tab_id = tab.tab_id, .document = tab.snap.document, .source = source };
        tab.favicon_source = source;
        var src = lib.toCefString(url);
        defer lib.clearCefString(&src);
        download(host, &src, 1, 32, 0, &req.callback);
    }

    fn finished(cb: *t.DownloadImageCallback, _: ?*const t.StringUtf16, _: c_int, result: ?*t.Image) callconv(.c) void {
        const req: *FaviconRequest = @fieldParentPtr("callback", cb);
        const img = result orelse return;
        defer t.release(img);
        const tab = req.backend.tabs.get(req.tab_id) orelse return;
        if (tab.snap.document != req.document or tab.favicon_source != req.source) return;
        var width: c_int = 0;
        var height: c_int = 0;
        const png = img.get_as_png(img, 1, 1, &width, &height) orelse return;
        defer t.release(png);
        const len = png.get_size(png);
        if (len == 0 or len > 64 * 1024 or width <= 0 or height <= 0 or width > 128 or height > 128) return;
        const data = png.get_raw_data(png) orelse return;
        const prefix = "data:image/png;base64,";
        const encoder = std.base64.standard.Encoder;
        const icon = tab.a.alloc(u8, prefix.len + encoder.calcSize(len)) catch return;
        @memcpy(icon[0..prefix.len], prefix);
        _ = encoder.encode(icon[prefix.len..], data[0..len]);
        tab.a.free(tab.snap.favicon);
        tab.snap.favicon = icon;
        req.backend.emitTabUpdate(tab);
    }
};

fn cbOnFaviconUrlChange(self: *t.DisplayHandler, _: ?*t.Browser, urls: ?*anyopaque) callconv(.c) void {
    const dw: *DisplayWrap = @fieldParentPtr("h", self);
    const tab = dw.backend.tabs.get(dw.tab_id) orelse return;
    const lib = dw.backend.lib orelse return;
    const candidates = lib.readStringListAlloc(tab.a, urls) catch return;
    defer {
        for (candidates) |url| tab.a.free(url);
        tab.a.free(candidates);
    }
    for (candidates) |url| {
        if (policy.sitePermissionOrigin(url).len == 0 and !std.ascii.startsWithIgnoreCase(url, "data:image/")) continue;
        FaviconRequest.start(tab, url);
        break;
    }
}

fn cbOnCursorChange(self: *t.DisplayHandler, _: ?*t.Browser, _: ?*anyopaque, cursor_type: c_int, _: ?*const anyopaque) callconv(.c) c_int {
    const dw: *DisplayWrap = @fieldParentPtr("h", self);
    const tab = dw.backend.lookupTab(dw.tab_id) orelse return 1;
    const kind: []const u8 = switch (cursor_type) {
        2 => "pointer",
        3, 30 => "text",
        1 => "crosshair",
        14, 18, 7, 13 => "resize_column",
        15, 19, 8, 11 => "resize_row",
        38 => "grab",
        39 => "grabbing",
        37 => "not_allowed",
        29 => "move",
        else => "default",
    };
    if (!std.mem.eql(u8, tab.snap.cursor, kind)) {
        tab.snap.cursor = kind;
        if (wire.encodeTabCursorLine(tab.a, tab.tab_id, kind)) |line| {
            defer tab.a.free(line);
            dw.backend.hub.sendFrame(line);
        } else |_| {}
    }
    return 1;
}

fn cbOnFullscreenModeChange(self: *t.DisplayHandler, _: ?*t.Browser, fullscreen: c_int) callconv(.c) void {
    const dw: *DisplayWrap = @fieldParentPtr("h", self);
    const tab = dw.backend.lookupTab(dw.tab_id) orelse return;
    tab.snap.fullscreen = fullscreen != 0;
    dw.backend.emitTabUpdate(tab);
}

fn cbOnLoadingStateChange(self: *t.LoadHandler, _: ?*t.Browser, loading_in: c_int, can_back: c_int, can_fwd: c_int) callconv(.c) void {
    const lw: *LoadWrap = @fieldParentPtr("h", self);
    const tab = lw.backend.lookupTab(lw.tab_id) orelse return;
    const trimmed = std.mem.trim(u8, tab.snap.url, " \t\r\n");
    const is_blank = trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "about:blank");
    const loading = if (is_blank) false else (loading_in != 0);
    tab.snap.loading = loading;
    tab.snap.can_go_back = can_back != 0;
    tab.snap.can_go_forward = can_fwd != 0;
    if (loading_in == 0 and tab.favicon_source == null and tab.snap.load_error.len == 0) {
        const origin = policy.sitePermissionOrigin(tab.snap.url);
        if (origin.len != 0) {
            var buf: [512]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s}/favicon.ico", .{origin})) |url| FaviconRequest.start(tab, url) else |_| {}
        }
    }
    if (!loading and tab.snap.zoom > 0 and tab.snap.zoom != 1.0) tab.applyZoom(tab.snap.zoom);
    lw.backend.emitTabUpdate(tab);
}

fn cbOnLoadStart(self: *t.LoadHandler, _: ?*t.Browser, frame: ?*t.Frame, _: c_int) callconv(.c) void {
    if (!frameIsMain(frame)) return;
    const lw: *LoadWrap = @fieldParentPtr("h", self);
    const tab = lw.backend.lookupTab(lw.tab_id) orelse return;
    tab.context_menu.clear(tab.a);
    tab.answerFilePicker(tab.file_picker.id, &.{});
    tab.answerPermission(tab.permission.id, false, true);
    tab.snap.document += 1;
    tab.a.free(tab.snap.favicon);
    tab.snap.favicon = &.{};
    tab.favicon_source = null;
    if (tab.snap.load_error.len > 0) {
        tab.a.free(tab.snap.load_error);
        tab.snap.load_error = tab.a.dupe(u8, "") catch &.{};
    }
    lw.backend.emitTabUpdate(tab);
}

fn cbOnLoadError(self: *t.LoadHandler, _: ?*t.Browser, frame: ?*t.Frame, err_code: c_int, err_text: ?*const t.StringUtf16, _: ?*const t.StringUtf16) callconv(.c) void {
    if (!frameIsMain(frame) or err_code == t.err_aborted) return;
    const lw: *LoadWrap = @fieldParentPtr("h", self);
    const tab = lw.backend.lookupTab(lw.tab_id) orelse return;
    tab.snap.loading = false;
    const txt = cef_lib.CefLib.fromCefStringAlloc(tab.a, err_text);
    tab.a.free(tab.snap.load_error);
    tab.snap.load_error = txt;
    lw.backend.emitTabUpdate(tab);
}

fn cbOnBeforeBrowse(self: *t.RequestHandler, _: ?*t.Browser, frame: ?*t.Frame, req_opt: ?*t.Request, _: c_int, is_redirect: c_int) callconv(.c) c_int {
    if (!frameIsMain(frame)) return 0;
    const req = req_opt orelse return 0;
    const rw: *ReqWrap = @fieldParentPtr("h", self);
    const tab = rw.backend.lookupTab(rw.tab_id) orelse return 0;
    const lib = rw.backend.lib orelse return 0;
    const get_url = req.get_url orelse return 0;
    const u = lib.fromUserfreeAlloc(tab.a, get_url(req));
    defer tab.a.free(u);
    const transition = if (req.get_transition_type) |get| get(req) else 0;
    if (policy.isBrowseAllowed(u, tab.snap.url, transition, is_redirect != 0)) return 0;
    rw.backend.emitRefused(tab.tab_id, "blocked_scheme");
    return 1;
}

fn cbOnRenderProcessTerminated(self: *t.RequestHandler, _: ?*t.Browser, _: c_int, _: c_int, _: ?*const t.StringUtf16) callconv(.c) void {
    const rw: *ReqWrap = @fieldParentPtr("h", self);
    const tab = rw.backend.lookupTab(rw.tab_id) orelse return;
    tab.snap.loading = false;
    tab.a.free(tab.snap.load_error);
    tab.snap.load_error = tab.a.dupe(u8, "page_crashed") catch &.{};
    rw.backend.emitTabUpdate(tab);
}

fn cbOnBeforePopup(
    self: *t.LifeSpanHandler,
    _: ?*t.Browser,
    _: ?*t.Frame,
    popup_id: c_int,
    target_url_ptr: ?*const t.StringUtf16,
    _: ?*const t.StringUtf16,
    disposition: c_int,
    user_gesture: c_int,
    _: ?*const anyopaque,
    info_opt: ?*t.WindowInfo,
    client_out_opt: ?*?*t.Client,
    settings_opt: ?*t.BrowserSettings,
    _: ?*?*anyopaque,
    _: ?*c_int,
) callconv(.c) c_int {
    const lw: *LifeWrap = @fieldParentPtr("h", self);
    const b = lw.backend;
    const opener = b.tabs.get(lw.tab_id) orelse return 1;
    const target_owned = cef_lib.CefLib.fromCefStringAlloc(b.a, target_url_ptr);
    defer b.a.free(target_owned);

    const allowed = policy.isNavigationAllowed(target_owned, policy.isLocalFileUrl(opener.snap.url));
    if (!opener.manual_input.allowsPopup(opener.snap.agent_driven, user_gesture != 0) or !allowed) {
        if (allowed) {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(b.a);
            var f = true;
            rb.beginObject(b.a) catch return 1;
            rb.fieldString(b.a, &f, "type", "popup_blocked") catch return 1;
            rb.fieldInt(b.a, &f, "tab_id", opener.tab_id) catch return 1;
            rb.fieldString(b.a, &f, "url", target_owned) catch return 1;
            rb.endObject(b.a) catch return 1;
            rb.appendByte(b.a, '\n') catch return 1;
            b.hub.sendControl(rb.bytes());
        }
        return 1;
    }

    const info = info_opt orelse return 1;
    const client_out = client_out_opt orelse return 1;
    const settings = settings_opt orelse return 1;
    const key: PopupKey = .{ .opener = opener.tab_id, .id = popup_id };
    if (b.pending_popups.contains(key)) return 1;

    const url = if (target_owned.len > 0) target_owned else "about:blank";
    b.next_popup_id += 1;
    const tab_id = b.next_popup_id;
    const background = disposition == 4; // CEF_WOD_NEW_BACKGROUND_TAB

    const shm_dir = std.fs.path.join(b.a, &.{ b.profile_dir, "shm" }) catch return 1;
    defer b.a.free(shm_dir);

    const handlers = TabHandlers.create(b.a, b, tab_id) catch return 1;
    const popup_tab = b.a.create(CefTab) catch {
        b.a.destroy(handlers);
        return 1;
    };
    popup_tab.* = .{
        .a = b.a,
        .backend = b,
        .tab_id = tab_id,
        .handlers = handlers,
        .width_pt = opener.width_pt,
        .height_pt = opener.height_pt,
        .scale = opener.scale,
        .awake = !background,
        .keep_alive = opener.keep_alive,
        .popup = .{ .key = key, .background = background },
        .snap = OwnedTabSnap.init(b.a, tab_id, url, "New tab", 1.0, opener.snap.view().context, opener.snap.agent_driven, !std.mem.eql(u8, url, "about:blank")) catch {
            b.a.destroy(handlers);
            b.a.destroy(popup_tab);
            return 1;
        },
        .ring = shm.TabRing.init(b.a, b.io, tab_id, shm_dir) catch {
            popup_tab.snap.deinit(b.a);
            b.a.destroy(handlers);
            b.a.destroy(popup_tab);
            return 1;
        },
    };
    b.pending_popups.put(b.a, key, popup_tab) catch {
        popup_tab.destroy();
        return 1;
    };

    const wi = t.windowlessInfo();
    info.windowless_rendering_enabled = wi.windowless_rendering_enabled;
    info.shared_texture_enabled = wi.shared_texture_enabled;
    info.external_begin_frame_enabled = wi.external_begin_frame_enabled;
    info.runtime_style = wi.runtime_style;
    settings.windowless_frame_rate = b.pane_fps;
    client_out.* = &handlers.client.h;
    return 0;
}

fn cbOnBeforePopupAborted(self: *t.LifeSpanHandler, _: ?*t.Browser, popup_id: c_int) callconv(.c) void {
    const lw: *LifeWrap = @fieldParentPtr("h", self);
    const key: PopupKey = .{ .opener = lw.tab_id, .id = popup_id };
    if (lw.backend.pending_popups.fetchRemove(key)) |kv| kv.value.destroy();
}

fn cbOnAfterCreated(self: *t.LifeSpanHandler, browser_opt: ?*t.Browser) callconv(.c) void {
    const br = browser_opt orelse return;
    const lw: *LifeWrap = @fieldParentPtr("h", self);
    const b = lw.backend;
    const tab = b.lookupTab(lw.tab_id) orelse return;
    const popup = tab.popup orelse return;
    tab.popup = null;
    _ = b.pending_popups.remove(popup.key);
    b.tabs.put(b.a, tab.tab_id, tab) catch return;
    if (!popup.background) b.focused_tab = tab.tab_id;

    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(b.a);
    var f = true;
    if (rb.beginObject(b.a)) |_| {
        rb.fieldString(b.a, &f, "type", "popup_created") catch {};
        rb.fieldInt(b.a, &f, "tab_id", popup.key.opener) catch {};
        rb.fieldBool(b.a, &f, "background", popup.background) catch {};
        rb.fieldKey(b.a, &f, "tab") catch {};
        wire.appendTabSnapshot(&rb, b.a, tab.snap.view()) catch {};
        rb.endObject(b.a) catch {};
        rb.appendByte(b.a, '\n') catch {};
        b.hub.sendControl(rb.bytes());
    } else |_| {}

    t.addRef(br);
    tab.attachBrowser(br);
    b.applyPageLanguage(tab);
    b.sendInternalCdpRaw(tab, "Runtime.enable", "{}");
    b.sendInternalCdpRaw(tab, "Log.enable", "{}");
    if (b.dark) |d| b.sendColorScheme(tab, d);
    if (!popup.background) tab.setFocus(true);
}

fn cbOnBeforeClose(self: *t.LifeSpanHandler, _: ?*t.Browser) callconv(.c) void {
    const lw: *LifeWrap = @fieldParentPtr("h", self);
    const b = lw.backend;
    const tab_id = lw.tab_id;

    const live = b.tabs.fetchRemove(tab_id);
    const detached = b.download_tabs.fetchRemove(tab_id);
    const closing = b.closing.fetchRemove(tab_id);

    if (live != null) {
        _ = b.visible_tabs.remove(tab_id);
        _ = b.unthrottled_tabs.remove(tab_id);
        if (b.focused_tab == tab_id) b.focused_tab = 0;
    }

    var discard_keys: std.ArrayList(PopupKey) = .empty;
    defer discard_keys.deinit(b.a);
    var pit = b.pending_popups.keyIterator();
    while (pit.next()) |kp| {
        if (kp.opener == tab_id) discard_keys.append(b.a, kp.*) catch {};
    }
    for (discard_keys.items) |k| {
        if (b.pending_popups.fetchRemove(k)) |kv| kv.value.destroy();
    }

    const tab_opt = if (live) |kv| kv.value else if (detached) |kv| kv.value else if (closing) |kv| kv.value else null;
    if (tab_opt) |tab| {
        if (live != null or detached != null) {
            tab.releaseBrowser(false);
            b.releaseUnusedPrivateContext();
        }
        if (live != null) {
            var buf: [96]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"tab_closed\",\"tab_id\":{d}}}\n", .{tab_id})) |line| {
                b.hub.sendControl(line);
            } else |_| {}
        }
        // Defer freeing TabHandlers until after CEF unwinds OnBeforeClose and calls Release().
        b.retired_tabs.append(b.a, tab) catch {};
    }
}

fn handleJsDialog(tab: *CefTab, kind_code: c_int, origin: []const u8, message: []const u8, def_text: []const u8, cb: *t.JSDialogCallback) c_int {
    if (tab.pending_dialog_cb) |prev| {
        tab.pending_dialog_cb = null;
        if (prev.cont) |c| c(prev, 0, null);
        t.release(prev);
    }
    t.addRef(cb);
    tab.next_dialog_id += 1;
    tab.pending_dialog_id = tab.next_dialog_id;
    tab.pending_dialog_cb = cb;

    const kind_str: []const u8 = switch (kind_code) {
        1 => "confirm",
        2 => "prompt",
        99 => "leave",
        else => "alert",
    };
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(tab.a);
    var f = true;
    rb.beginObject(tab.a) catch return 1;
    rb.fieldString(tab.a, &f, "type", "dialog_opened") catch return 1;
    rb.fieldInt(tab.a, &f, "tab_id", tab.tab_id) catch return 1;
    rb.fieldKey(tab.a, &f, "dialog") catch return 1;
    var df = true;
    rb.beginObject(tab.a) catch return 1;
    rb.fieldInt(tab.a, &df, "id", tab.pending_dialog_id) catch return 1;
    rb.fieldString(tab.a, &df, "kind", kind_str) catch return 1;
    if (origin.len > 0) rb.fieldString(tab.a, &df, "origin", origin) catch return 1;
    if (message.len > 0) rb.fieldString(tab.a, &df, "message", message) catch return 1;
    if (def_text.len > 0) rb.fieldString(tab.a, &df, "default_text", def_text) catch return 1;
    rb.endObject(tab.a) catch return 1;
    rb.endObject(tab.a) catch return 1;
    rb.appendByte(tab.a, '\n') catch return 1;
    tab.backend.hub.sendControl(rb.bytes());
    return 1;
}

fn cbOnJSDialog(self: *t.JSDialogHandler, _: ?*t.Browser, origin_ptr: ?*const t.StringUtf16, dtype: c_int, msg_ptr: ?*const t.StringUtf16, def_ptr: ?*const t.StringUtf16, cb_opt: ?*t.JSDialogCallback, suppress_opt: ?*c_int) callconv(.c) c_int {
    const cb = cb_opt orelse return 0;
    if (suppress_opt) |s| s.* = 0;
    const jw: *JsdWrap = @fieldParentPtr("h", self);
    const tab = jw.backend.lookupTab(jw.tab_id) orelse return 0;
    const origin = cef_lib.CefLib.fromCefStringAlloc(tab.a, origin_ptr);
    defer tab.a.free(origin);
    const msg = cef_lib.CefLib.fromCefStringAlloc(tab.a, msg_ptr);
    defer tab.a.free(msg);
    const def = cef_lib.CefLib.fromCefStringAlloc(tab.a, def_ptr);
    defer tab.a.free(def);
    return handleJsDialog(tab, dtype, origin, msg, def, cb);
}

fn cbOnBeforeUnloadDialog(self: *t.JSDialogHandler, _: ?*t.Browser, msg_ptr: ?*const t.StringUtf16, _: c_int, cb_opt: ?*t.JSDialogCallback) callconv(.c) c_int {
    const cb = cb_opt orelse return 0;
    const jw: *JsdWrap = @fieldParentPtr("h", self);
    const tab = jw.backend.lookupTab(jw.tab_id) orelse return 0;
    const msg = cef_lib.CefLib.fromCefStringAlloc(tab.a, msg_ptr);
    defer tab.a.free(msg);
    return handleJsDialog(tab, 99, "", msg, "", cb);
}

fn cbOnFindResult(self: *t.FindHandler, _: ?*t.Browser, _: c_int, count: c_int, _: ?*const t.Rect, active: c_int, final_update: c_int) callconv(.c) void {
    const fw: *FindWrap = @fieldParentPtr("h", self);
    const c: u32 = if (count > 0) @intCast(count) else 0;
    const a: u32 = if (active > 0) @intCast(active) else 0;
    var buf: [160]u8 = undefined;
    if (std.fmt.bufPrint(&buf, "{{\"type\":\"find_result\",\"tab_id\":{d},\"count\":{d},\"active_match\":{d},\"final_update\":{s}}}\n", .{
        fw.tab_id, c, a, if (final_update != 0) "true" else "false",
    })) |line| {
        fw.backend.hub.sendControl(line);
    } else |_| {}
}

fn cbOnCdpMethodResult(self: *t.DevToolsMessageObserver, _: ?*t.Browser, msg_id: c_int, ok: c_int, res_ptr: ?*const u8, res_size: usize) callconv(.c) void {
    const cw: *CdpWrap = @fieldParentPtr("h", self);
    const tab = cw.backend.lookupTab(cw.tab_id) orelse return;
    const kv = tab.cdp_pending.fetchRemove(msg_id) orelse return;
    const payload: []const u8 = if (res_ptr != null and res_size > 0)
        @as([*]const u8, @ptrCast(res_ptr.?))[0..res_size]
    else
        "{}";
    cw.backend.emitCdpResponse(tab.tab_id, kv.value, ok != 0, payload);
}

fn cbOnCdpEvent(self: *t.DevToolsMessageObserver, _: ?*t.Browser, method_ptr: ?*const t.StringUtf16, params_ptr: ?*const u8, params_size: usize) callconv(.c) void {
    const cw: *CdpWrap = @fieldParentPtr("h", self);
    const tab = cw.backend.lookupTab(cw.tab_id) orelse return;
    const method = cef_lib.CefLib.fromCefStringAlloc(tab.a, method_ptr);
    defer tab.a.free(method);
    if (!std.mem.eql(u8, method, "Runtime.consoleAPICalled") and
        !std.mem.eql(u8, method, "Runtime.exceptionThrown") and
        !std.mem.eql(u8, method, "Log.entryAdded") and
        !std.mem.eql(u8, method, "Network.loadingFailed")) return;

    const params: []const u8 = if (params_ptr != null and params_size > 0)
        @as([*]const u8, @ptrCast(params_ptr.?))[0..params_size]
    else
        "{}";
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(tab.a);
    var f = true;
    rb.beginObject(tab.a) catch return;
    rb.fieldString(tab.a, &f, "type", "cdp_event") catch return;
    rb.fieldInt(tab.a, &f, "tab_id", tab.tab_id) catch return;
    rb.fieldString(tab.a, &f, "method", method) catch return;
    rb.fieldRaw(tab.a, &f, "params", params) catch return;
    rb.endObject(tab.a) catch return;
    rb.appendByte(tab.a, '\n') catch return;
    cw.backend.hub.sendControl(rb.bytes());
}

fn emitPermissionRequest(tab: *CefTab, origin: []const u8, mask: u32, media: bool, prompt_id: u64, media_cb: ?*t.MediaAccessCallback, prompt_cb: ?*t.PermissionPromptCallback) c_int {
    const clean_origin = policy.sitePermissionOrigin(origin);
    if (clean_origin.len == 0 or mask == 0 or tab.permission.media_cb != null or tab.permission.prompt_cb != null) return 0;

    var kinds: [32][]const u8 = undefined;
    var kind_count: usize = 0;
    if (media) {
        if ((mask & ~@as(u32, 3)) != 0) return 0;
        if ((mask & 1) != 0) {
            kinds[kind_count] = "microphone";
            kind_count += 1;
        }
        if ((mask & 2) != 0) {
            kinds[kind_count] = "camera";
            kind_count += 1;
        }
    } else {
        if ((mask >> site_permission_names.len) != 0) return 0;
        for (site_permission_names, 0..) |name, bit| {
            if ((mask & (@as(u32, 1) << @intCast(bit))) != 0 and kind_count < kinds.len) {
                kinds[kind_count] = name;
                kind_count += 1;
            }
        }
    }
    if (media_cb) |cb| t.addRef(cb);
    if (prompt_cb) |cb| t.addRef(cb);
    tab.next_dialog_id += 1;
    tab.permission = .{
        .id = tab.next_dialog_id,
        .prompt_id = prompt_id,
        .media_cb = media_cb,
        .prompt_cb = prompt_cb,
        .mask = mask,
        .media = media,
    };

    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(tab.a);
    var f = true;
    rb.beginObject(tab.a) catch return 1;
    rb.fieldString(tab.a, &f, "type", "permission_request") catch return 1;
    rb.fieldInt(tab.a, &f, "tab_id", tab.tab_id) catch return 1;
    rb.fieldKey(tab.a, &f, "request") catch return 1;
    var pf = true;
    rb.beginObject(tab.a) catch return 1;
    rb.fieldInt(tab.a, &pf, "id", tab.permission.id) catch return 1;
    rb.fieldString(tab.a, &pf, "origin", clean_origin) catch return 1;
    rb.fieldString(tab.a, &pf, "top_origin", policy.sitePermissionOrigin(tab.snap.url)) catch return 1;
    rb.fieldKey(tab.a, &pf, "kinds") catch return 1;
    rb.beginArray(tab.a) catch return 1;
    for (kinds[0..kind_count], 0..) |k, idx| {
        if (idx > 0) rb.appendByte(tab.a, ',') catch return 1;
        rb.appendQuoted(tab.a, k) catch return 1;
    }
    rb.endArray(tab.a) catch return 1;
    if (media) rb.fieldBool(tab.a, &pf, "is_media", true) catch return 1;
    rb.endObject(tab.a) catch return 1;
    rb.endObject(tab.a) catch return 1;
    rb.appendByte(tab.a, '\n') catch return 1;
    tab.backend.hub.sendControl(rb.bytes());
    return 1;
}

fn cbOnRequestMediaAccess(self: *t.PermissionHandler, _: ?*t.Browser, _: ?*t.Frame, origin_ptr: ?*const t.StringUtf16, mask: u32, cb_opt: ?*t.MediaAccessCallback) callconv(.c) c_int {
    const cb = cb_opt orelse return 0;
    const pw: *PermWrap = @fieldParentPtr("h", self);
    const tab = pw.backend.lookupTab(pw.tab_id) orelse return 0;
    const origin = cef_lib.CefLib.fromCefStringAlloc(tab.a, origin_ptr);
    defer tab.a.free(origin);
    return emitPermissionRequest(tab, origin, mask, true, 0, cb, null);
}

fn cbOnShowPermissionPrompt(self: *t.PermissionHandler, _: ?*t.Browser, prompt_id: u64, origin_ptr: ?*const t.StringUtf16, mask: u32, cb_opt: ?*t.PermissionPromptCallback) callconv(.c) c_int {
    const cb = cb_opt orelse return 0;
    const pw: *PermWrap = @fieldParentPtr("h", self);
    const tab = pw.backend.lookupTab(pw.tab_id) orelse return 0;
    const origin = cef_lib.CefLib.fromCefStringAlloc(tab.a, origin_ptr);
    defer tab.a.free(origin);
    return emitPermissionRequest(tab, origin, mask, false, prompt_id, null, cb);
}

fn cbOnDismissPermissionPrompt(self: *t.PermissionHandler, _: ?*t.Browser, prompt_id: u64, _: c_int) callconv(.c) void {
    const pw: *PermWrap = @fieldParentPtr("h", self);
    const tab = pw.backend.lookupTab(pw.tab_id) orelse return;
    const p = tab.permission;
    if (p.prompt_cb != null and !p.media and p.prompt_id == prompt_id) {
        tab.permission = .{};
        t.release(p.prompt_cb);
        var buf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"type\":\"permission_dismissed\",\"tab_id\":{d},\"id\":{d}}}\n", .{ tab.tab_id, p.id })) |line| {
            pw.backend.hub.sendControl(line);
        } else |_| {}
    }
}

fn cbCanDownload(self: *t.DownloadHandler, _: ?*t.Browser, _: ?*const t.StringUtf16, _: ?*const t.StringUtf16) callconv(.c) c_int {
    const dw: *DlWrap = @fieldParentPtr("h", self);
    return if (dw.backend.lookupTab(dw.tab_id) != null) 1 else 0;
}

fn cbOnBeforeDownload(self: *t.DownloadHandler, _: ?*t.Browser, item_opt: ?*t.DownloadItem, name_ptr: ?*const t.StringUtf16, cb_opt: ?*t.BeforeDownloadCallback) callconv(.c) c_int {
    const item = item_opt orelse return 0;
    const cb = cb_opt orelse return 0;
    const dw: *DlWrap = @fieldParentPtr("h", self);
    const tab = dw.backend.lookupTab(dw.tab_id) orelse return 0;
    const lib = dw.backend.lib orelse return 0;
    if (dw.backend.download_tabs.contains(tab.tab_id)) return 0;
    if (item.base.size < @sizeOf(t.DownloadItem)) return 0;
    if (item.is_valid) |iv| if (iv(item) == 0) return 0;

    const dl_id = if (item.get_id) |gi| gi(item) else return 0;
    if (tab.downloads.contains(dl_id)) return 0;

    var suggested = cef_lib.CefLib.fromCefStringAlloc(tab.a, name_ptr);
    if (suggested.len == 0) {
        tab.a.free(suggested);
        suggested = if (item.get_suggested_file_name) |gs| lib.fromUserfreeAlloc(tab.a, gs(item)) else (tab.a.dupe(u8, "") catch @as([]u8, &.{}));
    }
    const mime: []u8 = if (item.get_mime_type) |gm| lib.fromUserfreeAlloc(tab.a, gm(item)) else (tab.a.dupe(u8, "") catch @as([]u8, &.{}));
    const url: []u8 = if (item.get_url) |gu| lib.fromUserfreeAlloc(tab.a, gu(item)) else (tab.a.dupe(u8, "") catch @as([]u8, &.{}));
    const total_raw = if (item.get_total_bytes) |gt| gt(item) else 0;

    const d = tab.a.create(ActiveDownload) catch {
        tab.a.free(suggested);
        tab.a.free(mime);
        tab.a.free(url);
        return 0;
    };
    t.addRef(cb);
    d.* = .{
        .id = dl_id,
        .tab_id = tab.tab_id,
        .name = suggested,
        .mime = mime,
        .source_url = url,
        .path = tab.a.dupe(u8, "") catch &.{},
        .total = if (total_raw > 0) @intCast(total_raw) else 0,
        .before_cb = cb,
    };
    tab.downloads.put(tab.a, dl_id, d) catch {
        t.release(cb);
        d.deinit(tab.a);
        return 0;
    };
    tab.emitDownload(d);
    return 1;
}

fn cbOnDownloadUpdated(self: *t.DownloadHandler, _: ?*t.Browser, item_opt: ?*t.DownloadItem, cb_opt: ?*t.DownloadItemCallback) callconv(.c) void {
    const item = item_opt orelse return;
    const dw: *DlWrap = @fieldParentPtr("h", self);
    const tab = dw.backend.lookupTab(dw.tab_id) orelse return;
    const lib = dw.backend.lib orelse return;
    if (item.base.size < @sizeOf(t.DownloadItem)) return;
    const dl_id = if (item.get_id) |gi| gi(item) else return;
    const d = tab.downloads.get(dl_id) orelse return;

    const recv_raw = if (item.get_received_bytes) |gr| gr(item) else 0;
    const total_raw = if (item.get_total_bytes) |gt| gt(item) else 0;
    const complete = if (item.is_complete) |f| f(item) != 0 else false;
    const canceled = if (item.is_canceled) |f| f(item) != 0 else false;
    const interrupted = if (item.is_interrupted) |f| f(item) != 0 else false;
    const paused = if (item.is_paused) |f| f(item) != 0 else false;

    d.bytes = if (recv_raw > 0) @intCast(recv_raw) else 0;
    d.total = if (total_raw > 0) @intCast(total_raw) else 0;
    if (complete) {
        d.state = "completed";
        if (item.get_full_path) |gp| {
            tab.a.free(d.path);
            d.path = lib.fromUserfreeAlloc(tab.a, gp(item));
        }
    } else if (canceled) {
        d.state = "canceled";
    } else if (interrupted) {
        d.state = "failed";
    } else if (paused) {
        d.state = "paused";
    } else if (d.before_cb == null) {
        d.state = "pending";
    }

    const terminal = complete or canceled or interrupted;
    if (cb_opt != d.control_cb or terminal) {
        t.release(d.control_cb);
        d.control_cb = null;
        if (!terminal) {
            if (cb_opt) |cb| {
                t.addRef(cb);
                d.control_cb = cb;
            }
        }
    }
    tab.emitDownload(d);
    if (terminal) {
        _ = tab.downloads.remove(dl_id);
        t.release(d.before_cb);
        d.deinit(tab.a);
    }
}

fn cbOnBeforeContextMenu(self: *t.ContextMenuHandler, _: ?*t.Browser, _: ?*t.Frame, params_opt: ?*t.ContextMenuParams, model_opt: ?*t.MenuModelPrefix) callconv(.c) void {
    const params = params_opt orelse return;
    const model = model_opt orelse return;
    const mw: *MenuWrap = @fieldParentPtr("h", self);
    const tab = mw.backend.lookupTab(mw.tab_id) orelse return;
    const lib = mw.backend.lib orelse return;

    const x = if (params.get_xcoord) |f| f(params) else 0;
    const y = if (params.get_ycoord) |f| f(params) else 0;
    const link: []u8 = if (params.get_link_url) |f| lib.fromUserfreeAlloc(tab.a, f(params)) else (tab.a.dupe(u8, "") catch @as([]u8, &.{}));
    const sel: []u8 = if (params.get_selection_text) |f| lib.fromUserfreeAlloc(tab.a, f(params)) else (tab.a.dupe(u8, "") catch @as([]u8, &.{}));
    defer tab.a.free(sel);
    const editable = if (params.is_editable) |f| f(params) != 0 else false;
    var edit_flags: ?u32 = null;
    if (editable and params.base.size >= @sizeOf(t.ContextMenuParams)) {
        if (params.get_edit_state_flags) |f| edit_flags = f(params);
    }
    const is_image = if (params.get_media_type) |f| f(params) == 1 else false;
    const image: []u8 = if (is_image and params.get_source_url != null)
        lib.fromUserfreeAlloc(tab.a, params.get_source_url.?(params))
    else
        (tab.a.dupe(u8, "") catch @as([]u8, &.{}));

    if (model.clear) |clr| _ = clr(model);

    tab.next_dialog_id += 1;
    tab.context_menu.clear(tab.a);
    tab.context_menu = .{
        .id = tab.next_dialog_id,
        .x = x,
        .y = y,
        .link = link,
        .image = image,
        .edit = editable,
    };

    const sel_trunc = truncateUtf8(sel, 64 * 1024);
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(tab.a);
    var f = true;
    rb.beginObject(tab.a) catch return;
    rb.fieldString(tab.a, &f, "type", "context_menu") catch return;
    rb.fieldInt(tab.a, &f, "tab_id", tab.tab_id) catch return;
    rb.fieldKey(tab.a, &f, "context_menu") catch return;
    var mf = true;
    rb.beginObject(tab.a) catch return;
    rb.fieldInt(tab.a, &mf, "id", tab.context_menu.id) catch return;
    rb.fieldInt(tab.a, &mf, "x", x) catch return;
    rb.fieldInt(tab.a, &mf, "y", y) catch return;
    if (link.len > 0) rb.fieldString(tab.a, &mf, "link", link) catch return;
    if (image.len > 0) rb.fieldString(tab.a, &mf, "image", image) catch return;
    if (sel_trunc.len > 0) rb.fieldString(tab.a, &mf, "text", sel_trunc) catch return;
    if (editable) rb.fieldBool(tab.a, &mf, "edit", true) catch return;
    if (edit_flags) |ef| rb.fieldInt(tab.a, &mf, "edit_flags", ef) catch return;
    rb.endObject(tab.a) catch return;
    rb.endObject(tab.a) catch return;
    rb.appendByte(tab.a, '\n') catch return;
    mw.backend.hub.sendControl(rb.bytes());
}

fn cbOnFileDialog(
    self: *t.DialogHandler,
    _: ?*t.Browser,
    mode: c_int,
    _: ?*const t.StringUtf16,
    path_ptr: ?*const t.StringUtf16,
    filters_ptr: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
    cb_opt: ?*t.FileDialogCallback,
) callconv(.c) c_int {
    const cb = cb_opt orelse return 0;
    const fw: *FileDlgWrap = @fieldParentPtr("h", self);
    const tab = fw.backend.lookupTab(fw.tab_id) orelse return 0;
    const lib = fw.backend.lib orelse return 0;
    const modes = [_][]const u8{ "open", "multiple", "folder", "save" };
    if (mode < 0 or mode >= modes.len) return 0;
    const mode_str = modes[@intCast(mode)];

    t.addRef(cb);
    tab.next_dialog_id += 1;
    const id = tab.next_dialog_id;
    if (fw.backend.download_tabs.contains(tab.tab_id) or tab.file_picker.cb != null) {
        lib.completeFileDialog(cb, &.{});
        t.release(cb);
        return 1;
    }

    const raw_name = cef_lib.CefLib.fromCefStringAlloc(tab.a, path_ptr);
    defer tab.a.free(raw_name);
    const filters = lib.readStringListAlloc(tab.a, filters_ptr) catch &.{};
    defer {
        for (filters) |fi| tab.a.free(fi);
        if (filters.len > 0) tab.a.free(filters);
    }

    tab.file_picker = .{ .id = id, .cb = cb, .multiple = std.mem.eql(u8, mode_str, "multiple") };
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(tab.a);
    var f = true;
    rb.beginObject(tab.a) catch return 1;
    rb.fieldString(tab.a, &f, "type", "file_picker") catch return 1;
    rb.fieldInt(tab.a, &f, "tab_id", tab.tab_id) catch return 1;
    rb.fieldKey(tab.a, &f, "file_picker") catch return 1;
    var pf = true;
    rb.beginObject(tab.a) catch return 1;
    rb.fieldInt(tab.a, &pf, "id", id) catch return 1;
    rb.fieldString(tab.a, &pf, "mode", mode_str) catch return 1;
    if (raw_name.len > 0) rb.fieldString(tab.a, &pf, "name", std.fs.path.basename(raw_name)) catch return 1;
    if (filters.len > 0) {
        rb.fieldKey(tab.a, &pf, "accept") catch return 1;
        rb.beginArray(tab.a) catch return 1;
        for (filters, 0..) |fi, idx| {
            if (idx > 0) rb.appendByte(tab.a, ',') catch return 1;
            rb.appendQuoted(tab.a, fi) catch return 1;
        }
        rb.endArray(tab.a) catch return 1;
    }
    rb.endObject(tab.a) catch return 1;
    rb.endObject(tab.a) catch return 1;
    rb.appendByte(tab.a, '\n') catch return 1;
    fw.backend.hub.sendControl(rb.bytes());
    return 1;
}

// ---------------- Helpers ----------------

fn cefMods(bits: u8) u32 {
    var f: u32 = 0;
    if ((bits & wire.mod_shift) != 0) f |= t.event_flag_shift_down;
    if ((bits & wire.mod_ctrl) != 0) f |= t.event_flag_control_down;
    if ((bits & wire.mod_alt) != 0) f |= t.event_flag_alt_down;
    if ((bits & wire.mod_cmd) != 0) f |= t.event_flag_command_down;
    return f;
}

fn finiteF32(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0.0;
}

fn utf16OffsetForRune(text: []const u8, rune_idx: usize) u32 {
    if (rune_idx == 0) return 0;
    var units: u32 = 0;
    var i: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (i >= rune_idx) break;
        units += if (cp > 0xFFFF) 2 else 1;
        i += 1;
    }
    return units;
}

fn truncateUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var i = max_bytes;
    while (i > 0) : (i -= 1) {
        if ((text[i] & 0xC0) != 0x80) return text[0..i];
    }
    return "";
}

fn acceptLanguagesAlloc(a: Allocator, locale: []const u8) ![]u8 {
    if (locale.len == 0) return a.dupe(u8, "");
    if (std.mem.indexOfScalar(u8, locale, '-')) |dash| {
        return std.fmt.allocPrint(a, "{s},{s}", .{ locale, locale[0..dash] });
    }
    return a.dupe(u8, locale);
}
