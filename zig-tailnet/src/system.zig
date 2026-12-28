//! Read-only access to an already running tailscaled. Never starts, logs
//! in, changes routes, runs "up" or asks for the daemon's private keys.
const std = @import("std");
const builtin = @import("builtin");
const Channel = @import("control/channel.zig");
const Map = @import("control/netmap.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

const Machine = struct {
    ID: Str = "",
    NodeID: u64 = 0,
    PublicKey: Str = "",
    HostName: Str = "",
    DNSName: Str = "",
    KeyExpiry: ?Str = null,
    TailscaleIPs: ?[]const Str = null,
    Online: ?bool = null,
    Expired: bool = false,

    fn peer(m: Machine, fallback: Str) !Map.Peer {
        if (m.ID.len == 0) return error.UnidentifiedPeer;
        const key = try Channel.parseKey(if (m.PublicKey.len != 0) m.PublicKey else fallback, "nodekey:");
        if (fallback.len != 0 and m.PublicKey.len != 0 and !std.mem.eql(u8, fallback, m.PublicKey)) return error.MismatchedPeer;
        var p = Map.Peer{
            .id = if (m.NodeID != 0) m.NodeID else std.hash.Wyhash.hash(0, m.ID),
            .stable_id = try .from(m.ID),
            .name = try .from(if (m.DNSName.len == 0) m.HostName else std.mem.trimEnd(u8, m.DNSName, ".")),
            .expires = Map.expiry(m.KeyExpiry orelse ""),
            .online = m.Online,
            .blocked = m.Expired,
            .key = key,
        };
        for (m.TailscaleIPs orelse &.{}) |s| p.addIP(s);
        return p;
    }
};

pub fn parse(a: Allocator, bytes: Str) !Map {
    const Status = struct {
        BackendState: Str,
        CurrentTailnet: ?struct { Name: Str = "", MagicDNSSuffix: Str = "" } = null,
        Self: ?Machine = null,
        Peer: ?std.json.ArrayHashMap(Machine) = null,
    };
    const res = try std.json.parseFromSlice(Status, a, bytes, .{ .ignore_unknown_fields = true });
    defer res.deinit();
    const st = res.value;
    if (!std.mem.eql(u8, st.BackendState, "Running")) return error.SystemNotRunning;
    const me = st.Self orelse return error.NoSelf;
    const network = st.CurrentTailnet orelse return error.NoTailnet;
    var map: Map = .{ .local = try me.peer(""), .domain = try .from(if (network.MagicDNSSuffix.len > 0) network.MagicDNSSuffix else network.Name) };
    errdefer map.deinit(a);
    if (st.Peer) |peers| {
        var it = peers.map.iterator();
        while (it.next()) |entry| {
            const peer = try entry.value_ptr.peer(entry.key_ptr.*);
            if (map.peers.contains(peer.id)) return error.DuplicatePeer;
            try map.peers.put(a, peer.id, peer);
        }
    }
    return map;
}

const locations: []const Str = switch (builtin.os.tag) {
    .windows => &.{ "C:\\Program Files\\Tailscale\\tailscale.exe", "C:\\Program Files (x86)\\Tailscale\\tailscale.exe" },
    .macos => &.{ "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/usr/bin/tailscale" },
    else => &.{ "/usr/bin/tailscale", "/usr/local/bin/tailscale", "/run/current-system/sw/bin/tailscale", "/snap/bin/tailscale" },
};

fn probeEnvironment(a: Allocator) !?std.process.Environ.Map {
    if (builtin.os.tag != .macos) return null;
    // The app bundle doubles as the CLI. Without a terminal it can launch
    // the GUI and return a successful exit code with plain text on stdout.
    const parent: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var env = try parent.createMap(a);
    errdefer env.deinit();
    try env.put("TAILSCALE_BE_CLI", "1");
    return env;
}

pub fn probe(a: Allocator, io: std.Io) !Map {
    var env = try probeEnvironment(a);
    defer if (env) |*e| e.deinit();
    for (locations) |exe| {
        const res = std.process.run(a, io, .{
            .argv = &.{ exe, "status", "--json" },
            .environ_map = if (env) |*e| e else null,
            .stdout_limit = .limited(16 << 20),
            .stderr_limit = .limited(64 << 10),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(6), .clock = .awake } },
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer a.free(res.stdout);
        defer a.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) return error.SystemNotRunning;
        return parse(a, res.stdout);
    }
    return error.SystemNotInstalled;
}

test "system status selects CLI mode even when launched from the macOS desktop" {
    var env = try probeEnvironment(std.testing.allocator);
    defer if (env) |*e| e.deinit();
    if (builtin.os.tag == .macos) {
        try std.testing.expectEqualStrings("1", env.?.get("TAILSCALE_BE_CLI").?);
    } else {
        try std.testing.expect(env == null);
    }
}

test "system adapter requires running state and stable identities" {
    const t = std.testing;
    try t.expectError(error.SystemNotRunning, parse(t.allocator, "{\"BackendState\":\"NeedsLogin\"}"));
    const key1 = "nodekey:".* ++ std.fmt.bytesToHex(@as([32]u8, @splat(1)), .lower);
    const key2 = "nodekey:".* ++ std.fmt.bytesToHex(@as([32]u8, @splat(2)), .lower);
    const data = "{\"BackendState\":\"Running\",\"Self\":{\"ID\":\"abc\",\"PublicKey\":\"" ++ key1 ++ "\",\"TailscaleIPs\":[\"100.65.0.1\"]},\"CurrentTailnet\":{\"MagicDNSSuffix\":\"team.ts.net\"},\"Peer\":{\"" ++ key2 ++ "\":{\"ID\":\"xyz\",\"DNSName\":\"phone.\",\"TailscaleIPs\":[\"100.65.0.2\"],\"KeyExpiry\":\"1970-01-01T00:00:01Z\"}}}";
    var map = try parse(t.allocator, data);
    defer map.deinit(t.allocator);
    try t.expectEqualStrings("team.ts.net", map.domain.slice());
    const peer = map.byIp(try .parse("100.65.0.2")).?;
    try t.expectEqualStrings("xyz", peer.stable_id.slice());
    try t.expect(!peer.usable(2));
}
