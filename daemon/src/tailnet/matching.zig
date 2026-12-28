//! In-memory requests for one active transport. Nothing in a beacon grants
//! access. Only a local decision can create a single-use QUIC invitation.
const std = @import("std");
const net = @import("tailnet");
const wire = @import("shared").protocol.Tailnet;
const Vault = @import("state.zig");
const Box = std.crypto.nacl.Box;
const Header = net.Discovery.Header;
const Text = net.NetMap.Text;
const State = @This();
const Str = []const u8;
const A = std.mem.Allocator;
const eq = Vault.eq;

pub const Message = struct {
    action: enum { request, allow, deny, cancel },
    request: Str,
    from: Str,
    to: Str,
    // Only an encrypted positive reply carries these fields.
    peer_id: Str = "",
    key: Str = "",
    expires: i64 = 0,
};

pub const Pending = struct {
    id: [32]u8,
    local: Text,
    device: Text,
    name: Text,
    remote: Header,
    outgoing: bool,
    expires: i64,
    denied: bool = false,
    allowed: ?[32]u8 = null,
    last_sent: i64 = 0,

    pub fn same(p: *const Pending, device: Str, node: Str, outgoing: bool) bool {
        return p.outgoing == outgoing and eq(p.device.slice(), device) and eq(&p.remote.node, node);
    }

    fn view(p: *const Pending, a: A, mode: wire.Mode, local: Header) !wire.Match {
        // Compare a transcript fingerprint on the two screens. Include both
        // ephemeral public keys in initiator order, never a claimed name.
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("kephal-match-v1");
        hash.update(&p.id);
        hash.update(if (p.outgoing) &local.public else &p.remote.public);
        hash.update(if (p.outgoing) &p.remote.public else &local.public);
        const digest = std.fmt.bytesToHex(hash.finalResult()[0..5].*, .upper);
        return .{
            .mode = mode,
            .device_id = p.device.slice(),
            .name = p.name.slice(),
            .node_id = &p.remote.node,
            .request_id = &p.id,
            .outgoing = p.outgoing,
            .verification = try std.fmt.allocPrint(a, "{s} {s}", .{ digest[0..5], digest[5..] }),
            .expires = p.expires,
            .denied = p.denied,
        };
    }
};

header: Header = undefined,
keys: Box.KeyPair = undefined,
pending: [16]?Pending = @splat(null),

pub fn reset(s: *State) void {
    std.crypto.secureZero(u8, &s.keys.secret_key);
    s.pending = @splat(null);
}

pub fn start(s: *State, io: std.Io, node: Str, name: Str) !void {
    s.keys = Box.KeyPair.generate(io);
    s.header = try .init(node, s.keys.public_key, name);
}

pub fn append(s: *State, a: A, mode: wire.Mode, now: i64, list: *std.ArrayList(wire.Match)) !void {
    for (&s.pending) |*slot| {
        const p = if (slot.*) |*v| v else continue;
        if (p.expires <= now) {
            slot.* = null;
            continue;
        }
        if (p.allowed != null or (p.denied and !p.outgoing)) continue;
        try list.append(a, try p.view(a, mode, s.header));
    }
}

pub fn find(s: *State, device: Str, node: Str, outgoing: bool, now: i64) ?*?Pending {
    for (&s.pending) |*slot| if (slot.*) |*p| {
        if (p.expires > now and p.same(device, node, outgoing)) return slot;
    };
    return null;
}

pub fn add(s: *State, st: net.Node.Status, peer: net.Node.Device, request_id: Str, outgoing: bool, now: i64) !*Pending {
    const h = peer.service orelse return error.PeerUnavailable;
    if (!Vault.appId(request_id) or !Vault.deviceId(peer.id) or !Vault.deviceId(st.local_id) or eq(&h.node, &s.header.node)) return error.WrongTarget;
    for (&s.pending) |*slot| {
        if (slot.*) |old| if (old.expires > now and !(old.denied and outgoing and old.outgoing)) continue;
        slot.* = .{
            .id = request_id[0..32].*,
            .local = try .from(st.local_id),
            .device = try .from(peer.id),
            .name = try .from(if (peer.name.len != 0) peer.name else peer.id),
            .remote = h,
            .outgoing = outgoing,
            .expires = now + 120,
        };
        return &slot.*.?;
    }
    return error.Busy;
}

pub fn transmit(s: *State, a: A, io: std.Io, rpc: *net.Rpc, p: *Pending, data: Vault.Data, now: i64) !void {
    if (p.expires <= now) return error.InvitationExpired;
    var msg = Message{
        .request = &p.id,
        .from = &s.header.node,
        .to = &p.remote.node,
        .action = if (p.outgoing) (if (p.denied) .cancel else .request) else if (p.denied) .deny else .allow,
    };
    if (msg.action == .allow) {
        const g = data.byId(&(p.allowed orelse return error.Forbidden)) orelse return error.Unpaired;
        if (!g.peer.pending or g.expired(now) or !eq(g.peer.device_id, p.device.slice()) or !eq(g.peer.node_id, &p.remote.node)) return error.Unpaired;
        msg.peer_id = g.peer.peer_id;
        msg.key = g.key;
        msg.expires = g.peer.expires;
    }
    const plain = try std.json.Stringify.valueAlloc(a, msg, .{});
    defer std.crypto.secureZero(u8, plain);
    var packet: [net.ip.max_payload]u8 = undefined;
    var h = s.header;
    h.tag = @backingInt(if (p.outgoing) net.Discovery.Kind.request else net.Discovery.Kind.response);
    const prefix_len = @sizeOf(Header);
    const offset = prefix_len + Box.nonce_length;
    const end = offset + Box.tag_length + plain.len;
    if (end > packet.len) return error.RequestTooLarge;
    @memcpy(packet[0..prefix_len], std.mem.asBytes(&h));
    const nonce = packet[prefix_len..offset];
    try io.randomSecure(nonce);
    try Box.seal(packet[offset..end], plain, nonce.*, p.remote.public, s.keys.secret_key);
    p.last_sent = now;
    try rpc.sendMatch(p.local.slice(), p.device.slice(), p.remote, packet[0..end]);
}

pub fn receive(s: *State, a: A, h: Header, packet: Str) !Message {
    const prefix_len = @sizeOf(Header);
    const offset = prefix_len + Box.nonce_length;
    if (packet.len <= offset + Box.tag_length) return error.InvalidFrameSize;
    const plain = try a.alloc(u8, packet.len - offset - Box.tag_length);
    try Box.open(plain, packet[offset..], packet[prefix_len..offset].*, h.public, s.keys.secret_key);
    const msg = try std.json.parseFromSliceLeaky(Message, a, plain, .{});
    if (!eq(msg.from, &h.node) or !eq(msg.to, &s.header.node) or !Vault.appId(msg.request) or
        (msg.action == .request or msg.action == .cancel) != (h.kind() == .request)) return error.WrongTarget;
    return msg;
}
