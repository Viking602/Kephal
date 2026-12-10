//! Unified cross-platform networking base for the Zig Daemon:
//! 1. Outbound HTTPS / HTTP2 / SSE client:
//!    - macOS/Linux: system libcurl C-ABI (native HTTP/2, TLS certs, system proxy, SSE callbacks)
//!    - Windows: native WinHTTP (HTTP/2, Schannel, WinINET proxy, streaming read)
//! 2. Loopback HTTP/1.1 + chunked SSE server (`127.0.0.1:0`) for `provider_proxy` and `tern/portal`.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

pub const HeaderKV = struct {
    name: []const u8,
    value: []const u8,
};

pub const RequestOptions = struct {
    method: []const u8 = "GET",
    url: []const u8,
    headers: []const HeaderKV = &.{},
    body: []const u8 = "",
    timeout_ms: u32 = 30_000,
    follow_redirects: bool = true,
};

pub const Response = struct {
    status: u16,
    body: []u8,
    headers: []u8,

    pub fn deinit(self: Response, a: Allocator) void {
        a.free(self.body);
        a.free(self.headers);
    }
};

pub const StreamSink = struct {
    ctx: *anyopaque,
    on_chunk: *const fn (ctx: *anyopaque, chunk: []const u8) bool,
};

// ── Outbound Client: libcurl (macOS/Linux) / WinHTTP (Windows) ───────────────

const curl = if (!is_windows) struct {
    pub const CURL = opaque {};
    pub const Slist = opaque {};

    pub const CURLOPT_URL: c_int = 10002;
    pub const CURLOPT_WRITEDATA: c_int = 10001;
    pub const CURLOPT_WRITEFUNCTION: c_int = 20011;
    pub const CURLOPT_HEADERDATA: c_int = 10029;
    pub const CURLOPT_HEADERFUNCTION: c_int = 20079;
    pub const CURLOPT_HTTPHEADER: c_int = 10023;
    pub const CURLOPT_CUSTOMREQUEST: c_int = 10036;
    pub const CURLOPT_POSTFIELDS: c_int = 10015;
    pub const CURLOPT_POSTFIELDSIZE_LARGE: c_int = 30120;
    pub const CURLOPT_TIMEOUT_MS: c_int = 155;
    pub const CURLOPT_CONNECTTIMEOUT_MS: c_int = 156;
    pub const CURLOPT_FOLLOWLOCATION: c_int = 52;
    pub const CURLOPT_NOSIGNAL: c_int = 99;
    pub const CURLINFO_RESPONSE_CODE: c_int = 0x200002;

    pub extern "c" fn curl_easy_init() ?*CURL;
    pub extern "c" fn curl_easy_cleanup(handle: *CURL) void;
    pub extern "c" fn curl_easy_setopt(handle: *CURL, option: c_int, ...) c_int;
    pub extern "c" fn curl_easy_perform(handle: *CURL) c_int;
    pub extern "c" fn curl_easy_getinfo(handle: *CURL, info: c_int, ...) c_int;
    pub extern "c" fn curl_slist_append(list: ?*Slist, str: [*:0]const u8) ?*Slist;
    pub extern "c" fn curl_slist_free_all(list: ?*Slist) void;
} else struct {};

const BufCollect = struct {
    a: Allocator,
    list: std.ArrayList(u8) = .empty,
    failed: bool = false,
};

fn curlWriteBuf(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const total = size * nmemb;
    const col: *BufCollect = @ptrCast(@alignCast(userdata.?));
    col.list.appendSlice(col.a, ptr[0..total]) catch {
        col.failed = true;
        return 0;
    };
    return total;
}

fn curlWriteStream(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const total = size * nmemb;
    const sink: *const StreamSink = @ptrCast(@alignCast(userdata.?));
    if (!sink.on_chunk(sink.ctx, ptr[0..total])) return 0;
    return total;
}

pub fn fetch(a: Allocator, opts: RequestOptions) !Response {
    if (is_windows) return fetchWinHttp(a, opts, null);
    return fetchCurl(a, opts, null);
}

pub fn fetchStream(a: Allocator, opts: RequestOptions, sink: StreamSink) !u16 {
    if (is_windows) {
        const r = try fetchWinHttp(a, opts, sink);
        r.deinit(a);
        return r.status;
    }
    const r = try fetchCurl(a, opts, sink);
    r.deinit(a);
    return r.status;
}

fn fetchCurl(a: Allocator, opts: RequestOptions, sink: ?StreamSink) !Response {
    if (is_windows) return error.UnsupportedPlatform;
    const h = curl.curl_easy_init() orelse return error.HttpInitFailed;
    defer curl.curl_easy_cleanup(h);

    const url_z = try a.dupeSentinel(u8, opts.url, 0);
    defer a.free(url_z);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_URL, url_z.ptr);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_TIMEOUT_MS, @as(c_long, opts.timeout_ms));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, @min(opts.timeout_ms, 15_000)));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, if (opts.follow_redirects) 1 else 0));

    const method_z = try a.dupeSentinel(u8, opts.method, 0);
    defer a.free(method_z);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_CUSTOMREQUEST, method_z.ptr);

    if (opts.body.len > 0) {
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_POSTFIELDS, opts.body.ptr);
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_POSTFIELDSIZE_LARGE, @as(i64, @intCast(opts.body.len)));
    }

    var slist: ?*curl.Slist = null;
    defer if (slist) |s| curl.curl_slist_free_all(s);
    for (opts.headers) |hdr| {
        const line = try std.fmt.allocPrint(a, "{s}: {s}", .{ hdr.name, hdr.value });
        defer a.free(line);
        const line_z = try a.dupeSentinel(u8, line, 0);
        defer a.free(line_z);
        slist = curl.curl_slist_append(slist, line_z.ptr);
    }
    if (slist) |s| _ = curl.curl_easy_setopt(h, curl.CURLOPT_HTTPHEADER, s);

    var body_col: BufCollect = .{ .a = a };
    errdefer body_col.list.deinit(a);
    var hdr_col: BufCollect = .{ .a = a };
    errdefer hdr_col.list.deinit(a);

    var sink_copy = sink;
    if (sink_copy != null) {
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEFUNCTION, &curlWriteStream);
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEDATA, &sink_copy.?);
    } else {
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEFUNCTION, &curlWriteBuf);
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEDATA, &body_col);
    }
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_HEADERFUNCTION, &curlWriteBuf);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_HEADERDATA, &hdr_col);

    const rc = curl.curl_easy_perform(h);
    if (rc != 0) return error.HttpRequestFailed;
    if (body_col.failed or hdr_col.failed) return error.OutOfMemory;

    var code: c_long = 0;
    _ = curl.curl_easy_getinfo(h, curl.CURLINFO_RESPONSE_CODE, &code);
    return .{
        .status = @intCast(@max(0, @min(code, 999))),
        .body = try body_col.list.toOwnedSlice(a),
        .headers = try hdr_col.list.toOwnedSlice(a),
    };
}

// Windows WinHTTP implementation
const winhttp = if (is_windows) struct {
    pub const HINTERNET = *anyopaque;
    pub extern "winhttp" fn WinHttpOpen([*:0]const u16, u32, ?[*:0]const u16, ?[*:0]const u16, u32) callconv(.winapi) ?HINTERNET;
    pub extern "winhttp" fn WinHttpConnect(HINTERNET, [*:0]const u16, u16, u32) callconv(.winapi) ?HINTERNET;
    pub extern "winhttp" fn WinHttpOpenRequest(HINTERNET, [*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, ?*const ?[*:0]const u16, u32) callconv(.winapi) ?HINTERNET;
    pub extern "winhttp" fn WinHttpAddRequestHeaders(HINTERNET, [*:0]const u16, u32, u32) callconv(.winapi) i32;
    pub extern "winhttp" fn WinHttpSendRequest(HINTERNET, ?[*:0]const u16, u32, ?*const anyopaque, u32, u32, usize) callconv(.winapi) i32;
    pub extern "winhttp" fn WinHttpReceiveResponse(HINTERNET, ?*anyopaque) callconv(.winapi) i32;
    pub extern "winhttp" fn WinHttpQueryHeaders(HINTERNET, u32, ?[*:0]const u16, ?*anyopaque, *u32, ?*u32) callconv(.winapi) i32;
    pub extern "winhttp" fn WinHttpReadData(HINTERNET, [*]u8, u32, *u32) callconv(.winapi) i32;
    pub extern "winhttp" fn WinHttpCloseHandle(HINTERNET) callconv(.winapi) i32;
    pub extern "winhttp" fn WinHttpSetTimeouts(HINTERNET, i32, i32, i32, i32) callconv(.winapi) i32;
} else struct {};

fn fetchWinHttp(a: Allocator, opts: RequestOptions, sink: ?StreamSink) !Response {
    if (!is_windows) return error.UnsupportedPlatform;
    const uri = try std.Uri.parse(opts.url);
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const host_str = switch (uri.host orelse return error.InvalidUrl) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const port: u16 = uri.port orelse (if (is_https) @as(u16, 443) else 80);
    const path_raw = switch (uri.path) {
        .raw => |s| if (s.len == 0) "/" else s,
        .percent_encoded => |s| if (s.len == 0) "/" else s,
    };
    const path_full = if (uri.query) |q| switch (q) {
        .raw => |qs| try std.fmt.allocPrint(a, "{s}?{s}", .{ path_raw, qs }),
        .percent_encoded => |qs| try std.fmt.allocPrint(a, "{s}?{s}", .{ path_raw, qs }),
    } else try a.dupe(u8, path_raw);
    defer a.free(path_full);

    const ua = try std.unicode.utf8ToUtf16LeAllocZ(a, "Kephal/0.2");
    defer a.free(ua);
    const sess = winhttp.WinHttpOpen(ua.ptr, 4, null, null, 0) orelse return error.HttpInitFailed;
    defer _ = winhttp.WinHttpCloseHandle(sess);
    const t: i32 = @intCast(opts.timeout_ms);
    _ = winhttp.WinHttpSetTimeouts(sess, t, t, t, t);

    const host_w = try std.unicode.utf8ToUtf16LeAllocZ(a, host_str);
    defer a.free(host_w);
    const conn = winhttp.WinHttpConnect(sess, host_w.ptr, port, 0) orelse return error.HttpConnectFailed;
    defer _ = winhttp.WinHttpCloseHandle(conn);

    const meth_w = try std.unicode.utf8ToUtf16LeAllocZ(a, opts.method);
    defer a.free(meth_w);
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(a, path_full);
    defer a.free(path_w);
    const req = winhttp.WinHttpOpenRequest(conn, meth_w.ptr, path_w.ptr, null, null, null, if (is_https) 0x00800000 else 0) orelse return error.HttpRequestFailed;
    defer _ = winhttp.WinHttpCloseHandle(req);

    for (opts.headers) |hdr| {
        const line = try std.fmt.allocPrint(a, "{s}: {s}\r\n", .{ hdr.name, hdr.value });
        defer a.free(line);
        const lw = try std.unicode.utf8ToUtf16LeAllocZ(a, line);
        defer a.free(lw);
        _ = winhttp.WinHttpAddRequestHeaders(req, lw.ptr, @intCast(lw.len), 0x20000000);
    }

    const body_ptr: ?*const anyopaque = if (opts.body.len > 0) opts.body.ptr else null;
    if (winhttp.WinHttpSendRequest(req, null, 0, body_ptr, @intCast(opts.body.len), @intCast(opts.body.len), 0) == 0)
        return error.HttpRequestFailed;
    if (winhttp.WinHttpReceiveResponse(req, null) == 0)
        return error.HttpRequestFailed;

    var status_code: u32 = 0;
    var status_sz: u32 = @sizeOf(u32);
    _ = winhttp.WinHttpQueryHeaders(req, 19 | 0x20000000, null, &status_code, &status_sz, null);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [16384]u8 = undefined;
    while (true) {
        var read_n: u32 = 0;
        if (winhttp.WinHttpReadData(req, &buf, buf.len, &read_n) == 0) return error.HttpReadFailed;
        if (read_n == 0) break;
        if (sink) |s| {
            if (!s.on_chunk(s.ctx, buf[0..read_n])) break;
        } else {
            try out.appendSlice(a, buf[0..read_n]);
        }
    }
    return .{
        .status = @intCast(@min(status_code, 999)),
        .body = try out.toOwnedSlice(a),
        .headers = try a.alloc(u8, 0),
    };
}

// ── Minimal Loopback HTTP/1.1 Server (127.0.0.1:0) for provider_proxy & portal

pub const HttpRequest = struct {
    method: []const u8,
    target: []const u8,
    headers_raw: []const u8,
    body: []const u8,

    pub fn header(self: HttpRequest, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, self.headers_raw, "\r\n");
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};

pub const LoopbackServer = struct {
    allocator: Allocator,
    fd: std.c.fd_t,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub const HandlerFn = *const fn (ctx: *anyopaque, req: HttpRequest, client_fd: std.c.fd_t) void;

    pub fn start(a: Allocator, ctx: *anyopaque, handler: HandlerFn) !*LoopbackServer {
        if (is_windows) return error.UnsupportedPlatform; // Windows uses ws2_32 binding
        const self = try a.create(LoopbackServer);
        errdefer a.destroy(self);

        const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketCreateFailed;
        errdefer _ = std.c.close(fd);

        var opt: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &opt, @sizeOf(c_int));

        var addr: std.c.sockaddr.in = .{
            .family = std.c.AF.INET,
            .port = 0,
            .addr = std.mem.nativeToBig(u32, 0x7F000001), // 127.0.0.1
        };
        if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) return error.SocketBindFailed;
        if (std.c.listen(fd, 64) != 0) return error.SocketListenFailed;

        var bound: std.c.sockaddr.in = undefined;
        var blen: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
        if (std.c.getsockname(fd, @ptrCast(&bound), &blen) != 0) return error.GetSockNameFailed;

        self.* = .{
            .allocator = a,
            .fd = fd,
            .port = std.mem.bigToNative(u16, bound.port),
        };
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{ self, ctx, handler });
        return self;
    }

    pub fn stop(self: *LoopbackServer) void {
        self.stopping.store(true, .release);
        if (!is_windows) {
            _ = std.c.shutdown(self.fd, 2);
            _ = std.c.close(self.fd);
        }
        if (self.thread) |t| t.join();
        self.allocator.destroy(self);
    }

    fn acceptLoop(self: *LoopbackServer, ctx: *anyopaque, handler: HandlerFn) void {
        while (!self.stopping.load(.acquire)) {
            const cfd = std.c.accept(self.fd, null, null);
            if (cfd < 0) {
                if (self.stopping.load(.acquire)) return;
                continue;
            }
            defer _ = std.c.close(cfd);
            handleOne(self.allocator, cfd, ctx, handler);
        }
    }

    fn handleOne(a: Allocator, cfd: std.c.fd_t, ctx: *anyopaque, handler: HandlerFn) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        var tmp: [4096]u8 = undefined;
        var header_end: ?usize = null;
        while (header_end == null and buf.items.len < 65536) {
            const n = std.c.read(cfd, &tmp, tmp.len);
            if (n <= 0) return;
            buf.appendSlice(a, tmp[0..@intCast(n)]) catch return;
            header_end = std.mem.indexOf(u8, buf.items, "\r\n\r\n");
        }
        const hend = header_end orelse return;
        const head = buf.items[0..hend];
        const first_crlf = std.mem.indexOf(u8, head, "\r\n") orelse return;
        const req_line = head[0..first_crlf];
        var parts = std.mem.splitScalar(u8, req_line, ' ');
        const method = parts.next() orelse return;
        const target = parts.next() orelse return;
        const headers_raw = if (first_crlf + 2 <= hend) head[first_crlf + 2 ..] else "";

        var content_len: usize = 0;
        const tmp_req: HttpRequest = .{ .method = method, .target = target, .headers_raw = headers_raw, .body = "" };
        if (tmp_req.header("Content-Length")) |cl| {
            content_len = std.fmt.parseInt(usize, cl, 10) catch 0;
        }
        const body_start = hend + 4;
        while (buf.items.len < body_start + content_len and buf.items.len < (32 << 20)) {
            const n = std.c.read(cfd, &tmp, tmp.len);
            if (n <= 0) break;
            buf.appendSlice(a, tmp[0..@intCast(n)]) catch return;
        }
        const body = if (buf.items.len >= body_start) buf.items[body_start..@min(buf.items.len, body_start + content_len)] else "";
        handler(ctx, .{
            .method = method,
            .target = target,
            .headers_raw = headers_raw,
            .body = body,
        }, cfd);
    }

    pub fn writeResponse(a: Allocator, cfd: std.c.fd_t, status: u16, content_type: []const u8, body: []const u8) void {
        const hdr = std.fmt.allocPrint(a, "HTTP/1.1 {d} OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return;
        defer a.free(hdr);
        _ = std.c.write(cfd, hdr.ptr, hdr.len);
        if (body.len > 0) _ = std.c.write(cfd, body.ptr, body.len);
    }
};

test "LoopbackServer + libcurl outbound fetch roundtrip" {
    if (is_windows) return;
    const a = std.testing.allocator;
    const State = struct { a: Allocator };
    var st: State = .{ .a = a };
    const handler = struct {
        fn handle(ctx: *anyopaque, req: HttpRequest, cfd: std.c.fd_t) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, req.target, "/health")) {
                LoopbackServer.writeResponse(s.a, cfd, 200, "application/json", "{\"ok\":true}");
            } else {
                LoopbackServer.writeResponse(s.a, cfd, 404, "text/plain", "not found");
            }
        }
    }.handle;

    const srv = try LoopbackServer.start(a, &st, handler);
    defer srv.stop();

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/health", .{srv.port});
    defer a.free(url);
    const resp = try fetch(a, .{ .url = url, .timeout_ms = 5000 });
    defer resp.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("{\"ok\":true}", resp.body);
}
