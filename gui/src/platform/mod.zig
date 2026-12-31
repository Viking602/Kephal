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
pub const PathKind = union(enum) { file, directory, new_directory: []const u8 };
pub const TitlebarInsets = struct {
    left: f32 = 0,
    right: f32 = 0,
    /// Bottom of the title bar with native controls, in logical points from the top.
    top: f32 = 0,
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
    tray_quit,
    wake,
};
pub const Handler = *const fn (*anyopaque, Event) void;

const impl = switch (builtin.os.tag) {
    .windows => @import("win32.zig"),
    .macos => @import("macos.zig"),
    .linux => @import("linux.zig"),
    else => @import("stub.zig"),
};

pub const desktop_allocator = if (builtin.os.tag == .macos) @import("large_allocator.zig").allocator else std.heap.c_allocator;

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
pub const FrameRateRange = @import("core").motion.FrameRateRange;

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
/// 250 Hz keeps 240/165/160/144/120 Hz monitors at native refresh while giving 500 Hz
/// monitors an exact 2:1 VBlank divisor without beat-frequency judder.
pub const max_frame_hz: u32 = 250;
/// Ceiling for wheel / trackpad scroll inertia (120 Hz keeps motion silky while halving DWM overhead).
pub const scroll_frame_hz: u32 = 120;
/// Ceiling for continuous ambient / streaming animations (stream pacer, shimmer, spinners).
/// 30 Hz on macOS evenly divides both 60 Hz and 120 Hz ProMotion displays without
/// frame-pacing judder while cutting continuous Apple Silicon GPU/CPU wakeups by 33%.
pub const ambient_frame_hz: u32 = if (builtin.os.tag == .macos) 30 else 45;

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

/// Frequency of now() even when no native window has been created.
pub fn tickFrequency() i64 {
    return if (builtin.os.tag == .windows) impl.tickFrequency() else std.time.ns_per_s;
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

pub const supports_system_tray: bool = builtin.os.tag == .linux;

pub fn trayAvailable(window: *const Window) bool {
    return if (builtin.os.tag == .linux) window.trayAvailable() else false;
}

pub fn hideToTray(window: *Window) bool {
    return if (builtin.os.tag == .linux) window.hideToTray() else false;
}

pub fn setTrayLanguage(window: *Window, zh: bool) void {
    if (builtin.os.tag == .linux) window.setTrayLanguage(zh);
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
    if (builtin.os.tag == .windows or builtin.os.tag == .macos or builtin.os.tag == .linux) impl.reclaimAllocatorMemory();
}

/// Aggressively trim process residency when the window is minimized, occluded, or hidden.
pub fn reclaimBackgroundMemory() void {
    if (builtin.os.tag == .windows) {
        impl.reclaimBackgroundMemory();
    } else if (builtin.os.tag == .macos or builtin.os.tag == .linux) {
        impl.reclaimAllocatorMemory();
    }
}

pub const Appearance = @import("kit_appearance").Appearance;

pub fn systemAppearance() Appearance {
    return @import("kit_appearance").detect();
}

pub fn systemPrefersDark() bool {
    return switch (builtin.os.tag) {
        .macos => impl.systemPrefersDark(), // Also queried before NSApplication is ready.
        .windows, .linux => systemAppearance().dark,
        else => false,
    };
}

// Linux passes only the desktop environment to external helpers. Kit's
// native AppKit and COM pickers return borrowed paths synchronously.
const picker = switch (builtin.os.tag) {
    .windows, .macos => @import("file_picker.zig"),
    else => impl,
};

pub fn selectPath(a: std.mem.Allocator, window: ?*Window, kind: PathKind) !?[]u8 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => picker.selectPath(a, window, kind),
        else => error.UnsupportedPlatform,
    };
}

pub fn selectFiles(a: std.mem.Allocator, window: ?*Window) ![][]u8 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => picker.selectFiles(a, window),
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

pub const VideoPoster = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    duration: f64,
};
pub const supports_video_posters = @hasDecl(impl, "videoPoster");

/// Called on the media decoder thread. The caller owns the RGBA buffer.
pub fn videoPoster(a: std.mem.Allocator, path: []const u8) !VideoPoster {
    if (supports_video_posters) return impl.videoPoster(a, path);
    return error.UnsupportedPlatform;
}

/// Platforms without a built-in player use the desktop's file association.
pub fn playVideo(window: ?*Window, path: []const u8, title: []const u8, failure: []const u8) !void {
    if (@hasDecl(impl, "playVideo")) return impl.playVideo(window orelse return error.NoWindow, path, title, failure);
    return error.UnsupportedPlatform;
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

pub fn freeStringList(a: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| a.free(item);
    if (items.len > 0) a.free(items);
}

pub fn parseNulSeparatedPathsAlloc(a: std.mem.Allocator, raw: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |item| {
        if (item.len == 0) continue;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, item)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        try out.append(a, try a.dupe(u8, item));
    }
    return try out.toOwnedSlice(a);
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn decodeFileUriPathAlloc(a: std.mem.Allocator, uri: []const u8) !?[]u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file://")) return null;
    var rest = uri["file://".len..];
    if (std.ascii.startsWithIgnoreCase(rest, "localhost/")) {
        rest = rest["localhost".len..];
    }
    if (rest.len == 0 or rest[0] != '/') return null;
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(a);
    var i: usize = 0;
    while (i < rest.len) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (hexNibble(rest[i + 1])) |hi| {
                if (hexNibble(rest[i + 2])) |lo| {
                    const byte: u8 = (hi << 4) | lo;
                    if (byte == 0) return null;
                    try decoded.append(a, byte);
                    i += 3;
                    continue;
                }
            }
        }
        try decoded.append(a, rest[i]);
        i += 1;
    }
    if (decoded.items.len == 0) return null;
    return try decoded.toOwnedSlice(a);
}

/// Parses `text/uri-list` and `x-special/gnome-copied-files` payloads into local POSIX paths.
pub fn parseUriListFilesAlloc(a: std.mem.Allocator, raw: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.ascii.eqlIgnoreCase(line, "copy") or std.ascii.eqlIgnoreCase(line, "cut")) continue;
        const path = (try decodeFileUriPathAlloc(a, line)) orelse continue;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, path)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            a.free(path);
            continue;
        }
        try out.append(a, path);
    }
    return try out.toOwnedSlice(a);
}

pub fn clipboardHasFiles(a: std.mem.Allocator, window: ?*Window) bool {
    return switch (builtin.os.tag) {
        .windows => impl.clipboardHasFiles(window),
        .macos => impl.clipboardHasFiles(),
        .linux => blk: {
            const files = impl.clipboardReadFiles(a, window) catch break :blk false;
            if (files.len == 0) break :blk false;
            freeStringList(a, files);
            break :blk true;
        },
        else => false,
    };
}

pub fn clipboardReadFiles(a: std.mem.Allocator, window: ?*Window) ![][]u8 {
    return switch (builtin.os.tag) {
        .windows, .macos, .linux => impl.clipboardReadFiles(a, window),
        else => &.{},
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

pub fn registerNotificationIcon(rgba: []const u8, width: u32, height: u32) void {
    if (builtin.os.tag == .windows) impl.registerNotificationIcon(rgba, width, height);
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

test "clipboard file payload parsers decode NUL lists and URI lists" {
    const a = std.testing.allocator;
    const nul_paths = try parseNulSeparatedPathsAlloc(a, "/tmp/one.pdf\x00/tmp/two files/报告.txt\x00/tmp/one.pdf\x00\x00");
    defer freeStringList(a, nul_paths);
    try std.testing.expectEqual(@as(usize, 2), nul_paths.len);
    try std.testing.expectEqualStrings("/tmp/one.pdf", nul_paths[0]);
    try std.testing.expectEqualStrings("/tmp/two files/报告.txt", nul_paths[1]);

    const uri_payload =
        \\# comment
        \\copy
        \\file:///tmp/my%20doc.pdf
        \\file://localhost/tmp/%E4%B8%AD%E6%96%87.txt
        \\https://example.com/ignored.png
        \\file://remote-host/share/ignored.txt
        \\file:///tmp/my%20doc.pdf
    ;
    const uri_paths = try parseUriListFilesAlloc(a, uri_payload);
    defer freeStringList(a, uri_paths);
    try std.testing.expectEqual(@as(usize, 2), uri_paths.len);
    try std.testing.expectEqualStrings("/tmp/my doc.pdf", uri_paths[0]);
    try std.testing.expectEqualStrings("/tmp/中文.txt", uri_paths[1]);
}

test "macOS pasteboard reads file URLs, Finder file reference URLs, and legacy NSFilenamesPboardType" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "report.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes 1.txt", .data = "hello" });
    try tmp.dir.createDir(std.testing.io, "folder", .default_dir);

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    const p1 = try std.fs.path.joinZ(a, &.{ root, "report.pdf" });
    defer a.free(p1);
    const p2 = try std.fs.path.joinZ(a, &.{ root, "notes 1.txt" });
    defer a.free(p2);
    const pdir = try std.fs.path.joinZ(a, &.{ root, "folder" });
    defer a.free(pdir);
    const missing = try std.fs.path.joinZ(a, &.{ root, "missing.txt" });
    defer a.free(missing);

    const input = [_][*:0]const u8{ p1.ptr, p2.ptr, pdir.ptr, missing.ptr, p1.ptr };

    // 1. Standard file URLs
    const std_paths = try impl.testPasteboardFiles(a, &input, false, false);
    defer freeStringList(a, std_paths);
    try std.testing.expectEqual(@as(usize, 3), std_paths.len);
    try std.testing.expectEqualStrings(p1, std_paths[0]);
    try std.testing.expectEqualStrings(p2, std_paths[1]);
    try std.testing.expectEqualStrings(pdir, std_paths[2]);

    // 2. Finder-style file reference URLs (`file:///.file/id=...`) resolve back to real POSIX paths.
    const ref_paths = try impl.testPasteboardFiles(a, &input, true, false);
    defer freeStringList(a, ref_paths);
    try std.testing.expectEqual(@as(usize, 3), ref_paths.len);
    try std.testing.expectEqualStrings(p1, ref_paths[0]);
    try std.testing.expectEqualStrings(p2, ref_paths[1]);
    try std.testing.expectEqualStrings(pdir, ref_paths[2]);

    // 3. Legacy NSFilenamesPboardType alongside plain-text filename string
    const legacy_paths = try impl.testPasteboardFiles(a, &input, false, true);
    defer freeStringList(a, legacy_paths);
    try std.testing.expectEqual(@as(usize, 3), legacy_paths.len);
    try std.testing.expectEqualStrings(p1, legacy_paths[0]);
    try std.testing.expectEqualStrings(p2, legacy_paths[1]);
    try std.testing.expectEqualStrings(pdir, legacy_paths[2]);
}

test {
    if (builtin.os.tag == .macos) _ = @import("large_allocator.zig");
    if (builtin.os.tag == .windows or builtin.os.tag == .linux) _ = impl;
    _ = picker;
    if (builtin.os.tag == .linux) _ = @import("linux_tray.zig");
    _ = process_metrics;
}
