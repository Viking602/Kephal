//! Daemon policy for the shared HTTP and WebSocket transport, plus the
//! loopback HTTP/1.1 server for provider bridges.
const std = @import("std");
const builtin = @import("builtin");
const app_proxy = @import("proxy.zig");
const socks5 = @import("socks5.zig");
const Client = @import("shared").HttpClient;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const is_windows = builtin.os.tag == .windows;
pub const HeaderKV = std.http.Header;

pub const RequestOptions = struct {
    method: Str = "GET",
    url: Str,
    headers: []const HeaderKV = &.{},
    body: Str = "",
    upload: ?Client.Upload = null,
    timeout_ms: u32 = 30_000,
    follow_redirects: bool = true,
    /// Retain the first N bytes of a buffered response. Zero retains all.
    max_body_bytes: usize = 0,
    /// Fetch directly, for example when retrieving the proxy configuration.
    direct: bool = false,
    idle_timeout_ms: u32 = 0,
    cancel: ?*const std.atomic.Value(bool) = null,
    protocol: Client.Protocol = .auto,
};

pub const Response = Client.Response;

pub const StreamSink = struct {
    ctx: *anyopaque,
    on_chunk: *const fn (ctx: *anyopaque, chunk: Str) bool,
    /// Runs before any body callbacks. Borrowed headers are valid until return.
    on_head: ?*const fn (ctx: *anyopaque, head: Client.Head) anyerror!void = null,
    /// Receives the final status exactly once, even for an empty body.
    on_status: ?*const fn (ctx: *anyopaque, status: u16) void = null,
};

// The daemon owns an Io and connection pool for its lifetime. Test Io and
// allocators are scoped to one test, so tests use an explicitly owned client.
var pool: Client = undefined;
var pool_ready: std.atomic.Value(bool) = .init(false);
var pool_lock: std.Io.Mutex = .init;

pub const ClientLease = struct {
    instance: if (builtin.is_test) Client else *Client,

    pub fn acquire() ClientLease {
        return .{ .instance = if (builtin.is_test) Client.init(std.testing.allocator, std.testing.io, .{}) else processClient() };
    }

    pub fn client(self: *ClientLease) *Client {
        return if (builtin.is_test) &self.instance else self.instance;
    }

    pub fn deinit(self: *ClientLease) void {
        if (builtin.is_test) self.instance.deinit();
    }
};

fn processClient() *Client {
    if (pool_ready.load(.acquire)) return &pool;
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    pool_lock.lockUncancelable(io);
    defer pool_lock.unlock(io);
    if (!pool_ready.load(.monotonic)) {
        pool = Client.init(std.heap.smp_allocator, io, .{ .max_in_flight = 128 });
        pool_ready.store(true, .release);
    }
    return &pool;
}

fn proxyAlloc(a: Allocator, uri: std.Uri, direct: bool) !Str {
    if (direct) return "";
    const host = try (uri.host orelse return error.InvalidUrl).toRawMaybeAlloc(a);
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "wss");
    return app_proxy.requestUrlAlloc(a, host, tls, .environment);
}

pub fn fetch(a: Allocator, opts: RequestOptions) !Response {
    return request(a, opts, null);
}

pub fn fetchStream(a: Allocator, opts: RequestOptions, sink: StreamSink) !u16 {
    const r = try request(a, opts, sink);
    defer r.deinit(a);
    return r.status;
}

const Receiver = struct {
    a: Allocator,
    arena: Allocator,
    uri: std.Uri,
    follow: bool,
    limit: usize,
    sink: ?StreamSink,
    status: u16 = 0,
    redirect: ?std.Uri = null,
    prefix: std.ArrayList(u8) = .empty,
    collecting: bool = false,

    fn head(ctx: *anyopaque, h: Client.Head) !Client.BodyMode {
        const self: *Receiver = @ptrCast(@alignCast(ctx));
        self.status = @backingInt(h.status);
        if (self.follow and h.location != null) switch (self.status) {
            301, 302, 303, 307, 308 => {
                self.redirect = try Client.redirectUri(self.arena, self.uri, h.location.?);
                return .skip;
            },
            else => {},
        };
        if (self.sink) |sink| {
            if (sink.on_head) |callback| try callback(sink.ctx, h);
            if (sink.on_status) |callback| callback(sink.ctx, self.status);
            return .stream;
        }
        if (self.limit == 0 or (h.content_length != null and h.content_length.? <= self.limit)) return .buffer;
        // Preserve the prefix semantics of version probes and metadata queries.
        self.collecting = true;
        return .stream;
    }

    fn chunk(ctx: *anyopaque, bytes: Str) !void {
        const self: *Receiver = @ptrCast(@alignCast(ctx));
        if (self.sink) |sink| {
            if (!sink.on_chunk(sink.ctx, bytes)) return error.HttpRequestFailed;
            return;
        }
        try Client.appendPrefix(self.a, &self.prefix, self.limit, bytes, null);
    }
};

fn nextHeaders(arena: Allocator, headers: []const HeaderKV, same_origin: bool, drop_body: bool) ![]const HeaderKV {
    if (same_origin and !drop_body) return headers;
    var out: std.ArrayList(HeaderKV) = .empty;
    for (headers) |h| {
        // Provider credentials can live in custom headers. Only forward
        // universally safe metadata across origins.
        if (!same_origin and !std.ascii.eqlIgnoreCase(h.name, "user-agent") and
            !std.ascii.eqlIgnoreCase(h.name, "accept") and !std.ascii.eqlIgnoreCase(h.name, "range")) continue;
        if (drop_body and std.ascii.startsWithIgnoreCase(h.name, "content-")) continue;
        try out.append(arena, h);
    }
    return out.items;
}

fn request(a: Allocator, opts: RequestOptions, sink: ?StreamSink) !Response {
    if (opts.upload != null and opts.follow_redirects) return error.NonReplayableUpload;
    var lease = ClientLease.acquire();
    defer lease.deinit();
    const client = lease.client();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const started = std.Io.Clock.awake.now(client.io);
    var url = opts.url;
    var uri = try Client.parseUrl(url);
    var headers = opts.headers;
    var method = std.meta.stringToEnum(std.http.Method, opts.method) orelse return error.InvalidMethod;
    var body = opts.body;
    for (0..11) |hop| {
        var rx = Receiver{ .a = a, .arena = ar, .uri = uri, .follow = opts.follow_redirects, .sink = sink, .limit = opts.max_body_bytes };
        defer rx.prefix.deinit(a);
        const timeout: ?u32 = if (opts.timeout_ms != 0) blk: {
            const elapsed = started.durationTo(std.Io.Clock.awake.now(client.io)).toMilliseconds();
            if (elapsed >= opts.timeout_ms) return error.Timeout;
            break :blk opts.timeout_ms - @as(u32, @intCast(@max(0, elapsed)));
        } else null;
        var reply = try client.fetch(a, .{
            .url = url,
            .protocol = opts.protocol,
            .method = method,
            .headers = headers,
            .body = body,
            .upload = opts.upload,
            .timeout_ms = timeout,
            .idle_timeout_ms = opts.idle_timeout_ms,
            .max_body_bytes = std.math.maxInt(usize),
            .cancel = opts.cancel,
            .proxy_url = try proxyAlloc(ar, uri, opts.direct),
            .capture_headers = sink == null,
            .receiver = .{
                .nonblocking = sink == null,
                .ctx = &rx,
                .on_head = Receiver.head,
                .on_chunk = if (sink != null or rx.limit != 0) Receiver.chunk else null,
            },
        });
        if (rx.redirect) |next| {
            defer reply.deinit(a);
            if (hop == 10) return error.TooManyRedirects;
            if (next.user != null or next.password != null) return error.InvalidUrl;
            if (std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(next.scheme, "https")) return error.InsecureRedirect;
            var previous_name: [std.Io.net.HostName.max_len]u8 = undefined;
            var next_name: [std.Io.net.HostName.max_len]u8 = undefined;
            const old = try Client.Route.init(uri, &previous_name, null, "");
            const dest = try Client.Route.init(next, &next_name, null, "");
            const drop_body = (reply.status == 303 and method != .HEAD) or ((reply.status == 301 or reply.status == 302) and method == .POST);
            headers = try nextHeaders(ar, headers, old.matches(dest), drop_body);
            if (drop_body) {
                method = .GET;
                body = "";
            }
            url = try std.fmt.allocPrint(ar, "{f}", .{next});
            uri = try Client.parseUrl(url);
            continue;
        }
        errdefer reply.deinit(a);
        if (rx.collecting) reply.body = try rx.prefix.toOwnedSlice(a);
        return reply;
    }
    return error.TooManyRedirects;
}

pub const WsMessage = Client.WebSocket.Message;

pub const WsConn = struct {
    lease: ClientLease,
    ws: *Client.WebSocket,

    pub fn connect(a: Allocator, ws_url: Str, headers: []const HeaderKV, timeout_ms: u32) !*WsConn {
        const self = try a.create(WsConn);
        errdefer a.destroy(self);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const uri = try Client.parseEndpoint(ws_url, true);
        self.lease = .acquire();
        errdefer self.lease.deinit();
        self.ws = try self.lease.client().webSocket(.{
            .url = ws_url,
            .headers = headers,
            .timeout_ms = timeout_ms,
            .proxy_url = try proxyAlloc(arena.allocator(), uri, false),
        });
        return self;
    }

    pub fn sendText(self: *WsConn, text: Str) !void {
        return self.ws.sendText(text);
    }

    pub fn sendBinary(self: *WsConn, bytes: Str) !void {
        return self.ws.sendBinary(bytes);
    }

    pub fn sendClose(self: *WsConn, code: u16, reason: Str) void {
        self.ws.sendClose(code, reason) catch {};
    }

    pub fn closeCode(self: *WsConn) u16 {
        return self.ws.closeCode();
    }

    pub fn recvAlloc(self: *WsConn, a: Allocator, max_bytes: usize) !WsMessage {
        return self.ws.recvTimeout(a, max_bytes, 25_000);
    }

    pub fn signalClose(self: *WsConn) void {
        self.ws.signalClose();
    }

    pub fn destroy(self: *WsConn, a: Allocator) void {
        self.ws.destroy();
        self.lease.deinit();
        a.destroy(self);
    }
};

// ── Minimal Loopback HTTP/1.1 Server (127.0.0.1:0) for provider_proxy & portal

pub const HttpRequest = struct {
    method: []const u8,
    target: []const u8,
    headers_raw: []const u8,
    body: []const u8,

    fn field(line: Str) ?HeaderKV {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!Client.isToken(name) or !Client.isFieldValue(value)) return null;
        return .{ .name = name, .value = value };
    }

    pub fn header(self: HttpRequest, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, self.headers_raw, "\r\n");
        while (it.next()) |line| {
            const h = field(line) orelse continue;
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const LoopbackServer = struct {
    allocator: Allocator,
    server: std.Io.net.Server,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    opts: Options = .{},
    /// Concurrent mode: client sockets that a worker thread still serves.
    conn_mu: std.Io.Mutex = .init,
    conns: std.ArrayList(std.Io.net.Socket.Handle) = .empty,
    active: std.atomic.Value(usize) = .init(0),

    pub const Options = struct {
        /// Serve each connection on its own thread, so one long response does
        /// not block other clients. The handler must be safe to run in parallel.
        concurrent: bool = false,
        /// POSIX: close a connection when no request byte arrives for this long
        /// (`0` = wait without limit).
        read_timeout_ms: u32 = 0,
    };

    pub const HandlerFn = *const fn (ctx: *anyopaque, req: HttpRequest, client_fd: std.Io.net.Socket.Handle) void;

    pub fn start(a: Allocator, ctx: *anyopaque, handler: HandlerFn) !*LoopbackServer {
        return startWith(a, ctx, handler, .{});
    }

    pub fn startWith(a: Allocator, ctx: *anyopaque, handler: HandlerFn, opts: Options) !*LoopbackServer {
        const io = std.Io.Threaded.global_single_threaded.io();
        const self = try a.create(LoopbackServer);
        errdefer a.destroy(self);

        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = addr.listen(io, .{}) catch return error.SocketListenFailed;
        errdefer server.deinit(io);

        self.* = .{
            .allocator = a,
            .server = server,
            .port = server.socket.address.getPort(),
            .opts = opts,
        };
        self.thread = try std.Thread.spawn(@import("shared").worker_thread, acceptLoop, .{ self, ctx, handler });
        return self;
    }

    pub fn stop(self: *LoopbackServer) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.stopping.store(true, .release);
        // Darwin can leave accept blocked after shutdown on a listening
        // socket. A local connection wakes it without closing the descriptor
        // under the worker. The stopping flag keeps it out of the handler.
        if (builtin.os.tag != .linux or std.c.shutdown(self.server.socket.handle, std.c.SHUT.RDWR) != 0) {
            const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
            if (addr.connect(io, .{ .mode = .stream })) |wake| wake.close(io) else |_| {}
        }
        if (self.thread) |t| t.join();
        // Concurrent mode: end the open client connections, then wait for
        // their workers. A worker blocked on upstream stops when its handler
        // sees the closed socket or its own stop flag.
        {
            self.conn_mu.lockUncancelable(io);
            defer self.conn_mu.unlock(io);
            if (builtin.os.tag != .windows) {
                for (self.conns.items) |h| _ = std.c.shutdown(h, std.c.SHUT.RDWR);
            }
        }
        while (self.active.load(.acquire) != 0) io.sleep(.fromMilliseconds(5), .awake) catch {};
        self.conns.deinit(self.allocator);
        self.server.deinit(io);
        self.allocator.destroy(self);
    }

    /// Number of connections that worker threads serve now (concurrent mode).
    pub fn activeConnections(self: *LoopbackServer) usize {
        return self.active.load(.acquire);
    }

    fn acceptLoop(self: *LoopbackServer, ctx: *anyopaque, handler: HandlerFn) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(io) catch {
                if (self.stopping.load(.acquire)) return;
                continue;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(io);
                return;
            }
            if (self.opts.concurrent and self.track(stream)) {
                if (std.Thread.spawn(@import("shared").worker_thread, connMain, .{ self, stream, ctx, handler })) |t| {
                    t.detach();
                    continue;
                } else |_| {
                    self.untrack(stream);
                    _ = self.active.fetchSub(1, .acq_rel);
                }
            }
            defer stream.close(io);
            handleOne(self.allocator, stream, ctx, handler, self.opts.read_timeout_ms);
        }
    }

    fn connMain(self: *LoopbackServer, stream: std.Io.net.Stream, ctx: *anyopaque, handler: HandlerFn) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        handleOne(self.allocator, stream, ctx, handler, self.opts.read_timeout_ms);
        // Leave the list before close, so stop() never shuts down a reused descriptor.
        self.untrack(stream);
        stream.close(io);
        _ = self.active.fetchSub(1, .acq_rel);
    }

    fn track(self: *LoopbackServer, stream: std.Io.net.Stream) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.conn_mu.lockUncancelable(io);
        defer self.conn_mu.unlock(io);
        self.conns.append(self.allocator, stream.socket.handle) catch return false;
        _ = self.active.fetchAdd(1, .acq_rel);
        return true;
    }

    /// Removes the socket from the list that stop() shuts down.
    fn untrack(self: *LoopbackServer, stream: std.Io.net.Stream) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.conn_mu.lockUncancelable(io);
        defer self.conn_mu.unlock(io);
        for (self.conns.items, 0..) |h, i| if (h == stream.socket.handle) {
            _ = self.conns.swapRemove(i);
            break;
        };
    }

    /// One read call; 0 means the peer closed, the read failed, or no byte
    /// arrived within `timeout_ms` (0 = wait without limit; POSIX only).
    /// A poll() wait is used because std treats EAGAIN from SO_RCVTIMEO as a bug.
    fn readSome(stream: std.Io.net.Stream, buf: []u8, timeout_ms: u32) usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        if (builtin.os.tag != .windows and timeout_ms > 0) {
            var fds = [_]std.c.pollfd{.{ .fd = stream.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
            const rc = std.c.poll(&fds, 1, @intCast(@min(timeout_ms, std.math.maxInt(i32))));
            if (rc <= 0) return 0;
        }
        var data = [_][]u8{buf};
        return stream.read(io, &data) catch 0;
    }

    // Only offsets survive a body read. Growing the request buffer may move
    // the request line and headers before a provider looks up its token.
    const Head = struct {
        method_end: usize,
        target_end: usize,
        headers_start: usize,
        content_len: usize,
    };

    fn parseHead(head: Str) !Head {
        const line_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
        var parts = std.mem.splitScalar(u8, head[0..line_end], ' ');
        const method = parts.next() orelse return error.InvalidRequest;
        const target = parts.next() orelse return error.InvalidRequest;
        const version = parts.next() orelse return error.InvalidRequest;
        if (!Client.isToken(method) or target.len == 0 or parts.next() != null or
            (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0"))) return error.InvalidRequest;
        for (target) |ch| if (ch <= 32 or ch == 127) return error.InvalidRequest;

        // With no fields, the first CRLF belongs to the final CRLF pair.
        const fields_start = if (line_end == head.len) line_end else line_end + 2;
        var content_len: ?usize = null;
        var it = std.mem.splitSequence(u8, head[fields_start..], "\r\n");
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const h = HttpRequest.field(line) orelse return error.InvalidHeader;
            // This single-request server accepts only fixed-length bodies.
            if (std.ascii.eqlIgnoreCase(h.name, "Transfer-Encoding")) return error.UnsupportedFraming;
            if (std.ascii.eqlIgnoreCase(h.name, "Content-Length")) {
                if (content_len != null or h.value.len == 0) return error.InvalidContentLength;
                for (h.value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidContentLength;
                content_len = std.fmt.parseInt(usize, h.value, 10) catch return error.InvalidContentLength;
            }
        }
        return .{
            .method_end = method.len,
            .target_end = method.len + 1 + target.len,
            .headers_start = fields_start,
            .content_len = content_len orelse 0,
        };
    }

    fn handleOne(a: Allocator, stream: std.Io.net.Stream, ctx: *anyopaque, handler: HandlerFn, read_timeout_ms: u32) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        var tmp: [4096]u8 = undefined;
        var header_end: ?usize = null;
        const fd = stream.socket.handle;
        const limit = 64 << 10;
        while (header_end == null and buf.items.len < limit) {
            const n = readSome(stream, tmp[0..@min(tmp.len, limit - buf.items.len)], read_timeout_ms);
            if (n == 0) {
                if (buf.items.len > 0) writeResponse(a, fd, 400, "text/plain", "Incomplete request headers");
                return;
            }
            const from = buf.items.len -| 3;
            buf.appendSlice(a, tmp[0..n]) catch return;
            header_end = std.mem.indexOfPos(u8, buf.items, from, "\r\n\r\n");
        }
        const hend = header_end orelse return writeResponse(a, fd, 431, "text/plain", "Request headers too large");
        const head = parseHead(buf.items[0..hend]) catch |err| return writeResponse(a, fd, 400, "text/plain", switch (err) {
            error.UnsupportedFraming => "Transfer-Encoding is unsupported, use Content-Length",
            error.InvalidContentLength => "Invalid Content-Length",
            else => "Malformed request line or headers",
        });
        const body_start = hend + 4;
        if (head.content_len > (32 << 20) - body_start) return writeResponse(a, fd, 413, "text/plain", "Request body too large");
        const end = body_start + head.content_len;
        // Growing the body can move buf. Construct all borrowed slices only
        // after the final allocation and never dispatch a partial upload.
        while (buf.items.len < end) {
            const need = @min(tmp.len, end - buf.items.len);
            const dest = buf.addManyAsSlice(a, need) catch return;
            const n = readSome(stream, dest, read_timeout_ms);
            if (n == 0) return writeResponse(a, fd, 400, "text/plain", "Incomplete request body");
            buf.items.len -= need - n;
        }
        handler(ctx, .{
            .method = buf.items[0..head.method_end],
            .target = buf.items[head.method_end + 1 .. head.target_end],
            .headers_raw = buf.items[head.headers_start..hend],
            .body = buf.items[body_start..end],
        }, stream.socket.handle);
    }

    fn streamFor(fd: std.Io.net.Socket.Handle) std.Io.net.Stream {
        return .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } };
    }

    fn writeRaw(cfd: std.Io.net.Socket.Handle, parts: []const Str) !void {
        var buf: [4096]u8 = undefined;
        var output = streamFor(cfd).writer(std.Io.Threaded.global_single_threaded.io(), &buf);
        for (parts) |data| try output.interface.writeAll(data);
        try output.interface.flush();
    }

    pub fn writeResponse(a: Allocator, cfd: std.Io.net.Socket.Handle, status: u16, content_type: []const u8, body: []const u8) void {
        const code = std.math.cast(u10, status) orelse return;
        const reason = @as(std.http.Status, @fromBackingInt(@intCast(code))).phrase() orelse "";
        const hdr = std.fmt.allocPrint(a, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, reason, content_type, body.len }) catch return;
        defer a.free(hdr);
        writeRaw(cfd, &.{ hdr, body }) catch return;
    }
};

test "LoopbackServer can stop while idle without dispatching its wake connection" {
    var called = false;
    const handler = struct {
        fn handle(ctx: *anyopaque, _: HttpRequest, _: std.Io.net.Socket.Handle) void {
            const invoked: *bool = @ptrCast(@alignCast(ctx));
            invoked.* = true;
        }
    }.handle;
    const srv = try LoopbackServer.start(std.testing.allocator, &called, handler);
    srv.stop();
    try std.testing.expect(!called);
}

test "LoopbackServer + shared outbound fetch roundtrip" {
    const a = std.testing.allocator;
    const State = struct { a: Allocator };
    var st: State = .{ .a = a };
    const handler = struct {
        fn handle(ctx: *anyopaque, req: HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, req.target, "/health")) {
                LoopbackServer.writeResponse(s.a, cfd, 200, "application/json", "{\"ok\":true}");
            } else {
                LoopbackServer.writeResponse(s.a, cfd, 404, "text/plain", "not found");
            }
        }
    }.handle;

    const srv = try LoopbackServer.start(a, &st, handler);
    defer srv.stop();

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/health", .{srv.port});
    defer a.free(url);
    const resp = try fetch(a, .{ .url = url, .timeout_ms = 5000 });
    defer resp.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("{\"ok\":true}", resp.body);
}

fn testWsUpgrade(req: HttpRequest, cfd: std.Io.net.Socket.Handle) !void {
    const key = req.header("Sec-WebSocket-Key") orelse return error.MissingKey;
    const accept = Client.WebSocket.acceptKey(key);
    try LoopbackServer.writeRaw(cfd, &.{
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ",
        &accept,
        "\r\n\r\n",
    });
}

fn testWsHoldOpen(_: *anyopaque, req: HttpRequest, cfd: std.Io.net.Socket.Handle) void {
    testWsUpgrade(req, cfd) catch return;
    var b: [64]u8 = undefined;
    while (LoopbackServer.readSome(LoopbackServer.streamFor(cfd), &b, 0) > 0) {}
}

test "WsConn handshake, text echo, server ping, close" {
    const a = std.testing.allocator;
    // Fake WebSocket server: answers the upgrade, pings, echoes one text frame, then closes.
    const Server = struct {
        got_pong: bool = false,
        fn readAll(fd: std.Io.net.Socket.Handle, buf: []u8) bool {
            var off: usize = 0;
            while (off < buf.len) {
                const n = LoopbackServer.readSome(LoopbackServer.streamFor(fd), buf[off..], 0);
                if (n <= 0) return false;
                off += @intCast(n);
            }
            return true;
        }
        /// Reads one masked client frame (payload < 126 bytes).
        fn readFrame(fd: std.Io.net.Socket.Handle, out: *[125]u8) ?struct { op: u8, len: usize } {
            var h2: [2]u8 = undefined;
            if (!readAll(fd, &h2)) return null;
            if (h2[1] & 0x80 == 0) return null; // client frames must be masked
            const len: usize = h2[1] & 0x7f;
            if (len > 125) return null;
            var mask: [4]u8 = undefined;
            if (!readAll(fd, &mask)) return null;
            if (!readAll(fd, out[0..len])) return null;
            for (out[0..len], 0..) |*b, i| b.* ^= mask[i % 4];
            return .{ .op = h2[0] & 0x0f, .len = len };
        }
        fn handle(ctx: *anyopaque, req: HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            testWsUpgrade(req, cfd) catch return;
            var buf: [125]u8 = undefined;
            const f = readFrame(cfd, &buf) orelse return;
            if (f.op != 0x1) return;
            // Ping first; the client must answer with a pong before it sees the echo.
            LoopbackServer.writeRaw(cfd, &.{"\x89\x02hi"}) catch return;
            var pbuf: [125]u8 = undefined;
            const p = readFrame(cfd, &pbuf) orelse return;
            self.got_pong = p.op == 0xA and std.mem.eql(u8, pbuf[0..p.len], "hi");
            const echo_hdr = [2]u8{ 0x81, @intCast(f.len) };
            LoopbackServer.writeRaw(cfd, &.{ &echo_hdr, buf[0..f.len], "\x88\x00" }) catch return;
        }
    };
    var srv_state: Server = .{};
    const srv = try LoopbackServer.start(a, &srv_state, Server.handle);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/relay/ws", .{srv.port});
    defer a.free(url);

    const ws = try WsConn.connect(a, url, &.{.{ .name = "X-Test", .value = "1" }}, 5000);
    defer ws.destroy(a);
    try ws.sendText("hello relay");
    const msg = try ws.recvAlloc(a, 1024);
    defer msg.deinit(a);
    try std.testing.expect(!msg.is_binary);
    try std.testing.expectEqualStrings("hello relay", msg.data);
    try std.testing.expect(srv_state.got_pong);
    try std.testing.expectError(error.ConnectionClosed, ws.recvAlloc(a, 1024));
}

test "WsConn signalClose wakes a blocked receiver" {
    const a = std.testing.allocator;
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, testWsHoldOpen);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/", .{srv.port});
    defer a.free(url);
    const ws = try WsConn.connect(a, url, &.{}, 5000);
    defer ws.destroy(a);
    const Closer = struct {
        fn run(c: *WsConn) void {
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(100), .awake) catch {};
            c.signalClose();
        }
    };
    const th = try std.Thread.spawn(.{}, Closer.run, .{ws});
    defer th.join();
    try std.testing.expectError(error.ConnectionClosed, ws.recvAlloc(a, 1024));
}

test "WsConn rejects a server that does not upgrade" {
    const a = std.testing.allocator;
    const Server = struct {
        fn handle(_: *anyopaque, _: HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 404, "text/plain", "no");
        }
    };
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, Server.handle);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/", .{srv.port});
    defer a.free(url);
    try std.testing.expectError(error.WsHandshakeRejected, WsConn.connect(a, url, &.{}, 5000));
}

test "WsConn wss to a plain server fails with an error" {
    const a = std.testing.allocator;
    const Server = struct {
        fn handle(_: *anyopaque, _: HttpRequest, _: std.Io.net.Socket.Handle) void {}
    };
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, Server.handle);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "wss://127.0.0.1:{d}/", .{srv.port});
    defer a.free(url);
    // The plain server never answers the TLS hello; the watchdog ends the wait.
    try std.testing.expectError(error.Timeout, WsConn.connect(a, url, &.{}, 500));
}

// -- SOCKS5 application proxy ----------------------------------------------------

test {
    _ = socks5;
}

fn installTestProxy(url: []const u8) !void {
    const settings = try std.fmt.allocPrint(std.testing.allocator, "{{\"proxy\":{{\"mode\":\"manual\",\"url\":\"{s}\"}}}}", .{url});
    defer std.testing.allocator.free(settings);
    try app_proxy.installFromSettings(settings);
}

test "fetch through a SOCKS5 proxy: socks5h sends the host name, socks5 sends a local IP" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    // Echoes the Host header, so the body proves which target the tunnel served.
    const handler = struct {
        fn handle(_: *anyopaque, req: HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 200, "text/plain", req.header("Host") orelse "");
        }
    }.handle;
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, handler);
    defer srv.stop();

    const Case = struct { scheme: []const u8, auth: []const u8, host: []const u8, atyp: u8 };
    for ([_]Case{
        .{ .scheme = "socks5h", .auth = "alice:s3cret@", .host = "kephal-socks.invalid", .atyp = 3 },
        // 0.0.0.0 is not a loopback host, so it goes through the proxy as an IPv4 address.
        .{ .scheme = "socks5", .auth = "", .host = "0.0.0.0", .atyp = 1 },
    }) |c| {
        var fake: socks5.FakeServer = .{
            .target_port = srv.port,
            .user = if (c.auth.len > 0) "alice" else "",
            .pass = "s3cret",
        };
        try fake.start();
        defer fake.stop();
        const purl = try std.fmt.allocPrint(a, "{s}://{s}127.0.0.1:{d}", .{ c.scheme, c.auth, fake.port });
        defer a.free(purl);
        try installTestProxy(purl);
        defer app_proxy.resetForTesting();

        const url = try std.fmt.allocPrint(a, "http://{s}:8080/x", .{c.host});
        defer a.free(url);
        const resp = try fetch(a, .{ .url = url, .timeout_ms = 5000 });
        defer resp.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const want_host = try std.fmt.allocPrint(a, "{s}:8080", .{c.host});
        defer a.free(want_host);
        try std.testing.expectEqualStrings(want_host, resp.body);

        fake.stop();
        try std.testing.expectEqual(@as(u32, 1), fake.tunnels);
        try std.testing.expectEqual(c.atyp, fake.atyp);
        try std.testing.expectEqual(@as(u16, 8080), fake.req_port);
        if (c.atyp == 3) {
            try std.testing.expectEqualStrings(c.host, fake.name());
        } else {
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &fake.ip4);
        }
    }
}

test "WsConn on Unix through a socks5h proxy with credentials" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, testWsHoldOpen);
    defer srv.stop();
    var fake: socks5.FakeServer = .{ .target_port = srv.port, .user = "bob", .pass = "p@ss" };
    try fake.start();
    defer fake.stop();
    // The password is percent-encoded in the URL and decoded for the proxy.
    const purl = try std.fmt.allocPrint(a, "socks5h://bob:p%40ss@127.0.0.1:{d}", .{fake.port});
    defer a.free(purl);
    try installTestProxy(purl);
    defer app_proxy.resetForTesting();

    const ws = try WsConn.connect(a, "ws://kephal-socks.invalid:9000/relay/ws", &.{}, 5000);
    ws.destroy(a);

    fake.stop();
    try std.testing.expectEqual(@as(u32, 1), fake.tunnels);
    try std.testing.expectEqual(@as(u8, 3), fake.atyp);
    try std.testing.expectEqualStrings("kephal-socks.invalid", fake.name());
    try std.testing.expectEqual(@as(u16, 9000), fake.req_port);
}

test "http.fetch returns the response of each repeated request" {
    const a = std.testing.allocator;
    const Mock = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn handle(ctx: *anyopaque, req: HttpRequest, fd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const n = self.calls.fetchAdd(1, .acq_rel) + 1;
            var body_buf: [64]u8 = undefined;
            const body = std.fmt.bufPrint(&body_buf, "{{\"n\":{d},\"path\":\"{s}\"}}", .{ n, req.target }) catch "{}";
            LoopbackServer.writeResponse(std.heap.page_allocator, fd, 200, "application/json", body);
        }
    };
    var mock: Mock = .{};
    const srv = try LoopbackServer.start(a, &mock, Mock.handle);
    defer srv.stop();

    for ([_][]const u8{ "/one", "/two", "/three" }, 1..) |path, idx| {
        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ srv.port, path });
        defer a.free(url);
        const resp = try fetch(a, .{
            .method = "POST",
            .url = url,
            .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
            .body = "{\"ping\":true}",
            .timeout_ms = 5_000,
        });
        defer resp.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        var exp_buf: [64]u8 = undefined;
        const exp = try std.fmt.bufPrint(&exp_buf, "{{\"n\":{d},\"path\":\"{s}\"}}", .{ idx, path });
        try std.testing.expectEqualStrings(exp, resp.body);
    }
    try std.testing.expectEqual(@as(usize, 3), mock.calls.load(.acquire));
}

test "redirects preserve method on 307, drop credentials on an origin change and bound prefix reads" {
    const t = std.testing;
    const a = t.allocator;
    const Mock = struct {
        const payload: [32 * 1024 + 4]u8 = @splat('b');
        port: u16 = 0,

        received: std.ArrayList(u8) = .empty,
        statuses: usize = 0,
        status: u16 = 0,

        fn serve(ctx: *anyopaque, req: HttpRequest, fd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const eq = std.mem.eql;
            const valid_auth = eq(u8, req.header("authorization") orelse "", "local-only") and eq(u8, req.header("X-Api-Key") orelse "", "second");
            if (eq(u8, req.target, "/first") or eq(u8, req.target, "/second")) {
                if (!valid_auth or !eq(u8, req.method, "POST") or !eq(u8, req.body, &payload)) {
                    return LoopbackServer.writeResponse(std.heap.page_allocator, fd, 400, "text/plain", "invalid method or credentials");
                }
                var buf: [384]u8 = undefined;
                const raw = if (eq(u8, req.target, "/first"))
                    "HTTP/1.1 307 Temporary Redirect\r\nLocation: second\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                else
                    std.fmt.bufPrint(&buf, "HTTP/1.1 303 See Other\r\nLocation: http://127.0.0.1:{d}/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{self.port}) catch return;
                LoopbackServer.writeRaw(fd, &.{raw}) catch return;
                return;
            }
            if (!eq(u8, req.target, "/final") or !eq(u8, req.method, "GET") or req.body.len > 0 or
                req.header("authorization") != null or req.header("x-api-key") != null or
                req.header("content-type") != null or !eq(u8, req.header("accept") orelse "", "text/plain"))
                return LoopbackServer.writeResponse(std.heap.page_allocator, fd, 400, "text/plain", "unexpected headers");
            LoopbackServer.writeResponse(std.heap.page_allocator, fd, 200, "text/plain", "abcdefgh");
        }

        fn onStatus(ctx: *anyopaque, status: u16) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.statuses += 1;
            self.status = status;
        }

        fn onChunk(ctx: *anyopaque, data: Str) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.status != 200) return false;
            self.received.appendSlice(std.testing.allocator, data) catch return false;
            return true;
        }
    };
    var result: Mock = .{};
    defer result.received.deinit(a);
    var dest: Mock = .{};
    const target = try LoopbackServer.start(a, &dest, Mock.serve);
    defer target.stop();
    var origin: Mock = .{ .port = target.port };
    const from = try LoopbackServer.start(a, &origin, Mock.serve);
    defer from.stop();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/first", .{from.port});
    defer a.free(url);
    var options: RequestOptions = .{
        .method = "POST",
        .body = &Mock.payload,
        .url = url,
        .direct = true,
        .timeout_ms = 5000,
        .max_body_bytes = 3,
        .headers = &.{
            .{ .name = "Authorization", .value = "local-only" },
            .{ .name = "X-Api-Key", .value = "second" },
            .{ .name = "Accept", .value = "text/plain" },
            .{ .name = "Content-Type", .value = "text/plain" },
        },
    };
    const prefix = try fetch(a, options);
    defer prefix.deinit(a);
    try t.expectEqual(200, prefix.status);
    try t.expectEqualStrings("abc", prefix.body);
    try t.expect(std.mem.indexOf(u8, prefix.headers, "Content-Length: 8") != null);
    try t.expectEqual(200, try fetchStream(a, options, .{ .ctx = &result, .on_status = Mock.onStatus, .on_chunk = Mock.onChunk }));
    try t.expectEqual(1, result.statuses);
    try t.expectEqualStrings("abcdefgh", result.received.items);
    options.follow_redirects = false;
    const first = try fetch(a, options);
    defer first.deinit(a);
    try t.expectEqual(307, first.status);
}
