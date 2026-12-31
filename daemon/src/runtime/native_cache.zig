//! Native session cache GC and the resume path after an eviction.
//! Port of Go runNativeCacheGCPass, reclaim*NativeSession, MarkNativeSessionEvicted,
//! ListThreadsWithNativeSessions and BuildArchiveHandoffSummary (adcd38f).
//!
//! The GC keeps at most native_cache_max_sessions bound native sessions per runtime
//! (and stays under native_cache_max_mb of <data_dir>/runtime-profiles/<rt>). For an
//! older thread it stores a checkpoint summary, unbinds the session (ProviderID and
//! RuntimeSessions[rt]), sets NativeEvicted, and deletes the session files inside
//! <data_dir>/runtime-profiles only. The next turn of that thread starts a fresh
//! session; resumePromptAlloc gives it the summary and the thread history.
//! AGY is not resumed here: it already rebuilds history itself (runner handoff).
const std = @import("std");
const Store = @import("../store/db.zig").Store;
const Pass = @import("../store/maintenance.zig").Pass;
const warm_pool = @import("warm_pool.zig");
const executor = @import("executor.zig");
const Daemon = @import("../core/actor.zig").Daemon;
const Allocator = std.mem.Allocator;

pub const gc_runtimes = [_][]const u8{ "agy", "codex", "pi", "claude" };

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The cache policy from settings.storage, with Go defaults and limits.
pub const Config = struct {
    max_mb: i64 = 200,
    max_sessions: i64 = 10,
    disabled: bool = false,

    pub fn fromSettingsJson(a: Allocator, settings_json: []const u8) Config {
        var cfg: Config = .{};
        const parsed = std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, settings_json, " \t\r\n"), .{}) catch return cfg;
        defer parsed.deinit();
        if (parsed.value == .object) {
            const root = if (parsed.value.object.get("settings")) |s| (if (s == .object) s.object else parsed.value.object) else parsed.value.object;
            if (root.get("storage")) |st| if (st == .object) {
                cfg.max_mb = intOf(st.object.get("native_cache_max_mb"));
                cfg.max_sessions = intOf(st.object.get("native_cache_max_sessions"));
                if (st.object.get("disable_native_cache_gc")) |v| if (v == .bool) {
                    cfg.disabled = v.bool;
                };
            };
        }
        if (cfg.max_mb <= 0) cfg.max_mb = 200 else if (cfg.max_mb < 32) cfg.max_mb = 32 else if (cfg.max_mb > 10240) cfg.max_mb = 10240;
        if (cfg.max_sessions <= 0) cfg.max_sessions = 10 else if (cfg.max_sessions > 500) cfg.max_sessions = 500;
        return cfg;
    }
};

fn intOf(v: ?std.json.Value) i64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| i,
        .float => |f| if (f > -1e9 and f < 1e9) @intFromFloat(f) else 0,
        else => 0,
    };
}

const str = @import("shared").fields.trimmedString;

pub const GcResult = struct {
    evicted: i64 = 0,
    freed_bytes: i64 = 0,
};

/// The session ID that a thread binds for rt: RuntimeSessions[rt], else ProviderID
/// when rt is the thread runtime.
fn sessionFor(obj: std.json.ObjectMap, rt: []const u8) []const u8 {
    if (obj.get("RuntimeSessions")) |rs| if (rs == .object) {
        var it = rs.object.iterator();
        while (it.next()) |kv| if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, rt) and kv.value_ptr.* == .string) {
            const s = std.mem.trim(u8, kv.value_ptr.string, " \t");
            if (s.len > 0) return s;
        };
    };
    if (std.ascii.eqlIgnoreCase(str(obj, "Runtime"), rt)) return str(obj, "ProviderID");
    return "";
}

const Candidate = struct { id: []u8, sid: []u8 };

/// Threads without an active run that bind a native session for rt, least
/// recently active first (Go ListThreadsWithNativeSessions).
fn listThreadsWithSessions(a: Allocator, st: *Store, rt: []const u8) ![]Candidate {
    const sqlite = @import("../c_libs.zig").sqlite;
    const sql =
        \\SELECT t.id, CAST(t.data AS TEXT) FROM threads t
        \\WHERE NOT EXISTS(SELECT 1 FROM runs r WHERE r.thread_id = t.id AND r.state IN ('queued','dispatching','running','cancelling','needs_reconcile'))
        \\ORDER BY COALESCE(NULLIF(json_extract(CAST(t.data AS TEXT),'$.LastActiveAt'),''), t.last_active_at, '') ASC, t.id ASC
    ;
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(st.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    var out: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (out.items) |c| {
            a.free(c.id);
            a.free(c.sid);
        }
        out.deinit(a);
    }
    while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
        const raw = sqlite.columnSlice(stmt.?, 1);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const sid = sessionFor(parsed.value.object, rt);
        if (sid.len == 0) continue;
        const id = try a.dupe(u8, sqlite.columnSlice(stmt.?, 0));
        errdefer a.free(id);
        const session = try a.dupe(u8, sid);
        errdefer a.free(session);
        try out.append(a, .{ .id = id, .sid = session });
    }
    return out.toOwnedSlice(a);
}

/// Scan and summarize on the worker. Commit the unbind only if no foreground
/// writer has changed the candidate list since we checked active runs.
pub fn gcPass(a: Allocator, pass: Pass, cfg: Config) !GcResult {
    const st = pass.st;
    const data_dir = st.dir;
    var res: GcResult = .{};
    if (cfg.disabled) return res;
    const max_bytes = cfg.max_mb << 20;
    const real_dir = !(data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:"));
    for (gc_runtimes) |rt| {
        if (pass.stopped()) break;
        const version = pass.version();
        const list = try listThreadsWithSessions(a, st, rt);
        defer {
            for (list) |c| {
                a.free(c.id);
                a.free(c.sid);
            }
            a.free(list);
        }
        if (list.len <= 1) continue;
        const rt_dir = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", rt });
        defer a.free(rt_dir);
        var cur_bytes: i64 = if (real_dir) scanSize(a, rt_dir, pass) orelse break else 0;
        var remaining: usize = list.len;
        for (list) |c| {
            // Keep at least the newest thread, and stop once both budgets hold.
            if (remaining <= 1) break;
            const over_count = remaining > @as(usize, @intCast(cfg.max_sessions));
            const over_bytes = max_bytes > 0 and cur_bytes > max_bytes;
            if (!over_count and !over_bytes) break;
            if (pass.stopped() or pass.version() != version) break;
            const summary = buildSummaryForThreadAlloc(a, st, c.id) catch continue;
            defer a.free(summary);
            const updated = evictionJsonAlloc(a, st, c, rt, summary) catch continue;
            defer a.free(updated);
            const detached = blk: {
                if (!pass.lockCurrent(version)) break;
                defer pass.unlock();
                st.updateThreadJson(c.id, updated) catch continue;
                pass.threadChanged(c.id);
                break :blk warm_pool.detachRuntimeThread(rt, c.id, c.sid);
            };
            detached.destroy();
            const freed: i64 = if (real_dir) reclaimSession(a, data_dir, rt, c.sid) else 0;
            remaining -= 1;
            res.evicted += 1;
            res.freed_bytes += freed;
            cur_bytes = @max(0, cur_bytes - freed);
        }
    }
    return res;
}

/// Go MarkNativeSessionEvicted: unbind the rt session and keep the summary.
fn evictionJsonAlloc(a: Allocator, st: *Store, candidate: Candidate, rt: []const u8, summary: []const u8) ![]u8 {
    const raw = (try st.getThreadJsonAlloc(candidate.id)) orelse return error.NotFound;
    defer st.allocator.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidState;
    const ar = parsed.arena.allocator();
    const obj = &parsed.value.object;
    if (!std.mem.eql(u8, sessionFor(obj.*, rt), candidate.sid)) return error.SessionChanged;
    if (std.ascii.eqlIgnoreCase(str(obj.*, "Runtime"), rt)) try obj.put(ar, "ProviderID", .{ .string = "" });
    inline for (.{ "RuntimeSessions", "RuntimeSessionSeqs", "RuntimeSessionTokens" }) |field| {
        if (obj.getPtr(field)) |v| if (v.* == .object) {
            var keys: std.ArrayList([]const u8) = .empty;
            for (v.object.keys()) |k| if (std.ascii.eqlIgnoreCase(k, rt)) try keys.append(ar, k);
            for (keys.items) |k| _ = v.object.orderedRemove(k);
        };
    }
    try obj.put(ar, "NativeEvicted", .{ .bool = true });
    const s = std.mem.trim(u8, summary, " \t\r\n");
    if (s.len > 0) try obj.put(ar, "HandoffSummary", .{ .string = s });
    return std.json.Stringify.valueAlloc(a, parsed.value, .{});
}

// ── Checkpoint summary (Go BuildArchiveHandoffSummary) ───────────────────────

fn truncRunes(a: Allocator, s: []const u8, max: usize) ![]u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (count == max) break;
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(s.len, i + n);
        count += 1;
    }
    if (i >= s.len) return a.dupe(u8, s);
    // Cut 3 runes earlier for the "..." marker.
    var cut: usize = 0;
    var c2: usize = 0;
    while (cut < s.len and c2 + 3 < max) {
        const n = std.unicode.utf8ByteSequenceLength(s[cut]) catch 1;
        cut = @min(s.len, cut + n);
        c2 += 1;
    }
    return std.fmt.allocPrint(a, "{s}...", .{std.mem.trim(u8, s[0..cut], " \t\r\n")});
}

/// Collapses whitespace runs to one space.
fn fieldsAlloc(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |w| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, w);
    }
    return out.toOwnedSlice(a);
}

pub const SummaryEntry = struct { Kind: []const u8 = "", Text: []const u8 = "" };

/// A compact, deterministic checkpoint of a thread: title, runtime, branch,
/// changed files, the latest plan and the last 12 exchanges (max 3600 runes).
pub fn buildSummaryAlloc(a: Allocator, thread: std.json.ObjectMap, entries: []const SummaryEntry) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var b: std.ArrayList(u8) = .empty;
    if (str(thread, "Title").len > 0) try b.print(ar, "Title: {s}\n", .{str(thread, "Title")});
    if (str(thread, "Runtime").len > 0) {
        try b.print(ar, "Last runtime: {s}", .{str(thread, "Runtime")});
        if (str(thread, "Model").len > 0) try b.print(ar, " ({s})", .{str(thread, "Model")});
        try b.append(ar, '\n');
    }
    if (str(thread, "Branch").len > 0) try b.print(ar, "Branch: {s}\n", .{str(thread, "Branch")});

    var files: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var plan: []const u8 = "";
    var turns: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        if (std.mem.eql(u8, e.Kind, "changes")) {
            const Changes = struct { files: ?[]const struct { path: []const u8 = "" } = null };
            const tc = std.json.parseFromSliceLeaky(Changes, ar, e.Text, .{ .ignore_unknown_fields = true }) catch continue;
            for (tc.files orelse &.{}) |f| {
                const p = std.mem.trim(u8, f.path, " \t");
                if (p.len == 0 or seen.contains(p)) continue;
                try seen.put(ar, p, {});
                try files.append(ar, p);
            }
        } else if (std.mem.eql(u8, e.Kind, "plan")) {
            if (std.mem.trim(u8, e.Text, " \t\r\n").len > 0) plan = e.Text;
        } else if (std.mem.eql(u8, e.Kind, "input") or std.mem.eql(u8, e.Kind, "assistant")) {
            const t = try fieldsAlloc(ar, e.Text);
            if (t.len == 0) continue;
            const user = std.mem.eql(u8, e.Kind, "input");
            try turns.append(ar, try std.fmt.allocPrint(ar, "{s}: {s}", .{ if (user) "User" else "Assistant", try truncRunes(ar, t, if (user) 180 else 220) }));
        }
    }
    if (files.items.len > 0) {
        const shown = files.items[0..@min(files.items.len, 24)];
        try b.appendSlice(ar, "Modified files: ");
        for (shown, 0..) |f, i| {
            if (i > 0) try b.appendSlice(ar, ", ");
            try b.appendSlice(ar, f);
        }
        if (files.items.len > 24) try b.print(ar, " (+{d} more)", .{files.items.len - 24});
        try b.append(ar, '\n');
    }
    if (plan.len > 0) try b.print(ar, "Latest plan snapshot: {s}\n", .{try truncRunes(ar, try fieldsAlloc(ar, plan), 360)});
    if (turns.items.len > 0) {
        const recent = turns.items[turns.items.len - @min(turns.items.len, 12) ..];
        try b.appendSlice(ar, "Key exchanges:\n");
        for (recent) |t| try b.print(ar, "- {s}\n", .{t});
    }
    return truncRunes(a, std.mem.trim(u8, b.items, " \t\r\n"), 3600);
}

fn buildSummaryForThreadAlloc(a: Allocator, st: *Store, thread_id: []const u8) ![]u8 {
    const raw = (try st.getThreadJsonAlloc(thread_id)) orelse return a.dupe(u8, "");
    defer st.allocator.free(raw);
    const tp = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer tp.deinit();
    if (tp.value != .object) return a.dupe(u8, "");
    const page = try st.queryThreadTimelinePageAlloc(thread_id, 0, 0, 1000);
    defer st.allocator.free(page.entries_json);
    const ep = std.json.parseFromSlice([]const SummaryEntry, a, page.entries_json, .{ .ignore_unknown_fields = true }) catch
        return buildSummaryAlloc(a, tp.value.object, &.{});
    defer ep.deinit();
    return buildSummaryAlloc(a, tp.value.object, ep.value);
}

// ── Session files (Go reclaim*NativeSession) ─────────────────────────────────

fn isSafeSid(sid: []const u8) bool {
    if (sid.len < 4 or sid.len > 256) return false;
    if (std.mem.indexOf(u8, sid, "..") != null) return false;
    return std.mem.indexOfAny(u8, sid, "/\\:*?\"<>|") == null;
}

fn fileSize(path: []const u8) ?i64 {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .file) return null;
    return @intCast(st.size);
}

fn removeFile(path: []const u8) i64 {
    const size = fileSize(path) orelse return 0;
    std.Io.Dir.cwd().deleteFile(io(), path) catch return 0;
    return size;
}

pub fn dirSizeBytes(a: Allocator, root: []const u8) i64 {
    return scanSize(a, root, null) orelse 0;
}

fn scanSize(a: Allocator, root: []const u8, pass: ?Pass) ?i64 {
    var dir = std.Io.Dir.cwd().openDir(io(), root, .{ .iterate = true }) catch return 0;
    defer dir.close(io());
    var w = dir.walk(a) catch return 0;
    defer w.deinit(io());
    var total: i64 = 0;
    var count: usize = 0;
    while (w.next(io()) catch null) |e| {
        count += 1;
        if (count % 128 == 0) {
            if (pass) |p| if (p.stopped()) return null;
        }
        if (e.kind != .file) continue;
        const st = e.dir.statFile(io(), e.basename, .{ .follow_symlinks = false }) catch continue;
        total += @intCast(st.size);
    }
    return total;
}

fn removeTree(a: Allocator, path: []const u8) i64 {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{ .follow_symlinks = false }) catch return 0;
    if (st.kind != .directory) return 0;
    const size = dirSizeBytes(a, path);
    std.Io.Dir.cwd().deleteTree(io(), path) catch return 0;
    return size;
}

const Match = enum { none, file, dir };

/// Deletes walker matches under root. Paths are collected first, then removed.
fn reclaimWalk(a: Allocator, root: []const u8, ctx: anytype, comptime matchFn: fn (@TypeOf(ctx), std.Io.Dir.Walker.Entry) Match) i64 {
    var dir = std.Io.Dir.cwd().openDir(io(), root, .{ .iterate = true }) catch return 0;
    defer dir.close(io());
    var w = dir.walk(a) catch return 0;
    defer w.deinit(io());
    var hits: std.ArrayList(struct { path: []u8, dir: bool }) = .empty;
    defer {
        for (hits.items) |h| a.free(h.path);
        hits.deinit(a);
    }
    while (w.next(io()) catch null) |e| {
        const m = matchFn(ctx, e);
        if (m == .none) continue;
        const full = std.fs.path.join(a, &.{ root, e.path }) catch break;
        hits.append(a, .{ .path = full, .dir = m == .dir }) catch {
            a.free(full);
            break;
        };
    }
    var freed: i64 = 0;
    for (hits.items) |h| freed += if (h.dir) removeTree(a, h.path) else removeFile(h.path);
    return freed;
}

const SidCtx = struct { sid: []const u8 };

fn matchJsonlContaining(c: SidCtx, e: std.Io.Dir.Walker.Entry) Match {
    if (e.kind != .file) return .none;
    return if (std.mem.endsWith(u8, e.basename, ".jsonl") and std.mem.indexOf(u8, e.basename, c.sid) != null) .file else .none;
}

fn matchClaude(c: SidCtx, e: std.Io.Dir.Walker.Entry) Match {
    if (e.kind == .file and e.basename.len == c.sid.len + 6 and std.mem.startsWith(u8, e.basename, c.sid) and std.mem.endsWith(u8, e.basename, ".jsonl")) return .file;
    if (e.kind == .directory and std.mem.eql(u8, e.basename, c.sid)) return .dir;
    return .none;
}

/// Deletes the files of one native session strictly inside <data_dir>/runtime-profiles.
pub fn reclaimSession(a: Allocator, data_dir: []const u8, rt: []const u8, sid_raw: []const u8) i64 {
    const sid = std.mem.trim(u8, sid_raw, " \t");
    const root = std.fs.path.join(a, &.{ data_dir, "runtime-profiles" }) catch return 0;
    defer a.free(root);
    var freed: i64 = 0;
    if (std.ascii.eqlIgnoreCase(rt, "pi")) {
        const pi_root = std.fs.path.join(a, &.{ root, "pi" }) catch return 0;
        defer a.free(pi_root);
        // A Pi ProviderID is often the full path of the session file.
        if (std.ascii.endsWithIgnoreCase(sid, ".jsonl") and std.mem.indexOf(u8, sid, "..") == null and
            std.mem.startsWith(u8, sid, pi_root) and sid.len > pi_root.len and sid[pi_root.len] == std.fs.path.sep)
            return removeFile(sid);
        if (!isSafeSid(sid)) return 0;
        const sess = std.fs.path.join(a, &.{ pi_root, "state", "sessions" }) catch return 0;
        defer a.free(sess);
        return reclaimWalk(a, sess, SidCtx{ .sid = sid }, matchJsonlContaining);
    }
    if (!isSafeSid(sid)) return 0;
    if (std.ascii.eqlIgnoreCase(rt, "agy")) {
        const state = std.fs.path.join(a, &.{ root, "agy", "state" }) catch return 0;
        defer a.free(state);
        for ([_][]const u8{ ".db", ".db-wal", ".db-shm", ".pb" }) |suf| {
            const p = std.fmt.allocPrint(a, "{s}{c}conversations{c}{s}{s}", .{ state, std.fs.path.sep, std.fs.path.sep, sid, suf }) catch continue;
            defer a.free(p);
            freed += removeFile(p);
        }
        const brain = std.fs.path.join(a, &.{ state, "brain", sid }) catch return freed;
        defer a.free(brain);
        return freed + removeTree(a, brain);
    }
    if (std.ascii.eqlIgnoreCase(rt, "codex")) {
        for ([_][]const u8{ "home", "unmanaged", "cli" }) |sub| {
            const sess = std.fs.path.join(a, &.{ root, "codex", sub, "sessions" }) catch continue;
            defer a.free(sess);
            freed += reclaimWalk(a, sess, SidCtx{ .sid = sid }, matchJsonlContaining);
        }
        return freed;
    }
    if (std.ascii.eqlIgnoreCase(rt, "claude")) {
        const croot = std.fs.path.join(a, &.{ root, "claude" }) catch return 0;
        defer a.free(croot);
        return reclaimWalk(a, croot, SidCtx{ .sid = sid }, matchClaude);
    }
    return 0;
}

// ── Resume after eviction ────────────────────────────────────────────────────

/// The first prompt of a turn on a thread whose native session was evicted: the
/// checkpoint summary, then the thread history (executor handoff builder) or the
/// plain prompt. Returns null when the thread has a session or was not evicted.
/// Called by the executor without actor_mu.
pub fn resumePromptAlloc(a: Allocator, daemon: *Daemon, spec: *const executor.LiveTurnSpec) !?[]u8 {
    if (spec.provider_id.len > 0) return null;
    const rt = if (spec.runtime.len > 0) spec.runtime else "codex";
    if (std.ascii.eqlIgnoreCase(rt, "agy")) return null;
    var summary: []u8 = &.{};
    defer a.free(summary);
    var title: []u8 = &.{};
    defer a.free(title);
    {
        daemon.actor_mu.lockUncancelable(io());
        defer daemon.actor_mu.unlock(io());
        const raw = (try daemon.store.getThreadJsonAlloc(spec.thread_id)) orelse return null;
        defer daemon.store.allocator.free(raw);
        const p = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer p.deinit();
        if (p.value != .object) return null;
        const ev = p.value.object.get("NativeEvicted") orelse return null;
        if (ev != .bool or !ev.bool) return null;
        summary = try a.dupe(u8, str(p.value.object, "HandoffSummary"));
        title = try a.dupe(u8, str(p.value.object, "Title"));
    }
    const already_has_handoff = std.mem.indexOf(u8, spec.prompt, "<session_handoff") != null;
    const history = if (already_has_handoff) null else try executor.buildSessionHandoffPromptAlloc(a, daemon, spec, spec.prompt);
    defer if (history) |h| a.free(h);
    if (summary.len == 0 and history == null and !already_has_handoff) return null;
    return try composeResumePromptAlloc(a, rt, title, spec.cwd, summary, history orelse spec.prompt);
}

fn displayName(rt: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(rt, "codex")) return "Codex";
    if (std.ascii.eqlIgnoreCase(rt, "claude")) return "Claude Code";
    if (std.ascii.eqlIgnoreCase(rt, "pi")) return "Pi";
    if (std.ascii.eqlIgnoreCase(rt, "dim")) return "DimAgent";
    if (std.ascii.eqlIgnoreCase(rt, "opencode")) return "OpenCode";
    return rt;
}

pub fn composeResumePromptAlloc(a: Allocator, rt: []const u8, title: []const u8, cwd: []const u8, summary: []const u8, rest: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "<native_session_checkpoint>\nYou are seamlessly continuing an existing {s} coding session in the same workspace whose local native runtime cache was archived or reclaimed to save disk space. " ++
        "Treat the checkpoint summary and prior conversation history below as your own session context: do NOT ask the user to repeat it and do NOT restart from scratch; directly continue the work.\n", .{displayName(rt)});
    if (title.len > 0) try out.print(a, "Session title: {s}\n", .{title});
    if (cwd.len > 0) try out.print(a, "Workspace: {s}\n", .{cwd});
    if (summary.len > 0) {
        const s = try truncRunes(a, summary, 3600);
        defer a.free(s);
        try out.print(a, "Archived session checkpoint summary:\n{s}\n", .{s});
    }
    try out.print(a, "</native_session_checkpoint>\n\n{s}", .{rest});
    return out.toOwnedSlice(a);
}

test "native cache: checkpoint summary, config limits and safe session file reclaim" {
    const a = std.testing.allocator;
    const tp = try std.json.parseFromSlice(std.json.Value, a, "{\"Title\":\"T\",\"Runtime\":\"codex\",\"Model\":\"gpt-5.4\",\"Branch\":\"main\"}", .{});
    defer tp.deinit();
    const s = try buildSummaryAlloc(a, tp.value.object, &.{
        .{ .Kind = "changes", .Text = "{\"files\":[{\"path\":\"a.zig\"},{\"path\":\"a.zig\"},{\"path\":\"b.zig\"}]}" },
        .{ .Kind = "plan", .Text = "step one\n step two" },
        .{ .Kind = "input", .Text = "fix   it" },
        .{ .Kind = "assistant", .Text = "done" },
    });
    defer a.free(s);
    try std.testing.expectEqualStrings(
        "Title: T\nLast runtime: codex (gpt-5.4)\nBranch: main\nModified files: a.zig, b.zig\nLatest plan snapshot: step one step two\nKey exchanges:\n- User: fix it\n- Assistant: done",
        s,
    );
    const c = Config.fromSettingsJson(a, "{\"storage\":{\"native_cache_max_mb\":1,\"native_cache_max_sessions\":0}}");
    try std.testing.expectEqual(@as(i64, 32), c.max_mb);
    try std.testing.expectEqual(@as(i64, 10), c.max_sessions);

    const io_t = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io_t, ".", a);
    defer a.free(dir);
    try tmp.dir.createDirPath(io_t, "runtime-profiles/codex/home/sessions/2026/12");
    try tmp.dir.writeFile(io_t, .{ .sub_path = "runtime-profiles/codex/home/sessions/2026/12/rollout-x-sid-1234.jsonl", .data = "abc" });
    try tmp.dir.createDirPath(io_t, "runtime-profiles/agy/state/conversations");
    try tmp.dir.createDirPath(io_t, "runtime-profiles/agy/state/brain/sid-1234/sub");
    try tmp.dir.writeFile(io_t, .{ .sub_path = "runtime-profiles/agy/state/conversations/sid-1234.db", .data = "12" });
    try tmp.dir.writeFile(io_t, .{ .sub_path = "runtime-profiles/agy/state/brain/sid-1234/sub/n.md", .data = "1234" });
    try std.testing.expectEqual(@as(i64, 3), reclaimSession(a, dir, "codex", "sid-1234"));
    try std.testing.expectEqual(@as(i64, 6), reclaimSession(a, dir, "agy", "sid-1234"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_t, "runtime-profiles/agy/state/brain/sid-1234", .{}));
    // Unsafe IDs never leave the profile root.
    try std.testing.expectEqual(@as(i64, 0), reclaimSession(a, dir, "agy", "../../x"));
    try std.testing.expectEqual(@as(i64, 0), reclaimSession(a, dir, "pi", "/etc/passwd.jsonl"));
}
