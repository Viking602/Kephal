//! Unified cross-platform networking base for the Zig Daemon:
//! 1. Outbound HTTPS / HTTP2 / SSE client:
//!    - macOS/Linux: system libcurl C-ABI (native HTTP/2, TLS certs, system proxy, SSE callbacks)
//!    - Windows: native WinHTTP (HTTP/2, Schannel, WinINET proxy, streaming read)
//! 2. Loopback HTTP/1.1 + chunked SSE server (`127.0.0.1:0`) for `provider_proxy` and `tern/portal`.
//! Outbound requests follow the application proxy (proxy.zig) when the daemon installed one.
const std = @import("std");
const builtin = @import("builtin");
const app_proxy = @import("proxy.zig");
const socks5 = @import("socks5.zig");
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
    /// Optional cap on buffered response body bytes (`0` = uncapped).
    max_body_bytes: usize = 0,
    /// Skip the application proxy. For a PAC download, which CEF also fetches directly.
    direct: bool = false,
    /// Abort when no response byte arrives for this long (`0` = only `timeout_ms`).
    /// libcurl: low-speed limit of 1 byte/s. WinHTTP: the receive timeout.
    idle_timeout_ms: u32 = 0,
    /// The request stops within about one second after this flag becomes true
    /// (libcurl progress callback; WinHTTP checks it between reads).
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// How one request reaches its host.
const ProxyChoice = union(enum) {
    /// No application proxy is installed (tools, tests): keep the platform default.
    default,
    direct,
    /// Owned proxy URL.
    via: []u8,

    fn deinit(self: *ProxyChoice, a: Allocator) void {
        if (self.* == .via) a.free(self.via);
    }
};

/// Loopback hosts always go direct. With a broken proxy configuration a remote host
/// gets error.ProxyMisconfigured, not a silent direct connection.
fn chooseProxyAlloc(a: Allocator, host: []const u8, is_https: bool, direct: bool) !ProxyChoice {
    if (direct or isLoopbackHost(host)) return .direct;
    var cur = (try app_proxy.currentAlloc(a)) orelse return .default;
    defer cur.deinit(a);
    const p = try cur.proxyForHost(host, is_https);
    return if (p.len == 0) .direct else .{ .via = try a.dupe(u8, p) };
}

fn uriHost(u: std.Uri) []const u8 {
    const hc = u.host orelse return "";
    return switch (hc) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
}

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
    /// Optional. Receives the final HTTP status once, before the first body chunk.
    /// With an empty body, the call can be skipped (libcurl), so the caller must
    /// also handle the status that fetchStream returns.
    on_status: ?*const fn (ctx: *anyopaque, status: u16) void = null,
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
    pub const CURLOPT_NOBODY: c_int = 44;
    pub const CURLOPT_NOSIGNAL: c_int = 99;
    pub const CURLINFO_RESPONSE_CODE: c_int = 0x200002;
    pub const CURLINFO_HTTP_CONNECTCODE: c_int = 0x200016;
    pub const CURLOPT_PROXY: c_int = 10004;
    pub const CURLOPT_NOPROXY: c_int = 10177;
    pub const CURLOPT_LOW_SPEED_LIMIT: c_int = 19;
    pub const CURLOPT_LOW_SPEED_TIME: c_int = 20;
    pub const CURLOPT_NOPROGRESS: c_int = 43;
    pub const CURLOPT_XFERINFODATA: c_int = 10057;
    pub const CURLOPT_XFERINFOFUNCTION: c_int = 20219;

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
    max_bytes: usize = 0,
    failed: bool = false,
};

fn curlWriteBuf(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const total = size * nmemb;
    const col: *BufCollect = @ptrCast(@alignCast(userdata.?));
    if (col.max_bytes > 0 and col.list.items.len >= col.max_bytes) return total;
    const take = if (col.max_bytes > 0) @min(total, col.max_bytes - col.list.items.len) else total;
    col.list.appendSlice(col.a, ptr[0..take]) catch {
        col.failed = true;
        return 0;
    };
    return total;
}

/// WRITEDATA of a streamed libcurl request.
const CurlStream = struct {
    sink: StreamSink,
    h: *anyopaque,
    status_sent: bool = false,
};

fn curlWriteStream(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const total = size * nmemb;
    const cs: *CurlStream = @ptrCast(@alignCast(userdata.?));
    if (!cs.status_sent) {
        cs.status_sent = true;
        if (cs.sink.on_status) |f| {
            var code: c_long = 0;
            _ = curl.curl_easy_getinfo(@ptrCast(cs.h), curl.CURLINFO_RESPONSE_CODE, &code);
            f(cs.sink.ctx, @intCast(@max(0, @min(code, 999))));
        }
    }
    if (!cs.sink.on_chunk(cs.sink.ctx, ptr[0..total])) return 0;
    return total;
}

/// libcurl calls this about once per second. Non-zero aborts the transfer.
fn curlCancelCheck(userdata: ?*anyopaque, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    const flag: *const std.atomic.Value(bool) = @ptrCast(@alignCast(userdata.?));
    return if (flag.load(.acquire)) 1 else 0;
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

    const target = std.Uri.parse(opts.url) catch null;
    const is_https = if (target) |u| std.ascii.eqlIgnoreCase(u.scheme, "https") else false;
    var choice = try chooseProxyAlloc(a, if (target) |u| uriHost(u) else "", is_https, opts.direct);
    defer choice.deinit(a);
    var proxy_z: ?[:0]u8 = null;
    defer if (proxy_z) |z| a.free(z);
    switch (choice) {
        .default => {},
        // An empty proxy string also stops libcurl from reading the proxy variables.
        .direct => _ = curl.curl_easy_setopt(h, curl.CURLOPT_PROXY, @as([*:0]const u8, "")),
        .via => |p| {
            proxy_z = try a.dupeSentinel(u8, p, 0);
            _ = curl.curl_easy_setopt(h, curl.CURLOPT_PROXY, proxy_z.?.ptr);
            // The bypass decision is made above; do not let NO_PROXY change it.
            _ = curl.curl_easy_setopt(h, curl.CURLOPT_NOPROXY, @as([*:0]const u8, ""));
        },
    }
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_TIMEOUT_MS, @as(c_long, opts.timeout_ms));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, @min(opts.timeout_ms, 15_000)));
    if (opts.idle_timeout_ms > 0) {
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_LOW_SPEED_LIMIT, @as(c_long, 1));
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_LOW_SPEED_TIME, @as(c_long, @max(1, opts.idle_timeout_ms / 1000)));
    }
    if (opts.cancel) |flag| {
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_XFERINFOFUNCTION, &curlCancelCheck);
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_XFERINFODATA, @constCast(flag));
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_NOPROGRESS, @as(c_long, 0));
    }
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, if (opts.follow_redirects) 1 else 0));

    const method_z = try a.dupeSentinel(u8, opts.method, 0);
    defer a.free(method_z);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_CUSTOMREQUEST, method_z.ptr);
    if (std.ascii.eqlIgnoreCase(opts.method, "HEAD")) {
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_NOBODY, @as(c_long, 1));
    }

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

    var body_col: BufCollect = .{ .a = a, .max_bytes = opts.max_body_bytes };
    errdefer body_col.list.deinit(a);
    var hdr_col: BufCollect = .{ .a = a, .max_bytes = 64 << 10 };
    errdefer hdr_col.list.deinit(a);

    var stream_ctx: CurlStream = undefined;
    if (sink) |s| {
        stream_ctx = .{ .sink = s, .h = h };
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEFUNCTION, &curlWriteStream);
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEDATA, &stream_ctx);
    } else {
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEFUNCTION, &curlWriteBuf);
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEDATA, &body_col);
    }
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_HEADERFUNCTION, &curlWriteBuf);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_HEADERDATA, &hdr_col);

    const rc = curl.curl_easy_perform(h);
    if (rc != 0) {
        if (choice == .via) {
            var connect_code: c_long = 0;
            _ = curl.curl_easy_getinfo(h, curl.CURLINFO_HTTP_CONNECTCODE, &connect_code);
            if (connect_code == 407) return error.ProxyAuthFailed;
            // CURLE_COULDNT_RESOLVE_PROXY, CURLE_COULDNT_CONNECT (to the proxy), CURLE_PROXY.
            if (rc == 5 or rc == 7 or rc == 97) return error.ProxyUnavailable;
        }
        return error.HttpRequestFailed;
    }
    if (body_col.failed or hdr_col.failed) return error.OutOfMemory;

    var code: c_long = 0;
    _ = curl.curl_easy_getinfo(h, curl.CURLINFO_RESPONSE_CODE, &code);
    if (choice == .via and code == 407) return error.ProxyAuthFailed;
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
    pub extern "winhttp" fn WinHttpSetOption(HINTERNET, u32, ?*const anyopaque, u32) callconv(.winapi) i32;
    pub extern "winhttp" fn WinHttpWebSocketCompleteUpgrade(HINTERNET, usize) callconv(.winapi) ?HINTERNET;
    pub extern "winhttp" fn WinHttpWebSocketSend(HINTERNET, u32, ?*const anyopaque, u32) callconv(.winapi) u32;
    pub extern "winhttp" fn WinHttpWebSocketReceive(HINTERNET, *anyopaque, u32, *u32, *u32) callconv(.winapi) u32;
    pub extern "winhttp" fn WinHttpWebSocketShutdown(HINTERNET, u16, ?*const anyopaque, u32) callconv(.winapi) u32;
    pub extern "winhttp" fn WinHttpWebSocketQueryCloseStatus(HINTERNET, *u16, ?*anyopaque, u32, *u32) callconv(.winapi) u32;
    pub extern "winhttp" fn WinHttpWebSocketClose(HINTERNET, u16, ?*const anyopaque, u32) callconv(.winapi) u32;

    pub const OPTION_UPGRADE_TO_WEB_SOCKET: u32 = 114;
    pub const WS_BINARY_MESSAGE: u32 = 0;
    pub const WS_BINARY_FRAGMENT: u32 = 1;
    pub const WS_UTF8_MESSAGE: u32 = 2;
    pub const WS_UTF8_FRAGMENT: u32 = 3;
    pub const WS_CLOSE: u32 = 4;
} else struct {};

const isLoopbackHost = app_proxy.isLoopbackHost;

fn envProxyWinHttpAlloc(a: Allocator, is_https: bool) ?[:0]u16 {
    if (!is_windows) return null;
    var env = (std.process.Environ{ .block = .global }).createMap(a) catch return null;
    defer env.deinit();
    const raw = (if (is_https) env.get("HTTPS_PROXY") else env.get("HTTP_PROXY")) orelse
        env.get("HTTP_PROXY") orelse
        env.get("ALL_PROXY") orelse
        return null;
    return winHttpProxyNameAlloc(a, raw);
}

/// WinHTTP takes "host:port" without a scheme.
fn winHttpProxyNameAlloc(a: Allocator, raw: []const u8) ?[:0]u16 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    if (std.mem.indexOf(u8, s, "://")) |idx| s = s[idx + 3 ..];
    s = std.mem.trimEnd(u8, s, "/");
    if (s.len == 0) return null;
    return std.unicode.utf8ToUtf16LeAllocZ(a, s) catch null;
}

/// WinHTTP access type and proxy name for one request.
/// WINHTTP_ACCESS_TYPE_NO_PROXY = 1, NAMED_PROXY = 3, AUTOMATIC_PROXY = 4
/// WinHTTP has no SOCKS support, and it would treat a SOCKS host as an HTTP proxy.
fn winHttpAccess(a: Allocator, choice: ProxyChoice, is_https: bool) error{UnsupportedProxy}!struct { access_type: u32, name: ?[:0]u16 } {
    return switch (choice) {
        .direct => .{ .access_type = 1, .name = null },
        .via => |p| blk: {
            if (std.ascii.startsWithIgnoreCase(std.mem.trim(u8, p, " \t"), "socks")) return error.UnsupportedProxy;
            const name = winHttpProxyNameAlloc(a, p);
            break :blk .{ .access_type = if (name != null) 3 else 1, .name = name };
        },
        .default => blk: {
            const name = envProxyWinHttpAlloc(a, is_https);
            break :blk .{ .access_type = if (name != null) 3 else 4, .name = name };
        },
    };
}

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
    var choice = try chooseProxyAlloc(a, host_str, is_https, opts.direct);
    defer choice.deinit(a);
    const access = try winHttpAccess(a, choice, is_https);
    defer if (access.name) |p| a.free(p);
    const access_type = access.access_type;
    const proxy_ptr: ?[*:0]const u16 = if (access.name) |p| p.ptr else null;
    const sess = winhttp.WinHttpOpen(ua.ptr, access_type, proxy_ptr, null, 0) orelse return error.HttpInitFailed;
    defer _ = winhttp.WinHttpCloseHandle(sess);
    const t: i32 = @intCast(opts.timeout_ms);
    const recv_t: i32 = if (opts.idle_timeout_ms > 0) @intCast(@min(opts.idle_timeout_ms, opts.timeout_ms)) else t;
    _ = winhttp.WinHttpSetTimeouts(sess, t, t, t, recv_t);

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
        // WINHTTP_ADDREQ_FLAG_ADD (0x20000000) | WINHTTP_ADDREQ_FLAG_REPLACE (0x80000000)
        _ = winhttp.WinHttpAddRequestHeaders(req, lw.ptr, @intCast(lw.len), 0xA0000000);
    }

    const body_ptr: ?*const anyopaque = if (opts.body.len > 0) opts.body.ptr else null;
    if (winhttp.WinHttpSendRequest(req, null, 0, body_ptr, @intCast(opts.body.len), @intCast(opts.body.len), 0) == 0)
        return if (choice == .via) error.ProxyUnavailable else error.HttpRequestFailed;
    if (winhttp.WinHttpReceiveResponse(req, null) == 0)
        return error.HttpRequestFailed;

    var status_code: u32 = 0;
    var status_sz: u32 = @sizeOf(u32);
    _ = winhttp.WinHttpQueryHeaders(req, 19 | 0x20000000, null, &status_code, &status_sz, null);
    if (choice == .via and status_code == 407) return error.ProxyAuthFailed;
    if (sink) |s| if (s.on_status) |f| f(s.ctx, @intCast(@min(status_code, 999)));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [16384]u8 = undefined;
    while (true) {
        if (opts.cancel) |flag| if (flag.load(.acquire)) return error.HttpRequestFailed;
        var read_n: u32 = 0;
        if (winhttp.WinHttpReadData(req, &buf, buf.len, &read_n) == 0) return error.HttpReadFailed;
        if (read_n == 0) break;
        if (sink) |s| {
            if (!s.on_chunk(s.ctx, buf[0..read_n])) break;
        } else {
            if (opts.max_body_bytes > 0) {
                const rem = opts.max_body_bytes -| out.items.len;
                if (rem == 0) break;
                try out.appendSlice(a, buf[0..@min(read_n, rem)]);
                if (out.items.len >= opts.max_body_bytes) break;
            } else {
                try out.appendSlice(a, buf[0..read_n]);
            }
        }
    }
    return .{
        .status = @intCast(@min(status_code, 999)),
        .body = try out.toOwnedSlice(a),
        .headers = try a.alloc(u8, 0),
    };
}

// ── Outbound WebSocket Client (Windows: WinHTTP; Linux/macOS: UnixWs) ────────────────────

pub const WsMessage = struct {
    is_binary: bool,
    data: []u8,

    pub fn deinit(self: WsMessage, a: Allocator) void {
        a.free(self.data);
    }
};

/// RFC 6455 client for Linux and macOS. WinHTTP does this on Windows.
/// TCP and DNS come from std.Io.net, TLS from std.crypto.tls with the system CA
/// bundle, and an http:// HTTPS_PROXY / HTTP_PROXY / ALL_PROXY is used through CONNECT.
const UnixWs = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    sock_r: std.Io.net.Stream.Reader,
    sock_w: std.Io.net.Stream.Writer,
    tls: ?std.crypto.tls.Client = null,
    ca_lock: std.Io.RwLock = .init,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    sock_rbuf: [tls_buf_len]u8 = undefined,
    sock_wbuf: [tls_buf_len]u8 = undefined,
    tls_rbuf: [tls_buf_len + 8192]u8 = undefined,
    tls_wbuf: [1024]u8 = undefined,
    /// Status code of the close frame the server sent (1006 when none arrived).
    peer_close_code: std.atomic.Value(u16) = .init(1006),

    const tls_buf_len = std.crypto.tls.Client.min_buffer_len;
    const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    /// Same idle receive timeout as the WinHTTP path; relay sends a ping on Timeout.
    const idle_timeout_ms: c_int = 25_000;

    /// Shuts the socket down when the handshake runs past its deadline, so a
    /// silent server cannot block connect forever.
    const Watchdog = struct {
        fd: std.c.fd_t,
        deadline_ms: i64,
        done: std.atomic.Value(bool) = .init(false),
        fired: std.atomic.Value(bool) = .init(false),
        fn run(w: *Watchdog) void {
            const io = std.Io.Threaded.global_single_threaded.io();
            while (!w.done.load(.acquire)) {
                if (std.Io.Clock.awake.now(io).toMilliseconds() >= w.deadline_ms) {
                    w.fired.store(true, .release);
                    _ = std.c.shutdown(w.fd, std.c.SHUT.RDWR);
                    return;
                }
                io.sleep(.fromMilliseconds(20), .awake) catch return;
            }
        }
    };

    fn reader(self: *UnixWs) *std.Io.Reader {
        if (self.tls) |*t| return &t.reader;
        return &self.sock_r.interface;
    }

    fn writer(self: *UnixWs) *std.Io.Writer {
        if (self.tls) |*t| return &t.writer;
        return &self.sock_w.interface;
    }

    fn flush(self: *UnixWs) !void {
        if (self.tls) |*t| t.writer.flush() catch return error.WriteFailed;
        self.sock_w.interface.flush() catch return error.WriteFailed;
    }

    fn proxyFromEnv(is_tls: bool) ?[]const u8 {
        const names: []const [:0]const u8 = if (is_tls)
            &.{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy" }
        else
            &.{ "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" };
        for (names) |n| {
            const v = std.c.getenv(n) orelse continue;
            const s = std.mem.trim(u8, std.mem.span(v), " \t\r\n");
            if (s.len > 0) return s;
        }
        return null;
    }

    fn connect(a: Allocator, is_tls: bool, host_str: []const u8, port: u16, path_full: []const u8, headers: []const HeaderKV, timeout_ms: u32) !*UnixWs {
        const io = std.Io.Threaded.global_single_threaded.io();

        // Dial the proxy when one is configured for this scheme, else the server.
        var dial_host: []const u8 = host_str;
        var dial_port: u16 = port;
        var tunnel: Tunnel = .none;
        // Owns the proxy URL with an added scheme and the decoded SOCKS credentials.
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var choice = try chooseProxyAlloc(a, host_str, is_tls, false);
        defer choice.deinit(a);
        const proxy_url: ?[]const u8 = switch (choice) {
            .direct => null,
            .via => |p| p,
            .default => proxyFromEnv(is_tls),
        };
        if (proxy_url) |p| {
            const purl = if (std.mem.indexOf(u8, p, "://") != null) p else try std.fmt.allocPrint(arena, "http://{s}", .{p});
            const pu = std.Uri.parse(purl) catch return error.InvalidUrl;
            dial_host = switch (pu.host orelse return error.InvalidUrl) {
                .raw => |s| s,
                .percent_encoded => |s| s,
            };
            if (std.ascii.eqlIgnoreCase(pu.scheme, "http")) {
                dial_port = pu.port orelse 80;
                tunnel = .http;
            } else if (socks5.kindOf(pu.scheme)) |kind| {
                dial_port = pu.port orelse socks5.default_port;
                tunnel = .{ .socks = .{
                    .kind = kind,
                    .user = if (pu.user) |c| try c.toRawMaybeAlloc(arena) else "",
                    .pass = if (pu.password) |c| try c.toRawMaybeAlloc(arena) else "",
                } };
            } else return error.UnsupportedProxy;
        }
        // dial_host may point into the environment block, which stays alive, into
        // the proxy choice or into the arena, which live until the function returns.
        const hn = std.Io.net.HostName.init(dial_host) catch return error.InvalidUrl;
        const stream = hn.connect(io, dial_port, .{ .mode = .stream }) catch return error.HttpConnectFailed;
        var stream_owned = true;
        errdefer if (stream_owned) stream.close(io);

        const self = try a.create(UnixWs);
        errdefer a.destroy(self);
        self.* = .{ .io = io, .stream = stream, .sock_r = undefined, .sock_w = undefined };
        self.sock_r = stream.reader(io, &self.sock_rbuf);
        self.sock_w = stream.writer(io, &self.sock_wbuf);
        stream_owned = false;
        errdefer self.closeAll(a);

        var dog: Watchdog = .{
            .fd = stream.socket.handle,
            .deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms,
        };
        const dog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&dog});
        defer {
            dog.done.store(true, .release);
            dog_thread.join();
        }
        self.handshake(a, is_tls, tunnel, host_str, port, path_full, headers) catch |err| {
            if (dog.fired.load(.acquire)) return error.Timeout;
            return err;
        };
        return self;
    }

    /// How the socket reaches the WebSocket server.
    const Tunnel = union(enum) {
        none,
        /// HTTP CONNECT through an http:// proxy.
        http,
        socks: struct { kind: socks5.Kind, user: []const u8, pass: []const u8 },
    };

    fn handshake(self: *UnixWs, a: Allocator, is_tls: bool, tunnel: Tunnel, host_str: []const u8, port: u16, path_full: []const u8, headers: []const HeaderKV) !void {
        const io = self.io;
        if (tunnel == .socks) {
            const s = tunnel.socks;
            const target: socks5.Target = switch (s.kind) {
                .socks5h => .{ .name = host_str },
                .socks5 => .{ .ip = socks5.resolveFirst(io, host_str) catch |err| switch (err) {
                    error.UnknownHostName => return error.HttpConnectFailed,
                    error.InvalidUrl => return error.InvalidUrl,
                } },
            };
            try socks5.handshake(&self.sock_r.interface, &self.sock_w.interface, target, port, .{ .user = s.user, .pass = s.pass });
        }
        if (tunnel == .http) {
            const w = &self.sock_w.interface;
            w.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n\r\n", .{ host_str, port, host_str, port }) catch return error.HttpRequestFailed;
            w.flush() catch return error.HttpRequestFailed;
            const r = &self.sock_r.interface;
            const line = r.takeDelimiterInclusive('\n') catch return error.HttpRequestFailed;
            if (line.len < 12 or !std.mem.eql(u8, line[9..12], "200")) return error.ProxyConnectFailed;
            while (true) {
                const l = r.takeDelimiterInclusive('\n') catch return error.HttpRequestFailed;
                if (std.mem.trimEnd(u8, l, "\r\n").len == 0) break;
            }
        }
        if (is_tls) {
            const now = std.Io.Clock.real.now(io);
            self.ca_bundle.rescan(a, io, now) catch return error.CertificateBundleLoadFailure;
            var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
            io.random(&entropy);
            self.tls = std.crypto.tls.Client.init(&self.sock_r.interface, &self.sock_w.interface, .{
                .host = .{ .explicit = host_str },
                .ca = .{ .bundle = .{ .gpa = a, .io = io, .lock = &self.ca_lock, .bundle = &self.ca_bundle } },
                .read_buffer = &self.tls_rbuf,
                .write_buffer = &self.tls_wbuf,
                .entropy = &entropy,
                .realtime_now = now,
            }) catch return error.TlsInitializationFailed;
        }

        var key_raw: [16]u8 = undefined;
        io.random(&key_raw);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &key_raw);

        const w = self.writer();
        w.print("GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\nUser-Agent: Kephal/0.2\r\n", .{ path_full, host_str, port, &key }) catch return error.HttpRequestFailed;
        for (headers) |hdr| w.print("{s}: {s}\r\n", .{ hdr.name, hdr.value }) catch return error.HttpRequestFailed;
        w.writeAll("\r\n") catch return error.HttpRequestFailed;
        self.flush() catch return error.HttpRequestFailed;

        const r = self.reader();
        const status_line = r.takeDelimiterInclusive('\n') catch return error.HttpRequestFailed;
        if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 101")) return error.WsHandshakeRejected;
        var sha: [20]u8 = undefined;
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(&key);
        hasher.update(ws_guid);
        hasher.final(&sha);
        var want: [28]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&want, &sha);
        var accepted = false;
        while (true) {
            const line = std.mem.trimEnd(u8, r.takeDelimiterInclusive('\n') catch return error.HttpRequestFailed, "\r\n");
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "Sec-WebSocket-Accept"))
                accepted = std.mem.eql(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"), &want);
        }
        if (!accepted) return error.WsHandshakeRejected;
    }

    /// True when the socket or a reader buffer has data; false on timeout.
    fn waitReadable(self: *UnixWs, timeout_ms: c_int) !bool {
        if (self.reader().bufferedLen() > 0) return true;
        if (self.sock_r.interface.bufferedLen() > 0) return true;
        var fds = [_]std.c.pollfd{.{ .fd = self.stream.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
        const rc = std.c.poll(&fds, 1, timeout_ms);
        if (rc < 0) return error.WsReceiveFailed;
        return rc > 0;
    }

    fn writeFrame(self: *UnixWs, opcode: u8, payload: []const u8) !void {
        var hdr: [14]u8 = undefined;
        var n: usize = 2;
        hdr[0] = 0x80 | opcode;
        if (payload.len < 126) {
            hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 0xffff) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            n = 4;
        } else {
            hdr[1] = 0x80 | 127;
            std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
            n = 10;
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        @memcpy(hdr[n .. n + 4], &mask);
        n += 4;
        const w = self.writer();
        w.writeAll(hdr[0..n]) catch return error.WsSendFailed;
        var chunk: [4096]u8 = undefined;
        var off: usize = 0;
        while (off < payload.len) {
            const take = @min(chunk.len, payload.len - off);
            for (0..take) |i| chunk[i] = payload[off + i] ^ mask[(off + i) % 4];
            w.writeAll(chunk[0..take]) catch return error.WsSendFailed;
            off += take;
        }
        self.flush() catch return error.WsSendFailed;
    }

    /// Reads one whole data message. Answers pings; a close frame ends the connection.
    fn readMessage(self: *UnixWs, a: Allocator, max_bytes: usize, send_mu: *std.Io.Mutex) !WsMessage {
        if (!try self.waitReadable(idle_timeout_ms)) return error.Timeout;
        const r = self.reader();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var is_binary = false;
        while (true) {
            const h2 = r.takeArray(2) catch return error.ConnectionClosed;
            const fin = h2[0] & 0x80 != 0;
            const opcode = h2[0] & 0x0f;
            const masked = h2[1] & 0x80 != 0;
            var len: u64 = h2[1] & 0x7f;
            if (len == 126) {
                len = std.mem.readInt(u16, r.takeArray(2) catch return error.ConnectionClosed, .big);
            } else if (len == 127) {
                len = std.mem.readInt(u64, r.takeArray(8) catch return error.ConnectionClosed, .big);
            }
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) mask = (r.takeArray(4) catch return error.ConnectionClosed).*;
            if (opcode >= 8) {
                // Control frame: at most 125 bytes.
                if (len > 125) return error.WsReceiveFailed;
                var ctl: [125]u8 = undefined;
                const body = ctl[0..@intCast(len)];
                r.readSliceAll(body) catch return error.ConnectionClosed;
                for (body, 0..) |*b, i| b.* ^= mask[i % 4];
                switch (opcode) {
                    0x8 => {
                        if (body.len >= 2) self.peer_close_code.store(std.mem.readInt(u16, body[0..2], .big), .release);
                        return error.ConnectionClosed;
                    },
                    0x9 => {
                        send_mu.lockUncancelable(self.io);
                        defer send_mu.unlock(self.io);
                        try self.writeFrame(0xA, body);
                    },
                    else => {},
                }
                continue;
            }
            if (opcode == 0x2) is_binary = true;
            if (out.items.len + len > max_bytes) return error.MessageTooLarge;
            const dst = try out.addManyAsSlice(a, @intCast(len));
            r.readSliceAll(dst) catch return error.ConnectionClosed;
            if (masked) for (dst, 0..) |*b, i| {
                b.* ^= mask[i % 4];
            };
            if (fin) break;
        }
        return .{ .is_binary = is_binary, .data = try out.toOwnedSlice(a) };
    }

    fn shutdownSocket(self: *UnixWs) void {
        _ = std.c.shutdown(self.stream.socket.handle, std.c.SHUT.RDWR);
    }

    fn closeAll(self: *UnixWs, a: Allocator) void {
        self.stream.close(self.io);
        self.ca_bundle.deinit(a);
    }

    fn destroy(self: *UnixWs, a: Allocator) void {
        self.shutdownSocket();
        self.closeAll(a);
        a.destroy(self);
    }
};

pub const WsConn = struct {
    sess: if (is_windows) ?winhttp.HINTERNET else ?*anyopaque = null,
    conn: if (is_windows) ?winhttp.HINTERNET else ?*anyopaque = null,
    ws: if (is_windows) ?winhttp.HINTERNET else ?*anyopaque = null,
    closed: std.atomic.Value(bool) = .init(false),
    send_mu: std.Io.Mutex = .init,
    unix: if (is_windows) void else ?*UnixWs = if (is_windows) {} else null,

    pub fn connect(a: Allocator, ws_url: []const u8, headers: []const HeaderKV, timeout_ms: u32) !*WsConn {
        const uri = try std.Uri.parse(ws_url);
        const is_tls = std.ascii.eqlIgnoreCase(uri.scheme, "wss") or std.ascii.eqlIgnoreCase(uri.scheme, "https");
        if (!is_tls and !std.ascii.eqlIgnoreCase(uri.scheme, "ws") and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
            return error.InvalidUrl;
        }
        const host_str = switch (uri.host orelse return error.InvalidUrl) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        const port: u16 = uri.port orelse (if (is_tls) @as(u16, 443) else 80);
        const path_raw = switch (uri.path) {
            .raw => |s| if (s.len == 0) "/" else s,
            .percent_encoded => |s| if (s.len == 0) "/" else s,
        };
        const path_full = if (uri.query) |q| switch (q) {
            .raw => |qs| try std.fmt.allocPrint(a, "{s}?{s}", .{ path_raw, qs }),
            .percent_encoded => |qs| try std.fmt.allocPrint(a, "{s}?{s}", .{ path_raw, qs }),
        } else try a.dupe(u8, path_raw);
        defer a.free(path_full);
        if (!is_windows) {
            const u = try UnixWs.connect(a, is_tls, host_str, port, path_full, headers, timeout_ms);
            errdefer u.destroy(a);
            const self = try a.create(WsConn);
            self.* = .{ .unix = u };
            return self;
        }

        const ua = try std.unicode.utf8ToUtf16LeAllocZ(a, "Kephal/0.2");
        defer a.free(ua);
        var choice = try chooseProxyAlloc(a, host_str, is_tls, false);
        defer choice.deinit(a);
        const access = try winHttpAccess(a, choice, is_tls);
        defer if (access.name) |p| a.free(p);
        const access_type = access.access_type;
        const proxy_ptr: ?[*:0]const u16 = if (access.name) |p| p.ptr else null;

        const sess = winhttp.WinHttpOpen(ua.ptr, access_type, proxy_ptr, null, 0) orelse return error.HttpInitFailed;
        errdefer _ = winhttp.WinHttpCloseHandle(sess);
        const t: i32 = @intCast(timeout_ms);
        _ = winhttp.WinHttpSetTimeouts(sess, t, t, t, t);

        const host_w = try std.unicode.utf8ToUtf16LeAllocZ(a, host_str);
        defer a.free(host_w);
        const conn = winhttp.WinHttpConnect(sess, host_w.ptr, port, 0) orelse return error.HttpConnectFailed;
        errdefer _ = winhttp.WinHttpCloseHandle(conn);

        const meth_w = try std.unicode.utf8ToUtf16LeAllocZ(a, "GET");
        defer a.free(meth_w);
        const path_w = try std.unicode.utf8ToUtf16LeAllocZ(a, path_full);
        defer a.free(path_w);
        const req = winhttp.WinHttpOpenRequest(conn, meth_w.ptr, path_w.ptr, null, null, null, if (is_tls) 0x00800000 else 0) orelse return error.HttpRequestFailed;
        defer _ = winhttp.WinHttpCloseHandle(req);

        if (winhttp.WinHttpSetOption(req, winhttp.OPTION_UPGRADE_TO_WEB_SOCKET, null, 0) == 0) {
            return error.WsUpgradeFailed;
        }
        for (headers) |hdr| {
            const line = try std.fmt.allocPrint(a, "{s}: {s}\r\n", .{ hdr.name, hdr.value });
            defer a.free(line);
            const lw = try std.unicode.utf8ToUtf16LeAllocZ(a, line);
            defer a.free(lw);
            _ = winhttp.WinHttpAddRequestHeaders(req, lw.ptr, @intCast(lw.len), 0xA0000000);
        }

        if (winhttp.WinHttpSendRequest(req, null, 0, null, 0, 0, 0) == 0) return error.HttpRequestFailed;
        if (winhttp.WinHttpReceiveResponse(req, null) == 0) return error.HttpRequestFailed;

        var status_code: u32 = 0;
        var status_sz: u32 = @sizeOf(u32);
        _ = winhttp.WinHttpQueryHeaders(req, 19 | 0x20000000, null, &status_code, &status_sz, null);
        if (status_code != 101) return error.WsHandshakeRejected;

        const ws = winhttp.WinHttpWebSocketCompleteUpgrade(req, 0) orelse return error.WsUpgradeFailed;
        errdefer _ = winhttp.WinHttpCloseHandle(ws);
        // Use 25s receive timeout so idle ticks cleanly send relay keepalive pings.
        _ = winhttp.WinHttpSetTimeouts(ws, t, t, t, 25_000);

        const self = try a.create(WsConn);
        self.* = .{ .sess = sess, .conn = conn, .ws = ws };
        return self;
    }

    pub fn sendText(self: *WsConn, text: []const u8) !void {
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.send_mu.lockUncancelable(io);
        defer self.send_mu.unlock(io);
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        if (!is_windows) {
            const u = self.unix orelse return error.ConnectionClosed;
            return u.writeFrame(0x1, text);
        }
        const ws = self.ws orelse return error.ConnectionClosed;
        const ptr: ?*const anyopaque = if (text.len > 0) text.ptr else null;
        if (winhttp.WinHttpWebSocketSend(ws, winhttp.WS_UTF8_MESSAGE, ptr, @intCast(text.len)) != 0) {
            return error.WsSendFailed;
        }
    }

    /// Sends one binary message.
    pub fn sendBinary(self: *WsConn, data: []const u8) !void {
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.send_mu.lockUncancelable(io);
        defer self.send_mu.unlock(io);
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        if (!is_windows) {
            const u = self.unix orelse return error.ConnectionClosed;
            return u.writeFrame(0x2, data);
        }
        const ws = self.ws orelse return error.ConnectionClosed;
        const ptr: ?*const anyopaque = if (data.len > 0) data.ptr else null;
        if (winhttp.WinHttpWebSocketSend(ws, winhttp.WS_BINARY_MESSAGE, ptr, @intCast(data.len)) != 0) return error.WsSendFailed;
    }

    /// Sends a close frame with a status code and reason (at most 123 bytes).
    /// It does not wait for the reply; call signalClose or destroy after it.
    pub fn sendClose(self: *WsConn, code: u16, reason: []const u8) void {
        if (self.closed.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.send_mu.lockUncancelable(io);
        defer self.send_mu.unlock(io);
        const r = reason[0..@min(reason.len, 123)];
        if (!is_windows) {
            const u = self.unix orelse return;
            var body: [125]u8 = undefined;
            std.mem.writeInt(u16, body[0..2], code, .big);
            @memcpy(body[2..][0..r.len], r);
            u.writeFrame(0x8, body[0 .. 2 + r.len]) catch {};
            return;
        }
        const ws = self.ws orelse return;
        const ptr: ?*const anyopaque = if (r.len > 0) r.ptr else null;
        _ = winhttp.WinHttpWebSocketShutdown(ws, code, ptr, @intCast(r.len));
    }

    /// Status code of the close frame the server sent, or 1006 when none arrived.
    pub fn closeCode(self: *WsConn) u16 {
        if (!is_windows) {
            const u = self.unix orelse return 1006;
            return u.peer_close_code.load(.acquire);
        }
        const ws = self.ws orelse return 1006;
        var code: u16 = 0;
        var n: u32 = 0;
        if (winhttp.WinHttpWebSocketQueryCloseStatus(ws, &code, null, 0, &n) != 0) return 1006;
        return code;
    }

    pub fn recvAlloc(self: *WsConn, a: Allocator, max_bytes: usize) !WsMessage {
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        if (!is_windows) {
            const u = self.unix orelse return error.ConnectionClosed;
            return u.readMessage(a, max_bytes, &self.send_mu) catch |err| {
                if (self.closed.load(.acquire)) return error.ConnectionClosed;
                return err;
            };
        }
        const ws = self.ws orelse return error.ConnectionClosed;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var buf: [8192]u8 = undefined;
        var is_binary = false;
        while (true) {
            var read_n: u32 = 0;
            var btype: u32 = 0;
            const rc = winhttp.WinHttpWebSocketReceive(ws, &buf, buf.len, &read_n, &btype);
            if (rc != 0) {
                if (rc == 12002) return error.Timeout; // ERROR_WINHTTP_TIMEOUT
                return error.WsReceiveFailed;
            }
            if (btype == winhttp.WS_CLOSE) return error.ConnectionClosed;
            if (btype == winhttp.WS_BINARY_MESSAGE or btype == winhttp.WS_BINARY_FRAGMENT) is_binary = true;
            if (out.items.len + read_n > max_bytes) return error.MessageTooLarge;
            try out.appendSlice(a, buf[0..read_n]);
            if (btype == winhttp.WS_UTF8_MESSAGE or btype == winhttp.WS_BINARY_MESSAGE) {
                return .{ .is_binary = is_binary, .data = try out.toOwnedSlice(a) };
            }
        }
    }

    /// Signals close to unblock any pending receiver. Safe to call from another thread.
    pub fn signalClose(self: *WsConn) void {
        if (self.closed.swap(true, .acq_rel)) return;
        if (!is_windows) {
            // Wakes a receiver blocked in poll or read; destroy closes the socket.
            if (self.unix) |u| u.shutdownSocket();
            return;
        }
        if (self.ws) |ws| {
            _ = winhttp.WinHttpWebSocketClose(ws, 1000, null, 0);
        }
    }

    pub fn destroy(self: *WsConn, a: Allocator) void {
        if (is_windows) {
            self.signalClose();
            if (self.ws) |ws| _ = winhttp.WinHttpCloseHandle(ws);
            if (self.conn) |c| _ = winhttp.WinHttpCloseHandle(c);
            if (self.sess) |s| _ = winhttp.WinHttpCloseHandle(s);
            self.ws = null;
            self.conn = null;
            self.sess = null;
        } else if (self.unix) |u| {
            self.closed.store(true, .release);
            u.destroy(a);
            self.unix = null;
        }
        a.destroy(self);
    }
};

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
    server: std.Io.net.Server,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    opts: Options = .{},
    /// Concurrent mode: client sockets that a worker thread still serves.
    conn_mu: std.Io.Mutex = .init,
    conns: std.ArrayList(std.Io.net.Socket.Handle) = .empty,
    active: std.atomic.Value(usize) = .init(0),

    pub const Options = struct {
        /// Serve each connection on its own thread, so one long response does
        /// not block other clients. The handler must be safe to run in parallel.
        concurrent: bool = false,
        /// POSIX: close a connection when no request byte arrives for this long
        /// (`0` = wait without limit).
        read_timeout_ms: u32 = 0,
    };

    /// Client socket handle. It is `std.c.fd_t` on every target: an fd on POSIX, a HANDLE on Windows.
    pub const HandlerFn = *const fn (ctx: *anyopaque, req: HttpRequest, client_fd: std.c.fd_t) void;

    comptime {
        std.debug.assert(std.c.fd_t == std.Io.net.Socket.Handle);
    }

    pub fn start(a: Allocator, ctx: *anyopaque, handler: HandlerFn) !*LoopbackServer {
        return startWith(a, ctx, handler, .{});
    }

    pub fn startWith(a: Allocator, ctx: *anyopaque, handler: HandlerFn, opts: Options) !*LoopbackServer {
        const io = std.Io.Threaded.global_single_threaded.io();
        const self = try a.create(LoopbackServer);
        errdefer a.destroy(self);

        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = addr.listen(io, .{}) catch return error.SocketListenFailed;
        errdefer server.deinit(io);

        self.* = .{
            .allocator = a,
            .server = server,
            .port = server.socket.address.getPort(),
            .opts = opts,
        };
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{ self, ctx, handler });
        return self;
    }

    pub fn stop(self: *LoopbackServer) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.stopping.store(true, .release);
        // Darwin can leave accept blocked after shutdown on a listening
        // socket. A local connection wakes it without closing the descriptor
        // under the worker. The stopping flag keeps it out of the handler.
        if (builtin.os.tag != .linux or std.c.shutdown(self.server.socket.handle, std.c.SHUT.RDWR) != 0) {
            const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
            if (addr.connect(io, .{ .mode = .stream })) |wake| wake.close(io) else |_| {}
        }
        if (self.thread) |t| t.join();
        // Concurrent mode: end the open client connections, then wait for
        // their workers. A worker blocked on upstream stops when its handler
        // sees the closed socket or its own stop flag.
        {
            self.conn_mu.lockUncancelable(io);
            defer self.conn_mu.unlock(io);
            if (builtin.os.tag != .windows) {
                for (self.conns.items) |h| _ = std.c.shutdown(h, std.c.SHUT.RDWR);
            }
        }
        while (self.active.load(.acquire) != 0) io.sleep(.fromMilliseconds(5), .awake) catch {};
        self.conns.deinit(self.allocator);
        self.server.deinit(io);
        self.allocator.destroy(self);
    }

    /// Number of connections that worker threads serve now (concurrent mode).
    pub fn activeConnections(self: *LoopbackServer) usize {
        return self.active.load(.acquire);
    }

    fn acceptLoop(self: *LoopbackServer, ctx: *anyopaque, handler: HandlerFn) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(io) catch {
                if (self.stopping.load(.acquire)) return;
                continue;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(io);
                return;
            }
            if (self.opts.concurrent and self.track(stream)) {
                if (std.Thread.spawn(.{}, connMain, .{ self, stream, ctx, handler })) |t| {
                    t.detach();
                    continue;
                } else |_| {
                    self.untrack(stream);
                    _ = self.active.fetchSub(1, .acq_rel);
                }
            }
            defer stream.close(io);
            handleOne(self.allocator, stream, ctx, handler, self.opts.read_timeout_ms);
        }
    }

    fn connMain(self: *LoopbackServer, stream: std.Io.net.Stream, ctx: *anyopaque, handler: HandlerFn) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        handleOne(self.allocator, stream, ctx, handler, self.opts.read_timeout_ms);
        // Leave the list before close, so stop() never shuts down a reused descriptor.
        self.untrack(stream);
        stream.close(io);
        _ = self.active.fetchSub(1, .acq_rel);
    }

    fn track(self: *LoopbackServer, stream: std.Io.net.Stream) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.conn_mu.lockUncancelable(io);
        defer self.conn_mu.unlock(io);
        self.conns.append(self.allocator, stream.socket.handle) catch return false;
        _ = self.active.fetchAdd(1, .acq_rel);
        return true;
    }

    /// Removes the socket from the list that stop() shuts down.
    fn untrack(self: *LoopbackServer, stream: std.Io.net.Stream) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.conn_mu.lockUncancelable(io);
        defer self.conn_mu.unlock(io);
        for (self.conns.items, 0..) |h, i| if (h == stream.socket.handle) {
            _ = self.conns.swapRemove(i);
            break;
        };
    }


    /// One read call; 0 means the peer closed, the read failed, or no byte
    /// arrived within `timeout_ms` (0 = wait without limit; POSIX only).
    /// A poll() wait is used because std treats EAGAIN from SO_RCVTIMEO as a bug.
    fn readSome(stream: std.Io.net.Stream, buf: []u8, timeout_ms: u32) usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        if (builtin.os.tag != .windows and timeout_ms > 0) {
            var fds = [_]std.c.pollfd{.{ .fd = stream.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
            const rc = std.c.poll(&fds, 1, @intCast(@min(timeout_ms, std.math.maxInt(i32))));
            if (rc <= 0) return 0;
        }
        var data = [_][]u8{buf};
        return stream.read(io, &data) catch 0;
    }

    fn handleOne(a: Allocator, stream: std.Io.net.Stream, ctx: *anyopaque, handler: HandlerFn, read_timeout_ms: u32) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        var tmp: [4096]u8 = undefined;
        var header_end: ?usize = null;
        while (header_end == null and buf.items.len < 65536) {
            const n = readSome(stream, &tmp, read_timeout_ms);
            if (n == 0) return;
            buf.appendSlice(a, tmp[0..n]) catch return;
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
            const n = readSome(stream, &tmp, read_timeout_ms);
            if (n == 0) break;
            buf.appendSlice(a, tmp[0..n]) catch return;
        }
        const body = if (buf.items.len >= body_start) buf.items[body_start..@min(buf.items.len, body_start + content_len)] else "";
        handler(ctx, .{
            .method = method,
            .target = target,
            .headers_raw = headers_raw,
            .body = body,
        }, stream.socket.handle);
    }

    pub fn writeResponse(a: Allocator, cfd: std.c.fd_t, status: u16, content_type: []const u8, body: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const hdr = std.fmt.allocPrint(a, "HTTP/1.1 {d} OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return;
        defer a.free(hdr);
        const stream: std.Io.net.Stream = .{ .socket = .{ .handle = cfd, .address = .{ .ip4 = .loopback(0) } } };
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        w.interface.writeAll(hdr) catch return;
        w.interface.writeAll(body) catch return;
        w.interface.flush() catch return;
    }
};

test "LoopbackServer can stop while idle without dispatching its wake connection" {
    var called = false;
    const handler = struct {
        fn handle(ctx: *anyopaque, _: HttpRequest, _: std.c.fd_t) void {
            const invoked: *bool = @ptrCast(@alignCast(ctx));
            invoked.* = true;
        }
    }.handle;
    const srv = try LoopbackServer.start(std.testing.allocator, &called, handler);
    srv.stop();
    try std.testing.expect(!called);
}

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

test "WsConn on Unix: handshake, text echo, server ping, close" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    // Fake WebSocket server: answers the upgrade, pings, echoes one text frame, then closes.
    const Server = struct {
        got_pong: bool = false,
        fn readAll(fd: std.c.fd_t, buf: []u8) bool {
            var off: usize = 0;
            while (off < buf.len) {
                const n = std.c.read(fd, buf[off..].ptr, buf.len - off);
                if (n <= 0) return false;
                off += @intCast(n);
            }
            return true;
        }
        /// Reads one masked client frame (payload < 126 bytes).
        fn readFrame(fd: std.c.fd_t, out: *[125]u8) ?struct { op: u8, len: usize } {
            var h2: [2]u8 = undefined;
            if (!readAll(fd, &h2)) return null;
            if (h2[1] & 0x80 == 0) return null; // client frames must be masked
            const len: usize = h2[1] & 0x7f;
            if (len > 125) return null;
            var mask: [4]u8 = undefined;
            if (!readAll(fd, &mask)) return null;
            if (!readAll(fd, out[0..len])) return null;
            for (out[0..len], 0..) |*b, i| b.* ^= mask[i % 4];
            return .{ .op = h2[0] & 0x0f, .len = len };
        }
        fn handle(ctx: *anyopaque, req: HttpRequest, cfd: std.c.fd_t) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const key = req.header("Sec-WebSocket-Key") orelse return;
            var sha: [20]u8 = undefined;
            var hasher = std.crypto.hash.Sha1.init(.{});
            hasher.update(key);
            hasher.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
            hasher.final(&sha);
            var acc: [28]u8 = undefined;
            _ = std.base64.standard.Encoder.encode(&acc, &sha);
            var hb: [256]u8 = undefined;
            const resp = std.fmt.bufPrint(&hb, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&acc}) catch return;
            _ = std.c.write(cfd, resp.ptr, resp.len);
            var buf: [125]u8 = undefined;
            const f = readFrame(cfd, &buf) orelse return;
            if (f.op != 0x1) return;
            // Ping first; the client must answer with a pong before it sees the echo.
            _ = std.c.write(cfd, "\x89\x02hi", 4);
            var pbuf: [125]u8 = undefined;
            const p = readFrame(cfd, &pbuf) orelse return;
            self.got_pong = p.op == 0xA and std.mem.eql(u8, pbuf[0..p.len], "hi");
            const echo_hdr = [2]u8{ 0x81, @intCast(f.len) };
            _ = std.c.write(cfd, &echo_hdr, 2);
            _ = std.c.write(cfd, &buf, f.len);
            _ = std.c.write(cfd, "\x88\x00", 2);
        }
    };
    var srv_state: Server = .{};
    const srv = try LoopbackServer.start(a, &srv_state, Server.handle);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/relay/ws", .{srv.port});
    defer a.free(url);

    const ws = try WsConn.connect(a, url, &.{.{ .name = "X-Test", .value = "1" }}, 5000);
    defer ws.destroy(a);
    try ws.sendText("hello relay");
    const msg = try ws.recvAlloc(a, 1024);
    defer msg.deinit(a);
    try std.testing.expect(!msg.is_binary);
    try std.testing.expectEqualStrings("hello relay", msg.data);
    try std.testing.expect(srv_state.got_pong);
    try std.testing.expectError(error.ConnectionClosed, ws.recvAlloc(a, 1024));
}

test "WsConn on Unix: signalClose wakes a blocked receiver" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Server = struct {
        fn handle(_: *anyopaque, req: HttpRequest, cfd: std.c.fd_t) void {
            const key = req.header("Sec-WebSocket-Key") orelse return;
            var sha: [20]u8 = undefined;
            var hasher = std.crypto.hash.Sha1.init(.{});
            hasher.update(key);
            hasher.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
            hasher.final(&sha);
            var acc: [28]u8 = undefined;
            _ = std.base64.standard.Encoder.encode(&acc, &sha);
            var hb: [256]u8 = undefined;
            const resp = std.fmt.bufPrint(&hb, "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&acc}) catch return;
            _ = std.c.write(cfd, resp.ptr, resp.len);
            // Hold the connection open until the client goes away.
            var b: [64]u8 = undefined;
            while (std.c.read(cfd, &b, b.len) > 0) {}
        }
    };
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, Server.handle);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/", .{srv.port});
    defer a.free(url);
    const ws = try WsConn.connect(a, url, &.{}, 5000);
    defer ws.destroy(a);
    const Closer = struct {
        fn run(c: *WsConn) void {
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(100), .awake) catch {};
            c.signalClose();
        }
    };
    const th = try std.Thread.spawn(.{}, Closer.run, .{ws});
    defer th.join();
    try std.testing.expectError(error.ConnectionClosed, ws.recvAlloc(a, 1024));
}

test "WsConn rejects a server that does not upgrade" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Server = struct {
        fn handle(_: *anyopaque, _: HttpRequest, cfd: std.c.fd_t) void {
            LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 404, "text/plain", "no");
        }
    };
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, Server.handle);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/", .{srv.port});
    defer a.free(url);
    try std.testing.expectError(error.WsHandshakeRejected, WsConn.connect(a, url, &.{}, 5000));
}

test "WsConn wss to a plain server fails with an error" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Server = struct {
        fn handle(_: *anyopaque, _: HttpRequest, _: std.c.fd_t) void {}
    };
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, Server.handle);
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "wss://127.0.0.1:{d}/", .{srv.port});
    defer a.free(url);
    // The plain server never answers the TLS hello; the watchdog ends the wait.
    try std.testing.expectError(error.Timeout, WsConn.connect(a, url, &.{}, 500));
}

// -- SOCKS5 application proxy ----------------------------------------------------

test {
    _ = socks5;
}

fn installTestProxy(url: []const u8) !void {
    const settings = try std.fmt.allocPrint(std.testing.allocator, "{{\"proxy\":{{\"mode\":\"manual\",\"url\":\"{s}\"}}}}", .{url});
    defer std.testing.allocator.free(settings);
    try app_proxy.installFromSettings(settings);
}

test "fetch through a SOCKS5 proxy: socks5h sends the host name, socks5 sends a local IP" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    // Echoes the Host header, so the body proves which target the tunnel served.
    const handler = struct {
        fn handle(_: *anyopaque, req: HttpRequest, cfd: std.c.fd_t) void {
            LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 200, "text/plain", req.header("Host") orelse "");
        }
    }.handle;
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, handler);
    defer srv.stop();

    const Case = struct { scheme: []const u8, auth: []const u8, host: []const u8, atyp: u8 };
    for ([_]Case{
        .{ .scheme = "socks5h", .auth = "alice:s3cret@", .host = "kephal-socks.invalid", .atyp = 3 },
        // 0.0.0.0 is not a loopback host, so it goes through the proxy as an IPv4 address.
        .{ .scheme = "socks5", .auth = "", .host = "0.0.0.0", .atyp = 1 },
    }) |c| {
        var fake: socks5.FakeServer = .{
            .target_port = srv.port,
            .user = if (c.auth.len > 0) "alice" else "",
            .pass = "s3cret",
        };
        try fake.start();
        defer fake.stop();
        const purl = try std.fmt.allocPrint(a, "{s}://{s}127.0.0.1:{d}", .{ c.scheme, c.auth, fake.port });
        defer a.free(purl);
        try installTestProxy(purl);
        defer app_proxy.resetForTesting();

        const url = try std.fmt.allocPrint(a, "http://{s}:8080/x", .{c.host});
        defer a.free(url);
        const resp = try fetch(a, .{ .url = url, .timeout_ms = 5000 });
        defer resp.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const want_host = try std.fmt.allocPrint(a, "{s}:8080", .{c.host});
        defer a.free(want_host);
        try std.testing.expectEqualStrings(want_host, resp.body);

        fake.stop();
        try std.testing.expectEqual(@as(u32, 1), fake.tunnels);
        try std.testing.expectEqual(c.atyp, fake.atyp);
        try std.testing.expectEqual(@as(u16, 8080), fake.req_port);
        if (c.atyp == 3) {
            try std.testing.expectEqualStrings(c.host, fake.name());
        } else {
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &fake.ip4);
        }
    }
}

test "WsConn on Unix through a socks5h proxy with credentials" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Server = struct {
        fn handle(_: *anyopaque, req: HttpRequest, cfd: std.c.fd_t) void {
            const key = req.header("Sec-WebSocket-Key") orelse return;
            var sha: [20]u8 = undefined;
            var hasher = std.crypto.hash.Sha1.init(.{});
            hasher.update(key);
            hasher.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
            hasher.final(&sha);
            var acc: [28]u8 = undefined;
            _ = std.base64.standard.Encoder.encode(&acc, &sha);
            var hb: [256]u8 = undefined;
            const resp = std.fmt.bufPrint(&hb, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&acc}) catch return;
            _ = std.c.write(cfd, resp.ptr, resp.len);
            // Hold the connection open until the client goes away.
            var b: [64]u8 = undefined;
            while (std.c.read(cfd, &b, b.len) > 0) {}
        }
    };
    var dummy: u8 = 0;
    const srv = try LoopbackServer.start(a, &dummy, Server.handle);
    defer srv.stop();
    var fake: socks5.FakeServer = .{ .target_port = srv.port, .user = "bob", .pass = "p@ss" };
    try fake.start();
    defer fake.stop();
    // The password is percent-encoded in the URL and decoded for the proxy.
    const purl = try std.fmt.allocPrint(a, "socks5h://bob:p%40ss@127.0.0.1:{d}", .{fake.port});
    defer a.free(purl);
    try installTestProxy(purl);
    defer app_proxy.resetForTesting();

    const ws = try WsConn.connect(a, "ws://kephal-socks.invalid:9000/relay/ws", &.{}, 5000);
    ws.destroy(a);

    fake.stop();
    try std.testing.expectEqual(@as(u32, 1), fake.tunnels);
    try std.testing.expectEqual(@as(u8, 3), fake.atyp);
    try std.testing.expectEqualStrings("kephal-socks.invalid", fake.name());
    try std.testing.expectEqual(@as(u16, 9000), fake.req_port);
}
