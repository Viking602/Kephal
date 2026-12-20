//! Benchmark-only OpenSSL 3.5+ QUIC ABI. Client and reference use one
//! authenticated connection each and a new bidirectional stream per echo.
const std = @import("std");
const Client = @import("shared").HttpClient;
const Bench = @This();
const Ptr = *anyopaque;
const Str = []const u8;
const host = "http-test.invalid";
const alpn = "kephal-echo";

const Library = if (@import("builtin").os.tag == .windows) struct {
    handle: Ptr,

    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?Ptr, u32) callconv(.winapi) ?Ptr;
    extern "kernel32" fn GetProcAddress(Ptr, [*:0]const u8) callconv(.winapi) ?Ptr;
    extern "kernel32" fn FreeLibrary(Ptr) callconv(.winapi) c_int;

    fn open(path: Str) !Library {
        if (!std.fs.path.isAbsolute(path)) return error.ExpectedAbsolutePath;
        const a = std.heap.page_allocator;
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
        defer a.free(wide);
        // Only search the chosen DLL directory and System32.
        return .{ .handle = LoadLibraryExW(wide, null, 0x900) orelse return error.OpenSSLUnavailable };
    }

    fn lookup(self: *Library, comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(self.handle, name.ptr) orelse return null));
    }

    fn close(self: *Library) void {
        _ = FreeLibrary(self.handle);
    }
} else std.DynLib;

const Timeout = extern struct { seconds: c_long, micros: c_long };
const Poll = extern struct {
    kind: u32 = 2, // BIO_POLL_DESCRIPTOR_TYPE_SSL
    stream: Ptr,
    events: u64 = 0x50, // SSL_POLL_EVENT_RE
    revents: u64 = 0,
};

const CloseInfo = extern struct {
    code: u64,
    frame: u64,
    reason: ?[*]const u8,
    len: usize,
    flags: u32,
};

const Api = struct {
    SSL_get_conn_close_info: *const fn (Ptr, *CloseInfo, usize) callconv(.c) c_int,
    SSL_handle_events: *const fn (Ptr) callconv(.c) c_int,
    SSL_poll: *const fn ([*]Poll, usize, usize, *const Timeout, u64, *usize) callconv(.c) c_int,
    SSL_set_blocking_mode: *const fn (Ptr, c_int) callconv(.c) c_int,
    BIO_socket: *const fn (c_int, c_int, c_int, c_int) callconv(.c) c_int,
    BIO_closesocket: *const fn (c_int) callconv(.c) c_int,
    BIO_ADDR_new: *const fn () callconv(.c) ?Ptr,
    BIO_ADDR_rawmake: *const fn (Ptr, c_int, *const anyopaque, usize, u16) callconv(.c) c_int,
    BIO_ADDR_free: *const fn (Ptr) callconv(.c) void,
    ERR_get_error: *const fn () callconv(.c) c_ulong,
    ERR_error_string_n: *const fn (c_ulong, [*]u8, usize) callconv(.c) void,
    OSSL_QUIC_client_method: *const fn () callconv(.c) Ptr,
    SSL_CTX_new: *const fn (Ptr) callconv(.c) ?Ptr,
    SSL_CTX_load_verify_locations: *const fn (Ptr, [*:0]const u8, ?[*:0]const u8) callconv(.c) c_int,
    SSL_CTX_free: *const fn (Ptr) callconv(.c) void,
    SSL_new: *const fn (Ptr) callconv(.c) ?Ptr,
    SSL_set_fd: *const fn (Ptr, c_int) callconv(.c) c_int,
    SSL_set1_initial_peer_addr: *const fn (Ptr, Ptr) callconv(.c) c_int,
    SSL_set_verify: *const fn (Ptr, c_int, ?Ptr) callconv(.c) void,
    SSL_set1_host: *const fn (Ptr, [*:0]const u8) callconv(.c) c_int,
    SSL_ctrl: *const fn (Ptr, c_int, c_long, *const anyopaque) callconv(.c) c_long,
    SSL_set_alpn_protos: *const fn (Ptr, [*]const u8, c_uint) callconv(.c) c_int,
    SSL_get0_alpn_selected: *const fn (Ptr, *?[*]const u8, *c_uint) callconv(.c) void,
    SSL_set_default_stream_mode: *const fn (Ptr, u32) callconv(.c) c_int,
    SSL_connect: *const fn (Ptr) callconv(.c) c_int,
    SSL_shutdown_ex: *const fn (Ptr, u64, ?Ptr, usize) callconv(.c) c_int,
    SSL_free: *const fn (Ptr) callconv(.c) void,
    SSL_new_stream: *const fn (Ptr, u64) callconv(.c) ?Ptr,
    SSL_write_ex2: *const fn (Ptr, [*]const u8, usize, u64, *usize) callconv(.c) c_int,
    SSL_read_ex: *const fn (Ptr, [*]u8, usize, *usize) callconv(.c) c_int,
    SSL_get_error: *const fn (Ptr, c_int) callconv(.c) c_int,

    fn load(comptime Symbols: type, crypto: *Library, ssl: *Library) !Symbols {
        var api: Symbols = undefined;
        inline for (@typeInfo(Symbols).@"struct".field_names, @typeInfo(Symbols).@"struct".field_types) |name, T| {
            const lib = if (comptime std.mem.startsWith(u8, name, "BIO_") or std.mem.startsWith(u8, name, "ERR_")) crypto else ssl;
            @field(api, name) = lib.lookup(T, name) orelse {
                std.debug.print("Missing OpenSSL QUIC symbol {s}\n", .{name});
                return error.OpenSSLUnavailable;
            };
        }
        return api;
    }

    fn fail(a: Api) error{OpenSSLFailed} {
        var buf: [256]u8 = @splat(0);
        a.ERR_error_string_n(a.ERR_get_error(), &buf, buf.len);
        std.debug.print("OpenSSL QUIC {s}\n", .{std.mem.sliceTo(&buf, 0)});
        return error.OpenSSLFailed;
    }
};

api: Api,
ssl: Library,
crypto: Library,
conn: Ptr,
fd: c_int,
q: *Client.Quic,
next_id: u64 = 0,

// Match the transport's socket buffer requests. The OS may clamp either
// request, in which case both stacks use the platform limit.
fn configureSocket(fd: c_int) void {
    const capacity: c_int = 1 << 20;
    if (@import("builtin").os.tag == .windows) {
        const ws = std.os.windows.ws2_32;
        const win = struct {
            extern "ws2_32" fn setsockopt(usize, i32, i32, *const anyopaque, i32) callconv(.winapi) i32;
        };
        _ = win.setsockopt(@intCast(fd), ws.SOL.SOCKET, ws.SO.RCVBUF, &capacity, @sizeOf(c_int));
        _ = win.setsockopt(@intCast(fd), ws.SOL.SOCKET, ws.SO.SNDBUF, &capacity, @sizeOf(c_int));
    } else {
        const posix = std.posix;
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVBUF, std.mem.asBytes(&capacity)) catch {};
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDBUF, std.mem.asBytes(&capacity)) catch {};
    }
}

fn loopback(a: Api, port: u16) !Ptr {
    const dest = a.BIO_ADDR_new() orelse return a.fail();
    errdefer a.BIO_ADDR_free(dest);
    const ip = [4]u8{ 127, 0, 0, 1 };
    if (a.BIO_ADDR_rawmake(dest, 2, &ip, 4, std.mem.nativeToBig(u16, port)) != 1) return a.fail();
    return dest;
}

fn socket(a: Api) !c_int {
    const fd = a.BIO_socket(2, 2, 17, 8);
    if (fd < 0) return a.fail();
    configureSocket(fd);
    return fd;
}

pub fn init(client: *Client, address: std.Io.net.IpAddress, crypto_name: Str, ssl_name: Str) !Bench {
    var crypto = try Library.open(crypto_name);
    errdefer crypto.close();
    var ssl = try Library.open(ssl_name);
    errdefer ssl.close();
    const a = try Api.load(Api, &crypto, &ssl);
    const ctx = a.SSL_CTX_new(a.OSSL_QUIC_client_method()) orelse return a.fail();
    defer a.SSL_CTX_free(ctx);
    if (a.SSL_CTX_load_verify_locations(ctx, "ca.pem", null) != 1) return a.fail();
    const port = address.getPort();
    const dest = try loopback(a, port);
    defer a.BIO_ADDR_free(dest);
    const fd = try socket(a);
    errdefer _ = a.BIO_closesocket(fd);
    const conn = a.SSL_new(ctx) orelse return a.fail();
    errdefer a.SSL_free(conn);
    a.SSL_set_verify(conn, 1, null); // SSL_VERIFY_PEER
    const offer = [_]u8{alpn.len} ++ alpn.*;
    if (a.SSL_set_fd(conn, fd) != 1 or a.SSL_set1_initial_peer_addr(conn, dest) != 1 or
        a.SSL_set1_host(conn, host) != 1 or a.SSL_ctrl(conn, 55, 0, host) != 1 or
        a.SSL_set_alpn_protos(conn, &offer, offer.len) != 0 or
        a.SSL_set_default_stream_mode(conn, 0) != 1 or a.SSL_connect(conn) != 1) return a.fail();
    var chosen: ?[*]const u8 = null;
    var len: c_uint = 0;
    a.SSL_get0_alpn_selected(conn, &chosen, &len);
    if (chosen == null or !std.mem.eql(u8, chosen.?[0..len], alpn)) return error.ProtocolMismatch;
    const q = try client.quic(.{ .host = host, .address = address, .port = port, .alpn = alpn });
    return .{ .crypto = crypto, .ssl = ssl, .api = a, .conn = conn, .fd = fd, .q = q };
}

pub fn deinit(b: *Bench) void {
    b.q.destroy(0);
    _ = b.api.SSL_shutdown_ex(b.conn, 1, null, 0);
    b.api.SSL_free(b.conn);
    _ = b.api.BIO_closesocket(b.fd);
    b.ssl.close();
    b.crypto.close();
}

// Service replies in readiness order. Blocking on stream zero while the
// connection's flow control window is full can starve the rest of a burst.
const immediate: Timeout = .{ .seconds = 0, .micros = 0 };

fn readStream(a: *const Api, stream: Ptr, buf: []u8, n: *usize) !bool {
    while (n.* < buf.len) {
        const dst = buf[n.*..];
        var received: usize = 0;
        const rc = a.SSL_read_ex(stream, dst.ptr, dst.len, &received);
        if (rc != 1) return switch (a.SSL_get_error(stream, rc)) {
            2, 3 => false, // WANT_READ or WANT_WRITE
            6 => true, // ZERO_RETURN, peer sent FIN
            else => a.fail(),
        };
        if (received == 0) return error.InvalidResponse;
        n.* += received;
    }
    // Each receive buffer includes a guard byte after the largest payload.
    return error.InvalidResponse;
}

// Give OpenSSL the same bounded opportunity to avoid a kernel wait as the
// direct QUIC client. A nonblocking SSL_poll also services protocol events.
fn readyStreams(b: *Bench, pending: []Poll) !void {
    const a = &b.api;
    const io = b.q.client.io;
    const us = b.q.burstWaitUs();
    var ready: usize = 0;
    if (us != 0) {
        const began = std.Io.Clock.awake.now(io);
        for (0..512) |_| {
            if (a.SSL_poll(pending.ptr, pending.len, @sizeOf(Poll), &immediate, 0, &ready) != 1) return a.fail();
            if (ready != 0) return;
            if (began.untilNow(io, .awake).nanoseconds >= @as(u64, us) * std.time.ns_per_us) break;
            for (0..16) |_| std.atomic.spinLoopHint();
        }
    }
    const limit: Timeout = .{ .seconds = 5, .micros = 0 };
    if (a.SSL_poll(pending.ptr, pending.len, @sizeOf(Poll), &limit, 0, &ready) != 1) return a.fail();
    if (ready == 0) return error.OpenSSLTimeout;
}

fn native(b: *Bench, payload: Str, slots: anytype) !void {
    const a = b.api;
    errdefer {
        var info: CloseInfo = undefined;
        if (a.SSL_get_conn_close_info(b.conn, &info, @sizeOf(CloseInfo)) == 1) {
            const reason = if (info.reason) |msg| msg[0..info.len] else "";
            std.debug.print("QUIC close {d} frame {d} flags {d} {s}\n", .{ info.code, info.frame, info.flags, reason });
        }
    }
    var pending: [32]Poll = undefined;
    var indices: [32]usize = undefined;
    var count: usize = 0;
    defer for (pending[0..count]) |p| a.SSL_free(p.stream);
    for (slots, 0..) |*slot, index| {
        slot.len = 0;
        const st = a.SSL_new_stream(b.conn, 0) orelse return a.fail();
        pending[count] = .{ .stream = st };
        indices[count] = index;
        count += 1;
        var written: usize = 0;
        if (a.SSL_write_ex2(st, payload.ptr, payload.len, 1, &written) != 1 or written != payload.len or
            a.SSL_set_blocking_mode(st, 0) != 1) return a.fail();
    }
    while (count != 0) {
        try b.readyStreams(pending[0..count]);
        var i = count;
        while (i != 0) {
            i -= 1;
            if (pending[i].revents == 0) continue;
            const slot = &slots[indices[i]];
            const st = pending[i].stream;
            if (try readStream(&a, st, slot.body, &slot.len)) {
                slot.arrival = std.Io.Clock.awake.now(slot.io);
                a.SSL_free(st);
                count -= 1;
                pending[i] = pending[count];
                indices[i] = indices[count];
            }
            if (slot.len > payload.len) return error.InvalidResponse;
        }
    }
}

fn candidate(b: *Bench, payload: Str, slots: anytype) !void {
    var sent: [32]usize = @splat(0);
    var done: [32]bool = @splat(false);
    const first = b.next_id;
    var count: usize = 0;
    var writing = slots.len;
    var remaining = slots.len;
    for (slots) |*slot| slot.len = 0;
    while (remaining != 0) {
        while (count < slots.len) {
            const id = b.q.openStream(.bidirectional) catch |err| switch (err) {
                error.TooManyStreams => break,
                else => return err,
            };
            if (id != b.next_id) return error.InvalidStream;
            b.next_id += 4;
            count += 1;
        }
        if (writing != 0) {
            for (sent[0..count], 0..) |*n, i| {
                if (n.* == payload.len) continue;
                n.* += try b.q.write(first + i * 4, payload[n.*..], true);
                if (n.* == payload.len) writing -= 1;
            }
        }
        if (!try b.q.step(5000)) return error.Timeout;
        while (b.q.poll()) |ev| switch (ev) {
            .stream_readable => |id| {
                if (id < first or id >= b.next_id or id & 3 != 0) return error.InvalidStream;
                const i: usize = @intCast((id - first) / 4);
                if (done[i]) continue;
                const slot = &slots[i];
                while (true) {
                    const read = try b.q.read(id, slot.body[slot.len..]);
                    slot.len += read.len;
                    if (slot.len > payload.len) return error.InvalidResponse;
                    if (read.fin) {
                        slot.arrival = std.Io.Clock.awake.now(slot.io);
                        done[i] = true;
                        remaining -= 1;
                        break;
                    }
                    if (read.len == 0) break;
                }
            },
            .closed, .overflowed, .stream_reset, .stream_stopped => return error.UnexpectedClose,
            else => {},
        };
    }
    if (writing != 0) return error.ShortWrite;
}

/// The other connection runs uninterrupted after this batch. Hand pending
/// control packets to the socket before the caller stops driving this one.
pub fn settle(b: *Bench, zig: bool) !void {
    if (zig) return b.q.flush();
    if (b.api.SSL_handle_events(b.conn) != 1) return b.api.fail();
}

pub fn echo(b: *Bench, zig: bool, payload: Str, slots: anytype, comptime equal: anytype) !void {
    if (zig) try b.candidate(payload, slots) else try b.native(payload, slots);
    for (slots) |slot| if (!equal(slot.body[0..slot.len], payload)) return error.InvalidResponse;
}

// Loaded only for the optional loopback server. Client-only builds of
// OpenSSL can still use the independent aioquic server.
const ServerApi = struct {
    OSSL_QUIC_server_method: *const fn () callconv(.c) Ptr,
    SSL_CTX_use_certificate_chain_file: *const fn (Ptr, [*:0]const u8) callconv(.c) c_int,
    SSL_CTX_use_PrivateKey_file: *const fn (Ptr, [*:0]const u8, c_int) callconv(.c) c_int,
    SSL_CTX_check_private_key: *const fn (Ptr) callconv(.c) c_int,
    SSL_CTX_set_alpn_select_cb: *const fn (Ptr, *const @TypeOf(selectAlpn), ?Ptr) callconv(.c) void,
    SSL_new_listener: *const fn (Ptr, u64) callconv(.c) ?Ptr,
    SSL_listen: *const fn (Ptr) callconv(.c) c_int,
    SSL_accept_connection: *const fn (Ptr, u64) callconv(.c) ?Ptr,
    SSL_get_accept_stream_queue_len: *const fn (Ptr) callconv(.c) usize,
    SSL_accept_stream: *const fn (Ptr, u64) callconv(.c) ?Ptr,
    BIO_bind: *const fn (c_int, Ptr, c_int) callconv(.c) c_int,
};

fn selectAlpn(_: Ptr, out: *[*]const u8, len: *u8, offered: [*]const u8, n: c_uint, _: ?Ptr) callconv(.c) c_int {
    if (n != alpn.len + 1 or offered[0] != alpn.len or !std.mem.eql(u8, offered[1..n], alpn)) return 2;
    out.* = offered + 1;
    len.* = alpn.len;
    return 0;
}

/// The peer runs in its own process. Both authenticated connections are
/// established before the measurements start. The peer has its own CPU
/// budget and polls continuously only for the lifetime of the benchmark.
pub fn serve(init_data: std.process.Init, port: u16, crypto_name: Str, ssl_name: Str) !void {
    const io = init_data.io;
    const allocator = init_data.arena.allocator();
    var crypto = try Library.open(crypto_name);
    defer crypto.close();
    var ssl = try Library.open(ssl_name);
    defer ssl.close();
    const a = try Api.load(Api, &crypto, &ssl);
    const peer = try Api.load(ServerApi, &crypto, &ssl);
    const ctx = a.SSL_CTX_new(peer.OSSL_QUIC_server_method()) orelse return a.fail();
    defer a.SSL_CTX_free(ctx);
    if (peer.SSL_CTX_use_certificate_chain_file(ctx, "server.pem") != 1 or
        peer.SSL_CTX_use_PrivateKey_file(ctx, "key.pem", 1) != 1 or peer.SSL_CTX_check_private_key(ctx) != 1)
        return a.fail();
    peer.SSL_CTX_set_alpn_select_cb(ctx, &selectAlpn, null);
    const addr = try loopback(a, port);
    defer a.BIO_ADDR_free(addr);
    const fd = try socket(a);
    defer _ = a.BIO_closesocket(fd);
    if (peer.BIO_bind(fd, addr, 0) != 1) return a.fail();
    const listener = peer.SSL_new_listener(ctx, 0) orelse return a.fail();
    defer a.SSL_free(listener);
    if (a.SSL_set_fd(listener, fd) != 1 or peer.SSL_listen(listener) != 1) return a.fail();
    std.debug.print("ready\n", .{});

    const connections = 2;
    const stream_limit = 32;
    const accept = 0x204; // SSL_POLL_EVENT_ISB | SSL_POLL_EVENT_EC
    const writable = 0xa0; // SSL_POLL_EVENT_WE
    var pending: [connections * (stream_limit + 1)]Poll = undefined;
    var count: usize = 0;
    defer while (count != 0) {
        count -= 1;
        a.SSL_free(pending[count].stream);
    };
    while (count < connections) {
        const c = peer.SSL_accept_connection(listener, 0) orelse return a.fail();
        pending[count] = .{ .stream = c, .events = accept };
        count += 1;
        if (a.SSL_set_default_stream_mode(c, 0) != 1) return a.fail();
    }

    const Slot = struct { buf: []u8, len: usize = 0 };
    var slots: [pending.len]Slot = undefined;
    const stride = (64 << 10) + 1;
    const storage = try allocator.alloc(u8, pending.len * stride);
    for (&slots, 0..) |*s, i| s.* = .{ .buf = storage[i * stride ..][0..stride] };
    var echoed: usize = 0;
    var last = std.Io.Clock.awake.now(io);
    while (count != 0) {
        var ready: usize = 0;
        if (a.SSL_poll(&pending, count, @sizeOf(Poll), &immediate, 0, &ready) != 1) return a.fail();
        if (ready == 0) {
            if (last.untilNow(io, .awake).toMilliseconds() >= 10000) return error.OpenSSLTimeout;
            for (0..16) |_| std.atomic.spinLoopHint();
            continue;
        }
        last = std.Io.Clock.awake.now(io);
        var i = count;
        while (i != 0) {
            i -= 1;
            const p = &pending[i];
            if (p.revents == 0) continue;
            const st = p.stream;
            if (p.events == accept) {
                if (p.revents & 0x200 != 0) {
                    while (peer.SSL_get_accept_stream_queue_len(st) != 0) {
                        if (count >= pending.len) return error.TooManyStreams;
                        const c = peer.SSL_accept_stream(st, 1) orelse return a.fail();
                        pending[count] = .{ .stream = c };
                        slots[count].len = 0;
                        count += 1;
                        if (a.SSL_set_blocking_mode(c, 0) != 1) return a.fail();
                    }
                    continue;
                }
                if (p.revents & 4 == 0) return error.InvalidPollEvent;
            } else {
                const s = &slots[i];
                if (p.events != writable) {
                    if (!try readStream(&a, st, s.buf, &s.len)) continue;
                    p.events = writable;
                }
                var sent: usize = 0;
                const rc = a.SSL_write_ex2(st, s.buf.ptr, s.len, 1, &sent);
                if (rc != 1) switch (a.SSL_get_error(st, rc)) {
                    2, 3 => continue,
                    else => return a.fail(),
                };
                if (sent != s.len) return error.ShortWrite;
                echoed += 1;
            }
            a.SSL_free(st);
            count -= 1;
            pending[i] = pending[count];
            if (i != count) std.mem.swap(Slot, &slots[i], &slots[count]);
        }
    }
    std.debug.print("served,{d}\n", .{echoed});
}
