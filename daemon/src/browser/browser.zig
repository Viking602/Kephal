//! Daemon-side Browser Coordinator:
//! - Locates bundled pure-Zig CEF 158 sidecar across macOS (`../Helpers/Kephal Browser Engine.app/...`),
//!   Linux (`Kephal Browser Engine/kephal-browser-engine`), and Windows (`Kephal Browser Engine\kephal-browser-engine.exe`)
//! - Spawns sidecar (`--socket <sock> --profile <dir>/browser-profile`)
//! - Waits for `"listening\n"` and connects AF_UNIX NDJSON Control Plane (`role: "control"`)
//! - Reads live `tab_update` / `tab_closed` events on a background reader thread
//! - Enforces URL policy gate & manages tabs (`open_tab`, `navigate`, `close_tab`, `focus_tab`, `set_visible_tabs`)
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

pub const ResidencyPhase = enum { active, hidden, frozen, hibernated };

pub const BrowserTabState = struct {
    tab_id: u64,
    thread_id: []u8,
    url: []u8,
    title: []u8,
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    zoom: f64 = 1.0,
    load_error: []u8,
    phase: ResidencyPhase = .active,
};

pub fn isUrlAllowed(url: []const u8) bool {
    if (url.len == 0) return false;
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) return true;
    if (std.mem.startsWith(u8, url, "kephal-preview://")) return true;
    if (std.ascii.eqlIgnoreCase(url, "about:blank")) return true;
    return false;
}

pub const BrowserManager = struct {
    allocator: Allocator,
    mu: std.Io.Mutex = .init,
    data_dir: []u8 = &.{},
    self_exe: []u8 = &.{},
    engine_bin: []u8 = &.{},
    socket_path: []u8 = &.{},
    engine_pid: u32 = 0,
    child: ?std.process.Child = null,
    control_fd: if (builtin.os.tag == .windows) i32 else std.c.fd_t = -1,
    reader_stop: std.atomic.Value(bool) = .init(false),
    reader_thread: ?std.Thread = null,
    revision: u64 = 0,
    next_tab_id: u64 = 1,
    tabs: std.ArrayList(BrowserTabState) = .empty,
    /// CDP replies from the engine ("cdp_response"), guarded by `mu`. `cdp_cv` wakes
    /// the `cdpCallAlloc` waiters.
    cdp_cv: std.Io.Condition = .init,
    next_cdp_request: u64 = 1,
    cdp_replies: std.ArrayList(CdpReply) = .empty,

    pub const CdpReply = struct {
        request_id: u64,
        ok: bool,
        /// JSON: the CDP result when ok, else the CDP error.
        result: []u8,
    };

    pub fn init(a: Allocator, data_dir: []const u8, self_exe: []const u8) !BrowserManager {
        var bm: BrowserManager = .{
            .allocator = a,
            .data_dir = try a.dupe(u8, data_dir),
            .self_exe = try a.dupe(u8, self_exe),
        };
        bm.engine_bin = discoverBundledEngineAlloc(a, self_exe) catch try a.dupe(u8, "");
        return bm;
    }

    pub fn deinit(self: *BrowserManager) void {
        const a = self.allocator;
        self.reader_stop.store(true, .release);
        if (comptime builtin.os.tag != .windows) {
            if (self.control_fd >= 0) {
                self.sendControlLine("{\"type\":\"shutdown\"}");
                _ = std.c.close(self.control_fd);
                self.control_fd = -1;
            }
        }
        if (self.reader_thread) |th| {
            th.join();
            self.reader_thread = null;
        }
        if (self.child) |*ch| {
            ch.kill(std.Io.Threaded.global_single_threaded.io());
            self.child = null;
        }
        for (self.cdp_replies.items) |r| a.free(r.result);
        self.cdp_replies.deinit(a);
        for (self.tabs.items) |t| {
            a.free(t.thread_id);
            a.free(t.url);
            a.free(t.title);
            a.free(t.load_error);
        }
        self.tabs.deinit(a);
        if (self.data_dir.len > 0) a.free(self.data_dir);
        if (self.self_exe.len > 0) a.free(self.self_exe);
        if (self.engine_bin.len > 0) a.free(self.engine_bin);
        if (self.socket_path.len > 0) a.free(self.socket_path);
    }

    fn discoverBundledEngineAlloc(a: Allocator, self_exe: []const u8) ![]u8 {
        if (self_exe.len == 0) return error.NotFound;
        const io = std.Io.Threaded.global_single_threaded.io();
        const exe_dir = std.fs.path.dirname(self_exe) orelse ".";
        const candidates = switch (builtin.os.tag) {
            .macos => [_][]const []const u8{
                &.{ exe_dir, "..", "Helpers", "Kephal Browser Engine.app", "Contents", "MacOS", "kephal-browser-engine" },
                &.{ exe_dir, "Kephal Browser Engine.app", "Contents", "MacOS", "kephal-browser-engine" },
                &.{ exe_dir, "kephal-browser-engine" },
            },
            .windows => [_][]const []const u8{
                &.{ exe_dir, "Kephal Browser Engine", "kephal-browser-engine.exe" },
                &.{ exe_dir, "kephal-browser-engine.exe" },
                &.{ exe_dir, "..", "Kephal Browser Engine", "kephal-browser-engine.exe" },
            },
            else => [_][]const []const u8{
                &.{ exe_dir, "Kephal Browser Engine", "kephal-browser-engine" },
                &.{ exe_dir, "kephal-browser-engine" },
                &.{ exe_dir, "..", "Kephal Browser Engine", "kephal-browser-engine" },
            },
        };
        for (candidates) |parts| {
            const p = try std.fs.path.resolveAlloc(a, parts);
            if (std.Io.Dir.cwd().statFile(io, p, .{})) |_| {
                return p;
            } else |_| {
                a.free(p);
            }
        }
        return error.NotFound;
    }

    fn dialUnixPath(path: []const u8) !if (builtin.os.tag == .windows) i32 else std.c.fd_t {
        if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;
        const fd = std.c.socket(1, 1, 0);
        if (fd < 0) return error.SocketCreateFailed;
        errdefer _ = std.c.close(fd);
        const SockAddrUn = if (builtin.os.tag == .macos) extern struct {
            len: u8,
            family: u8,
            path: [104]u8,
        } else extern struct {
            family: u16,
            path: [108]u8,
        };
        var sa: SockAddrUn = std.mem.zeroes(SockAddrUn);
        if (path.len >= sa.path.len) return error.PathTooLong;
        @memcpy(sa.path[0..path.len], path);
        sa.family = 1;
        const salen: std.c.socklen_t = @intCast(@offsetOf(SockAddrUn, "path") + path.len + 1);
        if (builtin.os.tag == .macos) sa.len = @intCast(salen);
        if (std.c.connect(fd, @ptrCast(&sa), salen) != 0) return error.ConnectFailed;
        return fd;
    }

    fn sendControlLine(self: *BrowserManager, line: []const u8) void {
        if (comptime builtin.os.tag == .windows) return;
        if (self.control_fd < 0) return;
        _ = std.c.write(self.control_fd, line.ptr, line.len);
        _ = std.c.write(self.control_fd, "\n", 1);
    }

    fn controlReadLoop(self: *BrowserManager) void {
        if (comptime builtin.os.tag == .windows) return;
        const a = self.allocator;
        var acc: std.ArrayList(u8) = .empty;
        defer acc.deinit(a);
        var buf: [4096]u8 = undefined;

        while (!self.reader_stop.load(.acquire)) {
            const fd = self.control_fd;
            if (fd < 0) break;
            const n = std.c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            acc.appendSlice(a, buf[0..@intCast(n)]) catch break;
            while (std.mem.indexOfScalar(u8, acc.items, '\n')) |nl| {
                const line = std.mem.trim(u8, acc.items[0..nl], " \t\r");
                if (line.len > 0) self.applyControlEvent(line);
                const rem = acc.items.len - (nl + 1);
                if (rem > 0) std.mem.copyForwards(u8, acc.items[0..rem], acc.items[nl + 1 ..]);
                acc.shrinkRetainingCapacity(rem);
            }
        }
    }

    /// Send one CDP command to a tab and wait for the engine reply. The caller owns
    /// `result` of the returned reply. Fails when the engine is not connected.
    pub fn cdpCallAlloc(self: *BrowserManager, tab_id: u64, method: []const u8, params_json: []const u8, timeout_ms: i64) !CdpReply {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.control_fd < 0) return error.BrowserEngineNotRunning;
        const request_id = self.next_cdp_request;
        self.next_cdp_request += 1;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "cdp_call");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldInt(a, &f, "request_id", request_id);
        try rb.fieldString(a, &f, "method", method);
        try rb.fieldRaw(a, &f, "params", if (params_json.len > 0) params_json else "{}");
        try rb.endObject(a);
        self.sendControlLine(rb.bytes());

        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
        while (true) {
            for (self.cdp_replies.items, 0..) |r, i| {
                if (r.request_id == request_id) return self.cdp_replies.orderedRemove(i);
            }
            const now = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now >= deadline or self.control_fd < 0) return error.BrowserCdpTimeout;
            self.cdp_cv.waitTimeout(io, &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(@min(deadline - now, 100)), .clock = .awake } }) catch {};
        }
    }

    /// Keep a "cdp_response" line for the waiting `cdpCallAlloc`.
    fn storeCdpReply(self: *BrowserManager, line: []const u8) void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const o = parsed.value.object;
        const rid = o.get("request_id") orelse return;
        if (rid != .integer or rid.integer <= 0) return;
        const ok = if (o.get("ok")) |v| v == .bool and v.bool else false;
        const result = if (o.get("result")) |v| (std.json.Stringify.valueAlloc(a, v, .{}) catch return) else (a.dupe(u8, "{}") catch return);
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.cdp_replies.append(a, .{ .request_id = @intCast(rid.integer), .ok = ok, .result = result }) catch {
            a.free(result);
            return;
        };
        self.cdp_cv.broadcast(io);
    }

    fn applyControlEvent(self: *BrowserManager, line: []const u8) void {
        if (std.mem.indexOf(u8, line, "\"cdp_response\"") != null) {
            self.storeCdpReply(line);
            return;
        }
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const Ev = struct {
            type: []const u8 = "",
            tab_id: u64 = 0,
            tab: ?struct {
                tab_id: u64 = 0,
                url: []const u8 = "",
                title: []const u8 = "",
                loading: bool = false,
                can_go_back: bool = false,
                can_go_forward: bool = false,
                zoom: f64 = 1.0,
                load_error: []const u8 = "",
            } = null,
        };
        const parsed = std.json.parseFromSlice(Ev, a, line, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();

        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (std.mem.eql(u8, parsed.value.type, "tab_update")) {
            const snap = parsed.value.tab orelse return;
            for (self.tabs.items) |*t| {
                if (t.tab_id == snap.tab_id) {
                    if (snap.url.len > 0) {
                        if (a.dupe(u8, snap.url)) |u| {
                            a.free(t.url);
                            t.url = u;
                        } else |_| {}
                    }
                    if (snap.title.len > 0) {
                        if (a.dupe(u8, snap.title)) |ti| {
                            a.free(t.title);
                            t.title = ti;
                        } else |_| {}
                    }
                    if (a.dupe(u8, snap.load_error)) |le| {
                        a.free(t.load_error);
                        t.load_error = le;
                    } else |_| {}
                    t.loading = snap.loading;
                    t.can_go_back = snap.can_go_back;
                    t.can_go_forward = snap.can_go_forward;
                    if (snap.zoom > 0) t.zoom = snap.zoom;
                    self.revision += 1;
                    break;
                }
            }
        } else if (std.mem.eql(u8, parsed.value.type, "tab_closed")) {
            for (self.tabs.items, 0..) |t, idx| {
                if (t.tab_id == parsed.value.tab_id) {
                    const rem = self.tabs.orderedRemove(idx);
                    a.free(rem.thread_id);
                    a.free(rem.url);
                    a.free(rem.title);
                    a.free(rem.load_error);
                    self.revision += 1;
                    break;
                }
            }
        }
    }

    fn sendVisibleTabsLocked(self: *BrowserManager) void {
        if (self.control_fd < 0) return;
        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        rb.appendRaw(a, "{\"type\":\"set_visible_tabs\",\"tab_ids\":[") catch return;
        for (self.tabs.items, 0..) |t, i| {
            if (i > 0) rb.appendByte(a, ',') catch return;
            var tmp: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{t.tab_id}) catch continue;
            rb.appendRaw(a, s) catch return;
        }
        rb.appendRaw(a, "]}") catch return;
        self.sendControlLine(rb.bytes());
    }

    /// Ensure the bundled pure-Zig CEF 158 sidecar is running and connected over AF_UNIX NDJSON.
    pub fn ensureRunning(self: *BrowserManager) !void {
        if (comptime builtin.os.tag == .windows) return;
        if (self.control_fd >= 0) return;
        if (self.engine_bin.len == 0) return;

        const a = self.allocator;
        var threaded = std.Io.Threaded.init(a, .{});
        defer threaded.deinit();
        const io = threaded.io();

        const sock_dir = try shared.transport_unix.socketDir(a, shared.transport_unix.currentUid());
        defer a.free(sock_dir);
        std.Io.Dir.cwd().createDirPath(io, sock_dir) catch {};

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.data_dir, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const sock = try std.fmt.allocPrint(a, "{s}/browser-{s}.sock", .{ sock_dir, hex[0..16] });
        errdefer a.free(sock);

        const profile = try std.fs.path.join(a, &.{ self.data_dir, "browser-profile" });
        defer a.free(profile);
        std.Io.Dir.cwd().createDirPath(io, profile) catch {};

        var child = try std.process.spawn(io, .{
            .argv = &.{ self.engine_bin, "--socket", sock, "--profile", profile },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer child.kill(io);

        // Wait up to ~8s for sidecar to print "listening\n" on stdout.
        var ready = false;
        if (child.stdout) |*out_f| {
            var line_buf: std.ArrayList(u8) = .empty;
            defer line_buf.deinit(a);
            var b: [256]u8 = undefined;
            var attempts: usize = 0;
            while (attempts < 64) : (attempts += 1) {
                const n = out_f.readStreaming(io, &.{&b}) catch break;
                if (n == 0) break;
                try line_buf.appendSlice(a, b[0..n]);
                if (std.mem.indexOf(u8, line_buf.items, "listening") != null) {
                    ready = true;
                    break;
                }
            }
        }
        if (!ready) return error.BrowserEngineStartFailed;

        const cfd = try dialUnixPath(sock);
        if (self.socket_path.len > 0) a.free(self.socket_path);
        self.socket_path = sock;
        self.control_fd = cfd;
        self.engine_pid = if (child.id) |pid| @intCast(pid) else 0;
        self.child = child;
        self.reader_stop.store(false, .release);
        self.revision += 1;

        self.sendControlLine("{\"type\":\"hello\",\"revision\":1,\"role\":\"control\",\"prompts\":true,\"tab_lifecycle\":true}");
        self.reader_thread = std.Thread.spawn(.{}, controlReadLoop, .{self}) catch null;
    }

    pub fn openTab(self: *BrowserManager, thread_id: []const u8, url: []const u8) !u64 {
        const target = if (url.len > 0) url else "about:blank";
        if (!isUrlAllowed(target)) return error.UrlBlockedByPolicy;
        self.ensureRunning() catch {};
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        const tid = self.next_tab_id;
        self.next_tab_id += 1;
        try self.tabs.append(a, .{
            .tab_id = tid,
            .thread_id = try a.dupe(u8, thread_id),
            .url = try a.dupe(u8, target),
            .title = try a.dupe(u8, target),
            .load_error = try a.dupe(u8, ""),
        });
        self.revision += 1;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "open_tab");
        try rb.fieldInt(a, &f, "tab_id", tid);
        try rb.fieldString(a, &f, "url", target);
        try rb.fieldInt(a, &f, "width_pt", @as(u32, 1280));
        try rb.fieldInt(a, &f, "height_pt", @as(u32, 800));
        try rb.fieldInt(a, &f, "scale", @as(u32, 2));
        try rb.fieldBool(a, &f, "focused", true);
        try rb.endObject(a);
        self.sendControlLine(rb.bytes());
        self.sendVisibleTabsLocked();
        return tid;
    }

    pub fn navigateTab(self: *BrowserManager, tab_id: u64, url: []const u8) !void {
        if (!isUrlAllowed(url)) return error.UrlBlockedByPolicy;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.tabs.items) |*t| {
            if (t.tab_id == tab_id) {
                a.free(t.url);
                t.url = try a.dupe(u8, url);
                self.revision += 1;
                break;
            }
        }
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "navigate");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldString(a, &f, "url", url);
        try rb.endObject(a);
        self.sendControlLine(rb.bytes());
    }

    pub fn actionTab(self: *BrowserManager, tab_id: u64, action: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var buf: [160]u8 = undefined;
        const msg = if (std.mem.eql(u8, action, "focus"))
            std.fmt.bufPrint(&buf, "{{\"type\":\"focus_tab\",\"tab_id\":{d},\"focused\":true}}", .{tab_id}) catch return
        else if (std.mem.eql(u8, action, "back") or std.mem.eql(u8, action, "forward") or std.mem.eql(u8, action, "reload") or std.mem.eql(u8, action, "stop"))
            std.fmt.bufPrint(&buf, "{{\"type\":\"{s}\",\"tab_id\":{d}}}", .{ action, tab_id }) catch return
        else
            return;
        self.sendControlLine(msg);
    }

    pub fn closeTab(self: *BrowserManager, tab_id: u64) bool {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.tabs.items, 0..) |t, i| {
            if (t.tab_id == tab_id) {
                const rem = self.tabs.orderedRemove(i);
                a.free(rem.thread_id);
                a.free(rem.url);
                a.free(rem.title);
                a.free(rem.load_error);
                self.revision += 1;
                var buf: [96]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "{{\"type\":\"close_tab\",\"tab_id\":{d}}}", .{tab_id}) catch return true;
                self.sendControlLine(msg);
                self.sendVisibleTabsLocked();
                return true;
            }
        }
        return false;
    }

    pub fn stateJsonAlloc(self: *BrowserManager) ![]u8 {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        const status_str = if (self.control_fd >= 0) "ready" else if (self.engine_bin.len > 0) "stopped" else "missing";
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try rb.appendRaw(a, "{\"engine\":{");
        var ef = true;
        try rb.fieldString(a, &ef, "status", status_str);
        try rb.fieldString(a, &ef, "socket_path", self.socket_path);
        try rb.fieldInt(a, &ef, "chromium_major", @as(u32, 158));
        try rb.fieldInt(a, &ef, "engine_pid", self.engine_pid);
        try rb.fieldBool(a, &ef, "shm_frames", true);
        try rb.fieldBool(a, &ef, "cef", true);
        try rb.fieldBool(a, &ef, "hung", false);
        try rb.fieldKey(a, &ef, "install");
        var inf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &inf, "status", if (self.engine_bin.len > 0) "installed" else "idle");
        try rb.fieldString(a, &inf, "binary_path", self.engine_bin);
        try rb.fieldBool(a, &inf, "bundled", self.engine_bin.len > 0);
        try rb.endObject(a);
        try rb.appendRaw(a, "},\"tabs\":[");
        for (self.tabs.items, 0..) |t, i| {
            if (i > 0) try rb.appendByte(a, ',');
            try rb.appendRaw(a, "{\"snapshot\":{");
            var sf = true;
            try rb.fieldInt(a, &sf, "tab_id", t.tab_id);
            try rb.fieldString(a, &sf, "url", t.url);
            try rb.fieldString(a, &sf, "title", t.title);
            try rb.fieldBool(a, &sf, "loading", t.loading);
            try rb.fieldBool(a, &sf, "can_go_back", t.can_go_back);
            try rb.fieldBool(a, &sf, "can_go_forward", t.can_go_forward);
            if (t.load_error.len > 0) try rb.fieldString(a, &sf, "load_error", t.load_error);
            try rb.appendRaw(a, "},\"thread_id\":");
            try rb.appendQuoted(a, t.thread_id);
            try rb.appendRaw(a, ",\"residency\":{\"phase\":");
            try rb.appendQuoted(a, @tagName(t.phase));
            try rb.appendRaw(a, "}}");
        }
        try rb.appendRaw(a, "]}");
        return rb.buf.toOwnedSlice(a);
    }
};

test "BrowserManager policy gate, tab lifecycle, and state serialization" {
    const a = std.testing.allocator;
    var bm = try BrowserManager.init(a, "/tmp/b-test", "");
    defer bm.deinit();

    try std.testing.expectError(error.UrlBlockedByPolicy, bm.openTab("t1", "file:///etc/passwd"));
    const id = try bm.openTab("t1", "https://example.com");
    try std.testing.expectEqual(@as(u64, 1), id);
    const js = try bm.stateJsonAlloc();
    defer a.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "https://example.com") != null);
    try std.testing.expect(bm.closeTab(id));
}
