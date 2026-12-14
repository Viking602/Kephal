//! SOCKS5 client handshake (RFC 1928) with optional username/password
//! authentication (RFC 1929). The outbound WebSocket client uses it to open a
//! tunnel through a socks5:// or socks5h:// application proxy. libcurl does
//! the same for HTTP requests itself.
//!
//! - socks5://  the client resolves the target host and sends an IP address.
//! - socks5h:// the client sends the host name, and the proxy resolves it.

const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;

pub const Kind = enum { socks5, socks5h };

/// The SOCKS kind of a proxy URL scheme, or null for other schemes.
pub fn kindOf(scheme: []const u8) ?Kind {
    if (std.ascii.eqlIgnoreCase(scheme, "socks5")) return .socks5;
    if (std.ascii.eqlIgnoreCase(scheme, "socks5h")) return .socks5h;
    return null;
}

/// The default port of a SOCKS proxy.
pub const default_port: u16 = 1080;

pub const Target = union(enum) {
    /// Address type 3: the proxy resolves the name.
    name: []const u8,
    /// Address type 1 or 4.
    ip: net.IpAddress,
};

pub const Credentials = struct {
    user: []const u8 = "",
    pass: []const u8 = "",
};

pub const Error = error{
    /// The proxy did not answer as a SOCKS5 server, refused the CONNECT, or the connection failed.
    ProxyConnectFailed,
    /// The proxy needs credentials, or rejected the credentials.
    ProxyAuthFailed,
    /// A host name or a credential is longer than 255 bytes.
    InvalidUrl,
};

/// Runs the greeting, the optional authentication and the CONNECT request.
/// After a successful return the stream is a raw tunnel to the target.
pub fn handshake(r: *std.Io.Reader, w: *std.Io.Writer, target: Target, port: u16, cred: Credentials) Error!void {
    if (cred.user.len > 255 or cred.pass.len > 255) return error.InvalidUrl;
    const use_auth = cred.user.len > 0;
    // Greeting: version 5, then the offered methods (0 = none, 2 = username/password).
    const greeting: []const u8 = if (use_auth) &.{ 5, 2, 0, 2 } else &.{ 5, 1, 0 };
    w.writeAll(greeting) catch return error.ProxyConnectFailed;
    w.flush() catch return error.ProxyConnectFailed;
    const sel = r.takeArray(2) catch return error.ProxyConnectFailed;
    if (sel[0] != 5) return error.ProxyConnectFailed;
    switch (sel[1]) {
        0 => {},
        2 => {
            if (!use_auth) return error.ProxyAuthFailed;
            writeAuth(w, cred) catch return error.ProxyConnectFailed;
            const ar = r.takeArray(2) catch return error.ProxyConnectFailed;
            if (ar[1] != 0) return error.ProxyAuthFailed;
        },
        0xFF => return error.ProxyAuthFailed,
        else => return error.ProxyConnectFailed,
    }
    switch (target) {
        .name => |n| if (n.len == 0 or n.len > 255) return error.InvalidUrl,
        .ip => {},
    }
    writeConnect(w, target, port) catch return error.ProxyConnectFailed;
    const head = r.takeArray(4) catch return error.ProxyConnectFailed;
    if (head[0] != 5 or head[1] != 0) return error.ProxyConnectFailed;
    // Skip the bound address and port.
    const addr_len: usize = switch (head[3]) {
        1 => 4,
        4 => 16,
        3 => r.takeByte() catch return error.ProxyConnectFailed,
        else => return error.ProxyConnectFailed,
    };
    r.discardAll(addr_len + 2) catch return error.ProxyConnectFailed;
}

fn writeAuth(w: *std.Io.Writer, cred: Credentials) std.Io.Writer.Error!void {
    try w.writeAll(&.{ 1, @intCast(cred.user.len) });
    try w.writeAll(cred.user);
    try w.writeByte(@intCast(cred.pass.len));
    try w.writeAll(cred.pass);
    try w.flush();
}

fn writeConnect(w: *std.Io.Writer, target: Target, port: u16) std.Io.Writer.Error!void {
    try w.writeAll(&.{ 5, 1, 0 });
    switch (target) {
        .name => |n| {
            try w.writeAll(&.{ 3, @intCast(n.len) });
            try w.writeAll(n);
        },
        .ip => |ip| switch (ip) {
            .ip4 => |a4| {
                try w.writeByte(1);
                try w.writeAll(&a4.bytes);
            },
            .ip6 => |a6| {
                try w.writeByte(4);
                try w.writeAll(&a6.bytes);
            },
        },
    }
    try w.writeAll(&.{ @intCast(port >> 8), @intCast(port & 0xff) });
    try w.flush();
}

/// Resolves a host for socks5:// (local resolution). An IP literal is used as is.
pub fn resolveFirst(io: std.Io, host: []const u8) error{ InvalidUrl, UnknownHostName }!net.IpAddress {
    const bare = if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    if (net.IpAddress.parse(bare, 0)) |ip| return ip else |_| {}
    const hn = net.HostName.init(bare) catch return error.InvalidUrl;
    var buf: [16]net.HostName.LookupResult = undefined;
    var q: std.Io.Queue(net.HostName.LookupResult) = .init(&buf);
    hn.lookup(io, &q, .{ .port = 0 }) catch return error.UnknownHostName;
    while (q.getOneUncancelable(io)) |res| switch (res) {
        .address => |ip| return ip,
        .canonical_name => {},
    } else |_| {}
    return error.UnknownHostName;
}

// -- Fake SOCKS5 server for tests ----------------------------------------------

/// A one-connection-at-a-time SOCKS5 server on 127.0.0.1 for tests (POSIX only).
/// It records the CONNECT request, then relays every tunnel to
/// 127.0.0.1:target_port, whatever target the client asked for.
pub const FakeServer = struct {
    target_port: u16,
    /// When not empty, the server requires username/password authentication.
    user: []const u8 = "",
    pass: []const u8 = "",

    port: u16 = 0,
    /// Address type of the last CONNECT request (1 = IPv4, 3 = name, 4 = IPv6).
    /// Read the recorded fields only after stop().
    atyp: u8 = 0,
    name_buf: [256]u8 = undefined,
    name_len: usize = 0,
    ip4: [4]u8 = .{ 0, 0, 0, 0 },
    req_port: u16 = 0,
    tunnels: u32 = 0,

    server: net.Server = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    active_fd: std.atomic.Value(i32) = .init(-1),
    thread: ?std.Thread = null,

    pub fn start(self: *FakeServer) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
        self.server = try addr.listen(io, .{});
        errdefer self.server.deinit(io);
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    /// Stops the accept loop. Safe to call more than once.
    pub fn stop(self: *FakeServer) void {
        const th = self.thread orelse return;
        self.thread = null;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.stopping.store(true, .release);
        const cur = self.active_fd.load(.acquire);
        if (cur >= 0) _ = std.c.shutdown(cur, std.c.SHUT.RDWR);
        // On Darwin, shutdown() on a listening socket does not wake accept().
        // Open a loopback wake connection just like LoopbackServer.stop().
        if (builtin.os.tag != .linux or std.c.shutdown(self.server.socket.handle, std.c.SHUT.RDWR) != 0) {
            const addr: net.IpAddress = .{ .ip4 = .loopback(self.port) };
            if (addr.connect(io, .{ .mode = .stream })) |wake| wake.close(io) else |_| {}
        }
        th.join();
        self.server.deinit(io);
    }

    pub fn name(self: *const FakeServer) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn loop(self: *FakeServer) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        while (!self.stopping.load(.acquire)) {
            const s = self.server.accept(io) catch {
                if (self.stopping.load(.acquire)) return;
                continue;
            };
            defer s.close(io);
            if (self.stopping.load(.acquire)) return;
            self.serve(s.socket.handle);
        }
    }

    fn serve(self: *FakeServer, fd: std.c.fd_t) void {
        var b: [256]u8 = undefined;
        if (!readAll(fd, b[0..2]) or b[0] != 5) return;
        const n_methods = b[1];
        if (!readAll(fd, b[0..n_methods])) return;
        const want: u8 = if (self.user.len > 0) 2 else 0;
        if (std.mem.indexOfScalar(u8, b[0..n_methods], want) == null) {
            _ = writeAll(fd, &.{ 5, 0xFF });
            return;
        }
        if (!writeAll(fd, &.{ 5, want })) return;
        if (want == 2) {
            var user: [255]u8 = undefined;
            var pass: [255]u8 = undefined;
            if (!readAll(fd, b[0..2]) or b[0] != 1) return;
            const ulen = b[1];
            if (!readAll(fd, user[0..ulen]) or !readAll(fd, b[0..1])) return;
            const plen = b[0];
            if (!readAll(fd, pass[0..plen])) return;
            const ok = std.mem.eql(u8, user[0..ulen], self.user) and std.mem.eql(u8, pass[0..plen], self.pass);
            _ = writeAll(fd, &.{ 1, if (ok) 0 else 1 });
            if (!ok) return;
        }
        if (!readAll(fd, b[0..4]) or b[0] != 5 or b[1] != 1) return;
        self.atyp = b[3];
        switch (b[3]) {
            1 => if (!readAll(fd, &self.ip4)) return,
            3 => {
                if (!readAll(fd, b[0..1])) return;
                const len = b[0];
                if (!readAll(fd, self.name_buf[0..len])) return;
                self.name_len = len;
            },
            4 => if (!readAll(fd, b[0..16])) return,
            else => return,
        }
        var pb: [2]u8 = undefined;
        if (!readAll(fd, &pb)) return;
        self.req_port = (@as(u16, pb[0]) << 8) | pb[1];
        const io = std.Io.Threaded.global_single_threaded.io();
        const up_addr: net.IpAddress = .{ .ip4 = .loopback(self.target_port) };
        const up = up_addr.connect(io, .{ .mode = .stream }) catch {
            // Reply 5: connection refused.
            _ = writeAll(fd, &.{ 5, 5, 0, 1, 0, 0, 0, 0, 0, 0 });
            return;
        };
        defer up.close(io);
        // Bound address as a name, to exercise the variable-length reply.
        if (!writeAll(fd, &.{ 5, 0, 0, 3, 4, 'f', 'a', 'k', 'e', 0x04, 0x38 })) return;
        self.tunnels += 1;
        self.active_fd.store(fd, .release);
        defer self.active_fd.store(-1, .release);
        self.relay(fd, up.socket.handle);
    }

    fn relay(self: *FakeServer, a_fd: std.c.fd_t, b_fd: std.c.fd_t) void {
        var buf: [16384]u8 = undefined;
        var idle_ms: i32 = 0;
        while (!self.stopping.load(.acquire)) {
            var fds = [_]std.c.pollfd{
                .{ .fd = a_fd, .events = std.c.POLL.IN, .revents = 0 },
                .{ .fd = b_fd, .events = std.c.POLL.IN, .revents = 0 },
            };
            const rc = std.c.poll(&fds, fds.len, 50);
            if (rc < 0) return;
            if (rc == 0) {
                idle_ms += 50;
                if (idle_ms >= 10_000) return;
                continue;
            }
            idle_ms = 0;
            for (fds, 0..) |p, i| {
                if (p.revents == 0) continue;
                const src = if (i == 0) a_fd else b_fd;
                const dst = if (i == 0) b_fd else a_fd;
                const n = std.c.read(src, &buf, buf.len);
                if (n <= 0) return;
                if (!writeAll(dst, buf[0..@intCast(n)])) return;
            }
        }
    }

    fn readAll(fd: std.c.fd_t, buf: []u8) bool {
        var off: usize = 0;
        while (off < buf.len) {
            const n = std.c.read(fd, buf[off..].ptr, buf.len - off);
            if (n <= 0) return false;
            off += @intCast(n);
        }
        return true;
    }

    fn writeAll(fd: std.c.fd_t, buf: []const u8) bool {
        var off: usize = 0;
        while (off < buf.len) {
            const n = std.c.write(fd, buf[off..].ptr, buf.len - off);
            if (n <= 0) return false;
            off += @intCast(n);
        }
        return true;
    }
};

// -- Tests ----------------------------------------------------------------------

const t = std.testing;

/// Echo server: sends back what it reads, until the client closes.
const Echo = struct {
    server: net.Server,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread,

    fn start(self: *Echo) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.stopping = .init(false);
        const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
        self.server = try addr.listen(io, .{});
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Echo) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const s = self.server.accept(io) catch return;
        defer s.close(io);
        if (self.stopping.load(.acquire)) return;
        var buf: [256]u8 = undefined;
        while (true) {
            const n = std.c.read(s.socket.handle, &buf, buf.len);
            if (n <= 0) return;
            if (!FakeServer.writeAll(s.socket.handle, buf[0..@intCast(n)])) return;
        }
    }

    fn stop(self: *Echo) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.stopping.store(true, .release);
        if (builtin.os.tag != .linux or std.c.shutdown(self.server.socket.handle, std.c.SHUT.RDWR) != 0) {
            const addr: net.IpAddress = .{ .ip4 = .loopback(self.port) };
            if (addr.connect(io, .{ .mode = .stream })) |wake| wake.close(io) else |_| {}
        }
        self.thread.join();
        self.server.deinit(io);
    }
};

/// Connects to the fake proxy and runs the client handshake.
fn dialThrough(proxy_port: u16, target: Target, port: u16, cred: Credentials) !net.Stream {
    const io = std.Io.Threaded.global_single_threaded.io();
    const addr: net.IpAddress = .{ .ip4 = .loopback(proxy_port) };
    const s = try addr.connect(io, .{ .mode = .stream });
    errdefer s.close(io);
    var rbuf: [64]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var r = s.reader(io, &rbuf);
    var w = s.writer(io, &wbuf);
    try handshake(&r.interface, &w.interface, target, port, cred);
    // The server sends nothing after its reply until the client writes.
    try t.expectEqual(@as(usize, 0), r.interface.bufferedLen());
    return s;
}

test "socks5 handshake: IPv4 target with username/password, then a raw tunnel" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var echo: Echo = undefined;
    try echo.start();
    defer echo.stop();
    var fake: FakeServer = .{ .target_port = echo.port, .user = "alice", .pass = "s3cret" };
    try fake.start();
    defer fake.stop();

    const io = std.Io.Threaded.global_single_threaded.io();
    const ip = try resolveFirst(io, "127.0.0.1");
    const s = try dialThrough(fake.port, .{ .ip = ip }, 8443, .{ .user = "alice", .pass = "s3cret" });
    defer s.close(io);
    try t.expect(FakeServer.writeAll(s.socket.handle, "ping"));
    var got: [4]u8 = undefined;
    try t.expect(FakeServer.readAll(s.socket.handle, &got));
    try t.expectEqualStrings("ping", &got);

    fake.stop();
    try t.expectEqual(@as(u8, 1), fake.atyp);
    try t.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &fake.ip4);
    try t.expectEqual(@as(u16, 8443), fake.req_port);
    try t.expectEqual(@as(u32, 1), fake.tunnels);
}

test "socks5 handshake: wrong or missing credentials fail with ProxyAuthFailed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fake: FakeServer = .{ .target_port = 1, .user = "alice", .pass = "s3cret" };
    try fake.start();
    defer fake.stop();
    try t.expectError(error.ProxyAuthFailed, dialThrough(fake.port, .{ .name = "example.com" }, 80, .{ .user = "alice", .pass = "nope" }));
    try t.expectError(error.ProxyAuthFailed, dialThrough(fake.port, .{ .name = "example.com" }, 80, .{}));
}

test "socks5 handshake: a refused CONNECT fails with ProxyConnectFailed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Port 1 on loopback has no listener, so the fake proxy replies "refused".
    var fake: FakeServer = .{ .target_port = 1 };
    try fake.start();
    defer fake.stop();
    try t.expectError(error.ProxyConnectFailed, dialThrough(fake.port, .{ .name = "example.com" }, 80, .{}));
    fake.stop();
    try t.expectEqual(@as(u8, 3), fake.atyp);
    try t.expectEqualStrings("example.com", fake.name());
}

test "socks5 kindOf and resolveFirst" {
    try t.expectEqual(Kind.socks5, kindOf("SOCKS5").?);
    try t.expectEqual(Kind.socks5h, kindOf("socks5h").?);
    try t.expect(kindOf("socks4") == null);
    try t.expect(kindOf("http") == null);
    const io = std.Io.Threaded.global_single_threaded.io();
    const v6 = try resolveFirst(io, "[::1]");
    try t.expect(v6 == .ip6);
    const long_user: [256]u8 = @splat('x');
    try t.expectError(error.InvalidUrl, handshake(undefined, undefined, .{ .name = "" }, 80, .{ .user = &long_user }));
}
