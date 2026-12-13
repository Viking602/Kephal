//! SPAKE2 short-code pairing over the relay (Go `internal/relay` pairing.go, host.go
//! CreatePairingSession, client.go PairWithCode) and the PeerCredential helpers.
//!
//! Wire (text frames on /pair/ws?slot=<sha256 hex>&role=host|client):
//!   relay -> both: pair_ready {expiresAt}; relay -> host: pair_peer_joined
//!   host -> client: pair_msg step 1 {share, hostName}
//!   client -> host: pair_msg step 2 {share, clientConfirm, deviceName}
//!   host -> client: pair_msg step 3 {hostConfirm, nonce, ciphertext = AES-GCM(credential JSON)}
//!   host -> relay: pair_done once the client left (or after 2 s)
const std = @import("std");
const relay = @import("relay.zig");
const peerstore = @import("peerstore.zig");
const mux = @import("mux.zig");
const http = @import("../net/http.zig");
const c_libs = @import("../c_libs.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// AAD of the credential ciphertext in pairing step 3.
pub const pair_cred_aad = "kephal-pair-cred-v1";
const crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/// A human-readable error text next to a Zig error (Go error strings).
pub const Diag = struct {
    buf: [600]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.buf, fmt, args) catch blk: {
            @memcpy(self.buf[self.buf.len - 3 ..], "...");
            break :blk self.buf[0..];
        };
        self.len = s.len;
    }

    pub fn text(self: *const Diag) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Sets diag (when given) and returns err.
pub fn fail(diag: ?*Diag, err: anyerror, comptime fmt: []const u8, args: anytype) anyerror {
    if (diag) |d| d.set(fmt, args);
    return err;
}

/// Canonical pairing code (Go `NormalizePairingCode`): upper case, separators dropped,
/// O -> 0 and I/L -> 1, 6..32 Crockford characters.
pub fn normalizePairingCodeAlloc(a: Allocator, input: []const u8, diag: ?*Diag) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var it = std.unicode.Utf8View.initUnchecked(input).iterator();
    while (it.nextCodepoint()) |cp0| {
        const cp: u21 = if (cp0 < 128) std.ascii.toUpper(@intCast(cp0)) else cp0;
        switch (cp) {
            ' ', '\t', '\n', '-', '_' => continue,
            'O' => try out.append(a, '0'),
            'I', 'L' => try out.append(a, '1'),
            else => {
                if (cp > 127 or std.mem.indexOfScalar(u8, crockford, @intCast(cp)) == null) {
                    var enc: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &enc) catch 0;
                    return fail(diag, error.InvalidPairingCode, "invalid character '{s}' in pairing code", .{enc[0..n]});
                }
                try out.append(a, @intCast(cp));
            },
        }
    }
    if (out.items.len < 6 or out.items.len > 32) return fail(diag, error.InvalidPairingCode, "invalid pairing code length", .{});
    return out.toOwnedSlice(a);
}

/// 64-hex rendezvous slot ID of a pairing code (Go `DerivePairingSlot`).
pub fn derivePairingSlotAlloc(a: Allocator, code: []const u8, diag: ?*Diag) ![]u8 {
    const norm = try normalizePairingCodeAlloc(a, code, diag);
    defer a.free(norm);
    const text = try std.fmt.allocPrint(a, "kephal-relay/pair-slot/v1:{s}", .{norm});
    defer a.free(text);
    return relay.sha256HexAlloc(a, text);
}

/// Current UTC time in Go time.RFC3339Nano (trailing zeros of the fraction dropped).
pub fn nowRfc3339NanoAlloc(a: Allocator) ![]u8 {
    const ns_total: i128 = std.Io.Clock.real.now(io()).toNanoseconds();
    const secs: u64 = @intCast(@max(@divFloor(ns_total, std.time.ns_per_s), 0));
    const frac: u64 = @intCast(@mod(ns_total, std.time.ns_per_s));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    var frac_buf: [10]u8 = undefined;
    var frac_s: []const u8 = "";
    if (frac != 0) {
        const s = std.fmt.bufPrint(&frac_buf, ".{d:0>9}", .{frac}) catch unreachable;
        frac_s = std.mem.trimEnd(u8, s, "0");
    }
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{s}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), frac_s,
    });
}

/// A fresh per-peer credential (Go `CreatePeerCredential`). relay_url must be normalized.
pub fn createPeerCredential(a: Allocator, relay_url: []const u8, routing_token: []const u8, host_name: []const u8, host_fingerprint: []const u8) !relay.PeerCredential {
    var pid: [12]u8 = undefined;
    relay.randomFill(&pid);
    var secret: [32]u8 = undefined;
    relay.randomFill(&secret);
    var c: relay.PeerCredential = .{};
    errdefer c.deinit(a);
    c.mode = try a.dupe(u8, "paired");
    c.relay_url = try a.dupe(u8, relay_url);
    c.routing_token = try a.dupe(u8, routing_token);
    const pid_b64 = try relay.b64UrlEncodeAlloc(a, &pid);
    defer a.free(pid_b64);
    c.peer_id = try std.fmt.allocPrint(a, "p_{s}", .{pid_b64});
    c.peer_secret = try relay.b64UrlEncodeAlloc(a, &secret);
    if (host_name.len > 0) c.host_name = try a.dupe(u8, host_name);
    if (host_fingerprint.len > 0) c.host_fingerprint = try a.dupe(u8, host_fingerprint);
    c.created_at = try nowRfc3339NanoAlloc(a);
    return c;
}

/// PeerCredential JSON in Go field order (hostName and hostFingerprint omitted when empty).
pub fn credentialJsonAlloc(a: Allocator, c: relay.PeerCredential, indent: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = if (indent) .indent_2 else .minified } };
    try js.beginObject();
    inline for (.{ .{ "version", "version" }, .{ "mode", "mode" }, .{ "relayUrl", "relay_url" }, .{ "routingToken", "routing_token" }, .{ "peerId", "peer_id" }, .{ "peerSecret", "peer_secret" }, .{ "hostName", "host_name" }, .{ "hostFingerprint", "host_fingerprint" }, .{ "createdAt", "created_at" } }) |pair| {
        const v = @field(c, pair[1]);
        const omit = comptime (std.mem.eql(u8, pair[0], "hostName") or std.mem.eql(u8, pair[0], "hostFingerprint"));
        if (!omit or v.len > 0) {
            try js.objectField(pair[0]);
            try js.write(v);
        }
    }
    try js.endObject();
    return out.toOwnedSlice();
}

/// Parses PeerCredential JSON (Go field names, matched without case like encoding/json).
pub fn parseCredentialAlloc(a: Allocator, raw: []const u8) !relay.PeerCredential {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.CredentialNotObject;
    const o = parsed.value.object;
    var c: relay.PeerCredential = .{};
    errdefer c.deinit(a);
    if (peerstore.getCi(o, "version")) |v| if (v == .integer) {
        c.version = v.integer;
    };
    inline for (.{ .{ "mode", "mode" }, .{ "relayUrl", "relay_url" }, .{ "routingToken", "routing_token" }, .{ "peerId", "peer_id" }, .{ "peerSecret", "peer_secret" }, .{ "hostName", "host_name" }, .{ "hostFingerprint", "host_fingerprint" }, .{ "createdAt", "created_at" } }) |pair| {
        const s = peerstore.strCi(o, pair[0]);
        if (s.len > 0) @field(c, pair[1]) = try a.dupe(u8, s);
    }
    return c;
}

/// Go %q of a string (strconv.Quote for the common cases).
pub fn goQuoteAlloc(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '"');
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        0...8, 11, 12, 14...0x1f, 0x7f => {
            var b: [4]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&b, "\\x{x:0>2}", .{ch}) catch unreachable);
        },
        else => try out.append(a, ch),
    };
    try out.append(a, '"');
    return out.toOwnedSlice(a);
}

/// UTF-8 half-block QR art of a URI (Go `RenderQRTerminal`).
pub fn qrTerminalAlloc(a: Allocator, uri: []const u8) ![]u8 {
    return c_libs.qr.renderTerminalAlloc(a, uri);
}

fn sendJson(ws: *http.WsConn, a: Allocator, value: anytype) !void {
    const s = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(s);
    try ws.sendText(s);
}

fn sleepMs(ms: u64) void {
    std.Io.sleep(io(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

/// The peer that finished a pairing session.
pub const PairedPeer = struct {
    peer: relay.AuthorizedPeer,
    credential: relay.PeerCredential,
    sas: [6]u8,

    pub fn deinit(self: *PairedPeer, a: Allocator) void {
        self.peer.deinit(a);
        self.credential.deinit(a);
    }
};

pub const SessionOptions = struct {
    /// Normalized relay HTTP(S) URL.
    relay_url: []const u8,
    host_name: []const u8,
    registration_key: []const u8 = "",
    routing_token: []const u8,
    host_fingerprint: []const u8,
    store: *peerstore.FilePeerStore,
    ttl_seconds: i64 = 300,
    label: []const u8 = "",
    /// When set, open() stops waiting for pair_ready once the flag is true.
    interrupt: ?*const std.atomic.Value(bool) = null,
};

/// One host pairing session (Go `PairingSessionHandle`). Create with open(); free with deinit().
pub const PairingSession = struct {
    a: Allocator,
    opts: SessionOptions,
    ws: *http.WsConn,
    pairing_code: []u8,
    qr_uri: []u8,
    normalized: []u8,
    expires_at_ms: i64 = 0,

    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    ready: bool = false,
    ready_failed: bool = false,
    settled: bool = false,
    result: ?PairedPeer = null,
    err: Diag = .{},
    paired_done: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    peer_left: bool = false,
    reader: ?std.Thread = null,
    pinger: ?std.Thread = null,
    finalizer: ?std.Thread = null,

    pub fn open(a: Allocator, opts: SessionOptions, diag: ?*Diag) !*PairingSession {
        const ttl: i64 = if (opts.ttl_seconds <= 0) 300 else opts.ttl_seconds;
        const code = try relay.generatePairingCodeAlloc(a);
        errdefer a.free(code);
        const normalized = try normalizePairingCodeAlloc(a, code, diag);
        errdefer a.free(normalized);
        const slot = try derivePairingSlotAlloc(a, code, diag);
        defer a.free(slot);
        const qr_uri = try relay.buildPairQrUriAlloc(a, opts.relay_url, code, opts.host_name);
        errdefer a.free(qr_uri);
        const path = try std.fmt.allocPrint(a, "/pair/ws?slot={s}&role=host&ttl={d}", .{ slot, ttl });
        defer a.free(path);
        const ws_url = try relay.toRelayWsUrlAlloc(a, opts.relay_url, path);
        defer a.free(ws_url);
        var hdrs: [1]http.HeaderKV = .{.{ .name = "x-kephal-relay-key", .value = opts.registration_key }};
        const ws = http.WsConn.connect(a, ws_url, if (opts.registration_key.len > 0) hdrs[0..1] else hdrs[0..0], 15_000) catch |e|
            return fail(diag, e, "pairing relay connect failed: {s}", .{@errorName(e)});
        errdefer ws.destroy(a);

        const self = try a.create(PairingSession);
        self.* = .{ .a = a, .opts = opts, .ws = ws, .pairing_code = code, .qr_uri = qr_uri, .normalized = normalized, .expires_at_ms = std.Io.Clock.real.now(io()).toMilliseconds() + ttl * 1000 };
        self.reader = std.Thread.spawn(.{}, readLoop, .{self}) catch |e| {
            a.destroy(self);
            return e;
        };
        self.pinger = std.Thread.spawn(.{}, pingLoop, .{self}) catch null;

        // Wait for pair_ready (or the first failure) like Go readyCh / readyErrCh.
        self.mu.lockUncancelable(io());
        while (!self.ready and !self.ready_failed) {
            if (opts.interrupt) |f| if (f.load(.acquire)) break;
            self.cv.waitTimeout(io(), &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
        }
        const ok = self.ready;
        if (!ok and diag != null) diag.?.set("{s}", .{if (self.err.len > 0) self.err.text() else "pairing cancelled"});
        self.mu.unlock(io());
        if (!ok) {
            self.ws.sendClose(1000, "Failed");
            self.deinit();
            return error.PairingFailed;
        }
        return self;
    }

    /// Cancels the session (Go Cancel): no effect after a successful pairing.
    pub fn cancel(self: *PairingSession) void {
        if (self.paired_done.load(.acquire)) return;
        self.settle(null, "pairing cancelled");
        self.ws.sendClose(1000, "Cancelled");
        self.ws.signalClose();
    }

    pub fn deinit(self: *PairingSession) void {
        const a = self.a;
        self.cancel();
        self.stop.store(true, .release);
        self.mu.lockUncancelable(io());
        self.cv.broadcast(io());
        self.mu.unlock(io());
        self.ws.signalClose();
        if (self.reader) |t| t.join();
        if (self.pinger) |t| t.join();
        if (self.finalizer) |t| t.join();
        self.ws.destroy(a);
        if (self.result) |*r| r.deinit(a);
        a.free(self.pairing_code);
        a.free(self.qr_uri);
        a.free(self.normalized);
        a.destroy(self);
    }

    pub const Outcome = union(enum) {
        pending,
        /// Borrowed from the session.
        paired: *const PairedPeer,
        /// Borrowed from the session.
        failed: []const u8,
    };

    /// Non-blocking state of the session.
    pub fn poll(self: *PairingSession) Outcome {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (!self.settled) return .pending;
        if (self.result) |*r| return .{ .paired = r };
        return .{ .failed = self.err.text() };
    }

    /// Blocks until the session settles or timeout_ms passes (0 = no limit).
    pub fn wait(self: *PairingSession, timeout_ms: u64) Outcome {
        const deadline = nowMs() + @as(i64, @intCast(timeout_ms));
        self.mu.lockUncancelable(io());
        while (!self.settled) {
            if (timeout_ms > 0 and nowMs() >= deadline) break;
            self.cv.waitTimeout(io(), &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
        }
        self.mu.unlock(io());
        return self.poll();
    }

    fn settle(self: *PairingSession, res: ?PairedPeer, msg: []const u8) void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (self.settled) {
            if (res) |r| {
                var rr = r;
                rr.deinit(self.a);
            }
            return;
        }
        self.settled = true;
        self.result = res;
        if (res == null) self.err.set("{s}", .{msg});
        self.cv.broadcast(io());
    }

    fn markReadyFailed(self: *PairingSession, msg: []const u8) void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (!self.ready and !self.ready_failed) {
            self.ready_failed = true;
            if (self.err.len == 0) self.err.set("{s}", .{msg});
        }
        self.cv.broadcast(io());
    }

    fn pingLoop(self: *PairingSession) void {
        while (!self.stop.load(.acquire)) {
            var waited: u64 = 0;
            while (waited < 25_000 and !self.stop.load(.acquire)) : (waited += 200) sleepMs(200);
            if (self.stop.load(.acquire) or self.paired_done.load(.acquire)) return;
            self.ws.sendText("{\"t\":\"ping\"}") catch return;
        }
    }

    /// Sends pair_done once the client left (or after 2 s), then closes after 3 s more.
    fn finalizeLoop(self: *PairingSession) void {
        const start = nowMs();
        self.mu.lockUncancelable(io());
        while (!self.peer_left and !self.stop.load(.acquire) and nowMs() - start < 2000) {
            self.cv.waitTimeout(io(), &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
        }
        self.mu.unlock(io());
        if (self.stop.load(.acquire)) return;
        self.ws.sendText("{\"t\":\"pair_done\"}") catch return;
        const sent = nowMs();
        while (!self.stop.load(.acquire) and nowMs() - sent < 3000) sleepMs(100);
        if (self.stop.load(.acquire)) return;
        self.ws.sendClose(1000, "Paired");
        self.ws.signalClose();
    }

    fn readLoop(self: *PairingSession) void {
        const a = self.a;
        var spake: ?relay.Spake2 = null;
        while (true) {
            const m = self.ws.recvAlloc(a, 1 << 20) catch |e| {
                if (e == error.Timeout and !self.stop.load(.acquire)) continue;
                break;
            };
            defer m.deinit(a);
            if (m.is_binary) continue;
            const parsed = std.json.parseFromSlice(std.json.Value, a, m.data, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const frame = parsed.value.object;
            const t = mux.headerString(frame, "t");
            if (self.paired_done.load(.acquire)) {
                if (std.mem.eql(u8, t, "pair_peer_left")) {
                    self.mu.lockUncancelable(io());
                    self.peer_left = true;
                    self.cv.broadcast(io());
                    self.mu.unlock(io());
                }
                continue;
            }
            if (std.mem.eql(u8, t, "pair_ready")) {
                self.mu.lockUncancelable(io());
                if (!self.ready) {
                    self.ready = true;
                    const exp = mux.headerInt(frame, "expiresAt", 0);
                    if (exp > 0) self.expires_at_ms = exp;
                }
                self.cv.broadcast(io());
                self.mu.unlock(io());
            } else if (std.mem.eql(u8, t, "pair_peer_joined")) {
                spake = relay.Spake2.init(.host, self.normalized) catch continue;
                const share = relay.b64UrlEncodeAlloc(a, &spake.?.pub_share) catch continue;
                defer a.free(share);
                sendJson(self.ws, a, .{ .payload = .{ .hostName = self.opts.host_name, .share = share, .step = 1 }, .t = "pair_msg" }) catch {};
            } else if (std.mem.eql(u8, t, "pair_msg")) {
                const sp = spake orelse continue;
                const pv = frame.get("payload") orelse continue;
                if (pv != .object or mux.headerInt(pv.object, "step", 0) != 2) continue;
                spake = null;
                self.handleStep2(sp, pv.object);
            } else if (std.mem.eql(u8, t, "pair_error")) {
                const code = mux.headerString(frame, "code");
                const fatal = for ([_][]const u8{ "EXPIRED", "MAX_ATTEMPTS", "CONFLICT", "TOO_MANY_MESSAGES" }) |c| {
                    if (std.mem.eql(u8, code, c)) break true;
                } else false;
                if (fatal) {
                    var d: Diag = .{};
                    d.set("{s}: {s}", .{ code, mux.headerString(frame, "message") });
                    self.markReadyFailed(d.text());
                    self.settle(null, d.text());
                    break;
                }
            }
        }
        var d: Diag = .{};
        d.set("pairing socket closed ({d}): {s}", .{ self.ws.closeCode(), "" });
        self.markReadyFailed(d.text());
        self.settle(null, d.text());
        self.stop.store(true, .release);
    }

    fn sendAuthErr(self: *PairingSession, msg: []const u8) void {
        sendJson(self.ws, self.a, .{ .code = "AUTH_FAILED", .message = msg, .t = "pair_error" }) catch {};
    }

    fn handleStep2(self: *PairingSession, sp: relay.Spake2, payload: std.json.ObjectMap) void {
        const a = self.a;
        const peer_share = relay.b64UrlDecodeAlloc(a, mux.headerString(payload, "share")) catch return self.sendAuthErr("invalid peer share");
        defer a.free(peer_share);
        const client_confirm = relay.b64UrlDecodeAlloc(a, mux.headerString(payload, "clientConfirm")) catch return self.sendAuthErr("invalid client confirmation");
        defer a.free(client_confirm);
        const res = sp.finish(peer_share) catch |e| return self.sendAuthErr(switch (e) {
            error.InvalidPeerShare => "invalid SPAKE2 peer share",
            error.InvalidSharedPoint => "invalid SPAKE2 shared point",
            else => @errorName(e),
        });
        if (!relay.constantTimeEql(&res.client_confirm, client_confirm)) return self.sendAuthErr("Pairing code verification failed");

        var device = std.mem.trim(u8, mux.headerString(payload, "deviceName"), " \t\r\n");
        if (device.len > 64) device = device[0..64];
        var label = std.mem.trim(u8, self.opts.label, " \t\r\n");
        if (label.len == 0) label = device;
        if (label.len == 0) label = "Paired Device";

        var cred = createPeerCredential(a, self.opts.relay_url, self.opts.routing_token, self.opts.host_name, self.opts.host_fingerprint) catch |e| return self.sendAuthErr(@errorName(e));
        var cred_owned = true;
        defer if (cred_owned) cred.deinit(a);
        var peer: relay.AuthorizedPeer = peerstore.clonePeer(a, .{
            .peer_id = cred.peer_id,
            .peer_secret = cred.peer_secret,
            .label = @constCast(label),
            .mode = @constCast("paired"),
            .created_at = cred.created_at,
        }) catch |e| return self.sendAuthErr(@errorName(e));
        var peer_owned = true;
        defer if (peer_owned) peer.deinit(a);
        self.opts.store.savePeer(peer) catch |e| return self.sendAuthErr(@errorName(e));

        const cred_json = credentialJsonAlloc(a, cred, false) catch |e| return self.sendAuthErr(@errorName(e));
        defer a.free(cred_json);
        var nonce: [12]u8 = undefined;
        relay.randomFill(&nonce);
        const ct = relay.aesGcmSealAlloc(a, res.session_key, nonce, cred_json, pair_cred_aad) catch |e| return self.sendAuthErr(@errorName(e));
        defer a.free(ct);
        const hc = relay.b64UrlEncodeAlloc(a, &res.host_confirm) catch return;
        defer a.free(hc);
        const nb = relay.b64UrlEncodeAlloc(a, &nonce) catch return;
        defer a.free(nb);
        const cb = relay.b64UrlEncodeAlloc(a, ct) catch return;
        defer a.free(cb);
        sendJson(self.ws, a, .{ .payload = .{ .ciphertext = cb, .hostConfirm = hc, .nonce = nb, .step = 3 }, .t = "pair_msg" }) catch {};
        self.paired_done.store(true, .release);
        cred_owned = false;
        peer_owned = false;
        self.settle(.{ .peer = peer, .credential = cred, .sas = res.sas }, "");
        self.finalizer = std.Thread.spawn(.{}, finalizeLoop, .{self}) catch null;
    }
};

pub const PairResult = struct {
    credential: relay.PeerCredential,
    sas: [6]u8,

    pub fn deinit(self: *PairResult, a: Allocator) void {
        self.credential.deinit(a);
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
                w.ws.sendClose(1000, "Timeout");
                w.ws.signalClose();
                return;
            }
            sleepMs(50);
        }
    }
};

/// Pairs with a host by its short code (Go `PairWithCode`). timeout_ms 0 means 30 s.
pub fn pairWithCode(a: Allocator, relay_url: []const u8, code: []const u8, device_name: []const u8, timeout_ms: u32, diag: ?*Diag) !PairResult {
    const clean = relay.normalizeRelayHttpUrlAlloc(a, relay_url) catch |e| return fail(diag, e, "invalid relay URL: {s}", .{relay_url});
    defer a.free(clean);
    const normalized = try normalizePairingCodeAlloc(a, code, diag);
    defer a.free(normalized);
    const slot = try derivePairingSlotAlloc(a, code, diag);
    defer a.free(slot);
    const timeout: u32 = if (timeout_ms == 0) 30_000 else timeout_ms;
    const path = try std.fmt.allocPrint(a, "/pair/ws?slot={s}&role=client", .{slot});
    defer a.free(path);
    const ws_url = try relay.toRelayWsUrlAlloc(a, clean, path);
    defer a.free(ws_url);
    const ws = http.WsConn.connect(a, ws_url, &.{}, timeout) catch |e| return fail(diag, e, "pairing relay connect failed: {s}", .{@errorName(e)});
    defer ws.destroy(a);
    var dog: Watchdog = .{ .ws = ws, .deadline_ms = nowMs() + timeout };
    const dog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&dog});
    defer {
        dog.done.store(true, .release);
        dog_thread.join();
    }

    const device = blk: {
        const d = std.mem.trim(u8, device_name, " \t\r\n");
        break :blk if (d.len == 0) "Kephal Peer" else d;
    };
    var result: ?relay.Spake2Result = null;
    while (true) {
        const m = ws.recvAlloc(a, 1 << 20) catch |e| {
            if (e == error.Timeout and !dog.fired.load(.acquire)) continue;
            if (dog.fired.load(.acquire)) return fail(diag, error.PairingTimedOut, "pairing timed out", .{});
            return fail(diag, error.PairingClosed, "pairing closed unexpectedly ({d}): {s}", .{ ws.closeCode(), "" });
        };
        defer m.deinit(a);
        if (m.is_binary) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, m.data, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const frame = parsed.value.object;
        const t = mux.headerString(frame, "t");
        if (std.mem.eql(u8, t, "pair_error")) return fail(diag, error.PairingRejected, "{s}: {s}", .{ mux.headerString(frame, "code"), mux.headerString(frame, "message") });
        if (!std.mem.eql(u8, t, "pair_msg")) continue;
        const pv = frame.get("payload") orelse continue;
        if (pv != .object) continue;
        const payload = pv.object;
        switch (mux.headerInt(payload, "step", 0)) {
            1 => {
                const host_share = relay.b64UrlDecodeAlloc(a, mux.headerString(payload, "share")) catch |e| return fail(diag, e, "illegal base64 data in host share", .{});
                defer a.free(host_share);
                const sp = try relay.Spake2.init(.client, normalized);
                const res = sp.finish(host_share) catch |e| return fail(diag, e, "invalid SPAKE2 peer share", .{});
                result = res;
                const share = try relay.b64UrlEncodeAlloc(a, &sp.pub_share);
                defer a.free(share);
                const conf = try relay.b64UrlEncodeAlloc(a, &res.client_confirm);
                defer a.free(conf);
                sendJson(ws, a, .{ .payload = .{ .clientConfirm = conf, .deviceName = device, .share = share, .step = 2 }, .t = "pair_msg" }) catch |e|
                    return fail(diag, e, "pairing send failed: {s}", .{@errorName(e)});
            },
            3 => {
                const res = result orelse continue;
                const host_confirm = relay.b64UrlDecodeAlloc(a, mux.headerString(payload, "hostConfirm")) catch |e| return fail(diag, e, "illegal base64 data in hostConfirm", .{});
                defer a.free(host_confirm);
                if (!relay.constantTimeEql(&res.host_confirm, host_confirm)) return fail(diag, error.HostConfirmationFailed, "host SPAKE2 confirmation failed (possible MITM)", .{});
                const nonce = relay.b64UrlDecodeAlloc(a, mux.headerString(payload, "nonce")) catch |e| return fail(diag, e, "illegal base64 data in nonce", .{});
                defer a.free(nonce);
                if (nonce.len != 12) return fail(diag, error.InvalidNonce, "invalid nonce size", .{});
                const ct = relay.b64UrlDecodeAlloc(a, mux.headerString(payload, "ciphertext")) catch |e| return fail(diag, e, "illegal base64 data in ciphertext", .{});
                defer a.free(ct);
                const pt = relay.aesGcmOpenAlloc(a, res.session_key, nonce[0..12].*, ct, pair_cred_aad) catch |e| return fail(diag, e, "cipher: message authentication failed", .{});
                defer a.free(pt);
                const cred = parseCredentialAlloc(a, pt) catch |e| return fail(diag, e, "invalid credential JSON: {s}", .{@errorName(e)});
                ws.sendClose(1000, "Paired");
                return .{ .credential = cred, .sas = res.sas };
            },
            else => {},
        }
    }
}

test "pairing code normalization, slot, credential JSON and QR art" {
    const a = std.testing.allocator;
    const n = try normalizePairingCodeAlloc(a, " 7k4m-9pox_il ", null);
    defer a.free(n);
    try std.testing.expectEqualStrings("7K4M9P0X11", n);
    var d: Diag = .{};
    try std.testing.expectError(error.InvalidPairingCode, normalizePairingCodeAlloc(a, "ABC-U12", &d));
    try std.testing.expectEqualStrings("invalid character 'U' in pairing code", d.text());
    try std.testing.expectError(error.InvalidPairingCode, normalizePairingCodeAlloc(a, "ABC", &d));
    try std.testing.expectEqualStrings("invalid pairing code length", d.text());

    // The slot is the SHA-256 hex of the normalized code, so both spellings meet in one slot.
    const s1 = try derivePairingSlotAlloc(a, "7k4m-9p2x", null);
    defer a.free(s1);
    const s2 = try derivePairingSlotAlloc(a, "7K4M9P2X", null);
    defer a.free(s2);
    try std.testing.expectEqualStrings(s1, s2);
    try std.testing.expectEqual(@as(usize, 64), s1.len);

    var cred = try createPeerCredential(a, "https://relay.example.dev", "RT", "Desk", "abcd");
    defer cred.deinit(a);
    try std.testing.expect(std.mem.startsWith(u8, cred.peer_id, "p_"));
    try std.testing.expectEqual(@as(usize, 2 + 16), cred.peer_id.len);
    try std.testing.expectEqual(@as(usize, 43), cred.peer_secret.len);
    const js = try credentialJsonAlloc(a, cred, false);
    defer a.free(js);
    try std.testing.expect(std.mem.startsWith(u8, js, "{\"version\":1,\"mode\":\"paired\",\"relayUrl\":\"https://relay.example.dev\",\"routingToken\":\"RT\",\"peerId\":\"p_"));
    var back = try parseCredentialAlloc(a, js);
    defer back.deinit(a);
    try std.testing.expectEqualStrings(cred.peer_secret, back.peer_secret);
    try std.testing.expectEqualStrings("Desk", back.host_name);
    try std.testing.expectEqualStrings(cred.created_at, back.created_at);
    // Optional fields are omitted when empty, and keys match without case.
    var bare = try parseCredentialAlloc(a, "{\"RelayURL\":\"https://r.dev\",\"peerid\":\"p_x\"}");
    defer bare.deinit(a);
    try std.testing.expectEqualStrings("https://r.dev", bare.relay_url);
    try std.testing.expectEqualStrings("p_x", bare.peer_id);
    const bare_js = try credentialJsonAlloc(a, bare, false);
    defer a.free(bare_js);
    try std.testing.expect(std.mem.indexOf(u8, bare_js, "hostName") == null);

    const q = try goQuoteAlloc(a, "My \"Phone\"\n");
    defer a.free(q);
    try std.testing.expectEqualStrings("\"My \\\"Phone\\\"\\n\"", q);

    // The QR art is byte-identical to Go relay.RenderQRTerminal (rsc.io/qr): SHA-256 of the Go output
    // for a byte-mode URI and for an alphanumeric-mode text.
    const golden = [_][2][]const u8{
        .{ "kephal-relay://pair?c=7K4M-9P2X&n=Desk&r=https%3A%2F%2Frelay.example.dev&v=1", "c5cea53ef28d3dbfc136c39de707cdee8598742e2873356ad0fa6211045f65f1" },
        .{ "HELLO WORLD 123", "d983b957530db7602d2ba9e6f56d939d578a8e25175df2244e9acfadb557d427" },
    };
    for (golden) |g| {
        const art = try qrTerminalAlloc(a, g[0]);
        defer a.free(art);
        try std.testing.expect(std.mem.startsWith(u8, art, "\u{2588}\u{2588}\u{2588}"));
        const hex = try relay.sha256HexAlloc(a, art);
        defer a.free(hex);
        try std.testing.expectEqualStrings(g[1], hex);
    }
    const ts = try nowRfc3339NanoAlloc(a);
    defer a.free(ts);
    try std.testing.expect(std.mem.endsWith(u8, ts, "Z") and ts[10] == 'T');
}
