//! Protocol-agnostic shared Runtime infrastructure (zero protocol assumptions):
//! - `WarmProcess` + `ProcessPool`: persistent child-process pool with idle eviction & kill
//! - `NdjsonReader` + `JsonRpcEnvelope`: reusable line buffer & JSON-RPC 2.0 helper
//! - `ApprovalGate`: cross-thread permission approval waiter with timeout & decision wake
//! - `TurnEvent` / `TurnSink`: unified output channel into Core Actor -> SQLite + PUSH_DELTA
//! - `ProfileMaterializer`: declarative isolated environment (Skills / Hooks / MCP, ZERO plugins)
const std = @import("std");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

pub const PermissionMode = enum {
    supervised,
    plan,
    accept_edits,
    auto,
    full_access,
};

pub const TurnRequest = struct {
    thread_id: []const u8,
    run_id: []const u8,
    prompt: []const u8,
    cwd: []const u8,
    model: []const u8 = "",
    effort: []const u8 = "",
    provider_id: []const u8 = "",
    session_id: []const u8 = "",
    permission_mode: PermissionMode = .supervised,
    proxy_base_url: []const u8 = "",
    proxy_token: []const u8 = "",
};

pub const TurnEventKind = enum {
    session_bound,
    text_delta,
    reasoning_delta,
    tool_start,
    tool_update,
    tool_end,
    approval_request,
    usage,
    completed,
    failed,
};

pub const TurnEvent = struct {
    kind: TurnEventKind,
    id: []const u8 = "",
    title: []const u8 = "",
    text: []const u8 = "",
    status: []const u8 = "",
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
};

pub const TurnSink = struct {
    ctx: *anyopaque,
    emit_fn: *const fn (ctx: *anyopaque, ev: TurnEvent) void,

    pub fn emit(self: TurnSink, ev: TurnEvent) void {
        self.emit_fn(self.ctx, ev);
    }
};

pub fn newUuidV4() [36]u8 {
    var b: [16]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().randomSecure(&b) catch @memset(&b, 0x7A);
    b[6] = (b[6] & 0x0F) | 0x40; // version 4
    b[8] = (b[8] & 0x3F) | 0x80; // variant 10
    const hex = std.fmt.bytesToHex(b, .lower);
    var out: [36]u8 = undefined;
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
    return out;
}

// ── Reusable Approval Gate ───────────────────────────────────────────────────

pub const ApprovalDecision = enum {
    pending,
    allow_once,
    allow_always,
    deny,
    timeout,
};

pub const ApprovalGate = struct {
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    pending: std.StringHashMapUnmanaged(ApprovalDecision) = .empty,

    pub fn deinit(self: *ApprovalGate, a: Allocator) void {
        var it = self.pending.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.pending.deinit(a);
    }

    pub fn register(self: *ApprovalGate, a: Allocator, id: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.pending.contains(id)) return;
        const k = try a.dupe(u8, id);
        try self.pending.put(a, k, .pending);
    }

    pub fn resolve(self: *ApprovalGate, id: []const u8, decision: ApprovalDecision) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.pending.getPtr(id)) |slot| {
            slot.* = decision;
            self.cv.broadcast(io);
            return true;
        }
        return false;
    }

    pub fn waitDecision(self: *ApprovalGate, a: Allocator, id: []const u8, timeout_ms: i64) ApprovalDecision {
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (true) {
            const cur = self.pending.get(id) orelse return .deny;
            if (cur != .pending) {
                if (self.pending.fetchRemove(id)) |kv| a.free(kv.key);
                return cur;
            }
            const now = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now >= deadline) {
                if (self.pending.fetchRemove(id)) |kv| a.free(kv.key);
                return .timeout;
            }
            self.cv.waitTimeout(io, &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(@min(deadline - now, 100)), .clock = .awake } }) catch {};
        }
    }
};

// ── Reusable Warm Process Pool (shared across Codex, Claude, Pi, ACP) ────────

pub const PooledProcess = struct {
    key: []u8,
    child: std.process.Child,
    last_used_ms: i64,
    in_use: bool = false,
};

pub const ProcessPool = struct {
    allocator: Allocator,
    max_idle: usize = 6,
    idle_ttl_ms: i64 = 180_000,
    mu: std.Io.Mutex = .init,
    entries: std.ArrayList(PooledProcess) = .empty,

    pub fn deinit(self: *ProcessPool) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.entries.items) |*e| {
            e.child.kill(io);
            self.allocator.free(e.key);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn acquire(self: *ProcessPool, key: []const u8) ?std.process.Child {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.entries.items, 0..) |e, i| {
            if (!e.in_use and std.mem.eql(u8, e.key, key)) {
                const removed = self.entries.orderedRemove(i);
                self.allocator.free(removed.key);
                return removed.child;
            }
        }
        return null;
    }

    pub fn release(self: *ProcessPool, key: []const u8, child: std.process.Child) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.evictExpiredLocked(io, now);
        if (self.entries.items.len >= self.max_idle) {
            var c = child;
            c.kill(io);
            return;
        }
        const k = self.allocator.dupe(u8, key) catch {
            var c = child;
            c.kill(io);
            return;
        };
        self.entries.append(self.allocator, .{
            .key = k,
            .child = child,
            .last_used_ms = now,
        }) catch {
            self.allocator.free(k);
            var c = child;
            c.kill(io);
        };
    }

    fn evictExpiredLocked(self: *ProcessPool, io: std.Io, now: i64) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (now - self.entries.items[i].last_used_ms > self.idle_ttl_ms) {
                var e = self.entries.orderedRemove(i);
                e.child.kill(io);
                self.allocator.free(e.key);
            } else {
                i += 1;
            }
        }
    }
};

/// Reusable LF-delimited NDJSON line scanner for stdout pipes.
pub const NdjsonScanner = struct {
    buf: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *NdjsonScanner, a: Allocator) void {
        self.buf.deinit(a);
    }

    pub fn feed(self: *NdjsonScanner, a: Allocator, chunk: []const u8, ctx: *anyopaque, on_line: *const fn (ctx: *anyopaque, line: []const u8) void) !void {
        var start: usize = 0;
        for (chunk, 0..) |c, i| {
            if (c == '\n') {
                if (self.buf.items.len == 0) {
                    const line = std.mem.trim(u8, chunk[start..i], " \r\t");
                    if (line.len > 0) on_line(ctx, line);
                } else {
                    try self.buf.appendSlice(a, chunk[start..i]);
                    const line = std.mem.trim(u8, self.buf.items, " \r\t");
                    if (line.len > 0) on_line(ctx, line);
                    self.buf.clearRetainingCapacity();
                }
                start = i + 1;
            }
        }
        if (start < chunk.len) try self.buf.appendSlice(a, chunk[start..]);
    }
};

/// Declarative Runtime Profile Materializer (Skills / Hooks / MCP / Env; ZERO plugins).
pub const MaterializedEnv = struct {
    env: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn deinit(self: *MaterializedEnv, a: Allocator) void {
        var it = self.env.iterator();
        while (it.next()) |kv| {
            a.free(kv.key_ptr.*);
            a.free(kv.value_ptr.*);
        }
        self.env.deinit(a);
    }

    pub fn put(self: *MaterializedEnv, a: Allocator, k: []const u8, v: []const u8) !void {
        if (self.env.fetchRemove(k)) |old| {
            a.free(old.key);
            a.free(old.value);
        }
        const kc = try a.dupe(u8, k);
        errdefer a.free(kc);
        const vc = try a.dupe(u8, v);
        try self.env.put(a, kc, vc);
    }
};

pub fn materializeProfileEnv(a: Allocator, runtime_id: []const u8, data_dir: []const u8, thread_id: []const u8, session_token: []const u8, proxy_url: []const u8, proxy_token: []const u8) !MaterializedEnv {
    var out: MaterializedEnv = .{};
    errdefer out.deinit(a);
    try out.put(a, "KEPHAL_DATA_DIR", data_dir);
    try out.put(a, "KEPHAL_RUNTIME", runtime_id);
    if (thread_id.len > 0) try out.put(a, "KEPHAL_THREAD_ID", thread_id);
    if (session_token.len > 0) try out.put(a, "KEPHAL_WORKSPACE_TOKEN", session_token);
    if (proxy_url.len > 0) {
        try out.put(a, "KEPHAL_PROXY_URL", proxy_url);
        try out.put(a, "KEPHAL_PROXY_TOKEN", proxy_token);
    }
    return out;
}

test "runtime core: UUIDv4, ApprovalGate, NdjsonScanner, and ProfileMaterializer" {
    const a = std.testing.allocator;
    const u = newUuidV4();
    try std.testing.expectEqual(@as(u8, '-'), u[8]);
    try std.testing.expectEqual(@as(u8, '4'), u[14]);

    var gate: ApprovalGate = .{};
    defer gate.deinit(a);
    try gate.register(a, "apr-1");
    try std.testing.expect(gate.resolve("apr-1", .allow_once));
    try std.testing.expectEqual(ApprovalDecision.allow_once, gate.waitDecision(a, "apr-1", 100));

    const Counter = struct { n: usize = 0 };
    var c: Counter = .{};
    const cb = struct {
        fn onLine(ctx: *anyopaque, _: []const u8) void {
            const p: *Counter = @ptrCast(@alignCast(ctx));
            p.n += 1;
        }
    }.onLine;
    var sc: NdjsonScanner = .{};
    defer sc.deinit(a);
    try sc.feed(a, "{\"a\":1}\n{\"b\":", &c, cb);
    try sc.feed(a, "2}\n", &c, cb);
    try std.testing.expectEqual(@as(usize, 2), c.n);

    var env = try materializeProfileEnv(a, "codex", "/tmp/d", "t1", "tok", "http://127.0.0.1:9999", "pt");
    defer env.deinit(a);
    try std.testing.expectEqualStrings("codex", env.env.get("KEPHAL_RUNTIME").?);
}
