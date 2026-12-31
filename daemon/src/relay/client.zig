//! Wire client of Go `relay.KephalRelayClient` (client.go): Connect(credential) over the 1-RTT
//! E2EE handshake, Ping, DoHTTP through the inner mux, custom messages and Close. It also holds the
//! local HTTP proxy of `kephal relay connect --listen`.
const std = @import("std");
const builtin = @import("builtin");
const relay = @import("relay.zig");
const mux = @import("mux.zig");
const e2ee = @import("e2ee.zig");
const pairing = @import("pairing.zig");
const http1 = @import("http1.zig");
const Pipe = @import("pipe.zig").Pipe;
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;
const Diag = pairing.Diag;
const fail = pairing.fail;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: u64) void {
    std.Io.sleep(io(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

const nowMs = @import("shared").time.awakeMs;

pub const Message = struct {
    channel: []const u8,
    content_type: []const u8,
    data: []const u8,
    id: []const u8,
    reply_to: []const u8,
};

pub const ConnectOptions = struct {
    timeout_ms: u32 = 20_000,
    /// When set, connect stops with "context canceled" once the flag is true (Ctrl+C).
    interrupt: ?*const std.atomic.Value(bool) = null,
    ctx: ?*anyopaque = null,
    /// Custom E2EE messages from the host. Runs in the reader thread.
    on_message: ?*const fn (ctx: ?*anyopaque, msg: Message) void = null,
    /// The tunnel closed (code, reason). Runs in the reader thread.
    on_close: ?*const fn (ctx: ?*anyopaque, code: u16, reason: []const u8) void = null,
};

/// One E2EE HTTP exchange (Go DoHTTP). Free with deinit().
pub const HttpCall = struct {
    client: *Client,
    refs: std.atomic.Value(u32) = .init(2),
    id: []u8,
    head_done: bool = false,
    head_err: ?[]u8 = null,
    status: u16 = 0,
    headers: http1.Headers = .{},
    body: Pipe,
    finished: bool = false,

    fn release(self: *HttpCall) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = self.client.a;
        a.free(self.id);
        if (self.head_err) |m| a.free(m);
        self.headers.deinit(a);
        self.body.deinit();
        a.destroy(self);
    }

    /// Sends one request body chunk (only when started with has_body).
    pub fn writeBody(self: *HttpCall, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const end = @min(off + 128 * 1024, data.len);
            try self.client.sendMux(mux.http_req_body, .{ .id = self.id }, data[off..end]);
            off = end;
        }
    }

    pub fn endBody(self: *HttpCall) !void {
        try self.client.sendMux(mux.http_req_end, .{ .id = self.id }, "");
    }

    /// Waits for the response head. On error diag holds the Go error text.
    pub fn waitHead(self: *HttpCall, timeout_ms: u64, diag: ?*Diag) !void {
        const c = self.client;
        const start = nowMs();
        c.mu.lockUncancelable(io());
        defer c.mu.unlock(io());
        while (!self.head_done) {
            if (timeout_ms > 0 and nowMs() - start >= @as(i64, @intCast(timeout_ms))) return fail(diag, error.Timeout, "context deadline exceeded", .{});
            c.cv.waitTimeout(io(), &c.mu, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
        }
        if (self.head_err) |m| return fail(diag, error.HostHttpError, "{s}", .{m});
    }

    /// Next response body chunk (owned by the caller, allocated with the client allocator).
    pub fn readBody(self: *HttpCall, timeout_ms: u64) Pipe.Read {
        return self.body.read(timeout_ms);
    }

    /// Ends the call. An unfinished response is cancelled on the host (Go cancelOnCloseBody).
    pub fn deinit(self: *HttpCall) void {
        const c = self.client;
        c.mu.lockUncancelable(io());
        var cancel = false;
        if (c.pending_http.get(self.id)) |cur| if (cur == self) {
            _ = c.pending_http.remove(self.id);
            cancel = true;
            self.release();
        };
        c.mu.unlock(io());
        if (cancel and !c.closed.load(.acquire)) c.sendMux(mux.http_cancel, .{ .id = self.id }, "") catch {};
        self.release();
    }
};

pub const Client = struct {
    a: Allocator,
    ws: *http.WsConn,
    session: relay.E2eeSession,
    credential: relay.PeerCredential,
    sas: [6]u8,
    host_name: []u8,
    opts: ConnectOptions,

    send_mu: std.Io.Mutex = .init,
    closed: std.atomic.Value(bool) = .init(false),
    counter: std.atomic.Value(u64) = .init(0),

    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    pending_http: std.StringHashMapUnmanaged(*HttpCall) = .empty,
    pending_pings: std.AutoHashMapUnmanaged(i64, bool) = .empty,
    done: bool = false,
    close_code: u16 = 1006,
    reader: ?std.Thread = null,

    /// Connects to the host of cred (Go Connect). cred is copied.
    pub fn connect(a: Allocator, cred: relay.PeerCredential, opts: ConnectOptions, diag: ?*Diag) !*Client {
        const timeout: u32 = if (opts.timeout_ms == 0) 20_000 else opts.timeout_ms;
        const secret = relay.b64UrlDecodeAlloc(a, cred.peer_secret) catch |e| return fail(diag, e, "invalid peerSecret: illegal base64 data", .{});
        defer a.free(secret);
        const hs = try e2ee.ClientHandshake.init(cred.peer_id, secret);
        const path = try std.fmt.allocPrint(a, "/c/{s}{s}", .{ cred.routing_token, mux.e2ee_ws_path });
        defer a.free(path);
        const ws_url = relay.toRelayWsUrlAlloc(a, cred.relay_url, path) catch |e| return fail(diag, e, "{s}", .{switch (e) {
            error.EmptyRelayUrl => "relay URL is required",
            else => "invalid relay URL",
        }});
        defer a.free(ws_url);
        const deadline = nowMs() + timeout;
        const ws = http.WsConn.connect(a, ws_url, &.{}, timeout) catch |e| return fail(diag, e, "relay connect failed: {s}", .{@errorName(e)});
        var keep = false;
        defer if (!keep) ws.destroy(a);

        var dog: Watchdog = .{ .ws = ws, .deadline_ms = deadline, .interrupt = opts.interrupt };
        const dog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&dog});
        var dog_joined = false;
        defer if (!dog_joined) {
            dog.done.store(true, .release);
            dog_thread.join();
        };

        const hello = try hs.helloJsonAlloc(a);
        defer a.free(hello);
        ws.sendText(hello) catch |e| {
            ws.sendClose(1000, "Send hello failed");
            return fail(diag, e, "send hello failed: {s}", .{@errorName(e)});
        };
        const m = while (true) {
            break ws.recvAlloc(a, 1 << 20) catch |e| {
                if (e == error.Timeout and !dog.fired.load(.acquire)) continue;
                if (dog.interrupted.load(.acquire)) return fail(diag, error.Canceled, "context canceled", .{});
                if (dog.fired.load(.acquire)) return fail(diag, error.HandshakeTimeout, "E2EE handshake timed out", .{});
                return fail(diag, error.TunnelClosed, "tunnel closed before E2EE established ({d}): {s}", .{ ws.closeCode(), "" });
            };
        };
        defer m.deinit(a);
        if (m.is_binary) {
            ws.sendClose(1000, "Protocol error");
            return fail(diag, error.ProtocolError, "expected JSON E2EE ServerHello", .{});
        }
        {
            const parsed = std.json.parseFromSlice(std.json.Value, a, m.data, .{}) catch |e| {
                ws.sendClose(1000, "Invalid JSON");
                return fail(diag, e, "invalid JSON from host: {s}", .{@errorName(e)});
            };
            defer parsed.deinit();
            if (parsed.value == .object and std.mem.eql(u8, mux.headerString(parsed.value.object, "t"), "e2ee_error")) {
                ws.sendClose(1000, "Rejected");
                return fail(diag, error.Rejected, "{s}: {s}", .{ mux.headerString(parsed.value.object, "code"), mux.headerString(parsed.value.object, "message") });
            }
        }
        const res = hs.processServerHello(a, m.data) catch |e| {
            ws.sendClose(1000, "Auth failed");
            return fail(diag, e, "{s}", .{e2ee.errorText(e)});
        };
        defer a.free(res.finish_json);
        const host_name = if (res.host_name.len > 0) res.host_name else blk: {
            a.free(res.host_name);
            break :blk try a.dupe(u8, cred.host_name);
        };
        errdefer a.free(host_name);
        ws.sendText(res.finish_json) catch |e| {
            ws.sendClose(1000, "Send finish failed");
            return fail(diag, e, "send finish failed: {s}", .{@errorName(e)});
        };
        dog.done.store(true, .release);
        dog_thread.join();
        dog_joined = true;
        if (dog.interrupted.load(.acquire)) return fail(diag, error.Canceled, "context canceled", .{});
        if (dog.fired.load(.acquire)) return fail(diag, error.HandshakeTimeout, "E2EE handshake timed out", .{});

        const self = try a.create(Client);
        errdefer a.destroy(self);
        var cred_copy = try cloneCredential(a, cred);
        errdefer cred_copy.deinit(a);
        self.* = .{
            .a = a,
            .ws = ws,
            .session = res.session,
            .credential = cred_copy,
            .sas = res.session.sas,
            .host_name = host_name,
            .opts = opts,
        };
        self.reader = try std.Thread.spawn(.{}, readLoop, .{self});
        keep = true;
        return self;
    }

    /// Closes the tunnel (Go Close) and frees the client.
    pub fn deinit(self: *Client) void {
        self.close(1000, "Done");
        if (self.reader) |t| t.join();
        const a = self.a;
        var it = self.pending_http.valueIterator();
        while (it.next()) |p| p.*.release();
        self.pending_http.deinit(a);
        self.pending_pings.deinit(a);
        self.credential.deinit(a);
        a.free(self.host_name);
        self.ws.destroy(a);
        a.destroy(self);
    }

    /// Sends a close frame and stops the reader. Safe to call more than once.
    pub fn close(self: *Client, code: u16, reason: []const u8) void {
        if (self.closed.swap(true, .acq_rel)) return;
        self.ws.sendClose(code, reason);
        self.ws.signalClose();
    }

    /// True once the tunnel is closed (Go Done()).
    pub fn isDone(self: *Client) bool {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        return self.done;
    }

    fn sendMuxRaw(self: *Client, typ: u8, header_json: []const u8, payload: []const u8) !void {
        if (self.closed.load(.acquire)) return error.TunnelClosed;
        const pt = try mux.encodeFrameAlloc(self.a, typ, header_json, payload);
        defer self.a.free(pt);
        self.send_mu.lockUncancelable(io());
        defer self.send_mu.unlock(io());
        if (self.closed.load(.acquire)) return error.TunnelClosed;
        const rec = try self.session.sealAlloc(self.a, pt);
        defer self.a.free(rec);
        try self.ws.sendBinary(rec);
    }

    fn sendMux(self: *Client, typ: u8, header: anytype, payload: []const u8) !void {
        const hdr = try std.json.Stringify.valueAlloc(self.a, header, .{});
        defer self.a.free(hdr);
        return self.sendMuxRaw(typ, hdr, payload);
    }

    /// Measures the E2EE round trip in milliseconds (Go Ping).
    pub fn ping(self: *Client, timeout_ms: u64, diag: ?*Diag) !i64 {
        return self.pingCancelable(timeout_ms, null, diag);
    }

    /// Go Ping(ctx): stops with "context canceled" once interrupt is true.
    pub fn pingCancelable(self: *Client, timeout_ms: u64, interrupt: ?*const std.atomic.Value(bool), diag: ?*Diag) !i64 {
        if (self.closed.load(.acquire)) return fail(diag, error.TunnelClosed, "E2EE tunnel is closed", .{});
        var ts = std.Io.Clock.real.now(io()).toMilliseconds();
        self.mu.lockUncancelable(io());
        while (self.pending_pings.contains(ts)) ts += 1;
        self.pending_pings.put(self.a, ts, false) catch |e| {
            self.mu.unlock(io());
            return e;
        };
        self.mu.unlock(io());
        const started = nowMs();
        self.sendMux(mux.ping, .{ .ts = ts }, "") catch |e| {
            self.mu.lockUncancelable(io());
            _ = self.pending_pings.remove(ts);
            self.mu.unlock(io());
            return fail(diag, e, "E2EE tunnel is closed", .{});
        };
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        while (true) {
            if (self.pending_pings.get(ts)) |got| if (got) {
                _ = self.pending_pings.remove(ts);
                return nowMs() - started;
            };
            if (self.done) {
                _ = self.pending_pings.remove(ts);
                return fail(diag, error.TunnelClosed, "E2EE tunnel closed", .{});
            }
            if (timeout_ms > 0 and nowMs() - started >= @as(i64, @intCast(timeout_ms))) {
                _ = self.pending_pings.remove(ts);
                return fail(diag, error.Timeout, "context deadline exceeded", .{});
            }
            if (interrupt) |f| if (f.load(.acquire)) {
                _ = self.pending_pings.remove(ts);
                return fail(diag, error.Canceled, "context canceled", .{});
            };
            self.cv.waitTimeout(io(), &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
        }
    }

    /// Starts an E2EE HTTP request (Go DoHTTP). With has_body, send the body with writeBody and
    /// endBody, then waitHead. headers are sent with lower-case names and joined values.
    pub fn startHttp(self: *Client, method_in: []const u8, path_in: []const u8, headers: *const http1.Headers, has_body: bool, diag: ?*Diag) !*HttpCall {
        const a = self.a;
        if (self.closed.load(.acquire)) return fail(diag, error.TunnelClosed, "E2EE tunnel is closed", .{});
        const n = self.counter.fetchAdd(1, .acq_rel) + 1;
        const call = try a.create(HttpCall);
        call.* = .{ .client = self, .id = try std.fmt.allocPrint(a, "h{d}", .{n}), .body = Pipe.init(a) };
        self.mu.lockUncancelable(io());
        self.pending_http.put(a, call.id, call) catch |e| {
            self.mu.unlock(io());
            call.refs.store(1, .release);
            call.release();
            return e;
        };
        self.mu.unlock(io());

        var method_buf: [32]u8 = undefined;
        const method_len = @min(method_in.len, method_buf.len);
        std.ascii.upperString(method_buf[0..method_len], method_in[0..method_len]);
        const method = if (method_len == 0) "GET" else method_buf[0..method_len];
        const path = if (path_in.len == 0) "/" else path_in;
        const is_get_head = std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD");
        const with_body = has_body and !is_get_head;

        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("id");
        try js.write(call.id);
        try js.objectField("method");
        try js.write(method);
        try js.objectField("path");
        try js.write(path);
        try js.objectField("headers");
        try js.beginObject();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var kit = seen.keyIterator();
            while (kit.next()) |k| a.free(k.*);
            seen.deinit(a);
        }
        for (headers.list.items) |h| {
            const lower = mux.lowerInPlace(try a.dupe(u8, h.name));
            if (seen.contains(lower)) {
                a.free(lower);
                continue;
            }
            try seen.put(a, lower, {});
            const joined = (try headers.joinedAlloc(a, h.name)).?;
            defer a.free(joined);
            try js.objectField(lower);
            try js.write(joined);
        }
        try js.endObject();
        try js.objectField("hasBody");
        try js.write(with_body);
        try js.endObject();
        self.sendMuxRaw(mux.http_req_head, out.written(), "") catch |e| {
            call.deinit();
            return fail(diag, e, "E2EE tunnel is closed", .{});
        };
        return call;
    }

    /// Sends a custom E2EE message (Go SendMessage with a JSON, text or binary payload).
    pub fn sendMessage(self: *Client, channel: []const u8, content_type: []const u8, body: []const u8, id: []const u8, reply_to: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.a);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("channel");
        try js.write(channel);
        try js.objectField("contentType");
        try js.write(content_type);
        if (id.len > 0) {
            try js.objectField("id");
            try js.write(id);
        }
        if (reply_to.len > 0) {
            try js.objectField("replyTo");
            try js.write(reply_to);
        }
        try js.endObject();
        return self.sendMuxRaw(mux.msg, out.written(), body);
    }

    fn readLoop(self: *Client) void {
        const a = self.a;
        while (true) {
            const m = self.ws.recvAlloc(a, 64 << 20) catch |e| {
                if (e == error.Timeout and !self.closed.load(.acquire)) continue;
                break;
            };
            defer m.deinit(a);
            if (!m.is_binary) {
                self.close(4401, "Plaintext frame rejected");
                break;
            }
            const pt = self.session.openAlloc(a, m.data) catch {
                self.close(4401, "E2EE decrypt failed");
                break;
            };
            defer a.free(pt);
            var frame = mux.decodeFrame(a, pt) catch {
                self.close(4401, "Invalid mux frame");
                break;
            };
            defer frame.deinit();
            self.dispatch(&frame);
        }
        self.handleClosed();
    }

    fn handleClosed(self: *Client) void {
        self.closed.store(true, .release);
        const code = self.ws.closeCode();
        var d: Diag = .{};
        d.set("E2EE tunnel closed ({d}): {s}", .{ code, "" });
        self.mu.lockUncancelable(io());
        var it = self.pending_http.valueIterator();
        while (it.next()) |pp| {
            const p = pp.*;
            if (!p.head_done) {
                p.head_done = true;
                p.head_err = self.a.dupe(u8, d.text()) catch null;
            }
            p.body.closeWithError(d.text());
            p.release();
        }
        self.pending_http.clearRetainingCapacity();
        self.done = true;
        self.close_code = code;
        self.cv.broadcast(io());
        self.mu.unlock(io());
        if (self.opts.on_close) |cb| cb(self.opts.ctx, code, "");
    }

    fn dispatch(self: *Client, frame: *const mux.Frame) void {
        const a = self.a;
        const hdr = frame.header();
        const id = frame.str("id");
        switch (frame.typ) {
            mux.pong => {
                const ts = mux.headerInt(hdr, "ts", 0);
                self.mu.lockUncancelable(io());
                defer self.mu.unlock(io());
                if (self.pending_pings.getPtr(ts)) |p| p.* = true;
                self.cv.broadcast(io());
            },
            mux.msg => {
                const cb = self.opts.on_message orelse return;
                var channel = frame.str("channel");
                if (channel.len == 0) channel = "default";
                var ct = frame.str("contentType");
                if (ct.len == 0) ct = "binary";
                cb(self.opts.ctx, .{ .channel = channel, .content_type = ct, .data = frame.payload, .id = id, .reply_to = frame.str("replyTo") });
            },
            mux.http_res_head => {
                self.mu.lockUncancelable(io());
                defer self.mu.unlock(io());
                const p = self.pending_http.get(id) orelse return;
                if (p.head_done) return;
                const status = mux.headerInt(hdr, "status", 200);
                p.status = @intCast(std.math.clamp(status, 0, 999));
                if (mux.headerStringMap(hdr, "headers")) |hm| {
                    var it = hm.iterator();
                    while (it.next()) |e| if (e.value_ptr.* == .string) p.headers.add(a, e.key_ptr.*, e.value_ptr.string) catch {};
                }
                p.head_done = true;
                if (p.status == 204 or p.status == 304) p.body.close();
                self.cv.broadcast(io());
            },
            mux.http_res_body => {
                self.mu.lockUncancelable(io());
                defer self.mu.unlock(io());
                const p = self.pending_http.get(id) orelse return;
                p.body.write(frame.payload) catch {};
            },
            mux.http_res_end => {
                self.mu.lockUncancelable(io());
                defer self.mu.unlock(io());
                const kv = self.pending_http.fetchRemove(id) orelse return;
                kv.value.finished = true;
                kv.value.body.close();
                kv.value.release();
            },
            mux.http_err => {
                self.mu.lockUncancelable(io());
                defer self.mu.unlock(io());
                const kv = self.pending_http.fetchRemove(id) orelse return;
                const p = kv.value;
                var msg = frame.str("message");
                if (msg.len == 0) msg = "Host HTTP error";
                if (!p.head_done) {
                    p.head_done = true;
                    p.head_err = a.dupe(u8, msg) catch null;
                }
                p.body.closeWithError(msg);
                p.release();
                self.cv.broadcast(io());
            },
            else => {},
        }
    }
};

/// Deep copy of a PeerCredential.
pub fn cloneCredential(a: Allocator, c: relay.PeerCredential) !relay.PeerCredential {
    var out: relay.PeerCredential = .{ .version = c.version };
    errdefer out.deinit(a);
    inline for (.{ "mode", "relay_url", "routing_token", "peer_id", "peer_secret", "host_name", "host_fingerprint", "created_at" }) |f| {
        if (@field(c, f).len > 0) @field(out, f) = try a.dupe(u8, @field(c, f));
    }
    return out;
}

const Watchdog = struct {
    ws: *http.WsConn,
    deadline_ms: i64,
    interrupt: ?*const std.atomic.Value(bool) = null,
    done: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),
    interrupted: std.atomic.Value(bool) = .init(false),

    fn run(w: *Watchdog) void {
        while (!w.done.load(.acquire)) {
            const cancel = if (w.interrupt) |f| f.load(.acquire) else false;
            if (cancel or nowMs() >= w.deadline_ms) {
                if (cancel) w.interrupted.store(true, .release);
                w.fired.store(true, .release);
                w.ws.sendClose(1000, "Handshake timeout");
                w.ws.signalClose();
                return;
            }
            sleepMs(50);
        }
    }
};

// -- local HTTP proxy (kephal relay connect --listen) ----------------------------------

/// Go net/http canonical header key ("content-type" -> "Content-Type").
pub fn canonicalHeaderAlloc(a: Allocator, name: []const u8) ![]u8 {
    const out = try a.dupe(u8, name);
    var upper = true;
    for (out) |*c| {
        c.* = if (upper) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
        upper = c.* == '-';
    }
    return out;
}

/// Splits "host:port" (host may be empty or [v6]) into an IP address. "localhost" means 127.0.0.1.
pub fn parseListenAddress(text: []const u8) !std.Io.net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.MissingPort;
    var host = text[0..colon];
    const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return error.InvalidPort;
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    if (host.len == 0) return .{ .ip4 = .unspecified(port) };
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .{ .ip4 = .loopback(port) };
    return std.Io.net.IpAddress.parse(host, port) catch error.UnknownHost;
}

pub const LocalProxy = struct {
    a: Allocator,
    client: *Client,
    server: std.Io.net.Server,
    addr: std.Io.net.IpAddress,
    stopping: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    /// Listens on listen_addr and serves in a background thread.
    pub fn start(a: Allocator, client: *Client, listen_addr: []const u8, diag: ?*Diag) !*LocalProxy {
        const addr = parseListenAddress(listen_addr) catch |e| return fail(diag, e, "listen tcp {s}: {s}", .{ listen_addr, switch (e) {
            error.MissingPort => "missing port in address",
            error.InvalidPort => "invalid port",
            else => "no such host",
        } });
        const server = addr.listen(io(), .{ .reuse_address = true }) catch |e| return fail(diag, e, "listen tcp {s}: bind: {s}", .{ listen_addr, switch (e) {
            error.AddressInUse => "address already in use",
            else => @errorName(e),
        } });
        const self = try a.create(LocalProxy);
        self.* = .{ .a = a, .client = client, .server = server, .addr = server.socket.address };
        self.thread = std.Thread.spawn(.{}, acceptLoop, .{self}) catch |e| {
            self.server.deinit(io());
            a.destroy(self);
            return e;
        };
        return self;
    }

    pub fn port(self: *const LocalProxy) u16 {
        return self.addr.getPort();
    }

    /// Stops accepting, waits for the open requests (at most ~3 s) and frees the proxy.
    pub fn stop(self: *LocalProxy) void {
        self.stopping.store(true, .release);
        // Wake the blocked accept with a local connection.
        var wake: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port()) };
        if (self.addr == .ip6) wake = .{ .ip6 = .loopback(self.port()) };
        if (wake.connect(io(), .{ .mode = .stream })) |s| s.close(io()) else |_| {}
        if (self.thread) |t| t.join();
        var waited: u32 = 0;
        while (self.active.load(.acquire) > 0 and waited < 300) : (waited += 1) sleepMs(10);
        self.server.deinit(io());
        self.a.destroy(self);
    }

    fn acceptLoop(self: *LocalProxy) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(io()) catch {
                if (self.stopping.load(.acquire)) return;
                sleepMs(10);
                continue;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(io());
                return;
            }
            _ = self.active.fetchAdd(1, .acq_rel);
            const t = std.Thread.spawn(.{}, serveConn, .{ self, stream }) catch {
                _ = self.active.fetchSub(1, .acq_rel);
                stream.close(io());
                continue;
            };
            t.detach();
        }
    }

    fn serveConn(self: *LocalProxy, stream: std.Io.net.Stream) void {
        defer _ = self.active.fetchSub(1, .acq_rel);
        const a = self.a;
        const conn = http1.Conn.fromStream(a, stream) catch {
            stream.close(io());
            return;
        };
        defer conn.close(a);
        self.handle(conn) catch {};
    }

    fn writeError(conn: *http1.Conn, status: u16, msg: []const u8) !void {
        const w = conn.w();
        try w.print("HTTP/1.1 {d} {s}\r\nContent-Type: text/plain; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}\n", .{ status, http1.statusText(status), msg.len + 1, msg });
        try w.flush();
    }

    fn handle(self: *LocalProxy, conn: *http1.Conn) !void {
        const a = self.a;
        var req = http1.readHead(a, conn.r()) catch return;
        defer req.deinit(a);
        var parts = std.mem.splitScalar(u8, req.start, ' ');
        const method = parts.next() orelse return;
        var target = parts.next() orelse return writeError(conn, 400, "Bad Request");
        const version = parts.next() orelse "HTTP/1.0";
        // Absolute-form: keep only the request URI like Go r.URL.RequestURI().
        if (std.ascii.startsWithIgnoreCase(target, "http://") or std.ascii.startsWithIgnoreCase(target, "https://")) {
            const after = std.mem.indexOf(u8, target, "://").? + 3;
            const slash = std.mem.indexOfScalarPos(u8, target, after, '/');
            target = if (slash) |s| target[s..] else "/";
        }
        var fwd: http1.Headers = .{};
        defer fwd.deinit(a);
        for (req.headers.list.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "host") or std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) continue;
            try fwd.add(a, h.name, h.value);
        }
        const body_kind = http1.requestBodyKind(&req.headers) catch return writeError(conn, 400, "Bad Request");
        const is_get_head = std.ascii.eqlIgnoreCase(method, "GET") or std.ascii.eqlIgnoreCase(method, "HEAD");
        var diag: Diag = .{};
        const call = self.client.startHttp(method, target, &fwd, !is_get_head, &diag) catch return writeError(conn, 502, diag.text());
        defer call.deinit();
        if (!is_get_head) {
            var body = http1.BodyReader.init(body_kind);
            const buf = try a.alloc(u8, 64 * 1024);
            defer a.free(buf);
            while (true) {
                const n = body.next(conn.r(), buf) catch {
                    self.client.sendMux(mux.http_cancel, .{ .id = call.id }, "") catch {};
                    return;
                };
                if (n == 0) break;
                call.writeBody(buf[0..n]) catch return writeError(conn, 502, "E2EE tunnel is closed");
            }
            call.endBody() catch return writeError(conn, 502, "E2EE tunnel is closed");
        }
        call.waitHead(0, &diag) catch return writeError(conn, 502, diag.text());

        const w = conn.w();
        const chunked = call.headers.get("content-length") == null and std.mem.eql(u8, version, "HTTP/1.1") and !std.ascii.eqlIgnoreCase(method, "HEAD") and call.status != 204 and call.status != 304;
        try w.print("HTTP/1.1 {d} {s}\r\n", .{ call.status, http1.statusText(call.status) });
        for (call.headers.list.items) |h| {
            if (http1.isHopByHop(h.name)) continue;
            const canon = try canonicalHeaderAlloc(a, h.name);
            defer a.free(canon);
            try w.print("{s}: {s}\r\n", .{ canon, h.value });
        }
        if (chunked) try w.writeAll("Transfer-Encoding: chunked\r\n");
        try w.writeAll("Connection: close\r\n\r\n");
        try w.flush();
        while (true) switch (call.readBody(0)) {
            .data => |d| {
                defer a.free(d);
                if (chunked) try http1.writeChunk(w, d) else {
                    try w.writeAll(d);
                    try w.flush();
                }
            },
            .eof => break,
            .failed => return,
            .timeout => {},
        };
        if (chunked) try http1.writeLastChunk(w);
    }
};

test "canonical header names and listen addresses" {
    const a = std.testing.allocator;
    const c = try canonicalHeaderAlloc(a, "content-TYPE");
    defer a.free(c);
    try std.testing.expectEqualStrings("Content-Type", c);
    const x = try parseListenAddress("127.0.0.1:9090");
    try std.testing.expectEqual(@as(u16, 9090), x.getPort());
    _ = try parseListenAddress(":0");
    _ = try parseListenAddress("localhost:1");
    _ = try parseListenAddress("[::1]:2");
    try std.testing.expectError(error.MissingPort, parseListenAddress("127.0.0.1"));
    try std.testing.expectError(error.UnknownHost, parseListenAddress("no.such.host:1"));
}
