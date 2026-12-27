//! storage.maintain through the real dispatch path.
const std = @import("std");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;

test "draft.save runs inside a maintenance pass and invalidates stale session evictions" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    try d.store.upsertProject("p", "/repo", "{\"ID\":\"p\"}");
    try d.store.upsertThread("old", "p", "/repo/a", 1, "warm", "2026-01-01", "{\"ID\":\"old\",\"Runtime\":\"agy\",\"ProviderID\":\"session-old\"}", "{}");
    try d.store.upsertThread("new", "p", "/repo/b", 2, "warm", "2026-02-01", "{\"ID\":\"new\",\"Runtime\":\"agy\",\"ProviderID\":\"session-new\"}", "{}");
    const settings = try a.dupe(u8, "{\"storage\":{\"native_cache_max_sessions\":1}}");
    a.free(d.settings_json);
    d.settings_json = settings;

    // Inject foreground writes at the worker's normal cancellation checks,
    // including between selecting and evicting the oldest session. No sleeps.
    const Foreground = struct {
        fn save(ctx: *anyopaque) bool {
            const daemon: *Daemon = @ptrCast(@alignCast(ctx));
            if (!daemon.actor_mu.tryLock()) return false;
            daemon.actor_mu.unlock(t.io);
            const result = daemon.dispatchRpc("draft.save", "", "{\"ThreadID\":\"old\",\"Text\":\"editing\"}", false) catch return true;
            result.deinit(daemon.allocator);
            return false;
        }
    };
    {
        d.storage_mu.lockUncancelable(t.io);
        defer d.storage_mu.unlock(t.io);
        d.actor_mu.lockUncancelable(t.io);
        defer d.actor_mu.unlock(t.io);
        var res = try @import("storage.zig").runLocked(d, a, .{ .RunNativeCacheGC = true }, Foreground.save);
        defer res.deinit(a);
        try t.expectEqual(0, res.native_sessions_evicted);
        try t.expect(!d.actor_mu.tryLock());
    }
    const old = try threadJson(d, a, "old");
    defer old.deinit();
    try t.expectEqualStrings("editing", old.value.object.get("Draft").?.string);
    try t.expectEqualStrings("session-old", old.value.object.get("ProviderID").?.string);
}

test "storage.maintain runs a real maintenance pass" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try Subsystems.init(a, "0.2.0-zig", dir, "", &d.store);
    defer subs.deinit();
    subs.attach(d);

    const orphan = "artifacts/cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.json";
    try tmp.dir.createDirPath(io, "artifacts");
    try tmp.dir.writeFile(io, .{ .sub_path = orphan, .data = "{\"x\":1}" });

    const res = try d.dispatchRpc("storage.maintain", "", "{\"PruneNonTaskSnapshots\":true,\"CompactLegacyTimelines\":true,\"RunAutoArchive\":true,\"RunNativeCacheGC\":true}", false);
    defer res.deinit(a);
    const R = struct {
        db: struct { pruned_events: i64 = -1, checkpoint_busy: i64 = -1 } = .{},
        artifacts_deleted: i64 = -1,
        artifacts_freed_bytes: i64 = -1,
        auto_archived_threads: i64 = -1,
    };
    const parsed = try std.json.parseFromSlice(R, a, res.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.artifacts_deleted);
    try std.testing.expectEqual(@as(i64, 7), parsed.value.artifacts_freed_bytes);
    try std.testing.expectEqual(@as(i64, 0), parsed.value.auto_archived_threads);
    try std.testing.expect(parsed.value.db.pruned_events >= 0);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, orphan, .{}));
}

const shared = @import("shared");
const executor = @import("../../runtime/executor.zig");
const native_cache = @import("../../runtime/native_cache.zig");

fn threadJson(d: *Daemon, a: std.mem.Allocator, id: []const u8) !std.json.Parsed(std.json.Value) {
    const raw = (try d.store.getThreadJsonAlloc(id)).?;
    defer d.store.allocator.free(raw);
    return std.json.parseFromSlice(std.json.Value, a, raw, .{});
}

fn newThread(d: *Daemon, a: std.mem.Allocator, project_id: []const u8, title: []const u8, runtime: []const u8) ![]u8 {
    const params = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"{s}\",\"Runtime\":\"{s}\"}}", .{ project_id, title, runtime });
    defer a.free(params);
    const res = try d.dispatchRpc("thread.create", "", params, false);
    defer res.deinit(a);
    const t = try shared.protocol.parse(shared.protocol.Thread, a, res.body);
    defer t.deinit();
    return a.dupe(u8, t.value.ID);
}

test "native cache GC evicts the least recently active session; the next turn resumes with the checkpoint" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try Subsystems.init(a, "0.2.0-zig", dir, "", &d.store);
    defer subs.deinit();
    subs.attach(d);

    const pr = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/kephal-evict\",\"Name\":\"Evict\"}", false);
    defer pr.deinit(a);
    const proj = try shared.protocol.parse(shared.protocol.Project, a, pr.body);
    defer proj.deinit();

    // t0 is the oldest but runs now; t1..t3 are idle; t4 is the only codex session.
    const t0 = try newThread(d, a, proj.value.ID, "Busy", "claude");
    defer a.free(t0);
    const t1 = try newThread(d, a, proj.value.ID, "Old OAuth fix", "claude");
    defer a.free(t1);
    const t2 = try newThread(d, a, proj.value.ID, "Middle", "claude");
    defer a.free(t2);
    const t3 = try newThread(d, a, proj.value.ID, "Newest", "claude");
    defer a.free(t3);
    const t4 = try newThread(d, a, proj.value.ID, "Codex", "codex");
    defer a.free(t4);
    d.updateThreadProviderIdLocked(t0, "claude", "sess-0000", "2025-12-01T00:00:00Z");
    d.updateThreadProviderIdLocked(t1, "claude", "sess-aaaa1", "2026-01-01T00:00:00Z");
    d.updateThreadProviderIdLocked(t2, "claude", "sess-bbbb2", "2026-02-01T00:00:00Z");
    d.updateThreadProviderIdLocked(t3, "claude", "sess-cccc3", "2026-03-01T00:00:00Z");
    d.updateThreadProviderIdLocked(t4, "codex", "codex-sess-1", "2025-11-01T00:00:00Z");
    {
        const sql = try std.fmt.allocPrintSentinel(a, "INSERT INTO runs(id,thread_id,state,ordinal,data) VALUES('r-live','{s}','running',1,'{{}}')", .{t0}, 0);
        defer a.free(sql);
        try @import("../../c_libs.zig").sqlite.exec(d.store.db, sql);
    }
    const rows = [_]struct { id: []const u8, run: []const u8, kind: []const u8, text: []const u8 }{
        .{ .id = "e1", .run = "run-1", .kind = "input", .text = "Explain the OAuth bug" },
        .{ .id = "e2", .run = "run-1", .kind = "assistant", .text = "The refresh token is reused" },
    };
    for (rows, 1..) |r, seq| {
        const json = try std.json.Stringify.valueAlloc(a, .{ .ID = r.id, .ThreadID = t1, .RunID = r.run, .Seq = seq, .Kind = r.kind, .Text = r.text, .Status = "completed" }, .{});
        defer a.free(json);
        try d.store.upsertTimelineEntry(r.id, t1, r.run, @intCast(seq), json);
    }
    try tmp.dir.createDirPath(io, "runtime-profiles/claude/projects/p");
    try tmp.dir.writeFile(io, .{ .sub_path = "runtime-profiles/claude/projects/p/sess-aaaa1.jsonl", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "runtime-profiles/claude/projects/p/sess-bbbb2.jsonl", .data = "keep" });

    {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        a.free(d.settings_json);
        d.settings_json = try a.dupe(u8, "{\"settings\":{\"storage\":{\"native_cache_max_sessions\":2}}}");
    }
    const res = try d.dispatchRpc("storage.maintain", "", "{\"RunNativeCacheGC\":true}", false);
    defer res.deinit(a);
    const R = struct { native_sessions_evicted: i64 = -1, native_cache_freed_bytes: i64 = -1 };
    const r = try std.json.parseFromSlice(R, a, res.body, .{ .ignore_unknown_fields = true });
    defer r.deinit();
    try std.testing.expectEqual(@as(i64, 1), r.value.native_sessions_evicted);
    try std.testing.expectEqual(@as(i64, 10), r.value.native_cache_freed_bytes);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "runtime-profiles/claude/projects/p/sess-aaaa1.jsonl", .{}));
    _ = try tmp.dir.statFile(io, "runtime-profiles/claude/projects/p/sess-bbbb2.jsonl", .{});

    {
        const j1 = try threadJson(d, a, t1);
        defer j1.deinit();
        const o = j1.value.object;
        try std.testing.expectEqualStrings("", o.get("ProviderID").?.string);
        try std.testing.expect(o.get("NativeEvicted").?.bool);
        try std.testing.expect(o.get("RuntimeSessions").?.object.get("claude") == null);
        const summary = o.get("HandoffSummary").?.string;
        try std.testing.expect(std.mem.indexOf(u8, summary, "Title: Old OAuth fix") != null);
        try std.testing.expect(std.mem.indexOf(u8, summary, "User: Explain the OAuth bug") != null);
    }
    for ([_][]const u8{ t0, t2, t3, t4 }) |kept| {
        const j = try threadJson(d, a, kept);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("ProviderID").?.string.len > 0);
        try std.testing.expect(j.value.object.get("NativeEvicted") == null);
    }

    // The next turn of t1 has no session: the executor hook builds the resume prompt.
    var spec: executor.LiveTurnSpec = .{
        .thread_id = @constCast(t1),
        .run_id = @constCast("run-2"),
        .writer_id = @constCast("w2"),
        .runtime = @constCast("claude"),
        .model = @constCast(""),
        .effort = @constCast(""),
        .permission_mode = @constCast(""),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .cwd = @constCast("/tmp/kephal-evict"),
        .prompt = @constCast("Now fix it"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    try std.testing.expectEqual(executor.ContextPlan.fresh, executor.contextPlan(spec.runtime, spec.provider_id, spec.branch));
    const prompt = (try native_cache.resumePromptAlloc(a, d, &spec)).?;
    defer a.free(prompt);
    try std.testing.expect(std.mem.startsWith(u8, prompt, "<native_session_checkpoint>"));
    try std.testing.expect(std.mem.indexOf(u8, prompt, "Archived session checkpoint summary:\nTitle: Old OAuth fix") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "The refresh token is reused") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "Now fix it") != null);

    // A thread that was not evicted gets no resume prompt.
    spec.thread_id = @constCast(t3);
    try std.testing.expect((try native_cache.resumePromptAlloc(a, d, &spec)) == null);

    // Once the new turn binds a session, the eviction marker and summary go.
    d.updateThreadProviderIdLocked(t1, "claude", "sess-new1", "");
    spec.thread_id = @constCast(t1);
    try std.testing.expect((try native_cache.resumePromptAlloc(a, d, &spec)) == null);
    const j1b = try threadJson(d, a, t1);
    defer j1b.deinit();
    try std.testing.expect(j1b.value.object.get("NativeEvicted") == null);
    try std.testing.expect(j1b.value.object.get("HandoffSummary") == null);
}

test "storage.maintain vacuums legacy NONE databases and idle background auto-compacts only when no task is active" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const sqlite = @import("../../c_libs.zig").sqlite;
    const storage_rpc = @import("storage.zig");
    const maintenance = @import("../../store/maintenance.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try Subsystems.init(a, "0.2.0-zig", dir, "", &d.store);
    defer subs.deinit();
    subs.attach(d);

    // Simulate a legacy auto_vacuum=NONE database with > 3 MiB of deleted freelist holes.
    try sqlite.exec(d.store.db, "PRAGMA auto_vacuum=NONE; VACUUM;");
    try sqlite.exec(d.store.db, "CREATE TABLE tmp_bloat(id INTEGER PRIMARY KEY, pad BLOB);");
    try sqlite.exec(d.store.db, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 80) INSERT INTO tmp_bloat(id, pad) SELECT i, zeroblob(48000) FROM n;");
    try sqlite.exec(d.store.db, "DELETE FROM tmp_bloat; DROP TABLE tmp_bloat;");
    try sqlite.exec(d.store.db, "PRAGMA wal_checkpoint(TRUNCATE);");

    const before_m = maintenance.inspectVacuum(&d.store);
    try std.testing.expectEqual(@as(i64, 0), before_m.auto_vacuum);
    try std.testing.expect(before_m.reclaimable_bytes >= 2 << 20);
    try std.testing.expect(maintenance.needsAutoCompaction(&d.store));

    // Storage stats expose reclaimable_bytes before compaction.
    const stats_raw = try d.store.queryStorageStatsJsonAlloc();
    defer a.free(stats_raw);
    const StatsView = struct { store: struct { db_bytes: i64 = 0, reclaimable_bytes: i64 = 0 } = .{} };
    const stats_parsed = try std.json.parseFromSlice(StatsView, a, stats_raw, .{ .ignore_unknown_fields = true });
    defer stats_parsed.deinit();
    try std.testing.expect(stats_parsed.value.store.reclaimable_bytes >= 2 << 20);

    // Background auto-compaction MUST skip while any run is active.
    var bg = storage_rpc.Background{ .d = d };
    _ = d.active_runs.fetchAdd(1, .acq_rel);
    try std.testing.expect(!bg.compactIfNeeded());
    _ = d.active_runs.fetchSub(1, .acq_rel);

    // Once idle, automatic compaction shrinks the DB and migrates auto_vacuum to INCREMENTAL (2).
    try std.testing.expect(bg.compactIfNeeded());
    const after_auto = maintenance.inspectVacuum(&d.store);
    try std.testing.expectEqual(@as(i64, 2), after_auto.auto_vacuum);
    try std.testing.expect(after_auto.db_bytes < before_m.db_bytes);
    try std.testing.expect(!maintenance.needsAutoCompaction(&d.store));

    // Create another batch of holes and verify explicit manual Vacuum RPC reports freed bytes.
    try sqlite.exec(d.store.db, "CREATE TABLE tmp_bloat2(id INTEGER PRIMARY KEY, pad BLOB);");
    try sqlite.exec(d.store.db, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 40) INSERT INTO tmp_bloat2(id, pad) SELECT i, zeroblob(48000) FROM n;");
    try sqlite.exec(d.store.db, "DELETE FROM tmp_bloat2; DROP TABLE tmp_bloat2;");
    try sqlite.exec(d.store.db, "PRAGMA wal_checkpoint(TRUNCATE);");

    const res = try d.dispatchRpc("storage.maintain", "", "{\"PruneNonTaskSnapshots\":true,\"CompactLegacyTimelines\":true,\"RunAutoArchive\":true,\"RunNativeCacheGC\":true,\"Vacuum\":true}", false);
    defer res.deinit(a);
    const R = struct {
        db: struct {
            db_bytes_before: i64 = 0,
            db_bytes_after: i64 = 0,
            freed_bytes: i64 = 0,
            reclaimed_pages: i64 = 0,
            vacuumed: bool = false,
        } = .{},
    };
    const parsed = try std.json.parseFromSlice(R, a, res.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(parsed.value.db.vacuumed);
    try std.testing.expect(parsed.value.db.freed_bytes > 0);
    try std.testing.expect(parsed.value.db.db_bytes_after < parsed.value.db.db_bytes_before);
}
