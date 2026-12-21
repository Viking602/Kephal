//! Fetch Markdown image bytes on the decoder worker. Pin each TLS connection
//! to the public address returned by the validated lookup, including redirects.
const std = @import("std");
const Io = std.Io;
const http = @import("app").http;
const Host = Io.net.HostName;
const Ip = Io.net.IpAddress;
const max_bytes = 8 << 20;
const max_favicon_bytes = 512 << 10;
const max_head_bytes = 64 << 10;

pub fn looksLikeImage(bytes: []const u8) bool {
    if (bytes.len < 4) return false;
    // PNG
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return true;
    // ICO / CUR
    if (bytes.len >= 6 and bytes[0] == 0 and bytes[1] == 0 and (bytes[2] == 1 or bytes[2] == 2) and bytes[3] == 0 and (bytes[4] != 0 or bytes[5] != 0)) return true;
    // JPEG
    if (bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return true;
    // GIF
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return true;
    // WebP
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return true;
    // BMP
    if (bytes.len >= 26 and bytes[0] == 'B' and bytes[1] == 'M') return true;
    // SVG
    const head = std.mem.trimStart(u8, bytes[0..@min(256, bytes.len)], " \t\r\n\xef\xbb\xbf");
    if (std.ascii.startsWithIgnoreCase(head, "<svg")) return true;
    if (std.ascii.startsWithIgnoreCase(head, "<?xml") and std.mem.indexOf(u8, bytes[0..@min(512, bytes.len)], "<svg") != null) return true;
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return needle.len != 0 and std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn resolveHost(io: Io, host: Host) !?Ip {
    const name = std.mem.trimEnd(u8, host.bytes, ".");
    if (std.ascii.eqlIgnoreCase(name, "localhost") or std.ascii.endsWithIgnoreCase(name, ".localhost") or
        std.ascii.endsWithIgnoreCase(name, ".internal") or std.ascii.endsWithIgnoreCase(name, ".local")) return error.PrivateAddress;
    return try resolvePublic(host, io);
}

fn downloadLimited(a: std.mem.Allocator, client: *http.Client, path: []const u8, limit: usize, partial_html_head: bool) anyerror!http.Download {
    return http.download(client, a, .{
        .url = path,
        .max_bytes = limit,
        .max_redirects = 5,
        .resolve = resolveHost,
        .user_agent = "Mozilla/5.0 (compatible; Kephal/1.0)",
        .html_head_only = partial_html_head,
    });
}

fn download(a: std.mem.Allocator, client: *http.Client, path: []const u8) anyerror![]u8 {
    const res = try downloadLimited(a, client, path, max_bytes, false);
    a.free(res.final_url);
    return res.bytes;
}

fn parseTagAttr(tag: []const u8, attr_name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < tag.len) {
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t' or tag[i] == '\r' or tag[i] == '\n' or tag[i] == '/')) i += 1;
        const name_start = i;
        while (i < tag.len and tag[i] != '=' and tag[i] != ' ' and tag[i] != '\t' and tag[i] != '\r' and tag[i] != '\n' and tag[i] != '>') i += 1;
        const name = tag[name_start..i];
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t' or tag[i] == '\r' or tag[i] == '\n')) i += 1;
        if (i >= tag.len or tag[i] != '=') continue;
        i += 1;
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t' or tag[i] == '\r' or tag[i] == '\n')) i += 1;
        if (i >= tag.len) break;
        var val: []const u8 = "";
        if (tag[i] == '"' or tag[i] == '\'') {
            const q = tag[i];
            i += 1;
            const v_start = i;
            while (i < tag.len and tag[i] != q) i += 1;
            val = tag[v_start..i];
            if (i < tag.len) i += 1;
        } else {
            const v_start = i;
            while (i < tag.len and tag[i] != ' ' and tag[i] != '\t' and tag[i] != '\r' and tag[i] != '\n' and tag[i] != '>') i += 1;
            val = tag[v_start..i];
        }
        if (std.ascii.eqlIgnoreCase(name, attr_name)) return std.mem.trim(u8, val, " \t\r\n");
    }
    return null;
}

fn iconRelScore(rel: []const u8, href: []const u8) u8 {
    if (rel.len == 0 or href.len == 0) return 0;
    if (std.ascii.startsWithIgnoreCase(href, "data:") or std.ascii.startsWithIgnoreCase(href, "javascript:")) return 0;
    if (containsIgnoreCase(rel, "mask-icon")) return 0;
    var has_icon = false;
    var is_apple = false;
    var tokens = std.mem.tokenizeAny(u8, rel, " \t\r\n");
    while (tokens.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "icon")) has_icon = true;
        if (std.ascii.eqlIgnoreCase(tok, "apple-touch-icon") or std.ascii.eqlIgnoreCase(tok, "apple-touch-icon-precomposed")) is_apple = true;
    }
    if (!has_icon and !is_apple) return 0;
    const path_end = std.mem.indexOfAny(u8, href, "?#") orelse href.len;
    const ext = std.fs.path.extension(href[0..path_end]);
    const raster_bonus: u8 = if (std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".ico") or std.ascii.eqlIgnoreCase(ext, ".webp")) 2 else if (std.ascii.eqlIgnoreCase(ext, ".svg")) 1 else 0;
    return (if (has_icon) @as(u8, 4) else 1) + raster_bonus;
}

/// Extract and resolve the highest-priority `<link rel="...icon..." href="...">` URL from HTML `<head>`.
pub fn extractFaviconUrl(a: std.mem.Allocator, html: []const u8, page_url: []const u8) !?[]u8 {
    const scan_end = blk: {
        var i: usize = 0;
        while (i + 7 <= html.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(html[i..][0..7], "</head>")) break :blk i;
        }
        break :blk html.len;
    };
    const head = html[0..scan_end];
    var best_href: ?[]const u8 = null;
    var best_score: u8 = 0;

    var pos: usize = 0;
    while (pos + 5 < head.len) {
        const lt = std.mem.indexOfScalarPos(u8, head, pos, '<') orelse break;
        pos = lt + 1;
        if (lt + 5 >= head.len or !std.ascii.eqlIgnoreCase(head[lt + 1 ..][0..4], "link")) continue;
        const after = head[lt + 5];
        if (after != ' ' and after != '\t' and after != '\r' and after != '\n') continue;
        const gt = std.mem.indexOfScalarPos(u8, head, lt + 5, '>') orelse break;
        pos = gt + 1;
        const attrs = head[lt + 5 .. gt];
        const rel = parseTagAttr(attrs, "rel") orelse continue;
        const href = parseTagAttr(attrs, "href") orelse continue;
        const score = iconRelScore(rel, href);
        if (score > best_score) {
            best_score = score;
            best_href = href;
        }
    }

    const chosen = best_href orelse return null;
    var base = std.Uri.parse(page_url) catch return null;
    const aux_mem = try a.alloc(u8, chosen.len + 2048);
    defer a.free(aux_mem);
    @memcpy(aux_mem[0..chosen.len], chosen);
    var aux = aux_mem;
    var resolved = base.resolveInPlace(chosen.len, &aux) catch return null;
    if (std.ascii.eqlIgnoreCase(resolved.scheme, "http")) {
        resolved.scheme = "https";
        if (resolved.port == 80) resolved.port = null;
    }
    if (!std.ascii.eqlIgnoreCase(resolved.scheme, "https")) return null;
    return try std.fmt.allocPrint(a, "{f}", .{resolved});
}

fn parentDomain(host: []const u8) ?[]const u8 {
    const first_dot = std.mem.indexOfScalar(u8, host, '.') orelse return null;
    const rest = host[first_dot + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '.') == null or rest.len < 4) return null;
    return rest;
}

fn downloadFavicon(a: std.mem.Allocator, client: *http.Client, host: []const u8) anyerror![]u8 {
    if (host.len == 0 or host.len > 253) return error.InvalidImageUrl;

    // 1. Fast path: https://<host>/favicon.ico
    const direct_url = try std.fmt.allocPrint(a, "https://{s}/favicon.ico", .{host});
    defer a.free(direct_url);
    if (downloadLimited(a, client, direct_url, max_favicon_bytes, false)) |res| {
        a.free(res.final_url);
        if (looksLikeImage(res.bytes)) return res.bytes;
        a.free(res.bytes);
    } else |err| if (err == error.Canceled) return err;

    // 2. HTML <head> discovery: https://<host>/ -> <link rel="icon" href="...">
    const page_url = try std.fmt.allocPrint(a, "https://{s}/", .{host});
    defer a.free(page_url);
    if (downloadLimited(a, client, page_url, max_head_bytes, true)) |page_val| {
        const page = page_val;
        defer page.deinit(a);
        if (try extractFaviconUrl(a, page.bytes, page.final_url)) |icon_url| {
            defer a.free(icon_url);
            if (downloadLimited(a, client, icon_url, max_favicon_bytes, false)) |icon_res| {
                a.free(icon_res.final_url);
                if (looksLikeImage(icon_res.bytes)) return icon_res.bytes;
                a.free(icon_res.bytes);
            } else |err| if (err == error.Canceled) return err;
        }
    } else |err| if (err == error.Canceled) return err;

    // 3. Apex/parent domain fallback for subdomains (e.g. ask.oceanbase.com -> oceanbase.com/favicon.ico).
    if (parentDomain(host)) |apex| {
        const apex_url = try std.fmt.allocPrint(a, "https://{s}/favicon.ico", .{apex});
        defer a.free(apex_url);
        if (downloadLimited(a, client, apex_url, max_favicon_bytes, false)) |apex_res| {
            a.free(apex_res.final_url);
            if (looksLikeImage(apex_res.bytes)) return apex_res.bytes;
            a.free(apex_res.bytes);
        } else |err| if (err == error.Canceled) return err;
    }

    return error.FaviconNotFound;
}

pub fn fetchFavicon(a: std.mem.Allocator, client: *http.Client, host: []const u8) ![]u8 {
    return timedDownload(a, client, host, 5, downloadFavicon);
}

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
    return firstPublicAddress(io, &queue);
}

// The HTTP client connects to this exact address and revalidates each redirect.
// A private answer for one address family need not block a public alternative.
fn firstPublicAddress(io: Io, queue: *Io.Queue(Host.LookupResult)) !Ip {
    var rejected = false;
    while (queue.getOne(io)) |item| switch (item) {
        .address => |addr| {
            if (publicAddress(addr)) return addr;
            rejected = true;
        },
        .canonical_name => {},
    } else |err| if (err != error.Closed) return err;
    return if (rejected) error.PrivateAddress else error.UnknownHostName;
}

pub fn fetch(a: std.mem.Allocator, client: *http.Client, url: []const u8) ![]u8 {
    return timedDownload(a, client, url, 10, download);
}

fn timedDownload(a: std.mem.Allocator, client: *http.Client, url: []const u8, seconds: u32, comptime run: anytype) ![]u8 {
    const io = client.io;
    const Result = union(enum) { data: anyerror![]u8, deadline: Io.Cancelable!void };
    var results: [2]Result = undefined;
    var sel = Io.Select(Result).init(io, &results);
    defer while (sel.cancel()) |res| {
        if (res == .data) if (res.data) |bytes| a.free(bytes) else |_| {};
    };
    try sel.concurrent(.deadline, Io.sleep, .{ io, .fromSeconds(seconds), .awake });
    try sel.concurrent(.data, run, .{ a, client, url });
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

test "remote images pin only a public address from mixed DNS answers" {
    const t = std.testing;
    const lookup = struct {
        fn select(answers: []const []const u8) !Ip {
            var buffer: [4]Host.LookupResult = undefined;
            var queue: Io.Queue(Host.LookupResult) = .init(&buffer);
            for (answers) |raw| try queue.putOne(t.io, .{ .address = try Ip.parseLiteral(raw) });
            queue.close(t.io);
            return firstPublicAddress(t.io, &queue);
        }
    };
    const v4 = "8.8.8.8:443";
    const v6 = "[2606:4700:4700::1111]:443";
    const private = "[fd27:712::1]:443";
    for ([_][2][]const u8{ .{ v4, private }, .{ private, v4 } }) |answers|
        try t.expect((try lookup.select(&answers)).eql(&try Ip.parseLiteral(v4)));
    try t.expect((try lookup.select(&.{ "127.0.0.1:443", v6 })).eql(&try Ip.parseLiteral(v6)));
    try t.expectError(error.PrivateAddress, lookup.select(&.{ private, "192.168.0.1:443", "[::ffff:127.0.0.1]:443" }));
    try t.expectError(error.UnknownHostName, lookup.select(&.{}));
}

test "extractFaviconUrl resolves site head links and looksLikeImage rejects HTML pages" {
    const a = std.testing.allocator;
    const html =
        \\<!doctype html><html><head>
        \\<link rel="apple-touch-icon" href="/apple.png">
        \\<link rel="icon" type="image/png" href="https://ask.oceanbase.com/uploads/default/optimized/icon_32x32.png">
        \\</head><body><link rel="icon" href="/ignored.png"></body></html>
    ;
    const found = (try extractFaviconUrl(a, html, "https://ask.oceanbase.com/")).?;
    defer a.free(found);
    try std.testing.expectEqualStrings("https://ask.oceanbase.com/uploads/default/optimized/icon_32x32.png", found);

    const rel_html = "<head><link rel='shortcut icon' href='//cdn.example.com/static/fav.ico'></head>";
    const resolved = (try extractFaviconUrl(a, rel_html, "https://docs.example.com/guide")).?;
    defer a.free(resolved);
    try std.testing.expectEqualStrings("https://cdn.example.com/static/fav.ico", resolved);

    try std.testing.expect(looksLikeImage("\x89PNG\r\n\x1a\n1234"));
    try std.testing.expect(looksLikeImage("\x00\x00\x01\x00\x01\x00rest"));
    try std.testing.expect(looksLikeImage("<svg viewBox='0 0 16 16'></svg>"));
    try std.testing.expect(!looksLikeImage("<!DOCTYPE html><html><body>Not found</body></html>"));
    try std.testing.expect(!looksLikeImage(""));
}
