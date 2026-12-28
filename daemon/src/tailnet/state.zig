//! Local, atomic configuration and application-level grants. This file
//! never participates in settings sync, exports, events or remote snapshots.
const std = @import("std");
const builtin = @import("builtin");
const wire = @import("shared").protocol.Tailnet;
const Io = std.Io;
const A = std.mem.Allocator;
const Str = []const u8;
const Vault = @This();
pub const prefix = "kephal-tailnet://pair/v1/";
const max_file = 512 << 10;
const file_name = "access.json";
pub const limit = 64;

pub const Settings = struct {
    enabled: bool = false,
    port: u16 = wire.default_port,
};

pub const Grant = struct {
    peer: wire.Peer,
    local_id: Str,
    key: Str,
    port: u16,

    pub fn secret(g: Grant) ![32]u8 {
        if (g.key.len != 64) return error.BadPairingKey;
        var out: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&out, g.key);
        if (std.mem.allEqual(u8, &out, 0)) return error.BadPairingKey;
        return out;
    }

    pub fn expired(g: Grant, now: i64) bool {
        return g.peer.pending and g.peer.expires <= now;
    }
};

pub const Data = struct {
    version: u8 = 1,
    node_id: Str = "",
    system: Settings = .{},
    embedded: Settings = .{},
    lan: Settings = .{ .port = wire.lan_port },
    hostname: Str = "kephal",
    direct: bool = true,
    grants: []const Grant = &.{},

    pub fn mode(d: Data, kind: wire.Mode) Settings {
        return switch (kind) {
            .system => d.system,
            .embedded => d.embedded,
            .lan => d.lan,
        };
    }
    pub fn byId(d: Data, id: Str) ?Grant {
        for (d.grants) |g| if (eq(g.peer.peer_id, id)) return g;
        return null;
    }
    pub fn byDevice(d: Data, kind: wire.Mode, device: Str, outgoing: bool, now: i64) ?Grant {
        for (d.grants) |g| if (g.peer.mode == kind and g.peer.outgoing == outgoing and eq(g.peer.device_id, device) and !g.expired(now)) return g;
        return null;
    }
    pub fn change(d: Data, a: A, id: Str, replacement: ?Grant, now: i64) !Data {
        var out = d;
        var list: std.ArrayList(Grant) = .empty;
        for (d.grants) |g| {
            if (eq(g.peer.peer_id, id) or g.expired(now)) continue;
            if (replacement) |r| if (r.peer.mode == g.peer.mode and r.peer.outgoing == g.peer.outgoing and eq(r.peer.device_id, g.peer.device_id)) return error.AlreadyPaired;
            try list.append(a, g);
        }
        if (replacement) |r| try list.append(a, r);
        if (list.items.len > limit) return error.TooManyPeers;
        out.grants = list.items;
        return out;
    }
};

pub const Token = struct {
    peer_id: Str,
    host: Str,
    device: Str,
    target: Str,
    port: u16,
    expires: i64,
    key: Str,
    thread_id: Str = "",
    control: bool = false,
    approve: bool = false,

    pub fn encode(t: Token, a: A) !Str {
        const json = try std.json.Stringify.valueAlloc(a, t, .{});
        const enc = std.base64.url_safe_no_pad.Encoder;
        const buf = try a.alloc(u8, prefix.len + enc.calcSize(json.len));
        @memcpy(buf[0..prefix.len], prefix);
        _ = enc.encode(buf[prefix.len..], json);
        return buf;
    }
    pub fn decode(a: A, code: Str, now: i64) !Token {
        const in = std.mem.trim(u8, code, " \r\n\t");
        if (!std.mem.startsWith(u8, in, prefix) or in.len > 4096) return error.InvalidInvitation;
        const src = in[prefix.len..];
        const dec = std.base64.url_safe_no_pad.Decoder;
        const json = try a.alloc(u8, dec.calcSizeForSlice(src) catch return error.InvalidInvitation);
        dec.decode(json, src) catch return error.InvalidInvitation;
        const t = std.json.parseFromSliceLeaky(Token, a, json, .{}) catch return error.InvalidInvitation;
        if (t.expires <= now) return error.InvitationExpired;
        if (t.expires > now + 900 or !appId(t.peer_id) or !appId(t.host) or
            !deviceId(t.device) or !deviceId(t.target) or eq(t.device, t.target) or t.port == 0 or
            t.key.len != 64 or t.thread_id.len > 240) return error.InvalidInvitation;
        return t;
    }
};

pub fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub fn appId(s: Str) bool {
    return s.len == 32 and for (s) |c| {
        if (!std.ascii.isHex(c)) break false;
    } else true;
}
pub fn deviceId(s: Str) bool {
    if (s.len == 0 or s.len > 200) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}
pub fn randomHex(a: A, io: Io, comptime n: usize) !Str {
    var bytes: [n]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    try io.randomSecure(&bytes);
    return a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

const Cached = struct {
    parsed: std.json.Parsed(Data),
    bytes: []u8,

    fn deinit(c: Cached, a: A) void {
        c.parsed.deinit();
        std.crypto.secureZero(u8, c.bytes);
        a.free(c.bytes);
    }
};

a: A,
io: Io,
dir: Io.Dir,
cached: ?Cached = null,
data: Data = .{},

pub fn init(a: A, io: Io, data_dir: Str) !Vault {
    const root = try Io.Dir.cwd().openDir(io, data_dir, .{});
    defer root.close(io);
    const dir = try root.createDirPathOpen(io, "tailnet", .{
        .permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700),
        .open_options = .{ .follow_symlinks = false },
    });
    errdefer dir.close(io);
    var v = Vault{ .a = a, .io = io, .dir = dir };
    const file = dir.openFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return v,
        else => return err,
    };
    defer file.close(io);
    const size = try file.length(io);
    if (size == 0 or size > max_file) return error.InvalidTailnetState;
    const bytes = try a.alloc(u8, @intCast(size));
    errdefer a.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != size) return error.InvalidTailnetState;
    v.cached = try v.decode(bytes);
    v.data = v.cached.?.parsed.value;
    return v;
}

pub fn deinit(v: *Vault) void {
    if (v.cached) |c| c.deinit(v.a);
    v.dir.close(v.io);
}

fn decode(v: *Vault, bytes: []u8) !Cached {
    const parsed = try std.json.parseFromSlice(Data, v.a, bytes, .{});
    errdefer parsed.deinit();
    const d = parsed.value;
    if (d.version != 1 or !appId(d.node_id) or d.grants.len > limit or d.system.port == 0 or d.embedded.port == 0 or d.lan.port == 0 or
        !@import("tailnet").Control.validHostname(d.hostname)) return error.InvalidTailnetState;
    for (d.grants, 0..) |g, i| {
        if (!appId(g.peer.peer_id) or !deviceId(g.local_id) or !deviceId(g.peer.device_id) or
            (!g.peer.pending and !appId(g.peer.node_id)) or g.port == 0 or g.peer.thread_id.len > 240 or
            eq(g.local_id, g.peer.device_id)) return error.InvalidTailnetState;
        _ = try g.secret();
        for (d.grants[0..i]) |prev| {
            if (eq(prev.peer.peer_id, g.peer.peer_id) or
                (prev.peer.mode == g.peer.mode and prev.peer.outgoing == g.peer.outgoing and eq(prev.peer.device_id, g.peer.device_id))) return error.InvalidTailnetState;
        }
    }
    return .{ .parsed = parsed, .bytes = bytes };
}

/// Build and validate the new cache before replacing the file. Any failure
/// leaves the previous cache and previous disk state intact.
pub fn save(v: *Vault, data: Data) !void {
    const bytes = try std.json.Stringify.valueAlloc(v.a, data, .{});
    errdefer {
        std.crypto.secureZero(u8, bytes);
        v.a.free(bytes);
    }
    if (bytes.len > max_file) return error.TooManyPeers;
    const next = try v.decode(bytes);
    errdefer next.parsed.deinit();
    var f = try v.dir.createFileAtomic(v.io, file_name, .{
        .replace = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer f.deinit(v.io);
    try f.file.writeStreamingAll(v.io, bytes);
    try f.file.sync(v.io);
    try f.replace(v.io);
    if (v.cached) |old| old.deinit(v.a);
    v.cached = next;
    v.data = next.parsed.value;
}

test "tailnet invitation is scoped to a device and expires" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const token = Token{ .peer_id = try randomHex(a, std.testing.io, 16), .host = try randomHex(a, std.testing.io, 16), .key = try randomHex(a, std.testing.io, 32), .device = "host", .target = "viewer", .expires = 150, .port = 48172 };
    const text = try token.encode(a);
    try std.testing.expectEqualStrings("viewer", (try Token.decode(a, text, 100)).target);
    try std.testing.expectError(error.InvitationExpired, Token.decode(a, text, 151));
    try std.testing.expectError(error.InvalidInvitation, Token.decode(a, "not an invitation", 100));
}
