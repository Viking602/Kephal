const std = @import("std");
const framing = @import("framing.zig");
pub const pipePathForSid = @import("shared").transport_win.pipePathForSid;
const Allocator = std.mem.Allocator;
pub const Handle = *anyopaque;
const invalid: Handle = @ptrFromInt(std.math.maxInt(usize));

extern "kernel32" fn GetNamedPipeServerProcessId(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, ?*anyopaque, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn ConvertSidToStringSidW(Handle, *[*:0]u16) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn WaitNamedPipeW([*:0]const u16, u32) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, ?*u32, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, ?*u32, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;

const Overlapped = extern struct {
    status: usize = 0,
    count: usize = 0,
    offset: u64 align(@alignOf(usize)) = 0,
    event: Handle,
};

var sid_state: std.atomic.Value(u8) = .init(0); // 0 = uninit, 1 = initing, 2 = ready
var sid_buf: [256]u8 = undefined;
var sid_len: usize = 0;

fn queryCurrentSid(out: []u8) !usize {
    var token: Handle = undefined;
    if (OpenProcessToken(GetCurrentProcess(), 8, &token) == 0) return error.TokenAccess;
    defer _ = CloseHandle(token);
    var size: u32 = 0;
    _ = GetTokenInformation(token, 1, null, 0, &size);
    if (size < @sizeOf(Handle)) return error.TokenInformation;
    var stack_buf: [256]u8 align(@alignOf(Handle)) = undefined;
    const heap_buf: ?[]align(@alignOf(Handle)) u8 = if (size > stack_buf.len)
        try std.heap.page_allocator.alignedAlloc(u8, .of(Handle), size)
    else
        null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);
    const buf_ptr: [*]u8 = if (heap_buf) |hb| hb.ptr else &stack_buf;
    if (GetTokenInformation(token, 1, buf_ptr, size, &size) == 0) return error.TokenInformation;
    const sid: *const Handle = @ptrCast(@alignCast(buf_ptr));
    var sid_string: [*:0]u16 = undefined;
    if (ConvertSidToStringSidW(sid.*, &sid_string) == 0) return error.InvalidSid;
    defer _ = LocalFree(@ptrCast(sid_string));
    return std.unicode.utf16LeToUtf8(out, std.mem.span(sid_string)) catch error.InvalidSid;
}

/// Process SID never changes during process lifetime; resolve once and reuse.
pub fn currentSidSlice() ![]const u8 {
    while (true) {
        const st = sid_state.load(.acquire);
        if (st == 2) return sid_buf[0..sid_len];
        if (st == 0 and sid_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
            const n = queryCurrentSid(&sid_buf) catch |err| {
                sid_state.store(0, .release);
                return err;
            };
            sid_len = n;
            sid_state.store(2, .release);
            return sid_buf[0..sid_len];
        }
        std.atomic.spinLoopHint();
    }
}

pub fn tickMs() u64 {
    return GetTickCount64();
}

pub fn createEvent() !Handle {
    return CreateEventW(null, 1, 0, null) orelse error.EventCreationFailed;
}

pub fn closeHandle(h: Handle) void {
    _ = CloseHandle(h);
}

pub fn serverPid(handle: Handle) ?u32 {
    var id: u32 = 0;
    return if (GetNamedPipeServerProcessId(handle, &id) != 0 and id > 0) id else null;
}

pub fn pipePathWide(a: Allocator, dir: []const u8) ![:0]u16 {
    const sid = try currentSidSlice();
    const path = try pipePathForSid(a, sid, dir);
    defer a.free(path);
    return std.unicode.utf8ToUtf16LeAllocZ(a, path);
}

pub fn openPipe(wide: [*:0]const u16, deadline: u64, stop: ?*const Stop) !Handle {
    while (true) {
        if (stop) |flag| if (flag.isSet()) return error.Canceled;
        const ms = try remaining(deadline);
        const file = CreateFileW(wide, 0xc0000000, 0, null, 3, 0x40000000, null);
        if (file != invalid) return file;
        switch (GetLastError()) {
            2 => return error.DaemonUnavailable,
            231 => if (WaitNamedPipeW(wide, if (stop == null) ms else @min(ms, 50)) == 0) {
                if (GetLastError() != 121) return error.DaemonUnavailable;
            },
            5 => return error.AccessDenied,
            else => return error.PipeOpenFailed,
        }
    }
}

fn remaining(deadline: u64) !u32 {
    const now = GetTickCount64();
    if (now >= deadline) return error.Timeout;
    return @intCast(@min(deadline - now, std.math.maxInt(u32)));
}

/// One manual-reset event per worker, shared by all its pending pipe reads.
/// The worker joins each lane before releasing the handle.
pub const Stop = struct {
    handle: Handle,
    stopped: std.atomic.Value(bool) = .init(false),

    pub fn init() !Stop {
        return .{ .handle = CreateEventW(null, 1, 0, null) orelse return error.EventCreationFailed };
    }
    pub fn set(self: *Stop, _: std.Io) void {
        if (!self.stopped.swap(true, .acq_rel)) _ = SetEvent(self.handle);
    }
    pub fn isSet(self: *const Stop) bool {
        return self.stopped.load(.acquire);
    }
    pub fn deinit(self: *Stop) void {
        _ = CloseHandle(self.handle);
    }
};

fn waitFor(event: Handle, deadline: u64, stop: ?*const Stop) !void {
    while (true) {
        if (stop) |flag| if (flag.isSet()) return error.Canceled;
        const ms = try remaining(deadline);
        const result = if (stop) |flag|
            WaitForMultipleObjects(2, &.{ event, flag.handle }, 0, ms)
        else
            WaitForSingleObject(event, ms);
        switch (result) {
            0 => return,
            1 => return error.Canceled,
            258 => continue,
            else => return error.WaitFailed,
        }
    }
}

test "a worker stop interrupts a pending pipe wait and later waits without a reply" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const reply = CreateEventW(null, 1, 0, null) orelse return error.EventCreationFailed;
    defer _ = CloseHandle(reply);
    var stop = try Stop.init();
    defer stop.deinit();
    try std.testing.expectError(error.Timeout, waitFor(reply, GetTickCount64() + 10, &stop));
    const Waiter = struct {
        fn run(ev: Handle, flag: *Stop, canceled: *bool) void {
            waitFor(ev, GetTickCount64() + 2000, flag) catch |err| {
                canceled.* = err == error.Canceled;
            };
        }
    };
    var canceled = false;
    const th = try std.Thread.spawn(.{}, Waiter.run, .{ reply, &stop, &canceled });
    std.testing.io.sleep(.fromMilliseconds(15), .awake) catch {};
    stop.set(std.testing.io);
    th.join();
    try std.testing.expect(canceled);
    try std.testing.expectError(error.Canceled, waitFor(reply, GetTickCount64() + 1000, &stop));
}

pub fn transferData(comptime writing: bool, handle: Handle, event: Handle, data: if (writing) []const u8 else []u8, deadline: u64, stop: ?*const Stop) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        _ = try remaining(deadline);
        if (stop) |flag| if (flag.isSet()) return error.Canceled;
        _ = ResetEvent(event);
        var op: Overlapped = .{ .event = event };
        const n: u32 = @intCast(@min(data.len - offset, 1 << 20));
        var done: u32 = 0;
        const ok = if (writing) WriteFile(handle, data[offset..].ptr, n, &done, &op) else ReadFile(handle, data[offset..].ptr, n, &done, &op);
        if (ok == 0) {
            if (GetLastError() != 997) return error.PipeClosed;
            waitFor(event, deadline, stop) catch |err| {
                _ = CancelIoEx(handle, &op);
                // The kernel may still reference op and data until cancellation completes.
                _ = GetOverlappedResult(handle, &op, &done, 1);
                return err;
            };
            if (GetOverlappedResult(handle, &op, &done, 0) == 0) return error.PipeClosed;
        }
        if (done == 0) return error.EndOfStream;
        offset += done;
    }
}

pub fn exchange(a: Allocator, dir: []const u8, bytes: []const u8, timeout: u32, stop: ?*const Stop) ![]u8 {
    return exchangeFrames(a, dir, bytes, timeout, stop, null, {}, null);
}

pub fn exchangeFrames(a: Allocator, dir: []const u8, bytes: []const u8, timeout: u32, stop: ?*const Stop, peer_pid: ?*?u32, context: anytype, comptime receive: anytype) ![]u8 {
    const deadline = GetTickCount64() + timeout;
    const wide = try pipePathWide(a, dir);
    defer a.free(wide);
    const handle = try openPipe(wide.ptr, deadline, stop);
    defer _ = CloseHandle(handle);
    if (peer_pid) |pid| pid.* = serverPid(handle);
    const event = try createEvent();
    defer _ = CloseHandle(event);
    try transferData(true, handle, event, bytes, deadline, stop);
    while (true) {
        const until = if (@TypeOf(receive) == @TypeOf(null)) deadline else std.math.maxInt(u64);
        var header: [4]u8 = undefined;
        try transferData(false, handle, event, &header, until, stop);
        const reply = try a.alloc(u8, try framing.payloadSize(&header));
        errdefer a.free(reply);
        try transferData(false, handle, event, reply, until, stop);
        if (@TypeOf(receive) == @TypeOf(null)) return reply;
        try receive(context, reply);
        a.free(reply);
    }
}
