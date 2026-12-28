//! Multiplexed request/reply over authenticated QUIC. No mutation is retried
//! here. An interrupted or timed-out call must be reconciled by its owner.
//! One instance per local node; all keys bind *both* tailnet identities.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Key = @import("../noise.zig").Key;
const Text = @import("../control/netmap.zig").Text;
const Node = @import("../node.zig");
const Engine = @import("../engine.zig");
const Quic = @import("session.zig");
const discovery = @import("../discovery.zig");
const Rpc = @This();
const Cid = Quic.Cid;
const Target = Engine.Target;
pub const max_frame = 16 << 20;
const max_queue = 48 << 20;
const max_sessions = 48;

pub const Request = struct {
    peer: Text,
    cid: Cid,
    id: u64,
    lane: Quic.Lane = .command,
};

pub const Handler = struct {
    ctx: *anyopaque,
    /// Queue a copy and return immediately. Never call back into Rpc here.
    /// Return false to close the stream on overload.
    request: *const fn (*anyopaque, Request, Str) bool,
    /// Separate pre-pairing datagrams, never routed to the RPC handler.
    matching: ?*const fn (*anyopaque, Text, Str) void = null,
};

const Service = struct {
    target: Target,
    header: discovery.Header,
    seen: u64,
};
const Access = struct {
    local: Text,
    secret: Key,
    port: u16,
};
const Waiter = struct {
    cid: Cid,
    event: Io.Event = .unset,
    result: ?[]u8 = null,
};
const Packet = struct {
    peer: Target,
    len: usize,
    bytes: [Quic.mtu]u8 = undefined,
};
const Pipe = struct {
    prefix: [4]u8 = undefined,
    prefix_len: usize = 0,
    input: []u8 = &.{},
    received: usize = 0,
    output: std.ArrayList(u8) = .empty,
    position: usize = 0,
    written: u64 = 0,

    fn submitted(s: *const Pipe) u64 {
        return s.written + (s.output.items.len - s.position);
    }

    fn receivedFor(s: *const Pipe, id: u64) usize {
        if (s.received < 8 or std.mem.readInt(u64, s.input[0..8], .big) != id) return 0;
        return s.received - 8;
    }

    fn append(s: *Pipe, r: *Rpc, id: u64, data: Str) !void {
        if (data.len > max_frame or data.len == 0) return error.InvalidFrameSize;
        if (r.buffered + data.len + 12 > max_queue) return error.Backpressure;
        const out = &s.output;
        if (s.position > 0) {
            const remaining = out.items.len - s.position;
            std.mem.copyForwards(u8, out.items[0..remaining], out.items[s.position..]);
            out.shrinkRetainingCapacity(remaining);
            s.position = 0;
        }
        const frame = try out.addManyAsSlice(r.a, 12 + data.len);
        std.mem.writeInt(u32, frame[0..4], @intCast(data.len + 8), .big);
        std.mem.writeInt(u64, frame[4..12], id, .big);
        @memcpy(frame[12..], data);
        r.buffered += frame.len;
    }

    fn write(s: *Pipe, r: *Rpc, link: *Quic, lane: Quic.Lane) !void {
        while (s.position < s.output.items.len) {
            const n = try link.writeOn(lane, s.output.items[s.position..]);
            if (n == 0) break;
            s.position += n;
            s.written += n;
            r.buffered -= n;
        }
        if (s.output.items.len > 0 and s.position == s.output.items.len) {
            s.position = 0;
            s.output.clearAndFree(r.a);
        }
    }

    fn read(s: *Pipe, r: *Rpc, stream: *Stream, lane: Quic.Lane) !void {
        while (true) {
            const bytes = stream.link.readableOn(lane);
            if (bytes.len == 0) return;
            if (s.prefix_len < 4) {
                const n = @min(bytes.len, 4 - s.prefix_len);
                @memcpy(s.prefix[s.prefix_len..][0..n], bytes[0..n]);
                s.prefix_len += n;
                try stream.link.consumeOn(lane, n);
                if (s.prefix_len == 4) {
                    const len = std.mem.readInt(u32, &s.prefix, .big);
                    if (len <= 8 or len > max_frame + 8) return error.InvalidFrameSize;
                    if (r.buffered + len > max_queue) return error.Backpressure;
                    s.input = try r.a.alloc(u8, len);
                    r.buffered += len;
                }
                continue;
            }
            const count = @min(s.input.len - s.received, bytes.len);
            @memcpy(s.input[s.received..][0..count], bytes[0..count]);
            s.received += count;
            try stream.link.consumeOn(lane, count);
            if (s.received == s.input.len) {
                const id = std.mem.readInt(u64, s.input[0..8], .big);
                const body = s.input[8..];
                if (stream.link.server) {
                    const req = Request{ .peer = stream.peer.stable_id, .cid = stream.link.cid, .id = id, .lane = lane };
                    if (!r.handler.request(r.handler.ctx, req, body)) return error.Backpressure;
                } else if (r.waiters.get(id)) |w| {
                    if (!w.event.isSet() and std.mem.eql(u8, &stream.link.cid, &w.cid)) {
                        w.result = try r.a.dupe(u8, body);
                        w.event.set(r.io);
                    }
                }
                r.buffered -= s.input.len;
                r.a.free(s.input);
                s.input = &.{};
                s.received = 0;
                s.prefix_len = 0;
            }
        }
    }
};

const Stream = struct {
    peer: Target,
    link: *Quic,
    pipes: [2]Pipe = .{ .{}, .{} },

    fn pipe(s: *Stream, lane: Quic.Lane) *Pipe {
        return &s.pipes[@backingInt(lane)];
    }

    fn writeQueues(s: *Stream, r: *Rpc, dual: bool) !void {
        const cmd = s.pipe(.command);
        const bulk = s.pipe(.bulk);
        if (!dual and bulk.output.items.len != 0) {
            // Transfer ownership to stream 0 without counting the same
            // bytes twice, even when stream 0 is partially written.
            std.debug.assert(bulk.position == 0);
            try cmd.output.appendSlice(r.a, bulk.output.items);
            bulk.output.clearAndFree(r.a);
        }
        try cmd.write(r, s.link, .command);
        if (dual) try bulk.write(r, s.link, .bulk);
    }

    fn flush(s: *Stream, r: *Rpc, now: u64) !bool {
        const node = r.node orelse return error.Offline;
        const grant_entry = r.access[@intFromBool(!s.link.server)].getPtr(s.peer.stable_id.slice()) orelse return error.Unpaired;
        try s.link.tick(now);
        if (s.link.ready()) try s.writeQueues(r, s.link.supportsBulk());
        var data: [Quic.mtu]u8 = undefined;
        for (0..32) |_| {
            const packet = try s.link.send(&data, now);
            if (packet.len == 0) return false;
            node.sendFor(grant_entry.local.slice(), s.peer, packet, s.link.server) catch |err| switch (err) {
                error.HandshakePending, error.Congested => return false,
                else => return err,
            };
        }
        return true;
    }

    fn read(s: *Stream, r: *Rpc) !void {
        try s.pipe(.command).read(r, s, .command);
        if (s.link.supportsBulk()) try s.pipe(.bulk).read(r, s, .bulk);
    }
};

a: Allocator,
io: Io,
handler: Handler,
node: ?*Node = null,
services: [discovery.max_peers]?Service = @splat(null),
last_probe: ?u64 = null,
probe_cursor: usize = 0,
burst: u32 = 0,
burst_start: u64 = 0,
mu: Io.Mutex = .init,
access: [2]std.StringHashMapUnmanaged(Access) = @splat(.empty),
streams: [max_sessions]?Stream = @splat(null),
waiters: std.AutoHashMapUnmanaged(u64, *Waiter) = .empty,
next_id: u64 = 1,
buffered: usize = 0,
group: Io.Group = .init,
in_mu: Io.Mutex = .init,
wake: Io.Condition = .init,
pending: bool = false,
closed: bool = false,
ring: [256]Packet = undefined,
head: usize = 0,
count: usize = 0,

pub fn create(a: Allocator, io: Io, handler: Handler) !*Rpc {
    const r = try a.create(Rpc);
    errdefer a.destroy(r);
    r.* = .{ .a = a, .io = io, .handler = handler };
    try r.group.concurrent(io, drive, .{r});
    return r;
}

/// Disconnect, then join callers before destroy. Reconfiguration uses
/// disconnect/start without invalidating a concurrent caller's Rpc pointer.
pub fn destroy(r: *Rpc) void {
    r.disconnect();
    r.in_mu.lockUncancelable(r.io);
    r.closed = true;
    r.wake.signal(r.io);
    r.in_mu.unlock(r.io);
    r.group.cancel(r.io);
    std.debug.assert(r.waiters.count() == 0);
    r.waiters.deinit(r.a);
    for (&r.access) |*table| table.deinit(r.a);
    r.a.destroy(r);
}

pub fn start(r: *Rpc, options: Node.Options) !void {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    if (r.node != null) return error.AlreadyStarted;
    var opts = options;
    opts.sink = .{ .ctx = r, .receive = enqueue };
    r.node = try Node.start(r.a, r.io, opts);
}

pub fn disconnect(r: *Rpc) void {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    for (&r.streams) |*slot| r.retire(slot);
    for (&r.access) |*table| {
        var it = table.iterator();
        while (it.next()) |entry| {
            std.crypto.secureZero(u8, &entry.value_ptr.secret);
            r.a.free(entry.key_ptr.*);
        }
        table.clearRetainingCapacity();
    }
    if (r.node) |n| n.stop();
    r.node = null;
    r.services = @splat(null);
    r.last_probe = null;
    r.in_mu.lockUncancelable(r.io);
    r.count = 0;
    r.in_mu.unlock(r.io);
}

pub fn status(r: *Rpc, arena: Allocator, include_login: bool) !?Node.Status {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    const node = r.node orelse return null;
    const st = try node.status(arena, include_login);
    if (node.opts.service == null) return st;
    const now = r.time();
    for (&r.services) |*slot| {
        const svc = slot.* orelse continue;
        if (now -| svc.seen > discovery.lifetime * std.time.ns_per_s or !node.permitted(st.local_id, svc.target, false)) {
            slot.* = null;
            continue;
        }
        for (st.peers) |*p| if (std.mem.eql(u8, p.id, svc.target.stable_id.slice())) {
            p.service = svc.header;
            p.service_port = svc.target.address.port;
            break;
        };
    }
    return st;
}

/// On-demand, bounded discovery. The tailnet map supplies the only allowed
/// destinations. LAN discovery uses a separate, explicitly enabled socket.
pub fn discover(r: *Rpc, st: Node.Status, port: u16) void {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    const n = r.node orelse return;
    const h = n.opts.service orelse return;
    if (st.state != .online) return;
    const now = r.time();
    if (r.last_probe) |last| if (now -| last < 2 * std.time.ns_per_s) return;
    r.last_probe = now;
    if (st.mode == .lan) return n.announceLan(.query) catch {};
    const dst = if (@import("builtin").is_test and n.opts.lab_service_port != 0) n.opts.lab_service_port else port;
    for (0..@min(st.peers.len, 32)) |_| {
        const device = st.peers[r.probe_cursor % st.peers.len];
        r.probe_cursor +%= 1;
        if (!device.usable or device.online == false) continue;
        const target = n.resolveFor(st.local_id, device.id, dst) catch continue;
        n.sendFor(st.local_id, target, std.mem.asBytes(&h), false) catch {};
    }
}

pub fn sendMatch(r: *Rpc, local: Str, remote: Str, expected: discovery.Header, packet: Str) !void {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    const n = r.node orelse return error.Offline;
    const h = discovery.Header.parse(packet) orelse return error.InvalidFrameSize;
    if (h.kind() != .request and h.kind() != .response) return error.InvalidFrameSize;
    for (r.services) |slot| {
        const s = slot orelse continue;
        if (!std.mem.eql(u8, s.target.stable_id.slice(), remote) or !std.meta.eql(s.header, expected)) continue;
        if (r.time() -| s.seen > discovery.lifetime * std.time.ns_per_s) return error.PeerUnavailable;
        return n.sendFor(local, s.target, packet, h.kind() == .response);
    }
    return error.PeerChanged;
}

fn servicePacket(r: *Rpc, n: *Node, target: Target, bytes: Str, now: u64) void {
    const local = n.opts.service orelse return;
    const h = discovery.Header.parse(bytes) orelse return;
    if (std.mem.eql(u8, &h.node, &local.node)) return;
    if (n.opts.mode == .lan and !std.mem.eql(u8, &h.node, target.stable_id.slice())) return;
    const kind = h.kind();
    if (!n.permitted("", target, kind == .query or kind == .request)) return;
    if (now -| r.burst_start >= std.time.ns_per_s) {
        r.burst_start = now;
        r.burst = 0;
    }
    if (r.burst >= discovery.max_peers) return;
    r.burst += 1;
    var empty: ?*?Service = null;
    for (&r.services) |*slot| {
        const s = slot.* orelse {
            if (empty == null) empty = slot;
            continue;
        };
        if (now -| s.seen > discovery.lifetime * std.time.ns_per_s) empty = slot;
        if (!std.mem.eql(u8, s.target.stable_id.slice(), target.stable_id.slice())) continue;
        if (kind == .request or kind == .response) {
            if (!s.target.sameTransport(&target) or !std.mem.eql(u8, &s.header.public, &h.public) or
                !std.mem.eql(u8, &s.header.node, &h.node) or now -| s.seen > discovery.lifetime * std.time.ns_per_s) return;
            if (r.handler.matching) |receive| receive(r.handler.ctx, target.stable_id, bytes);
            return;
        }
        empty = slot;
        break;
    }
    if (kind != .query and kind != .here) return;
    const slot = empty orelse return;
    var canonical = h;
    canonical.tag = @backingInt(discovery.Kind.query);
    slot.* = .{ .target = target, .header = canonical, .seen = now };
    if (kind == .query) {
        var answer = local;
        answer.tag = @backingInt(discovery.Kind.here);
        n.sendFor("", target, std.mem.asBytes(&answer), true) catch {};
    }
}

pub fn grant(r: *Rpc, local: Str, remote: Str, secret: Key, port: u16, outgoing: bool) !void {
    if (local.len == 0 or remote.len == 0 or port == 0 or std.mem.eql(u8, local, remote) or std.mem.allEqual(u8, &secret, 0)) return error.InvalidGrant;
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    _ = try Text.from(remote);
    const value = Access{ .local = try .from(local), .secret = secret, .port = port };
    const table = &r.access[@intFromBool(outgoing)];
    if (table.getPtr(remote)) |old| {
        if (std.meta.eql(old.*, value)) return;
        r.dropPeer(remote, outgoing);
        std.crypto.secureZero(u8, &old.secret);
        old.* = value;
    } else {
        if (table.count() >= 128) return error.TooManyPeers;
        const key = try r.a.dupe(u8, remote);
        errdefer r.a.free(key);
        try table.put(r.a, key, value);
    }
}

pub fn revoke(r: *Rpc, remote: Str, outgoing: bool) void {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    r.dropPeer(remote, outgoing);
    const table = &r.access[@intFromBool(outgoing)];
    if (table.getEntry(remote)) |entry| std.crypto.secureZero(u8, &entry.value_ptr.secret);
    if (table.fetchRemove(remote)) |kv| r.a.free(kv.key);
}

fn dropPeer(r: *Rpc, remote: Str, outgoing: bool) void {
    for (&r.streams) |*slot| if (slot.*) |*s| {
        if (s.link.server != outgoing and std.mem.eql(u8, remote, s.peer.stable_id.slice())) r.retire(slot);
    };
}

/// A system Tailscale node keeps its address and public key across an
/// application restart. Tell the peer to discard the old connection while
/// the grant and socket still exist. Loss of this datagram is non-fatal.
fn retire(r: *Rpc, slot: *?Stream) void {
    const s = if (slot.*) |*v| v else return;
    defer r.drop(slot);
    if (!s.link.ready()) return;
    const node = r.node orelse return;
    const grant_entry = r.access[@intFromBool(!s.link.server)].getPtr(s.peer.stable_id.slice()) orelse return;
    s.link.close();
    var data: [Quic.mtu]u8 = undefined;
    const packet = s.link.send(&data, r.time()) catch return;
    if (packet.len != 0) node.sendFor(grant_entry.local.slice(), s.peer, packet, s.link.server) catch {};
}

fn drop(r: *Rpc, slot: *?Stream) void {
    const s = if (slot.*) |*p| p else return;
    var it = r.waiters.valueIterator();
    while (it.next()) |ptr| {
        const w = ptr.*;
        if (std.mem.eql(u8, &w.cid, &s.link.cid) and !w.event.isSet()) w.event.set(r.io);
    }
    s.link.destroy(r.a);
    for (&s.pipes) |*p| {
        r.buffered -= p.input.len + p.output.items.len - p.position;
        r.a.free(p.input);
        p.output.deinit(r.a);
    }
    slot.* = null;
}

fn session(r: *Rpc, peer: Target, psk: Key, initial: ?Cid) !*Stream {
    for (&r.streams) |*slot| {
        if (slot.* != null) continue;
        slot.* = .{ .peer = peer, .link = try Quic.create(r.a, r.io, psk, initial, r.time()) };
        return &slot.*.?;
    }
    return error.SessionLimit;
}

fn outbound(r: *Rpc, remote: Str) !*Stream {
    // A stopped endpoint drops its in-memory grants until restart. That is
    // a transport outage, while the caller's persisted pairing may be valid.
    const node = r.node orelse return error.Offline;
    const a = r.access[1].getPtr(remote) orelse return error.Unpaired;
    const target = try node.resolveFor(a.local.slice(), remote, a.port);
    for (&r.streams) |*slot| if (slot.*) |*s| {
        if (s.link.server or !std.mem.eql(u8, s.peer.stable_id.slice(), remote)) continue;
        if (s.peer.sameTransport(&target)) return s;
        r.drop(slot);
    };
    return r.session(target, a.secret, null);
}

fn signal(r: *Rpc) void {
    r.in_mu.lockUncancelable(r.io);
    r.pending = true;
    r.wake.signal(r.io);
    r.in_mu.unlock(r.io);
}

/// Timeout/disconnect after enqueue means delivery is unknown. A caller
/// must query the original command ID, not retry a mutating action.
pub fn call(r: *Rpc, a: Allocator, remote: Str, data: Str, timeout_ms: u32) ![]u8 {
    return r.callOn(a, remote, data, timeout_ms, .command);
}

pub fn callOn(r: *Rpc, a: Allocator, remote: Str, data: Str, timeout_ms: u32, lane: Quic.Lane) ![]u8 {
    return r.callWithProgress(a, remote, data, timeout_ms, timeout_ms, lane);
}

const Transfer = struct {
    lane: Quic.Lane,
    start: u64 = 0,
    len: u64 = 0,
    last: u64 = 0,

    fn advanced(tr: *Transfer, ack: u64, downloaded: usize) bool {
        const bytes = @min(ack -| tr.start, tr.len) + downloaded;
        if (bytes <= tr.last) return false;
        tr.last = bytes;
        return true;
    }
};

pub const Timeouts = struct {
    first_ms: ?u32 = null,
    idle_ms: u32,
    limit_ms: u32,

    fn idle(t: Timeouts, tr: Transfer) u32 {
        if (tr.last == 0) return t.first_ms orelse t.idle_ms;
        return t.idle_ms;
    }
};

/// Extend a request at the idle deadline only for *its own* new response
/// bytes or acknowledged upload range. Traffic for other calls on this
/// connection cannot keep a stalled operation alive.
fn awaitReply(r: *Rpc, w: *Waiter, id: u64, tr: *Transfer, timeouts: Timeouts) void {
    const stop = r.time() + @as(u64, timeouts.limit_ms) * std.time.ns_per_ms;
    while (true) {
        const now = r.time();
        const idle_ms = timeouts.idle(tr.*);
        if (now >= stop or idle_ms == 0) return;
        const deadline = @min(stop, now + @as(u64, idle_ms) * std.time.ns_per_ms);
        w.event.waitTimeout(r.io, .{ .deadline = .{ .clock = .awake, .raw = .fromNanoseconds(deadline) } }) catch |err| switch (err) {
            error.Canceled => return,
            error.Timeout => {
                if (deadline == stop) return;
                r.mu.lockUncancelable(r.io);
                defer r.mu.unlock(r.io);
                if (w.event.isSet()) return;
                for (&r.streams) |*slot| {
                    const s = if (slot.*) |*p| p else continue;
                    if (s.link.server or !std.mem.eql(u8, &w.cid, &s.link.cid)) continue;
                    const lane = if (s.link.supportsBulk()) tr.lane else Quic.Lane.command;
                    if (!tr.advanced(s.link.acknowledged(lane), s.pipe(lane).receivedFor(id))) return;
                    break;
                } else return;
                continue;
            },
        };
        return;
    }
}

pub fn callWithProgress(r: *Rpc, a: Allocator, remote: Str, data: Str, idle_ms: u32, limit_ms: u32, lane: Quic.Lane) ![]u8 {
    return r.callTimed(a, remote, data, .{ .idle_ms = idle_ms, .limit_ms = limit_ms }, lane);
}

pub fn callTimed(r: *Rpc, a: Allocator, remote: Str, data: Str, timeouts: Timeouts, lane: Quic.Lane) ![]u8 {
    var waiter: Waiter = undefined;
    var tr = Transfer{ .lane = lane };
    const id = queue: {
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        if (r.waiters.count() >= 128) return error.Backpressure;
        const s = try r.outbound(remote);
        const id = r.next_id;
        r.next_id +%= 1;
        waiter = .{ .cid = s.link.cid };
        try r.waiters.put(r.a, id, &waiter);
        errdefer _ = r.waiters.remove(id);
        const p = s.pipe(lane);
        // For small calls an ACK for the request itself is not a reason
        // to wait longer for a missing reply.
        if (lane == .command and data.len > 16 << 10) {
            tr.start = p.submitted();
            tr.len = data.len + 12;
        }
        try p.append(r, id, data);
        break :queue id;
    };
    r.signal();
    r.awaitReply(&waiter, id, &tr, timeouts);
    const result = blk: {
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        _ = r.waiters.remove(id);
        if (waiter.result) |body| break :blk body;
        // The timed-out caller is detached. Late replies are discarded by
        // request ID. A slow history page must not tear down an active send.
        var pending = r.waiters.valueIterator();
        while (pending.next()) |w| {
            if (protectsConnection(w.*, waiter.cid)) return error.DeliveryUnknown;
        }
        for (&r.streams) |*slot| if (slot.*) |*s| {
            if (std.mem.eql(u8, &s.link.cid, &waiter.cid)) r.drop(slot);
        };
        return error.DeliveryUnknown;
    };
    defer r.a.free(result);
    return a.dupe(u8, result);
}

fn protectsConnection(w: *const Waiter, cid: Cid) bool {
    return !w.event.isSet() and std.mem.eql(u8, &w.cid, &cid);
}

fn responseStream(r: *Rpc, req: Request) ?*Stream {
    for (&r.streams) |*slot| if (slot.*) |*s| {
        if (s.link.server and s.link.ready() and std.mem.eql(u8, &s.link.cid, &req.cid) and std.mem.eql(u8, s.peer.stable_id.slice(), req.peer.slice())) return s;
    };
    return null;
}

pub fn current(r: *Rpc, req: Request) bool {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    const node = r.node orelse return false;
    const stream = r.responseStream(req) orelse return false;
    const a = r.access[0].getPtr(req.peer.slice()) orelse return false;
    return node.permitted(a.local.slice(), stream.peer, true);
}

pub fn reply(r: *Rpc, req: Request, data: Str) !void {
    r.mu.lockUncancelable(r.io);
    defer r.mu.unlock(r.io);
    const s = r.responseStream(req) orelse return error.Disconnected;
    try s.pipe(req.lane).append(r, req.id, data);
    r.signal();
}

fn time(r: *const Rpc) u64 {
    return @intCast(Io.Clock.awake.now(r.io).toNanoseconds());
}

fn enqueue(ctx: *anyopaque, peer: Target, data: Str) void {
    const r: *Rpc = @ptrCast(@alignCast(ctx));
    if (data.len > Quic.mtu) return;
    r.in_mu.lockUncancelable(r.io);
    defer r.in_mu.unlock(r.io);
    if (r.closed or r.count == r.ring.len) return;
    const p = &r.ring[(r.head + r.count) % r.ring.len];
    p.peer = peer;
    p.len = data.len;
    @memcpy(p.bytes[0..data.len], data);
    r.count += 1;
    r.wake.signal(r.io);
}

fn inbound(r: *Rpc, p: *Packet, now: u64) void {
    const node = r.node orelse return;
    const remote = p.peer.stable_id.slice();
    const bytes = p.bytes[0..p.len];
    if (std.mem.startsWith(u8, bytes, discovery.magic)) return r.servicePacket(node, p.peer, bytes, now);
    const head = Quic.header(bytes) catch return;
    var existing: usize = 0;
    const slot = for (&r.streams) |*slot| {
        const stream = if (slot.*) |*s| s else continue;
        if (!stream.peer.sameTransport(&p.peer)) continue;
        if (stream.link.matches(head)) break slot;
        if (stream.link.server) existing += 1;
    } else new: {
        if (!head.initial or existing >= 3) return;
        const incoming = r.access[0].getPtr(remote) orelse return;
        const stream = r.session(p.peer, incoming.secret, head.dest) catch return;
        for (&r.streams) |*entry| if (entry.* != null and &entry.*.? == stream) break :new entry;
        unreachable;
    };
    const s = &slot.*.?;
    const a = r.access[@intFromBool(!s.link.server)].getPtr(remote) orelse return r.drop(slot);
    if (!s.link.server and a.port != p.peer.address.port) return;
    if (!node.permitted(a.local.slice(), p.peer, s.link.server)) return r.drop(slot);
    s.link.receive(bytes, now) catch return r.drop(slot);
    s.read(r) catch return r.drop(slot);
    // A stale or replayed Initial cannot evict an authenticated session.
    if (s.link.server and s.link.ready() and existing > 0) {
        for (&r.streams) |*other| if (other.*) |*old| {
            if (other != slot and old.link.server and old.link.ready() and old.link.origin < s.link.origin and
                std.mem.eql(u8, remote, old.peer.stable_id.slice())) r.drop(other);
        };
    }
}

fn drive(r: *Rpc) void {
    var until: ?u64 = null;
    while (true) {
        var batch: [32]Packet = undefined;
        const len = blk: {
            r.in_mu.lockUncancelable(r.io);
            defer r.in_mu.unlock(r.io);
            while (!r.closed and r.count == 0 and !r.pending) {
                const timeout: Io.Timeout = if (until) |at| .{ .deadline = .{ .clock = .awake, .raw = .fromNanoseconds(at) } } else .none;
                r.wake.waitTimeout(r.io, &r.in_mu, timeout) catch |err| switch (err) {
                    error.Timeout => break,
                    error.Canceled => return,
                };
            }
            if (r.closed) return;
            const count: usize = @min(batch.len, r.count);
            for (0..count) |i| batch[i] = r.ring[(r.head + i) % r.ring.len];
            r.head = (r.head + count) % r.ring.len;
            r.count -= count;
            r.pending = false;
            break :blk count;
        };
        r.mu.lockUncancelable(r.io);
        defer r.mu.unlock(r.io);
        const now = r.time();
        for (batch[0..len]) |*p| r.inbound(p, now);
        until = null;
        for (&r.streams) |*slot| {
            const s = if (slot.*) |*v| v else continue;
            const more = s.flush(r, now) catch {
                r.drop(slot);
                continue;
            };
            if (more) until = now;
            if (s.link.deadline()) |at| until = @min(until orelse at, at);
        }
    }
}

test "a second live waiter protects its connection when a sibling times out" {
    const t = std.testing;
    var live = Waiter{ .cid = @splat(8) };
    try t.expect(protectsConnection(&live, @splat(8)));
    try t.expect(!protectsConnection(&live, @splat(9)));
    live.event.set(t.io);
    try t.expect(!protectsConnection(&live, @splat(8)));
}

test "a bulk read switches to its full idle budget after its own first reply bytes" {
    const t = std.testing;
    var tr = Transfer{ .lane = .bulk };
    const timeouts = Timeouts{ .first_ms = 4000, .idle_ms = 12000, .limit_ms = 120000 };
    try t.expect(!tr.advanced(1024, 0));
    try t.expectEqual(4000, timeouts.idle(tr));
    try t.expect(tr.advanced(1024, 1));
    try t.expectEqual(12000, timeouts.idle(tr));
    try t.expect(!tr.advanced(2048, 1));
}

test "only progress of the original upload or download extends a weak-link call" {
    const t = std.testing;
    var transfer = Transfer{ .lane = .command, .start = 8000, .len = 18000 };
    var packet: [32]u8 = @splat(0);
    std.mem.writeInt(u64, packet[0..8], 47, .big);
    var pipe_data = Pipe{ .input = &packet, .received = 7 };
    try t.expectEqual(0, pipe_data.receivedFor(47));
    pipe_data.received = 16;
    try t.expectEqual(0, pipe_data.receivedFor(46));
    try t.expect(!transfer.advanced(8000, 0));
    try t.expect(transfer.advanced(10000, 0));
    try t.expect(!transfer.advanced(10000, 0));
    try t.expect(transfer.advanced(26000, 0));
    try t.expect(!transfer.advanced(68000, pipe_data.receivedFor(46)));
    try t.expect(transfer.advanced(68000, pipe_data.receivedFor(47)));
    try t.expect(!transfer.advanced(70000, pipe_data.receivedFor(47)));
}

test "legacy fallback preserves buffered frames and request IDs before the handshake" {
    const t = std.testing;
    const r = try t.allocator.create(Rpc);
    defer t.allocator.destroy(r);
    r.* = .{ .a = t.allocator, .io = t.io, .handler = undefined };
    const client = try Quic.create(t.allocator, t.io, @splat(1), null, 0);
    defer client.destroy(t.allocator);
    var stream = Stream{ .link = client, .peer = undefined };
    const cmd = stream.pipe(.command);
    const bulk = stream.pipe(.bulk);
    defer cmd.output.deinit(t.allocator);
    defer bulk.output.deinit(t.allocator);
    try bulk.append(r, 12, "history");
    try cmd.append(r, 13, "receipt");
    cmd.position = 6;
    r.buffered -= 6;
    const total = r.buffered;
    try stream.writeQueues(r, false);
    try t.expectEqual(0, bulk.output.items.len);
    try t.expectEqual(total, r.buffered);
    try t.expectEqual(total, cmd.output.items.len - cmd.position);
    try t.expectEqual(13, std.mem.readInt(u64, cmd.output.items[4..12], .big));
    try t.expectEqual(12, std.mem.readInt(u64, cmd.output.items[23..31], .big));
    try t.expectEqualStrings("history", cmd.output.items[31..]);
}
