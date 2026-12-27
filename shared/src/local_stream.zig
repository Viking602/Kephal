//! Cross-platform local stream transport for NDJSON sidecar IPC (browser-engine, daemon, GUI).
//! - POSIX (macOS/Linux/FreeBSD): native `AF_UNIX` `SOCK_STREAM` with `FD_CLOEXEC`, `0600` mode,
//!   and `MSG_NOSIGNAL`.
//! - Windows: per-user DACL Overlapped Named Pipes (`transport_win`), deterministically mapped
//!   from any arbitrary socket path so `std.Io.net.UnixAddress` (`error.AddressFamilyUnsupported`
//!   in Zig 0.17.1 on Windows) and 108-byte `sun_path` limits are avoided completely.
const std = @import("std");
const builtin = @import("builtin");
const unix = @import("transport_unix.zig");
const win = @import("transport_win.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

const SockAddrUn = if (builtin.os.tag == .macos) extern struct {
    len: u8,
    family: u8,
    path: [104]u8,
} else extern struct {
    family: u16,
    path: [108]u8,
};

fn makePosixSockAddr(path: []const u8) !struct { addr: SockAddrUn, len: std.c.socklen_t } {
    var addr: SockAddrUn = std.mem.zeroes(SockAddrUn);
    if (path.len == 0 or path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    addr.family = 1; // AF_UNIX
    const salen: std.c.socklen_t = @intCast(@offsetOf(SockAddrUn, "path") + path.len + 1);
    if (builtin.os.tag == .macos) addr.len = @intCast(salen);
    return .{ .addr = addr, .len = salen };
}

fn setCloexecPosix(fd: std.c.fd_t) void {
    if (comptime !is_windows) {
        _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }
}

/// Resolve the Windows named pipe path corresponding to a logical socket path.
pub fn windowsPipePathAlloc(a: Allocator, path: []const u8) ![]u8 {
    if (comptime !is_windows) return error.UnsupportedPlatform;
    const sid = try win.currentSid(a);
    defer a.free(sid);
    return win.pipePathForKey(a, sid, "kephal-ls", path);
}

const PosixServer = struct {
    a: Allocator,
    fd: std.c.fd_t,
    path: []u8,

    fn bind(a: Allocator, path: []const u8) !PosixServer {
        const owned = try a.dupe(u8, path);
        errdefer a.free(owned);
        const path_z = try a.dupeSentinel(u8, path, 0);
        defer a.free(path_z);
        _ = std.c.unlink(path_z.ptr);

        const fd = std.c.socket(1, 1, 0); // AF_UNIX, SOCK_STREAM
        if (fd < 0) return error.SocketCreateFailed;
        errdefer _ = std.c.close(fd);
        setCloexecPosix(fd);

        const sa = try makePosixSockAddr(path);
        if (std.c.bind(fd, @ptrCast(&sa.addr), sa.len) != 0) return error.SocketBindFailed;
        _ = std.c.chmod(path_z.ptr, 0o600);
        if (std.c.listen(fd, 128) != 0) return error.SocketListenFailed;

        return .{ .a = a, .fd = fd, .path = owned };
    }

    fn accept(self: *PosixServer) !std.c.fd_t {
        while (true) {
            const cfd = std.c.accept(self.fd, null, null);
            if (cfd >= 0) {
                setCloexecPosix(cfd);
                return cfd;
            }
            const e = std.c._errno().*;
            if (e == @backingInt(std.c.E.INTR)) continue;
            return error.AcceptFailed;
        }
    }

    fn close(self: *PosixServer) void {
        if (self.fd >= 0) {
            _ = std.c.shutdown(self.fd, 2);
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        if (self.a.dupeSentinel(u8, self.path, 0)) |z| {
            defer self.a.free(z);
            _ = std.c.unlink(z.ptr);
        } else |_| {}
        self.a.free(self.path);
    }
};

pub const Server = struct {
    inner: if (is_windows) win.Listener else PosixServer,

    pub fn bind(a: Allocator, path: []const u8) !Server {
        if (comptime is_windows) {
            const pipe_path = try windowsPipePathAlloc(a, path);
            defer a.free(pipe_path);
            return .{ .inner = try win.Listener.bindPipePath(a, pipe_path, false) };
        }
        return .{ .inner = try PosixServer.bind(a, path) };
    }

    pub fn accept(self: *Server) !Conn {
        if (comptime is_windows) {
            return .{ .inner = try self.inner.accept() };
        }
        return .{ .inner = try self.inner.accept() };
    }

    /// Wake accept() before joining its thread. Keep the path and listener
    /// storage alive until close() on the thread that owns the server.
    pub fn stopAccepting(self: *Server) void {
        if (comptime is_windows) {
            self.inner.close();
        } else if (std.c.shutdown(self.inner.fd, 2) != 0) {
            // Some Unix kernels require a peer to wake a listening socket.
            var peer = Conn.connect(self.inner.a, self.inner.path) catch return;
            peer.close();
        }
    }

    pub fn close(self: *Server) void {
        self.inner.close();
    }
};

/// Full-duplex local stream connection supporting concurrent reader and writer threads.
/// Callers must pass `*Conn` to threads and invoke `close()` only after all I/O threads exit;
/// invoke `shutdown()` from any thread to wake a blocked reader or writer.
pub const Conn = struct {
    inner: if (is_windows) win.PipeConn else std.c.fd_t,

    pub fn connect(a: Allocator, path: []const u8) !Conn {
        if (comptime is_windows) {
            const pipe_path = try windowsPipePathAlloc(a, path);
            defer a.free(pipe_path);
            return .{ .inner = try win.dialPipePath(a, pipe_path) };
        }
        const fd = std.c.socket(1, 1, 0);
        if (fd < 0) return error.SocketCreateFailed;
        errdefer _ = std.c.close(fd);
        setCloexecPosix(fd);
        const sa = try makePosixSockAddr(path);
        if (std.c.connect(fd, @ptrCast(&sa.addr), sa.len) != 0) return error.ConnectFailed;
        return .{ .inner = fd };
    }

    pub fn fromPosixFd(fd: if (is_windows) i32 else std.c.fd_t) Conn {
        if (comptime is_windows) @compileError("fromPosixFd is POSIX-only");
        return .{ .inner = fd };
    }

    /// Read at least 1 byte into `buf`, or return `0` on clean EOF / shutdown.
    pub fn readSome(self: *Conn, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        if (comptime is_windows) {
            return self.inner.readSome(buf);
        }
        while (true) {
            const rc = std.c.read(self.inner, buf.ptr, buf.len);
            if (rc < 0) {
                const e = std.c._errno().*;
                if (e == @backingInt(std.c.E.INTR)) continue;
                return error.IoReadFailed;
            }
            return @intCast(rc);
        }
    }

    pub fn writeAll(self: *Conn, buf: []const u8) !void {
        if (buf.len == 0) return;
        if (comptime is_windows) {
            return self.inner.writeAll(buf);
        }
        return unix.writeAll(self.inner, buf);
    }

    /// Unblock any concurrent `readSome` / `writeAll` without freeing the underlying handle.
    pub fn shutdown(self: *Conn) void {
        if (comptime is_windows) {
            self.inner.cancelIo();
        } else {
            unix.shutdownReadWrite(self.inner);
        }
    }

    pub fn close(self: *Conn) void {
        if (comptime is_windows) {
            self.inner.close();
        } else {
            unix.closeFd(self.inner);
            self.inner = -1;
        }
    }
};

/// Buffered `\n`-delimited line reader over a `*Conn`.
/// Returned slices remain valid until the next `nextLine()` or `deinit()` call.
pub const LineReader = struct {
    a: Allocator,
    conn: *Conn,
    max_line_bytes: usize,
    buf: std.ArrayList(u8) = .empty,
    consumed: usize = 0,

    pub fn init(a: Allocator, conn: *Conn, max_line_bytes: usize) LineReader {
        return .{ .a = a, .conn = conn, .max_line_bytes = max_line_bytes };
    }

    pub fn deinit(self: *LineReader) void {
        self.buf.deinit(self.a);
    }

    pub fn nextLine(self: *LineReader) !?[]const u8 {
        if (self.consumed > 0) {
            const rem = self.buf.items.len - self.consumed;
            if (rem > 0) {
                std.mem.copyForwards(u8, self.buf.items[0..rem], self.buf.items[self.consumed..]);
            }
            // Release exceptional one-off replies instead of pinning their
            // capacity in a long-lived control connection.
            if (self.buf.capacity > 1024 * 1024)
                self.buf.shrinkAndFree(self.a, rem)
            else
                self.buf.shrinkRetainingCapacity(rem);
            self.consumed = 0;
        }

        var tmp: [8192]u8 = undefined;
        var scanned: usize = 0;
        while (true) {
            // Large CDP replies span many reads. Only scan each byte once.
            if (std.mem.indexOfScalarPos(u8, self.buf.items, scanned, '\n')) |nl| {
                if (nl > self.max_line_bytes) return error.StreamTooLong;
                self.consumed = nl + 1;
                return self.buf.items[0..nl];
            }
            scanned = self.buf.items.len;
            // A line exactly at the limit may have its LF in the next read.
            if (self.buf.items.len > self.max_line_bytes) return error.StreamTooLong;
            const n = try self.conn.readSome(&tmp);
            if (n == 0) {
                if (self.buf.items.len > 0) {
                    const len = self.buf.items.len;
                    self.consumed = len;
                    return self.buf.items[0..len];
                }
                return null;
            }
            try self.buf.appendSlice(self.a, tmp[0..n]);
        }
    }

    /// Recover after StreamTooLong without buffering the rest of that line.
    pub fn discardLongLine(self: *LineReader) !void {
        // A single read can include the oversized line's LF and later
        // replies. Preserve them and compact on the next nextLine() call.
        if (std.mem.indexOfScalar(u8, self.buf.items, '\n')) |nl| {
            self.consumed = nl + 1;
            return;
        }
        self.buf.clearAndFree(self.a);
        self.consumed = 0;
        var tmp: [8192]u8 = undefined;
        while (true) {
            const n = try self.conn.readSome(&tmp);
            if (n == 0) return;
            if (std.mem.indexOfScalar(u8, tmp[0..n], '\n')) |nl| {
                return self.buf.appendSlice(self.a, tmp[nl + 1 .. n]);
            }
        }
    }
};

test "local_stream server and multiple concurrent clients exchange NDJSON lines" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    const path = if (comptime is_windows)
        try std.fmt.allocPrint(a, "C:\\Temp\\kephal-test-{s}\\browser\\engine.sock", .{hex})
    else
        try std.fmt.allocPrint(a, "/tmp/kephal-ls-test-{s}.sock", .{hex});
    defer a.free(path);

    var srv = try Server.bind(a, path);
    defer srv.close();

    const EchoServer = struct {
        srv: *Server,
        a: Allocator,

        fn run(ctx: *@This()) void {
            var count: usize = 0;
            while (count < 2) : (count += 1) {
                var c = ctx.srv.accept() catch return;
                defer c.close();
                var lr = LineReader.init(ctx.a, &c, 64 * 1024);
                defer lr.deinit();
                while (lr.nextLine() catch null) |line| {
                    c.writeAll(line) catch break;
                    c.writeAll("\n") catch break;
                    if (std.mem.eql(u8, line, "bye")) break;
                }
            }
        }
    };
    var echo_ctx: EchoServer = .{ .srv = &srv, .a = a };
    const th = try std.Thread.spawn(.{}, EchoServer.run, .{&echo_ctx});
    defer th.join();

    // Client 1 (control) + Client 2 (surface) sequentially through the same server.
    for ([_][]const u8{ "{\"type\":\"hello\",\"role\":\"control\"}", "{\"type\":\"hello\",\"role\":\"surface\"}" }) |hello| {
        var client = try Conn.connect(a, path);
        defer client.close();
        var lr = LineReader.init(a, &client, 8 * 1024);
        defer lr.deinit();
        try client.writeAll(hello);
        var large: [20000]u8 = undefined;
        @memset(&large, 'x');
        try client.writeAll("\n");
        try client.writeAll(&large);
        try client.writeAll("\nbye\n");
        const first = (try lr.nextLine()) orelse return error.UnexpectedEof;
        try std.testing.expectEqualStrings(hello, first);
        try std.testing.expectError(error.StreamTooLong, lr.nextLine());
        try lr.discardLongLine();
        const second = (try lr.nextLine()) orelse return error.UnexpectedEof;
        try std.testing.expectEqualStrings("bye", second);
    }
}

test "local_stream shutdown unblocks concurrent reader thread cleanly" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    const path = if (comptime is_windows)
        try std.fmt.allocPrint(a, "C:\\Temp\\kephal-shut-{s}.sock", .{hex})
    else
        try std.fmt.allocPrint(a, "/tmp/kephal-ls-shut-{s}.sock", .{hex});
    defer a.free(path);

    var srv = try Server.bind(a, path);
    defer srv.close();

    var accepted: ?Conn = null;
    const Acc = struct {
        srv: *Server,
        out: *?Conn,
        fn run(ctx: *@This()) void {
            ctx.out.* = ctx.srv.accept() catch null;
        }
    };
    var acc: Acc = .{ .srv = &srv, .out = &accepted };
    const ath = try std.Thread.spawn(.{}, Acc.run, .{&acc});

    var client = try Conn.connect(a, path);
    ath.join();
    defer if (accepted) |*c| c.close();
    defer client.close();

    const Reader = struct {
        conn: *Conn,
        done: std.atomic.Value(bool) = .init(false),
        fn run(ctx: *@This()) void {
            var buf: [64]u8 = undefined;
            _ = ctx.conn.readSome(&buf) catch {};
            ctx.done.store(true, .release);
        }
    };
    var reader: Reader = .{ .conn = &client };
    const rth = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    io.sleep(.fromMilliseconds(30), .awake) catch {};
    client.shutdown();
    rth.join();
    try std.testing.expect(reader.done.load(.acquire));
    // The peer is still open. A read started after shutdown must also finish.
    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try client.readSome(&buf));
    if (is_windows) try std.testing.expectError(error.BrokenPipe, client.writeAll("x"));
}

test "local_stream enforces the line budget even when the delimiter and next reply arrive in one read" {
    // Preload one read so the result is independent of OS pipe fragmentation.
    var conn: Conn = undefined;
    var reader = LineReader.init(std.testing.allocator, &conn, 3);
    defer reader.deinit();
    try reader.buf.appendSlice(reader.a, "abc\nabcd\nok\n");
    try std.testing.expectEqualStrings("abc", (try reader.nextLine()).?);
    try std.testing.expectError(error.StreamTooLong, reader.nextLine());
    try reader.discardLongLine();
    try std.testing.expectEqualStrings("ok", (try reader.nextLine()).?);
}
