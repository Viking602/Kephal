//! Live DimAgent turns. Port of Go internal/runtime/dim (daemon.go,
//! rpc.go, turn.go, mcp.go, wire.go).
//!
//! Kephal talks NDJSON JSON-RPC 2.0 to one shared `dim-app-server` daemon
//! over a Unix socket (POSIX) or a named pipe (Windows), see
//! dim_transport.zig. The daemon serves a private product home under the
//! Kephal data dir, so it does not touch the user's global ~/.dimcode.
//!
//! A turn shows ask_user questions as Ask Cards, plan tools as plan cards,
//! compaction as event cards, accepts mid-turn steering through
//! dim_steer.Inbox, leases Kephal's MCP servers to the session, and binds
//! custom provider models through startup.connection (dim_wire.zig).

const std = @import("std");
const ChildSteps = @import("child_steps.zig");
const builtin = @import("builtin");
const core = @import("core.zig");
const preview = @import("preview.zig");
const transport = @import("dim_transport.zig");
const wire = @import("dim_wire.zig");
const dim_steer = @import("dim_steer.zig");
const Allocator = std.mem.Allocator;

pub const protocol_version_max: u32 = 4;
pub const protocol_version_min: u32 = 3;
const daemon_start_timeout_ms: i64 = 15_000;
const max_frame_bytes: usize = 16 << 20;
/// Go steerTimer: wait this long after turn/end for unconsumed steers.
const steer_grace_ms: i64 = 5_000;
/// Go runCompact timeout.
const compact_timeout_ms: i64 = 5 * 60_000;
/// Go tempMCPRenewInterval.
const mcp_renew_ms: i64 = 10_000;

/// Go approval card method: "dim/approval/<tool>".
fn approvalMethodAlloc(ar: Allocator, tool: []const u8) ![]u8 {
    return std.fmt.allocPrint(ar, "dim/approval/{s}", .{firstNonEmpty(tool, "tool")});
}

/// Go strippedDimEnvKeys. DIM_* model overrides in the inherited shell must not
/// hijack structured RPC sessions.
pub const stripped_env_keys = [_][]const u8{
    "DIM_MODEL",               "DIM_EFFORT_LEVEL",       "DIM_BASE_URL",
    "DIM_API_FORMAT",          "DIM_API_KEY",            "DIM_AUTH_TOKEN",
    "DIM_CUSTOM_HEADERS",      "DIM_MAX_CONTEXT_TOKENS", "DIM_MAX_OUTPUT_TOKENS",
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
    skill_plan: @import("skills.zig").Plan = .{},
    /// Kephal executable and thread for the temporary MCP lease. Empty
    /// self_exe skips the lease.
    self_exe: []const u8 = "",
    thread_id: []const u8 = "",
    run_id: []const u8 = "",
    /// Daemon settings JSON for custom-provider model binding.
    settings_json: []const u8 = "",
    shared_codex: @import("../providers/codex_oauth.zig").Selection = .{},
    /// Mid-turn steering inbox registered with the actor.
    steer: ?*dim_steer.Inbox = null,
};

pub const Hooks = struct {
    ctx: *anyopaque,
    cancelled: *const fn (ctx: *anyopaque) bool,
    /// Dim binds its skill selection when the native session is created.
    /// Carry the Kephal conversation over if that selection is now stale.
    skill_handoff: ?*const fn (ctx: *anyopaque, a: Allocator) anyerror!?[]u8 = null,
    /// Shows an approval card and blocks until the user decides. Returns the owned
    /// raw decision, or null when the run is cancelled or the card expires.
    ask: ?*const fn (ctx: *anyopaque, a: Allocator, method: []const u8, summary_json: []const u8) ?[]u8 = null,
};

const nowMs = @import("shared").time.awakeMs;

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
    conn: transport.Conn,
    /// Guards next_id and writes; the lease thread also sends.
    write_mu: std.Io.Mutex = .init,
    /// Optional cancellation check while call waits.
    cancel_ctx: ?*anyopaque = null,
    cancel_fn: ?*const fn (ctx: *anyopaque) bool = null,
    acc: std.ArrayList(u8) = .empty,
    /// Notifications that arrived while a call waited for its response. Owned lines.
    queue: std.ArrayList([]u8) = .empty,
    next_id: i64 = 1,
    closed: bool = false,
    /// Message of the last JSON-RPC error.
    err_msg: []u8 = &.{},

    pub fn deinit(self: *Client) void {
        self.conn.close();
        self.acc.deinit(self.a);
        for (self.queue.items) |l| self.a.free(l);
        self.queue.deinit(self.a);
        if (self.err_msg.len > 0) self.a.free(self.err_msg);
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
            var buf: [16384]u8 = undefined;
            const n = self.conn.read(&buf, timeout_ms) catch {
                self.closed = true;
                continue;
            };
            if (n == 0) return null;
            try self.acc.appendSlice(self.a, buf[0..n]);
        }
    }

    /// Next notification line (owned), or null after timeout_ms.
    fn nextNotification(self: *Client, timeout_ms: i32) !?[]u8 {
        if (self.queue.items.len > 0) return self.queue.orderedRemove(0);
        return self.readLine(timeout_ms);
    }

    /// Writes one request without waiting for its response. Returns its id.
    /// Safe to call from another thread (the MCP lease renewal).
    pub fn send(self: *Client, method: []const u8, params_json: []const u8) !i64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.write_mu.lockUncancelable(io);
        defer self.write_mu.unlock(io);
        const id = self.next_id;
        self.next_id += 1;
        const req = try std.fmt.allocPrint(self.a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, params_json });
        defer self.a.free(req);
        try self.conn.writeAll(req);
        return id;
    }

    /// Sends one request and waits for its response. Returns the owned result JSON.
    /// A JSON-RPC error returns error.DimRpcError and sets err_msg. With
    /// cancel_fn set, a cancelled run returns error.Cancelled.
    pub fn call(self: *Client, method: []const u8, params_json: []const u8, timeout_ms: i64) ![]u8 {
        const id = try self.send(method, params_json);
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (self.cancel_fn) |f| if (f(self.cancel_ctx.?)) return error.Cancelled;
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

/// Go negotiateHello: protocol v4, then a fresh connection with v3.
fn dialHello(a: Allocator, endpoint: []const u8) !Client {
    var version = protocol_version_max;
    while (true) : (version -= 1) {
        var c: Client = .{ .a = a, .conn = try transport.dial(a, endpoint) };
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
    if (comptime !transport.is_windows) _ = std.c.chmod(z, 0o700);
}

/// Go daemonManager.connect: reuse the daemon of the product home, or spawn a
/// detached `dim-app-server` and wait until it answers `hello`.
/// On failure, detail gets an owned message for the user.
fn connect(a: Allocator, opts: Options, detail: *[]u8) !Client {
    if (opts.endpoint_override.len > 0) return dialHello(a, opts.endpoint_override);

    const tio = @import("../workspace/workspace.zig").sharedProcIo();

    const base = if (opts.data_dir.len > 0 and !std.mem.eql(u8, opts.data_dir, ":memory:"))
        try std.fs.path.join(a, &.{ opts.data_dir, "runtime-profiles", "dim", "home" })
    else
        try a.dupe(u8, "/tmp/kephal-dim-home");
    defer a.free(base);
    const native = try std.fs.path.join(a, &.{ base, "rust" });
    defer a.free(native);
    try ensurePrivateDir(tio, a, base);
    try ensurePrivateDir(tio, a, native);
    const endpoint = try transport.endpointForNativeHome(a, native);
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
        if (comptime !transport.is_windows) _ = std.c.chmod(lz, 0o600);
    } else |_| {}

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, opts.exe);
    if (!preview.isDimAppServerPath(opts.exe)) try argv.append(a, "app-server");
    try argv.appendSlice(a, &.{ transport.endpoint_flag, endpoint, "--no-ws", "--home", native, "--product-home", base });
    // Go spawnAndAwaitDaemon: pass the npm package companions when present.
    var comp_arena = std.heap.ArenaAllocator.init(a);
    defer comp_arena.deinit();
    const comp = wire.discoverCompanions(tio, comp_arena.allocator(), opts.exe);
    if (comp.web_assets.len > 0) try argv.appendSlice(a, &.{ "--web-assets", comp.web_assets });
    if (comp.defaults.len > 0) try argv.appendSlice(a, &.{ "--defaults", comp.defaults });
    _ = std.process.spawn(tio, .{
        .argv = argv.items,
        .cwd = .{ .path = base },
        .environ_map = opts.env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = log },
        // Go detachDaemonCmd: the daemon outlives the turn and its process group.
        .pgid = if (comptime transport.is_windows) null else 0,
        .create_no_window = true,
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
    const e = @import("effort.zig").forRuntime("dim", preview.normalizeEffort(raw));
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

/// Parent and nested results have the same wire format. The caller chooses
/// whether the output writer retains the whole result or a bounded preview.
const ToolResult = struct {
    raw: ?std.json.ObjectMap,
    exit_code: ?i32 = null,
    failed: bool = false,

    fn read(raw: ?std.json.ObjectMap) ToolResult {
        var result = ToolResult{ .raw = raw };
        const obj = raw orelse return result;
        if (obj.get("isError")) |e| result.failed = e == .bool and e.bool;
        for (getArr(obj, "effects")) |effect| {
            if (effect != .object or !std.mem.eql(u8, getStr(effect.object, "kind"), "commandRun")) continue;
            const code = getNum(effect.object, "exitCode") orelse continue;
            if (result.exit_code == null or code != 0)
                result.exit_code = @intCast(std.math.clamp(code, std.math.minInt(i32), std.math.maxInt(i32)));
            if (code != 0) result.failed = true;
        }
        return result;
    }

    fn write(self: ToolResult, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const obj = self.raw orelse return;
        var wrote = false;
        if (obj.get("content")) |content| switch (content) {
            .string => |s| if (s.len != 0) return out.writeAll(s),
            .array => |arr| for (arr.items) |item| {
                if (item != .object) continue;
                const text = getStr(item.object, "text");
                if (text.len == 0) continue;
                if (wrote) try out.writeByte('\n');
                try out.writeAll(text);
                wrote = true;
            },
            else => {},
        };
        if (!wrote) if (obj.get("structuredContent")) |sc| {
            if (sc != .null) try std.json.Stringify.value(sc, .{}, out);
        };
    }
};

const Turn = struct {
    a: Allocator,
    /// Owns the turn-scoped strings and maps.
    ar: Allocator,
    client: *Client,
    sink: core.TurnSink,
    hooks: Hooks,
    session_id: []const u8 = "",
    branch_id: []const u8 = "main",
    skill_handoff_prompt: ?[]const u8 = null,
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
    /// Nested child steps keyed by root parent tool `call_id` (Dim native subagents).
    child_steps: std.StringHashMapUnmanaged(ChildSteps) = .empty,
    /// Maps child `call_id` -> parent `call_id` so multi-level child calls roll up cleanly.
    child_call_parent: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Tool call ids that update the plan card.
    plan_ids: std.StringHashMapUnmanaged(void) = .empty,
    /// Question card ids already shown (event or request id + ":" + call id).
    questions_done: std.StringHashMapUnmanaged(void) = .empty,
    approvals_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Steering input ids that Dim has not consumed yet.
    pending_steers: std.StringHashMapUnmanaged(void) = .empty,
    steer: ?*dim_steer.Inbox = null,
    seq: u32 = 0,
    mcp_binding: []const u8 = "",
    lease: McpLease = .{},
    lease_thread: ?std.Thread = null,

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
        // Go endTurn: a turn that did not complete drops the pending steers.
        if (!std.ascii.eqlIgnoreCase(status, "completed")) {
            self.pending_steers.clearRetainingCapacity();
            self.consumed = false;
        }
    }

    /// Go tryEmitPlanFromRaw: one "dim-plan" card per turn.
    fn emitPlan(self: *Turn, plan: ?wire.Plan) void {
        const p = plan orelse return;
        defer self.a.free(p.json);
        self.sink.emit(.{ .kind = .plan_update, .id = "dim-plan", .title = "Plan", .text = p.json, .status = p.status, .replace = true });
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
        // Go emitToolCall: plan tools update the plan card instead of a tool row.
        if (self.plan_ids.contains(id) or wire.isPlanToolName(name)) {
            if (!self.plan_ids.contains(id)) self.plan_ids.put(self.ar, self.dup(id), {}) catch {};
            if (input) |v| self.emitPlan(wire.decodeStepsPlan(self.a, v));
            return;
        }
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
        // Go finishToolCall: a plan tool result can carry the updated plan.
        if (self.plan_ids.contains(id)) {
            if (result) |r| self.emitPlan(wire.planFromToolResult(self.a, .{ .object = r }));
            return;
        }
        if (!self.tools.contains(id)) self.startTool(id, "", null);
        const info = self.tools.get(id) orelse ToolInfo{ .name = "", .input = "" };
        const outcome = ToolResult.read(result);
        const augmented = if (self.child_steps.getPtr(id)) |cs| cs.encode(self.a, info.input, .{}) catch null else null;
        defer if (augmented) |bytes| self.a.free(bytes);
        const input_text = augmented orelse info.input;
        var body: std.Io.Writer.Allocating = .init(self.a);
        defer body.deinit();
        if (input_text.len > 0) {
            body.writer.writeAll(input_text) catch return;
            body.writer.writeByte('\n') catch return;
        }
        const output_start = body.written().len;
        outcome.write(&body.writer) catch {};
        const text = if (body.written().len == output_start) input_text else body.written();
        self.sink.emit(.{
            .kind = .tool_end,
            .id = id,
            .title = firstNonEmpty(info.name, "tool"),
            .text = text,
            .replace = true,
            .status = if (outcome.failed) "failed" else "completed",
            .exit_code = outcome.exit_code,
        });
    }

    fn resolveRootParent(self: *const Turn, parent_call_id: []const u8) []const u8 {
        var cur = parent_call_id;
        var depth: usize = 0;
        while (depth < 8) : (depth += 1) {
            const next = self.child_call_parent.get(cur) orelse break;
            if (next.len == 0 or std.mem.eql(u8, next, cur)) break;
            cur = next;
        }
        return cur;
    }

    fn recordChildCall(self: *Turn, steps: *ChildSteps, parent: []const u8, call: std.json.ObjectMap) bool {
        const id = getStr(call, "id");
        if (!(steps.beginTool(self.ar, id, getStr(call, "name"), call.get("input")) catch false)) return false;
        if (id.len > 0) self.child_call_parent.put(self.ar, self.dup(id), self.dup(parent)) catch {};
        return true;
    }

    fn recordChildResult(self: *Turn, steps: *ChildSteps, id: []const u8, result: ?std.json.ObjectMap) bool {
        const outcome = ToolResult.read(result);
        // Include the first omitted byte so finishTool can clip a split UTF-8 codepoint.
        var bytes: [ChildSteps.max_text + 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        outcome.write(&writer) catch {};
        return steps.finishTool(self.ar, id, writer.buffered(), outcome.failed) catch false;
    }

    fn emitChildUpdate(self: *Turn, parent_id: []const u8, cs: *const ChildSteps) void {
        const info = self.tools.get(parent_id) orelse return;
        const merged = cs.encode(self.a, info.input, .{}) catch return;
        defer self.a.free(merged);
        self.sink.emit(.{
            .kind = .tool_update,
            .id = parent_id,
            .title = firstNonEmpty(info.name, "tool"),
            .text = merged,
            .replace = true,
            .status = "running",
            .background = true,
        });
    }

    fn recordChildEvent(self: *Turn, parent_call_id: []const u8, event_type: []const u8, data: ?std.json.ObjectMap) void {
        const root_parent = self.resolveRootParent(parent_call_id);
        if (!self.tools.contains(root_parent)) return;
        const gop = self.child_steps.getOrPut(self.ar, root_parent) catch return;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.dup(root_parent);
            gop.value_ptr.* = .{};
        }
        const cs = gop.value_ptr;
        var changed = false;

        if (std.mem.eql(u8, event_type, "step/tool-call")) {
            for (getArr(data, "calls")) |call| if (call == .object) {
                changed = self.recordChildCall(cs, root_parent, call.object) or changed;
            };
        } else if (std.mem.eql(u8, event_type, "step/tool-use")) {
            if (getObj(data, "call")) |call| changed = self.recordChildCall(cs, root_parent, call);
        } else if (std.mem.eql(u8, event_type, "step/tool-completed")) {
            changed = self.recordChildResult(cs, getStr(data, "call_id"), getObj(data, "result"));
        } else if (std.mem.eql(u8, event_type, "step/tool-result")) {
            for (getArr(data, "results")) |row| if (row == .object) {
                changed = self.recordChildResult(cs, getStr(row.object, "call_id"), getObj(row.object, "result")) or changed;
            };
        } else if (std.mem.eql(u8, event_type, "step/thinking") or std.mem.eql(u8, event_type, "step/text")) {
            const kind: ChildSteps.TextKind = if (std.mem.eql(u8, event_type, "step/thinking")) .reasoning else .assistant;
            changed = cs.addText(self.ar, kind, getStr(data, "delta"), .delta) catch false;
        }
        if (changed) self.emitChildUpdate(root_parent, cs);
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
    /// A consumed steering input can start a continuation turn.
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
            if (iid.len == 0) return true;
            const initial = self.pending_input.len > 0 and std.mem.eql(u8, iid, self.pending_input);
            const steered = self.pending_steers.remove(iid);
            if (initial) self.pending_input = "";
            if (consumed and (initial or (steered and self.pending_input.len == 0))) {
                if (self.observed.len > 0 and !std.mem.eql(u8, self.observed, self.active)) {
                    self.consumed = false;
                    self.startObserved();
                } else if (self.active.len == 0 or self.ended) {
                    self.consumed = true;
                }
            } else if (!consumed and initial) {
                self.consumed = false;
                self.pending_steers.clearRetainingCapacity();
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
        const parent_call_id = getStr(ev, "parent_call_id");
        const primary = std.mem.eql(u8, branch, self.branch_id) and parent_call_id.len == 0;
        var type_buf: [128]u8 = undefined;
        const event_type = std.fmt.bufPrint(&type_buf, "{s}/{s}", .{ getStr(ev, "type"), getStr(ev, "name") }) catch return;
        const data = getObj(ev, "data");
        if (primary and self.handleBoundary(event_type, data)) return;
        const active = primary and self.isActive();
        if (std.mem.eql(u8, event_type, "step/tool-call")) {
            // Child calls can ask questions too; only this turn's own calls get top-level tool rows.
            for (getArr(data, "calls")) |c| if (c == .object) {
                if (active) self.startTool(getStr(c.object, "id"), getStr(c.object, "name"), c.object.get("input"));
                if (std.mem.eql(u8, getStr(c.object, "name"), "ask_user"))
                    self.askUser(branch, getStr(ev, "id"), getStr(data, "request_id"), c.object);
            };
            if (parent_call_id.len > 0 and self.isActive()) self.recordChildEvent(parent_call_id, event_type, data);
            return;
        }
        if (parent_call_id.len > 0 and self.isActive()) {
            self.recordChildEvent(parent_call_id, event_type, data);
            return;
        }
        if (!active) return;
        if (std.mem.eql(u8, event_type, "step/tool-completed")) {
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
        } else if (std.mem.eql(u8, event_type, "context/compaction-start")) {
            const Start = struct { strategy: []const u8, trigger: []const u8 };
            const text = std.json.Stringify.valueAlloc(self.ar, Start{ .strategy = getStr(data, "strategy"), .trigger = getStr(data, "trigger") }, .{}) catch "";
            self.emitEvent(self.compactId(), "compaction", text, "inProgress");
        } else if (std.mem.eql(u8, event_type, "context/compaction")) {
            const raw = getStr(data, "status");
            const status: []const u8 = if (std.mem.eql(u8, raw, "failed")) "failed" else if (std.mem.eql(u8, raw, "cancelled")) "interrupted" else "completed";
            const Done = struct { @"error": []const u8, reason: []const u8, status: []const u8 };
            const text = std.json.Stringify.valueAlloc(self.ar, Done{ .@"error" = getStr(data, "error"), .reason = getStr(data, "reason"), .status = raw }, .{}) catch "";
            self.emitEvent(self.compactId(), "compaction", text, status);
        }
    }

    /// Go: "dim-compact-" + the active turn id.
    fn compactId(self: *Turn) []const u8 {
        return std.fmt.allocPrint(self.ar, "dim-compact-{s}", .{firstNonEmpty(self.active, "turn")}) catch "dim-compact-turn";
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

    /// Go onApprovalRequest + handleApprovalDecision. The card method is
    /// "dim/approval/<tool>"; the summary is the reason, else the compact
    /// tool input, else the tool name.
    fn onApproval(self: *Turn, p: std.json.ObjectMap) void {
        const req_id = getStr(p, "requestId");
        if (req_id.len == 0 or self.approvals_seen.contains(req_id)) return;
        self.approvals_seen.put(self.ar, self.dup(req_id), {}) catch {};
        const call_obj = getObj(p, "call");
        const name = getStr(call_obj, "name");
        var decision: []const u8 = "deny";
        var raw_dec: ?[]u8 = null;
        defer if (raw_dec) |d| self.a.free(d);
        if (self.hooks.ask) |ask| {
            var summary: []const u8 = getStr(p, "reason");
            var owned: ?[]u8 = null;
            defer if (owned) |s| self.a.free(s);
            if (summary.len == 0) if (call_obj) |c| if (c.get("input")) |in| if (in == .object and in.object.count() > 0) {
                owned = std.json.Stringify.valueAlloc(self.a, in, .{}) catch null;
                if (owned) |s| summary = s;
            };
            if (summary.len == 0) summary = name;
            const method = approvalMethodAlloc(self.ar, name) catch "dim/approval/tool";
            raw_dec = ask(self.hooks.ctx, self.a, method, summary);
            if (raw_dec) |d| decision = mapApprovalDecision(d);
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

    fn staleSkills(self: *Turn, opts: Options, notice: ?[]const u8) !bool {
        // An unrestricted native session has no marker. A filtered one needs
        // a fresh selection on both enable and disable, including after restart.
        if (opts.thread_id.len > 0) {
            const id = try std.json.Stringify.valueAlloc(self.ar, .{ .sessionId = self.session_id }, .{});
            if (self.client.call("session.host_config.get", id, 5000)) |config| {
                defer self.a.free(config);
                const host = try std.json.parseFromSliceLeaky(std.json.Value, self.ar, config, .{});
                if (host == .object) {
                    const saved = getStr(host.object, "appendSystemPrompt");
                    if (std.mem.startsWith(u8, saved, @import("skills.zig").dim_prefix))
                        return !std.mem.eql(u8, saved, notice orelse "");
                }
            } else |err| if (err != error.DimRpcError) return err;
        }
        if (!opts.skill_plan.restricted) return false;
        const params = try std.json.Stringify.valueAlloc(self.ar, .{ .sessionId = self.session_id, .branchId = self.branch_id }, .{});
        const raw = try self.client.call("session.skills", params, 5000);
        defer self.a.free(raw);
        const result = try std.json.parseFromSliceLeaky(std.json.Value, self.ar, raw, .{});
        if (result != .object or !result.object.contains("skills")) return error.InvalidSkillCatalog;
        for (getArr(result.object, "skills")) |item| {
            if (item == .object and opts.skill_plan.denies(getStr(item.object, "name"))) return true;
        }
        return false;
    }

    // Native Dim skills.set_enabled changes every session in the product
    // home. Use the per-session name list and retain enabled plugin skills.
    fn selectedSkills(self: *Turn, opts: Options) !?[]const []const u8 {
        if (!opts.skill_plan.restricted) return null;
        var selected: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (opts.skill_plan.allowed_names) |name| {
            if (!opts.skill_plan.denies(name)) try selected.put(self.ar, name, {});
        }
        const params = try std.json.Stringify.valueAlloc(self.ar, .{ .cwd = opts.cwd }, .{});
        const raw = try self.client.call("skills.catalog", params, 5000);
        defer self.a.free(raw);
        const result = try std.json.parseFromSliceLeaky(std.json.Value, self.ar, raw, .{ .allocate = .alloc_always });
        if (result != .object) return error.InvalidSkillCatalog;
        for (getArr(result.object, "entries")) |item| {
            if (item != .object) continue;
            const enabled = item.object.get("enabled") orelse continue;
            if (enabled != .bool or !enabled.bool) continue;
            const source = getStr(item.object, "source");
            if (!std.mem.startsWith(u8, source, "plugin:") and !std.mem.eql(u8, source, "builtin")) continue;
            const name = getStr(item.object, "name");
            if (name.len > 0 and !opts.skill_plan.denies(name)) try selected.put(self.ar, name, {});
        }
        return selected.keys();
    }

    /// Go openSession: attach to the bound session, else create a new one.
    /// A custom provider model binds through startup.connection (Go
    /// resolveDimCustomModelWithTier).
    fn open(self: *Turn, opts: Options) !void {
        const mode = preview.effectiveMode(opts.permission_mode, "");
        const preset = preview.dimPermissionPreset(opts.role, mode);
        var sel = parseModelSelection(opts.model);
        var startup: ?std.json.Value = null;
        var shared_codex = false;
        if (try wire.resolveBinding(self.ar, opts.data_dir, opts.settings_json, opts.model, firstNonEmpty(opts.thread_id, opts.run_id), opts.shared_codex)) |b| {
            sel = .{ .modelId = b.model_id };
            startup = try std.json.parseFromSliceLeaky(std.json.Value, self.ar, b.startup_json, .{});
            shared_codex = b.shared_codex;
        }
        const effort = mapEffort(opts.effort);
        // A custom model runs at the standard tier: the Go tier proxy routes are not ported.
        const tier = if (startup != null) "" else wireTier(opts.service_tier);
        const notice = try @import("skills.zig").dimNotice(self.ar, opts.skill_plan);
        if (opts.session_id.len > 0) {
            if (self.attach(opts.session_id)) {
                // Compaction belongs to the attached conversation. Resolve
                // changed skill selections on its next model turn.
                if (isCompact(opts.prompt) or !try self.staleSkills(opts, notice)) {
                    self.syncPermissions(preset);
                    if (sel) |model| self.syncModel(model, effort, tier, startup) catch |err| {
                        // The stored model or proxy token may belong to an older
                        // daemon. Do not submit a shared turn if rebinding failed.
                        if (shared_codex) return err;
                    };
                    self.restoreQuestions();
                    return;
                }
                if (self.hooks.skill_handoff) |handoff| self.skill_handoff_prompt = try handoff(self.hooks.ctx, self.ar);
                self.session_id = "";
                self.branch_id = "main";
            } else |err| {
                if (err != error.DimRpcError) return err;
                // Go isSessionNotFound: fall through and create a new session.
            }
        }
        const role = std.mem.trim(u8, opts.role, " \t");
        const no_tools = std.ascii.eqlIgnoreCase(role, "title") or std.ascii.eqlIgnoreCase(role, "reviewer");
        const empty_tools: []const []const u8 = &.{};
        const selected = try self.selectedSkills(opts);
        var cur_tier = tier;
        const created: []u8 = blk: while (true) {
            const params = try std.json.Stringify.valueAlloc(self.a, .{
                .cwd = opts.cwd,
                .model = sel,
                .permissionPolicy = .{ .preset = preset },
                .modelPreferences = buildPrefs(effort, cur_tier),
                .tools = if (no_tools) empty_tools else null,
                .skills = selected,
                .appendSystemPrompt = notice,
                .startup = startup,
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

    fn syncPermissions(self: *Turn, preset: []const u8) void {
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
    }

    fn syncModel(self: *Turn, s: ModelSel, effort: []const u8, tier: []const u8, startup: ?std.json.Value) !void {
        const mp = try std.json.Stringify.valueAlloc(self.a, .{
            .sessionId = self.session_id,
            .branchId = self.branch_id,
            .providerId = s.provider,
            .modelId = s.modelId,
            .modelPreferences = buildPrefs(effort, tier),
            .startup = startup,
        }, json_opts);
        defer self.a.free(mp);
        const result = try self.client.call("session.model.update", mp, 10_000);
        self.a.free(result);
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

    /// Go handleSteer: send a steering message as session.submit mode "steer".
    /// Dim confirms it later with input/consumed for the returned event id.
    fn submitSteer(self: *Turn, text: []const u8) void {
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (t.len == 0 or self.session_id.len == 0) return;
        const sub_id = core.newUuidV4();
        const Block = struct { type: []const u8, text: []const u8 };
        const p = std.json.Stringify.valueAlloc(self.a, .{
            .sessionId = self.session_id,
            .submissionId = @as([]const u8, &sub_id),
            .branchId = self.branch_id,
            .user = .{ .content = &[_]Block{.{ .type = "text", .text = t }} },
            .mode = "steer",
        }, .{}) catch return;
        defer self.a.free(p);
        const res = self.client.call("session.submit", p, 5000) catch return;
        defer self.a.free(res);
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, res, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const id = getStr(getObj(parsed.value.object, "event"), "id");
        if (id.len > 0) self.pending_steers.put(self.ar, self.dup(id), {}) catch {};
    }

    /// Submits the queued steering texts. With close set, the inbox stops
    /// accepting texts. Returns true when it submitted at least one text.
    fn flushSteers(self: *Turn, close: bool) bool {
        const box = self.steer orelse return false;
        var texts: std.ArrayList([]u8) = .empty;
        defer {
            for (texts.items) |t| box.a.free(t);
            texts.deinit(box.a);
        }
        box.drain(&texts, close);
        for (texts.items) |t| self.submitSteer(t);
        return texts.items.len > 0;
    }

    fn dropSteers(self: *Turn) void {
        const box = self.steer orelse return;
        var texts: std.ArrayList([]u8) = .empty;
        defer {
            for (texts.items) |t| box.a.free(t);
            texts.deinit(box.a);
        }
        box.drain(&texts, true);
    }

    fn emitEvent(self: *Turn, id: []const u8, title: []const u8, text: []const u8, status: []const u8) void {
        self.sink.emit(.{ .kind = .event, .id = id, .title = title, .text = text, .status = status });
    }

    /// Go runCompact: a "/compact" prompt asks Dim to compact the
    /// conversation context instead of starting a model turn.
    fn runCompact(self: *Turn) void {
        self.seq += 1;
        var id_buf: [48]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "dim-compact-{d}", .{self.seq}) catch "dim-compact";
        const Msg = struct { message: []const u8, status: []const u8 };
        const running = std.json.Stringify.valueAlloc(self.ar, Msg{ .message = "Compacting conversation context...", .status = "running" }, .{}) catch "";
        self.emitEvent(id, "compaction", running, "inProgress");
        const p = std.json.Stringify.valueAlloc(self.a, .{ .sessionId = self.session_id, .branchId = self.branch_id }, .{}) catch return self.fail("dim compaction failed");
        defer self.a.free(p);
        self.client.cancel_ctx = self.hooks.ctx;
        self.client.cancel_fn = self.hooks.cancelled;
        const res_or = self.client.call("session.context.compact", p, compact_timeout_ms);
        self.client.cancel_fn = null;
        const res = res_or catch |err| {
            if (err == error.Cancelled) {
                self.stop();
                const text = std.json.Stringify.valueAlloc(self.ar, Msg{ .message = "Compaction interrupted.", .status = "cancelled" }, .{}) catch "";
                self.emitEvent(id, "compaction", text, "failed");
                return;
            }
            const msg = if (err == error.DimRpcError and self.client.err_msg.len > 0) self.dup(self.client.err_msg) else @errorName(err);
            const text = std.json.Stringify.valueAlloc(self.ar, Msg{ .message = msg, .status = "failed" }, .{}) catch "";
            self.emitEvent(id, "compaction", text, "failed");
            return self.fail(msg);
        };
        defer self.a.free(res);
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, res, .{}) catch return self.fail("dim compaction returned invalid JSON");
        defer parsed.deinit();
        const obj = if (parsed.value == .object) parsed.value.object else null;
        const status = getStr(obj, "status");
        const reason = getStr(obj, "reason");
        var msg: []const u8 = "Context compaction completed.";
        if (std.ascii.eqlIgnoreCase(status, "skipped") and reason.len > 0)
            msg = std.fmt.allocPrint(self.ar, "Compaction skipped: {s}", .{reason}) catch msg;
        const text = std.json.Stringify.valueAlloc(self.ar, Msg{ .message = msg, .status = status }, .{}) catch "";
        self.emitEvent(id, "compaction", text, "completed");
        self.sink.emit(.{ .kind = .completed, .status = "completed" });
    }

    /// Go attachTemporaryMCP: lease Kephal's built-in MCP servers to this
    /// session with session.mcp_temporary.attach. A background thread renews
    /// the lease every 10 s; detachMcp ends it. Title and reviewer turns run
    /// without tools and get no lease.
    fn attachMcp(self: *Turn, opts: Options) void {
        if (opts.self_exe.len == 0 or opts.data_dir.len == 0 or opts.thread_id.len == 0) return;
        const role = std.mem.trim(u8, opts.role, " \t");
        if (std.ascii.eqlIgnoreCase(role, "title") or std.ascii.eqlIgnoreCase(role, "reviewer")) return;
        var grant_raw: [32]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&grant_raw) catch @memset(&grant_raw, 0x5A);
        const grant = std.fmt.bytesToHex(grant_raw, .lower);
        const binding = core.newUuidV4();
        const Env = struct { KEPHAL_WORKSPACE_TOKEN: []const u8, KEPHAL_WORKSPACE_BINDING: []const u8 };
        const Server = struct { command: []const u8, args: []const []const u8, env: Env };
        const env: Env = .{ .KEPHAL_WORKSPACE_TOKEN = &grant, .KEPHAL_WORKSPACE_BINDING = if (opts.env) |v| v.get("KEPHAL_WORKSPACE_BINDING") orelse "" else "" };
        const args_main = [_][]const u8{ "mcp", "--data-dir", opts.data_dir, "--thread-id", opts.thread_id };
        const args_browser = [_][]const u8{ "browser-mcp", "--data-dir", opts.data_dir, "--thread-id", opts.thread_id };
        const args_computer = [_][]const u8{ "computer-mcp", "--data-dir", opts.data_dir, "--thread-id", opts.thread_id };
        const params = std.json.Stringify.valueAlloc(self.a, .{
            .sessionId = self.session_id,
            .bindingId = @as([]const u8, &binding),
            .servers = .{
                .kephal = Server{ .command = opts.self_exe, .args = &args_main, .env = env },
                .kephal_browser = Server{ .command = opts.self_exe, .args = &args_browser, .env = env },
                .kephal_computer = Server{ .command = opts.self_exe, .args = &args_computer, .env = env },
            },
        }, .{}) catch return;
        defer self.a.free(params);
        if (self.client.call("session.mcp_temporary.attach", params, 15_000)) |res| {
            self.a.free(res);
        } else |err| {
            const detail = if (err == error.DimRpcError and self.client.err_msg.len > 0) self.client.err_msg else @errorName(err);
            const Warn = struct { level: []const u8, message: []const u8 };
            const message = std.fmt.allocPrint(self.ar, "Temporary MCP attach failed: {s}", .{detail}) catch "Temporary MCP attach failed";
            const text = std.json.Stringify.valueAlloc(self.ar, Warn{ .level = "warning", .message = message }, .{}) catch "";
            self.seq += 1;
            var id_buf: [48]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "dim-mcp-warn-{d}", .{self.seq}) catch "dim-mcp-warn";
            self.emitEvent(id, "mcp", text, "failed");
            return;
        }
        self.mcp_binding = self.dup(&binding);
        self.lease = .{ .client = self.client, .session_id = self.session_id, .binding = self.mcp_binding };
        self.lease_thread = std.Thread.spawn(@import("shared").worker_thread, McpLease.run, .{&self.lease}) catch null;
    }

    fn detachMcp(self: *Turn) void {
        if (self.mcp_binding.len == 0) return;
        self.lease.stop.store(true, .release);
        if (self.lease_thread) |th| th.join();
        self.lease_thread = null;
        const p = std.json.Stringify.valueAlloc(self.a, .{ .sessionId = self.session_id, .bindingId = self.mcp_binding }, .{}) catch return;
        defer self.a.free(p);
        self.client.callIgnore("session.mcp_temporary.detach", p, 3000);
        self.mcp_binding = "";
    }

    /// Go onAskUserToolCall + handleApprovalDecision for questions: show the
    /// native Ask Card (item/tool/requestUserInput) and answer Dim with
    /// session.question.respond. The card blocks until the user decides.
    fn askUser(self: *Turn, branch: []const u8, event_id: []const u8, request_id: []const u8, call: std.json.ObjectMap) void {
        const call_id = getStr(call, "id");
        var qid_buf: [512]u8 = undefined;
        const qid = std.fmt.bufPrint(&qid_buf, "{s}:{s}", .{ firstNonEmpty(event_id, request_id), call_id }) catch return;
        if (self.questions_done.contains(qid)) return;
        self.questions_done.put(self.ar, self.dup(qid), {}) catch return;
        const qs = wire.parseQuestions(self.ar, call.get("input")) orelse return;
        const ask = self.hooks.ask orelse return;
        const summary = wire.askUserSummaryAlloc(self.a, qs) catch return;
        defer self.a.free(summary);
        const raw = ask(self.hooks.ctx, self.a, "item/tool/requestUserInput", summary);
        defer if (raw) |d| self.a.free(d);
        const params = wire.questionRespondParamsAlloc(self.a, self.session_id, firstNonEmpty(branch, self.branch_id), request_id, call_id, qs, raw orelse "decline") catch return;
        defer self.a.free(params);
        self.client.callIgnore("session.question.respond", params, 5000);
    }

    /// Go restoreQuestions: after a resume, ask the questions that Dim still
    /// holds on the bound branch and on other open branches.
    fn restoreQuestions(self: *Turn) void {
        var branches: std.ArrayList([]const u8) = .empty;
        branches.append(self.ar, self.branch_id) catch return;
        const p = std.json.Stringify.valueAlloc(self.a, .{ .sessionId = self.session_id }, .{}) catch return;
        defer self.a.free(p);
        if (self.client.call("session.branches", p, 3000)) |res| {
            defer self.a.free(res);
            if (std.json.parseFromSlice(std.json.Value, self.a, res, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) for (getArr(parsed.value.object, "branches")) |b| if (b == .object) {
                    const id = getStr(b.object, "branchId");
                    if (id.len > 0 and std.mem.eql(u8, getStr(b.object, "state"), "open") and !std.mem.eql(u8, id, self.branch_id))
                        branches.append(self.ar, self.dup(id)) catch {};
                };
            } else |_| {}
        } else |_| {}
        for (branches.items) |b| self.restoreBranchQuestions(b);
    }

    fn restoreBranchQuestions(self: *Turn, branch: []const u8) void {
        var after: ?std.json.Value = null;
        var through: ?i64 = null;
        var pages: usize = 0;
        while (pages < 64) : (pages += 1) {
            const p = std.json.Stringify.valueAlloc(self.a, .{
                .sessionId = self.session_id,
                .branchId = branch,
                .through = through,
                .after = after,
            }, json_opts) catch return;
            defer self.a.free(p);
            const res = self.client.call("session.question.pending", p, 3000) catch return;
            defer self.a.free(res);
            const parsed = std.json.parseFromSlice(std.json.Value, self.a, res, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            const page = parsed.value.object;
            through = getNum(page, "through");
            for (getArr(page, "batches")) |bv| if (bv == .object) {
                for (getArr(bv.object, "calls")) |c| if (c == .object)
                    self.askUser(branch, getStr(bv.object, "eventId"), getStr(bv.object, "requestId"), c.object);
            };
            const next = page.get("next") orelse return;
            if (next == .null) return;
            const raw = std.json.Stringify.valueAlloc(self.ar, next, .{}) catch return;
            after = std.json.parseFromSliceLeaky(std.json.Value, self.ar, raw, .{}) catch return;
        }
    }

    /// Go loop + finalizeOutcome. After turn/end the loop waits up to 5 s
    /// for steering inputs that Dim has not consumed yet (Go steerTimer).
    fn loop(self: *Turn) void {
        var grace_until: i64 = 0;
        while (true) {
            if (self.ended and self.pending_steers.count() == 0 and !self.consumed) {
                // Close the inbox. A steer that raced the turn end starts a continuation.
                if (!self.flushSteers(true)) break;
                continue;
            }
            if (self.ended) {
                const now = nowMs();
                if (grace_until == 0) grace_until = now + steer_grace_ms;
                if (now >= grace_until) break;
            } else grace_until = 0;
            if (self.hooks.cancelled(self.hooks.ctx)) {
                self.stop();
                return;
            }
            _ = self.flushSteers(false);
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

/// Renews a temporary MCP lease every 10 s on a background thread (Go
/// tempMCPRenewInterval). It only writes; the turn thread drops the replies.
const McpLease = struct {
    client: ?*Client = null,
    session_id: []const u8 = "",
    binding: []const u8 = "",
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *McpLease) void {
        const client = self.client orelse return;
        var last = nowMs();
        while (!self.stop.load(.acquire)) {
            sleepMs(100);
            if (nowMs() - last < mcp_renew_ms) continue;
            last = nowMs();
            const p = std.json.Stringify.valueAlloc(client.a, .{ .sessionId = self.session_id, .bindingId = self.binding }, .{}) catch continue;
            defer client.a.free(p);
            _ = client.send("session.mcp_temporary.renew", p) catch {};
        }
    }
};

fn isCompact(input: []const u8) bool {
    const prompt = std.mem.trim(u8, input, " \t\r\n");
    return std.mem.eql(u8, prompt, "/compact") or std.mem.startsWith(u8, prompt, "/compact ");
}

/// Runs one turn on an open RPC connection. Emits session_bound, deltas, tools,
/// usage and then completed or failed. A cancelled run returns without a result.
pub fn runWithClient(a: Allocator, client: *Client, opts: Options, sink: core.TurnSink, hooks: Hooks) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var t: Turn = .{ .a = a, .ar = arena.allocator(), .client = client, .sink = sink, .hooks = hooks, .steer = opts.steer };
    // Every exit closes the inbox, so late steering becomes a follow-up run.
    // Texts still queued at a failed or cancelled exit are dropped (Go declinePendingSteers).
    defer t.dropSteers();
    t.open(opts) catch |err| {
        if (hooks.cancelled(hooks.ctx)) return;
        var buf: [512]u8 = undefined;
        if (err == error.CodexOAuthNotSignedIn) return t.fail("Codex OAuth sign-in required");
        const action: []const u8 = if (t.session_id.len > 0) "dim session.model.update" else "open dim session";
        return t.fail(std.fmt.bufPrint(&buf, "{s}: {s}", .{ action, if (err == error.DimRpcError) client.err_msg else @errorName(err) }) catch "open dim session failed");
    };
    sink.emit(.{ .kind = .session_bound, .id = t.session_id });
    if (hooks.cancelled(hooks.ctx)) return;
    if (isCompact(opts.prompt)) return t.runCompact();
    const prompt = std.mem.trim(u8, t.skill_handoff_prompt orelse opts.prompt, " \t\r\n");
    if (prompt.len == 0) return t.fail("empty user input");
    t.attachMcp(opts);
    defer t.detachMcp();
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
        var client: Client = .{ .a = a, .conn = .{ .fd = sv[0] } };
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
        var client: Client = .{ .a = a, .conn = .{ .fd = sv[0] } };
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

test {
    _ = transport;
    _ = wire;
    _ = dim_steer;
}

/// A scripted dim-app-server for the extras: ask_user, plans, compaction,
/// steering, approvals, temporary MCP leases and custom-provider binding.
const ScriptDim = struct {
    fd: std.c.fd_t,
    /// Method names in arrival order, one per line.
    log: [4096]u8 = undefined,
    log_len: usize = 0,
    create: [2048]u8 = undefined,
    create_len: usize = 0,
    update: [2048]u8 = undefined,
    update_len: usize = 0,
    reject_update: bool = false,
    mcp: [2048]u8 = undefined,
    mcp_len: usize = 0,
    answer: [1024]u8 = undefined,
    answer_len: usize = 0,
    approval: [512]u8 = undefined,
    approval_len: usize = 0,
    /// Run a steer as a new turn t2 (it arrived after t1 ended) instead of consuming it into t1.
    steer_turn: bool = false,

    const ev = "{\"jsonrpc\":\"2.0\",\"method\":\"session.event\",\"params\":{\"sessionId\":\"s1\",\"branchId\":\"b1\",\"event\":";

    fn send(self: *ScriptDim, line: []const u8) void {
        _ = std.c.write(self.fd, line.ptr, line.len);
        _ = std.c.write(self.fd, "\n", 1);
    }

    fn keep(buf: []u8, len: *usize, s: []const u8) void {
        const n = @min(s.len, buf.len);
        @memcpy(buf[0..n], s[0..n]);
        len.* = n;
    }

    fn run(self: *ScriptDim) void {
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

    fn handle(self: *ScriptDim, line: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const ar = arena.allocator();
        const v = std.json.parseFromSliceLeaky(std.json.Value, ar, line, .{}) catch return;
        if (v != .object) return;
        const id = getNum(v.object, "id") orelse return;
        const method = getStr(v.object, "method");
        const params = std.json.Stringify.valueAlloc(ar, v.object.get("params") orelse .null, .{}) catch return;
        const l = std.fmt.bufPrint(self.log[self.log_len..], "{s}\n", .{method}) catch "";
        self.log_len += l.len;
        var buf: [512]u8 = undefined;
        const ok = std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{id}) catch return;
        if (std.mem.eql(u8, method, "session.create")) {
            keep(&self.create, &self.create_len, params);
            self.send(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"s1\",\"sequence\":0}}}}", .{id}) catch return);
        } else if (std.mem.eql(u8, method, "session.attach")) {
            self.send(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"s1\",\"running\":false,\"sequence\":0,\"defaultBranch\":{{\"branchId\":\"b1\",\"sequence\":0}}}}}}", .{id}) catch return);
        } else if (std.mem.eql(u8, method, "session.model.update")) {
            keep(&self.update, &self.update_len, params);
            if (self.reject_update) {
                self.send(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"stale connection\"}}}}", .{id}) catch return);
            } else self.send(ok);
        } else if (std.mem.eql(u8, method, "session.mcp_temporary.attach")) {
            keep(&self.mcp, &self.mcp_len, params);
            self.send(ok);
        } else if (std.mem.eql(u8, method, "session.context.compact")) {
            self.send(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"status\":\"skipped\",\"reason\":\"too small\"}}}}", .{id}) catch return);
        } else if (std.mem.eql(u8, method, "session.submit")) {
            const steer = std.mem.indexOf(u8, params, "\"mode\":\"steer\"") != null;
            self.send(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"event\":{{\"id\":\"{s}\"}}}}}}", .{ id, if (steer) "in-2" else "in-1" }) catch return);
            if (steer and self.steer_turn) {
                self.send(ev ++ "{\"type\":\"input\",\"name\":\"consumed\",\"data\":{\"input_id\":\"in-2\"}}}}");
                self.send(ev ++ "{\"type\":\"turn\",\"name\":\"start\",\"data\":{\"turn_id\":\"t2\"}}}}");
                self.send(ev ++ "{\"type\":\"step\",\"name\":\"text\",\"data\":{\"turn_id\":\"t2\",\"request_id\":\"r2\",\"delta\":\" more\"}}}}");
                self.send(ev ++ "{\"type\":\"turn\",\"name\":\"end\",\"data\":{\"turn_id\":\"t2\",\"status\":\"completed\"}}}}");
                return;
            }
            if (steer) {
                // Dim consumes the steer into the running turn t1.
                self.send(ev ++ "{\"type\":\"input\",\"name\":\"consumed\",\"data\":{\"input_id\":\"in-2\"}}}}");
                self.send(ev ++ "{\"type\":\"step\",\"name\":\"text\",\"data\":{\"turn_id\":\"t1\",\"request_id\":\"r2\",\"delta\":\"Steered. \"}}}}");
                return;
            }
            self.send(ev ++ "{\"type\":\"input\",\"name\":\"consumed\",\"data\":{\"input_id\":\"in-1\"}}}}");
            self.send(ev ++ "{\"type\":\"turn\",\"name\":\"start\",\"data\":{\"turn_id\":\"t1\"}}}}");
            self.send(ev ++ "{\"type\":\"context\",\"name\":\"compaction-start\",\"data\":{\"trigger\":\"auto\",\"strategy\":\"summary\"}}}}");
            self.send(ev ++ "{\"type\":\"context\",\"name\":\"compaction\",\"data\":{\"status\":\"completed\"}}}}");
            self.send(ev ++ "{\"id\":\"e1\",\"type\":\"step\",\"name\":\"tool-call\",\"data\":{\"turn_id\":\"t1\",\"request_id\":\"r1\",\"calls\":[" ++
                "{\"id\":\"plan1\",\"name\":\"TodoWrite\",\"input\":{\"todos\":[{\"content\":\"Read\",\"status\":\"completed\"},{\"content\":\"Fix\",\"status\":\"in_progress\"}]}}," ++
                "{\"id\":\"q1\",\"name\":\"ask_user\",\"input\":{\"questions\":[{\"id\":\"pick\",\"question\":\"Which?\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}}]}}}}");
        } else if (std.mem.eql(u8, method, "session.question.respond")) {
            keep(&self.answer, &self.answer_len, params);
            self.send(ok);
            self.send("{\"jsonrpc\":\"2.0\",\"method\":\"approval.request\",\"params\":{\"sessionId\":\"s1\",\"branchId\":\"b1\",\"requestId\":\"ap1\",\"call\":{\"name\":\"bash\",\"input\":{\"cmd\":\"ls\"}},\"reason\":\"run ls\"}}");
        } else if (std.mem.eql(u8, method, "approval.respond")) {
            keep(&self.approval, &self.approval_len, params);
            self.send(ok);
            self.send(ev ++ "{\"type\":\"step\",\"name\":\"text\",\"data\":{\"turn_id\":\"t1\",\"request_id\":\"r1\",\"delta\":\"Done\"}}}}");
            self.send(ev ++ "{\"type\":\"turn\",\"name\":\"end\",\"data\":{\"turn_id\":\"t1\",\"status\":\"completed\"}}}}");
        } else {
            self.send(ok);
        }
    }
};

test "Dim Turn aggregates parent_call_id nested child tool calls into parent _steps" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const Rec = struct {
        a: Allocator,
        last_update: []u8 = &.{},
        last_end: []u8 = &.{},
        fn deinit(self: *@This()) void {
            if (self.last_update.len > 0) self.a.free(self.last_update);
            if (self.last_end.len > 0) self.a.free(self.last_end);
        }
        fn emit(ctx: *anyopaque, ev: core.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.kind == .tool_update and std.mem.eql(u8, ev.id, "p1")) {
                if (self.last_update.len > 0) self.a.free(self.last_update);
                self.last_update = self.a.dupe(u8, ev.text) catch &.{};
            } else if (ev.kind == .tool_end and std.mem.eql(u8, ev.id, "p1")) {
                if (self.last_end.len > 0) self.a.free(self.last_end);
                self.last_end = self.a.dupe(u8, ev.text) catch &.{};
            }
        }
        fn cancelled(_: *anyopaque) bool {
            return false;
        }
    };
    var rec: Rec = .{ .a = a };
    defer rec.deinit();
    var fake_client: Client = undefined;
    var turn: Turn = .{
        .a = a,
        .ar = arena.allocator(),
        .client = &fake_client,
        .sink = .{ .ctx = &rec, .emit_fn = Rec.emit },
        .hooks = .{ .ctx = &rec, .cancelled = Rec.cancelled },
        .branch_id = "b1",
        .observed = "t1",
        .active = "t1",
    };
    const events = [_][]const u8{
        "{\"type\":\"step\",\"name\":\"tool-call\",\"data\":{\"calls\":[{\"id\":\"p1\",\"name\":\"subagent\",\"input\":{\"prompt\":\"Inspect\"}}]}}",
        "{\"type\":\"step\",\"name\":\"thinking\",\"parent_call_id\":\"p1\",\"data\":{\"delta\":\"Checking code\"}}",
        "{\"type\":\"step\",\"name\":\"tool-call\",\"parent_call_id\":\"p1\",\"data\":{\"calls\":[{\"id\":\"c1\",\"name\":\"read_file\",\"input\":{\"path\":\"a.zig\"}}]}}",
        "{\"type\":\"step\",\"name\":\"tool-completed\",\"parent_call_id\":\"p1\",\"data\":{\"call_id\":\"c1\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}}",
        \\{"type":"step","name":"tool-call","parent_call_id":"p1","data":{"calls":[{"id":"c2","name":"shell"},{"id":"c3","name":"inspect"}]}}
        ,
        \\{"type":"step","name":"tool-result","parent_call_id":"p1","data":{"results":[{"call_id":"c2","result":{"content":"bad exit","effects":[{"kind":"commandRun","exitCode":1}]}},{"call_id":"c3","result":{"content":"","structuredContent":{"found":42}}}]}}
        ,
        "{\"type\":\"step\",\"name\":\"tool-completed\",\"data\":{\"call_id\":\"p1\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Subagent done\"}]}}}",
    };
    for (events) |raw| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        turn.onEvent("b1", parsed.value.object);
    }
    try std.testing.expect(std.mem.indexOf(u8, rec.last_update, "\"_stepCount\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_update, "\"name\":\"read_file\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_end, "\"_stepCount\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_update, "\"status\":\"failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_end, "bad exit") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_end, "{\\\"found\\\":42}") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_end, "Subagent done") != null);
}

const ScriptRecorder = struct {
    a: Allocator,
    kinds: std.ArrayList(core.TurnEventKind) = .empty,
    text: std.ArrayList(u8) = .empty,
    cards: std.ArrayList(u8) = .empty,
    asks: std.ArrayList(u8) = .empty,
    inbox: ?*dim_steer.Inbox = null,
    /// Steer while the question card is open, else right after the text "Done".
    steer_on_ask: bool = true,

    fn deinit(self: *ScriptRecorder) void {
        self.kinds.deinit(self.a);
        self.text.deinit(self.a);
        self.cards.deinit(self.a);
        self.asks.deinit(self.a);
    }

    fn emit(ctx: *anyopaque, e: core.TurnEvent) void {
        const self: *ScriptRecorder = @ptrCast(@alignCast(ctx));
        self.kinds.append(self.a, e.kind) catch {};
        switch (e.kind) {
            .text_delta => {
                self.text.appendSlice(self.a, e.text) catch {};
                if (!self.steer_on_ask and std.mem.eql(u8, e.text, "Done")) if (self.inbox) |box| {
                    _ = box.push("one more thing");
                };
            },
            .plan_update, .event, .failed => {
                const line = std.fmt.allocPrint(self.a, "{s}|{s}|{s}|{s}\n", .{ @tagName(e.kind), e.id, e.status, e.text }) catch return;
                defer self.a.free(line);
                self.cards.appendSlice(self.a, line) catch {};
            },
            else => {},
        }
    }

    fn cancelled(_: *anyopaque) bool {
        return false;
    }

    fn ask(ctx: *anyopaque, a: Allocator, method: []const u8, summary: []const u8) ?[]u8 {
        const self: *ScriptRecorder = @ptrCast(@alignCast(ctx));
        const line = std.fmt.allocPrint(self.a, "{s}|{s}\n", .{ method, summary }) catch return null;
        defer self.a.free(line);
        self.asks.appendSlice(self.a, line) catch {};
        if (std.mem.eql(u8, method, "item/tool/requestUserInput")) {
            // The user steers while the question card is open.
            if (self.steer_on_ask) if (self.inbox) |box| {
                _ = box.push("also check docs");
            };
            return a.dupe(u8, "answer:{\"pick\":[\"B\",\"my own\"]}") catch null;
        }
        return a.dupe(u8, "accept") catch null;
    }
};

test "dim live turn handles questions, plans, compaction, approvals, steering, MCP leases and custom models" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var sv: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed;
    var fake: ScriptDim = .{ .fd = sv[1] };
    const th = try std.Thread.spawn(.{}, ScriptDim.run, .{&fake});
    var inbox: dim_steer.Inbox = .{ .a = a };
    defer inbox.deinit();
    var rec: ScriptRecorder = .{ .a = a, .inbox = &inbox };
    defer rec.deinit();
    const settings =
        \\{"model_providers":[{"id":"gw","api":"openai-completions","base_url":"https://gw.example/v1","api_key":"k1","enabled":true,
        \\ "models":[{"id":"m1","enabled":true,"context_window":64000}]}]}
    ;
    {
        var client: Client = .{ .a = a, .conn = .{ .fd = sv[0] } };
        defer client.deinit();
        runWithClient(a, &client, .{
            .prompt = "fix it",
            .model = "gw/m1",
            .cwd = "/repo",
            .self_exe = "/opt/kephal",
            .data_dir = "/data",
            .thread_id = "th1",
            .settings_json = settings,
            .steer = &inbox,
        }, .{ .ctx = &rec, .emit_fn = ScriptRecorder.emit }, .{ .ctx = &rec, .cancelled = ScriptRecorder.cancelled, .ask = ScriptRecorder.ask });
    }
    th.join();
    _ = std.c.close(sv[1]);

    try std.testing.expectEqual(core.TurnEventKind.completed, rec.kinds.items[rec.kinds.items.len - 1]);
    try std.testing.expectEqualStrings("Steered. Done", rec.text.items);
    const cards = rec.cards.items;
    // Plan card from the TodoWrite tool input.
    try std.testing.expect(std.mem.indexOf(u8, cards, "plan_update|dim-plan|inProgress|{\"steps\":[{\"step\":\"Read\",\"status\":\"completed\"},{\"step\":\"Fix\",\"status\":\"inProgress\"}]}") != null);
    // Compaction cards for the active turn.
    try std.testing.expect(std.mem.indexOf(u8, cards, "event|dim-compact-t1|inProgress|{\"strategy\":\"summary\",\"trigger\":\"auto\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, cards, "event|dim-compact-t1|completed|") != null);
    // Ask Card and approval card methods.
    try std.testing.expect(std.mem.indexOf(u8, rec.asks.items, "item/tool/requestUserInput|{\"questions\":[{\"id\":\"pick\",\"question\":\"Which?\",\"isOther\":true,\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.asks.items, "dim/approval/bash|run ls") != null);
    try std.testing.expectEqualStrings(
        \\{"sessionId":"s1","branchId":"b1","requestId":"r1","callId":"q1","answers":[{"questionId":"pick","selected":["B"],"custom":"my own"}]}
    , fake.answer[0..fake.answer_len]);
    try std.testing.expect(std.mem.indexOf(u8, fake.approval[0..fake.approval_len], "\"decision\":\"allow\"") != null);
    // Custom provider binding: qualified model id and startup.connection.
    const create = fake.create[0..fake.create_len];
    try std.testing.expect(std.mem.indexOf(u8, create, "\"model\":{\"modelId\":\"gw/m1\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, create, "\"startup\":{\"connection\":{\"apiFormat\":\"openai-compatible\",\"baseUrl\":\"https://gw.example/v1\",\"apiKey\":\"k1\"},\"contextWindow\":64000}") != null);
    // Temporary MCP lease with the three Kephal servers, detached at the end.
    const mcp = fake.mcp[0..fake.mcp_len];
    try std.testing.expect(std.mem.indexOf(u8, mcp, "\"sessionId\":\"s1\",\"bindingId\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mcp, "\"kephal\":{\"command\":\"/opt/kephal\",\"args\":[\"mcp\",\"--data-dir\",\"/data\",\"--thread-id\",\"th1\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, mcp, "\"kephal_computer\"") != null);
    const log = fake.log[0..fake.log_len];
    try std.testing.expect(std.mem.endsWith(u8, log, "session.mcp_temporary.detach\n"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "session.submit\n"));
    // The inbox is closed after the turn: late steering becomes a follow-up run.
    try std.testing.expect(!inbox.push("late"));
}

test "dim /compact prompt compacts the session instead of starting a turn" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var sv: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed;
    var fake: ScriptDim = .{ .fd = sv[1] };
    const th = try std.Thread.spawn(.{}, ScriptDim.run, .{&fake});
    var rec: ScriptRecorder = .{ .a = a };
    defer rec.deinit();
    {
        var client: Client = .{ .a = a, .conn = .{ .fd = sv[0] } };
        defer client.deinit();
        runWithClient(a, &client, .{ .prompt = "/compact", .model = "openai/gpt-5", .cwd = "/repo", .self_exe = "/opt/kephal", .data_dir = "/d", .thread_id = "th1" }, .{ .ctx = &rec, .emit_fn = ScriptRecorder.emit }, .{ .ctx = &rec, .cancelled = ScriptRecorder.cancelled });
    }
    th.join();
    _ = std.c.close(sv[1]);
    try std.testing.expectEqual(core.TurnEventKind.completed, rec.kinds.items[rec.kinds.items.len - 1]);
    try std.testing.expect(std.mem.indexOf(u8, rec.cards.items, "event|dim-compact-1|inProgress|{\"message\":\"Compacting conversation context...\",\"status\":\"running\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.cards.items, "event|dim-compact-1|completed|{\"message\":\"Compaction skipped: too small\",\"status\":\"skipped\"}") != null);
    const log = fake.log[0..fake.log_len];
    try std.testing.expect(std.mem.indexOf(u8, log, "session.context.compact\n") != null);
    // Compaction runs without a submit and without an MCP lease.
    try std.testing.expect(std.mem.indexOf(u8, log, "session.submit") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "mcp_temporary") == null);
}

test "dim /compact keeps the attached session after skill switches change" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var sv: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed;
    var fake: ScriptDim = .{ .fd = sv[1] };
    const th = try std.Thread.spawn(.{}, ScriptDim.run, .{&fake});
    var rec: ScriptRecorder = .{ .a = a };
    defer rec.deinit();
    {
        var client: Client = .{ .a = a, .conn = .{ .fd = sv[0] } };
        defer client.deinit();
        runWithClient(a, &client, .{
            .session_id = "saved",
            .prompt = " /compact keep build results ",
            .cwd = "/repo",
            .thread_id = "th1",
            .skill_plan = .{ .restricted = true, .fingerprint = 7 },
        }, .{ .ctx = &rec, .emit_fn = ScriptRecorder.emit }, .{ .ctx = &rec, .cancelled = ScriptRecorder.cancelled });
    }
    th.join();
    _ = std.c.close(sv[1]);
    const log = fake.log[0..fake.log_len];
    try std.testing.expect(std.mem.indexOf(u8, log, "session.attach\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "session.context.compact\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "session.create") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "session.submit") == null);
}

test "dim steer that Dim runs after the turn ended continues in a new turn" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var sv: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed;
    var fake: ScriptDim = .{ .fd = sv[1], .steer_turn = true };
    const th = try std.Thread.spawn(.{}, ScriptDim.run, .{&fake});
    var inbox: dim_steer.Inbox = .{ .a = a };
    defer inbox.deinit();
    var rec: ScriptRecorder = .{ .a = a, .inbox = &inbox, .steer_on_ask = false };
    defer rec.deinit();
    {
        var client: Client = .{ .a = a, .conn = .{ .fd = sv[0] } };
        defer client.deinit();
        runWithClient(a, &client, .{ .prompt = "go", .model = "openai/gpt-5", .cwd = "/repo", .steer = &inbox }, .{ .ctx = &rec, .emit_fn = ScriptRecorder.emit }, .{ .ctx = &rec, .cancelled = ScriptRecorder.cancelled, .ask = ScriptRecorder.ask });
    }
    th.join();
    _ = std.c.close(sv[1]);
    try std.testing.expectEqualStrings("Done more", rec.text.items);
    try std.testing.expectEqual(core.TurnEventKind.completed, rec.kinds.items[rec.kinds.items.len - 1]);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, fake.log[0..fake.log_len], "session.submit\n"));
}

test "Dim shared Codex create, resume and retry use a bare model and fail closed on update failure" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    defer @import("../providers/providers.zig").stopSharedProxy();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    const settings = try std.json.Stringify.valueAlloc(a, .{ .runtimes = .{
        .codex = .{ .env = .{.{ .key = "CODEX_HOME", .value = root }} },
    } }, .{});
    defer a.free(settings);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data =
        \\{"tokens":{"access_token":"dim-test-credential","account_id":"dim-test"}}
    });
    const Case = struct { model: []const u8, session: []const u8 = "s1", reject: bool = false, ultra: bool = false };
    for ([_]Case{
        .{ .model = "openai-codex/gpt-6.3-astra", .session = "" },
        .{ .model = "kephal-codex-oauth/gpt-6.3-astra", .ultra = true },
        .{ .model = "codex/gpt-6.3-astra", .reject = true },
        .{ .model = "gpt-6.3-astra" },
    }) |case| {
        var sv: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed;
        var fake: ScriptDim = .{ .fd = sv[1], .reject_update = case.reject };
        const th = try std.Thread.spawn(.{}, ScriptDim.run, .{&fake});
        var rec: ScriptRecorder = .{ .a = a };
        defer rec.deinit();
        {
            var client: Client = .{ .a = a, .conn = .{ .fd = sv[0] } };
            defer client.deinit();
            runWithClient(a, &client, .{
                .prompt = "continue",
                .session_id = case.session,
                .model = case.model,
                .effort = if (case.ultra) "ultra" else "high",
                .shared_codex = .{ .requested_effort = if (case.ultra) "ultra" else "high" },
                .data_dir = root,
                .cwd = root,
                .settings_json = settings,
            }, .{ .ctx = &rec, .emit_fn = ScriptRecorder.emit }, .{ .ctx = &rec, .cancelled = ScriptRecorder.cancelled, .ask = ScriptRecorder.ask });
        }
        th.join();
        _ = std.c.close(sv[1]);
        const params = if (case.session.len == 0) fake.create[0..fake.create_len] else fake.update[0..fake.update_len];
        try t.expect(std.mem.indexOf(u8, params, "\"modelId\":\"gpt-6.3-astra\"") != null);
        const expected = if (case.ultra) "\"reasoningEffort\":\"max\"" else "\"reasoningEffort\":\"high\"";
        try t.expect(std.mem.indexOf(u8, params, expected) != null);
        try t.expectEqual(case.ultra, std.mem.indexOf(u8, params, "\"X-Kephal-Codex-Effort\":\"ultra\"") != null);
        try t.expect(std.mem.indexOf(u8, params, "/_kephal/codex-oauth/") != null);
        try t.expect(std.mem.indexOf(u8, params, "dim-test-credential") == null);
        try t.expectEqual(!case.reject, std.mem.indexOf(u8, fake.log[0..fake.log_len], "session.submit") != null);
        if (case.reject) {
            try t.expect(std.mem.indexOf(u8, rec.cards.items, "stale connection") != null);
        } else try t.expectEqualStrings("Done", rec.text.items);
    }
    try tmp.dir.deleteFile(t.io, "auth.json");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try t.expectError(error.CodexOAuthNotSignedIn, wire.resolveBinding(arena.allocator(), root, settings, "openai-codex/gpt-6.3-astra", "", .{}));
}
