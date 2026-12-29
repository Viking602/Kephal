//! Dynamic CEF 158 C-API loader (`dlopen` / `LoadLibraryExW`), UTF-16 string helpers,
//! global `cef_app_t` / `cef_browser_process_handler_t`, subprocess entry point,
//! and Win32 DevTools message pump.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const t = @import("cef_types.zig");
const platform = @import("platform.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag == .macos;

pub const PumpCallback = *const fn (ctx: *anyopaque, delay_ms: i64) void;

pub fn noopAddRef(_: *t.BaseRefCounted) callconv(.c) void {}
pub fn noopRelease(_: *t.BaseRefCounted) callconv(.c) c_int {
    return 0;
}
pub fn noopHasOneRef(_: *t.BaseRefCounted) callconv(.c) c_int {
    return 1;
}
pub fn noopHasAtLeastOneRef(_: *t.BaseRefCounted) callconv(.c) c_int {
    return 1;
}

pub fn initBase(b: *t.BaseRefCounted, size: usize) void {
    b.* = .{
        .size = size,
        .add_ref = noopAddRef,
        .release = noopRelease,
        .has_one_ref = noopHasOneRef,
        .has_at_least_one_ref = noopHasAtLeastOneRef,
    };
}

var g_lib: ?*CefLib = null;
var g_pump_cb: ?PumpCallback = null;
var g_pump_ctx: ?*anyopaque = null;
var g_bph: t.BrowserProcessHandler = .{};
var g_app: t.App = .{};
var g_app_ready: bool = false;

/// Proxy switches for the browser process, set by main before CEF starts.
pub var proxy_switches: []const []const u8 = &.{};

pub fn setPumpHandler(cb: ?PumpCallback, ctx: ?*anyopaque) void {
    g_pump_cb = cb;
    g_pump_ctx = ctx;
}

fn onScheduleMessagePumpWork(_: *t.BrowserProcessHandler, delay_ms: i64) callconv(.c) void {
    if (g_pump_cb) |cb| {
        if (g_pump_ctx) |ctx| cb(ctx, delay_ms);
    }
}

fn onGetBrowserProcessHandler(_: *t.App) callconv(.c) ?*t.BrowserProcessHandler {
    return &g_bph;
}

fn onBeforeCommandLineProcessing(_: *t.App, process_type: ?*const t.StringUtf16, cmd_opt: ?*t.CommandLine) callconv(.c) void {
    const cmd = cmd_opt orelse return;
    const lib = g_lib orelse return;

    const is_browser = process_type == null or process_type.?.length == 0;
    if (is_browser) {
        if (cmd.remove_switch) |rm| {
            const banned = [_][]const u8{
                "remote-debugging-port",
                "remote-debugging-pipe",
                "load-extension",
                "disable-web-security",
                "single-process",
                "allow-file-access-from-files",
                "ignore-certificate-errors",
                "component-updater",
                "enable-features",
            };
            for (banned) |sw| {
                var cs = lib.toCefString(sw);
                rm(cmd, &cs);
                lib.clearCefString(&cs);
            }
        }
    }

    // Application proxy switches from the daemon (--proxy-switch=...). They come
    // first, so a fixed default below cannot replace them.
    for (proxy_switches) |sw| {
        const body = if (std.mem.startsWith(u8, sw, "--")) sw[2..] else sw;
        if (std.mem.indexOfScalar(u8, body, '=')) |eq| {
            if (cmd.append_switch_with_value) |add_kv| {
                var k = lib.toCefString(body[0..eq]);
                var v = lib.toCefString(body[eq + 1 ..]);
                add_kv(cmd, &k, &v);
                lib.clearCefString(&k);
                lib.clearCefString(&v);
            }
        } else if (cmd.append_switch) |add| {
            var cs = lib.toCefString(body);
            add(cmd, &cs);
            lib.clearCefString(&cs);
        }
    }
    if (cmd.append_switch) |add| {
        const flags = [_][]const u8{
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
            // CPU OSR software Viz compositor delivers immediate BGRA frames on every paint/resize.
            "disable-gpu",
            "disable-gpu-compositing",
        };
        for (flags) |sw| {
            var cs = lib.toCefString(sw);
            add(cmd, &cs);
            lib.clearCefString(&cs);
        }
        if (is_macos) {
            var cs = lib.toCefString("use-mock-keychain");
            add(cmd, &cs);
            lib.clearCefString(&cs);
        }
    }

    if (cmd.append_switch_with_value) |add_kv| {
        const Kv = struct { k: []const u8, v: []const u8 };
        const kvs = [_]Kv{
            .{ .k = "component-updater", .v = "url-source=http://127.0.0.1:9/" },
            .{ .k = "autoplay-policy", .v = "no-user-gesture-required" },
            .{ .k = "force-webrtc-ip-handling-policy", .v = "disable_non_proxied_udp" },
            .{ .k = "renderer-process-limit", .v = "4" },
            .{ .k = "disable-features", .v = "MediaRouter,DialMediaRouteProvider,CastMediaRouteProvider,WebRtcHideLocalIpsWithMdns,ConnectionAllowlists,AutofillServerCommunication,NetworkTimeServiceQuerying,SafeBrowsingHashPrefixRealTimeLookups,Translate,OptimizationHints,OnDeviceModelService,StackSamplingProfiler,ThreadProfiler,HeapProfiling,EnableHangWatcher,SpareRendererForSitePerProcess,AudioServiceOutOfProcess" },
        };
        for (kvs) |kv| {
            var k = lib.toCefString(kv.k);
            var v = lib.toCefString(kv.v);
            add_kv(cmd, &k, &v);
            lib.clearCefString(&k);
            lib.clearCefString(&v);
        }
        if (builtin.os.tag == .linux) {
            var k = lib.toCefString("password-store");
            var v = lib.toCefString("basic");
            add_kv(cmd, &k, &v);
            lib.clearCefString(&k);
            lib.clearCefString(&v);
        }
    }
}

fn globalApp() *t.App {
    if (!g_app_ready) {
        initBase(&g_bph.base, @sizeOf(t.BrowserProcessHandler));
        g_bph.on_schedule_message_pump_work = onScheduleMessagePumpWork;

        initBase(&g_app.base, @sizeOf(t.App));
        g_app.on_before_command_line_processing = onBeforeCommandLineProcessing;
        g_app.get_browser_process_handler = onGetBrowserProcessHandler;
        g_app_ready = true;
    }
    return &g_app;
}

const DynLib = if (is_windows) struct {
    pub extern "kernel32" fn SetDllDirectoryW([*:0]const u16) callconv(.winapi) i32;
    pub extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    pub const WinMsg = extern struct {
        hwnd: ?*anyopaque = null,
        message: u32 = 0,
        wparam: usize = 0,
        lparam: usize = 0,
        time: u32 = 0,
        x: i32 = 0,
        y: i32 = 0,
        private: u32 = 0,
    };
    pub extern "user32" fn PeekMessageW(*WinMsg, ?*anyopaque, u32, u32, u32) callconv(.winapi) i32;
    pub extern "user32" fn TranslateMessage(*const WinMsg) callconv(.winapi) i32;
    pub extern "user32" fn DispatchMessageW(*const WinMsg) callconv(.winapi) isize;
} else struct {
    pub extern "c" fn dlopen([*:0]const u8, c_int) ?*anyopaque;
    pub extern "c" fn dlsym(*anyopaque, [*:0]const u8) ?*anyopaque;
    pub const rtld_flags: c_int = if (is_macos) (0x1 | 0x4) else 0x1; // RTLD_LAZY | RTLD_LOCAL
};

pub const InitOptions = struct {
    cef_dir: []const u8,
    profile_dir: []const u8,
    subprocess_path: []const u8 = "",
    no_sandbox: bool = true,
    language: []const u8 = "",
    accept_languages: []const u8 = "",
};

pub const CefLib = struct {
    a: Allocator,
    handle: *anyopaque,
    resolved_dir: []u8,

    api_hash: ?*const fn (c_int, c_int) callconv(.c) ?[*:0]const u8,
    execute_process: *const fn (*const t.MainArgs, ?*t.App, ?*anyopaque) callconv(.c) c_int,
    initialize: *const fn (*const t.MainArgs, *const t.Settings, ?*t.App, ?*anyopaque) callconv(.c) c_int,
    do_message_loop_work: *const fn () callconv(.c) void,
    shutdown: *const fn () callconv(.c) void,
    create_browser_sync: *const fn (*const t.WindowInfo, ?*t.Client, ?*const t.StringUtf16, *const t.BrowserSettings, ?*anyopaque, ?*anyopaque) callconv(.c) ?*t.Browser,
    create_request_context: ?*const fn (*const t.RequestContextSettings, ?*anyopaque) callconv(.c) ?*t.RequestContextSettingsApi,
    utf8_to_utf16: *const fn ([*]const u8, usize, *t.StringUtf16) callconv(.c) c_int,
    utf16_clear: *const fn (*t.StringUtf16) callconv(.c) void,
    userfree_utf16_free: ?*const fn (*t.StringUtf16) callconv(.c) void,
    string_list_alloc: ?*const fn () callconv(.c) ?*anyopaque,
    string_list_free: ?*const fn (*anyopaque) callconv(.c) void,
    string_list_size: ?*const fn (*anyopaque) callconv(.c) usize,
    string_list_value: ?*const fn (*anyopaque, usize, *t.StringUtf16) callconv(.c) c_int,
    string_list_append: ?*const fn (*anyopaque, *const t.StringUtf16) callconv(.c) void,

    fn symOpt(handle: *anyopaque, comptime T: type, name: [:0]const u8) ?T {
        const ptr = if (is_windows) DynLib.GetProcAddress(handle, name.ptr) else DynLib.dlsym(handle, name.ptr);
        const p = ptr orelse return null;
        return @ptrCast(@alignCast(p));
    }

    fn symReq(handle: *anyopaque, comptime T: type, name: [:0]const u8) !T {
        return symOpt(handle, T, name) orelse error.MissingCefSymbol;
    }

    pub fn load(a: Allocator, io: std.Io, cef_dir: []const u8) !*CefLib {
        if (g_lib) |existing| return existing;
        const opened = try openLibCef(a, io, cef_dir);
        errdefer a.free(opened.resolved_dir);

        const lib = try a.create(CefLib);
        errdefer a.destroy(lib);
        lib.* = .{
            .a = a,
            .handle = opened.handle,
            .resolved_dir = opened.resolved_dir,
            .api_hash = symOpt(opened.handle, *const fn (c_int, c_int) callconv(.c) ?[*:0]const u8, "cef_api_hash"),
            .execute_process = try symReq(opened.handle, *const fn (*const t.MainArgs, ?*t.App, ?*anyopaque) callconv(.c) c_int, "cef_execute_process"),
            .initialize = try symReq(opened.handle, *const fn (*const t.MainArgs, *const t.Settings, ?*t.App, ?*anyopaque) callconv(.c) c_int, "cef_initialize"),
            .do_message_loop_work = try symReq(opened.handle, *const fn () callconv(.c) void, "cef_do_message_loop_work"),
            .shutdown = try symReq(opened.handle, *const fn () callconv(.c) void, "cef_shutdown"),
            .create_browser_sync = try symReq(opened.handle, *const fn (*const t.WindowInfo, ?*t.Client, ?*const t.StringUtf16, *const t.BrowserSettings, ?*anyopaque, ?*anyopaque) callconv(.c) ?*t.Browser, "cef_browser_host_create_browser_sync"),
            .create_request_context = symOpt(opened.handle, *const fn (*const t.RequestContextSettings, ?*anyopaque) callconv(.c) ?*t.RequestContextSettingsApi, "cef_request_context_create_context"),
            .utf8_to_utf16 = try symReq(opened.handle, *const fn ([*]const u8, usize, *t.StringUtf16) callconv(.c) c_int, "cef_string_utf8_to_utf16"),
            .utf16_clear = try symReq(opened.handle, *const fn (*t.StringUtf16) callconv(.c) void, "cef_string_utf16_clear"),
            .userfree_utf16_free = symOpt(opened.handle, *const fn (*t.StringUtf16) callconv(.c) void, "cef_string_userfree_utf16_free"),
            .string_list_alloc = symOpt(opened.handle, *const fn () callconv(.c) ?*anyopaque, "cef_string_list_alloc"),
            .string_list_free = symOpt(opened.handle, *const fn (*anyopaque) callconv(.c) void, "cef_string_list_free"),
            .string_list_size = symOpt(opened.handle, *const fn (*anyopaque) callconv(.c) usize, "cef_string_list_size"),
            .string_list_value = symOpt(opened.handle, *const fn (*anyopaque, usize, *t.StringUtf16) callconv(.c) c_int, "cef_string_list_value"),
            .string_list_append = symOpt(opened.handle, *const fn (*anyopaque, *const t.StringUtf16) callconv(.c) void, "cef_string_list_append"),
        };

        // Pin CEF runtime ABI to 15800 before invoking any other CEF symbol.
        if (lib.api_hash) |hash_fn| {
            _ = hash_fn(t.api_version, 0);
        }
        g_lib = lib;
        return lib;
    }

    pub fn toCefString(self: *const CefLib, s: []const u8) t.StringUtf16 {
        var out: t.StringUtf16 = .{};
        if (s.len == 0) return out;
        _ = self.utf8_to_utf16(s.ptr, s.len, &out);
        return out;
    }

    pub fn clearCefString(self: *const CefLib, s: *t.StringUtf16) void {
        if (s.str != null) self.utf16_clear(s);
    }

    pub fn freeUserfree(self: *const CefLib, s: ?*t.StringUtf16) void {
        const ptr = s orelse return;
        if (self.userfree_utf16_free) |f| f(ptr);
    }

    pub fn fromCefStringAlloc(a: Allocator, s_opt: ?*const t.StringUtf16) []u8 {
        const s = s_opt orelse return a.dupe(u8, "") catch &.{};
        const raw_ptr = s.str orelse return a.dupe(u8, "") catch &.{};
        if (s.length == 0) return a.dupe(u8, "") catch &.{};
        return std.unicode.utf16LeToUtf8Alloc(a, raw_ptr[0..s.length]) catch (a.dupe(u8, "") catch &.{});
    }

    pub fn fromUserfreeAlloc(self: *const CefLib, a: Allocator, s_opt: ?*t.StringUtf16) []u8 {
        const s = s_opt orelse return a.dupe(u8, "") catch &.{};
        defer self.freeUserfree(s);
        return fromCefStringAlloc(a, s);
    }

    pub fn readStringListAlloc(self: *const CefLib, a: Allocator, list_opt: ?*anyopaque) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |it| a.free(it);
            out.deinit(a);
        }
        const list = list_opt orelse return out.toOwnedSlice(a);
        const size_fn = self.string_list_size orelse return out.toOwnedSlice(a);
        const val_fn = self.string_list_value orelse return out.toOwnedSlice(a);
        const n = @min(size_fn(list), 100);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            var s: t.StringUtf16 = .{};
            if (val_fn(list, i, &s) != 0) {
                try out.append(a, fromCefStringAlloc(a, &s));
            }
            self.clearCefString(&s);
        }
        return out.toOwnedSlice(a);
    }

    pub fn completeFileDialog(self: *const CefLib, cb: *t.FileDialogCallback, paths: []const []const u8) void {
        if (paths.len == 0) {
            if (cb.cancel) |c| c(cb);
            return;
        }
        const alloc_fn = self.string_list_alloc orelse {
            if (cb.cancel) |c| c(cb);
            return;
        };
        const free_fn = self.string_list_free orelse {
            if (cb.cancel) |c| c(cb);
            return;
        };
        const append_fn = self.string_list_append orelse {
            if (cb.cancel) |c| c(cb);
            return;
        };
        const list = alloc_fn() orelse {
            if (cb.cancel) |c| c(cb);
            return;
        };
        defer free_fn(list);
        for (paths) |p| {
            var cs = self.toCefString(p);
            append_fn(list, &cs);
            self.clearCefString(&cs);
        }
        if (cb.cont) |cont| cont(cb, list);
    }

    pub fn sitePermissionsJsonAlloc(self: *const CefLib, a: Allocator, host: *t.BrowserHost, origin: []const u8, reset: bool) ![]u8 {
        const get_rc = host.get_request_context orelse return a.dupe(u8, "{}");
        const rc = get_rc(host) orelse return a.dupe(u8, "{}");
        defer t.release(rc);
        if (rc.base.size < @sizeOf(t.RequestContextSettingsApi)) return a.dupe(u8, "{}");

        const Item = struct { name: []const u8, kind: c_int };
        const settings = [_]Item{
            .{ .name = "location", .kind = 4 },
            .{ .name = "notifications", .kind = 5 },
            .{ .name = "microphone", .kind = 8 },
            .{ .name = "camera", .kind = 9 },
            .{ .name = "clipboard-read", .kind = 51 },
        };

        var url_s = self.toCefString(origin);
        defer self.clearCefString(&url_s);

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var first = true;
        try rb.beginObject(a);
        for (settings) |item| {
            if (reset) {
                if (rc.set_content_setting) |set_fn| set_fn(rc, &url_s, &url_s, item.kind, 0);
                continue;
            }
            if (rc.get_content_setting) |get_fn| {
                const v = get_fn(rc, &url_s, &url_s, item.kind);
                if (v == 1) {
                    try rb.fieldBool(a, &first, item.name, true);
                } else if (v == 2) {
                    try rb.fieldBool(a, &first, item.name, false);
                }
            }
        }
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn doMessageLoopWork(self: *const CefLib) void {
        if (is_windows) {
            var msg: DynLib.WinMsg = .{};
            var i: usize = 0;
            while (i < 64) : (i += 1) {
                if (DynLib.PeekMessageW(&msg, null, 0, 0, 1) == 0) break;
                _ = DynLib.TranslateMessage(&msg);
                _ = DynLib.DispatchMessageW(&msg);
            }
        }
        self.do_message_loop_work();
    }

    pub fn shutdownCef(self: *const CefLib) void {
        self.shutdown();
    }

    pub fn createPrivateRequestContext(self: *const CefLib) ?*t.RequestContextSettingsApi {
        const create_fn = self.create_request_context orelse return null;
        var rcs: t.RequestContextSettings = .{};
        rcs.size = @sizeOf(t.RequestContextSettings);
        rcs.persist_session_cookies = 0;
        return create_fn(&rcs, null);
    }

    pub fn createBrowserSync(
        self: *const CefLib,
        client: *t.Client,
        url: []const u8,
        fps: i32,
        req_ctx: ?*anyopaque,
    ) ?*t.Browser {
        const winfo = t.windowlessInfo();
        var bs: t.BrowserSettings = .{};
        bs.size = @sizeOf(t.BrowserSettings);
        bs.windowless_frame_rate = if (fps < 1) 1 else fps;
        bs.background_color = 0xFFFFFFFF;

        var url_s = self.toCefString(url);
        defer self.clearCefString(&url_s);

        t.addRef(req_ctx);
        return self.create_browser_sync(&winfo, client, &url_s, &bs, null, req_ctx);
    }
};

fn statFileExists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind != .directory;
}

fn statDirExists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn libraryCandidatesAlloc(a: Allocator, cef_dir: []const u8) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |it| a.free(it);
        list.deinit(a);
    }
    if (is_macos) {
        const fw_rel = "Chromium Embedded Framework.framework/Chromium Embedded Framework";
        if (cef_dir.len == 0) {
            try list.append(a, try std.fs.path.join(a, &.{ "..", "Frameworks", fw_rel }));
            try list.append(a, try a.dupe(u8, fw_rel));
        } else {
            try list.append(a, try std.fs.path.join(a, &.{ cef_dir, fw_rel }));
            try list.append(a, try std.fs.path.join(a, &.{ cef_dir, "Release", fw_rel }));
            try list.append(a, try std.fs.path.join(a, &.{ cef_dir, "Chromium Embedded Framework" }));
        }
    } else if (is_windows) {
        if (cef_dir.len == 0) {
            try list.append(a, try a.dupe(u8, "libcef.dll"));
        } else {
            try list.append(a, try std.fs.path.join(a, &.{ cef_dir, "libcef.dll" }));
            try list.append(a, try std.fs.path.join(a, &.{ cef_dir, "Release", "libcef.dll" }));
        }
    } else {
        if (cef_dir.len == 0) {
            try list.append(a, try a.dupe(u8, "libcef.so"));
        } else {
            try list.append(a, try std.fs.path.join(a, &.{ cef_dir, "libcef.so" }));
            try list.append(a, try std.fs.path.join(a, &.{ cef_dir, "Release", "libcef.so" }));
        }
    }
    return list.toOwnedSlice(a);
}

pub fn hasLibrary(a: Allocator, io: std.Io, cef_dir: []const u8) bool {
    if (cef_dir.len == 0) return false;
    const cands = libraryCandidatesAlloc(a, cef_dir) catch return false;
    defer {
        for (cands) |c| a.free(c);
        a.free(cands);
    }
    for (cands) |cand| {
        if (statFileExists(io, cand)) return true;
    }
    return false;
}

pub fn resolveCefDirAlloc(a: Allocator, io: std.Io) ![]u8 {
    if (platform.getEnvVarAlloc(a, "CEF_PATH")) |env_dir| {
        defer a.free(env_dir);
        const trimmed = std.mem.trim(u8, env_dir, " \t\r\n");
        if (trimmed.len > 0) return a.dupe(u8, trimmed);
    }
    if (std.process.executablePathAlloc(io, a)) |exe| {
        defer a.free(exe);
        const dir = std.fs.path.dirname(exe) orelse ".";
        const rels = if (is_macos) [_][]const []const u8{
            &.{dir},
            &.{ dir, "Kephal Browser Engine" },
            &.{ dir, "browser-engine" },
            &.{ dir, "cef" },
            &.{ dir, "Release" },
            &.{ dir, "..", "Helpers", "Kephal Browser Engine.app", "Contents", "Frameworks" },
            &.{ dir, "..", "Frameworks" },
            &.{ dir, "..", "..", ".." },
        } else [_][]const []const u8{
            &.{dir},
            &.{ dir, "Kephal Browser Engine" },
            &.{ dir, "browser-engine" },
            &.{ dir, "cef" },
            &.{ dir, "Release" },
        };
        for (rels) |parts| {
            const cand = std.fs.path.resolveAlloc(a, parts) catch continue;
            if (hasLibrary(a, io, cand)) return cand;
            a.free(cand);
        }
        return a.dupe(u8, dir);
    } else |_| {}
    return a.dupe(u8, ".");
}

fn openLibCef(a: Allocator, io: std.Io, cef_dir: []const u8) !struct { handle: *anyopaque, resolved_dir: []u8 } {
    const cands = try libraryCandidatesAlloc(a, cef_dir);
    defer {
        for (cands) |c| a.free(c);
        a.free(cands);
    }
    for (cands) |cand| {
        const is_bare = std.mem.eql(u8, cand, "libcef.dll") or std.mem.eql(u8, cand, "libcef.so");
        if (!is_bare and !statFileExists(io, cand)) continue;

        const dir = std.fs.path.dirname(cand) orelse ".";
        if (is_windows) {
            if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
                const wdir = std.unicode.utf8ToUtf16LeAllocZ(a, dir) catch null;
                if (wdir) |wd| {
                    defer a.free(wd);
                    _ = DynLib.SetDllDirectoryW(wd.ptr);
                }
            }
            const wcand = try std.unicode.utf8ToUtf16LeAllocZ(a, cand);
            defer a.free(wcand);
            const h = DynLib.LoadLibraryExW(wcand.ptr, null, 0x00000008) orelse DynLib.LoadLibraryW(wcand.ptr);
            if (h) |handle| return .{ .handle = handle, .resolved_dir = try a.dupe(u8, dir) };
        } else {
            const z = try a.dupeSentinel(u8, cand, 0);
            defer a.free(z);
            if (DynLib.dlopen(z.ptr, DynLib.rtld_flags)) |handle| {
                return .{ .handle = handle, .resolved_dir = try a.dupe(u8, dir) };
            }
        }
    }
    return error.CefLibraryNotFound;
}

fn buildMainArgs(a: Allocator, args: []const []const u8) !struct {
    main_args: t.MainArgs,
    ptrs: []?[*:0]u8,
    strs: [][:0]u8,
    fn deinit(self: *@This(), alloc: Allocator) void {
        for (self.strs) |s| alloc.free(s);
        alloc.free(self.strs);
        alloc.free(self.ptrs);
    }
} {
    if (is_windows) {
        return .{
            .main_args = .{ .instance = DynLib.GetModuleHandleW(null) },
            .ptrs = &.{},
            .strs = &.{},
        };
    }
    const use_args: []const []const u8 = if (args.len > 0) args else &.{"kephal-browser-engine"};
    const strs = try a.alloc([:0]u8, use_args.len);
    errdefer a.free(strs);
    const ptrs = try a.alloc(?[*:0]u8, use_args.len + 1);
    errdefer a.free(ptrs);
    for (use_args, 0..) |arg, idx| {
        strs[idx] = try a.dupeSentinel(u8, arg, 0);
        ptrs[idx] = strs[idx].ptr;
    }
    ptrs[use_args.len] = null;
    return .{
        .main_args = .{ .argc = @intCast(use_args.len), .argv = ptrs.ptr },
        .ptrs = ptrs,
        .strs = strs,
    };
}

/// If spawned by CEF as a renderer/GPU/utility child process (`--type=...`),
/// execute `cef_execute_process` and return the child exit code.
pub fn maybeExecuteSubprocess(a: Allocator, io: std.Io, args: []const []const u8) ?u8 {
    var has_type = false;
    if (args.len > 1) {
        for (args[1..]) |arg| {
            if (std.mem.startsWith(u8, arg, "--type=")) {
                has_type = true;
                break;
            }
        }
    }
    if (!has_type) return null;
    return executeSubprocess(a, io, args);
}

// Chromium launches the signature clone cleanup helper without CEF's bundle
// switches. The outermost bundle is Kephal.app, but the framework and resources
// belong to the nested browser engine. Preserve explicit paths and all other roles.
fn cleanupArgs(arena: Allocator, exe: []const u8, args: []const []const u8) ![]const []const u8 {
    var cleanup = false;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--main-bundle-path=")) return args;
        if (std.mem.eql(u8, arg, "--type=code-sign-clone-cleanup")) cleanup = true;
    }
    if (!cleanup) return args;
    const index = std.mem.lastIndexOf(u8, exe, ".app/Contents/Frameworks/") orelse return args;
    const extended = try arena.alloc([]const u8, args.len + 1);
    @memcpy(extended[0..args.len], args);
    extended[args.len] = try std.fmt.allocPrint(arena, "--main-bundle-path={s}", .{exe[0 .. index + ".app".len]});
    return extended;
}

test "nested macOS cleanup helper uses the engine bundle without overriding CEF switches" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const engine = "/Applications/Kephal.app/Contents/Helpers/Kephal Browser Engine.app";
    const exe = engine ++ "/Contents/Frameworks/Helper.app/Contents/MacOS/Helper";
    const args = &.{ exe, "--type=code-sign-clone-cleanup", "--suffix=some-suffix" };
    const fixed = try cleanupArgs(a, exe, args);
    try testing.expectEqual(4, fixed.len);
    try testing.expectEqualStrings("--main-bundle-path=" ++ engine, fixed[3]);
    try testing.expectEqual(4, (try cleanupArgs(a, exe, fixed)).len);
    try testing.expectEqual(3, (try cleanupArgs(a, "/tmp/helper", args)).len);
    try testing.expectEqual(2, (try cleanupArgs(a, exe, &.{ exe, "--type=renderer" })).len);
}

pub fn executeSubprocess(a: Allocator, io: std.Io, args: []const []const u8) u8 {
    const cef_dir = resolveCefDirAlloc(a, io) catch return 1;
    defer a.free(cef_dir);
    const lib = CefLib.load(a, io, cef_dir) catch return 1;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const child_args = if (is_macos) blk: {
        const exe = std.process.executablePathAlloc(io, arena.allocator()) catch break :blk args;
        break :blk cleanupArgs(arena.allocator(), exe, args) catch return 1;
    } else args;
    var ma = buildMainArgs(a, child_args) catch return 1;
    defer ma.deinit(a);
    const code = lib.execute_process(&ma.main_args, globalApp(), null);
    if (code >= 0) return @intCast(@min(code, 255));
    return 0;
}

fn resolvePlatformResourceDirs(a: Allocator, io: std.Io, cef_dir: []const u8) struct { res: ?[]u8, loc: ?[]u8 } {
    if (is_macos or cef_dir.len == 0) return .{ .res = null, .loc = null };
    const parent = std.fs.path.dirname(cef_dir) orelse cef_dir;
    const cands = [_][]const []const u8{
        &.{cef_dir},
        &.{ parent, "Resources" },
        &.{ cef_dir, "Resources" },
    };
    for (cands) |parts| {
        const d = std.fs.path.resolveAlloc(a, parts) catch continue;
        const pak = std.fs.path.join(a, &.{ d, "resources.pak" }) catch {
            a.free(d);
            continue;
        };
        const has_pak = statFileExists(io, pak);
        a.free(pak);
        if (!has_pak) {
            a.free(d);
            continue;
        }
        const loc = std.fs.path.join(a, &.{ d, "locales" }) catch null;
        if (loc) |ld| {
            if (statDirExists(io, ld)) return .{ .res = d, .loc = ld };
            a.free(ld);
        }
        return .{ .res = d, .loc = null };
    }
    return .{ .res = null, .loc = null };
}

pub fn initialize(a: Allocator, io: std.Io, args: []const []const u8, opts: InitOptions) !*CefLib {
    const lib = try CefLib.load(a, io, opts.cef_dir);
    if (lib.resolved_dir.len > 0) {
        platform.setEnvVar(a, "CEF_PATH", lib.resolved_dir);
    }

    std.Io.Dir.cwd().createDirPath(io, opts.profile_dir) catch {};
    const cache_dir = try std.fs.path.join(a, &.{ opts.profile_dir, "cache" });
    defer a.free(cache_dir);
    std.Io.Dir.cwd().createDirPath(io, cache_dir) catch {};
    const log_file = try std.fs.path.join(a, &.{ opts.profile_dir, "cef-debug.log" });
    defer a.free(log_file);

    const prog_only: []const []const u8 = if (args.len > 0) args[0..1] else &.{"kephal-browser-engine"};
    var ma = try buildMainArgs(a, prog_only);
    defer ma.deinit(a);

    var settings: t.Settings = .{};
    settings.size = @sizeOf(t.Settings);
    settings.no_sandbox = if (opts.no_sandbox) 1 else 0;
    settings.external_message_pump = 1;
    settings.windowless_rendering_enabled = 1;
    settings.persist_session_cookies = 1;
    settings.log_severity = t.log_severity_warning;

    var root_s = lib.toCefString(opts.profile_dir);
    defer lib.clearCefString(&root_s);
    var cache_s = lib.toCefString(cache_dir);
    defer lib.clearCefString(&cache_s);
    var log_s = lib.toCefString(log_file);
    defer lib.clearCefString(&log_s);
    settings.root_cache_path = root_s;
    settings.cache_path = cache_s;
    settings.log_file = log_s;

    var locale_s: t.StringUtf16 = .{};
    defer lib.clearCefString(&locale_s);
    var accept_s: t.StringUtf16 = .{};
    defer lib.clearCefString(&accept_s);
    if (opts.language.len > 0) {
        locale_s = lib.toCefString(opts.language);
        accept_s = lib.toCefString(opts.accept_languages);
        settings.locale = locale_s;
        settings.accept_language_list = accept_s;
    }

    var sub_s: t.StringUtf16 = .{};
    defer lib.clearCefString(&sub_s);
    if (opts.subprocess_path.len > 0) {
        sub_s = lib.toCefString(opts.subprocess_path);
        settings.browser_subprocess_path = sub_s;
    }

    var fw_s: t.StringUtf16 = .{};
    defer lib.clearCefString(&fw_s);
    var mb_s: t.StringUtf16 = .{};
    defer lib.clearCefString(&mb_s);
    if (is_macos) {
        if (std.mem.endsWith(u8, lib.resolved_dir, ".framework")) {
            fw_s = lib.toCefString(lib.resolved_dir);
            settings.framework_dir_path = fw_s;
        }
        if (std.process.executablePathAlloc(io, a)) |exe| {
            defer a.free(exe);
            if (std.fs.path.dirname(exe)) |macos_dir| {
                if (std.fs.path.dirname(macos_dir)) |contents_dir| {
                    if (std.mem.eql(u8, std.fs.path.basename(contents_dir), "Contents")) {
                        if (std.fs.path.dirname(contents_dir)) |app_bundle| {
                            if (std.mem.endsWith(u8, app_bundle, ".app")) {
                                mb_s = lib.toCefString(app_bundle);
                                settings.main_bundle_path = mb_s;
                            }
                        }
                    }
                }
            }
        } else |_| {}
    }

    var res_s: t.StringUtf16 = .{};
    defer lib.clearCefString(&res_s);
    var loc_s: t.StringUtf16 = .{};
    defer lib.clearCefString(&loc_s);
    const rdirs = resolvePlatformResourceDirs(a, io, lib.resolved_dir);
    defer if (rdirs.res) |d| a.free(d);
    defer if (rdirs.loc) |d| a.free(d);
    if (rdirs.res) |d| {
        res_s = lib.toCefString(d);
        settings.resources_dir_path = res_s;
        if (rdirs.loc) |ld| {
            loc_s = lib.toCefString(ld);
            settings.locales_dir_path = loc_s;
        }
    }

    const ok = lib.initialize(&ma.main_args, &settings, globalApp(), null);
    if (ok == 0) return error.CefInitializeFailed;
    return lib;
}

pub fn resolveSubprocessPathAlloc(a: Allocator, io: std.Io, cef_dir: []const u8) ![]u8 {
    if (platform.getEnvVarAlloc(a, "KEPHAL_CEF_SUBPROCESS")) |env_p| {
        defer a.free(env_p);
        const trimmed = std.mem.trim(u8, env_p, " \t\r\n");
        if (trimmed.len > 0) return a.dupe(u8, trimmed);
    }
    if (is_macos) {
        const helper_rel = "Kephal Browser Engine Helper.app/Contents/MacOS/Kephal Browser Engine Helper";
        var dirs: std.ArrayList([]u8) = .empty;
        defer {
            for (dirs.items) |d| a.free(d);
            dirs.deinit(a);
        }
        if (std.process.executablePathAlloc(io, a)) |exe| {
            defer a.free(exe);
            if (std.fs.path.dirname(exe)) |dir| {
                if (std.fs.path.resolveAlloc(a, &.{ dir, "..", "Frameworks" })) |fw| {
                    dirs.append(a, fw) catch a.free(fw);
                } else |_| {}
            }
        } else |_| {}
        if (cef_dir.len > 0) {
            dirs.append(a, try a.dupe(u8, cef_dir)) catch {};
            if (std.fs.path.dirname(cef_dir)) |parent| {
                dirs.append(a, try a.dupe(u8, parent)) catch {};
            }
        }
        for (dirs.items) |d| {
            const cand = std.fs.path.resolveAlloc(a, &.{ d, helper_rel }) catch continue;
            if (statFileExists(io, cand)) return cand;
            a.free(cand);
        }
        return a.dupe(u8, "");
    }
    if (std.process.executablePathAlloc(io, a)) |exe| {
        return exe;
    } else |_| {}
    return a.dupe(u8, "");
}
