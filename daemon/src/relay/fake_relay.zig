//! In-process fake relay server for tests (mirror of Go startInProcessRelay in relay_test.go).
//! It serves 127.0.0.1 on an ephemeral port:
//!   /agent?th=...          host agent socket (register, ping, wclose, binary peer frames)
//!   /pair/ws?slot&role     pairing rendezvous (host first, then client)
//!   /c/<routingToken>/...  peer sockets, forwarded to the agent as wopen / binary frames (proto 3)
const std = @import("std");
const relay = @import("relay.zig");
const mux = @import("mux.zig");
const http1 = @import("http1.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// One server-side WebSocket connection.
const WsPeer = struct {
    conn: *http1.Conn,
    wmu: std.Io.Mutex = .init,
    closed: std.atomic.Value(bool) = .init(false),

    fn send(self: *WsPeer, opcode: u8, payload: []const u8) void {
        if (self.closed.load(.acquire)) return;
        self.wmu.lockUncancelable(io());
        defer self.wmu.unlock(io());
        const w = self.conn.w();
        var hdr: [10]u8 = undefined;
        hdr[0] = 0x80 | opcode;
        var n: usize = 2;
        if (payload.len < 126) {
            hdr[1] = @intCast(payload.len);
        } else if (payload.len <= 0xffff) {
            hdr[1] = 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            n = 4;
        } else {
            hdr[1] = 127;
            std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
            n = 10;
        }
        w.writeAll(hdr[0..n]) catch return;
        w.writeAll(payload) catch return;
        w.flush() catch return;
    }

    fn sendText(self: *WsPeer, text: []const u8) void {
        self.send(0x1, text);
    }

    fn close(self: *WsPeer, code: u16) void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, code, .big);
        self.send(0x8, &b);
        self.closed.store(true, .release);
        self.conn.shutdown();
    }

    const Msg = struct { op: u8, data: []u8 };

    /// Next data message (pings answered, close ends). Caller frees data.
    fn read(self: *WsPeer, a: Allocator) ?Msg {
        const r = self.conn.r();
        while (true) {
            const h = r.takeArray(2) catch return null;
            const op = h[0] & 0x0f;
            const masked = h[1] & 0x80 != 0;
            var len: u64 = h[1] & 0x7f;
            if (len == 126) len = std.mem.readInt(u16, r.takeArray(2) catch return null, .big) else if (len == 127) len = std.mem.readInt(u64, r.takeArray(8) catch return null, .big);
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) mask = (r.takeArray(4) catch return null).*;
            const data = a.alloc(u8, @intCast(len)) catch return null;
            r.readSliceAll(data) catch {
                a.free(data);
                return null;
            };
            for (data, 0..) |*b, i| b.* ^= mask[i % 4];
            switch (op) {
                0x8 => {
                    a.free(data);
                    self.close(1000);
                    return null;
                },
                0x9 => {
                    self.send(0xA, data);
                    a.free(data);
                },
                0xA => a.free(data),
                else => return .{ .op = op, .data = data },
            }
        }
    }
};

const Agent = struct {
    ws: *WsPeer,
    clients: std.StringHashMapUnmanaged(*WsPeer) = .empty,

    fn destroy(self: *Agent, a: Allocator) void {
        // A disconnected agent can disappear before serveClient removes its ID.
        var ids = self.clients.keyIterator();
        while (ids.next()) |key| a.free(key.*);
        self.clients.deinit(a);
        a.destroy(self);
    }
};

const Slot = struct {
    host: ?*WsPeer = null,
    client: ?*WsPeer = null,
};

pub const FakeRelay = struct {
    a: Allocator,
    server: std.Io.net.Server,
    port: u16,
    mu: std.Io.Mutex = .init,
    agents: std.StringHashMapUnmanaged(*Agent) = .empty,
    slots: std.StringHashMapUnmanaged(*Slot) = .empty,
    counter: u32 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,
    /// Count of register frames seen (tests read it).
    registrations: std.atomic.Value(u32) = .init(0),

    pub fn start(a: Allocator) !*FakeRelay {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const server = try addr.listen(io(), .{ .reuse_address = true });
        const self = try a.create(FakeRelay);
        self.* = .{ .a = a, .server = server, .port = server.socket.address.getPort() };
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    pub fn urlAlloc(self: *FakeRelay, a: Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{self.port});
    }

    pub fn stop(self: *FakeRelay) void {
        self.stopping.store(true, .release);
        const wake: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (wake.connect(io(), .{ .mode = .stream })) |s| s.close(io()) else |_| {}
        if (self.thread) |t| t.join();
        // Close every open socket so the connection threads end.
        self.mu.lockUncancelable(io());
        var it = self.agents.valueIterator();
        while (it.next()) |ag| {
            ag.*.ws.close(1001);
            var cit = ag.*.clients.valueIterator();
            while (cit.next()) |c| c.*.close(1001);
        }
        var sit = self.slots.valueIterator();
        while (sit.next()) |sl| {
            if (sl.*.host) |h| h.close(1001);
            if (sl.*.client) |c| c.close(1001);
        }
        self.mu.unlock(io());
        var waited: u32 = 0;
        while (self.active.load(.acquire) > 0 and waited < 500) : (waited += 1) std.Io.sleep(io(), .fromMilliseconds(10), .awake) catch {};
        var kit = self.agents.iterator();
        while (kit.next()) |e| {
            self.a.free(e.key_ptr.*);
            e.value_ptr.*.destroy(self.a);
        }
        self.agents.deinit(self.a);
        var skit = self.slots.iterator();
        while (skit.next()) |e| {
            self.a.free(e.key_ptr.*);
            self.a.destroy(e.value_ptr.*);
        }
        self.slots.deinit(self.a);
        self.server.deinit(io());
        self.a.destroy(self);
    }

    fn acceptLoop(self: *FakeRelay) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(io()) catch continue;
            if (self.stopping.load(.acquire)) {
                stream.close(io());
                return;
            }
            _ = self.active.fetchAdd(1, .acq_rel);
            const t = std.Thread.spawn(.{}, serve, .{ self, stream }) catch {
                _ = self.active.fetchSub(1, .acq_rel);
                stream.close(io());
                continue;
            };
            t.detach();
        }
    }

    fn queryParam(target: []const u8, key: []const u8) []const u8 {
        const q = target[(std.mem.indexOfScalar(u8, target, '?') orelse return "") + 1 ..];
        var it = std.mem.splitScalar(u8, q, '&');
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            if (std.mem.eql(u8, kv[0..eq], key)) return kv[eq + 1 ..];
        }
        return "";
    }

    fn upgrade(conn: *http1.Conn, head: *const http1.Head) bool {
        const key = head.headers.get("sec-websocket-key") orelse return false;
        var sha: [20]u8 = undefined;
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(key);
        hasher.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        hasher.final(&sha);
        var acc: [28]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&acc, &sha);
        const w = conn.w();
        w.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&acc}) catch return false;
        w.flush() catch return false;
        return true;
    }

    fn serve(self: *FakeRelay, stream: std.Io.net.Stream) void {
        defer _ = self.active.fetchSub(1, .acq_rel);
        const a = self.a;
        const conn = http1.Conn.fromStream(a, stream) catch {
            stream.close(io());
            return;
        };
        defer conn.close(a);
        var head = http1.readHead(a, conn.r()) catch return;
        defer head.deinit(a);
        var parts = std.mem.splitScalar(u8, head.start, ' ');
        _ = parts.next();
        const target = parts.next() orelse return;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        if (std.mem.eql(u8, path, "/agent")) {
            if (!upgrade(conn, &head)) return;
            var ws: WsPeer = .{ .conn = conn };
            self.serveAgent(&ws);
        } else if (std.mem.eql(u8, path, "/pair/ws")) {
            if (!upgrade(conn, &head)) return;
            var ws: WsPeer = .{ .conn = conn };
            self.servePair(&ws, queryParam(target, "slot"), queryParam(target, "role"));
        } else if (std.mem.startsWith(u8, path, "/c/")) {
            const rest = path[3..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            const th = relay.sha256HexAlloc(a, rest[0..slash]) catch return;
            defer a.free(th);
            const sub = if (slash < rest.len) rest[slash..] else "/";
            if (head.headers.get("upgrade") == null) {
                conn.w().writeAll("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
                conn.w().flush() catch {};
                return;
            }
            self.mu.lockUncancelable(io());
            const has_agent = self.agents.get(th) != null;
            self.mu.unlock(io());
            if (!has_agent) {
                conn.w().writeAll("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 7\r\nConnection: close\r\n\r\noffline") catch {};
                conn.w().flush() catch {};
                return;
            }
            if (!upgrade(conn, &head)) return;
            var ws: WsPeer = .{ .conn = conn };
            self.serveClient(&ws, th, sub);
        } else {
            conn.w().writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
            conn.w().flush() catch {};
        }
    }

    fn serveAgent(self: *FakeRelay, ws: *WsPeer) void {
        const a = self.a;
        var token_hash: ?[]u8 = null;
        defer if (token_hash) |th| {
            self.mu.lockUncancelable(io());
            if (self.agents.fetchRemove(th)) |kv| {
                var cit = kv.value.clients.valueIterator();
                while (cit.next()) |c| c.*.close(1001);
                kv.value.destroy(a);
                a.free(kv.key);
            }
            self.mu.unlock(io());
            a.free(th);
        };
        while (self.read(ws)) |m| {
            defer a.free(m.data);
            if (m.op == 0x2) {
                const f = mux.decodeBinary(m.data) orelse continue;
                self.mu.lockUncancelable(io());
                const cc = if (token_hash) |th| if (self.agents.get(th)) |ag| ag.clients.get(f.id) else null else null;
                if (cc) |c| c.send(if (f.kind == mux.bin_w_bin) 0x2 else 0x1, f.payload);
                self.mu.unlock(io());
                continue;
            }
            const parsed = std.json.parseFromSlice(std.json.Value, a, m.data, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const t = mux.headerString(parsed.value.object, "t");
            if (std.mem.eql(u8, t, "register")) {
                const th = a.dupe(u8, mux.headerString(parsed.value.object, "tokenHash")) catch continue;
                const ag = a.create(Agent) catch continue;
                ag.* = .{ .ws = ws };
                self.mu.lockUncancelable(io());
                const key = a.dupe(u8, th) catch unreachable;
                if (self.agents.fetchRemove(th)) |old| {
                    old.value.destroy(a);
                    a.free(old.key);
                }
                self.agents.put(a, key, ag) catch {};
                self.mu.unlock(io());
                if (token_hash) |old| a.free(old);
                token_hash = th;
                _ = self.registrations.fetchAdd(1, .acq_rel);
                ws.sendText("{\"t\":\"registered\",\"proto\":3,\"window\":1048576}");
            } else if (std.mem.eql(u8, t, "ping")) {
                ws.sendText("{\"t\":\"pong\"}");
            } else if (std.mem.eql(u8, t, "wclose")) {
                const cid = mux.headerString(parsed.value.object, "id");
                self.mu.lockUncancelable(io());
                if (token_hash) |th| if (self.agents.get(th)) |ag| if (ag.clients.fetchRemove(cid)) |kv| {
                    kv.value.close(@intCast(std.math.clamp(mux.headerInt(parsed.value.object, "code", 1000), 1000, 4999)));
                    a.free(kv.key);
                };
                self.mu.unlock(io());
            }
        }
    }

    fn read(self: *FakeRelay, ws: *WsPeer) ?WsPeer.Msg {
        if (self.stopping.load(.acquire)) return null;
        return ws.read(self.a);
    }

    fn serveClient(self: *FakeRelay, ws: *WsPeer, th: []const u8, sub: []const u8) void {
        const a = self.a;
        self.mu.lockUncancelable(io());
        const ag = self.agents.get(th) orelse {
            self.mu.unlock(io());
            return;
        };
        self.counter += 1;
        var cid_buf: [16]u8 = undefined;
        const cid = std.fmt.bufPrint(&cid_buf, "w{d}", .{self.counter}) catch unreachable;
        const key = a.dupe(u8, cid) catch {
            self.mu.unlock(io());
            return;
        };
        ag.clients.put(a, key, ws) catch {
            a.free(key);
            self.mu.unlock(io());
            return;
        };
        self.mu.unlock(io());
        const open = std.json.Stringify.valueAlloc(a, .{ .t = "wopen", .id = cid, .path = sub }, .{}) catch return;
        defer a.free(open);
        self.sendToAgent(th, 0x1, open);
        while (self.read(ws)) |m| {
            defer a.free(m.data);
            const pkt = mux.encodeBinaryAlloc(a, if (m.op == 0x2) mux.bin_w_bin else mux.bin_w_text, cid, m.data) catch continue;
            defer a.free(pkt);
            self.sendToAgent(th, 0x2, pkt);
        }
        self.mu.lockUncancelable(io());
        var still = false;
        if (self.agents.get(th)) |ag2| if (ag2.clients.fetchRemove(cid)) |kv| {
            a.free(kv.key);
            still = true;
        };
        self.mu.unlock(io());
        if (still) {
            const close = std.json.Stringify.valueAlloc(a, .{ .t = "wclose", .id = cid, .code = 1000 }, .{}) catch return;
            defer a.free(close);
            self.sendToAgent(th, 0x1, close);
        }
    }

    /// Sends to the agent of th while it is registered (under the relay mutex).
    fn sendToAgent(self: *FakeRelay, th: []const u8, op: u8, data: []const u8) void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (self.agents.get(th)) |ag| ag.ws.send(op, data);
    }

    fn servePair(self: *FakeRelay, ws: *WsPeer, slot_id: []const u8, role: []const u8) void {
        const a = self.a;
        const is_host = std.mem.eql(u8, role, "host");
        self.mu.lockUncancelable(io());
        var slot = self.slots.get(slot_id);
        if (is_host) {
            if (slot == null) {
                const s = a.create(Slot) catch {
                    self.mu.unlock(io());
                    return;
                };
                s.* = .{};
                self.slots.put(a, a.dupe(u8, slot_id) catch unreachable, s) catch {};
                slot = s;
            }
            slot.?.host = ws;
        } else if (slot == null or slot.?.host == null) {
            self.mu.unlock(io());
            ws.sendText("{\"t\":\"pair_error\",\"code\":\"NOT_FOUND\",\"message\":\"slot not found\"}");
            ws.close(1000);
            return;
        } else slot.?.client = ws;
        const sl = slot.?;
        self.mu.unlock(io());
        const exp = std.Io.Clock.real.now(io()).toMilliseconds() + 5 * 60 * 1000;
        var buf: [96]u8 = undefined;
        if (is_host) {
            ws.sendText(std.fmt.bufPrint(&buf, "{{\"t\":\"pair_ready\",\"role\":\"host\",\"expiresAt\":{d}}}", .{exp}) catch unreachable);
        } else {
            ws.sendText(std.fmt.bufPrint(&buf, "{{\"t\":\"pair_ready\",\"role\":\"client\",\"expiresAt\":{d}}}", .{exp}) catch unreachable);
            self.mu.lockUncancelable(io());
            if (sl.host) |h| h.sendText("{\"t\":\"pair_peer_joined\",\"role\":\"client\"}");
            self.mu.unlock(io());
        }
        while (self.read(ws)) |m| {
            defer a.free(m.data);
            if (is_host and std.mem.indexOf(u8, m.data, "\"pair_done\"") != null) {
                self.mu.lockUncancelable(io());
                if (sl.client) |cl| cl.close(1000);
                self.mu.unlock(io());
                ws.close(1000);
                break;
            }
            if (std.mem.indexOf(u8, m.data, "\"ping\"") != null) continue;
            self.mu.lockUncancelable(io());
            const other = if (is_host) sl.client else sl.host;
            if (other) |o| o.sendText(m.data);
            self.mu.unlock(io());
        }
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (is_host) sl.host = null else sl.client = null;
        if (!is_host) if (sl.host) |h| h.sendText("{\"t\":\"pair_peer_left\",\"role\":\"client\",\"reason\":\"Client disconnected\"}");
    }
};
