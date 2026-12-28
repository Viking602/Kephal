//! Registration is interactive unless the caller explicitly supplies an auth
//! key. The key only appears in this request and is never part of node state.
const std = @import("std");
const shared = @import("shared");
const Channel = @import("channel.zig");
const Identity = @import("../identity.zig");
const Str = []const u8;
const Control = @This();
const Host = struct {
    Hostname: Str,
    OS: Str = switch (@import("builtin").os.tag) {
        .macos => "macOS",
        else => @tagName(@import("builtin").os.tag),
    },
    IPNVersion: Str = "kephal-zig/0.1",
    Package: Str = "kephal",
    Userspace: bool = true,
    NetInfo: struct { PreferredDERP: u16 = 0 } = .{},
};

client: *shared.HttpClient,
origin: Str,
server: [32]u8,
id: *const Identity,
hostname: Str,

pub fn init(http: *shared.HttpClient, origin: Str, hostname: Str, id: *const Identity) !Control {
    if (!validHostname(hostname)) return error.BadHostname;
    return .{ .client = http, .origin = origin, .server = try Channel.serverKey(http, origin), .id = id, .hostname = hostname };
}

pub fn validHostname(s: Str) bool {
    if (s.len == 0 or s.len > 63 or s[0] == '-' or s[s.len - 1] == '-') return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

pub const Registration = union(enum) {
    authorized,
    approval,
    login: []u8,

    pub fn deinit(res: Registration, a: std.mem.Allocator) void {
        if (res == .login) {
            std.crypto.secureZero(u8, res.login);
            a.free(res.login);
        }
    }
};

pub const Action = union(enum) {
    login,
    follow: Str,
    auth_key: Str,
    logout,
};

fn validLogin(origin: Str, url: Str) bool {
    if (url.len == 0 or url.len > 4096 or std.mem.indexOfAny(u8, url, " \t\r\n\\") != null) return false;
    if (std.mem.startsWith(u8, url, origin) and url.len > origin.len and url[origin.len] == '/') return true;
    return std.mem.eql(u8, origin, Channel.default_origin) and std.mem.startsWith(u8, url, "https://login.tailscale.com/");
}

pub fn register(self: *const Control, a: std.mem.Allocator, action: Action) !Registration {
    const Auth = struct { AuthKey: Str };
    const follow = if (action == .follow) action.follow else "";
    if (action == .follow and !validLogin(self.origin, follow)) return error.InvalidLoginURL;
    const now = try shared.time.rfc3339Alloc(a, std.Io.Clock.real.now(self.client.io).toSeconds());
    defer a.free(now);
    const body = try std.json.Stringify.valueAlloc(a, .{
        .Version = Channel.version,
        .NodeKey = &self.id.nodeText(),
        .Hostinfo = Host{ .Hostname = self.hostname },
        .Followup = follow,
        .Timestamp = now,
        .Auth = if (action == .auth_key) Auth{ .AuthKey = action.auth_key } else null,
        .Expiry = if (action == .logout) @as(?Str, "1970-01-01T00:02:03Z") else null,
    }, .{ .emit_null_optional_fields = false });
    defer {
        std.crypto.secureZero(u8, body);
        a.free(body);
    }
    const ch = try Channel.post(self.client, self.origin, self.id.machine, self.server, &self.id.nodeText(), "/machine/register", body);
    defer ch.close();
    const bytes = try ch.readAll(a, 256 << 10);
    defer {
        std.crypto.secureZero(u8, bytes);
        a.free(bytes);
    }
    const reply = try std.json.parseFromSlice(struct {
        Error: Str = "",
        NodeKeyExpired: bool = false,
        MachineAuthorized: bool = false,
        AuthURL: Str = "",
    }, a, bytes, .{ .ignore_unknown_fields = true });
    defer reply.deinit();
    if (reply.value.Error.len > 0) return error.RegistrationRejected;
    if (action == .logout) return .authorized;
    if (reply.value.NodeKeyExpired) return error.NodeExpired;
    if (reply.value.AuthURL.len > 0) {
        if (!validLogin(self.origin, reply.value.AuthURL)) return error.InvalidLoginURL;
        return .{ .login = try a.dupe(u8, reply.value.AuthURL) };
    }
    return if (reply.value.MachineAuthorized) .authorized else .approval;
}

pub const Poll = enum { initial, endpoints, stream };

/// Protocol versions >=68 ignore endpoint updates on a streaming poll.
pub fn poll(self: *const Control, a: std.mem.Allocator, kind: Poll, derp: u16, endpoints: []const Str) !*Channel {
    const body = try std.json.Stringify.valueAlloc(a, .{
        .Version = Channel.version,
        .NodeKey = &self.id.nodeText(),
        .DiscoKey = &self.id.discoText(),
        .Stream = kind == .stream,
        .KeepAlive = kind == .stream,
        .OmitPeers = kind == .endpoints,
        .Endpoints = if (kind != .stream) endpoints else &.{},
        .Hostinfo = Host{ .Hostname = self.hostname, .NetInfo = .{ .PreferredDERP = derp } },
    }, .{});
    defer a.free(body);
    return Channel.post(self.client, self.origin, self.id.machine, self.server, &self.id.nodeText(), "/machine/map", body);
}

test "only show login links from the configured origin or the official login host" {
    try std.testing.expect(validLogin(Channel.default_origin, "https://login.tailscale.com/a/abc"));
    try std.testing.expect(!validLogin(Channel.default_origin, "https://login.tailscale.com.attacker.test/a/"));
    try std.testing.expect(!validLogin(Channel.default_origin, "https://controlplane.tailscale.com@attacker.test/a/"));
    try std.testing.expect(!validLogin("https://other.example", "https://login.tailscale.com/a/abc"));
    try std.testing.expect(!validHostname("host\r\n"));
}
