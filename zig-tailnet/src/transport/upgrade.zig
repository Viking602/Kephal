//! HTTP/1.1 upgrade for the control channel and DERP. Hosts for both are
//! authenticated using the normal system trust store. Never follow redirects.
const std = @import("std");
const builtin = @import("builtin");
const Client = @import("shared").HttpClient;
const Str = []const u8;

pub fn validateOrigin(base: Str) !std.Uri {
    if (base.len == 0 or base.len > 512 or std.mem.indexOfAny(u8, base, " \r\n\t@?#\\%") != null)
        return error.InvalidOrigin;
    const uri = try Client.parseUrl(base);
    if (uri.host == null or !uri.path.isEmpty()) return error.InvalidOrigin;
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const route = try Client.Route.init(uri, &buf, null, "");
    if (!route.tls and !(builtin.is_test and std.mem.eql(u8, route.host.bytes, "127.0.0.1"))) return error.HttpsRequired;
    return uri;
}

pub fn open(client: *Client, base: Str, handshake: ?Str) !*Client.Connection {
    const uri = try validateOrigin(base);
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const route = try Client.Route.init(uri, &buf, null, "");
    const c = try client.connect(route, null, .http1);
    errdefer c.close(client);
    const w = c.output();
    const protocol = if (handshake != null) "tailscale-control-protocol" else "DERP";
    const line = if (handshake != null) "POST /ts2021" else "GET /derp";
    try w.print("{s} HTTP/1.1\r\nHost: {f}\r\nConnection: Upgrade\r\nUpgrade: {s}\r\n", .{ line, uri.fmt(.{ .authority = true }), protocol });
    if (handshake) |init| {
        var b64: [136]u8 = undefined;
        try w.print("Content-Length: 0\r\nX-Tailscale-Handshake: {s}\r\n", .{std.base64.standard.Encoder.encode(&b64, init)});
    }
    try w.writeAll("\r\n");
    try c.flush();
    var r = c.reader();
    const raw = try r.receiveHead();
    const head = try std.http.Client.Response.Head.parse(raw);
    if (head.status != .switching_protocols) return error.UpgradeDenied;
    var lines = std.mem.splitSequence(u8, raw, "\r\n");
    while (lines.next()) |line_in| {
        const i = std.mem.indexOfScalar(u8, line_in, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line_in[0..i], "Upgrade") and
            std.ascii.eqlIgnoreCase(std.mem.trim(u8, line_in[i + 1 ..], " \t"), protocol)) return c;
    }
    return error.BadUpgrade;
}
