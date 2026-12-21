//! Windows Overlapped Named Pipe server & persistent client transport.
//! Matches Kephal's exact pipe name (`\\.\pipe\kephal-<sha256(sid+"/"+lower(dir))[:28]>`)
//! and per-user DACL (`D:P(A;;GA;;;<sid>)`), reusing cached SID and OVERLAPPED Event handles.
const std = @import("std");
const builtin = @import("builtin");
const lower = @import("unicode_lower.zig").lower;
const Allocator = std.mem.Allocator;

pub const is_supported = builtin.os.tag == .windows;
pub const Handle = *anyopaque;
const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));

const Overlapped = extern struct {
    status: usize = 0,
    count: usize = 0,
    offset: u64 align(@alignOf(usize)) = 0,
    event: Handle,
};

const SecurityAttributes = extern struct {
    length: u32,
    security_descriptor: ?*anyopaque,
    inherit_handle: i32,
};

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, ?*SecurityAttributes) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn WaitNamedPipeW([*:0]const u16, u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, ?*u32, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, ?*u32, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(Handle, ?*Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetNamedPipeServerProcessId(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetNamedPipeClientProcessId(Handle, *u32) callconv(.winapi) i32;
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, ?*anyopaque, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn ConvertSidToStringSidW(Handle, *[*:0]u16) callconv(.winapi) i32;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, *?*anyopaque, ?*u32) callconv(.winapi) i32;

pub fn currentSid(a: Allocator) ![]u8 {
    if (!is_supported) return error.UnsupportedPlatform;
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

pub fn pipePathForKey(a: Allocator, sid: []const u8, prefix: []const u8, raw_path: []const u8) ![]u8 {
    if (raw_path.len >= 9 and std.ascii.startsWithIgnoreCase(raw_path, "\\\\.\\pipe\\")) {
        return a.dupe(u8, raw_path);
    }
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(sid);
    hash.update("/");
    const trimmed = std.mem.trimEnd(u8, raw_path, "/\\");
    var it = (try std.unicode.Utf8View.init(trimmed)).iterator();
    while (it.nextCodepoint()) |cp| {
        const norm: u21 = if (cp == '/') '\\' else lower(cp);
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(norm, &buf);
        hash.update(buf[0..len]);
    }
    const hex = std.fmt.bytesToHex(hash.finalResult(), .lower);
    return std.fmt.allocPrint(a, "\\\\.\\pipe\\{s}-{s}", .{ prefix, hex[0..28] });
}

pub fn pipePathForSid(a: Allocator, sid: []const u8, data_dir: []const u8) ![]u8 {
    return pipePathForKey(a, sid, "kephal", data_dir);
}

pub const PipeConn = struct {
    handle: Handle,
    read_ev: Handle,
    write_ev: Handle,
    stopped: std.atomic.Value(bool) = .init(false),

    pub fn init(handle: Handle) !PipeConn {
        const rev = CreateEventW(null, 1, 0, null) orelse return error.EventCreationFailed;
        errdefer _ = CloseHandle(rev);
        const wev = CreateEventW(null, 1, 0, null) orelse return error.EventCreationFailed;
        return .{ .handle = handle, .read_ev = rev, .write_ev = wev };
    }

    pub fn readSome(self: *PipeConn, buf: []u8) !usize {
        if (buf.len == 0 or self.stopped.load(.acquire)) return 0;
        _ = ResetEvent(self.read_ev);
        var ov: Overlapped = .{ .event = self.read_ev };
        var done: u32 = 0;
        const chunk: u32 = @intCast(@min(buf.len, 1 << 20));
        if (ReadFile(self.handle, buf.ptr, chunk, &done, &ov) == 0) {
            const err = GetLastError();
            if (err == 109 or err == 233 or err == 995) return 0; // BROKEN_PIPE / NOT_CONNECTED / ABORTED
            if (err != 997) return error.IoReadFailed;
            // Cancellation may have raced the gap between the check and ReadFile.
            // Always wait for completion before releasing the stack OVERLAPPED.
            if (self.stopped.load(.acquire)) _ = CancelIoEx(self.handle, &ov);
            if (WaitForSingleObject(self.read_ev, 0xFFFF_FFFF) != 0) return error.IoReadFailed;
            if (GetOverlappedResult(self.handle, &ov, &done, 0) == 0) {
                const oerr = GetLastError();
                if (oerr == 109 or oerr == 233 or oerr == 995) return 0;
                return error.IoReadFailed;
            }
        }
        return done;
    }

    pub fn readExact(self: *PipeConn, buf: []u8) !void {
        var pos: usize = 0;
        while (pos < buf.len) {
            const done = try self.readSome(buf[pos..]);
            if (done == 0) return error.EndOfStream;
            pos += done;
        }
    }

    pub fn writeAll(self: *PipeConn, buf: []const u8) !void {
        var pos: usize = 0;
        while (pos < buf.len) {
            if (self.stopped.load(.acquire)) return error.BrokenPipe;
            _ = ResetEvent(self.write_ev);
            var ov: Overlapped = .{ .event = self.write_ev };
            var done: u32 = 0;
            const chunk: u32 = @intCast(@min(buf.len - pos, 1 << 20));
            if (WriteFile(self.handle, buf[pos..].ptr, chunk, &done, &ov) == 0) {
                if (GetLastError() != 997) return error.IoWriteFailed;
                if (self.stopped.load(.acquire)) _ = CancelIoEx(self.handle, &ov);
                if (WaitForSingleObject(self.write_ev, 0xFFFF_FFFF) != 0) return error.IoWriteFailed;
                if (GetOverlappedResult(self.handle, &ov, &done, 0) == 0) return error.IoWriteFailed;
            }
            if (done == 0) return error.BrokenPipe;
            pos += done;
        }
    }

    pub fn cancelIo(self: *PipeConn) void {
        self.stopped.store(true, .release);
        _ = CancelIoEx(self.handle, null);
    }

    pub fn peerPid(self: *const PipeConn, is_server: bool) ?u32 {
        var pid: u32 = 0;
        const ok = if (is_server)
            GetNamedPipeClientProcessId(self.handle, &pid)
        else
            GetNamedPipeServerProcessId(self.handle, &pid);
        return if (ok != 0 and pid > 0) pid else null;
    }

    pub fn close(self: *PipeConn) void {
        _ = CancelIoEx(self.handle, null);
        _ = CloseHandle(self.handle);
        _ = CloseHandle(self.read_ev);
        _ = CloseHandle(self.write_ev);
    }
};

pub const Listener = struct {
    wide_path_buf: [128:0]u16 = @splat(0),
    sddl_wide_buf: [160:0]u16 = @splat(0),
    pending_pipe: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    active_pipe: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    stopping: std.atomic.Value(bool) = .init(false),

    const invalid_raw: usize = std.math.maxInt(usize);

    fn createPipeInstance(wide_path: [*:0]const u16, sddl_wide: [*:0]const u16, first_instance: bool) !Handle {
        var sd: ?*anyopaque = null;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl_wide, 1, &sd, null) == 0) {
            return error.SecurityDescriptorFailed;
        }
        defer _ = LocalFree(sd);
        var sa: SecurityAttributes = .{
            .length = @sizeOf(SecurityAttributes),
            .security_descriptor = sd,
            .inherit_handle = 0,
        };
        const open_mode: u32 = 0x0000_0003 | 0x4000_0000 | (if (first_instance) @as(u32, 0x0008_0000) else 0);
        const h = CreateNamedPipeW(wide_path, open_mode, 0, 255, 256 * 1024, 64 * 1024, 0, &sa);
        if (h == invalid_handle) return error.PipeCreateFailed;
        return h;
    }

    pub fn bindPipePath(a: Allocator, pipe_path: []const u8, exclusive_first: bool) !Listener {
        if (!is_supported) return error.UnsupportedPlatform;
        const sid = try currentSid(a);
        defer a.free(sid);
        const wide_path = try std.unicode.utf8ToUtf16LeAllocZ(a, pipe_path);
        defer a.free(wide_path);
        const sddl = try std.fmt.allocPrint(a, "D:P(A;;GA;;;{s})", .{sid});
        defer a.free(sddl);
        const sddl_wide = try std.unicode.utf8ToUtf16LeAllocZ(a, sddl);
        defer a.free(sddl_wide);

        if (wide_path.len >= 128 or sddl_wide.len >= 160) return error.PathTooLong;
        var self: Listener = .{};
        @memcpy(self.wide_path_buf[0..wide_path.len], wide_path);
        self.wide_path_buf[wide_path.len] = 0;
        @memcpy(self.sddl_wide_buf[0..sddl_wide.len], sddl_wide);
        self.sddl_wide_buf[sddl_wide.len] = 0;

        // Pre-create the first listening pipe instance immediately in bind() so:
        // 1) When exclusive_first is true, FILE_FLAG_FIRST_PIPE_INSTANCE enforces single-instance locking.
        // 2) Clients dialing right after bind() never hit ERROR_FILE_NOT_FOUND.
        const first = try createPipeInstance(&self.wide_path_buf, &self.sddl_wide_buf, exclusive_first);
        self.pending_pipe.store(@intFromPtr(first), .release);
        return self;
    }

    pub fn bind(a: Allocator, data_dir: []const u8) !Listener {
        if (!is_supported) return error.UnsupportedPlatform;
        const sid = try currentSid(a);
        defer a.free(sid);
        const path = try pipePathForSid(a, sid, data_dir);
        defer a.free(path);
        return bindPipePath(a, path, true);
    }

    pub fn accept(self: *Listener) !PipeConn {
        if (!is_supported) return error.UnsupportedPlatform;
        if (self.stopping.load(.acquire)) return error.Closed;

        const taken_raw = self.pending_pipe.swap(invalid_raw, .acq_rel);
        const h: Handle = if (taken_raw != invalid_raw)
            @ptrFromInt(taken_raw)
        else
            try createPipeInstance(&self.wide_path_buf, &self.sddl_wide_buf, false);
        errdefer _ = CloseHandle(h);

        self.active_pipe.store(@intFromPtr(h), .release);
        defer self.active_pipe.store(invalid_raw, .release);

        const ev = CreateEventW(null, 1, 0, null) orelse return error.EventCreationFailed;
        defer _ = CloseHandle(ev);
        var ov: Overlapped = .{ .event = ev };
        if (ConnectNamedPipe(h, &ov) == 0) {
            const err = GetLastError();
            if (err == 997) { // ERROR_IO_PENDING
                // close() cancels an outstanding accept. Also cover close
                // racing ahead of ConnectNamedPipe, before the I/O existed.
                // Drain completion before the stack OVERLAPPED goes away.
                if (self.stopping.load(.acquire)) _ = CancelIoEx(h, &ov);
                var dummy: u32 = 0;
                const completed = GetOverlappedResult(h, &ov, &dummy, 1);
                if (self.stopping.load(.acquire)) return error.Closed;
                if (completed == 0) return error.AcceptFailed;
            } else if (err != 535) { // ERROR_PIPE_CONNECTED
                return error.AcceptFailed;
            }
        }

        // Pre-create the next listening pipe instance BEFORE returning the connected client,
        // ensuring concurrent clients never observe a zero-instance ERROR_FILE_NOT_FOUND window.
        if (!self.stopping.load(.acquire)) {
            if (createPipeInstance(&self.wide_path_buf, &self.sddl_wide_buf, false)) |next_h| {
                if (self.stopping.load(.acquire)) {
                    _ = CloseHandle(next_h);
                } else {
                    const prev = self.pending_pipe.swap(@intFromPtr(next_h), .acq_rel);
                    if (prev != invalid_raw) _ = CloseHandle(@ptrFromInt(prev));
                }
            } else |_| {}
        }

        return PipeConn.init(h);
    }

    pub fn close(self: *Listener) void {
        self.stopping.store(true, .release);
        const active = self.active_pipe.load(.acquire);
        if (active != invalid_raw) {
            _ = CancelIoEx(@ptrFromInt(active), null);
        }
        const pending = self.pending_pipe.swap(invalid_raw, .acq_rel);
        if (pending != invalid_raw) {
            _ = CloseHandle(@ptrFromInt(pending));
        }
    }
};

pub fn dialPipePath(a: Allocator, pipe_path: []const u8) !PipeConn {
    if (!is_supported) return error.UnsupportedPlatform;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, pipe_path);
    defer a.free(wide);
    var attempts: u32 = 0;
    while (attempts < 40) : (attempts += 1) {
        const h = CreateFileW(wide.ptr, 0xC000_0000, 0, null, 3, 0x4000_0000, null);
        if (h != invalid_handle) return PipeConn.init(h);
        const err = GetLastError();
        if (err == 231) { // ERROR_PIPE_BUSY
            _ = WaitNamedPipeW(wide.ptr, 50);
            continue;
        }
        return error.DaemonUnavailable;
    }
    return error.DaemonUnavailable;
}

pub fn dial(a: Allocator, data_dir: []const u8) !PipeConn {
    if (!is_supported) return error.UnsupportedPlatform;
    const sid = try currentSid(a);
    defer a.free(sid);
    const path = try pipePathForSid(a, sid, data_dir);
    defer a.free(path);
    return dialPipePath(a, path);
}
