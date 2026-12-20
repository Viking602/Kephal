//! HTTPS downloads for GUI workers. Every redirect goes through the caller's
//! host policy before the client can open or reuse a connection.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
pub const Client = @import("shared").HttpClient;

pub const Download = struct {
    bytes: []u8,
    final_url: []u8,

    pub fn deinit(self: Download, a: Allocator) void {
        a.free(self.bytes);
        a.free(self.final_url);
    }
};

pub const Options = struct {
    url: Str,
    max_bytes: usize,
    max_redirects: usize,
    resolve: *const fn (Io, Io.net.HostName) anyerror!?Io.net.IpAddress,
    user_agent: Str = "Kephal/1.0",
    html_head_only: bool = false,
};

const Reader = struct {
    a: Allocator,
    ar: Allocator,
    uri: std.Uri,
    redirect: bool = false,
    prefix: std.ArrayList(u8) = .empty,
    opts: Options,

    fn head(ctx: *anyopaque, h: Client.Head) !Client.BodyMode {
        const self: *Reader = @ptrCast(@alignCast(ctx));
        const status = @backingInt(h.status);
        if (status >= 300 and status < 400) {
            const location = h.location orelse return error.MissingLocation;
            self.uri = Client.redirectUri(self.ar, self.uri, location) catch |err| switch (err) {
                error.RedirectTooLong => return error.InvalidImageUrl,
                else => return err,
            };
            self.redirect = true;
            return .skip;
        }
        if (status < 200 or status >= 300 or status == 204) return error.InvalidImage;
        return if (self.opts.html_head_only) .stream else .buffer;
    }

    fn prefixChunk(ctx: *anyopaque, bytes: Str) !void {
        const self: *Reader = @ptrCast(@alignCast(ctx));
        try Client.appendPrefix(self.a, &self.prefix, self.opts.max_bytes, bytes, "</head>");
    }
};

pub fn download(client: *Client, a: Allocator, opts: Options) !Download {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var reader: Reader = .{ .a = a, .ar = ar, .uri = try std.Uri.parse(opts.url), .opts = opts };
    defer reader.prefix.deinit(a);
    for (0..opts.max_redirects + 1) |_| {
        reader.uri.fragment = null;
        const uri = reader.uri;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or (uri.port orelse 443) != 443 or
            uri.user != null or uri.password != null) return error.InvalidImageUrl;
        var buf: [Io.net.HostName.max_len]u8 = undefined;
        const host = try Io.net.HostName.fromUri(uri, &buf);
        const address = try opts.resolve(client.io, host);
        const url = try std.fmt.allocPrint(ar, "{f}", .{uri});
        reader.redirect = false;
        const bytes = read: {
            const response = try client.fetch(a, .{
                .url = url,
                .headers = &.{.{ .name = "User-Agent", .value = opts.user_agent }},
                .address = address,
                .max_body_bytes = if (opts.html_head_only) std.math.maxInt(usize) else opts.max_bytes,
                .receiver = .{
                    .nonblocking = true,
                    .ctx = &reader,
                    .on_head = Reader.head,
                    .on_chunk = if (opts.html_head_only) Reader.prefixChunk else null,
                },
            });
            if (reader.redirect) continue;
            break :read if (opts.html_head_only) try reader.prefix.toOwnedSlice(a) else response.body;
        };
        errdefer a.free(bytes);
        return .{ .bytes = bytes, .final_url = try a.dupe(u8, url) };
    }
    return error.TooManyRedirects;
}

test "GUI download validates each redirect and caps a split HTML head" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const deny = struct {
        fn resolve(_: Io, _: Io.net.HostName) !?Io.net.IpAddress {
            return error.UntrustedHost;
        }
    };
    const opts: Options = .{ .url = "https://a.invalid", .max_bytes = 20, .max_redirects = 2, .resolve = deny.resolve };
    var r: Reader = .{ .a = t.allocator, .ar = arena.allocator(), .opts = opts, .uri = try std.Uri.parse(opts.url) };
    defer r.prefix.deinit(t.allocator);
    try t.expectEqual(Client.BodyMode.skip, try Reader.head(&r, try Client.Head.parse("HTTP/1.1 302 Found\r\nLocation: https://b.invalid/file\r\n\r\n")));
    try t.expect(r.redirect);
    const url = try std.fmt.allocPrint(r.ar, "{f}", .{r.uri});
    try t.expectEqualStrings("https://b.invalid/file", url);
    var client = Client.init(t.allocator, t.io, .{});
    defer client.deinit();
    var next = opts;
    next.url = url;
    try t.expectError(error.UntrustedHost, download(&client, t.allocator, next));
    next.url = "http://b.invalid/";
    try t.expectError(error.InvalidImageUrl, download(&client, t.allocator, next));
    try Reader.prefixChunk(&r, "<head></HE");
    try t.expectError(error.PrefixComplete, Reader.prefixChunk(&r, "ad>"));
    r.prefix.clearRetainingCapacity();
    try t.expectError(error.PrefixComplete, Reader.prefixChunk(&r, "000011112222333344445555"));
    try t.expectEqual(opts.max_bytes, r.prefix.items.len);
}
