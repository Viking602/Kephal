//! SOCKS5 client (RFC 1928, RFC 1929) shared by HTTP and WebSocket.
//! socks5 resolves locally, socks5h delegates resolution to the proxy.
const std = @import("std");
const net = std.Io.net;

pub const Kind = enum { socks5, socks5h };

/// The SOCKS kind of a proxy URL scheme, or null for other schemes.
pub fn kindOf(scheme: []const u8) ?Kind {
    if (std.ascii.eqlIgnoreCase(scheme, "socks5")) return .socks5;
    if (std.ascii.eqlIgnoreCase(scheme, "socks5h")) return .socks5h;
    return null;
}

/// The default port of a SOCKS proxy.
pub const default_port: u16 = 1080;

pub const Target = union(enum) {
    /// Address type 3: the proxy resolves the name.
    name: []const u8,
    /// Address type 1 or 4.
    ip: net.IpAddress,
};

pub const Credentials = struct {
    user: []const u8 = "",
    pass: []const u8 = "",
};

pub const Error = error{
    /// The proxy did not answer as a SOCKS5 server, refused the CONNECT, or the connection failed.
    ProxyConnectFailed,
    /// The proxy needs credentials, or rejected the credentials.
    ProxyAuthFailed,
    /// A host name or a credential is longer than 255 bytes.
    InvalidUrl,
};

/// Runs the greeting, the optional authentication and the CONNECT request.
/// After a successful return the stream is a raw tunnel to the target.
pub fn handshake(r: *std.Io.Reader, w: *std.Io.Writer, target: Target, port: u16, cred: Credentials) Error!void {
    if (cred.user.len > 255 or cred.pass.len > 255) return error.InvalidUrl;
    const use_auth = cred.user.len > 0;
    // Greeting: version 5, then the offered methods (0 = none, 2 = username/password).
    const greeting: []const u8 = if (use_auth) &.{ 5, 2, 0, 2 } else &.{ 5, 1, 0 };
    w.writeAll(greeting) catch return error.ProxyConnectFailed;
    w.flush() catch return error.ProxyConnectFailed;
    const sel = r.takeArray(2) catch return error.ProxyConnectFailed;
    if (sel[0] != 5) return error.ProxyConnectFailed;
    switch (sel[1]) {
        0 => {},
        2 => {
            if (!use_auth) return error.ProxyAuthFailed;
            writeAuth(w, cred) catch return error.ProxyConnectFailed;
            const ar = r.takeArray(2) catch return error.ProxyConnectFailed;
            if (ar[1] != 0) return error.ProxyAuthFailed;
        },
        0xFF => return error.ProxyAuthFailed,
        else => return error.ProxyConnectFailed,
    }
    switch (target) {
        .name => |n| if (n.len == 0 or n.len > 255) return error.InvalidUrl,
        .ip => {},
    }
    writeConnect(w, target, port) catch return error.ProxyConnectFailed;
    const head = r.takeArray(4) catch return error.ProxyConnectFailed;
    if (head[0] != 5 or head[1] != 0) return error.ProxyConnectFailed;
    // Skip the bound address and port.
    const addr_len: usize = switch (head[3]) {
        1 => 4,
        4 => 16,
        3 => r.takeByte() catch return error.ProxyConnectFailed,
        else => return error.ProxyConnectFailed,
    };
    r.discardAll(addr_len + 2) catch return error.ProxyConnectFailed;
}

fn writeAuth(w: *std.Io.Writer, cred: Credentials) std.Io.Writer.Error!void {
    try w.writeAll(&.{ 1, @intCast(cred.user.len) });
    try w.writeAll(cred.user);
    try w.writeByte(@intCast(cred.pass.len));
    try w.writeAll(cred.pass);
    try w.flush();
}

fn writeConnect(w: *std.Io.Writer, target: Target, port: u16) std.Io.Writer.Error!void {
    try w.writeAll(&.{ 5, 1, 0 });
    switch (target) {
        .name => |n| {
            try w.writeAll(&.{ 3, @intCast(n.len) });
            try w.writeAll(n);
        },
        .ip => |ip| switch (ip) {
            .ip4 => |a4| {
                try w.writeByte(1);
                try w.writeAll(&a4.bytes);
            },
            .ip6 => |a6| {
                try w.writeByte(4);
                try w.writeAll(&a6.bytes);
            },
        },
    }
    try w.writeAll(&.{ @intCast(port >> 8), @intCast(port & 0xff) });
    try w.flush();
}

pub fn resolve(io: std.Io, host: net.HostName, port: u16) !net.IpAddress {
    if (net.IpAddress.parse(host.bytes, port)) |ip| return ip else |_| {}
    // Drain asynchronously even for hosts with more than one queue of addresses.
    var results: [16]net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(net.HostName.LookupResult) = .init(&results);
    var lookup = try io.concurrent(net.HostName.lookup, .{ host, io, &queue, .{ .port = port } });
    defer lookup.cancel(io) catch {};
    while (queue.getOne(io)) |result| switch (result) {
        .address => |ip| return ip,
        .canonical_name => {},
    } else |err| switch (err) {
        error.Closed => return error.UnknownHostName,
        else => return err,
    }
}

pub fn resolveFirst(io: std.Io, host: []const u8) !net.IpAddress {
    const bare = if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    if (net.IpAddress.parse(bare, 0)) |ip| return ip else |_| {}
    return resolve(io, net.HostName.init(bare) catch return error.InvalidUrl, 0);
}
