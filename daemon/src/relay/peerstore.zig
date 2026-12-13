//! File peer store of Go `relay.FilePeerStore` (peerstore.go): the Host tunnel identity and
//! the authorized peers in one JSON file (mode 0600), written through a temp file and a rename.
//! The format is the Go hostStateFile, which the daemon RelayManager also reads (relay/host.json).
const std = @import("std");
const builtin = @import("builtin");
const relay = @import("relay.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn dupe(a: Allocator, s: []const u8) ![]u8 {
    return if (s.len > 0) a.dupe(u8, s) else &.{};
}

/// Deep copy of an AuthorizedPeer.
pub fn clonePeer(a: Allocator, p: relay.AuthorizedPeer) !relay.AuthorizedPeer {
    var out: relay.AuthorizedPeer = .{};
    errdefer out.deinit(a);
    out.peer_id = try dupe(a, p.peer_id);
    out.peer_secret = try dupe(a, p.peer_secret);
    out.label = try dupe(a, p.label);
    out.mode = try dupe(a, p.mode);
    out.created_at = try dupe(a, p.created_at);
    out.last_seen_at = try dupe(a, p.last_seen_at);
    return out;
}

/// Case-insensitive object lookup, like Go encoding/json field matching.
pub fn getCi(obj: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    if (obj.get(key)) |v| return v;
    var it = obj.iterator();
    while (it.next()) |e| if (std.ascii.eqlIgnoreCase(e.key_ptr.*, key)) return e.value_ptr.*;
    return null;
}

pub fn strCi(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = getCi(obj, key) orelse return "";
    return if (v == .string) v.string else "";
}

fn intCi(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = getCi(obj, key) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 9.0e18) @intFromFloat(f) else 0,
        else => 0,
    };
}

/// Parses a Go hostStateFile. The caller owns the result.
pub fn parseStateAlloc(a: Allocator, raw: []const u8) !relay.HostStateFile {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidPeerStore;
    const root = parsed.value.object;
    var st: relay.HostStateFile = .{};
    errdefer st.deinit(a);
    st.version = intCi(root, "version");
    if (st.version == 0) st.version = 1;
    if (getCi(root, "identity")) |iv| if (iv == .object) {
        var ident: relay.HostTunnelIdentity = .{};
        errdefer ident.deinit(a);
        ident.version = intCi(iv.object, "version");
        ident.host_tunnel_secret = try dupe(a, strCi(iv.object, "hostTunnelSecret"));
        ident.routing_token = try dupe(a, strCi(iv.object, "routingToken"));
        ident.token_hash = try dupe(a, strCi(iv.object, "tokenHash"));
        ident.host_fingerprint = try dupe(a, strCi(iv.object, "hostFingerprint"));
        st.identity = ident;
    };
    if (getCi(root, "peers")) |pv| if (pv == .array) {
        for (pv.array.items) |item| {
            if (item != .object) continue;
            var p = try clonePeer(a, .{
                .peer_id = @constCast(strCi(item.object, "peerId")),
                .peer_secret = @constCast(strCi(item.object, "peerSecret")),
                .label = @constCast(strCi(item.object, "label")),
                .mode = @constCast(strCi(item.object, "mode")),
                .created_at = @constCast(strCi(item.object, "createdAt")),
                .last_seen_at = @constCast(strCi(item.object, "lastSeenAt")),
            });
            st.peers.append(a, p) catch |e| {
                p.deinit(a);
                return e;
            };
        }
    };
    return st;
}

fn field(js: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try js.objectField(name);
    try js.write(value);
}

/// Writes a hostStateFile like Go json.Encoder with SetIndent("", "  ") (newline at the end).
pub fn formatStateAlloc(a: Allocator, st: relay.HostStateFile) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try js.beginObject();
    try field(&js, "version", st.version);
    try js.objectField("identity");
    if (st.identity) |id| {
        try js.beginObject();
        try field(&js, "version", id.version);
        try field(&js, "hostTunnelSecret", id.host_tunnel_secret);
        try field(&js, "routingToken", id.routing_token);
        try field(&js, "tokenHash", id.token_hash);
        try field(&js, "hostFingerprint", id.host_fingerprint);
        try js.endObject();
    } else try js.write(null);
    try js.objectField("peers");
    try js.beginArray();
    for (st.peers.items) |p| {
        try js.beginObject();
        try field(&js, "peerId", p.peer_id);
        try field(&js, "peerSecret", p.peer_secret);
        if (p.label.len > 0) try field(&js, "label", p.label);
        try field(&js, "mode", p.mode);
        try field(&js, "createdAt", p.created_at);
        if (p.last_seen_at.len > 0) try field(&js, "lastSeenAt", p.last_seen_at);
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
    try out.writer.writeAll("\n");
    return out.toOwnedSlice();
}

/// Writes body to path with mode 0600 through a temp file in the same directory and a rename.
pub fn writePrivateFileAtomic(a: Allocator, path: []const u8, body: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io(), dir);
    var rnd: [6]u8 = undefined;
    relay.randomFill(&rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    const tmp = try std.fmt.allocPrint(a, "{s}.relay-host-{s}.tmp", .{ path, &hex });
    defer a.free(tmp);
    {
        const f = try cwd.createFile(io(), tmp, .{
            .truncate = true,
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer f.close(io());
        var w = f.writerStreaming(io(), &.{});
        w.interface.writeAll(body) catch |e| {
            cwd.deleteFile(io(), tmp) catch {};
            return e;
        };
    }
    std.Io.Dir.rename(cwd, tmp, cwd, path, io()) catch |e| {
        cwd.deleteFile(io(), tmp) catch {};
        return e;
    };
}

/// Thread-safe file peer store. Loads the file on first use; a missing file is an empty store.
pub const FilePeerStore = struct {
    a: Allocator,
    path: []u8,
    mu: std.Io.Mutex = .init,
    loaded: bool = false,
    state: relay.HostStateFile = .{},

    pub fn init(a: Allocator, path: []const u8) !FilePeerStore {
        return .{ .a = a, .path = try a.dupe(u8, path) };
    }

    pub fn deinit(self: *FilePeerStore) void {
        self.state.deinit(self.a);
        self.a.free(self.path);
    }

    fn ensureLoadedLocked(self: *FilePeerStore) !void {
        if (self.loaded) return;
        const raw = std.Io.Dir.cwd().readFileAlloc(io(), self.path, self.a, .limited(16 << 20)) catch |e| switch (e) {
            error.FileNotFound => {
                self.state.deinit(self.a);
                self.state = .{ .version = 1 };
                self.loaded = true;
                return;
            },
            else => return e,
        };
        defer self.a.free(raw);
        const st = try parseStateAlloc(self.a, raw);
        self.state.deinit(self.a);
        self.state = st;
        self.loaded = true;
    }

    fn persistLocked(self: *FilePeerStore) !void {
        const body = try formatStateAlloc(self.a, self.state);
        defer self.a.free(body);
        try writePrivateFileAtomic(self.a, self.path, body);
    }

    /// The stored identity (copy owned by the caller), or null.
    pub fn getIdentity(self: *FilePeerStore, a: Allocator) !?relay.HostTunnelIdentity {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        try self.ensureLoadedLocked();
        const id = self.state.identity orelse return null;
        return try id.clone(a);
    }

    pub fn saveIdentity(self: *FilePeerStore, identity: relay.HostTunnelIdentity) !void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        try self.ensureLoadedLocked();
        const copy = try identity.clone(self.a);
        if (self.state.identity) |*old| old.deinit(self.a);
        self.state.identity = copy;
        try self.persistLocked();
    }

    /// A copy of the peer owned by the caller, or null.
    pub fn getPeer(self: *FilePeerStore, a: Allocator, peer_id: []const u8) !?relay.AuthorizedPeer {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        try self.ensureLoadedLocked();
        for (self.state.peers.items) |p| {
            if (std.mem.eql(u8, p.peer_id, peer_id)) return try clonePeer(a, p);
        }
        return null;
    }

    /// Adds the peer or replaces the peer with the same peerId (copied).
    pub fn savePeer(self: *FilePeerStore, peer: relay.AuthorizedPeer) !void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        try self.ensureLoadedLocked();
        var copy = try clonePeer(self.a, peer);
        for (self.state.peers.items) |*p| {
            if (std.mem.eql(u8, p.peer_id, peer.peer_id)) {
                p.deinit(self.a);
                p.* = copy;
                return self.persistLocked();
            }
        }
        self.state.peers.append(self.a, copy) catch |e| {
            copy.deinit(self.a);
            return e;
        };
        try self.persistLocked();
    }

    /// Removes the peer. Returns false when no peer has that ID.
    pub fn deletePeer(self: *FilePeerStore, peer_id: []const u8) !bool {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        try self.ensureLoadedLocked();
        for (self.state.peers.items, 0..) |p, i| {
            if (std.mem.eql(u8, p.peer_id, peer_id)) {
                var removed = self.state.peers.orderedRemove(i);
                removed.deinit(self.a);
                try self.persistLocked();
                return true;
            }
        }
        return false;
    }

    /// Number of stored peers.
    pub fn peerCount(self: *FilePeerStore) !usize {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        try self.ensureLoadedLocked();
        return self.state.peers.items.len;
    }
};

test "file peer store: Go JSON shape, round trip, replace and delete" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "relay", "host.json" });
    defer a.free(path);

    var store = try FilePeerStore.init(a, path);
    defer store.deinit();
    try std.testing.expect((try store.getIdentity(a)) == null);
    var ident = try relay.generateHostTunnelIdentityAlloc(a);
    defer ident.deinit(a);
    try store.saveIdentity(ident);
    try store.savePeer(.{ .peer_id = @constCast("p_1"), .peer_secret = @constCast("s1"), .label = @constCast("Laptop"), .mode = @constCast("paired"), .created_at = @constCast("2026-01-01T00:00:00Z") });
    try store.savePeer(.{ .peer_id = @constCast("p_2"), .peer_secret = @constCast("s2"), .mode = @constCast("paired"), .created_at = @constCast("2026-01-02T00:00:00Z") });
    // Same ID replaces the peer.
    try store.savePeer(.{ .peer_id = @constCast("p_1"), .peer_secret = @constCast("s1b"), .label = @constCast("Laptop"), .mode = @constCast("paired"), .created_at = @constCast("2026-01-01T00:00:00Z"), .last_seen_at = @constCast("2026-01-03T00:00:00Z") });

    const raw = try std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(1 << 20));
    defer a.free(raw);
    try std.testing.expect(std.mem.startsWith(u8, raw, "{\n  \"version\": 1,\n  \"identity\": {\n    \"version\": 1,\n    \"hostTunnelSecret\": "));
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"peerSecret\": \"s1b\",\n      \"label\": \"Laptop\"") != null);
    // p_2 has no label and no lastSeenAt (omitempty).
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"peerSecret\": \"s2\",\n      \"mode\": \"paired\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, raw, "]\n}\n"));
    if (builtin.os.tag != .windows) {
        const st = try std.Io.Dir.cwd().statFile(io(), path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    }

    // A second store reads the same file.
    var again = try FilePeerStore.init(a, path);
    defer again.deinit();
    var got_id = (try again.getIdentity(a)).?;
    defer got_id.deinit(a);
    try std.testing.expectEqualStrings(ident.routing_token, got_id.routing_token);
    var p1 = (try again.getPeer(a, "p_1")).?;
    defer p1.deinit(a);
    try std.testing.expectEqualStrings("s1b", p1.peer_secret);
    try std.testing.expectEqualStrings("2026-01-03T00:00:00Z", p1.last_seen_at);
    try std.testing.expectEqual(@as(usize, 2), try again.peerCount());
    try std.testing.expect(try again.deletePeer("p_2"));
    try std.testing.expect(!try again.deletePeer("p_2"));
    try std.testing.expect((try again.getPeer(a, "p_2")) == null);

    // An empty identity is written as null.
    var empty: relay.HostStateFile = .{ .version = 1 };
    const body = try formatStateAlloc(a, empty);
    defer a.free(body);
    empty.deinit(a);
    try std.testing.expectEqualStrings("{\n  \"version\": 1,\n  \"identity\": null,\n  \"peers\": []\n}\n", body);
}
