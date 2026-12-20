//! Platform helpers for CEF browser-engine process setup, display refresh rate,
//! and scroll wheel normalization across macOS, Linux, and Windows.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

const Win = if (is_windows) struct {
    pub const HANDLE = *anyopaque;
    pub const ProcessPowerThrottlingState = extern struct {
        version: u32 = 1,
        control_mask: u32,
        state_mask: u32 = 0,
    };

    pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    pub extern "kernel32" fn SetProcessInformation(HANDLE, u32, *const anyopaque, u32) callconv(.winapi) i32;
    pub extern "winmm" fn timeBeginPeriod(u32) callconv(.winapi) u32;
    pub extern "winmm" fn timeEndPeriod(u32) callconv(.winapi) u32;
    pub extern "user32" fn SystemParametersInfoW(u32, u32, *anyopaque, u32) callconv(.winapi) i32;
} else struct {};

pub const ProcessGuard = struct {
    timer_ok: bool = false,

    pub fn deinit(self: ProcessGuard) void {
        if (is_windows and self.timer_ok) {
            _ = Win.timeEndPeriod(1);
        }
    }
};

pub fn initProcess() ProcessGuard {
    if (is_windows) {
        const proc = Win.GetCurrentProcess();
        // Opt out of Windows 11 EcoQoS & timer-resolution throttling.
        var state: Win.ProcessPowerThrottlingState = .{ .control_mask = 0x1 | 0x4 };
        if (Win.SetProcessInformation(proc, 4, &state, @sizeOf(Win.ProcessPowerThrottlingState)) == 0) {
            state.control_mask = 0x1;
            _ = Win.SetProcessInformation(proc, 4, &state, @sizeOf(Win.ProcessPowerThrottlingState));
        }
        const timer_ok = Win.timeBeginPeriod(1) == 0;
        return .{ .timer_ok = timer_ok };
    }
    return .{};
}

pub fn displayRefreshRate() i32 {
    return 60;
}

pub fn clampPaneFps(fps: i32) i32 {
    if (fps < 60) return 60;
    if (fps > 250) return 250;
    return fps;
}

pub fn wheelTicks(dx: f32, dy: f32) struct { x: f32, y: f32 } {
    if (is_windows) {
        var lines: u32 = 3;
        var chars: u32 = 3;
        if (Win.SystemParametersInfoW(0x0068, 0, &lines, 0) == 0 or lines == 0 or lines >= 1000) lines = 3;
        if (Win.SystemParametersInfoW(0x006C, 0, &chars, 0) == 0 or chars == 0 or chars >= 1000) chars = 3;
        const unit_x: f32 = @as(f32, @floatFromInt(chars)) * 33.0;
        const unit_y: f32 = @as(f32, @floatFromInt(lines)) * 33.0;
        return .{
            .x = if (dx == 0) 0 else dx / unit_x,
            .y = if (dy == 0) 0 else dy / unit_y,
        };
    }
    const per_tick: f32 = if (builtin.os.tag == .macos) 40.0 else 50.0;
    return .{ .x = dx / per_tick, .y = dy / per_tick };
}

pub fn wheelDelta(dx: f32, dy: f32) struct { x: f32, y: f32 } {
    if (is_windows) {
        const t = wheelTicks(dx, dy);
        return .{ .x = t.x * 120.0, .y = t.y * 120.0 };
    }
    return .{ .x = dx, .y = dy };
}

pub fn ensurePrivateDir(path: []const u8) void {
    if (!is_windows) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (path.len > 0 and path.len < buf.len) {
            @memcpy(buf[0..path.len], path);
            buf[path.len] = 0;
            _ = std.c.chmod(@ptrCast(&buf), 0o700);
        }
    }
}

pub fn currentPid() u32 {
    if (is_windows) {
        const K32 = struct {
            extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
        };
        return K32.GetCurrentProcessId();
    }
    return @intCast(std.c.getpid());
}

pub fn setEnvVar(a: std.mem.Allocator, key: []const u8, val: []const u8) void {
    if (is_windows) {
        const K32 = struct {
            extern "kernel32" fn SetEnvironmentVariableW([*:0]const u16, [*:0]const u16) callconv(.winapi) i32;
        };
        const wk = std.unicode.utf8ToUtf16LeAllocZ(a, key) catch return;
        defer a.free(wk);
        const wv = std.unicode.utf8ToUtf16LeAllocZ(a, val) catch return;
        defer a.free(wv);
        _ = K32.SetEnvironmentVariableW(wk.ptr, wv.ptr);
    } else {
        const C = struct {
            extern "c" fn setenv([*:0]const u8, [*:0]const u8, c_int) c_int;
        };
        const zk = a.dupeSentinel(u8, key, 0) catch return;
        defer a.free(zk);
        const zv = a.dupeSentinel(u8, val, 0) catch return;
        defer a.free(zv);
        _ = C.setenv(zk.ptr, zv.ptr, 1);
    }
}

pub fn getEnvVarAlloc(a: std.mem.Allocator, key: [:0]const u8) ?[]u8 {
    if (is_windows) {
        const K32 = struct {
            extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, ?[*]u16, u32) callconv(.winapi) u32;
        };
        const wk = std.unicode.utf8ToUtf16LeAllocZ(a, key) catch return null;
        defer a.free(wk);
        const needed = K32.GetEnvironmentVariableW(wk.ptr, null, 0);
        if (needed == 0) return null;
        const wbuf = a.alloc(u16, needed) catch return null;
        defer a.free(wbuf);
        const written = K32.GetEnvironmentVariableW(wk.ptr, wbuf.ptr, needed);
        if (written == 0 or written >= needed) return null;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(a, wbuf[0..written]) catch return null;
        if (utf8.len == 0) {
            a.free(utf8);
            return null;
        }
        return utf8;
    }
    const ptr = std.c.getenv(key.ptr) orelse return null;
    const s = std.mem.span(ptr);
    if (s.len == 0) return null;
    return a.dupe(u8, s) catch null;
}

var debug_state: std.atomic.Value(u8) = .init(0); // 0=uninit, 1=off, 2=on

pub fn debugEnabled(a: std.mem.Allocator) bool {
    const cur = debug_state.load(.acquire);
    if (cur != 0) return cur == 2;
    var enabled = false;
    if (getEnvVarAlloc(a, "KEPHAL_BROWSER_DEBUG")) |val| {
        defer a.free(val);
        const trimmed = std.mem.trim(u8, val, " \t\r\n");
        enabled = trimmed.len > 0 and !std.mem.eql(u8, trimmed, "0") and !std.ascii.eqlIgnoreCase(trimmed, "false");
    }
    debug_state.store(if (enabled) 2 else 1, .release);
    return enabled;
}

pub fn debugLog(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    if (!debugEnabled(a)) return;
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[kephal-browser-engine] " ++ fmt ++ "\n", args) catch return;
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.File.stderr().writeStreamingAll(io, line) catch {};
}

pub fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

test "setEnvVar and getEnvVarAlloc round-trip across platforms" {
    const a = std.testing.allocator;
    setEnvVar(a, "KEPHAL_TEST_ENV_KEY", "hello-cef-158");
    const got = getEnvVarAlloc(a, "KEPHAL_TEST_ENV_KEY") orelse return error.MissingEnvVar;
    defer a.free(got);
    try std.testing.expectEqualStrings("hello-cef-158", got);
}
