//! Minimal HTTP/1.1 wire helpers for the relay: the host's client to --target (http://) and the
//! local proxy server of `kephal relay connect --listen`. Bodies stream in chunks, so SSE works.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Header = struct {
    name: []u8,
    value: []u8,
};

/// Ordered header list with owned strings.
pub const Headers = struct {
    list: std.ArrayList(Header) = .empty,

    pub fn deinit(self: *Headers, a: Allocator) void {
        for (self.list.items) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        self.list.deinit(a);
    }

    pub fn add(self: *Headers, a: Allocator, name: []const u8, value: []const u8) !void {
        const n = try a.dupe(u8, name);
        errdefer a.free(n);
        const v = try a.dupe(u8, value);
        errdefer a.free(v);
        try self.list.append(a, .{ .name = n, .value = v });
    }

    /// First value of name (case-insensitive).
    pub fn get(self: *const Headers, name: []const u8) ?[]const u8 {
        for (self.list.items) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// Values of name joined with ", " like Go strings.Join(vals, ", ") (caller frees), or null.
    pub fn joinedAlloc(self: *const Headers, a: Allocator, name: []const u8) !?[]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var found = false;
        for (self.list.items) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            if (found) try out.appendSlice(a, ", ");
            try out.appendSlice(a, h.value);
            found = true;
        }
        if (!found) return null;
        return try out.toOwnedSlice(a);
    }
};

/// Hop-by-hop headers that a proxy does not forward.
pub fn isHopByHop(name: []const u8) bool {
    for ([_][]const u8{ "connection", "keep-alive", "proxy-connection", "transfer-encoding", "te", "trailer", "upgrade", "proxy-authorization", "proxy-authenticate" }) |h| {
        if (std.ascii.eqlIgnoreCase(name, h)) return true;
    }
    return false;
}

/// One TCP connection with buffered reader and writer. Heap-allocated: the reader and writer keep
/// pointers into the buffers.
pub const Conn = struct {
    stream: std.Io.net.Stream,
    rbuf: [16 * 1024]u8 = undefined,
    wbuf: [16 * 1024]u8 = undefined,
    sr: std.Io.net.Stream.Reader = undefined,
    sw: std.Io.net.Stream.Writer = undefined,

    pub fn fromStream(a: Allocator, stream: std.Io.net.Stream) !*Conn {
        const c = try a.create(Conn);
        c.* = .{ .stream = stream };
        c.sr = stream.reader(io(), &c.rbuf);
        c.sw = stream.writer(io(), &c.wbuf);
        return c;
    }

    pub fn dial(a: Allocator, host: []const u8, port: u16) !*Conn {
        const hn = std.Io.net.HostName.init(host) catch return error.InvalidUrl;
        const stream = try hn.connect(io(), port, .{ .mode = .stream });
        errdefer stream.close(io());
        return fromStream(a, stream);
    }

    pub fn r(self: *Conn) *std.Io.Reader {
        return &self.sr.interface;
    }

    pub fn w(self: *Conn) *std.Io.Writer {
        return &self.sw.interface;
    }

    /// Wakes a blocked reader from another thread.
    pub fn shutdown(self: *Conn) void {
        self.stream.shutdown(io(), .both) catch {};
    }

    pub fn close(self: *Conn, a: Allocator) void {
        self.stream.close(io());
        a.destroy(self);
    }
};

/// Request or status line and headers of one message.
pub const Head = struct {
    start: []u8,
    headers: Headers = .{},

    pub fn deinit(self: *Head, a: Allocator) void {
        a.free(self.start);
        self.headers.deinit(a);
    }
};

/// Reads the head of a message (start line, header lines, blank line). Max 256 header lines.
pub fn readHead(a: Allocator, rd: *std.Io.Reader) !Head {
    var start: ?[]u8 = null;
    errdefer if (start) |s| a.free(s);
    var headers: Headers = .{};
    errdefer headers.deinit(a);
    var lines: usize = 0;
    while (true) {
        const raw = try rd.takeDelimiterInclusive('\n');
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (start == null) {
            if (line.len == 0) continue; // tolerate a stray CRLF before the start line
            start = try a.dupe(u8, line);
            continue;
        }
        if (line.len == 0) break;
        lines += 1;
        if (lines > 256) return error.TooManyHeaders;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        try headers.add(a, std.mem.trim(u8, line[0..colon], " \t"), std.mem.trim(u8, line[colon + 1 ..], " \t"));
    }
    return .{ .start = start.?, .headers = headers };
}

pub const BodyKind = union(enum) {
    none,
    length: u64,
    chunked,
    until_eof,
};

/// Body framing of a response (RFC 9112 section 6.3).
pub fn responseBodyKind(is_head: bool, status: u16, headers: *const Headers) BodyKind {
    if (is_head or (status >= 100 and status < 200) or status == 204 or status == 304) return .none;
    if (headers.get("transfer-encoding")) |te| if (std.ascii.findIgnoreCase(te, "chunked") != null) return .chunked;
    if (headers.get("content-length")) |cl| return .{ .length = std.fmt.parseInt(u64, std.mem.trim(u8, cl, " "), 10) catch return .until_eof };
    return .until_eof;
}

/// Body framing of a request: chunked, Content-Length, or none.
pub fn requestBodyKind(headers: *const Headers) !BodyKind {
    if (headers.get("transfer-encoding")) |te| if (std.ascii.findIgnoreCase(te, "chunked") != null) return .chunked;
    if (headers.get("content-length")) |cl| {
        const n = std.fmt.parseInt(u64, std.mem.trim(u8, cl, " "), 10) catch return error.InvalidContentLength;
        return if (n == 0) .none else .{ .length = n };
    }
    return .none;
}

/// Streams a body in pieces of what the socket has, so server-sent events pass without delay.
pub const BodyReader = struct {
    kind: BodyKind,
    remaining: u64 = 0,
    chunk_left: u64 = 0,
    done: bool = false,

    pub fn init(kind: BodyKind) BodyReader {
        return switch (kind) {
            .none => .{ .kind = kind, .done = true },
            .length => |n| .{ .kind = kind, .remaining = n, .done = n == 0 },
            else => .{ .kind = kind },
        };
    }

    /// Copies up to buf.len body bytes into buf. Returns 0 at the end of the body.
    pub fn next(self: *BodyReader, rd: *std.Io.Reader, buf: []u8) !usize {
        if (self.done) return 0;
        switch (self.kind) {
            .none => return 0,
            .length => {
                const want: usize = @intCast(@min(self.remaining, buf.len));
                const n = try readSome(rd, buf[0..want]);
                if (n == 0) return error.UnexpectedEndOfBody;
                self.remaining -= n;
                if (self.remaining == 0) self.done = true;
                return n;
            },
            .until_eof => {
                const n = try readSome(rd, buf);
                if (n == 0) self.done = true;
                return n;
            },
            .chunked => {
                if (self.chunk_left == 0) {
                    const line = std.mem.trim(u8, try rd.takeDelimiterInclusive('\n'), " \t\r\n");
                    const size_str = line[0 .. std.mem.indexOfScalar(u8, line, ';') orelse line.len];
                    const size = std.fmt.parseInt(u64, std.mem.trim(u8, size_str, " \t"), 16) catch return error.InvalidChunk;
                    if (size == 0) {
                        // Trailers, then the blank line.
                        while (true) {
                            const t = std.mem.trimEnd(u8, try rd.takeDelimiterInclusive('\n'), "\r\n");
                            if (t.len == 0) break;
                        }
                        self.done = true;
                        return 0;
                    }
                    self.chunk_left = size;
                }
                const want: usize = @intCast(@min(self.chunk_left, buf.len));
                const n = try readSome(rd, buf[0..want]);
                if (n == 0) return error.UnexpectedEndOfBody;
                self.chunk_left -= n;
                if (self.chunk_left == 0) _ = try rd.takeDelimiterInclusive('\n');
                return n;
            },
        }
    }
};

/// Reads at least one byte when the stream has more, at most buf.len. Returns 0 at EOF.
pub fn readSome(rd: *std.Io.Reader, buf: []u8) !usize {
    if (buf.len == 0) return 0;
    if (rd.bufferedLen() == 0) {
        rd.fillMore() catch |e| switch (e) {
            error.EndOfStream => return 0,
            else => return e,
        };
    }
    const avail = rd.buffered();
    const n = @min(avail.len, buf.len);
    @memcpy(buf[0..n], avail[0..n]);
    rd.toss(n);
    return n;
}

pub fn writeChunk(wr: *std.Io.Writer, data: []const u8) !void {
    if (data.len == 0) return;
    try wr.print("{x}\r\n", .{data.len});
    try wr.writeAll(data);
    try wr.writeAll("\r\n");
    try wr.flush();
}

pub fn writeLastChunk(wr: *std.Io.Writer) !void {
    try wr.writeAll("0\r\n\r\n");
    try wr.flush();
}

/// Parsed "scheme://host[:port][/base]" of an http or https target.
pub const Target = struct {
    tls: bool,
    host: []const u8,
    port: u16,
    /// Path prefix without a trailing slash ("" for none).
    base: []const u8,
    /// "host" or "host:port" for the Host header.
    authority: []const u8,
};

/// Splits an http(s) URL into its parts. Slices point into url.
pub fn parseTarget(url: []const u8) !Target {
    var rest: []const u8 = undefined;
    var tls = false;
    if (std.ascii.startsWithIgnoreCase(url, "http://")) {
        rest = url[7..];
    } else if (std.ascii.startsWithIgnoreCase(url, "https://")) {
        rest = url[8..];
        tls = true;
    } else return error.UnsupportedTargetScheme;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const base = std.mem.trimEnd(u8, rest[slash..], "/");
    if (authority.len == 0) return error.InvalidUrl;
    var host = authority;
    var port: u16 = if (tls) 443 else 80;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        host = authority[1..close];
        if (close + 1 < authority.len) {
            if (authority[close + 1] != ':') return error.InvalidUrl;
            port = std.fmt.parseInt(u16, authority[close + 2 ..], 10) catch return error.InvalidUrl;
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |c| {
        host = authority[0..c];
        port = std.fmt.parseInt(u16, authority[c + 1 ..], 10) catch return error.InvalidUrl;
    }
    return .{ .tls = tls, .host = host, .port = port, .base = base, .authority = authority };
}

/// "Reason phrase" of a status code (Go http.StatusText for the common codes).
pub fn statusText(code: u16) []const u8 {
    return switch (code) {
        100 => "Continue",
        101 => "Switching Protocols",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "No Content",
        206 => "Partial Content",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Request Entity Too Large",
        415 => "Unsupported Media Type",
        422 => "Unprocessable Entity",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        else => "",
    };
}

test "http1: head, chunked and length bodies, target URL" {
    const a = std.testing.allocator;
    var rd = std.Io.Reader.fixed("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nX-A: 1\r\nx-a: 2\r\n\r\n4\r\nWiki\r\n5;ext=1\r\npedia\r\n0\r\nTrailer: x\r\n\r\nNEXT");
    var head = try readHead(a, &rd);
    defer head.deinit(a);
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK", head.start);
    try std.testing.expectEqualStrings("text/plain", head.headers.get("content-type").?);
    const joined = (try head.headers.joinedAlloc(a, "X-A")).?;
    defer a.free(joined);
    try std.testing.expectEqualStrings("1, 2", joined);
    var body = BodyReader.init(responseBodyKind(false, 200, &head.headers));
    var buf: [3]u8 = undefined;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(a);
    while (true) {
        const n = try body.next(&rd, &buf);
        if (n == 0) break;
        try got.appendSlice(a, buf[0..n]);
    }
    try std.testing.expectEqualStrings("Wikipedia", got.items);
    try std.testing.expectEqualStrings("NEXT", rd.buffered());

    var rd2 = std.Io.Reader.fixed("hello world");
    var lb = BodyReader.init(.{ .length = 5 });
    var b2: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try lb.next(&rd2, &b2));
    try std.testing.expectEqual(@as(usize, 0), try lb.next(&rd2, &b2));
    try std.testing.expect(responseBodyKind(true, 200, &head.headers) == .none);

    const t = try parseTarget("http://127.0.0.1:8080/base/");
    try std.testing.expectEqualStrings("127.0.0.1", t.host);
    try std.testing.expectEqual(@as(u16, 8080), t.port);
    try std.testing.expectEqualStrings("/base", t.base);
    const t2 = try parseTarget("https://[::1]");
    try std.testing.expect(t2.tls);
    try std.testing.expectEqual(@as(u16, 443), t2.port);
    try std.testing.expectEqualStrings("::1", t2.host);
    try std.testing.expectError(error.UnsupportedTargetScheme, parseTarget("ftp://x"));
    try std.testing.expect(isHopByHop("Transfer-Encoding"));
    try std.testing.expectEqualStrings("Bad Gateway", statusText(502));
}
