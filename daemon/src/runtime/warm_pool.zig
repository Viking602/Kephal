//! Persistent warm app-server / RPC process pool + executable resolution cache
//! for all live agent runtimes (Codex, AGY, OpenCode, Claude Code, Pi).
//!
//! Keeping healthy agent processes warm between turns eliminates per-turn cold
//! startup (Node/Bun/Go/Rust process boot, JSON-RPC initialize, MCP bridge
//! handshakes, AGY's ~2.7s `session/new`, and OpenCode's ~3.8s server init).
//!
//! Ownership model:
//!   - `acquire(key)` pops a matching warm entry from the pool and transfers
//!     exclusive ownership to the active turn.
//!   - On clean turn completion, `release(entry)` parks it back in the pool.
//!   - On error, cancel, or EOF, `destroy(entry)` kills the process cleanly.
//!   - `shutdownAll()` kills all parked processes when the daemon exits.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// Preserve legacy keys byte-for-byte. A binding change, including A→B→A,
/// cannot borrow a process holding an earlier cwd or MCP authorization.
pub fn bindKey(a: Allocator, raw: []u8, token: []const u8) ![]u8 {
    if (token.len == 0) return raw;
    defer a.free(raw);
    return std.mem.concat(a, u8, &.{ raw, "\x00workspace=", token });
}

pub const max_idle_ms: i64 = 5 * 60 * 1000; // 5 minutes
// Claude's process and MCP bridges belong to a single thread. Keep them for
// quick follow-ups, then resume the saved session on demand.
pub const claude_resume_idle_ms: i64 = 30 * 1000;
pub const max_pooled_entries: usize = 8;

/// Shared interactive Ask / Approval hub for all live runtime drivers
/// (Codex `item/tool/requestUserInput`, Claude `AskUserQuestion`, OpenCode `question.asked`,
/// Pi `extension_ui_request`, AGY `session/request_permission`, and non-full-access approvals).
pub var runtime_asks: @import("../subagent/subagent.zig").AskHub = .{};

/// Background bounded stderr drainer owned by a warm process across turns.
/// Keeps the stderr pipe drained even while the process is parked idle in the
/// pool so a chatty CLI never stalls on a full OS pipe buffer.
pub const PooledStderr = struct {
    a: Allocator,
    io: std.Io,
    file: std.Io.File,
    mu: std.Io.Mutex = .init,
    buf: std.ArrayList(u8) = .empty,
    thread: ?std.Thread = null,

    const max_bytes: usize = 16 << 10;

    pub fn create(a: Allocator, io: std.Io, file: std.Io.File) !*PooledStderr {
        const self = try a.create(PooledStderr);
        self.* = .{ .a = a, .io = io, .file = file };
        self.thread = std.Thread.spawn(@import("shared").worker_thread, drainLoop, .{self}) catch null;
        return self;
    }

    fn drainLoop(self: *PooledStderr) void {
        var tmp: [2048]u8 = undefined;
        while (true) {
            const n = self.file.readStreaming(self.io, &.{&tmp}) catch break;
            if (n == 0) break;
            self.mu.lockUncancelable(self.io);
            if (self.buf.items.len < max_bytes) {
                const take = @min(n, max_bytes - self.buf.items.len);
                self.buf.appendSlice(self.a, tmp[0..take]) catch {};
            }
            self.mu.unlock(self.io);
        }
    }

    pub fn clear(self: *PooledStderr) void {
        self.mu.lockUncancelable(self.io);
        self.buf.clearRetainingCapacity();
        self.mu.unlock(self.io);
    }

    pub fn copySummaryAlloc(self: *PooledStderr, out_a: Allocator) []u8 {
        self.mu.lockUncancelable(self.io);
        const snap = out_a.dupe(u8, self.buf.items) catch {
            self.mu.unlock(self.io);
            return &.{};
        };
        self.mu.unlock(self.io);
        if (snap.len == 0) return snap;
        if (@import("command_output.zig").decodeIfNeeded(out_a, snap) catch null) |utf8| {
            out_a.free(snap);
            const trimmed = std.mem.trim(u8, utf8, " \t\r\n");
            const res = clipUtf8(trimmed, 600);
            const dup = out_a.dupe(u8, res) catch {
                out_a.free(utf8);
                return &.{};
            };
            out_a.free(utf8);
            return dup;
        }
        const trimmed = std.mem.trim(u8, snap, " \t\r\n");
        const res = clipUtf8(trimmed, 600);
        const dup = out_a.dupe(u8, res) catch {
            out_a.free(snap);
            return &.{};
        };
        out_a.free(snap);
        return dup;
    }

    pub fn destroy(self: *PooledStderr) void {
        // Caller must have killed the child process first so EOF breaks drainLoop.
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        self.file.close(self.io);
        self.buf.deinit(self.a);
        const alloc = self.a;
        alloc.destroy(self);
    }
};

fn clipUtf8(s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    var end = max_len;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.trim(u8, s[0..end], " \t\r\n");
}

pub const WarmEntry = struct {
    key: []u8,
    child: std.process.Child,
    stderr: ?*PooledStderr = null,
    /// OpenCode HTTP port (0 for stdio-based runtimes).
    port: u16 = 0,
    opencode_basic: [56]u8 = undefined,
    /// Active native session/thread id already loaded in this process.
    session_id: []u8 = &.{},
    /// Effective per-thread skill rules installed at process startup.
    skills_fp: u64 = 0,
    /// For OpenCode: which thread_id's Kephal MCP bridges were already POSTed.
    mcp_thread_id: []u8 = &.{},
    /// For AGY: already-configured model / effort / thought_level configId.
    active_model: []u8 = &.{},
    active_effort: []u8 = &.{},
    effort_config_id: []u8 = &.{},
    /// Monotonic JSON-RPC id counter so reused processes never collide on ids.
    next_rpc_id: i64 = 100,
    last_used_ms: i64 = 0,
    idle_ms: i64 = max_idle_ms,

    fn expiresAt(self: *const WarmEntry) i64 {
        return self.last_used_ms + self.idle_ms;
    }

    pub fn setStr(field: *[]u8, val: []const u8) void {
        const a = std.heap.page_allocator;
        if (field.len > 0) a.free(field.*);
        field.* = if (val.len > 0) (a.dupe(u8, val) catch &.{}) else &.{};
    }

    pub fn killAndDestroy(self: *WarmEntry) void {
        const a = std.heap.page_allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        if (self.child.stdin) |*in_f| {
            in_f.close(io);
            self.child.stdin = null;
        }
        self.child.kill(io);
        if (self.stderr) |se| {
            se.destroy();
            self.stderr = null;
        }
        if (self.key.len > 0) a.free(self.key);
        if (self.session_id.len > 0) a.free(self.session_id);
        if (self.mcp_thread_id.len > 0) a.free(self.mcp_thread_id);
        if (self.active_model.len > 0) a.free(self.active_model);
        if (self.active_effort.len > 0) a.free(self.active_effort);
        if (self.effort_config_id.len > 0) a.free(self.effort_config_id);
        a.destroy(self);
    }
};

var pool_mu: std.Io.Mutex = .init;
var pool_entries: std.ArrayList(*WarmEntry) = .empty;
var pool_changed: std.Io.Condition = .init;

fn nextToExpire(entries: []const *WarmEntry) ?usize {
    if (entries.len == 0) return null;
    var first: usize = 0;
    for (entries, 0..) |entry, i| {
        if (entry.expiresAt() < entries[first].expiresAt()) first = i;
    }
    return first;
}

/// One sleeper for the daemon, with no periodic wakeups when the pool is empty.
/// Only parked entries are visible here. Acquire and expiry transfer ownership
/// under the same mutex, and closing pipes never holds up a new turn.
pub const IdleReaper = struct {
    stopping: bool = false,
    thread: std.Thread = undefined,

    pub fn start(self: *IdleReaper) !void {
        self.thread = try std.Thread.spawn(@import("shared").worker_thread, run, .{self});
    }

    pub fn stop(self: *IdleReaper) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        pool_mu.lockUncancelable(io);
        self.stopping = true;
        pool_changed.signal(io);
        pool_mu.unlock(io);
        self.thread.join();
    }

    fn run(self: *IdleReaper) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        while (!self.stopping) {
            const index = nextToExpire(pool_entries.items) orelse {
                pool_changed.waitUncancelable(io, &pool_mu);
                continue;
            };
            const remaining = pool_entries.items[index].expiresAt() - nowMs();
            if (remaining > 0) {
                pool_changed.waitTimeout(io, &pool_mu, .{
                    .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake },
                }) catch {};
                continue;
            }
            const entry = pool_entries.swapRemove(index);
            pool_mu.unlock(io);
            entry.killAndDestroy();
            pool_mu.lockUncancelable(io);
        }
    }
};

const nowMs = @import("shared").time.awakeMs;

/// Allocate a new WarmEntry on the global allocator (safe to outlive per-turn arenas).
pub fn createEntry(key: []const u8, child: std.process.Child, stderr_file: ?std.Io.File) !*WarmEntry {
    const a = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const entry = try a.create(WarmEntry);
    errdefer a.destroy(entry);
    const key_dup = try a.dupe(u8, key);
    errdefer a.free(key_dup);
    const se = if (stderr_file) |sf| try PooledStderr.create(a, io, sf) else null;
    entry.* = .{
        .key = key_dup,
        .child = child,
        .stderr = se,
        .last_used_ms = nowMs(),
    };
    return entry;
}

pub fn acquireForSkills(key: []const u8, fingerprint: u64) ?*WarmEntry {
    const entry = acquire(key) orelse return null;
    if (entry.skills_fp == fingerprint) return entry;
    // Restart only this parked process. The provider session is resumed using
    // its existing ID. An in-flight turn keeps its process until it finishes.
    entry.killAndDestroy();
    return null;
}

pub fn createForSkills(key: []const u8, child: std.process.Child, stderr_file: ?std.Io.File, fingerprint: u64) !*WarmEntry {
    const entry = try createEntry(key, child, stderr_file);
    entry.skills_fp = fingerprint;
    return entry;
}

/// Pop a live warm entry matching `key`, evicting any stale entries along the way.
pub fn acquire(key: []const u8) ?*WarmEntry {
    const io = std.Io.Threaded.global_single_threaded.io();
    const now = nowMs();
    var stale: [max_pooled_entries + 4]*WarmEntry = undefined;
    var stale_n: usize = 0;
    var found: ?*WarmEntry = null;

    pool_mu.lockUncancelable(io);
    var i: usize = 0;
    while (i < pool_entries.items.len) {
        const e = pool_entries.items[i];
        if (now >= e.expiresAt()) {
            _ = pool_entries.swapRemove(i);
            if (stale_n < stale.len) {
                stale[stale_n] = e;
                stale_n += 1;
            }
            continue;
        }
        if (found == null and std.mem.eql(u8, e.key, key)) {
            found = pool_entries.swapRemove(i);
            continue;
        }
        i += 1;
    }
    pool_mu.unlock(io);

    for (stale[0..stale_n]) |e| e.killAndDestroy();
    if (found) |e| {
        if (e.stderr) |se| se.clear();
        e.last_used_ms = now;
    }
    return found;
}

/// Return a healthy warm entry to the pool for reuse on the next turn.
pub fn release(entry: *WarmEntry) void {
    const a = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    entry.last_used_ms = nowMs();

    var evicted: [max_pooled_entries + 4]*WarmEntry = undefined;
    var evicted_n: usize = 0;

    pool_mu.lockUncancelable(io);
    // Replace any duplicate key already parked.
    var i: usize = 0;
    while (i < pool_entries.items.len) {
        const cur = pool_entries.items[i];
        if (std.mem.eql(u8, cur.key, entry.key) or entry.last_used_ms >= cur.expiresAt()) {
            _ = pool_entries.swapRemove(i);
            if (evicted_n < evicted.len) {
                evicted[evicted_n] = cur;
                evicted_n += 1;
            }
            continue;
        }
        i += 1;
    }
    // Enforce LRU cap.
    while (pool_entries.items.len >= max_pooled_entries) {
        var oldest_idx: usize = 0;
        for (pool_entries.items, 0..) |cur, idx| {
            if (cur.last_used_ms < pool_entries.items[oldest_idx].last_used_ms) oldest_idx = idx;
        }
        const victim = pool_entries.swapRemove(oldest_idx);
        if (evicted_n < evicted.len) {
            evicted[evicted_n] = victim;
            evicted_n += 1;
        }
    }
    pool_entries.append(a, entry) catch {
        pool_mu.unlock(io);
        entry.killAndDestroy();
        for (evicted[0..evicted_n]) |e| e.killAndDestroy();
        return;
    };
    pool_changed.signal(io);
    pool_mu.unlock(io);

    for (evicted[0..evicted_n]) |e| e.killAndDestroy();
}

/// Kill the parked processes of one thread: an entry that holds session_id, or whose
/// key has thread_id as a NUL-separated part. Used when a native session is evicted.
pub fn evictThread(thread_id: []const u8, session_id: []const u8) void {
    _ = evictRuntimeThread("", thread_id, session_id);
}

/// Kill parked processes belonging to `runtime` (or any runtime when `runtime` is empty)
/// that match either `session_id` or a NUL-separated `thread_id` segment in their pool key.
/// Returns the number of evicted warm entries.
pub fn evictRuntimeThread(runtime: []const u8, thread_id: []const u8, session_id: []const u8) usize {
    const batch = detachRuntimeThread(runtime, thread_id, session_id);
    batch.destroy();
    return batch.len;
}

pub const Detached = struct {
    entries: [max_pooled_entries + 4]*WarmEntry = undefined,
    len: usize = 0,

    pub fn destroy(self: *const Detached) void {
        for (self.entries[0..self.len]) |e| e.killAndDestroy();
    }
};

/// Remove parked processes atomically with the session unbind. The caller
/// can then release actor_mu before killing children and joining stderr.
pub fn detachRuntimeThread(runtime: []const u8, thread_id: []const u8, session_id: []const u8) Detached {
    const io = std.Io.Threaded.global_single_threaded.io();
    var batch: Detached = .{};
    pool_mu.lockUncancelable(io);
    var i: usize = 0;
    while (i < pool_entries.items.len) {
        const e = pool_entries.items[i];
        const by_runtime = runtime.len == 0 or
            (e.key.len > runtime.len and std.mem.startsWith(u8, e.key, runtime) and e.key[runtime.len] == 0);
        const by_sid = session_id.len > 0 and std.mem.eql(u8, e.session_id, session_id);
        var by_key = false;
        if (thread_id.len > 0) {
            var it = std.mem.splitScalar(u8, e.key, 0);
            while (it.next()) |part| if (std.mem.eql(u8, part, thread_id)) {
                by_key = true;
                break;
            };
        }
        if (by_runtime and (by_sid or by_key) and batch.len < batch.entries.len) {
            batch.entries[batch.len] = pool_entries.swapRemove(i);
            batch.len += 1;
            continue;
        }
        i += 1;
    }
    pool_mu.unlock(io);
    return batch;
}

/// Kill all parked warm processes belonging to `runtime` (e.g. after login/logout
/// or account switch so pooled servers never retain stale credentials).
pub fn evictRuntime(runtime: []const u8) usize {
    if (runtime.len == 0) return 0;
    const io = std.Io.Threaded.global_single_threaded.io();
    var doomed: [max_pooled_entries + 4]*WarmEntry = undefined;
    var n: usize = 0;
    pool_mu.lockUncancelable(io);
    var i: usize = 0;
    while (i < pool_entries.items.len) {
        const e = pool_entries.items[i];
        const by_runtime = e.key.len > runtime.len and std.mem.startsWith(u8, e.key, runtime) and e.key[runtime.len] == 0;
        if (by_runtime and n < doomed.len) {
            doomed[n] = pool_entries.swapRemove(i);
            n += 1;
            continue;
        }
        i += 1;
    }
    pool_mu.unlock(io);
    for (doomed[0..n]) |e| e.killAndDestroy();
    return n;
}

/// Kill and destroy all parked warm processes (called on daemon shutdown).
pub fn shutdownAll() void {
    const a = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    pool_mu.lockUncancelable(io);
    const items = pool_entries.toOwnedSlice(a) catch &[_]*WarmEntry{};
    pool_mu.unlock(io);
    for (items) |e| e.killAndDestroy();
    if (items.len > 0) a.free(items);
}

test "warm pool uses the earliest deadline, even for a newer resumable thread" {
    var older: WarmEntry = .{ .key = &.{}, .child = undefined, .last_used_ms = 1_000 };
    var recent: WarmEntry = .{ .key = &.{}, .child = undefined, .last_used_ms = 2_000, .idle_ms = claude_resume_idle_ms };
    try std.testing.expectEqual(@as(?usize, null), nextToExpire(&.{}));
    try std.testing.expectEqual(@as(?usize, 1), nextToExpire(&.{ &older, &recent }));
    try std.testing.expectEqual(@as(i64, 32_000), recent.expiresAt());
    try std.testing.expectEqual(@as(i64, 301_000), older.expiresAt());
    recent.last_used_ms = 300_000;
    try std.testing.expectEqual(@as(?usize, 0), nextToExpire(&.{ &older, &recent }));
}

test "idle reaper expires a parked process without more requests and leaves a checked out one alone" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const exited: std.process.Child = .{
        .id = null,
        .thread_handle = undefined,
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
    defer shutdownAll();
    var reaper: IdleReaper = .{};
    try reaper.start();
    defer reaper.stop();
    const kept = try createEntry("keep", exited, null);
    release(kept);
    const active = acquire("keep") orelse return error.ExpectedWarmEntry;
    defer active.killAndDestroy();
    active.idle_ms = 1;

    const short = try createEntry("short", exited, null);
    short.idle_ms = 20;
    release(short);
    // Do not use acquire() to check expiry: it also removes stale entries.
    const deadline = nowMs() + 2_000;
    while (true) {
        pool_mu.lockUncancelable(io);
        const empty = pool_entries.items.len == 0;
        pool_mu.unlock(io);
        if (empty) break;
        if (nowMs() >= deadline) return error.IdleReaperTimeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqualStrings("keep", active.key);
}

test "evictRuntimeThread removes matching runtime warm entries by thread or session without disturbing others" {
    const exited: std.process.Child = .{
        .id = null,
        .thread_handle = undefined,
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
    defer shutdownAll();

    const codex_by_thr = try createEntry("codex\x00/bin/codex\x00/ws\x00thr-44\x00full-access", exited, null);
    WarmEntry.setStr(&codex_by_thr.session_id, "codex-sid-old");
    release(codex_by_thr);

    const codex_by_sid = try createEntry("codex\x00/bin/codex\x00/ws\x00thr-other\x00full-access", exited, null);
    WarmEntry.setStr(&codex_by_sid.session_id, "codex-sid-44");
    release(codex_by_sid);

    const claude_same_thr = try createEntry("claude\x00/bin/claude\x00/ws\x00thr-44", exited, null);
    WarmEntry.setStr(&claude_same_thr.session_id, "claude-sid-44");
    release(claude_same_thr);

    try std.testing.expectEqual(@as(usize, 2), evictRuntimeThread("codex", "thr-44", "codex-sid-44"));
    try std.testing.expect(acquire("codex\x00/bin/codex\x00/ws\x00thr-44\x00full-access") == null);
    try std.testing.expect(acquire("codex\x00/bin/codex\x00/ws\x00thr-other\x00full-access") == null);

    const kept_claude = acquire("claude\x00/bin/claude\x00/ws\x00thr-44") orelse return error.ExpectedWarmEntry;
    kept_claude.killAndDestroy();
}

/// Apply universal fast-startup environment flags to suppress non-essential
/// auto-update / telemetry / LSP-download checks during agent cold start.
pub fn applyFastStartupEnv(env: *std.process.Environ.Map) void {
    const pairs = [_][2][]const u8{
        .{ "DISABLE_AUTOUPDATER", "1" },
        .{ "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1" },
        .{ "DO_NOT_TRACK", "1" },
        .{ "PI_SKIP_VERSION_CHECK", "1" },
        .{ "AGY_CLI_DISABLE_AUTO_UPDATE", "true" },
        .{ "OPENCODE_DISABLE_AUTOUPDATE", "true" },
        .{ "OPENCODE_DISABLE_LSP_DOWNLOAD", "true" },
        .{ "OPENCODE_DISABLE_DEFAULT_PLUGINS", "true" },
    };
    for (pairs) |kv| {
        if (env.get(kv[0]) == null) env.put(kv[0], kv[1]) catch {};
    }
}

/// On Windows, bypass `pi.CMD` (`cmd.exe /c` shell overhead) when a sibling
/// `pi-launcher.js` exists and `node.exe` is available, launching `node.exe` directly.
pub const DirectLaunch = struct {
    exe: []u8,
    prefix_arg: ?[]u8 = null,

    pub fn deinit(self: DirectLaunch, a: Allocator) void {
        a.free(self.exe);
        if (self.prefix_arg) |p| a.free(p);
    }
};

pub fn resolvePiDirectLaunchAlloc(a: Allocator, io: std.Io, exe: []const u8, env: *const std.process.Environ.Map) !DirectLaunch {
    if (builtin.os.tag == .windows) {
        const lower_cmd = exe.len > 4 and std.ascii.eqlIgnoreCase(exe[exe.len - 4 ..], ".cmd");
        if (lower_cmd) {
            if (std.fs.path.dirname(exe)) |dir| {
                const launcher = try std.fs.path.join(a, &.{ dir, "pi-launcher.js" });
                errdefer a.free(launcher);
                if (std.Io.Dir.cwd().statFile(io, launcher, .{})) |_| {
                    if (findNodeExeAlloc(a, io, env)) |node_exe| {
                        return .{ .exe = node_exe, .prefix_arg = launcher };
                    }
                } else |_| {}
                a.free(launcher);
            }
        }
    }
    return .{ .exe = try a.dupe(u8, exe), .prefix_arg = null };
}

fn findNodeExeAlloc(a: Allocator, io: std.Io, env: *const std.process.Environ.Map) ?[]u8 {
    const path_val = env.get("PATH") orelse env.get("Path") orelse return null;
    var it = std.mem.splitScalar(u8, path_val, ';');
    while (it.next()) |dir_raw| {
        const dir = std.mem.trim(u8, dir_raw, " \t\"");
        if (dir.len == 0) continue;
        const cand = std.fs.path.join(a, &.{ dir, "node.exe" }) catch continue;
        if (std.Io.Dir.cwd().statFile(io, cand, .{})) |_| {
            return cand;
        } else |_| {
            a.free(cand);
        }
    }
    return null;
}

// ── In-memory runtime executable path cache ─────────────────────────────────

const ExeCacheSlot = struct {
    rt_buf: [24]u8 = undefined,
    rt_len: usize = 0,
    path_buf: [512]u8 = undefined,
    path_len: usize = 0,
    probe_hash: u64 = 0,
    valid: bool = false,
};

var exe_cache_mu: std.Io.Mutex = .init;
var exe_cache_slots: [8]ExeCacheSlot = @splat(.{});

pub fn getCachedExeAlloc(a: Allocator, probe_json: []const u8, runtime_id: []const u8) ?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const h = std.hash.Wyhash.hash(0, probe_json);
    exe_cache_mu.lockUncancelable(io);
    defer exe_cache_mu.unlock(io);
    for (&exe_cache_slots) |*s| {
        if (s.valid and s.probe_hash == h and std.mem.eql(u8, s.rt_buf[0..s.rt_len], runtime_id)) {
            return a.dupe(u8, s.path_buf[0..s.path_len]) catch null;
        }
    }
    return null;
}

pub fn putCachedExe(probe_json: []const u8, runtime_id: []const u8, path: []const u8) void {
    if (runtime_id.len == 0 or runtime_id.len > 24 or path.len == 0 or path.len > 512) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const h = std.hash.Wyhash.hash(0, probe_json);
    exe_cache_mu.lockUncancelable(io);
    defer exe_cache_mu.unlock(io);
    for (&exe_cache_slots) |*s| {
        if (s.valid and std.mem.eql(u8, s.rt_buf[0..s.rt_len], runtime_id)) {
            @memcpy(s.path_buf[0..path.len], path);
            s.path_len = path.len;
            s.probe_hash = h;
            return;
        }
    }
    for (&exe_cache_slots) |*s| {
        if (!s.valid) {
            @memcpy(s.rt_buf[0..runtime_id.len], runtime_id);
            s.rt_len = runtime_id.len;
            @memcpy(s.path_buf[0..path.len], path);
            s.path_len = path.len;
            s.probe_hash = h;
            s.valid = true;
            return;
        }
    }
}

// ── Per-thread one-time interactive ask_user & computer_use guidance tracking ─

var ask_hint_mu: std.Io.Mutex = .init;
var ask_hint_ring: [512]u64 = @splat(0);
var ask_hint_cursor: usize = 0;

var cua_hint_mu: std.Io.Mutex = .init;
var cua_hint_ring: [512]u64 = @splat(0);
var cua_hint_cursor: usize = 0;

var subagent_hint_mu: std.Io.Mutex = .init;
var subagent_hint_ring: [512]u64 = @splat(0);
var subagent_hint_cursor: usize = 0;

/// Returns true if the one-time interactive ask guidance has already been sent
/// for `(thread_id, runtime)` in this daemon process; otherwise records it and
/// returns false (matching Go `hostAskState.markHintSent`).
pub fn markAskHintSent(thread_id: []const u8, runtime: []const u8) bool {
    if (thread_id.len == 0 or runtime.len == 0) return true;
    var h = std.hash.Wyhash.init(0x6a73_6b5f_6869_6e74);
    h.update(thread_id);
    h.update(":");
    h.update(runtime);
    const sig = h.final() | 1; // never 0
    const io = std.Io.Threaded.global_single_threaded.io();
    ask_hint_mu.lockUncancelable(io);
    defer ask_hint_mu.unlock(io);
    for (ask_hint_ring) |slot| {
        if (slot == sig) return true;
    }
    ask_hint_ring[ask_hint_cursor] = sig;
    ask_hint_cursor = (ask_hint_cursor + 1) % ask_hint_ring.len;
    return false;
}

/// Returns true if the one-time Computer Use readiness guidance has already been
/// sent for `(thread_id, runtime)` in this daemon process; otherwise records it
/// and returns false.
pub fn markComputerUseHintSent(thread_id: []const u8, runtime: []const u8) bool {
    if (thread_id.len == 0 or runtime.len == 0) return true;
    var h = std.hash.Wyhash.init(0x6375_615f_6869_6e74);
    h.update(thread_id);
    h.update(":");
    h.update(runtime);
    const sig = h.final() | 1; // never 0
    const io = std.Io.Threaded.global_single_threaded.io();
    cua_hint_mu.lockUncancelable(io);
    defer cua_hint_mu.unlock(io);
    for (cua_hint_ring) |slot| {
        if (slot == sig) return true;
    }
    cua_hint_ring[cua_hint_cursor] = sig;
    cua_hint_cursor = (cua_hint_cursor + 1) % cua_hint_ring.len;
    return false;
}

/// Clear recorded one-time Computer Use hints when the user toggles Computer Use
/// on in Settings so existing threads immediately learn that `kephal_computer` is ready.
pub fn resetComputerUseHints() void {
    const io = std.Io.Threaded.global_single_threaded.io();
    cua_hint_mu.lockUncancelable(io);
    defer cua_hint_mu.unlock(io);
    cua_hint_ring = @splat(0);
    cua_hint_cursor = 0;
}

/// Returns true if the one-time subagent lifecycle (proactive close after completion)
/// guidance has already been sent for `(thread_id, runtime)` in this daemon process.
pub fn markSubagentLifecycleHintSent(thread_id: []const u8, runtime: []const u8) bool {
    if (thread_id.len == 0 or runtime.len == 0) return true;
    var h = std.hash.Wyhash.init(0x7375_6261_6765_6e74);
    h.update(thread_id);
    h.update(":");
    h.update(runtime);
    const sig = h.final() | 1; // never 0
    const io = std.Io.Threaded.global_single_threaded.io();
    subagent_hint_mu.lockUncancelable(io);
    defer subagent_hint_mu.unlock(io);
    for (subagent_hint_ring) |slot| {
        if (slot == sig) return true;
    }
    subagent_hint_ring[subagent_hint_cursor] = sig;
    subagent_hint_cursor = (subagent_hint_cursor + 1) % subagent_hint_ring.len;
    return false;
}

test "exe cache round-trip and probe hash invalidation" {
    const a = std.testing.allocator;
    putCachedExe("{\"codex\":{\"Path\":\"/a/codex\"}}", "codex", "/a/codex");
    const hit = getCachedExeAlloc(a, "{\"codex\":{\"Path\":\"/a/codex\"}}", "codex").?;
    defer a.free(hit);
    try std.testing.expectEqualStrings("/a/codex", hit);
    try std.testing.expect(getCachedExeAlloc(a, "{\"codex\":{\"Path\":\"/b/codex\"}}", "codex") == null);
}
