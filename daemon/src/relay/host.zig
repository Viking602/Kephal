//! Wire host of Go `relay.KephalRelayHost` (host.go): it registers with the relay server,
//! accepts peers with a stored credential over the 1-RTT E2EE handshake, runs the inner mux and
//! reverse-proxies E2EE HTTP requests and WebSockets to the target URL.
//!
//! Relay protocol (agent socket ws(s)://<relay>/agent?th=<tokenHash>):
//!   host -> relay: register {tokenHash, name, ver, proto, key}, ping, wclose, werr, wopened, hres...
//!   relay -> host: registered {proto}, error, wopen {id, path}, wmsg, wclose, hreq, pong
//!   peer frames (proto >= 2): binary [kind][idLen][id][payload] (kind 3 binary, 4 text).
//!
//! Threads: start() registers in the caller's thread. A supervisor thread reads the relay socket and
//! reconnects; a pinger thread keeps it alive; HTTP and WebSocket proxy work runs in worker threads.
//! Every write to the relay socket holds send_mu, so the E2EE records leave in sequence order.
const std = @import("std");
const builtin = @import("builtin");
const relay = @import("relay.zig");
const mux = @import("mux.zig");
const e2ee = @import("e2ee.zig");
const peerstore = @import("peerstore.zig");
const pairing = @import("pairing.zig");
const http1 = @import("http1.zig");
const Pipe = @import("pipe.zig").Pipe;
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;
const Diag = pairing.Diag;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: u64) void {
    std.Io.sleep(io(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

pub const Status = enum { disconnected, connecting, connected };

/// An authenticated peer connection. The strings live as long as the session.
pub const PeerInfo = struct {
    socket_id: []const u8,
    peer_id: []const u8,
    label: []const u8,
    sas: []const u8,
};

/// A custom E2EE message (mux type 20).
pub const Message = struct {
    channel: []const u8,
    content_type: []const u8,
    data: []const u8,
    id: []const u8,
    reply_to: []const u8,
};

/// Callbacks. They run in host threads; they must not call stop() or deinit().
pub const Events = struct {
    ctx: ?*anyopaque = null,
    on_status: ?*const fn (ctx: ?*anyopaque, st: Status) void = null,
    on_peer_connected: ?*const fn (ctx: ?*anyopaque, peer: PeerInfo) void = null,
    on_peer_disconnected: ?*const fn (ctx: ?*anyopaque, peer: PeerInfo) void = null,
    on_error: ?*const fn (ctx: ?*anyopaque, msg: []const u8) void = null,
    on_message: ?*const fn (ctx: ?*anyopaque, host: *Host, peer: PeerInfo, msg: Message) void = null,
};

pub const Options = struct {
    relay_url: []const u8,
    host_name: []const u8 = "",
    registration_key: []const u8 = "",
    target_http_url: []const u8 = "",
    store: *peerstore.FilePeerStore,
    ping_interval_ms: u64 = 25_000,
    auto_reconnect: bool = true,
    events: Events = .{},
};

/// Go SanitizeCloseCode: 1000 or 3000..4999, else 1000.
pub fn sanitizeCloseCode(code: i64) u16 {
    if (code == 1000 or (code >= 3000 and code <= 4999)) return @intCast(code);
    return 1000;
}

/// Display name of the host: the configured name, else the OS host name, else "Kephal Host".
pub fn hostNameAlloc(a: Allocator, configured: []const u8) ![]u8 {
    const t = std.mem.trim(u8, configured, " \t\r\n");
    if (t.len > 0) return a.dupe(u8, t);
    if (builtin.os.tag == .windows) return relay.effectiveHostNameAlloc(a, "");
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hn = std.posix.gethostname(&buf) catch return a.dupe(u8, "Kephal Host");
    const ht = std.mem.trim(u8, hn, " \t\r\n");
    return a.dupe(u8, if (ht.len > 0) ht else "Kephal Host");
}

const Stage = enum { awaiting_hello, awaiting_finish, ready };

const HttpReq = struct {
    refs: std.atomic.Value(u32) = .init(1),
    id: []u8,
    method: []u8,
    path: []u8,
    headers: http1.Headers = .{},
    body: Pipe,
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Target connection while the request runs (guarded by the session mutex).
    conn: ?*http1.Conn = null,

    fn release(self: *HttpReq, a: Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        a.free(self.id);
        a.free(self.method);
        a.free(self.path);
        self.headers.deinit(a);
        self.body.deinit();
        a.destroy(self);
    }
};

const VirtualWs = struct {
    refs: std.atomic.Value(u32) = .init(1),
    id: []u8,
    upstream: *http.WsConn,
    closed: std.atomic.Value(bool) = .init(false),

    fn release(self: *VirtualWs, a: Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.upstream.destroy(a);
        a.free(self.id);
        a.destroy(self);
    }
};

const PeerSession = struct {
    refs: std.atomic.Value(u32) = .init(1),
    socket_id: []u8,
    stage: Stage = .awaiting_hello,
    handshake: ?e2ee.HostHandshake = null,
    session: ?relay.E2eeSession = null,
    peer_id: []u8 = &.{},
    label: []u8 = &.{},
    sas: [6]u8 = "000000".*,
    closed: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    http_reqs: std.StringHashMapUnmanaged(*HttpReq) = .empty,
    vws: std.StringHashMapUnmanaged(*VirtualWs) = .empty,

    fn info(self: *const PeerSession) PeerInfo {
        return .{ .socket_id = self.socket_id, .peer_id = self.peer_id, .label = self.label, .sas = &self.sas };
    }

    fn release(self: *PeerSession, a: Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.handshake) |*h| h.deinit(a);
        self.http_reqs.deinit(a);
        self.vws.deinit(a);
        a.free(self.socket_id);
        a.free(self.peer_id);
        a.free(self.label);
        a.destroy(self);
    }
};

pub const Host = struct {
    a: Allocator,
    relay_url: []u8,
    host_name: []u8,
    registration_key: []u8,
    target: []u8,
    store: *peerstore.FilePeerStore,
    ping_interval_ms: u64,
    auto_reconnect: bool,
    events: Events,

    mu: std.Io.Mutex = .init,
    status: Status = .disconnected,
    identity: ?relay.HostTunnelIdentity = null,
    sessions: std.StringHashMapUnmanaged(*PeerSession) = .empty,

    /// Guards socket and proto, and serializes every write to the relay socket.
    send_mu: std.Io.Mutex = .init,
    socket: ?*http.WsConn = null,
    proto: i64 = 1,

    stopped: std.atomic.Value(bool) = .init(false),
    workers: std.atomic.Value(u32) = .init(0),
    supervisor: ?std.Thread = null,
    pinger: ?std.Thread = null,

    pub fn init(a: Allocator, opts: Options, diag: ?*Diag) !*Host {
        const norm = relay.normalizeRelayHttpUrlAlloc(a, opts.relay_url) catch |e| {
            if (diag) |d| describeRelayUrlError(d, opts.relay_url);
            return e;
        };
        errdefer a.free(norm);
        const name = try hostNameAlloc(a, opts.host_name);
        errdefer a.free(name);
        const key = try a.dupe(u8, std.mem.trim(u8, opts.registration_key, " \t\r\n"));
        errdefer a.free(key);
        const target = try a.dupe(u8, std.mem.trimEnd(u8, std.mem.trim(u8, opts.target_http_url, " \t\r\n"), "/"));
        errdefer a.free(target);
        const self = try a.create(Host);
        self.* = .{
            .a = a,
            .relay_url = norm,
            .host_name = name,
            .registration_key = key,
            .target = target,
            .store = opts.store,
            .ping_interval_ms = if (opts.ping_interval_ms == 0) 25_000 else opts.ping_interval_ms,
            .auto_reconnect = opts.auto_reconnect,
            .events = opts.events,
        };
        return self;
    }

    /// Stops the host (when running) and frees it.
    pub fn deinit(self: *Host) void {
        self.stop();
        const a = self.a;
        if (self.identity) |*id| id.deinit(a);
        self.sessions.deinit(a);
        a.free(self.relay_url);
        a.free(self.host_name);
        a.free(self.registration_key);
        a.free(self.target);
        a.destroy(self);
    }

    pub fn relayUrl(self: *const Host) []const u8 {
        return self.relay_url;
    }

    pub fn hostName(self: *const Host) []const u8 {
        return self.host_name;
    }

    /// The tunnel identity after start(); borrowed from the host.
    pub fn tunnelIdentity(self: *Host) ?relay.HostTunnelIdentity {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        return self.identity;
    }

    pub fn getStatus(self: *Host) Status {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        return self.status;
    }

    /// Number of peers with a ready E2EE session.
    pub fn connectedCount(self: *Host) usize {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        var n: usize = 0;
        var it = self.sessions.valueIterator();
        while (it.next()) |s| {
            if (s.*.stage == .ready) n += 1;
        }
        return n;
    }

    /// Loads or creates the tunnel identity, registers with the relay and starts the threads.
    pub fn start(self: *Host, diag: ?*Diag) !void {
        self.stopped.store(false, .release);
        var existing = self.store.getIdentity(self.a) catch |e| return pairing.fail(diag, e, "read peer store {s}: {s}", .{ self.store.path, @errorName(e) });
        if (existing == null) {
            var fresh = try relay.generateHostTunnelIdentityAlloc(self.a);
            errdefer fresh.deinit(self.a);
            self.store.saveIdentity(fresh) catch |e| return pairing.fail(diag, e, "write peer store {s}: {s}", .{ self.store.path, @errorName(e) });
            existing = fresh;
        }
        self.mu.lockUncancelable(io());
        if (self.identity) |*old| old.deinit(self.a);
        self.identity = existing;
        self.mu.unlock(io());

        try self.connectOnce(diag);
        self.supervisor = std.Thread.spawn(.{}, superviseLoop, .{self}) catch |e| {
            self.closeSocket(1000, "Host stopping");
            return e;
        };
        self.pinger = std.Thread.spawn(.{}, pingLoop, .{self}) catch null;
    }

    /// Closes the relay socket and every peer session (Go Stop).
    pub fn stop(self: *Host) void {
        if (self.stopped.swap(true, .acq_rel)) {
            self.joinThreads();
            return;
        }
        self.send_mu.lockUncancelable(io());
        if (self.socket) |ws| {
            ws.sendClose(1000, "Host stopping");
            ws.signalClose();
        }
        self.send_mu.unlock(io());
        self.joinThreads();
        // A start() that failed before the supervisor ran leaves no socket behind; clean the rest.
        self.cleanupAllSessions();
        // Workers end once their session is closed; a WebSocket dial can take up to its 15 s timeout.
        var waited: u32 = 0;
        while (self.workers.load(.acquire) > 0 and waited < 1600) : (waited += 1) sleepMs(10);
        self.setStatus(.disconnected);
    }

    fn joinThreads(self: *Host) void {
        if (self.supervisor) |t| t.join();
        self.supervisor = null;
        if (self.pinger) |t| t.join();
        self.pinger = null;
    }

    fn closeSocket(self: *Host, code: u16, reason: []const u8) void {
        self.send_mu.lockUncancelable(io());
        const ws = self.socket;
        self.socket = null;
        self.send_mu.unlock(io());
        if (ws) |w| {
            w.sendClose(code, reason);
            w.destroy(self.a);
        }
    }

    fn setStatus(self: *Host, st: Status) void {
        self.mu.lockUncancelable(io());
        const changed = self.status != st;
        self.status = st;
        self.mu.unlock(io());
        if (changed) if (self.events.on_status) |cb| cb(self.events.ctx, st);
    }

    fn emitError(self: *Host, msg: []const u8) void {
        if (self.events.on_error) |cb| cb(self.events.ctx, msg);
    }

    /// Opens the agent socket and waits for "registered" (Go connectOnce).
    fn connectOnce(self: *Host, diag: ?*Diag) !void {
        self.setStatus(.connecting);
        const a = self.a;
        const token_hash = blk: {
            self.mu.lockUncancelable(io());
            defer self.mu.unlock(io());
            const id = self.identity orelse {
                self.status = .disconnected;
                return pairing.fail(diag, error.MissingIdentity, "missing host tunnel identity", .{});
            };
            break :blk try a.dupe(u8, id.token_hash);
        };
        defer a.free(token_hash);
        const path = try std.fmt.allocPrint(a, "/agent?th={s}", .{token_hash});
        defer a.free(path);
        const ws_url = try relay.toRelayWsUrlAlloc(a, self.relay_url, path);
        defer a.free(ws_url);
        const ws = http.WsConn.connect(a, ws_url, &.{}, 15_000) catch |e| {
            self.setStatus(.disconnected);
            return pairing.fail(diag, e, "relay connect failed: {s}", .{@errorName(e)});
        };
        var keep = false;
        defer if (!keep) ws.destroy(a);

        const reg = try std.json.Stringify.valueAlloc(a, RegisterFrame{
            .t = "register",
            .tokenHash = token_hash,
            .name = self.host_name,
            .ver = relay.relay_version,
            .proto = relay.relay_protocol,
            .key = if (self.registration_key.len > 0) self.registration_key else null,
        }, .{ .emit_null_optional_fields = false });
        defer a.free(reg);
        ws.sendText(reg) catch |e| {
            ws.sendClose(1000, "Register failed");
            self.setStatus(.disconnected);
            return pairing.fail(diag, e, "relay register send failed: {s}", .{@errorName(e)});
        };

        // 15 s registration deadline.
        var dog: Watchdog = .{ .ws = ws, .deadline_ms = nowMs() + 15_000 };
        const dog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&dog});
        defer {
            dog.done.store(true, .release);
            dog_thread.join();
        }
        while (true) {
            const m = ws.recvAlloc(a, 1 << 20) catch |e| {
                if (e == error.Timeout and !dog.fired.load(.acquire)) continue;
                ws.sendClose(1000, "Register closed");
                self.setStatus(.disconnected);
                const why: []const u8 = if (dog.fired.load(.acquire)) "i/o timeout" else if (e == error.ConnectionClosed) "EOF" else @errorName(e);
                return pairing.fail(diag, error.RegistrationFailed, "relay closed during registration: {s}", .{why});
            };
            defer m.deinit(a);
            if (m.is_binary) continue;
            const parsed = std.json.parseFromSlice(std.json.Value, a, m.data, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const t = mux.headerString(parsed.value.object, "t");
            if (std.mem.eql(u8, t, "registered")) {
                const proto = mux.headerInt(parsed.value.object, "proto", 1);
                self.send_mu.lockUncancelable(io());
                // stop() sets stopped before it takes send_mu, so a socket set here is closed by it.
                if (self.stopped.load(.acquire)) {
                    self.send_mu.unlock(io());
                    ws.sendClose(1000, "Host stopping");
                    return pairing.fail(diag, error.HostStopped, "host stopped", .{});
                }
                self.socket = ws;
                self.proto = proto;
                self.send_mu.unlock(io());
                keep = true;
                self.setStatus(.connected);
                return;
            }
            if (std.mem.eql(u8, t, "error")) {
                var msg = mux.headerString(parsed.value.object, "message");
                if (msg.len == 0) msg = "relay registration failed";
                ws.sendClose(4003, msg);
                self.setStatus(.disconnected);
                return pairing.fail(diag, error.RegistrationRejected, "{s}", .{msg});
            }
        }
    }

    fn pingLoop(self: *Host) void {
        while (!self.stopped.load(.acquire)) {
            var waited: u64 = 0;
            while (waited < self.ping_interval_ms and !self.stopped.load(.acquire)) : (waited += 100) sleepMs(100);
            if (self.stopped.load(.acquire)) return;
            self.sendRelayText("{\"t\":\"ping\"}");
        }
    }

    fn superviseLoop(self: *Host) void {
        while (true) {
            self.send_mu.lockUncancelable(io());
            const ws_opt = self.socket;
            self.send_mu.unlock(io());
            const ws = ws_opt orelse break;
            self.serveSocket(ws);
            const code = ws.closeCode();
            self.send_mu.lockUncancelable(io());
            self.socket = null;
            self.send_mu.unlock(io());
            self.cleanupAllSessions();
            ws.destroy(self.a);
            if (self.stopped.load(.acquire)) break;
            self.setStatus(.disconnected);
            if (!self.auto_reconnect or code == 4000 or code == 4002 or code == 4003 or code == 4401) break;
            if (!self.reconnect()) break;
        }
    }

    /// Backoff loop of Go reconnectLoop. Returns true once a new socket is registered.
    fn reconnect(self: *Host) bool {
        var attempt: u6 = 0;
        while (!self.stopped.load(.acquire)) {
            var jitter: [2]u8 = undefined;
            relay.randomFill(&jitter);
            const shift: u6 = @min(attempt, 5);
            const delay: u64 = @min(@as(u64, 30_000), @as(u64, 1000) << shift) + (std.mem.readInt(u16, &jitter, .little) % 500);
            if (attempt < 63) attempt += 1;
            var waited: u64 = 0;
            while (waited < delay and !self.stopped.load(.acquire)) : (waited += 100) sleepMs(100);
            if (self.stopped.load(.acquire)) return false;
            var d: Diag = .{};
            self.connectOnce(&d) catch {
                self.emitError(d.text());
                continue;
            };
            return true;
        }
        return false;
    }

    fn serveSocket(self: *Host, ws: *http.WsConn) void {
        const a = self.a;
        while (true) {
            const m = ws.recvAlloc(a, 64 << 20) catch |e| {
                if (e == error.Timeout and !self.stopped.load(.acquire)) continue;
                return;
            };
            defer m.deinit(a);
            if (m.is_binary) {
                const f = mux.decodeBinary(m.data) orelse continue;
                if (f.kind == mux.bin_w_bin) self.onPeerRawMessage(f.id, f.payload, true) else if (f.kind == mux.bin_w_text) self.onPeerRawMessage(f.id, f.payload, false);
                continue;
            }
            const parsed = std.json.parseFromSlice(std.json.Value, a, m.data, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            self.onRelayJson(parsed.value.object);
        }
    }

    // -- relay socket writes -----------------------------------------------------------

    fn sendRelayText(self: *Host, text: []const u8) void {
        self.send_mu.lockUncancelable(io());
        defer self.send_mu.unlock(io());
        const ws = self.socket orelse return;
        ws.sendText(text) catch {};
    }

    fn sendRelayJson(self: *Host, value: anytype) void {
        const s = std.json.Stringify.valueAlloc(self.a, value, .{}) catch return;
        defer self.a.free(s);
        self.sendRelayText(s);
    }

    /// Sends one peer WebSocket frame; the caller holds send_mu.
    fn sendPeerFrameLocked(self: *Host, socket_id: []const u8, data: []const u8, is_binary: bool) !void {
        const ws = self.socket orelse return error.RelaySocketDisconnected;
        if (self.proto >= 2) {
            const pkt = try mux.encodeBinaryAlloc(self.a, if (is_binary) mux.bin_w_bin else mux.bin_w_text, socket_id, data);
            defer self.a.free(pkt);
            return ws.sendBinary(pkt);
        }
        const s = if (is_binary) blk: {
            const enc = std.base64.standard.Encoder;
            const b = try self.a.alloc(u8, enc.calcSize(data.len));
            defer self.a.free(b);
            _ = enc.encode(b, data);
            break :blk try std.json.Stringify.valueAlloc(self.a, .{ .b = b, .id = socket_id, .t = "wmsg" }, .{});
        } else try std.json.Stringify.valueAlloc(self.a, .{ .id = socket_id, .s = data, .t = "wmsg" }, .{});
        defer self.a.free(s);
        return ws.sendText(s);
    }

    fn sendPeerFrame(self: *Host, socket_id: []const u8, data: []const u8, is_binary: bool) !void {
        self.send_mu.lockUncancelable(io());
        defer self.send_mu.unlock(io());
        return self.sendPeerFrameLocked(socket_id, data, is_binary);
    }

    /// Seals one mux frame into the peer's E2EE session and sends it.
    fn sendMuxRaw(self: *Host, sess: *PeerSession, typ: u8, header_json: []const u8, payload: []const u8) !void {
        const pt = try mux.encodeFrameAlloc(self.a, typ, header_json, payload);
        defer self.a.free(pt);
        self.send_mu.lockUncancelable(io());
        defer self.send_mu.unlock(io());
        if (sess.closed.load(.acquire)) return error.PeerSessionClosed;
        const s = &(sess.session orelse return error.SessionNotReady);
        const rec = try s.sealAlloc(self.a, pt);
        defer self.a.free(rec);
        return self.sendPeerFrameLocked(sess.socket_id, rec, true);
    }

    fn sendMux(self: *Host, sess: *PeerSession, typ: u8, header: anytype, payload: []const u8) !void {
        const hdr = try std.json.Stringify.valueAlloc(self.a, header, .{});
        defer self.a.free(hdr);
        return self.sendMuxRaw(sess, typ, hdr, payload);
    }

    /// Sends a custom E2EE message (Go sendMessage) to a ready peer, by peer ID or socket ID.
    pub fn sendMessage(self: *Host, peer: []const u8, channel: []const u8, content_type: []const u8, body: []const u8, id: []const u8, reply_to: []const u8) !void {
        const sess = self.findReadySession(peer) orelse return error.PeerNotConnected;
        defer sess.release(self.a);
        return self.sendMux(sess, mux.msg, MsgHeader{
            .channel = channel,
            .contentType = content_type,
            .id = if (id.len > 0) id else null,
            .replyTo = if (reply_to.len > 0) reply_to else null,
        }, body);
    }

    fn findReadySession(self: *Host, key: []const u8) ?*PeerSession {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (self.sessions.get(key)) |s| if (s.stage == .ready) {
            _ = s.refs.fetchAdd(1, .acq_rel);
            return s;
        };
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const s = sp.*;
            if (s.stage == .ready and std.mem.eql(u8, s.peer_id, key)) {
                _ = s.refs.fetchAdd(1, .acq_rel);
                return s;
            }
        }
        return null;
    }

    // -- relay control frames ----------------------------------------------------------

    fn onRelayJson(self: *Host, frame: std.json.ObjectMap) void {
        const t = mux.headerString(frame, "t");
        const id = mux.headerString(frame, "id");
        if (std.mem.eql(u8, t, "hreq")) {
            // STRICT E2EE: refuse every plaintext HTTP request sent through the relay.
            const body = "{\"error\":\"End-to-end encryption required\"}";
            self.sendRelayJson(.{ .headers = .{ .@"content-type" = "application/json; charset=utf-8" }, .id = id, .status = 403, .t = "hres" });
            self.send_mu.lockUncancelable(io());
            const ws = self.socket;
            const proto = self.proto;
            self.send_mu.unlock(io());
            if (proto >= 2 and ws != null) {
                const pkt = mux.encodeBinaryAlloc(self.a, mux.bin_h_chunk, id, body) catch return;
                defer self.a.free(pkt);
                self.send_mu.lockUncancelable(io());
                if (self.socket) |w| w.sendBinary(pkt) catch {};
                self.send_mu.unlock(io());
            } else {
                self.sendRelayJson(.{ .b = "eyJlcnJvciI6IkVuZC10by1lbmQgZW5jcnlwdGlvbiByZXF1aXJlZCJ9", .id = id, .t = "hchunk" });
            }
            self.sendRelayJson(.{ .id = id, .t = "hend" });
        } else if (std.mem.eql(u8, t, "wopen")) {
            const raw_path = mux.headerString(frame, "path");
            const clean = raw_path[0 .. std.mem.indexOfScalar(u8, raw_path, '?') orelse raw_path.len];
            if (!std.mem.eql(u8, clean, mux.e2ee_ws_path)) {
                self.sendRelayJson(.{ .id = id, .message = "End-to-end encryption required", .t = "werr" });
                return;
            }
            const sid = self.a.dupe(u8, id) catch return;
            const sess = self.a.create(PeerSession) catch {
                self.a.free(sid);
                return;
            };
            sess.* = .{ .socket_id = sid };
            self.mu.lockUncancelable(io());
            const old = self.sessions.fetchRemove(sid);
            self.sessions.put(self.a, sid, sess) catch {
                self.mu.unlock(io());
                sess.release(self.a);
                return;
            };
            self.mu.unlock(io());
            if (old) |kv| self.closeSession(kv.value);
            self.sendRelayJson(.{ .id = id, .t = "wopened" });
        } else if (std.mem.eql(u8, t, "wmsg")) {
            if (frame.get("b")) |bv| if (bv == .string) {
                const dec = std.base64.standard.Decoder;
                const n = dec.calcSizeForSlice(bv.string) catch return;
                const buf = self.a.alloc(u8, n) catch return;
                defer self.a.free(buf);
                dec.decode(buf, bv.string) catch return;
                self.onPeerRawMessage(id, buf, true);
                return;
            };
            if (frame.get("s")) |sv| if (sv == .string) self.onPeerRawMessage(id, sv.string, false);
        } else if (std.mem.eql(u8, t, "wclose")) {
            self.cleanupSession(id);
        }
    }

    // -- peer sessions -----------------------------------------------------------------

    fn getSession(self: *Host, socket_id: []const u8) ?*PeerSession {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        const s = self.sessions.get(socket_id) orelse return null;
        _ = s.refs.fetchAdd(1, .acq_rel);
        return s;
    }

    fn onPeerRawMessage(self: *Host, socket_id: []const u8, data: []const u8, is_binary: bool) void {
        const sess = self.getSession(socket_id) orelse return;
        defer sess.release(self.a);
        self.processPeerMessage(sess, data, is_binary) catch |e| {
            const msg = peerErrorText(e);
            const err_json = std.json.Stringify.valueAlloc(self.a, .{ .v = 1, .t = "e2ee_error", .code = "E2EE_ERROR", .message = msg }, .{}) catch return;
            defer self.a.free(err_json);
            self.sendPeerFrame(socket_id, err_json, false) catch {};
            self.sendRelayJson(.{ .t = "wclose", .id = socket_id, .code = 4401, .reason = msg[0..@min(msg.len, 120)] });
            self.cleanupSession(socket_id);
        };
    }

    fn lookupPeer(ctx: *anyopaque, a: Allocator, peer_id: []const u8) anyerror!?e2ee.PeerAuth {
        const self: *Host = @ptrCast(@alignCast(ctx));
        var p = (try self.store.getPeer(a, peer_id)) orelse return null;
        defer p.deinit(a);
        const secret = try relay.b64UrlDecodeAlloc(a, p.peer_secret);
        errdefer a.free(secret);
        const pid = try a.dupe(u8, p.peer_id);
        errdefer a.free(pid);
        return .{ .peer_id = pid, .peer_secret = secret, .label = try a.dupe(u8, p.label) };
    }

    fn freeAuth(_: *anyopaque, a: Allocator, auth: e2ee.PeerAuth) void {
        a.free(auth.peer_id);
        a.free(auth.peer_secret);
        a.free(auth.label);
    }

    fn processPeerMessage(self: *Host, sess: *PeerSession, data: []const u8, is_binary: bool) !void {
        const a = self.a;
        switch (sess.stage) {
            .awaiting_hello => {
                if (is_binary) return error.ExpectedJsonClientHello;
                const hs = try e2ee.HostHandshake.respond(a, data, self.host_name, self, lookupPeer, freeAuth);
                sess.handshake = hs;
                sess.stage = .awaiting_finish;
                try self.sendPeerFrame(sess.socket_id, hs.server_hello_json, false);
            },
            .awaiting_finish => {
                if (is_binary) return error.ExpectedJsonClientFinish;
                const hs = &(sess.handshake orelse return error.MissingHandshakeState);
                try hs.verifyFinish(a, data);
                const peer_id = try a.dupe(u8, hs.peer_id);
                errdefer a.free(peer_id);
                const label = try a.dupe(u8, hs.peer_label);
                self.mu.lockUncancelable(io());
                sess.session = hs.session;
                sess.sas = hs.session.sas;
                sess.peer_id = peer_id;
                sess.label = label;
                sess.stage = .ready;
                self.mu.unlock(io());
                hs.deinit(a);
                sess.handshake = null;
                self.touchPeer(peer_id);
                if (self.events.on_peer_connected) |cb| cb(self.events.ctx, sess.info());
            },
            .ready => {
                if (!is_binary) return error.PlaintextFrameRejected;
                const s = &(sess.session orelse return error.MissingSession);
                const pt = try s.openAlloc(a, data);
                defer a.free(pt);
                var frame = try mux.decodeFrame(a, pt);
                defer frame.deinit();
                self.dispatchMux(sess, &frame);
            },
        }
    }

    /// Records lastSeenAt of a peer (Go does this after every new session).
    fn touchPeer(self: *Host, peer_id: []const u8) void {
        var p = (self.store.getPeer(self.a, peer_id) catch return) orelse return;
        defer p.deinit(self.a);
        const now = pairing.nowRfc3339NanoAlloc(self.a) catch return;
        if (p.last_seen_at.len > 0) self.a.free(p.last_seen_at);
        p.last_seen_at = now;
        self.store.savePeer(p) catch {};
    }

    fn closeSession(self: *Host, sess: *PeerSession) void {
        const a = self.a;
        sess.closed.store(true, .release);
        sess.mu.lockUncancelable(io());
        var rit = sess.http_reqs.valueIterator();
        while (rit.next()) |rp| {
            const r = rp.*;
            r.cancelled.store(true, .release);
            r.body.closeWithError("peer disconnected");
            if (r.conn) |c| c.shutdown();
            r.release(a);
        }
        sess.http_reqs.clearRetainingCapacity();
        var wit = sess.vws.valueIterator();
        while (wit.next()) |vp| {
            const v = vp.*;
            v.closed.store(true, .release);
            v.upstream.sendClose(1001, "Peer disconnected");
            v.upstream.signalClose();
            v.release(a);
        }
        sess.vws.clearRetainingCapacity();
        sess.mu.unlock(io());
        if (sess.stage == .ready) if (self.events.on_peer_disconnected) |cb| cb(self.events.ctx, sess.info());
        sess.release(a);
    }

    fn cleanupSession(self: *Host, socket_id: []const u8) void {
        self.mu.lockUncancelable(io());
        const kv = self.sessions.fetchRemove(socket_id);
        self.mu.unlock(io());
        if (kv) |e| self.closeSession(e.value);
    }

    fn cleanupAllSessions(self: *Host) void {
        while (true) {
            self.mu.lockUncancelable(io());
            var it = self.sessions.iterator();
            const first = it.next();
            const sess: ?*PeerSession = if (first) |e| e.value_ptr.* else null;
            if (sess) |s| _ = self.sessions.remove(s.socket_id);
            self.mu.unlock(io());
            const s = sess orelse return;
            self.closeSession(s);
        }
    }

    // -- inner mux ---------------------------------------------------------------------

    fn dispatchMux(self: *Host, sess: *PeerSession, frame: *const mux.Frame) void {
        const a = self.a;
        const hdr = frame.header();
        const id = frame.str("id");
        switch (frame.typ) {
            mux.ping => self.sendMux(sess, mux.pong, .{ .ts = hdr.get("ts") }, "") catch {},
            mux.msg => {
                const cb = self.events.on_message orelse return;
                var channel = frame.str("channel");
                if (channel.len == 0) channel = "default";
                var ct = frame.str("contentType");
                if (ct.len == 0) ct = "binary";
                cb(self.events.ctx, self, sess.info(), .{ .channel = channel, .content_type = ct, .data = frame.payload, .id = id, .reply_to = frame.str("replyTo") });
            },
            mux.http_req_head => self.startHttp(sess, frame) catch |e| {
                self.sendMux(sess, mux.http_err, .{ .id = id, .status = 502, .message = @errorName(e) }, "") catch {};
            },
            mux.http_req_body => {
                sess.mu.lockUncancelable(io());
                defer sess.mu.unlock(io());
                if (sess.http_reqs.get(id)) |r| r.body.write(frame.payload) catch {};
            },
            mux.http_req_end => {
                sess.mu.lockUncancelable(io());
                defer sess.mu.unlock(io());
                if (sess.http_reqs.get(id)) |r| r.body.close();
            },
            mux.http_cancel => {
                sess.mu.lockUncancelable(io());
                const kv = sess.http_reqs.fetchRemove(id);
                if (kv) |e| {
                    e.value.cancelled.store(true, .release);
                    e.value.body.closeWithError("context canceled");
                    if (e.value.conn) |c| c.shutdown();
                }
                sess.mu.unlock(io());
                if (kv) |e| e.value.release(a);
            },
            mux.ws_open => {
                var path = frame.str("path");
                if (path.len == 0) path = "/";
                var protos: std.ArrayList(u8) = .empty;
                defer protos.deinit(a);
                if (hdr.get("protocols")) |pv| if (pv == .array) for (pv.array.items) |item| {
                    if (item != .string) continue;
                    if (protos.items.len > 0) protos.appendSlice(a, ", ") catch {};
                    protos.appendSlice(a, item.string) catch {};
                };
                self.spawnWsOpen(sess, id, path, protos.items);
            },
            mux.ws_data => {
                sess.mu.lockUncancelable(io());
                const v = sess.vws.get(id);
                if (v) |vv| _ = vv.refs.fetchAdd(1, .acq_rel);
                sess.mu.unlock(io());
                const vws = v orelse return;
                defer vws.release(a);
                if (vws.closed.load(.acquire)) return;
                if (mux.headerBool(hdr, "binary")) vws.upstream.sendBinary(frame.payload) catch {} else vws.upstream.sendText(frame.payload) catch {};
            },
            mux.ws_close => {
                sess.mu.lockUncancelable(io());
                const kv = sess.vws.fetchRemove(id);
                sess.mu.unlock(io());
                const vws = (kv orelse return).value;
                vws.closed.store(true, .release);
                vws.upstream.sendClose(@intCast(std.math.clamp(mux.headerInt(hdr, "code", 1000), 0, 65535)), frame.str("reason"));
                vws.upstream.signalClose();
                vws.release(a);
            },
            mux.stream_open => {
                var channel = frame.str("channel");
                if (channel.len == 0) channel = "default";
                var buf: [300]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "No stream handler for channel '{s}'", .{channel[0..@min(channel.len, 200)]}) catch "No stream handler";
                self.sendMux(sess, mux.stream_err, .{ .id = id, .message = msg }, "") catch {};
            },
            else => {},
        }
    }

    fn startHttp(self: *Host, sess: *PeerSession, frame: *const mux.Frame) !void {
        const a = self.a;
        const hdr = frame.header();
        var method = frame.str("method");
        if (method.len == 0) method = "GET";
        var path = frame.str("path");
        if (path.len == 0) path = "/";
        const req = try a.create(HttpReq);
        req.* = .{ .id = try a.dupe(u8, frame.str("id")), .method = try a.dupe(u8, method), .path = try a.dupe(u8, path), .body = Pipe.init(a) };
        errdefer req.release(a);
        if (mux.headerStringMap(hdr, "headers")) |hm| {
            var it = hm.iterator();
            while (it.next()) |e| if (e.value_ptr.* == .string) try req.headers.add(a, e.key_ptr.*, e.value_ptr.string);
        }
        if (mux.headerBool(hdr, "hasBody")) {
            if (frame.payload.len > 0) try req.body.write(frame.payload);
        } else req.body.close();

        sess.mu.lockUncancelable(io());
        const old = sess.http_reqs.fetchRemove(req.id);
        sess.http_reqs.put(a, req.id, req) catch |e| {
            sess.mu.unlock(io());
            return e;
        };
        _ = req.refs.fetchAdd(1, .acq_rel); // worker reference
        sess.mu.unlock(io());
        if (old) |kv| kv.value.release(a);
        _ = sess.refs.fetchAdd(1, .acq_rel);
        _ = self.workers.fetchAdd(1, .acq_rel);
        const t = std.Thread.spawn(.{}, httpWorker, .{ self, sess, req }) catch |e| {
            _ = self.workers.fetchSub(1, .acq_rel);
            sess.release(a);
            req.release(a);
            return e;
        };
        t.detach();
    }

    fn httpWorker(self: *Host, sess: *PeerSession, req: *HttpReq) void {
        const a = self.a;
        defer {
            sess.mu.lockUncancelable(io());
            if (sess.http_reqs.get(req.id)) |cur| if (cur == req) {
                _ = sess.http_reqs.remove(req.id);
                req.release(a);
            };
            sess.mu.unlock(io());
            req.release(a);
            sess.release(a);
            _ = self.workers.fetchSub(1, .acq_rel);
        }
        var diag: Diag = .{};
        self.executeHttp(sess, req, &diag) catch |e| {
            if (req.cancelled.load(.acquire) or sess.closed.load(.acquire)) return;
            const msg = if (diag.len > 0) diag.text() else @errorName(e);
            self.sendMux(sess, mux.http_err, .{ .id = req.id, .status = 502, .message = msg }, "") catch {};
        };
    }

    fn sendResHead(self: *Host, sess: *PeerSession, id: []const u8, status: u16, headers: *const http1.Headers) !void {
        const a = self.a;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("id");
        try js.write(id);
        try js.objectField("status");
        try js.write(status);
        try js.objectField("headers");
        try js.beginObject();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var kit = seen.keyIterator();
            while (kit.next()) |k| a.free(k.*);
            seen.deinit(a);
        }
        for (headers.list.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) continue;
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
        try js.endObject();
        try self.sendMuxRaw(sess, mux.http_res_head, out.written(), "");
    }

    fn executeHttp(self: *Host, sess: *PeerSession, req: *HttpReq, diag: *Diag) !void {
        const a = self.a;
        if (self.target.len == 0) {
            var h: http1.Headers = .{};
            defer h.deinit(a);
            try h.add(a, "Content-Type", "application/json");
            try self.sendResHead(sess, req.id, 501, &h);
            try self.sendMux(sess, mux.http_res_body, .{ .id = req.id }, "{\"error\":\"No HTTP target or handler configured on Host\"}");
            try self.sendMux(sess, mux.http_res_end, .{ .id = req.id }, "");
            return;
        }
        const target = http1.parseTarget(self.target) catch |e| return pairing.fail(diag, e, "invalid target URL {s}", .{self.target});
        const is_head = std.ascii.eqlIgnoreCase(req.method, "HEAD");
        const with_body = !std.ascii.eqlIgnoreCase(req.method, "GET") and !is_head;
        if (target.tls) return self.executeHttpsBuffered(sess, req, target, with_body, diag);

        const conn = http1.Conn.dial(a, target.host, target.port) catch |e|
            return pairing.fail(diag, e, "{s} \"{s}{s}{s}\": dial tcp {s}:{d}: {s}", .{ goMethod(req.method), self.target, "", req.path, target.host, target.port, @errorName(e) });
        sess.mu.lockUncancelable(io());
        req.conn = conn;
        sess.mu.unlock(io());
        defer {
            sess.mu.lockUncancelable(io());
            req.conn = null;
            sess.mu.unlock(io());
            conn.close(a);
        }
        if (req.cancelled.load(.acquire)) return error.Canceled;

        const w = conn.w();
        try w.print("{s} {s}{s} HTTP/1.1\r\nHost: {s}\r\n", .{ req.method, target.base, req.path, target.authority });
        for (req.headers.list.items) |h| {
            if (http1.isHopByHop(h.name) or std.ascii.eqlIgnoreCase(h.name, "host") or std.ascii.eqlIgnoreCase(h.name, "content-length")) continue;
            try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
        try w.writeAll("Connection: close\r\n");
        if (with_body) try w.writeAll("Transfer-Encoding: chunked\r\n");
        try w.writeAll("\r\n");
        try w.flush();
        if (with_body) {
            while (true) switch (req.body.read(0)) {
                .data => |d| {
                    defer a.free(d);
                    try http1.writeChunk(w, d);
                },
                .eof => break,
                .failed => |m| return pairing.fail(diag, error.RequestBodyFailed, "{s}", .{m}),
                .timeout => {},
            };
            try http1.writeLastChunk(w);
        }

        var head = http1.readHead(a, conn.r()) catch |e| return pairing.fail(diag, e, "{s} \"{s}{s}\": {s}", .{ goMethod(req.method), self.target, req.path, @errorName(e) });
        defer head.deinit(a);
        var parts = std.mem.splitScalar(u8, head.start, ' ');
        _ = parts.next();
        const status = std.fmt.parseInt(u16, parts.next() orelse "", 10) catch return pairing.fail(diag, error.MalformedResponse, "malformed HTTP status code in {s}", .{head.start});
        try self.sendResHead(sess, req.id, status, &head.headers);
        var body = http1.BodyReader.init(http1.responseBodyKind(is_head, status, &head.headers));
        const buf = try a.alloc(u8, 128 * 1024);
        defer a.free(buf);
        while (true) {
            const n = body.next(conn.r(), buf) catch |e| return pairing.fail(diag, e, "{s}", .{@errorName(e)});
            if (n == 0) break;
            if (req.cancelled.load(.acquire)) return error.Canceled;
            try self.sendMux(sess, mux.http_res_body, .{ .id = req.id }, buf[0..n]);
        }
        try self.sendMux(sess, mux.http_res_end, .{ .id = req.id }, "");
    }

    /// https targets go through the platform HTTP client (libcurl or WinHTTP), buffered.
    fn executeHttpsBuffered(self: *Host, sess: *PeerSession, req: *HttpReq, target: http1.Target, with_body: bool, diag: *Diag) !void {
        const a = self.a;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        if (with_body) {
            while (true) switch (req.body.read(0)) {
                .data => |d| {
                    defer a.free(d);
                    try body.appendSlice(a, d);
                },
                .eof => break,
                .failed => |m| return pairing.fail(diag, error.RequestBodyFailed, "{s}", .{m}),
                .timeout => {},
            };
        }
        const url = try std.fmt.allocPrint(a, "{s}{s}", .{ self.target, req.path });
        defer a.free(url);
        _ = target;
        var hdrs: std.ArrayList(http.HeaderKV) = .empty;
        defer hdrs.deinit(a);
        for (req.headers.list.items) |h| {
            if (http1.isHopByHop(h.name) or std.ascii.eqlIgnoreCase(h.name, "host") or std.ascii.eqlIgnoreCase(h.name, "content-length")) continue;
            try hdrs.append(a, .{ .name = h.name, .value = h.value });
        }
        const resp = http.fetch(a, .{ .method = req.method, .url = url, .headers = hdrs.items, .body = body.items, .follow_redirects = false, .timeout_ms = 600_000 }) catch |e|
            return pairing.fail(diag, e, "{s} \"{s}\": {s}", .{ goMethod(req.method), url, @errorName(e) });
        defer resp.deinit(a);
        var head: http1.Headers = .{};
        defer head.deinit(a);
        // The raw header block can hold several responses (redirects, 100 Continue); keep the last.
        var blocks = std.mem.splitSequence(u8, resp.headers, "\r\n\r\n");
        var last: []const u8 = "";
        while (blocks.next()) |blk| if (std.mem.trim(u8, blk, "\r\n").len > 0) {
            last = blk;
        };
        var lines = std.mem.splitSequence(u8, last, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const c = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..c], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-encoding") or std.ascii.eqlIgnoreCase(name, "content-length")) continue;
            try head.add(a, name, std.mem.trim(u8, line[c + 1 ..], " \t"));
        }
        try self.sendResHead(sess, req.id, resp.status, &head);
        var off: usize = 0;
        while (off < resp.body.len) {
            if (req.cancelled.load(.acquire)) return error.Canceled;
            const end = @min(off + 128 * 1024, resp.body.len);
            try self.sendMux(sess, mux.http_res_body, .{ .id = req.id }, resp.body[off..end]);
            off = end;
        }
        try self.sendMux(sess, mux.http_res_end, .{ .id = req.id }, "");
    }

    fn spawnWsOpen(self: *Host, sess: *PeerSession, id: []const u8, path: []const u8, protocols: []const u8) void {
        const a = self.a;
        const job = a.create(WsJob) catch return;
        job.* = .{ .id = a.dupe(u8, id) catch {
            a.destroy(job);
            return;
        }, .path = a.dupe(u8, path) catch {
            a.free(job.id);
            a.destroy(job);
            return;
        }, .protocols = a.dupe(u8, protocols) catch {
            a.free(job.id);
            a.free(job.path);
            a.destroy(job);
            return;
        } };
        _ = sess.refs.fetchAdd(1, .acq_rel);
        _ = self.workers.fetchAdd(1, .acq_rel);
        const t = std.Thread.spawn(.{}, wsWorker, .{ self, sess, job }) catch {
            _ = self.workers.fetchSub(1, .acq_rel);
            sess.release(a);
            job.deinit(a);
            return;
        };
        t.detach();
    }

    fn wsWorker(self: *Host, sess: *PeerSession, job: *WsJob) void {
        const a = self.a;
        defer {
            job.deinit(a);
            sess.release(a);
            _ = self.workers.fetchSub(1, .acq_rel);
        }
        if (self.target.len == 0) {
            self.sendMux(sess, mux.ws_err, .{ .id = job.id, .message = "No WebSocket target or handler configured on Host" }, "") catch {};
            return;
        }
        const url = relay.toRelayWsUrlAlloc(a, self.target, job.path) catch |e| {
            self.sendMux(sess, mux.ws_err, .{ .id = job.id, .message = @errorName(e) }, "") catch {};
            return;
        };
        defer a.free(url);
        var hdrs: [1]http.HeaderKV = .{.{ .name = "Sec-WebSocket-Protocol", .value = job.protocols }};
        const up = http.WsConn.connect(a, url, if (job.protocols.len > 0) hdrs[0..1] else hdrs[0..0], 15_000) catch |e| {
            self.sendMux(sess, mux.ws_err, .{ .id = job.id, .message = @errorName(e) }, "") catch {};
            return;
        };
        const vws = a.create(VirtualWs) catch {
            up.destroy(a);
            return;
        };
        vws.* = .{ .id = a.dupe(u8, job.id) catch {
            up.destroy(a);
            a.destroy(vws);
            return;
        }, .upstream = up };
        sess.mu.lockUncancelable(io());
        const added = !sess.closed.load(.acquire);
        if (added) {
            if (sess.vws.fetchRemove(vws.id)) |old| {
                old.value.closed.store(true, .release);
                old.value.upstream.signalClose();
                old.value.release(a);
            }
            sess.vws.put(a, vws.id, vws) catch {};
            _ = vws.refs.fetchAdd(1, .acq_rel); // reader reference
        }
        sess.mu.unlock(io());
        if (!added) {
            vws.release(a);
            return;
        }
        defer vws.release(a);
        self.sendMux(sess, mux.ws_opened, .{ .id = job.id }, "") catch {
            up.sendClose(1000, "");
            up.signalClose();
            return;
        };
        while (true) {
            const m = up.recvAlloc(a, 64 << 20) catch |e| {
                if (e == error.Timeout and !vws.closed.load(.acquire)) continue;
                const was_open = !vws.closed.swap(true, .acq_rel);
                sess.mu.lockUncancelable(io());
                if (sess.vws.get(vws.id)) |cur| if (cur == vws) {
                    _ = sess.vws.remove(vws.id);
                    vws.release(a);
                };
                sess.mu.unlock(io());
                if (was_open) self.sendMux(sess, mux.ws_close, .{ .id = job.id, .code = sanitizeCloseCode(up.closeCode()), .reason = "" }, "") catch {};
                return;
            };
            defer m.deinit(a);
            self.sendMux(sess, mux.ws_data, .{ .id = job.id, .binary = m.is_binary }, m.data) catch {
                up.sendClose(1001, "peer closed");
                up.signalClose();
                return;
            };
        }
    }

    /// Opens a SPAKE2 pairing session for this host (Go CreatePairingSession).
    pub fn createPairingSession(self: *Host, ttl_seconds: i64, label: []const u8, interrupt: ?*const std.atomic.Value(bool), diag: ?*Diag) !*pairing.PairingSession {
        const id = self.tunnelIdentity() orelse return pairing.fail(diag, error.NotStarted, "call Start() before creating a pairing session", .{});
        return pairing.PairingSession.open(self.a, .{
            .relay_url = self.relay_url,
            .host_name = self.host_name,
            .registration_key = self.registration_key,
            .routing_token = id.routing_token,
            .host_fingerprint = id.host_fingerprint,
            .store = self.store,
            .ttl_seconds = ttl_seconds,
            .label = label,
            .interrupt = interrupt,
        }, diag);
    }
};

const WsJob = struct {
    id: []u8,
    path: []u8,
    protocols: []u8,

    fn deinit(self: *WsJob, a: Allocator) void {
        a.free(self.id);
        a.free(self.path);
        a.free(self.protocols);
        a.destroy(self);
    }
};

const RegisterFrame = struct {
    t: []const u8,
    tokenHash: []const u8,
    name: []const u8,
    ver: []const u8,
    proto: i64,
    key: ?[]const u8 = null,
};

const MsgHeader = struct {
    channel: []const u8,
    contentType: []const u8,
    id: ?[]const u8 = null,
    replyTo: ?[]const u8 = null,

    pub fn jsonStringify(self: MsgHeader, js: anytype) !void {
        try js.beginObject();
        try js.objectField("channel");
        try js.write(self.channel);
        try js.objectField("contentType");
        try js.write(self.contentType);
        if (self.id) |v| {
            try js.objectField("id");
            try js.write(v);
        }
        if (self.replyTo) |v| {
            try js.objectField("replyTo");
            try js.write(v);
        }
        try js.endObject();
    }
};

const Watchdog = struct {
    ws: *http.WsConn,
    deadline_ms: i64,
    done: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),

    fn run(w: *Watchdog) void {
        while (!w.done.load(.acquire)) {
            if (nowMs() >= w.deadline_ms) {
                w.fired.store(true, .release);
                w.ws.signalClose();
                return;
            }
            sleepMs(50);
        }
    }
};

/// Go http.Client error prefix: "Get", "Post", ... (method in title case).
fn goMethod(m: []const u8) []const u8 {
    const table = [_][2][]const u8{ .{ "GET", "Get" }, .{ "POST", "Post" }, .{ "PUT", "Put" }, .{ "DELETE", "Delete" }, .{ "PATCH", "Patch" }, .{ "HEAD", "Head" }, .{ "OPTIONS", "Options" } };
    for (table) |t| if (std.ascii.eqlIgnoreCase(m, t[0])) return t[1];
    return m;
}

/// Writes the Go NormalizeRelayHTTPURL error text for a relay URL that does not normalize.
pub fn describeRelayUrlError(d: *Diag, raw: []const u8) void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return d.set("relay URL is required", .{});
    const uri = std.Uri.parse(trimmed) catch |e| return d.set("invalid relay URL: parse \"{s}\": {s}", .{ trimmed, @errorName(e) });
    const known = for ([_][]const u8{ "http", "https", "ws", "wss" }) |s| {
        if (std.ascii.eqlIgnoreCase(uri.scheme, s)) break true;
    } else false;
    if (!known) return d.set("unsupported relay URL scheme \"{s}\"", .{uri.scheme});
    d.set("relay URL missing host", .{});
}

fn peerErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.ExpectedJsonClientHello => "expected JSON E2EE ClientHello",
        error.ExpectedJsonClientFinish => "expected JSON E2EE ClientFinish",
        error.MissingHandshakeState => "missing handshake state",
        error.PlaintextFrameRejected => "plaintext frame rejected on established E2EE session",
        error.MissingSession => "missing E2EE session",
        error.TruncatedRecord => "encrypted record too short",
        error.InvalidRecordHeader => "unsupported E2EE record version",
        error.ReplayDetected => "E2EE sequence mismatch",
        error.AuthenticationFailed => "cipher: message authentication failed",
        error.MuxFrameTooShort => "mux frame too short",
        error.MuxHeaderExceedsBuffer => "mux frame header length exceeds buffer",
        else => e2ee.errorText(err),
    };
}
