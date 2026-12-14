//! Unified cross-platform host & windowing contract.
//! All OS-specific headers, Win32/AppKit/Wayland/Fontconfig APIs stay strictly
//! behind this module so views, ui, app, and desktop remain platform-agnostic.
const std = @import("std");
const builtin = @import("builtin");
pub const directwrite = if (builtin.os.tag == .windows) @import("directwrite.zig") else void;
pub const process_metrics = @import("process_metrics.zig");

pub const Point = struct { x: i32, y: i32 };
pub const Size = struct { w: u32, h: u32 };
pub const Button = enum { left, right, middle, x1, x2 };
pub const Pointer = struct { at: Point, button: Button };
pub const Cursor = enum { arrow, hand, ibeam, resize_ns, resize_ew, resize_nwse, resize_nesw };
pub const CaptionAction = enum { minimize, maximize, close };
pub const Bounds = struct { x: i32, y: i32, w: i32, h: i32 };
pub const InitialWindow = struct {
    width: ?u32 = null,
    height: ?u32 = null,
    x: ?i32 = null,
    y: ?i32 = null,
    dpi: ?u32 = null,
    maximized: bool = false,
    defer_show: bool = false,
    dark: ?bool = null,
};
pub const PathKind = enum { file, directory, new_directory };
pub const TitlebarInsets = struct {
    left: f32 = 0,
    right: f32 = 0,
    native_window_controls: bool = false,
};
pub const FontLookup = struct {
    path: [:0]u8,
    index: c_long = 0,
    ps_name: []u8 = &.{},

    pub fn deinit(self: FontLookup, a: std.mem.Allocator) void {
        a.free(self.path);
        if (self.ps_name.len > 0) a.free(self.ps_name);
    }
};
pub const Key = struct {
    code: u32,
    scan: u8,
    extended: bool,
    repeated: bool,
    shift: bool,
    ctrl: bool,
    alt: bool,
    super: bool = false,

    /// Primary shortcut modifier: Cmd (`super`) or Ctrl on macOS, Ctrl on Windows/Linux.
    pub fn primary(self: Key) bool {
        return if (builtin.os.tag == .macos) self.super or self.ctrl else self.ctrl;
    }
};
// Text and dropped paths are UTF-8 borrowed for the duration of the callback.
// All editing indices, including the IME caret, are UTF-8 byte offsets.
pub const Event = union(enum) {
    pointer_move: Point,
    pointer_down: Pointer,
    pointer_up: Pointer,
    pointer_leave,
    scroll: struct { at: Point, dx: f32, dy: f32, precise: bool = false, ended: bool = false },
    key_down: Key,
    key_up: Key,
    text_input: []const u8,
    ime_composition: struct { text: []const u8, caret: usize, hide_caret: bool = false },
    ime_commit: []const u8,
    ime_end,
    resize: Size,
    move,
    dpi_change: u32,
    focus_change: bool,
    file_drop: []const []const u8,
    close_requested,
    wake,
};
pub const Handler = *const fn (*anyopaque, Event) void;

const impl = switch (builtin.os.tag) {
    .windows => @import("win32.zig"),
    .macos => @import("macos.zig"),
    .linux => @import("linux.zig"),
    else => @import("stub.zig"),
};

/// refreshRate reports the live display cadence (at least 1 Hz). drawable and
/// focused describe whether the host can present and advance foreground motion.
/// needsInitialPresent permits the first buffer on platforms that require one to map.
/// beginFrame records a monotonic timestamp in window.frequency ticks per second.
/// scheduleFrameWake coalesces one-shot delays relative to that frame's start
/// to the earliest deadline. cancelWake clears it. takeAppearanceChanged consumes
/// the native appearance notification. After waitRate, pump dispatches events and
/// takeTimerFired consumes a widget wake. waitRate returns true when a frame is
/// due. Idle waits have no frame deadline. A zero active rate selects native Hz.
pub const Window = impl.Window;

/// The focused, writable editor and its caret in window pixels. No document
/// text crosses this boundary, including for password or terminal input.
pub const ImeTarget = struct {
    id: u64,
    caret: Bounds,
    password: bool = false,
    multiline: bool = false,
};

pub fn updateIme(window: *Window, target: ?ImeTarget) void {
    if (builtin.os.tag == .linux) {
        window.setImeTarget(target);
    } else if (target) |t| {
        window.setImeCaretRect(t.caret.x, t.caret.y, t.caret.h);
    }
}

/// Global ceiling on interactive and animation frame pacing across all displays.
pub const max_frame_hz: u32 = 240;
/// Ceiling for wheel / trackpad scroll inertia (120 Hz keeps motion silky while halving DWM overhead).
pub const scroll_frame_hz: u32 = 120;
/// Ceiling for continuous ambient / streaming animations (stream pacer, shimmer, spinners).
pub const ambient_frame_hz: u32 = 45;

pub fn framePeriod(frequency: i64, refresh_hz: u32, max_hz: u32) i64 {
    const native = @max(1, refresh_hz);
    const hz = if (max_hz == 0) native else @min(native, max_hz);
    return @import("core").motion.frameInterval(frequency, hz).?;
}

pub fn wakeTicks(seconds: f64, frequency: i64) i64 {
    return @max(1, std.math.lossyCast(i64, @ceil(seconds * @as(f64, @floatFromInt(frequency)))));
}

pub const ThreadInit = if (builtin.os.tag == .windows) impl.ThreadInit else struct {
    pub fn init() @This() {
        return .{};
    }
    pub fn deinit(_: *@This()) void {}
};

pub const ProcessWaiter = if (builtin.os.tag == .windows) impl.ProcessWaiter else struct {
    pid: u32 = 0,
    pub fn open(pid: u32) @This() {
        return .{ .pid = pid };
    }
    pub fn wait(self: *@This(), timeout_ms: u32) void {
        if (self.pid == 0) return;
        const deadline = tickMs() + timeout_ms;
        while (tickMs() < deadline) {
            if (std.c.kill(@intCast(self.pid), @fromBackingInt(@intCast(0))) != 0) return;
            sleepMs(25);
        }
    }
    pub fn close(_: *@This()) void {}
};

pub fn initThread() ThreadInit {
    return ThreadInit.init();
}

pub fn now() i64 {
    return impl.now();
}

pub fn tickMs() u64 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.tickMs(),
        else => 0,
    };
}

pub fn threadCpuNs() !u64 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.threadCpuNs(),
        else => 0,
    };
}

pub fn sleepMs(ms: u32) void {
    switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.sleepMs(ms),
        else => {},
    }
}

pub fn currentPid() u32 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.currentPid(),
        else => 0,
    };
}

/// Ask the system C allocator to return unused dirty pages to the OS after
/// releasing caches or entering an idle/background state.
pub fn reclaimAllocatorMemory() void {
    if (builtin.os.tag == .macos) impl.reclaimAllocatorMemory();
}

pub fn systemPrefersDark() bool {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.systemPrefersDark(),
        else => false,
    };
}

pub fn selectPath(a: std.mem.Allocator, window: ?*Window, kind: PathKind) !?[]u8 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.selectPath(a, window, kind),
        else => error.UnsupportedPlatform,
    };
}

pub fn selectFiles(a: std.mem.Allocator, window: ?*Window) ![][]u8 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.selectFiles(a, window),
        else => &.{},
    };
}

pub fn openUrl(a: std.mem.Allocator, url: []const u8) !void {
    if (!std.ascii.startsWithIgnoreCase(url, "https://") and !std.ascii.startsWithIgnoreCase(url, "http://"))
        return error.UnsupportedLink;
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.openUrl(a, url),
        else => error.UnsupportedPlatform,
    };
}

pub fn openPath(a: std.mem.Allocator, path: []const u8) !void {
    if (path.len == 0) return error.UnsupportedLink;
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.openPath(a, path),
        else => error.UnsupportedPlatform,
    };
}

pub fn revealPath(a: std.mem.Allocator, path: []const u8) !void {
    if (path.len == 0) return error.UnsupportedLink;
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.revealPath(a, path),
        else => error.UnsupportedPlatform,
    };
}

pub fn clipboardHasImage(a: std.mem.Allocator, window: ?*Window) bool {
    return switch (builtin.os.tag) {
        .windows => impl.clipboardHasImage(window),
        .macos, .linux => blk: {
            if (impl.clipboardReadImagePng(a, window) catch null) |png| {
                a.free(png);
                break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

pub fn clipboardReadImagePng(a: std.mem.Allocator, window: ?*Window) !?[]u8 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.clipboardReadImagePng(a, window),
        else => null,
    };
}

pub const NotifyUrgency = enum(u8) {
    normal = 0,
    critical = 1,
};

pub const NotifyOutcome = enum(u8) {
    ok = 0,
    denied = 1,
    unavailable = 2,
};

pub const NotifySpec = struct {
    id: []const u8 = "",
    title: []const u8,
    subtitle: []const u8 = "",
    body: []const u8,
    group: []const u8 = "",
    action_label: []const u8 = "",
    urgency: NotifyUrgency = .normal,
    silent: bool = false,
};

pub const NotifyOutcomeFn = *const fn (?*anyopaque, u64, NotifyOutcome) void;
pub const NotifyClickFn = *const fn (?*anyopaque, []const u8) void;

pub fn setNotificationHandlers(window: ?*Window, ctx: ?*anyopaque, on_outcome: ?NotifyOutcomeFn, on_click: ?NotifyClickFn) void {
    switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.setNotificationHandlers(window, ctx, on_outcome, on_click),
        else => {},
    }
}

pub fn notifyAsync(a: std.mem.Allocator, spec: NotifySpec, tag: u64) void {
    switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.notifyAsync(a, spec, tag),
        else => {},
    }
}

pub fn notify(a: std.mem.Allocator, title: []const u8, body: []const u8, mute_sound: bool) !void {
    notifyAsync(a, .{ .title = title, .body = body, .silent = mute_sound }, 0);
}

pub fn windowsDirectory(a: std.mem.Allocator) ?[]u8 {
    return if (builtin.os.tag == .windows) impl.windowsDirectory(a) else null;
}

pub fn matchFont(a: std.mem.Allocator, family: []const u8, weight: u16, italic: bool) ?FontLookup {
    return switch (builtin.os.tag) {
        .macos, .linux => impl.matchFont(a, family, weight, italic),
        else => null,
    };
}

pub fn fallbackFont(a: std.mem.Allocator, cp: u21, weight: u16, italic: bool, family: []const u8) ?FontLookup {
    return switch (builtin.os.tag) {
        .macos, .linux => impl.fallbackFont(a, cp, weight, italic, family),
        else => null,
    };
}

pub fn enumerateFontFamilies(a: std.mem.Allocator) ![]const []const u8 {
    const raw = switch (builtin.os.tag) {
        .windows, .macos, .linux => try impl.enumerateFontFamilies(a),
        else => &.{},
    };
    const bundled = [_][]const u8{ "JetBrains Mono", "OpenSI Mono" };
    var missing: [bundled.len][]const u8 = undefined;
    var missing_count: usize = 0;
    for (bundled) |want| {
        const present = for (raw) |name| {
            if (std.ascii.eqlIgnoreCase(name, want)) break true;
        } else false;
        if (!present) {
            missing[missing_count] = want;
            missing_count += 1;
        }
    }
    if (missing_count == 0) return raw;
    var out = try a.alloc([]const u8, raw.len + missing_count);
    for (missing[0..missing_count], 0..) |name, i| out[i] = try a.dupe(u8, name);
    @memcpy(out[missing_count..], raw);
    if (raw.len > 0) a.free(raw);
    return out;
}

pub fn clipboardRead(ctx: *anyopaque, a: std.mem.Allocator) ![]u8 {
    const window: *Window = @ptrCast(@alignCast(ctx));
    return window.clipboardRead(a);
}

pub fn clipboardWrite(ctx: *anyopaque, bytes: []const u8) !void {
    const window: *Window = @ptrCast(@alignCast(ctx));
    return window.clipboardWrite(bytes);
}

pub fn phaseDelay(current: i64, vblank: i64, period: i64) i64 {
    if (period <= 0) return 1;
    return period - @mod(current - vblank, period);
}

pub fn pixels(dip: i32, dpi: u32) i32 {
    return @intCast(@divTrunc(@as(i64, dip) * dpi + 48, 96));
}

pub const Hit = enum(i32) {
    client = 1,
    caption = 2,
    left = 10,
    right = 11,
    top = 12,
    top_left = 13,
    top_right = 14,
    bottom = 15,
    bottom_left = 16,
    bottom_right = 17,
};

pub fn hitTest(p: Point, w: i32, h: i32, dpi: u32, maximized: bool, title: i32, buttons: i32) Hit {
    const b = pixels(7, dpi);
    if (!maximized) {
        const l = p.x < b;
        const r = p.x >= w - b;
        if (p.y < b) return if (l) .top_left else if (r) .top_right else .top;
        if (p.y >= h - b) return if (l) .bottom_left else if (r) .bottom_right else .bottom;
        if (l) return .left;
        if (r) return .right;
    }
    return if (p.y < pixels(title, dpi) and p.x < w - pixels(buttons, dpi)) .caption else .client;
}

test "Windows font picker lists selectable system families and both bundled faces" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const names = try enumerateFontFamilies(a);
    defer {
        for (names) |name| a.free(name);
        a.free(names);
    }
    var system = try directwrite.System.init();
    defer system.deinit();
    var installed: usize = 0;
    for (names) |name| {
        try std.testing.expect(name.len != 0 and std.unicode.utf8ValidateSlice(name));
        if (system.match(a, name, 400, false)) |resolved| {
            a.free(resolved.path);
            installed += 1;
        }
    }
    try std.testing.expect(installed != 0);
    for ([_][]const u8{ "OpenSI Mono", "JetBrains Mono" }) |expected| {
        var count: usize = 0;
        for (names) |name| {
            if (std.ascii.eqlIgnoreCase(name, expected)) count += 1;
        }
        try std.testing.expectEqual(1, count);
    }
}

test "VBlank modulo phase, scaled titlebar exclusions and resize corners" {
    try std.testing.expectEqual(@as(i64, 3), phaseDelay(107, 80, 10));
    try std.testing.expectEqual(@as(i64, 2), phaseDelay(98, 100, 10));
    try std.testing.expectEqual(@as(i32, 72), pixels(48, 144));
    try std.testing.expectEqual(Hit.bottom_right, hitTest(.{ .x = 797, .y = 599 }, 800, 600, 144, false, 44, 132));
    try std.testing.expectEqual(Hit.caption, hitTest(.{ .x = 350, .y = 30 }, 800, 600, 144, true, 44, 132));
    try std.testing.expectEqual(Hit.client, hitTest(.{ .x = 700, .y = 30 }, 800, 600, 144, true, 44, 132));
}

test {
    if (builtin.os.tag == .windows or builtin.os.tag == .linux) _ = impl;
    _ = process_metrics;
}
