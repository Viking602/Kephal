//! Fetch Markdown image bytes on the decoder worker. Pin each TLS connection
//! to the public address returned by the validated lookup, including redirects.
const std = @import("std");
const Io = std.Io;
const Host = Io.net.HostName;
const Ip = Io.net.IpAddress;
const max_bytes = 8 << 20;

fn publicAddress(address: Ip) bool {
    return switch (address) {
        .ip4 => |ip| blk: {
            const v = ip.bytes;
            break :blk v[0] != 0 and v[0] != 10 and v[0] != 127 and v[0] < 224 and
                !(v[0] == 100 and v[1] >= 64 and v[1] <= 127) and
                !(v[0] == 169 and v[1] == 254) and !(v[0] == 172 and v[1] >= 16 and v[1] <= 31) and
                !(v[0] == 192 and (v[1] == 168 or (v[1] == 0 and v[2] == 0)));
        },
        .ip6 => |ip| if (Io.net.Ip4Address.fromIp6(ip)) |v4| publicAddress(.{ .ip4 = v4 }) else ip.bytes[0] & 0xe0 == 0x20,
    };
}

fn resolvePublic(host: Host, io: Io) !Ip {
    var buffer: [32]Host.LookupResult = undefined;
    var queue: Io.Queue(Host.LookupResult) = .init(&buffer);
    try host.lookup(io, &queue, .{ .port = 443 });
    var first: ?Ip = null;
    while (queue.getOne(io)) |item| switch (item) {
        .address => |addr| {
            if (!publicAddress(addr)) return error.PrivateAddress;
            if (first == null) first = addr;
        },
        .canonical_name => {},
    } else |err| if (err != error.Closed) return err;
    return first orelse error.UnknownHostName;
}

fn download(a: std.mem.Allocator, io: Io, path: []const u8) anyerror![]u8 {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    client.now = Io.Clock.real.now(io);
    try client.ca_bundle.rescan(a, io, client.now.?);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var uri = try std.Uri.parse(path);
    for (0..6) |_| {
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or (uri.port orelse 443) != 443 or uri.user != null or uri.password != null) return error.InvalidImageUrl;
        var host_buf: [Host.max_len]u8 = undefined;
        const host = try Host.fromUri(uri, &host_buf);
        const name = std.mem.trimEnd(u8, host.bytes, ".");
        if (std.ascii.eqlIgnoreCase(name, "localhost") or std.ascii.endsWithIgnoreCase(name, ".localhost") or std.ascii.endsWithIgnoreCase(name, ".internal") or std.ascii.endsWithIgnoreCase(name, ".local")) return error.PrivateAddress;
        const address = try resolvePublic(host, io);
        var buf: [80]u8 = undefined;
        const endpoint = try std.fmt.bufPrint(&buf, "{f}", .{address});
        const ip = std.mem.trim(u8, endpoint[0..std.mem.lastIndexOfScalar(u8, endpoint, ':').?], "[]");
        const conn = try client.connectTcpOptions(.{ .host = .{ .bytes = ip }, .proxied_host = host, .port = 443, .protocol = .tls });
        var req = try client.request(.GET, uri, .{ .connection = conn, .keep_alive = false, .redirect_behavior = .unhandled, .headers = .{ .accept_encoding = .{ .override = "identity" } } });
        defer req.deinit();
        try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        const status = @backingInt(response.head.status);
        if (status >= 300 and status < 400) {
            const location = response.head.location orelse return error.MissingLocation;
            if (location.len > 8192) return error.InvalidImageUrl;
            var aux = try arena.allocator().alloc(u8, location.len + 16384);
            @memcpy(aux[0..location.len], location);
            uri = try uri.resolveInPlace(location.len, &aux);
            continue;
        }
        if (status < 200 or status >= 300 or (response.head.content_length orelse 0) > max_bytes) return error.InvalidImage;
        var transfer: [4096]u8 = undefined;
        return response.reader(&transfer).allocRemaining(a, .limited(max_bytes));
    }
    return error.TooManyRedirects;
}

pub fn fetch(a: std.mem.Allocator, io: Io, url: []const u8) ![]u8 {
    const Result = union(enum) { data: anyerror![]u8, deadline: Io.Cancelable!void };
    var results: [2]Result = undefined;
    var sel = Io.Select(Result).init(io, &results);
    defer while (sel.cancel()) |res| {
        if (res == .data) if (res.data) |bytes| a.free(bytes) else |_| {};
    };
    try sel.concurrent(.deadline, Io.sleep, .{ io, .fromSeconds(10), .awake });
    try sel.concurrent(.data, download, .{ a, io, url });
    return switch (try sel.await()) {
        .data => |data| data,
        .deadline => error.Timeout,
    };
}

test "remote Markdown images require public resolved addresses" {
    for ([_][]const u8{ "127.0.0.1", "172.31.5.2", "169.254.169.254", "[::ffff:192.168.1.1]", "[::1]", "[fc00::1]" }) |ip|
        try std.testing.expect(!publicAddress(try Ip.parseLiteral(ip)));
    try std.testing.expect(publicAddress(try Ip.parseLiteral("8.8.8.8")));
}
