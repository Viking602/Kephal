//! Dim daemon transport. Port of Go internal/runtime/dim transport_unix.go
//! and transport_windows.go.
//!
//! POSIX: the daemon listens on <native home>/daemon.sock (flag --unix).
//! Windows: the daemon listens on a named pipe (flag --pipe). The pipe name
//! is \\.\pipe\dim-rust-<hex(sha256("dimcode:" + canonical native home)[:16])>,
//! the same name that crates/dim-cli/src/client.rs computes.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const is_windows = builtin.os.tag == .windows;

/// Go daemonEndpointFlag.
pub const endpoint_flag: []const u8 = if (is_windows) "--pipe" else "--unix";

pub const Error = error{
    ConnectionClosed,
    EndpointMissing,
    PathTooLong,
    SocketCreateFailed,
    ConnectFailed,
    OutOfMemory,
};

const win = if (is_windows) struct {
    const HANDLE = *anyopaque;
    const DWORD = u32;
    const BOOL = i32;
    pub const INVALID: usize = std.math.maxInt(usize);
    pub const GENERIC_READ: DWORD = 0x80000000;
    pub const GENERIC_WRITE: DWORD = 0x40000000;
    pub const FILE_SHARE_ALL: DWORD = 0x7;
    pub const OPEN_EXISTING: DWORD = 3;
    pub const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x02000000;
    pub const ERROR_FILE_NOT_FOUND: DWORD = 2;
    pub const ERROR_PATH_NOT_FOUND: DWORD = 3;
    pub const ERROR_PIPE_BUSY: DWORD = 231;
    pub extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, sa: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) usize;
    pub extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    pub extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
    pub extern "kernel32" fn WaitNamedPipeW(name: [*:0]const u16, timeout_ms: DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn PeekNamedPipe(h: HANDLE, buf: ?*anyopaque, size: DWORD, read: ?*DWORD, avail: ?*DWORD, left: ?*DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: DWORD, read: *DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
    pub extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, n: DWORD, written: *DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
    pub extern "kernel32" fn GetFinalPathNameByHandleW(h: HANDLE, buf: [*]u16, n: DWORD, flags: DWORD) callconv(.winapi) DWORD;
    pub extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
} else struct {};

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

/// One bidirectional byte stream to the Dim daemon.
pub const Conn = struct {
    /// POSIX socket fd, or a Windows pipe HANDLE.
    fd: std.c.fd_t,

    pub fn close(self: Conn) void {
        if (comptime is_windows) {
            _ = win.CloseHandle(self.fd);
        } else {
            _ = std.c.close(self.fd);
        }
    }

    pub fn writeAll(self: Conn, bytes: []const u8) Error!void {
        var off: usize = 0;
        while (off < bytes.len) {
            if (comptime is_windows) {
                var n: u32 = 0;
                const chunk: u32 = @intCast(@min(bytes.len - off, 1 << 20));
                if (win.WriteFile(self.fd, bytes[off..].ptr, chunk, &n, null) == 0 or n == 0) return error.ConnectionClosed;
                off += n;
            } else {
                const n = std.c.write(self.fd, bytes[off..].ptr, bytes.len - off);
                if (n <= 0) return error.ConnectionClosed;
                off += @intCast(n);
            }
        }
    }

    /// Reads available bytes. Returns 0 when nothing arrived within timeout_ms.
    /// Returns error.ConnectionClosed at end of stream.
    pub fn read(self: Conn, buf: []u8, timeout_ms: i32) Error!usize {
        if (comptime is_windows) {
            const deadline = nowMs() + timeout_ms;
            while (true) {
                var avail: u32 = 0;
                if (win.PeekNamedPipe(self.fd, null, 0, null, &avail, null) == 0) return error.ConnectionClosed;
                if (avail > 0) {
                    var n: u32 = 0;
                    const want: u32 = @intCast(@min(@as(usize, avail), buf.len));
                    if (win.ReadFile(self.fd, buf.ptr, want, &n, null) == 0 or n == 0) return error.ConnectionClosed;
                    return n;
                }
                if (nowMs() >= deadline) return 0;
                win.Sleep(5);
            }
        } else {
            var pfd = [1]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, timeout_ms) catch return error.ConnectionClosed;
            if (ready == 0) return 0;
            const n = std.c.read(self.fd, buf.ptr, buf.len);
            if (n <= 0) return error.ConnectionClosed;
            return @intCast(n);
        }
    }
};

/// Connects to a daemon endpoint. error.EndpointMissing means no daemon
/// listens there (Go isEndpointMissing).
pub fn dial(a: Allocator, endpoint: []const u8) Error!Conn {
    if (comptime is_windows) return dialPipe(a, endpoint);
    return dialUnix(endpoint);
}

fn dialUnix(path: []const u8) Error!Conn {
    if (comptime is_windows) unreachable;
    const fd = std.c.socket(1, 1, 0);
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(fd);
    const SockAddrUn = if (builtin.os.tag == .macos) extern struct {
        len: u8,
        family: u8,
        path: [104]u8,
    } else extern struct {
        family: u16,
        path: [108]u8,
    };
    var sa = std.mem.zeroes(SockAddrUn);
    if (path.len >= sa.path.len) return error.PathTooLong;
    @memcpy(sa.path[0..path.len], path);
    sa.family = 1;
    const salen: std.c.socklen_t = @intCast(@offsetOf(SockAddrUn, "path") + path.len + 1);
    if (builtin.os.tag == .macos) sa.len = @intCast(salen);
    if (std.c.connect(fd, @ptrCast(&sa), salen) != 0) return error.EndpointMissing;
    return .{ .fd = fd };
}

/// Go dialEndpoint (Windows): retry ERROR_PIPE_BUSY for up to 5 s.
fn dialPipe(a: Allocator, endpoint: []const u8) Error!Conn {
    if (comptime !is_windows) unreachable;
    if (!std.mem.startsWith(u8, endpoint, "\\\\.\\pipe\\") or endpoint.len == "\\\\.\\pipe\\".len or
        std.mem.indexOfScalar(u8, endpoint, 0) != null) return error.EndpointMissing;
    const name = std.unicode.utf8ToUtf16LeAllocZ(a, endpoint) catch return error.EndpointMissing;
    defer a.free(name);
    const deadline = nowMs() + 5000;
    while (true) {
        const h = win.CreateFileW(name.ptr, win.GENERIC_READ | win.GENERIC_WRITE, 0, null, win.OPEN_EXISTING, 0, null);
        if (h != win.INVALID and h != 0) return .{ .fd = @ptrFromInt(h) };
        const code = win.GetLastError();
        if (code == win.ERROR_FILE_NOT_FOUND or code == win.ERROR_PATH_NOT_FOUND) return error.EndpointMissing;
        if (code != win.ERROR_PIPE_BUSY or nowMs() >= deadline) return error.ConnectFailed;
        _ = win.WaitNamedPipeW(name.ptr, 20);
    }
}

/// Go endpointForNativeHome. Returns the owned endpoint for native_home.
pub fn endpointForNativeHome(a: Allocator, native_home: []const u8) ![]u8 {
    if (comptime is_windows) {
        const canon = try canonicalNativeHome(a, native_home);
        defer a.free(canon);
        return pipeNameAlloc(a, canon);
    }
    return std.fs.path.join(a, &.{ native_home, "daemon.sock" });
}

/// Pipe name for an already canonical native home (Go endpointForNativeHome).
pub fn pipeNameAlloc(a: Allocator, canonical_home: []const u8) ![]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("dimcode:");
    h.update(canonical_home);
    var sum: [32]u8 = undefined;
    h.final(&sum);
    const hex = std.fmt.bytesToHex(sum[0..16].*, .lower);
    return std.fmt.allocPrint(a, "\\\\.\\pipe\\dim-rust-{s}", .{&hex});
}

/// Go canonicalNativeHome (Windows): the verbatim \\?\ path that Rust
/// std::fs::canonicalize produces.
fn canonicalNativeHome(a: Allocator, native_home: []const u8) ![]u8 {
    if (comptime !is_windows) unreachable;
    if (finalPathAlloc(a, native_home)) |p| return p else |_| {}
    const parent = std.fs.path.dirname(native_home) orelse "";
    if (parent.len > 0) {
        if (finalPathAlloc(a, parent)) |fp| {
            defer a.free(fp);
            return std.fs.path.join(a, &.{ fp, std.fs.path.basename(native_home) });
        } else |_| {}
    }
    return verbatimAlloc(a, native_home);
}

/// Adds the \\?\ (or \\?\UNC\) prefix to an absolute Windows path.
pub fn verbatimAlloc(a: Allocator, abs: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, abs, "\\\\?\\")) return a.dupe(u8, abs);
    if (std.mem.startsWith(u8, abs, "\\\\")) return std.fmt.allocPrint(a, "\\\\?\\UNC\\{s}", .{abs[2..]});
    return std.fmt.allocPrint(a, "\\\\?\\{s}", .{abs});
}

fn finalPathAlloc(a: Allocator, path: []const u8) ![]u8 {
    if (comptime !is_windows) unreachable;
    const w = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    defer a.free(w);
    const h = win.CreateFileW(w.ptr, 0, win.FILE_SHARE_ALL, null, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS, null);
    if (h == win.INVALID or h == 0) return error.FileNotFound;
    defer _ = win.CloseHandle(@ptrFromInt(h));
    var size: usize = 512;
    while (true) {
        const buf = try a.alloc(u16, size);
        defer a.free(buf);
        const n = win.GetFinalPathNameByHandleW(@ptrFromInt(h), buf.ptr, @intCast(buf.len), 0);
        if (n == 0) return error.FileNotFound;
        if (n < buf.len) return std.unicode.utf16LeToUtf8Alloc(a, buf[0..n]);
        size = n + 1;
    }
}

test "dim pipe name follows the dim-cli hash" {
    const a = std.testing.allocator;
    const name = try pipeNameAlloc(a, "\\\\?\\C:\\Users\\me\\kephal\\rust");
    defer a.free(name);
    try std.testing.expect(std.mem.startsWith(u8, name, "\\\\.\\pipe\\dim-rust-"));
    try std.testing.expectEqual(@as(usize, "\\\\.\\pipe\\dim-rust-".len + 32), name.len);
    const v = try verbatimAlloc(a, "\\\\srv\\share\\x");
    defer a.free(v);
    try std.testing.expectEqualStrings("\\\\?\\UNC\\srv\\share\\x", v);
}

test "dim unix endpoint is daemon.sock under the native home" {
    if (comptime is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const ep = try endpointForNativeHome(a, "/tmp/h/rust");
    defer a.free(ep);
    try std.testing.expectEqualStrings("/tmp/h/rust/daemon.sock", ep);
}
