//! Live DimAgent turns. Port of Go internal/runtime/dim (daemon.go, rpc.go, turn.go).
//!
//! Kephal talks NDJSON JSON-RPC 2.0 to one shared `dim-app-server` daemon
//! over a Unix socket. The daemon serves a private product home under the Kephal
//! data dir, so it does not touch the user's global ~/.dimcode.
//!
//! Not ported yet: the Windows transport, ask_user questions, plan cards, mid-turn
//! steering, compaction cards and temporary MCP leases.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core.zig");
const preview = @import("preview.zig");
const Allocator = std.mem.Allocator;

pub const protocol_version_max: u32 = 4;
pub const protocol_version_min: u32 = 3;
const daemon_start_timeout_ms: i64 = 15_000;
const max_frame_bytes: usize = 16 << 20;

/// Go strippedDimEnvKeys. DIM_* model overrides in the inherited shell must not
/// hijack structured RPC sessions.
pub const stripped_env_keys = [_][]const u8{
    "DIM_MODEL",              "DIM_EFFORT_LEVEL",      "DIM_BASE_URL",
    "DIM_API_FORMAT",         "DIM_API_KEY",           "DIM_AUTH_TOKEN",
    "DIM_CUSTOM_HEADERS",     "DIM_MAX_CONTEXT_TOKENS", "DIM_MAX_OUTPUT_TOKENS",
    "DIM_AUTO_COMPACT_WINDOW", "DIMCODE_STARTUP_RETRY",
};

pub fn stripEnv(env: *std.process.Environ.Map) void {
    for (stripped_env_keys) |k| _ = env.swapRemove(k);
}

pub const Options = struct {
    exe: []const u8 = "dimcode",
    data_dir: []const u8 = "",
    /// Connect to this socket and never spawn a daemon (Go EndpointOverride).
    endpoint_override: []const u8 = "",
    env: ?*const std.process.Environ.Map = null,
    cwd: []const u8 = "",
    prompt: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    permission_mode: []const u8 = "",
    service_tier: []const u8 = "",
    role: []const u8 = "",
    /// Bound Dim session from an earlier turn. Empty opens a new session.
    session_id: []const u8 = "",
};

pub const Hooks = struct {
    ctx: *anyopaque,
    cancelled: *const fn (ctx: *anyopaque) bool,
    /// Shows an approval card and blocks until the user decides. Returns the owned
    /// raw decision, or null when the run is cancelled or the card expires.
    ask: ?*const fn (ctx: *anyopaque, a: Allocator, method: []const u8, summary_json: []const u8) ?[]u8 = null,
};

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

fn sleepMs(ms: i64) void {
    std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(ms), .awake) catch {};
}

// -- JSON helpers -------------------------------------------------------------

fn getStr(o: ?std.json.ObjectMap, k: []const u8) []const u8 {
    const m = o orelse return "";
    const v = m.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

fn getObj(o: ?std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const m = o orelse return null;
    const v = m.get(k) orelse return null;
    return if (v == .object) v.object else null;
}

fn getArr(o: ?std.json.ObjectMap, k: []const u8) []const std.json.Value {
    const m = o orelse return &.{};
    const v = m.get(k) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn getNum(o: ?std.json.ObjectMap, k: []const u8) ?i64 {
    const m = o orelse return null;
    const v = m.get(k) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn firstNonEmpty(a: []const u8, b: []const u8) []const u8 {
    return if (a.len > 0) a else b;
}

// -- RPC client (Go rpc.go) ---------------------------------------------------

pub const Client = struct {
    a: Allocator,
    fd: std.c.fd_t,
    acc: std.ArrayList(u8) = .empty,
    /// Notifications that arrived while a call waited for its response. Owned lines.
    queue: std.ArrayList([]u8) = .empty,
    next_id: i64 = 1,
    closed: bool = false,
    /// Message of the last JSON-RPC error.
    err_msg: []u8 = &.{},

    pub fn deinit(self: *Client) void {
        _ = std.c.close(self.fd);
        self.acc.deinit(self.a);
        for (self.queue.items) |l| self.a.free(l);
        self.queue.deinit(self.a);
        if (self.err_msg.len > 0) self.a.free(self.err_msg);
    }

    fn writeAll(self: *Client, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = std.c.write(self.fd, bytes[off..].ptr, bytes.len - off);
            if (n <= 0) return error.ConnectionClosed;
            off += @intCast(n);
        }
    }

    /// Returns the next non-empty line (owned), or null after timeout_ms.
    fn readLine(self: *Client, timeout_ms: i32) !?[]u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.acc.items, '\n')) |nl| {
                const line = std.mem.trim(u8, self.acc.items[0..nl], " \t\r");
                const out: ?[]u8 = if (line.len > 0) try self.a.dupe(u8, line) else null;
                const rem = self.acc.items.len - (nl + 1);
                std.mem.copyForwards(u8, self.acc.items[0..rem], self.acc.items[nl + 1 ..]);
                self.acc.shrinkRetainingCapacity(rem);
                if (out) |l| return l;
                continue;
            }
            if (self.acc.items.len > max_frame_bytes) return error.FrameTooLarge;
            if (self.closed) return error.ConnectionClosed;
            // Windows has no Unix socket transport for dim (connect fails first).
            if (comptime builtin.os.tag == .windows) return error.ConnectionClosed;
            var pfd = [1]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, timeout_ms) catch return error.ConnectionClosed;
            if (ready == 0) return null;
            var buf: [16384]u8 = undefined;
            const n = std.c.read(self.fd, &buf, buf.len);
            if (n <= 0) {
                self.closed = true;
                continue;
            }
            try self.acc.appendSlice(self.a, buf[0..@intCast(n)]);
        }
    }

    /// Next notification line (owned), or null after timeout_ms.
    fn nextNotification(self: *Client, timeout_ms: i32) !?[]u8 {
        if (self.queue.items.len > 0) return self.queue.orderedRemove(0);
        return self.readLine(timeout_ms);
    }

    /// Sends one request and waits for its response. Returns the owned result JSON.
    /// A JSON-RPC error returns error.DimRpcError and sets err_msg.
    pub fn call(self: *Client, method: []const u8, params_json: []const u8, timeout_ms: i64) ![]u8 {
        const id = self.next_id;
        self.next_id += 1;
        const req = try std.fmt.allocPrint(self.a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, params_json });
        defer self.a.free(req);
        try self.writeAll(req);
        const deadline = nowMs() + timeout_ms;
        while (true) {
            const left = deadline - nowMs();
            if (left <= 0) return error.Timeout;
            const line = (try self.readLine(@intCast(@min(left, 250)))) orelse continue;
            var keep = false;
            defer if (!keep) self.a.free(line);
            const parsed = std.json.parseFromSlice(std.json.Value, self.a, line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const o = parsed.value.object;
            if (o.get("id")) |iv| if (iv != .null) {
                const got: ?i64 = switch (iv) {
                    .integer => |i| i,
                    .string => |s| std.fmt.parseInt(i64, s, 10) catch null,
                    else => null,
                };
                if (got != id) continue;
                if (o.get("error")) |ev| if (ev != .null) {
                    if (self.err_msg.len > 0) self.a.free(self.err_msg);
                    self.err_msg = &.{};
                    const msg = if (ev == .object) getStr(ev.object, "message") else "";
                    self.err_msg = self.a.dupe(u8, if (msg.len > 0) msg else "dim rpc error") catch &.{};
                    return error.DimRpcError;
                };
                return std.json.Stringify.valueAlloc(self.a, o.get("result") orelse .null, .{});
            };
            if (o.get("method") != null) {
                try self.queue.append(self.a, line);
                keep = true;
            }
        }
    }

    fn callIgnore(self: *Client, method: []const u8, params_json: []const u8, timeout_ms: i64) void {
        const r = self.call(method, params_json, timeout_ms) catch return;
        self.a.free(r);
    }
};

fn dialUnix(path: []const u8) !std.c.fd_t {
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
    if (std.c.connect(fd, @ptrCast(&sa), salen) != 0) return error.EndpointMissing;
    return fd;
}

/// Go negotiateHello: protocol v4, then a fresh connection with v3.
fn dialHello(a: Allocator, endpoint: []const u8) !Client {
    var version = protocol_version_max;
    while (true) : (version -= 1) {
        var c: Client = .{ .a = a, .fd = try dialUnix(endpoint) };
        errdefer c.deinit();
        const params = try std.fmt.allocPrint(a, "{{\"protocolVersion\":{d},\"clientKind\":\"other\",\"clientName\":\"kephal\"}}", .{version});
        defer a.free(params);
        if (c.call("hello", params, 3000)) |res| {
            a.free(res);
            return c;
        } else |err| {
            if (err == error.DimRpcError and version > protocol_version_min) {
                c.deinit();
                continue;
            }
            return err;
        }
    }
}

// -- Daemon manager (Go daemon.go) ---------------------------------------------

var spawn_mu: std.Io.Mutex = .init;

fn ensurePrivateDir(io: std.Io, a: Allocator, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    _ = std.c.chmod(z, 0o700);
}

fn isAppServerBinary(path: []const u8) bool {
    var base = std.fs.path.basename(path);
    if (std.ascii.endsWithIgnoreCase(base, ".exe")) base = base[0 .. base.len - 4];
    return std.ascii.eqlIgnoreCase(base, "dim-app-server");
}

/// Go daemonManager.connect: reuse the daemon of the product home, or spawn a
/// detached `dim-app-server` and wait until it answers `hello`.
/// On failure, detail gets an owned message for the user.
fn connect(a: Allocator, opts: Options, detail: *[]u8) !Client {
    if (opts.endpoint_override.len > 0) return dialHello(a, opts.endpoint_override);
    if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;

    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const tio = threaded.io();

    const base = if (opts.data_dir.len > 0 and !std.mem.eql(u8, opts.data_dir, ":memory:"))
        try std.fs.path.join(a, &.{ opts.data_dir, "runtime-profiles", "dim", "home" })
    else
        try a.dupe(u8, "/tmp/kephal-dim-home");
    defer a.free(base);
    const native = try std.fs.path.join(a, &.{ base, "rust" });
    defer a.free(native);
    try ensurePrivateDir(tio, a, base);
    try ensurePrivateDir(tio, a, native);
    const endpoint = try std.fs.path.join(a, &.{ native, "daemon.sock" });
    defer a.free(endpoint);

    if (dialHello(a, endpoint)) |c| return c else |err| if (err != error.EndpointMissing) return err;

    const lock_io = std.Io.Threaded.global_single_threaded.io();
    spawn_mu.lockUncancelable(lock_io);
    defer spawn_mu.unlock(lock_io);
    // Another turn may have started the daemon while this one waited for the lock.
    if (dialHello(a, endpoint)) |c| return c else |err| if (err != error.EndpointMissing) return err;

    const log_path = try std.fs.path.join(a, &.{ native, "daemon.log" });
    defer a.free(log_path);
    const log = try std.Io.Dir.cwd().createFile(tio, log_path, .{ .truncate = true });
    defer log.close(tio);
    if (a.dupeSentinel(u8, log_path, 0)) |lz| {
        defer a.free(lz);
        _ = std.c.chmod(lz, 0o600);
    } else |_| {}

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, opts.exe);
    if (!isAppServerBinary(opts.exe)) try argv.append(a, "app-server");
    try argv.appendSlice(a, &.{ "--unix", endpoint, "--no-ws", "--home", native, "--product-home", base });
    _ = std.process.spawn(tio, .{
        .argv = argv.items,
        .cwd = .{ .path = base },
        .environ_map = opts.env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = log },
        // Go detachDaemonCmd: the daemon outlives the turn and its process group.
        .pgid = 0,
    }) catch |err| {
        detail.* = std.fmt.allocPrint(a, "start dim-app-server ({s}): {s}", .{ opts.exe, @errorName(err) }) catch &.{};
        return err;
    };

    const deadline = nowMs() + daemon_start_timeout_ms;
    var poll_ms: i64 = 5;
    while (nowMs() < deadline) {
        if (dialHello(a, endpoint)) |c| return c else |err| if (err != error.EndpointMissing) return err;
        sleepMs(poll_ms);
        poll_ms = @min(poll_ms * 2, 25);
    }
    detail.* = std.fmt.allocPrint(a, "dim-app-server did not start within 15s; see {s}", .{log_path}) catch &.{};
    return error.DimDaemonStartTimeout;
}

// -- Turn (Go turn.go) ----------------------------------------------------------

/// Go mapEffortValue.
fn mapEffort(raw: []const u8) []const u8 {
    const e = preview.normalizeEffort(raw);
    if (std.mem.eql(u8, e, "ultra")) return "max";
    return e;
}

/// Go domain.CodexWireServiceTier.
fn wireTier(raw: []const u8) []const u8 {
    const t = preview.normalizeTier(raw);
    if (std.mem.eql(u8, t, "fast")) return "priority";
    return t;
}

/// Go mapApprovalDecision.
fn mapApprovalDecision(raw: []const u8) []const u8 {
    const allow = [_][]const u8{ "allow", "approve", "approved", "allow_once", "allow_always", "accept", "acceptForSession", "yes" };
    const d = std.mem.trim(u8, raw, " \t\r\n");
    for (allow) |x| if (std.ascii.eqlIgnoreCase(d, x)) return "allow";
    return "deny";
}

const ModelSel = struct { provider: ?[]const u8 = null, modelId: []const u8 };
const Prefs = struct { reasoningEffort: ?[]const u8 = null, serviceTier: ?[]const u8 = null };

/// Go parseModelSelection: "provider/model" or a bare model id.
fn parseModelSelection(model: []const u8) ?ModelSel {
    const m = std.mem.trim(u8, model, " \t\r\n");
    if (m.len == 0) return null;
    if (std.mem.indexOfScalar(u8, m, '/')) |i| {
        if (i > 0 and i + 1 < m.len) return .{ .provider = m[0..i], .modelId = m[i + 1 ..] };
    }
    return .{ .modelId = m };
}

fn buildPrefs(effort: []const u8, tier: []const u8) ?Prefs {
    var p: Prefs = .{};
    if (effort.len > 0) p.reasoningEffort = effort;
    if (tier.len > 0) p.serviceTier = tier;
    return if (p.reasoningEffort == null and p.serviceTier == null) null else p;
}

const json_opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

const StreamState = struct {
    emitted: usize = 0,
    committed: usize = 0,

    /// Live progress: text starts at offset. Returns the part not emitted yet.
    fn applyProgress(self: *StreamState, offset: usize, text: []const u8) []const u8 {
        if (offset > self.emitted) {
            self.emitted = offset + text.len;
            return text;
        }
        const overlap = self.emitted - offset;
        if (overlap >= text.len) return "";
        self.emitted = offset + text.len;
        return text[overlap..];
    }

    /// Committed delta from session.event. Returns the tail that progress missed.
    fn applyCommitted(self: *StreamState, delta: []const u8) []const u8 {
        self.committed += delta.len;
        if (self.committed <= self.emitted) return "";
        const missing = @min(self.committed - self.emitted, delta.len);
        self.emitted = self.committed;
        return delta[delta.len - missing ..];
    }
};

const ToolInfo = struct { name: []const u8, input: []const u8 };

const Turn = struct {
    a: Allocator,
    /// Owns the turn-scoped strings and maps.
    ar: Allocator,
    client: *Client,
    sink: core.TurnSink,
    hooks: Hooks,
    session_id: []const u8 = "",
    branch_id: []const u8 = "main",
    pending_input: []const u8 = "",
    consumed: bool = false,
    observed: []const u8 = "",
    active: []const u8 = "",
    ended: bool = false,
    end_status: []const u8 = "",
    end_reason: []const u8 = "",
    last_error: []const u8 = "",
    text_streams: std.StringHashMapUnmanaged(StreamState) = .empty,
    thinking_streams: std.StringHashMapUnmanaged(StreamState) = .empty,
    tools: std.StringHashMapUnmanaged(ToolInfo) = .empty,

    fn dup(self: *Turn, s: []const u8) []const u8 {
        return self.ar.dupe(u8, s) catch "";
    }

    fn isActive(self: *const Turn) bool {
        return !self.ended and self.active.len > 0 and std.mem.eql(u8, self.active, self.observed);
    }

    fn startObserved(self: *Turn) void {
        if (self.observed.len == 0 or std.mem.eql(u8, self.observed, self.active)) return;
        self.active = self.observed;
        self.ended = false;
        self.last_error = "";
    }

    fn endTurn(self: *Turn, status: []const u8, reason: []const u8) void {
        self.ended = true;
        self.end_status = self.dup(status);
        self.end_reason = self.dup(reason);
    }

    fn stream(self: *Turn, m: *std.StringHashMapUnmanaged(StreamState), req: []const u8) ?*StreamState {
        const key = if (req.len > 0) req else "default";
        const gop = m.getOrPut(self.ar, key) catch return null;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.dup(key);
            gop.value_ptr.* = .{};
        }
        return gop.value_ptr;
    }

    fn emitDelta(self: *Turn, reasoning: bool, text: []const u8) void {
        if (text.len == 0) return;
        self.sink.emit(.{ .kind = if (reasoning) .reasoning_delta else .text_delta, .text = text });
    }

    fn startTool(self: *Turn, id: []const u8, name: []const u8, input: ?std.json.Value) void {
        if (id.len == 0) return;
        var in_json: []const u8 = "";
        if (input) |v| if (v != .null) {
            in_json = if (v == .string) self.dup(v.string) else (std.json.Stringify.valueAlloc(self.ar, v, .{}) catch "");
        };
        const gop = self.tools.getOrPut(self.ar, id) catch return;
        if (gop.found_existing) {
            if (name.len > 0 and gop.value_ptr.name.len == 0) gop.value_ptr.name = self.dup(name);
            if (in_json.len == 0 or std.mem.eql(u8, in_json, gop.value_ptr.input)) return;
            gop.value_ptr.input = in_json;
            self.sink.emit(.{ .kind = .tool_update, .id = id, .title = firstNonEmpty(gop.value_ptr.name, "tool"), .text = in_json, .replace = true, .status = "running" });
            return;
        }
        gop.key_ptr.* = self.dup(id);
        gop.value_ptr.* = .{ .name = self.dup(name), .input = in_json };
        self.sink.emit(.{ .kind = .tool_start, .id = id, .title = firstNonEmpty(name, "tool"), .text = in_json, .status = "running" });
    }

    /// Go finishToolCall + extractDimToolOutput.
    fn finishTool(self: *Turn, id: []const u8, result: ?std.json.ObjectMap) void {
        if (id.len == 0) return;
        if (!self.tools.contains(id)) self.startTool(id, "", null);
        const info = self.tools.get(id) orelse ToolInfo{ .name = "", .input = "" };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.a);
        var exit_code: ?i32 = null;
        var is_error = false;
        if (result) |r| {
            if (r.get("content")) |c| switch (c) {
                .string => |s| out.appendSlice(self.a, s) catch {},
                .array => |arr| for (arr.items) |item| {
                    if (item != .object) continue;
                    const t = getStr(item.object, "text");
                    if (t.len == 0) continue;
                    if (out.items.len > 0) out.append(self.a, '\n') catch {};
                    out.appendSlice(self.a, t) catch {};
                },
                else => {},
            };
            if (out.items.len == 0) if (r.get("structuredContent")) |sc| if (sc != .null) {
                const s = std.json.Stringify.valueAlloc(self.a, sc, .{}) catch "";
                defer if (s.len > 0) self.a.free(s);
                out.appendSlice(self.a, s) catch {};
            };
            if (r.get("isError")) |e| is_error = e == .bool and e.bool;
            for (getArr(r, "effects")) |eff| {
                if (eff != .object) continue;
                if (!std.mem.eql(u8, getStr(eff.object, "kind"), "commandRun")) continue;
                if (getNum(eff.object, "exitCode")) |ec| exit_code = @intCast(std.math.clamp(ec, std.math.minInt(i32), std.math.maxInt(i32)));
            }
        }
        const failed = is_error or (exit_code != null and exit_code.? != 0);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.a);
        if (info.input.len > 0) body.appendSlice(self.a, info.input) catch {};
        if (info.input.len > 0 and out.items.len > 0) body.append(self.a, '\n') catch {};
        body.appendSlice(self.a, out.items) catch {};
        self.sink.emit(.{
            .kind = .tool_end,
            .id = id,
            .title = firstNonEmpty(info.name, "tool"),
            .text = body.items,
            .replace = true,
            .status = if (failed) "failed" else "completed",
            .exit_code = exit_code,
        });
    }

    fn onUsage(self: *Turn, u: ?std.json.ObjectMap) void {
        const in_t = getNum(u, "promptTokens") orelse 0;
        const out_t = getNum(u, "completionTokens") orelse 0;
        const cr = getNum(u, "cacheReadTokens");
        const cw = getNum(u, "cacheWriteTokens");
        var total = getNum(u, "totalTokens") orelse 0;
        if (total == 0) total = in_t + out_t;
        if (in_t == 0 and out_t == 0 and total == 0) return;
        self.sink.emit(.{
            .kind = .usage,
            .input_tokens = in_t,
            .output_tokens = out_t,
            .cache_read_tokens = cr orelse 0,
            .cache_write_tokens = cw orelse 0,
            .total_tokens = total,
            .cache_known = cr != null or cw != null,
            .context_tokens = in_t + (cr orelse 0) + (cw orelse 0),
        });
    }

    /// Go handleTurnBoundary. Returns true when the event is a turn boundary.
    fn handleBoundary(self: *Turn, event_type: []const u8, data: ?std.json.ObjectMap) bool {
        if (std.mem.eql(u8, event_type, "turn/start")) {
            const tid = getStr(data, "turn_id");
            if (tid.len > 0) {
                self.observed = self.dup(tid);
                if (self.consumed) {
                    self.consumed = false;
                    self.startObserved();
                }
            }
            return true;
        }
        const consumed = std.mem.eql(u8, event_type, "input/consumed");
        if (consumed or std.mem.eql(u8, event_type, "input/deleted")) {
            const iid = getStr(data, "input_id");
            if (iid.len == 0 or self.pending_input.len == 0 or !std.mem.eql(u8, iid, self.pending_input)) return true;
            self.pending_input = "";
            if (consumed) {
                if (self.observed.len > 0 and !std.mem.eql(u8, self.observed, self.active)) {
                    self.consumed = false;
                    self.startObserved();
                } else if (self.active.len == 0 or self.ended) {
                    self.consumed = true;
                }
            } else {
                self.consumed = false;
                self.endTurn("cancelled", "Dim withdrew the input before the turn started.");
            }
            return true;
        }
        if (std.mem.eql(u8, event_type, "turn/end")) {
            if (self.isActive() and std.mem.eql(u8, getStr(data, "turn_id"), self.active)) {
                self.endTurn(getStr(data, "status"), firstNonEmpty(getStr(data, "error"), getStr(data, "reason")));
            }
            return true;
        }
        if (std.mem.eql(u8, event_type, "branch/end")) {
            self.endTurn("failed", "Dim conversation branch ended.");
            return true;
        }
        return false;
    }

    /// Go onTimelineEvent.
    fn onEvent(self: *Turn, branch_raw: []const u8, ev: std.json.ObjectMap) void {
        const branch = firstNonEmpty(branch_raw, self.branch_id);
        const primary = std.mem.eql(u8, branch, self.branch_id) and getStr(ev, "parent_call_id").len == 0;
        var type_buf: [128]u8 = undefined;
        const event_type = std.fmt.bufPrint(&type_buf, "{s}/{s}", .{ getStr(ev, "type"), getStr(ev, "name") }) catch return;
        const data = getObj(ev, "data");
        if (primary and self.handleBoundary(event_type, data)) return;
        const active = primary and self.isActive();
        if (!active) return;
        if (std.mem.eql(u8, event_type, "step/tool-call")) {
            for (getArr(data, "calls")) |c| if (c == .object) self.startTool(getStr(c.object, "id"), getStr(c.object, "name"), c.object.get("input"));
        } else if (std.mem.eql(u8, event_type, "step/tool-completed")) {
            self.finishTool(getStr(data, "call_id"), getObj(data, "result"));
        } else if (std.mem.eql(u8, event_type, "step/tool-result")) {
            for (getArr(data, "results")) |r| if (r == .object) self.finishTool(getStr(r.object, "call_id"), getObj(r.object, "result"));
        } else if (std.mem.eql(u8, event_type, "step/thinking") or std.mem.eql(u8, event_type, "step/text")) {
            const reasoning = std.mem.eql(u8, event_type, "step/thinking");
            const st = self.stream(if (reasoning) &self.thinking_streams else &self.text_streams, getStr(data, "request_id")) orelse return;
            self.emitDelta(reasoning, st.applyCommitted(getStr(data, "delta")));
        } else if (std.mem.eql(u8, event_type, "step/tool-use-start") or std.mem.eql(u8, event_type, "step/tool-start")) {
            self.startTool(getStr(data, "call_id"), "", null);
        } else if (std.mem.eql(u8, event_type, "step/tool-use")) {
            if (getObj(data, "call")) |c| self.startTool(getStr(c, "id"), getStr(c, "name"), c.get("input"));
        } else if (std.mem.eql(u8, event_type, "step/model-output-end")) {
            const status = getStr(data, "status");
            if (std.mem.eql(u8, status, "failed")) {
                const f = getObj(data, "failure");
                self.last_error = self.dup(firstNonEmpty(getStr(data, "error"), firstNonEmpty(getStr(f, "reason"), firstNonEmpty(getStr(data, "reason"), "Dim model output failed."))));
            } else if (std.mem.eql(u8, status, "cancelled") and getStr(data, "reason").len > 0) {
                self.last_error = self.dup(getStr(data, "reason"));
            }
        } else if (std.mem.eql(u8, event_type, "model/usage")) {
            self.onUsage(getObj(data, "usage"));
        }
    }

    /// Go onModelProgress: live text and thinking before the committed step events.
    fn onProgress(self: *Turn, p: std.json.ObjectMap) void {
        if (!self.isActive()) return;
        const b = getStr(p, "branchId");
        if (b.len > 0 and !std.mem.eql(u8, b, self.branch_id)) return;
        const tid = getStr(p, "turnId");
        if (tid.len > 0 and !std.mem.eql(u8, tid, self.active)) return;
        const req = getStr(p, "requestId");
        const thinking = getStr(p, "thinking");
        if (thinking.len > 0) if (self.stream(&self.thinking_streams, req)) |st| {
            self.emitDelta(true, st.applyProgress(@intCast(@max(0, getNum(p, "thinkingOffset") orelse 0)), thinking));
        };
        const text = getStr(p, "text");
        if (text.len > 0) if (self.stream(&self.text_streams, req)) |st| {
            self.emitDelta(false, st.applyProgress(@intCast(@max(0, getNum(p, "textOffset") orelse 0)), text));
        };
        for (getArr(p, "tools")) |t| if (t == .object) self.startTool(getStr(t.object, "callId"), getStr(t.object, "name"), null);
    }

    /// Go onApprovalRequest + handleApprovalDecision.
    fn onApproval(self: *Turn, p: std.json.ObjectMap) void {
        const req_id = getStr(p, "requestId");
        if (req_id.len == 0) return;
        const call_obj = getObj(p, "call");
        var decision: []const u8 = "deny";
        var raw_dec: ?[]u8 = null;
        defer if (raw_dec) |d| self.a.free(d);
        if (self.hooks.ask) |ask| {
            const input = if (call_obj) |c| (c.get("input") orelse .null) else .null;
            const summary = std.json.Stringify.valueAlloc(self.a, .{
                .tool = getStr(call_obj, "name"),
                .input = input,
                .reason = getStr(p, "reason"),
            }, .{}) catch null;
            if (summary) |s| {
                defer self.a.free(s);
                raw_dec = ask(self.hooks.ctx, self.a, "item/tool/requestApproval", s);
                if (raw_dec) |d| decision = mapApprovalDecision(d);
            }
        }
        const params = std.json.Stringify.valueAlloc(self.a, .{
            .sessionId = self.session_id,
            .branchId = firstNonEmpty(getStr(p, "branchId"), self.branch_id),
            .requestId = req_id,
            .decision = decision,
        }, .{}) catch return;
        defer self.a.free(params);
        self.client.callIgnore("approval.respond", params, 5000);
    }

    fn handleLine(self: *Turn, line: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const o = parsed.value.object;
        const method = getStr(o, "method");
        const params = getObj(o, "params") orelse return;
        const sid = getStr(params, "sessionId");
        if (sid.len > 0 and !std.mem.eql(u8, sid, self.session_id)) return;
        if (std.mem.eql(u8, method, "session.model.progress")) {
            self.onProgress(params);
        } else if (std.mem.eql(u8, method, "session.event")) {
            if (getObj(params, "event")) |ev| self.onEvent(getStr(params, "branchId"), ev);
        } else if (std.mem.eql(u8, method, "approval.request")) {
            self.onApproval(params);
        } else if (std.mem.eql(u8, method, "session.closed")) {
            if (!self.ended) self.endTurn("failed", firstNonEmpty(getStr(params, "reason"), "Dim session closed."));
        }
    }

    /// Go stopTurn: withdraw a queued input, else stop the branch.
    fn stop(self: *Turn) void {
        if (self.pending_input.len > 0) {
            const wp = std.json.Stringify.valueAlloc(self.a, .{ .sessionId = self.session_id, .branchId = self.branch_id, .inputId = self.pending_input }, .{}) catch return;
            defer self.a.free(wp);
            if (self.client.call("session.input.withdraw", wp, 3000)) |res| {
                defer self.a.free(res);
                if (std.mem.indexOf(u8, res, "\"deleted\"") != null) return;
            } else |_| {}
        }
        const sp = std.json.Stringify.valueAlloc(self.a, .{ .sessionId = self.session_id, .branchId = self.branch_id, .reason = "cancelled" }, .{}) catch return;
        defer self.a.free(sp);
        self.client.callIgnore("session.stop", sp, 3000);
    }

    fn fail(self: *Turn, msg: []const u8) void {
        self.sink.emit(.{ .kind = .failed, .text = msg });
    }

    /// Go attachSession. Sets the branch from the default branch.
    fn attach(self: *Turn, session_id: []const u8) !void {
        const p = try std.json.Stringify.valueAlloc(self.a, .{ .sessionId = session_id }, .{});
        defer self.a.free(p);
        const res = try self.client.call("session.attach", p, 30_000);
        defer self.a.free(res);
        self.session_id = self.dup(session_id);
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, res, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const b = getStr(getObj(parsed.value.object, "defaultBranch"), "branchId");
        if (b.len > 0) self.branch_id = self.dup(b);
    }

    /// Go openSession: attach to the bound session, else create a new one.
    fn open(self: *Turn, opts: Options) !void {
        const mode = preview.effectiveMode(opts.permission_mode, "");
        const preset = preview.dimPermissionPreset(opts.role, mode);
        const sel = parseModelSelection(opts.model);
        const effort = mapEffort(opts.effort);
        const tier = wireTier(opts.service_tier);

        if (opts.session_id.len > 0) {
            if (self.attach(opts.session_id)) {
                self.syncResumed(preset, sel, effort, tier);
                return;
            } else |err| {
                if (err != error.DimRpcError) return err;
                // Go isSessionNotFound: fall through and create a new session.
            }
        }

        const role = std.mem.trim(u8, opts.role, " \t");
        const no_tools = std.ascii.eqlIgnoreCase(role, "title") or std.ascii.eqlIgnoreCase(role, "reviewer");
        const empty_tools: []const []const u8 = &.{};
        var cur_tier = tier;
        const created: []u8 = blk: while (true) {
            const params = try std.json.Stringify.valueAlloc(self.a, .{
                .cwd = opts.cwd,
                .model = sel,
                .permissionPolicy = .{ .preset = preset },
                .modelPreferences = buildPrefs(effort, cur_tier),
                .tools = if (no_tools) empty_tools else null,
            }, json_opts);
            defer self.a.free(params);
            if (self.client.call("session.create", params, 45_000)) |res| break :blk res else |err| {
                // Go isDimUnsupportedServiceTierError: retry once at the standard tier.
                if (err == error.DimRpcError and cur_tier.len > 0) {
                    cur_tier = "";
                    continue;
                }
                return err;
            }
        };
        defer self.a.free(created);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.a, created, .{});
        defer parsed.deinit();
        const sid = if (parsed.value == .object) getStr(parsed.value.object, "sessionId") else "";
        if (sid.len == 0) return error.DimSessionMissing;
        try self.attach(sid);
    }

    /// Go syncResumedConfig: best effort, errors keep the stored session config.
    fn syncResumed(self: *Turn, preset: []const u8, sel: ?ModelSel, effort: []const u8, tier: []const u8) void {
        const gp = std.json.Stringify.valueAlloc(self.a, .{ .sessionId = self.session_id, .branchId = self.branch_id }, .{}) catch return;
        defer self.a.free(gp);
        if (self.client.call("session.permission.get", gp, 10_000)) |res| {
            defer self.a.free(res);
            if (std.json.parseFromSlice(std.json.Value, self.a, res, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const pol = getObj(parsed.value.object, "policy");
                    if (pol != null and !std.mem.eql(u8, getStr(pol, "preset"), preset)) {
                        var pol_v = pol.?;
                        pol_v.put(parsed.arena.allocator(), "preset", .{ .string = preset }) catch {};
                        const up = std.json.Stringify.valueAlloc(self.a, .{
                            .sessionId = self.session_id,
                            .branchId = self.branch_id,
                            .expectedVersion = getNum(parsed.value.object, "version") orelse 0,
                            .policy = std.json.Value{ .object = pol_v },
                        }, .{}) catch null;
                        if (up) |u| {
                            defer self.a.free(u);
                            self.client.callIgnore("session.permission.update", u, 10_000);
                        }
                    }
                }
            } else |_| {}
        } else |_| {}
        const s = sel orelse return;
        const mp = std.json.Stringify.valueAlloc(self.a, .{
            .sessionId = self.session_id,
            .branchId = self.branch_id,
            .providerId = s.provider,
            .modelId = s.modelId,
            .modelPreferences = buildPrefs(effort, tier),
        }, json_opts) catch return;
        defer self.a.free(mp);
        self.client.callIgnore("session.model.update", mp, 10_000);
    }

    fn submit(self: *Turn, prompt: []const u8) !void {
        const sub_id = core.newUuidV4();
        const Block = struct { type: []const u8, text: []const u8 };
        const p = try std.json.Stringify.valueAlloc(self.a, .{
            .sessionId = self.session_id,
            .submissionId = @as([]const u8, &sub_id),
            .branchId = self.branch_id,
            .user = .{ .content = &[_]Block{.{ .type = "text", .text = prompt }} },
            .mode = "queue",
        }, .{});
        defer self.a.free(p);
        const res = try self.client.call("session.submit", p, 30_000);
        defer self.a.free(res);
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, res, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value == .object) self.pending_input = self.dup(getStr(getObj(parsed.value.object, "event"), "id"));
    }

    /// Go loop + finalizeOutcome.
    fn loop(self: *Turn) void {
        while (!self.ended) {
            if (self.hooks.cancelled(self.hooks.ctx)) {
                self.stop();
                return;
            }
            const line = self.client.nextNotification(250) catch {
                self.fail(firstNonEmpty(self.last_error, "dim daemon connection closed"));
                return;
            } orelse continue;
            defer self.a.free(line);
            self.handleLine(line);
        }
        if (std.mem.eql(u8, self.end_status, "completed")) {
            self.sink.emit(.{ .kind = .completed, .status = "completed" });
            return;
        }
        if (self.hooks.cancelled(self.hooks.ctx)) return;
        const reason = firstNonEmpty(self.end_reason, self.last_error);
        if (reason.len > 0) return self.fail(reason);
        var buf: [128]u8 = undefined;
        self.fail(std.fmt.bufPrint(&buf, "Dim turn ended with status {s}.", .{firstNonEmpty(self.end_status, "unknown")}) catch "Dim turn failed.");
    }
};

/// Runs one turn on an open RPC connection. Emits session_bound, deltas, tools,
/// usage and then completed or failed. A cancelled run returns without a result.
pub fn runWithClient(a: Allocator, client: *Client, opts: Options, sink: core.TurnSink, hooks: Hooks) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var t: Turn = .{ .a = a, .ar = arena.allocator(), .client = client, .sink = sink, .hooks = hooks };
    t.open(opts) catch |err| {
        var buf: [512]u8 = undefined;
        return t.fail(std.fmt.bufPrint(&buf, "attach new dim session: {s}", .{if (err == error.DimRpcError) client.err_msg else @errorName(err)}) catch "attach new dim session failed");
    };
    sink.emit(.{ .kind = .session_bound, .id = t.session_id });
    if (hooks.cancelled(hooks.ctx)) return;
    const prompt = std.mem.trim(u8, opts.prompt, " \t\r\n");
    if (prompt.len == 0) return t.fail("empty user input");
    t.submit(prompt) catch |err| {
        var buf: [512]u8 = undefined;
        return t.fail(std.fmt.bufPrint(&buf, "dim session.submit failed: {s}", .{if (err == error.DimRpcError) client.err_msg else @errorName(err)}) catch "dim session.submit failed");
    };
    t.loop();
}

/// Go Adapter.Execute: connect to (or start) the Dim daemon and run one turn.
pub fn runTurn(a: Allocator, opts: Options, sink: core.TurnSink, hooks: Hooks) void {
    var detail: []u8 = &.{};
    defer if (detail.len > 0) a.free(detail);
    var client = connect(a, opts, &detail) catch |err| {
        var buf: [512]u8 = undefined;
        const msg = if (detail.len > 0) detail else std.fmt.bufPrint(&buf, "DimAgent daemon is not reachable ({s}): {s}", .{ opts.exe, @errorName(err) }) catch "DimAgent daemon is not reachable";
        sink.emit(.{ .kind = .failed, .text = msg });
        return;
    };
    defer client.deinit();
    runWithClient(a, &client, opts, sink, hooks);
}

// -- Tests ----------------------------------------------------------------------

const Recorder = struct {
    a: Allocator,
    kinds: std.ArrayList(core.TurnEventKind) = .empty,
    text: std.ArrayList(u8) = .empty,
    tool_end: std.ArrayList(u8) = .empty,
    session: std.ArrayList(u8) = .empty,
    failed: std.ArrayList(u8) = .empty,
    exit_code: ?i32 = null,
    input_tokens: i64 = 0,

    fn deinit(self: *Recorder) void {
        self.kinds.deinit(self.a);
        self.text.deinit(self.a);
        self.tool_end.deinit(self.a);
        self.session.deinit(self.a);
        self.failed.deinit(self.a);
    }

    fn emit(ctx: *anyopaque, ev: core.TurnEvent) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.kinds.append(self.a, ev.kind) catch {};
        switch (ev.kind) {
            .text_delta => self.text.appendSlice(self.a, ev.text) catch {},
            .tool_end => {
                self.tool_end.appendSlice(self.a, ev.text) catch {};
                self.exit_code = ev.exit_code;
            },
            .session_bound => self.session.appendSlice(self.a, ev.id) catch {},
            .usage => self.input_tokens = ev.input_tokens,
            .failed => self.failed.appendSlice(self.a, ev.text) catch {},
            else => {},
        }
    }
};

const FakeDim = struct {
    fd: std.c.fd_t,
    create_params: [1024]u8 = undefined,
    create_len: usize = 0,

    fn writeLine(self: *FakeDim, line: []const u8) void {
        _ = std.c.write(self.fd, line.ptr, line.len);
        _ = std.c.write(self.fd, "\n", 1);
    }

    fn run(self: *FakeDim) void {
        var acc: [65536]u8 = undefined;
        var len: usize = 0;
        while (true) {
            const n = std.c.read(self.fd, acc[len..].ptr, acc.len - len);
            if (n <= 0) return;
            len += @intCast(n);
            while (std.mem.indexOfScalar(u8, acc[0..len], '\n')) |nl| {
                self.handle(acc[0..nl]);
                const rem = len - (nl + 1);
                std.mem.copyForwards(u8, acc[0..rem], acc[nl + 1 .. len]);
                len = rem;
            }
        }
    }

    fn handle(self: *FakeDim, line: []const u8) void {
        var buf: [512]u8 = undefined;
        const id_at = std.mem.indexOf(u8, line, "\"id\":") orelse return;
        const id_end = std.mem.indexOfScalarPos(u8, line, id_at + 5, ',') orelse return;
        const id = line[id_at + 5 .. id_end];
        if (std.mem.indexOf(u8, line, "\"method\":\"session.create\"") != null) {
            const p = std.mem.indexOf(u8, line, "\"params\":") orelse return;
            const body = line[p..];
            const n = @min(body.len, self.create_params.len);
            @memcpy(self.create_params[0..n], body[0..n]);
            self.create_len = n;
            self.writeLine(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"sessionId\":\"s1\",\"sequence\":0}}}}", .{id}) catch return);
        } else if (std.mem.indexOf(u8, line, "\"method\":\"session.attach\"") != null) {
            self.writeLine(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"sessionId\":\"s1\",\"running\":false,\"sequence\":0,\"defaultBranch\":{{\"branchId\":\"b1\",\"sequence\":0}}}}}}", .{id}) catch return);
        } else if (std.mem.indexOf(u8, line, "\"method\":\"session.submit\"") != null) {
            self.writeLine(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"event\":{{\"id\":\"in-1\"}}}}}}", .{id}) catch return);
            const ev = "{\"jsonrpc\":\"2.0\",\"method\":\"session.event\",\"params\":{\"sessionId\":\"s1\",\"branchId\":\"b1\",\"event\":";
            self.writeLine(ev ++ "{\"type\":\"input\",\"name\":\"consumed\",\"data\":{\"input_id\":\"in-1\"}}}}");
            self.writeLine(ev ++ "{\"type\":\"turn\",\"name\":\"start\",\"data\":{\"turn_id\":\"t1\"}}}}");
            self.writeLine("{\"jsonrpc\":\"2.0\",\"method\":\"session.model.progress\",\"params\":{\"sessionId\":\"s1\",\"branchId\":\"b1\",\"turnId\":\"t1\",\"requestId\":\"r1\",\"text\":\"Hel\",\"textOffset\":0}}");
            self.writeLine(ev ++ "{\"type\":\"step\",\"name\":\"text\",\"data\":{\"turn_id\":\"t1\",\"request_id\":\"r1\",\"delta\":\"Hello\"}}}}");
            self.writeLine(ev ++ "{\"type\":\"step\",\"name\":\"tool-call\",\"data\":{\"turn_id\":\"t1\",\"calls\":[{\"id\":\"c1\",\"name\":\"bash\",\"input\":{\"cmd\":\"ls\"}}]}}}}");
            self.writeLine(ev ++ "{\"type\":\"step\",\"name\":\"tool-result\",\"data\":{\"turn_id\":\"t1\",\"results\":[{\"call_id\":\"c1\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"a.txt\"}],\"effects\":[{\"kind\":\"commandRun\",\"exitCode\":0}]}}]}}}}");
            self.writeLine(ev ++ "{\"type\":\"model\",\"name\":\"usage\",\"data\":{\"turn_id\":\"t1\",\"usage\":{\"promptTokens\":10,\"completionTokens\":5,\"totalTokens\":15}}}}}");
            self.writeLine(ev ++ "{\"type\":\"turn\",\"name\":\"end\",\"data\":{\"turn_id\":\"t1\",\"status\":\"completed\"}}}}");
        } else {
            self.writeLine(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"unknown\"}}}}", .{id}) catch return);
        }
    }
};

fn neverCancelled(_: *anyopaque) bool {
    return false;
}

test "dim live turn follows the Go session protocol" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var sv: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed;
    var fake: FakeDim = .{ .fd = sv[1] };
    const th = try std.Thread.spawn(.{}, FakeDim.run, .{&fake});
    var rec: Recorder = .{ .a = a };
    defer rec.deinit();
    {
        var client: Client = .{ .a = a, .fd = sv[0] };
        defer client.deinit();
        var dummy: u8 = 0;
        runWithClient(a, &client, .{ .prompt = "list files", .model = "openai/gpt-5", .cwd = "/repo" }, .{ .ctx = &rec, .emit_fn = Recorder.emit }, .{ .ctx = &dummy, .cancelled = neverCancelled });
    }
    th.join();
    _ = std.c.close(sv[1]);

    try std.testing.expectEqualStrings("", rec.failed.items);
    try std.testing.expectEqualStrings("s1", rec.session.items);
    try std.testing.expectEqualStrings("Hello", rec.text.items);
    try std.testing.expect(std.mem.indexOf(u8, rec.tool_end.items, "a.txt") != null);
    try std.testing.expectEqual(@as(?i32, 0), rec.exit_code);
    try std.testing.expectEqual(@as(i64, 10), rec.input_tokens);
    try std.testing.expectEqual(core.TurnEventKind.completed, rec.kinds.items[rec.kinds.items.len - 1]);
    const create = fake.create_params[0..fake.create_len];
    try std.testing.expect(std.mem.indexOf(u8, create, "\"preset\":\"full-access\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, create, "\"provider\":\"openai\",\"modelId\":\"gpt-5\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, create, "\"cwd\":\"/repo\"") != null);
}

test "dim live turn reports a session.create error" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var sv: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed;
    const Srv = struct {
        fn run(fd: std.c.fd_t) void {
            var buf: [4096]u8 = undefined;
            const n = std.c.read(fd, &buf, buf.len);
            if (n <= 0) return;
            const msg = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"no provider configured\"}}\n";
            _ = std.c.write(fd, msg, msg.len);
            _ = std.c.read(fd, &buf, buf.len);
        }
    };
    const th = try std.Thread.spawn(.{}, Srv.run, .{sv[1]});
    var rec: Recorder = .{ .a = a };
    defer rec.deinit();
    {
        var client: Client = .{ .a = a, .fd = sv[0] };
        defer client.deinit();
        var dummy: u8 = 0;
        runWithClient(a, &client, .{ .prompt = "hi" }, .{ .ctx = &rec, .emit_fn = Recorder.emit }, .{ .ctx = &dummy, .cancelled = neverCancelled });
    }
    th.join();
    _ = std.c.close(sv[1]);
    try std.testing.expect(std.mem.indexOf(u8, rec.failed.items, "no provider configured") != null);
}

test "dim stream state merges progress and committed deltas" {
    var st: StreamState = .{};
    try std.testing.expectEqualStrings("Hel", st.applyProgress(0, "Hel"));
    try std.testing.expectEqualStrings("lo", st.applyCommitted("Hello"));
    try std.testing.expectEqualStrings(" world", st.applyCommitted(" world"));
    try std.testing.expectEqualStrings("", st.applyProgress(0, "Hello"));
    try std.testing.expectEqualStrings("deny", mapApprovalDecision("decline"));
    try std.testing.expectEqualStrings("allow", mapApprovalDecision("acceptForSession"));
}
