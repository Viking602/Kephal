const std = @import("std");
const framing = @import("framing.zig");
const lower = @import("unicode_lower.zig").lower;
const Allocator = std.mem.Allocator;
const Handle = *anyopaque;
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
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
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

fn currentSid(a: Allocator) ![]u8 {
    var token: Handle = undefined;
    if (OpenProcessToken(GetCurrentProcess(), 8, &token) == 0) return error.TokenAccess;
    defer _ = CloseHandle(token);
    var size: u32 = 0;
    _ = GetTokenInformation(token, 1, null, 0, &size);
    if (size < @sizeOf(Handle)) return error.TokenInformation;
    const buf = try a.alignedAlloc(u8, .of(Handle), size);
    defer a.free(buf);
    if (GetTokenInformation(token, 1, buf.ptr, size, &size) == 0) return error.TokenInformation;
    const sid: *const Handle = @ptrCast(buf.ptr);
    var sid_string: [*:0]u16 = undefined;
    if (ConvertSidToStringSidW(sid.*, &sid_string) == 0) return error.InvalidSid;
    defer _ = LocalFree(@ptrCast(sid_string));
    return std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(sid_string));
}

pub fn pipePathForSid(a: Allocator, sid: []const u8, dir: []const u8) ![]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(sid);
    hash.update("/");
    var it = (try std.unicode.Utf8View.init(dir)).iterator();
    while (it.nextCodepoint()) |cp| {
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(lower(cp), &buf);
        hash.update(buf[0..len]);
    }
    const hex = std.fmt.bytesToHex(hash.finalResult(), .lower);
    return std.fmt.allocPrint(a, "\\\\.\\pipe\\kephal-{s}", .{hex[0..28]});
}

fn remaining(deadline: u64) !u32 {
    const now = GetTickCount64();
    if (now >= deadline) return error.Timeout;
    return @intCast(@min(deadline - now, std.math.maxInt(u32)));
}

const Stop = std.atomic.Value(bool);

fn waitFor(event: Handle, deadline: u64, stop: ?*const Stop) !void {
    while (true) {
        if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
        const ms = try remaining(deadline);
        switch (WaitForSingleObject(event, if (stop == null) ms else @min(ms, 50))) {
            0 => return,
            258 => continue,
            else => return error.WaitFailed,
        }
    }
}

fn transfer(comptime writing: bool, handle: Handle, event: Handle, data: if (writing) []const u8 else []u8, deadline: u64, stop: ?*const Stop) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        _ = try remaining(deadline);
        if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
        var op: Overlapped = .{ .event = event };
        const n: u32 = @intCast(data.len - offset);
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
    const sid = try currentSid(a);
    defer a.free(sid);
    const path = try pipePathForSid(a, sid, dir);
    defer a.free(path);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    defer a.free(wide);
    const handle = while (true) {
        if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
        const ms = try remaining(deadline);
        const file = CreateFileW(wide.ptr, 0xc0000000, 0, null, 3, 0x40000000, null);
        if (file != invalid) break file;
        switch (GetLastError()) {
            2 => return error.DaemonUnavailable,
            231 => if (WaitNamedPipeW(wide.ptr, if (stop == null) ms else @min(ms, 50)) == 0) {
                if (GetLastError() != 121) return error.DaemonUnavailable;
            },
            5 => return error.AccessDenied,
            else => return error.PipeOpenFailed,
        }
    };
    defer _ = CloseHandle(handle);
    if (peer_pid) |pid| {
        var id: u32 = 0;
        if (GetNamedPipeServerProcessId(handle, &id) != 0) pid.* = id;
    }
    const event = CreateEventW(null, 1, 0, null) orelse return error.EventCreationFailed;
    defer _ = CloseHandle(event);
    try transfer(true, handle, event, bytes, deadline, stop);
    while (true) {
        const until = if (@TypeOf(receive) == @TypeOf(null)) deadline else std.math.maxInt(u64);
        var header: [4]u8 = undefined;
        try transfer(false, handle, event, &header, until, stop);
        const reply = try a.alloc(u8, try framing.payloadSize(&header));
        errdefer a.free(reply);
        try transfer(false, handle, event, reply, until, stop);
        if (@TypeOf(receive) == @TypeOf(null)) return reply;
        try receive(context, reply);
        a.free(reply);
    }
}
