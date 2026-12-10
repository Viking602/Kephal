const std = @import("std");
const ui = @import("mod.zig");

const Handle = opaque {};

const Callbacks = extern struct {
    ctx: *anyopaque,
    on_pointer_move: *const fn (*anyopaque, i32, i32) callconv(.c) void,
    on_pointer_button: *const fn (*anyopaque, i32, i32, u8, bool) callconv(.c) void,
    on_pointer_leave: *const fn (*anyopaque) callconv(.c) void,
    on_scroll: *const fn (*anyopaque, i32, i32, f32, f32) callconv(.c) void,
    on_key: *const fn (*anyopaque, u32, u8, bool, bool, bool, bool, bool, bool, bool) callconv(.c) void,
    on_text: *const fn (*anyopaque, [*]const u8, usize) callconv(.c) void,
    on_ime_composition: *const fn (*anyopaque, [*]const u8, usize, usize) callconv(.c) void,
    on_ime_commit: *const fn (*anyopaque, [*]const u8, usize) callconv(.c) void,
    on_ime_end: *const fn (*anyopaque) callconv(.c) void,
    on_resize: *const fn (*anyopaque, u32, u32) callconv(.c) void,
    on_dpi_change: *const fn (*anyopaque, u32) callconv(.c) void,
    on_focus_change: *const fn (*anyopaque, bool) callconv(.c) void,
    on_file_drop: *const fn (*anyopaque, [*]const [*:0]const u8, usize) callconv(.c) void,
    on_close_requested: *const fn (*anyopaque) callconv(.c) void,
    on_wake: *const fn (*anyopaque) callconv(.c) void,
    is_caption_point: *const fn (*anyopaque, f32, f32) callconv(.c) bool,
};

extern "c" fn kephal_macos_window_open(*const Callbacks, bool, *u32, *u32) ?*Handle;
extern "c" fn kephal_macos_window_close(?*Handle) void;
extern "c" fn kephal_macos_window_layer(?*const Handle) ?*anyopaque;
extern "c" fn kephal_macos_window_size(?*const Handle, *u32, *u32) void;
extern "c" fn kephal_macos_window_resize(?*Handle, u32, u32) void;
extern "c" fn kephal_macos_window_caption(?*Handle, u8) void;
extern "c" fn kephal_macos_window_drawable(?*const Handle) bool;
extern "c" fn kephal_macos_window_focused(?*const Handle) bool;
extern "c" fn kephal_macos_window_take_appearance_changed(?*Handle) bool;
extern "c" fn kephal_macos_window_is_minimized(?*const Handle) bool;
extern "c" fn kephal_macos_window_is_maximized(?*const Handle) bool;
extern "c" fn kephal_macos_window_is_fullscreen(?*const Handle) bool;
extern "c" fn kephal_macos_window_bounds(?*const Handle, *i32, *i32, *i32, *i32) bool;
extern "c" fn kephal_macos_window_set_position(?*Handle, i32, i32) void;
extern "c" fn kephal_macos_window_refresh_hz(?*const Handle) u32;
extern "c" fn kephal_macos_window_dpi(?*const Handle) u32;
extern "c" fn kephal_macos_window_set_cursor(?*Handle, u8) void;
extern "c" fn kephal_macos_window_set_ime_caret(?*Handle, i32, i32, i32) void;
extern "c" fn kephal_macos_window_post_wake(?*const Handle) void;
extern "c" fn kephal_macos_window_pump(?*Handle) void;
extern "c" fn kephal_macos_window_wait(?*Handle, i64) bool;
extern "c" fn kephal_macos_window_take_timer_fired(?*Handle) bool;
extern "c" fn kephal_macos_window_schedule_wake_ns(?*Handle, i64) void;
extern "c" fn kephal_macos_window_cancel_wake(?*Handle) void;
extern "c" fn kephal_macos_clipboard_write([*]const u8, usize) bool;
extern "c" fn kephal_macos_clipboard_read(*usize) ?[*]u8;
extern "c" fn kephal_macos_select_path(?*Handle, u8, *usize) ?[*]u8;
extern "c" fn kephal_macos_select_files(?*Handle, *usize) ?[*]u8;
extern "c" fn kephal_macos_open_url([*]const u8, usize) bool;
extern "c" fn kephal_macos_reveal_path([*]const u8, usize) bool;
extern "c" fn kephal_macos_open_path([*]const u8, usize) bool;
extern "c" fn kephal_macos_clipboard_read_image_png(*usize) ?[*]u8;
extern "c" fn kephal_macos_notify([*]const u8, usize, [*]const u8, usize, bool) bool;
extern "c" fn kephal_macos_system_dark() bool;
extern "c" fn kephal_macos_free(?*anyopaque) void;
extern "c" fn kephal_macos_now_ns() i64;
extern "c" fn kephal_macos_font_match([*]const u8, usize, u16, bool, [*]u8, usize, [*]u8, usize) bool;
extern "c" fn kephal_macos_font_fallback(u32, u16, bool, [*]const u8, usize, [*]u8, usize, [*]u8, usize) bool;
extern "c" fn kephal_macos_font_families(*usize) ?[*]u8;
extern "c" fn clock_gettime_nsec_np(c_int) u64;

pub fn now() i64 {
    return kephal_macos_now_ns();
}

pub fn tickMs() u64 {
    return @intCast(@max(0, @divTrunc(kephal_macos_now_ns(), 1_000_000)));
}

pub fn threadCpuNs() !u64 {
    // CLOCK_THREAD_CPUTIME_ID = 16 on macOS
    return clock_gettime_nsec_np(16);
}

pub fn sleepMs(ms: u32) void {
    var req = std.c.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&req, null);
}

pub fn currentPid() u32 {
    return @intCast(std.c.getpid());
}

pub fn systemPrefersDark() bool {
    return kephal_macos_system_dark();
}

pub fn matchFont(a: std.mem.Allocator, family: []const u8, weight: u16, italic: bool) ?ui.FontLookup {
    if (family.len == 0) return null;
    var path_buf: [2048]u8 = undefined;
    var ps_buf: [256]u8 = undefined;
    if (!kephal_macos_font_match(family.ptr, family.len, weight, italic, &path_buf, path_buf.len, &ps_buf, ps_buf.len)) return null;
    const path = a.dupeSentinel(u8, std.mem.sliceTo(&path_buf, 0), 0) catch return null;
    const ps = a.dupe(u8, std.mem.sliceTo(&ps_buf, 0)) catch {
        a.free(path);
        return null;
    };
    return .{ .path = path, .index = 0, .ps_name = ps };
}

pub fn fallbackFont(a: std.mem.Allocator, cp: u21, weight: u16, italic: bool, family: []const u8) ?ui.FontLookup {
    var path_buf: [2048]u8 = undefined;
    var ps_buf: [256]u8 = undefined;
    const ptr = if (family.len > 0) family.ptr else "".ptr;
    if (!kephal_macos_font_fallback(cp, weight, italic, ptr, family.len, &path_buf, path_buf.len, &ps_buf, ps_buf.len)) return null;
    const path = a.dupeSentinel(u8, std.mem.sliceTo(&path_buf, 0), 0) catch return null;
    const ps = a.dupe(u8, std.mem.sliceTo(&ps_buf, 0)) catch {
        a.free(path);
        return null;
    };
    return .{ .path = path, .index = 0, .ps_name = ps };
}

pub fn enumerateFontFamilies(a: std.mem.Allocator) ![]const []const u8 {
    var len: usize = 0;
    const raw = kephal_macos_font_families(&len) orelse return &.{};
    defer kephal_macos_free(raw);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |item| a.free(item);
        list.deinit(a);
    }
    var it = std.mem.splitScalar(u8, raw[0..len], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try list.append(a, try a.dupe(u8, line));
    }
    return try list.toOwnedSlice(a);
}

pub fn selectPath(a: std.mem.Allocator, window: ?*Window, kind: ui.PathKind) !?[]u8 {
    const code: u8 = switch (kind) {
        .file => 0,
        .directory => 1,
        .new_directory => 2,
    };
    var len: usize = 0;
    const raw = kephal_macos_select_path(if (window) |w| w.handle else null, code, &len) orelse return null;
    defer kephal_macos_free(raw);
    return try a.dupe(u8, raw[0..len]);
}

pub fn selectFiles(a: std.mem.Allocator, window: ?*Window) ![][]u8 {
    var len: usize = 0;
    const raw = kephal_macos_select_files(if (window) |w| w.handle else null, &len) orelse return &.{};
    defer kephal_macos_free(raw);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    var it = std.mem.splitScalar(u8, raw[0..len], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try out.append(a, try a.dupe(u8, line));
    }
    return try out.toOwnedSlice(a);
}

pub fn openUrl(_: std.mem.Allocator, url: []const u8) !void {
    if (!kephal_macos_open_url(url.ptr, url.len)) return error.OpenLinkFailed;
}

pub fn revealPath(_: std.mem.Allocator, path: []const u8) !void {
    if (!kephal_macos_reveal_path(path.ptr, path.len)) return error.OpenLinkFailed;
}

pub fn openPath(_: std.mem.Allocator, path: []const u8) !void {
    if (!kephal_macos_open_path(path.ptr, path.len)) return error.OpenLinkFailed;
}

pub fn clipboardReadImagePng(a: std.mem.Allocator, _: ?*Window) !?[]u8 {
    var len: usize = 0;
    const raw = kephal_macos_clipboard_read_image_png(&len) orelse return null;
    defer kephal_macos_free(raw);
    return try a.dupe(u8, raw[0..len]);
}

pub fn notify(_: std.mem.Allocator, title: []const u8, body: []const u8, mute_sound: bool) !void {
    const t_ptr = if (title.len > 0) title.ptr else "".ptr;
    const b_ptr = if (body.len > 0) body.ptr else "".ptr;
    if (!kephal_macos_notify(t_ptr, title.len, b_ptr, body.len, mute_sound)) return error.NotifyFailed;
}

pub const Window = struct {
    handle: ?*Handle = null,
    frequency: i64 = 1_000_000_000,
    refresh_hz: u32 = 60,
    frame_start: i64 = 0,
    dpi: u32 = 96,
    context: *anyopaque = undefined,
    handler: ui.Handler = undefined,
    title_height: i32 = 50,
    caption_buttons_width: i32 = 0,
    caption_exclusions: []const @import("core").geometry.Rect = &.{},
    modal: bool = false,
    caret: ?[3]i32 = null,
    cursor: ui.Cursor = .arrow,

    pub fn open(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool) !void {
        self.* = .{ .context = ctx, .handler = cb };
        const callbacks = Callbacks{
            .ctx = self,
            .on_pointer_move = onPointerMove,
            .on_pointer_button = onPointerButton,
            .on_pointer_leave = onPointerLeave,
            .on_scroll = onScroll,
            .on_key = onKey,
            .on_text = onText,
            .on_ime_composition = onImeComposition,
            .on_ime_commit = onImeCommit,
            .on_ime_end = onImeEnd,
            .on_resize = onResize,
            .on_dpi_change = onDpiChange,
            .on_focus_change = onFocusChange,
            .on_file_drop = onFileDrop,
            .on_close_requested = onCloseRequested,
            .on_wake = onWake,
            .is_caption_point = isCaptionPoint,
        };
        var dpi: u32 = 96;
        var hz: u32 = 60;
        self.handle = kephal_macos_window_open(&callbacks, smoke, &dpi, &hz) orelse return error.CreateWindow;
        self.dpi = dpi;
        self.refresh_hz = hz;
    }

    pub fn close(self: *Window) void {
        kephal_macos_window_close(self.handle);
        self.handle = null;
    }

    pub fn size(self: *const Window) ui.Size {
        var w: u32 = 0;
        var h: u32 = 0;
        kephal_macos_window_size(self.handle, &w, &h);
        return .{ .w = w, .h = h };
    }

    pub fn surface(self: *Window) @import("zui").Surface {
        const layer = kephal_macos_window_layer(self.handle).?;
        return .{ .display = layer, .window = layer };
    }

    pub fn resize(self: *Window, width: u32, height: u32) void {
        kephal_macos_window_resize(self.handle, width, height);
        self.dpi = kephal_macos_window_dpi(self.handle);
    }

    pub fn caption(self: *Window, action: ui.CaptionAction) void {
        const code: u8 = switch (action) {
            .minimize => 0,
            .maximize => 1,
            .close => 2,
        };
        kephal_macos_window_caption(self.handle, code);
    }

    pub fn titlebarInsets(self: *const Window) ui.TitlebarInsets {
        const fullscreen = kephal_macos_window_is_fullscreen(self.handle);
        return .{
            .left = if (fullscreen) 0 else 78,
            .right = 0,
            .native_window_controls = true,
        };
    }

    pub fn needsInitialPresent(_: *const Window) bool {
        return false;
    }
    pub fn drawable(self: *const Window) bool {
        return kephal_macos_window_drawable(self.handle);
    }
    pub fn focused(self: *const Window) bool {
        return kephal_macos_window_focused(self.handle);
    }
    pub fn takeAppearanceChanged(self: *Window) bool {
        return kephal_macos_window_take_appearance_changed(self.handle);
    }
    pub fn beginFrame(self: *Window, ts: i64) void {
        self.frame_start = ts;
    }
    pub fn isMinimized(self: *const Window) bool {
        return kephal_macos_window_is_minimized(self.handle);
    }

    pub fn isMaximized(self: *const Window) bool {
        return kephal_macos_window_is_maximized(self.handle);
    }

    pub fn bounds(self: *const Window) ?ui.Bounds {
        var x: i32 = 0;
        var y: i32 = 0;
        var w: i32 = 0;
        var h: i32 = 0;
        if (!kephal_macos_window_bounds(self.handle, &x, &y, &w, &h)) return null;
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    pub fn setPosition(self: *Window, x: i32, y: i32) void {
        kephal_macos_window_set_position(self.handle, x, y);
    }

    pub fn postWake(self: *const Window) void {
        kephal_macos_window_post_wake(self.handle);
    }

    pub fn scheduleWakeAfterMs(self: *Window, delay_ms: u32) void {
        kephal_macos_window_schedule_wake_ns(self.handle, @as(i64, delay_ms) * std.time.ns_per_ms);
    }

    pub fn scheduleFrameWake(self: *Window, delay_sec: f64) void {
        const clock = now();
        const start = if (self.frame_start == 0) clock else self.frame_start;
        kephal_macos_window_schedule_wake_ns(self.handle, @max(0, (start +| ui.wakeTicks(delay_sec, self.frequency)) - clock));
    }

    pub fn cancelWake(self: *Window) void {
        kephal_macos_window_cancel_wake(self.handle);
    }

    pub fn takeTimerFired(self: *Window) bool {
        return kephal_macos_window_take_timer_fired(self.handle);
    }

    pub fn pump(self: *Window) void {
        kephal_macos_window_pump(self.handle);
        self.refresh_hz = self.refreshRate();
    }

    pub fn wait(self: *Window, animate: bool) bool {
        return self.waitRate(animate, 0);
    }

    pub fn waitRate(self: *Window, animate: bool, max_hz: u32) bool {
        const due = self.frame_start + ui.framePeriod(self.frequency, self.refreshRate(), max_hz);
        return kephal_macos_window_wait(self.handle, if (animate) due else 0);
    }

    pub fn refreshRate(self: *const Window) u32 {
        return kephal_macos_window_refresh_hz(self.handle);
    }

    pub fn monitorRefreshRate(self: *const Window) u32 {
        return self.refreshRate();
    }

    pub fn setCursor(self: *Window, shape: ui.Cursor) void {
        if (self.cursor == shape) return;
        self.cursor = shape;
        kephal_macos_window_set_cursor(self.handle, @backingInt(shape));
    }

    pub fn setImeCaretRect(self: *Window, x: i32, y: i32, h: i32) void {
        const next = [3]i32{ x, y, h };
        if (self.caret) |last| if (std.meta.eql(last, next)) return;
        self.caret = next;
        kephal_macos_window_set_ime_caret(self.handle, x, y, h);
    }

    pub fn clipboardWrite(_: *Window, utf8: []const u8) !void {
        if (!kephal_macos_clipboard_write(utf8.ptr, utf8.len)) return error.Clipboard;
    }

    pub fn clipboardRead(_: *Window, allocator: std.mem.Allocator) ![]u8 {
        var len: usize = 0;
        const raw = kephal_macos_clipboard_read(&len) orelse return error.Clipboard;
        defer kephal_macos_free(raw);
        return allocator.dupe(u8, raw[0..len]);
    }

    fn send(self: *Window, event: ui.Event) void {
        self.handler(self.context, event);
    }

    fn fromCtx(ptr: *anyopaque) *Window {
        return @ptrCast(@alignCast(ptr));
    }

    fn onPointerMove(ptr: *anyopaque, x: i32, y: i32) callconv(.c) void {
        fromCtx(ptr).send(.{ .pointer_move = .{ .x = x, .y = y } });
    }
    fn onPointerButton(ptr: *anyopaque, x: i32, y: i32, btn: u8, down: bool) callconv(.c) void {
        const button: ui.Button = switch (btn) {
            0 => .left,
            1 => .right,
            2 => .middle,
            3 => .x1,
            else => .x2,
        };
        const p = ui.Pointer{ .at = .{ .x = x, .y = y }, .button = button };
        fromCtx(ptr).send(if (down) .{ .pointer_down = p } else .{ .pointer_up = p });
    }
    fn onPointerLeave(ptr: *anyopaque) callconv(.c) void {
        fromCtx(ptr).send(.pointer_leave);
    }
    fn onScroll(ptr: *anyopaque, x: i32, y: i32, dx: f32, dy: f32) callconv(.c) void {
        fromCtx(ptr).send(.{ .scroll = .{ .at = .{ .x = x, .y = y }, .dx = dx, .dy = dy } });
    }
    fn onKey(ptr: *anyopaque, code: u32, scan: u8, extended: bool, repeated: bool, shift: bool, ctrl: bool, alt: bool, super_mod: bool, down: bool) callconv(.c) void {
        const k = ui.Key{ .code = code, .scan = scan, .extended = extended, .repeated = repeated, .shift = shift, .ctrl = ctrl, .alt = alt, .super = super_mod };
        fromCtx(ptr).send(if (down) .{ .key_down = k } else .{ .key_up = k });
    }
    fn onText(ptr: *anyopaque, bytes: [*]const u8, len: usize) callconv(.c) void {
        fromCtx(ptr).send(.{ .text_input = bytes[0..len] });
    }
    fn onImeComposition(ptr: *anyopaque, bytes: [*]const u8, len: usize, caret: usize) callconv(.c) void {
        fromCtx(ptr).send(.{ .ime_composition = .{ .text = bytes[0..len], .caret = caret } });
    }
    fn onImeCommit(ptr: *anyopaque, bytes: [*]const u8, len: usize) callconv(.c) void {
        fromCtx(ptr).send(.{ .ime_commit = bytes[0..len] });
    }
    fn onImeEnd(ptr: *anyopaque) callconv(.c) void {
        fromCtx(ptr).send(.ime_end);
    }
    fn onResize(ptr: *anyopaque, w: u32, h: u32) callconv(.c) void {
        const self = fromCtx(ptr);
        self.dpi = kephal_macos_window_dpi(self.handle);
        self.refresh_hz = self.monitorRefreshRate();
        self.send(.{ .resize = .{ .w = w, .h = h } });
    }
    fn onDpiChange(ptr: *anyopaque, dpi: u32) callconv(.c) void {
        const self = fromCtx(ptr);
        self.dpi = dpi;
        self.send(.{ .dpi_change = dpi });
    }
    fn onFocusChange(ptr: *anyopaque, is_focused: bool) callconv(.c) void {
        fromCtx(ptr).send(.{ .focus_change = is_focused });
    }
    fn onFileDrop(ptr: *anyopaque, paths: [*]const [*:0]const u8, count: usize) callconv(.c) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const slices = arena.allocator().alloc([]const u8, count) catch return;
        for (slices, 0..) |*dst, i| dst.* = std.mem.span(paths[i]);
        fromCtx(ptr).send(.{ .file_drop = slices });
    }
    fn onCloseRequested(ptr: *anyopaque) callconv(.c) void {
        fromCtx(ptr).send(.close_requested);
    }
    fn onWake(ptr: *anyopaque) callconv(.c) void {
        fromCtx(ptr).send(.wake);
    }
    fn isCaptionPoint(ptr: *anyopaque, dip_x: f32, dip_y: f32) callconv(.c) bool {
        const self = fromCtx(ptr);
        if (self.modal) return false;
        if (dip_y < 0 or dip_y >= @as(f32, @floatFromInt(self.title_height))) return false;
        if (dip_x < self.titlebarInsets().left) return false;
        for (self.caption_exclusions) |r| {
            if (r.contains(.{ .x = dip_x, .y = dip_y })) return false;
        }
        return true;
    }
};
