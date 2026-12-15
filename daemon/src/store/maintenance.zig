//! Storage maintenance for the `storage.maintain` RPC and the background pass.
//! Port of Go `App.runStorageMaintenance` and `store.Maintain` (adcd38f), adapted to the
//! Zig store. The caller holds `actor_mu`: every function here writes the store directly.
//!
//! Differences from Go:
//! - Compaction and archives keep entries verbatim (lossless). The Zig readers do not
//!   hydrate stripped tool output.
//! - Native cache GC lives in runtime/native_cache.zig; core/rpc/storage.zig runs it
//!   after this pass and fills native_sessions_evicted and native_cache_freed_bytes.
const std = @import("std");
const c_libs = @import("../c_libs.zig");
const sqlite = c_libs.sqlite;
const archive = @import("archive.zig");
const Store = @import("db.zig").Store;
const Allocator = std.mem.Allocator;

pub const retain_events: i64 = 10_000;
pub const retain_commands: i64 = 2_000;
pub const vacuum_pages: i64 = 256;
pub const compact_max_runs: i64 = 32;
pub const auto_archive_limit: i64 = 4;
/// The store reads at most 64 MiB of one `.karc` file. Larger archives are not written.
pub const max_archive_bytes: usize = 48 << 20;
/// The store decompresses at most 32 MiB of one chunk. Larger runs stay in the hot table.
pub const max_chunk_raw_bytes: usize = 16 << 20;

pub const Params = struct {
    PruneNonTaskSnapshots: bool = false,
    CompactLegacyTimelines: bool = false,
    RunAutoArchive: bool = false,
    RunNativeCacheGC: bool = false,
    /// Explicitly vacuum / defragment the SQLite file and truncate WAL (used by manual "Maintain / Vacuum").
    Vacuum: bool = false,
};

pub const Report = struct {
    pruned_events: i64 = 0,
    pruned_commands: i64 = 0,
    pruned_snapshot_artifacts: i64 = 0,
    compacted_runs: i64 = 0,
    compacted_entries: i64 = 0,
    compacted_raw_bytes: i64 = 0,
    compacted_stored_bytes: i64 = 0,
    checkpoint_busy: i64 = 0,
    checkpoint_log_frames: i64 = 0,
    checkpoint_checkpointed: i64 = 0,
    db_bytes_before: i64 = 0,
    db_bytes_after: i64 = 0,
    wal_bytes_before: i64 = 0,
    wal_bytes_after: i64 = 0,
    freed_bytes: i64 = 0,
    reclaimed_pages: i64 = 0,
    vacuumed: bool = false,
};

pub const Result = struct {
    db: Report = .{},
    artifacts_deleted: i64 = 0,
    artifacts_freed_bytes: i64 = 0,
    auto_archived_threads: i64 = 0,
    native_sessions_evicted: i64 = 0,
    native_cache_freed_bytes: i64 = 0,
    /// Threads that this pass archived. The caller emits events for them, then calls deinit.
    archived_ids: []const []const u8 = &.{},

    pub fn deinit(self: *Result, a: Allocator) void {
        for (self.archived_ids) |id| a.free(id);
        if (self.archived_ids.len > 0) a.free(self.archived_ids);
        self.archived_ids = &.{};
    }

    /// The RPC reply: the Go `StorageMaintainResult` shape.
    pub fn jsonAlloc(self: Result, a: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(a, .{
            .db = self.db,
            .artifacts_deleted = self.artifacts_deleted,
            .artifacts_freed_bytes = self.artifacts_freed_bytes,
            .auto_archived_threads = self.auto_archived_threads,
            .native_sessions_evicted = self.native_sessions_evicted,
            .native_cache_freed_bytes = self.native_cache_freed_bytes,
        }, .{});
    }

    pub fn changedAnything(self: Result) bool {
        return self.db.pruned_events > 0 or self.db.pruned_commands > 0 or self.db.pruned_snapshot_artifacts > 0 or
            self.db.compacted_runs > 0 or self.db.vacuumed or self.db.freed_bytes > 0 or self.db.reclaimed_pages > 0 or
            self.artifacts_deleted > 0 or self.auto_archived_threads > 0 or self.native_sessions_evicted > 0;
    }
};

/// The storage policy from settings (`settings.storage`), with Go defaults and limits.
pub const Config = struct {
    auto_archive_days: i64 = 14,
    disable_auto_archive: bool = false,

    pub fn fromSettingsJson(a: Allocator, settings_json: []const u8) Config {
        var cfg: Config = .{};
        const parsed = std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, settings_json, " \t\r\n"), .{}) catch return cfg;
        defer parsed.deinit();
        if (parsed.value != .object) return cfg;
        const root = if (parsed.value.object.get("settings")) |s| (if (s == .object) s.object else parsed.value.object) else parsed.value.object;
        const st = root.get("storage") orelse return cfg;
        if (st != .object) return cfg;
        if (st.object.get("auto_archive_days")) |v| switch (v) {
            .integer => |n| cfg.auto_archive_days = n,
            .float => |f| cfg.auto_archive_days = @intFromFloat(@max(@min(f, 1e6), -1e6)),
            else => {},
        };
        if (st.object.get("disable_auto_archive")) |v| if (v == .bool) {
            cfg.disable_auto_archive = v.bool;
        };
        if (cfg.auto_archive_days <= 0) cfg.auto_archive_days = 14;
        if (cfg.auto_archive_days > 3650) cfg.auto_archive_days = 3650;
        return cfg;
    }
};

pub const VacuumMetrics = struct {
    page_size: i64 = 0,
    page_count: i64 = 0,
    freelist_count: i64 = 0,
    auto_vacuum: i64 = 0,
    db_bytes: i64 = 0,
    wal_bytes: i64 = 0,
    reclaimable_bytes: i64 = 0,
};

fn queryPragmaInt(db: *sqlite.Db, sql: []const u8) i64 {
    const s = Stmt.init(db, sql) catch return 0;
    defer s.deinit();
    return if (s.step() catch false) s.colInt(0) else 0;
}

fn statFileBytes(dir: []const u8, name: []const u8) i64 {
    if (std.mem.eql(u8, dir, ":memory:")) return 0;
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return 0;
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |st| return @intCast(st.size) else |_| return 0;
}

/// Snapshots SQLite page / freelist / WAL metrics for stats and auto-compaction checks.
pub fn inspectVacuum(st: *Store) VacuumMetrics {
    const page_size = queryPragmaInt(st.db, "PRAGMA page_size");
    const page_count = queryPragmaInt(st.db, "PRAGMA page_count");
    const freelist_count = queryPragmaInt(st.db, "PRAGMA freelist_count");
    const auto_vacuum = queryPragmaInt(st.db, "PRAGMA auto_vacuum");
    const logical_bytes = page_size *| page_count;
    const file_db = statFileBytes(st.dir, "kephal.sqlite");
    const file_wal = statFileBytes(st.dir, "kephal.sqlite-wal");
    return .{
        .page_size = page_size,
        .page_count = page_count,
        .freelist_count = freelist_count,
        .auto_vacuum = auto_vacuum,
        .db_bytes = if (file_db > 0) file_db else logical_bytes,
        .wal_bytes = file_wal,
        .reclaimable_bytes = freelist_count *| page_size,
    };
}

pub const auto_compact_min_bytes: i64 = 8 << 20; // 8 MiB reclaimable freelist pages
pub const auto_compact_ratio_min_bytes: i64 = 2 << 20; // 2 MiB if >= 25% of DB or legacy auto_vacuum=NONE
pub const auto_compact_wal_bytes: i64 = 16 << 20; // 16 MiB WAL file waiting to be truncated

/// True when the SQLite store has substantial reclaimable space (freelist holes, legacy
/// auto_vacuum=NONE bloat, or a large WAL) worth compacting automatically while idle.
pub fn needsAutoCompaction(st: *Store) bool {
    const m = inspectVacuum(st);
    if (m.reclaimable_bytes >= auto_compact_min_bytes) return true;
    if (m.reclaimable_bytes >= auto_compact_ratio_min_bytes) {
        if (m.auto_vacuum != 2) return true;
        if (m.db_bytes > 0 and m.reclaimable_bytes *| 4 >= m.db_bytes) return true;
    }
    if (m.wal_bytes >= auto_compact_wal_bytes) return true;
    return false;
}

/// One maintenance pass. `now_secs` is the Unix time; tests pass a fixed value.
pub fn run(a: Allocator, st: *Store, cfg: Config, p: Params, now_secs: i64) !Result {
    var out: Result = .{};
    errdefer out.deinit(a);
    const before = inspectVacuum(st);
    cleanupStaleArchiveTemps(st);
    out.db = try maintainDb(a, st, p);
    const gc = gcOrphanArtifacts(a, st);
    out.artifacts_deleted = gc.deleted;
    out.artifacts_freed_bytes = gc.freed;
    if (p.RunAutoArchive and !cfg.disable_auto_archive) {
        out.archived_ids = try autoArchive(a, st, cfg, now_secs);
        out.auto_archived_threads = @intCast(out.archived_ids.len);
    }
    reclaimSpace(st, p, &out.db, out.auto_archived_threads > 0, before);
    st.cache.threads.invalidate(st.allocator);
    st.cache.runs.invalidate(st.allocator);
    return out;
}

// ── SQLite helpers ───────────────────────────────────────────────────────────

const Stmt = struct {
    s: *sqlite.Stmt,

    fn init(db: *sqlite.Db, sql: []const u8) !Stmt {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK or stmt == null) return error.SqlitePrepareFailed;
        return .{ .s = stmt.? };
    }
    fn deinit(self: Stmt) void {
        _ = sqlite.sqlite3_finalize(self.s);
    }
    fn text(self: Stmt, idx: c_int, v: []const u8) !void {
        try sqlite.bindText(self.s, idx, v);
    }
    fn int(self: Stmt, idx: c_int, v: i64) void {
        _ = sqlite.sqlite3_bind_int64(self.s, idx, v);
    }
    fn blob(self: Stmt, idx: c_int, v: []const u8) !void {
        try sqlite.bindBlob(self.s, idx, v);
    }
    /// True for a row, false when done.
    fn step(self: Stmt) !bool {
        const rc = sqlite.sqlite3_step(self.s);
        if (rc == sqlite.ROW) return true;
        if (rc == sqlite.DONE) return false;
        return error.SqliteStepFailed;
    }
    fn colInt(self: Stmt, col: c_int) i64 {
        return sqlite.sqlite3_column_int64(self.s, col);
    }
    fn colSlice(self: Stmt, col: c_int) []const u8 {
        return sqlite.columnSlice(self.s, col);
    }
};

fn exec(db: *sqlite.Db, sql: [:0]const u8) !void {
    try sqlite.exec(db, sql);
}

/// Runs a statement with text binds. Returns the changed row count.
fn execChanges(db: *sqlite.Db, sql: []const u8, texts: []const []const u8) !i64 {
    const s = try Stmt.init(db, sql);
    defer s.deinit();
    for (texts, 0..) |t, i| try s.text(@intCast(i + 1), t);
    _ = try s.step();
    return sqlite.sqlite3_changes(db);
}

// ── Database pass (Go store.Maintain) ───────────────────────────────────────

fn maintainDb(a: Allocator, st: *Store, p: Params) !Report {
    var rep: Report = .{};
    const db = st.db;
    try exec(db, "BEGIN IMMEDIATE");
    {
        errdefer exec(db, "ROLLBACK") catch {};
        rep.pruned_events = try pruneBeyond(db, "SELECT seq FROM events ORDER BY seq DESC LIMIT 1 OFFSET ?", "DELETE FROM events WHERE seq<=?", retain_events);
        rep.pruned_commands = try pruneBeyond(db, "SELECT rowid FROM commands ORDER BY rowid DESC LIMIT 1 OFFSET ?", "DELETE FROM commands WHERE rowid<=?", retain_commands);
        if (p.PruneNonTaskSnapshots) rep.pruned_snapshot_artifacts = try pruneNonTaskSnapshots(db);
        if (p.CompactLegacyTimelines) try compactSettledRuns(a, db, &rep);
        try exec(db, "COMMIT");
    }
    return rep;
}

fn runCheckpoint(db: *sqlite.Db, sql: []const u8, rep: *Report) bool {
    const s = Stmt.init(db, sql) catch return false;
    defer s.deinit();
    if (!(s.step() catch false)) return false;
    rep.checkpoint_busy = s.colInt(0);
    rep.checkpoint_log_frames = s.colInt(1);
    rep.checkpoint_checkpointed = s.colInt(2);
    return rep.checkpoint_busy == 0;
}

/// Reclaims SQLite freelist pages and checkpoints/truncates the WAL after all
/// table mutations (pruning, run chunk compaction, and thread auto-archiving).
/// Errors here are non-fatal so maintenance still reports completed work.
fn reclaimSpace(st: *Store, p: Params, rep: *Report, archived_any: bool, before: VacuumMetrics) void {
    const db = st.db;
    const pre = inspectVacuum(st);
    const mutated = rep.pruned_events > 0 or rep.pruned_commands > 0 or rep.pruned_snapshot_artifacts > 0 or rep.compacted_runs > 0 or archived_any;
    var did_vacuum = false;

    if (p.Vacuum) {
        // Explicit user-requested compaction: migrate legacy auto_vacuum=NONE databases
        // to INCREMENTAL and run a full VACUUM when fragmentation or mutations exist.
        if (pre.auto_vacuum != 2) {
            exec(db, "PRAGMA auto_vacuum=INCREMENTAL") catch {};
            if (exec(db, "VACUUM")) |_| {
                did_vacuum = true;
            } else |_| {}
        } else {
            if (pre.freelist_count > 0) {
                exec(db, "PRAGMA incremental_vacuum") catch {};
            }
            const mid = inspectVacuum(st);
            if (mid.freelist_count < pre.freelist_count) did_vacuum = true;
            if (mid.freelist_count > 0 or pre.reclaimable_bytes >= (1 << 20) or mutated) {
                if (exec(db, "VACUUM")) |_| {
                    did_vacuum = true;
                } else |_| {}
            }
        }
    } else {
        // Automatic / background pass: reclaim incremental free pages or run a one-time
        // VACUUM on heavily fragmented or legacy auto_vacuum=NONE databases.
        if (pre.auto_vacuum == 2) {
            if (pre.reclaimable_bytes >= auto_compact_ratio_min_bytes) {
                exec(db, "PRAGMA incremental_vacuum") catch {};
                const mid = inspectVacuum(st);
                if (mid.freelist_count < pre.freelist_count) did_vacuum = true;
                if (mid.reclaimable_bytes >= auto_compact_min_bytes) {
                    if (exec(db, "VACUUM")) |_| {
                        did_vacuum = true;
                    } else |_| {}
                }
            } else if (pre.freelist_count > 0) {
                exec(db, std.fmt.comptimePrint("PRAGMA incremental_vacuum({d})", .{vacuum_pages})) catch {};
                const mid = inspectVacuum(st);
                if (mid.freelist_count < pre.freelist_count) did_vacuum = true;
            }
        } else {
            const worthy_ratio = pre.reclaimable_bytes >= auto_compact_ratio_min_bytes and
                (p.CompactLegacyTimelines or (pre.db_bytes > 0 and pre.reclaimable_bytes *| 4 >= pre.db_bytes));
            if (pre.reclaimable_bytes >= auto_compact_min_bytes or worthy_ratio) {
                exec(db, "PRAGMA auto_vacuum=INCREMENTAL") catch {};
                if (exec(db, "VACUUM")) |_| {
                    did_vacuum = true;
                } else |_| {}
            }
        }
    }

    const want_truncate = p.Vacuum or did_vacuum or pre.wal_bytes >= (4 << 20);
    if (want_truncate) {
        if (!runCheckpoint(db, "PRAGMA wal_checkpoint(TRUNCATE)", rep)) {
            _ = runCheckpoint(db, "PRAGMA wal_checkpoint(PASSIVE)", rep);
        }
    } else {
        _ = runCheckpoint(db, "PRAGMA wal_checkpoint(PASSIVE)", rep);
    }

    const after = inspectVacuum(st);
    rep.db_bytes_before = before.db_bytes;
    rep.db_bytes_after = after.db_bytes;
    rep.wal_bytes_before = before.wal_bytes;
    rep.wal_bytes_after = after.wal_bytes;
    rep.reclaimed_pages = @max(@as(i64, 0), pre.freelist_count - after.freelist_count);
    const total_before = before.db_bytes +| before.wal_bytes;
    const total_after = after.db_bytes +| after.wal_bytes;
    rep.freed_bytes = @max(@as(i64, 0), total_before - total_after);
    rep.vacuumed = did_vacuum or rep.reclaimed_pages > 0 or (before.wal_bytes > after.wal_bytes and before.wal_bytes - after.wal_bytes >= 64 * 1024);
}

/// Keeps the `keep` newest rows. `cutoff_sql` finds the newest row to drop.
fn pruneBeyond(db: *sqlite.Db, cutoff_sql: []const u8, delete_sql: []const u8, keep: i64) !i64 {
    const cutoff: i64 = blk: {
        const s = try Stmt.init(db, cutoff_sql);
        defer s.deinit();
        s.int(1, keep);
        if (!try s.step()) return 0;
        break :blk s.colInt(0);
    };
    if (cutoff <= 0) return 0;
    const d = try Stmt.init(db, delete_sql);
    defer d.deinit();
    d.int(1, cutoff);
    _ = try d.step();
    return sqlite.sqlite3_changes(db);
}

/// Drops snapshot artifacts of ordinary agent runs that no task, review or
/// published artifact references, and clears the run's `ArtifactID` link to them.
fn pruneNonTaskSnapshots(db: *sqlite.Db) !i64 {
    try exec(db,
        \\CREATE TEMP TABLE IF NOT EXISTS maint_doomed(id TEXT PRIMARY KEY, run_id TEXT NOT NULL);
        \\DELETE FROM temp.maint_doomed;
        \\INSERT OR IGNORE INTO temp.maint_doomed(id, run_id)
        \\SELECT a.id, a.run_id FROM artifacts a JOIN runs r ON r.id = a.run_id
        \\WHERE json_extract(CAST(a.data AS TEXT),'$.Kind') = 'snapshot'
        \\  AND COALESCE(json_extract(CAST(r.data AS TEXT),'$.TaskID'), '') = ''
        \\  AND COALESCE(json_extract(CAST(r.data AS TEXT),'$.Kind'), '') = 'agent'
        \\  AND NOT EXISTS(SELECT 1 FROM published_artifacts p WHERE p.artifact_id = a.id)
        \\  AND NOT EXISTS(SELECT 1 FROM tasks tk WHERE json_extract(CAST(tk.data AS TEXT),'$.SnapshotID') = a.id OR json_extract(CAST(tk.data AS TEXT),'$.EvidenceID') = a.id)
        \\  AND NOT EXISTS(SELECT 1 FROM reviews rv WHERE json_extract(CAST(rv.data AS TEXT),'$.SnapshotID') = a.id OR json_extract(CAST(rv.data AS TEXT),'$.EvidenceID') = a.id OR json_extract(CAST(rv.data AS TEXT),'$.ArtifactID') = a.id);
        \\UPDATE runs SET data = CAST(json_set(CAST(data AS TEXT),'$.ArtifactID','') AS BLOB)
        \\WHERE id IN (SELECT run_id FROM temp.maint_doomed)
        \\  AND json_extract(CAST(data AS TEXT),'$.ArtifactID') IN (SELECT id FROM temp.maint_doomed);
    );
    const n = try execChanges(db, "DELETE FROM artifacts WHERE id IN (SELECT id FROM temp.maint_doomed)", &.{});
    try exec(db, "DROP TABLE IF EXISTS temp.maint_doomed");
    return n;
}

const settled_states = "('completed','failed','interrupted','cancelled')";
const entry_run_id = "COALESCE(NULLIF(tl.run_id,''), json_extract(CAST(tl.data AS TEXT),'$.RunID'), '')";

/// Packs the hot timeline rows of settled runs into zstd `timeline_chunks` rows.
fn compactSettledRuns(a: Allocator, db: *sqlite.Db, rep: *Report) !void {
    const Pair = struct { tid: []u8, rid: []u8 };
    var targets: std.ArrayList(Pair) = .empty;
    defer {
        for (targets.items) |t| {
            a.free(t.tid);
            a.free(t.rid);
        }
        targets.deinit(a);
    }
    {
        const s = try Stmt.init(db, "SELECT DISTINCT tl.thread_id, " ++ entry_run_id ++ " AS rid FROM timeline tl JOIN runs r ON r.id = " ++ entry_run_id ++
            " WHERE r.state IN " ++ settled_states ++ " AND " ++ entry_run_id ++ " <> '' LIMIT ?");
        defer s.deinit();
        s.int(1, compact_max_runs);
        while (try s.step()) {
            const tid = try a.dupe(u8, s.colSlice(0));
            errdefer a.free(tid);
            try targets.append(a, .{ .tid = tid, .rid = try a.dupe(u8, s.colSlice(1)) });
        }
    }
    for (targets.items) |t| {
        const packed_run = try packRun(a, db, t.tid, t.rid);
        if (packed_run.entries == 0) continue;
        rep.compacted_runs += 1;
        rep.compacted_entries += packed_run.entries;
        rep.compacted_raw_bytes += packed_run.raw_bytes;
        rep.compacted_stored_bytes += packed_run.stored_bytes;
    }
}

const Packed = struct { entries: i64 = 0, raw_bytes: i64 = 0, stored_bytes: i64 = 0 };

/// One entry line with its ordering keys. `raw` is owned.
const Line = struct { seq: i64, id: []const u8, raw: []u8 };

fn freeLines(a: Allocator, lines: *std.ArrayList(Line)) void {
    for (lines.items) |l| {
        a.free(l.raw);
        a.free(l.id);
    }
    lines.deinit(a);
}

fn lineLess(_: void, x: Line, y: Line) bool {
    if (x.seq != y.seq) return x.seq < y.seq;
    return std.mem.order(u8, x.id, y.id) == .lt;
}

const EntryMeta = struct { ID: []const u8 = "", Seq: i64 = 0, RunID: []const u8 = "" };

/// Adds one JSON entry line unless an entry with the same ID is already present.
fn addLine(a: Allocator, lines: *std.ArrayList(Line), seen: *std.StringHashMapUnmanaged(void), raw: []const u8) !void {
    const meta = std.json.parseFromSlice(EntryMeta, a, raw, .{ .ignore_unknown_fields = true }) catch return;
    defer meta.deinit();
    if (seen.contains(meta.value.ID)) return;
    const id = try a.dupe(u8, meta.value.ID);
    errdefer a.free(id);
    const dup = try a.dupe(u8, raw);
    errdefer a.free(dup);
    try lines.append(a, .{ .seq = meta.value.Seq, .id = id, .raw = dup });
    try seen.put(a, id, {});
}

/// Hot rows of one thread (or one run of it), with `Seq` taken from the row.
fn loadHotLines(a: Allocator, db: *sqlite.Db, thread_id: []const u8, run_id: ?[]const u8, lines: *std.ArrayList(Line), seen: *std.StringHashMapUnmanaged(void)) !void {
    const base = "SELECT json_set(CAST(tl.data AS TEXT),'$.Seq',tl.seq) FROM timeline tl WHERE tl.thread_id=?";
    const s = try Stmt.init(db, if (run_id != null) base ++ " AND " ++ entry_run_id ++ "=? ORDER BY tl.seq ASC" else base ++ " ORDER BY tl.seq ASC");
    defer s.deinit();
    try s.text(1, thread_id);
    if (run_id) |r| try s.text(2, r);
    while (try s.step()) try addLine(a, lines, seen, s.colSlice(0));
}

/// Lines of the `timeline_chunks` rows of one thread (or one run of it).
fn loadChunkLines(a: Allocator, db: *sqlite.Db, thread_id: []const u8, run_id: ?[]const u8, lines: *std.ArrayList(Line), seen: *std.StringHashMapUnmanaged(void)) !void {
    const base = "SELECT codec, payload FROM timeline_chunks WHERE thread_id=?";
    const s = try Stmt.init(db, if (run_id != null) base ++ " AND run_id=? ORDER BY min_seq ASC" else base ++ " ORDER BY min_seq ASC");
    defer s.deinit();
    try s.text(1, thread_id);
    if (run_id) |r| try s.text(2, r);
    while (try s.step()) {
        const codec = s.colSlice(0);
        const payload = s.colSlice(1);
        const decoded: []u8 = if (std.mem.eql(u8, codec, "zstd"))
            try c_libs.zstd.decompressAlloc(a, payload, 32 << 20)
        else
            try a.dupe(u8, payload);
        defer a.free(decoded);
        var it = std.mem.splitScalar(u8, decoded, '\n');
        while (it.next()) |line| {
            const t = std.mem.trim(u8, line, " \r\t");
            if (t.len < 2 or t[0] != '{') continue;
            try addLine(a, lines, seen, t);
        }
    }
}

fn joinLinesAlloc(a: Allocator, lines: []const Line) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    for (lines, 0..) |l, i| {
        if (i > 0) try buf.append(a, '\n');
        try buf.appendSlice(a, l.raw);
    }
    return buf.toOwnedSlice(a);
}

/// Moves the hot rows of one settled run into one chunk. A chunk that the run
/// already has is merged in. Hot rows win over chunk rows with the same ID.
fn packRun(a: Allocator, db: *sqlite.Db, thread_id: []const u8, run_id: []const u8) !Packed {
    var lines: std.ArrayList(Line) = .empty;
    defer freeLines(a, &lines);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    try loadHotLines(a, db, thread_id, run_id, &lines, &seen);
    if (lines.items.len == 0) return .{};
    try loadChunkLines(a, db, thread_id, run_id, &lines, &seen);
    std.mem.sort(Line, lines.items, {}, lineLess);

    const raw = try joinLinesAlloc(a, lines.items);
    defer a.free(raw);
    if (raw.len > max_chunk_raw_bytes) return .{};
    const compressed = try c_libs.zstd.compressAlloc(a, raw, 3);
    defer a.free(compressed);
    const use_zstd = compressed.len < raw.len;
    const payload = if (use_zstd) compressed else raw;

    _ = try execChanges(db, "DELETE FROM timeline_chunks WHERE thread_id=? AND run_id=?", &.{ thread_id, run_id });
    {
        const s = try Stmt.init(db, "INSERT INTO timeline_chunks(thread_id,run_id,min_seq,max_seq,entry_count,codec,raw_bytes,payload) VALUES(?,?,?,?,?,?,?,?)");
        defer s.deinit();
        try s.text(1, thread_id);
        try s.text(2, run_id);
        s.int(3, lines.items[0].seq);
        s.int(4, lines.items[lines.items.len - 1].seq);
        s.int(5, @intCast(lines.items.len));
        try s.text(6, if (use_zstd) "zstd" else "raw");
        s.int(7, @intCast(raw.len));
        try s.blob(8, payload);
        _ = try s.step();
    }
    const tl_alias = "DELETE FROM timeline AS tl WHERE tl.thread_id=? AND " ++ entry_run_id ++ "=?";
    _ = try execChanges(db, tl_alias, &.{ thread_id, run_id });
    return .{ .entries = @intCast(lines.items.len), .raw_bytes = @intCast(raw.len), .stored_bytes = @intCast(payload.len) };
}

/// All entry lines of one run: hot rows, chunk rows and, for an archived thread,
/// the `.karc` archive. Returns a JSON array in seq order. Caller frees.
pub fn runEntriesJsonAlloc(a: Allocator, st: *Store, run_id: []const u8) ![]u8 {
    const thread_id: []u8 = blk: {
        const s = try Stmt.init(st.db, "SELECT thread_id FROM runs WHERE id=?");
        defer s.deinit();
        try s.text(1, run_id);
        if (!try s.step()) return a.dupe(u8, "[]");
        break :blk try a.dupe(u8, s.colSlice(0));
    };
    defer a.free(thread_id);
    var lines: std.ArrayList(Line) = .empty;
    defer freeLines(a, &lines);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    try loadHotLines(a, st.db, thread_id, run_id, &lines, &seen);
    try loadChunkLines(a, st.db, thread_id, run_id, &lines, &seen);
    var arch: std.ArrayList(Line) = .empty;
    defer freeLines(a, &arch);
    try loadArchiveLines(a, st, thread_id, &arch, &seen);
    for (arch.items) |l| {
        const meta = std.json.parseFromSlice(EntryMeta, a, l.raw, .{ .ignore_unknown_fields = true }) catch continue;
        defer meta.deinit();
        if (!std.mem.eql(u8, meta.value.RunID, run_id)) continue;
        try lines.append(a, .{ .seq = l.seq, .id = try a.dupe(u8, l.id), .raw = try a.dupe(u8, l.raw) });
    }
    std.mem.sort(Line, lines.items, {}, lineLess);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    try buf.append(a, '[');
    for (lines.items, 0..) |l, i| {
        if (i > 0) try buf.append(a, ',');
        try buf.appendSlice(a, l.raw);
    }
    try buf.append(a, ']');
    return buf.toOwnedSlice(a);
}

// ── Artifact files (Go workspace.GCArtifacts) ────────────────────────────────

const GcResult = struct { deleted: i64 = 0, freed: i64 = 0 };

fn isDigest(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// Removes `<data_dir>/artifacts` files that no artifacts row references, and
/// stale `.artifact-*` temp files. Subdirectories (for example `artifacts/cua`) stay.
fn gcOrphanArtifacts(a: Allocator, st: *Store) GcResult {
    var out: GcResult = .{};
    if (std.mem.eql(u8, st.dir, ":memory:")) return out;
    const io = std.Io.Threaded.global_single_threaded.io();
    const parent = std.fs.path.join(a, &.{ st.dir, "artifacts" }) catch return out;
    defer a.free(parent);
    var dir = std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return out;
    defer dir.close(io);

    var keep: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = keep.keyIterator();
        while (it.next()) |k| a.free(k.*);
        keep.deinit(a);
    }
    {
        const s = Stmt.init(st.db, "SELECT DISTINCT json_extract(CAST(data AS TEXT),'$.Digest') FROM artifacts") catch return out;
        defer s.deinit();
        while (s.step() catch return out) {
            const d = s.colSlice(0);
            if (d.len == 0 or keep.contains(d)) continue;
            const k = a.dupe(u8, d) catch return out;
            keep.put(a, k, {}) catch {
                a.free(k);
                return out;
            };
        }
    }

    var doomed: std.ArrayList([]u8) = .empty;
    defer {
        for (doomed.items) |n| a.free(n);
        doomed.deinit(a);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .file) continue;
        const name = ent.name;
        const is_temp = std.mem.startsWith(u8, name, ".artifact-");
        if (!is_temp) {
            const digest = if (std.mem.endsWith(u8, name, ".json.zst"))
                name[0 .. name.len - ".json.zst".len]
            else if (std.mem.endsWith(u8, name, ".json"))
                name[0 .. name.len - ".json".len]
            else
                continue;
            if (!isDigest(digest) or keep.contains(digest)) continue;
        }
        const n = a.dupe(u8, name) catch break;
        doomed.append(a, n) catch {
            a.free(n);
            break;
        };
    }
    for (doomed.items) |name| {
        const size: i64 = if (dir.statFile(io, name, .{ .follow_symlinks = false })) |s| @intCast(s.size) else |_| continue;
        dir.deleteFile(io, name) catch continue;
        out.deleted += 1;
        out.freed += size;
    }
    return out;
}

// ── Auto-archive (Go runAutoArchivePass + Store.ArchiveThread) ───────────────

/// Removes `.karc-*.tmp` files that an interrupted archive write left behind.
fn cleanupStaleArchiveTemps(st: *Store) void {
    if (std.mem.eql(u8, st.dir, ":memory:")) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/archives", .{st.dir}) catch return;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const a = st.allocator;
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .file or !std.mem.startsWith(u8, ent.name, ".karc-") or !std.mem.endsWith(u8, ent.name, ".tmp")) continue;
        const n = a.dupe(u8, ent.name) catch break;
        names.append(a, n) catch {
            a.free(n);
            break;
        };
    }
    for (names.items) |n| dir.deleteFile(io, n) catch {};
}

pub fn formatIsoAlloc(a: Allocator, secs_in: i64) ![]u8 {
    const secs: u64 = if (secs_in > 0) @intCast(secs_in) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

/// Idle threads that no run, task or role holds. The thread JSON carries
/// `LastActiveAt` (the column is only set at creation), so it wins over the column.
/// A thread that this pass already moved to the cold tier has column tier "archived".
fn listCandidates(a: Allocator, st: *Store, cutoff_iso: []const u8, limit: i64) ![][]u8 {
    const sql =
        \\SELECT t.id FROM threads t
        \\JOIN projects p ON p.id = t.project_id
        \\WHERE t.storage_tier IN ('warm','hot')
        \\  AND COALESCE(NULLIF(json_extract(CAST(t.data AS TEXT),'$.LastActiveAt'),''), t.last_active_at, '') <> ''
        \\  AND COALESCE(NULLIF(json_extract(CAST(t.data AS TEXT),'$.LastActiveAt'),''), t.last_active_at, '') < ?
        \\  AND COALESCE(json_extract(CAST(t.data AS TEXT),'$.TaskID'), '') = ''
        \\  AND COALESCE(json_extract(CAST(t.data AS TEXT),'$.Role'), '') = ''
        \\  AND NOT EXISTS(SELECT 1 FROM runs r WHERE r.thread_id = t.id AND r.state IN ('queued','dispatching','running','cancelling','needs_reconcile'))
        \\  AND NOT EXISTS(SELECT 1 FROM tasks tk WHERE (tk.source_thread_id=t.id OR tk.target_thread_id=t.id OR tk.worker_thread_id=t.id) AND json_extract(CAST(tk.data AS TEXT),'$.State') IN ('queued','running','verifying','reviewing','needs_reconcile'))
        \\ORDER BY COALESCE(NULLIF(json_extract(CAST(t.data AS TEXT),'$.LastActiveAt'),''), t.last_active_at, '') ASC
        \\LIMIT ?
    ;
    const s = try Stmt.init(st.db, sql);
    defer s.deinit();
    try s.text(1, cutoff_iso);
    s.int(2, limit);
    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |id| a.free(id);
        ids.deinit(a);
    }
    while (try s.step()) try ids.append(a, try a.dupe(u8, s.colSlice(0)));
    return ids.toOwnedSlice(a);
}

fn autoArchive(a: Allocator, st: *Store, cfg: Config, now_secs: i64) ![]const []const u8 {
    const cutoff = try formatIsoAlloc(a, now_secs - cfg.auto_archive_days * 86_400);
    defer a.free(cutoff);
    const now_iso = try formatIsoAlloc(a, now_secs);
    defer a.free(now_iso);
    const ids = try listCandidates(a, st, cutoff, auto_archive_limit);
    defer a.free(ids);
    var done: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (done.items) |id| a.free(id);
        done.deinit(a);
    }
    for (ids) |id| {
        const ok = archiveThread(a, st, id, now_iso) catch false;
        if (ok) try done.append(a, id) else a.free(id);
    }
    return done.toOwnedSlice(a);
}

fn archivePathAlloc(a: Allocator, st: *Store, thread_id: []const u8, temp: bool) ![]u8 {
    return if (temp)
        std.fmt.allocPrint(a, "{s}/archives/.karc-{s}.tmp", .{ st.dir, thread_id })
    else
        std.fmt.allocPrint(a, "{s}/archives/{s}.karc", .{ st.dir, thread_id });
}

fn safeThreadId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or std.mem.indexOf(u8, id, "..") != null) return false;
    for (id) |ch| if (ch == '/' or ch == '\\' or ch == 0) return false;
    return true;
}

/// Lines of the existing cold archive of a thread, if any.
fn loadArchiveLines(a: Allocator, st: *Store, thread_id: []const u8, lines: *std.ArrayList(Line), seen: *std.StringHashMapUnmanaged(void)) !void {
    if (std.mem.eql(u8, st.dir, ":memory:") or !safeThreadId(thread_id)) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = try archivePathAlloc(a, st, thread_id, false);
    defer a.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch return;
    defer a.free(bytes);
    var decoded = try archive.decodeRangeAlloc(a, bytes, std.math.minInt(i64), std.math.maxInt(i64));
    defer {
        for (decoded.items) |l| a.free(l);
        decoded.deinit(a);
    }
    for (decoded.items) |l| try addLine(a, lines, seen, l);
}

/// Moves the timeline of one idle thread to `<data_dir>/archives/<id>.karc` and marks
/// the thread archived. The archive also holds the entries of an earlier archive.
/// The native session binding stays, so the next turn still resumes it.
/// Returns false when the thread is skipped.
fn archiveThread(a: Allocator, st: *Store, thread_id: []const u8, now_iso: []const u8) !bool {
    if (std.mem.eql(u8, st.dir, ":memory:") or !safeThreadId(thread_id)) return false;
    const io = std.Io.Threaded.global_single_threaded.io();

    var lines: std.ArrayList(Line) = .empty;
    defer freeLines(a, &lines);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    // Priority on equal IDs: hot rows, then chunks, then the earlier archive.
    try loadHotLines(a, st.db, thread_id, null, &lines, &seen);
    try loadChunkLines(a, st.db, thread_id, null, &lines, &seen);
    try loadArchiveLines(a, st, thread_id, &lines, &seen);
    std.mem.sort(Line, lines.items, {}, lineLess);

    var archive_bytes: i64 = 0;
    var digest_hex: [64]u8 = @splat('0');
    if (lines.items.len > 0) {
        const raws = try a.alloc([]const u8, lines.items.len);
        defer a.free(raws);
        const seqs = try a.alloc(i64, lines.items.len);
        defer a.free(seqs);
        for (lines.items, 0..) |l, i| {
            raws[i] = l.raw;
            seqs[i] = l.seq;
        }
        const karc = try archive.encodeArchiveAlloc(a, raws, seqs, false);
        defer a.free(karc);
        if (karc.len > max_archive_bytes) return false;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(karc, &digest, .{});
        digest_hex = std.fmt.bytesToHex(digest, .lower);
        archive_bytes = @intCast(karc.len);

        const dir_path = try std.fmt.allocPrint(a, "{s}/archives", .{st.dir});
        defer a.free(dir_path);
        try std.Io.Dir.cwd().createDirPath(io, dir_path);
        const tmp = try archivePathAlloc(a, st, thread_id, true);
        defer a.free(tmp);
        const dest = try archivePathAlloc(a, st, thread_id, false);
        defer a.free(dest);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = karc });
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), dest, io) catch |e| {
            std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
            return e;
        };
    }

    // The new archive is a superset of the hot rows, so a failed transaction loses nothing.
    const db = st.db;
    try exec(db, "BEGIN IMMEDIATE");
    errdefer exec(db, "ROLLBACK") catch {};
    _ = try execChanges(db, "DELETE FROM timeline WHERE thread_id=?", &.{thread_id});
    _ = try execChanges(db, "DELETE FROM timeline_chunks WHERE thread_id=?", &.{thread_id});
    {
        const s = try Stmt.init(db,
            \\UPDATE threads SET storage_tier='archived', archived_at=?1, archive_mode='lossless', archive_digest=?2, archive_bytes=?3,
            \\  data=CAST(json_set(CAST(data AS TEXT),'$.Archived',json('true'),'$.StorageTier','archived','$.ArchivedAt',?1,'$.ArchiveMode','lossless','$.ArchiveBytes',?3) AS BLOB)
            \\WHERE id=?4
        );
        defer s.deinit();
        try s.text(1, now_iso);
        try s.text(2, &digest_hex);
        s.int(3, archive_bytes);
        try s.text(4, thread_id);
        _ = try s.step();
    }
    _ = try execChanges(db, "UPDATE threads SET summary_json=data WHERE id=?", &.{thread_id});
    try exec(db, "COMMIT");
    return true;
}

// ── Tests ────────────────────────────────────────────────────────────────────

fn testExec(st: *Store, sql: [:0]const u8) !void {
    try sqlite.exec(st.db, sql);
}

fn countRows(st: *Store, sql: []const u8) !i64 {
    const s = try Stmt.init(st.db, sql);
    defer s.deinit();
    return if (try s.step()) s.colInt(0) else 0;
}

/// Project p1, thread "t-old" idle since 2026-01-01 with a completed run r1 (2 entries),
/// thread "t-new" active now with a completed run r2 (2 entries) and a running run r3.
fn seed(st: *Store) !void {
    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"K\",\"Path\":\"/repo\"}");
    try st.upsertThread("t-old", "p1", "/repo/a", 1, "warm", "2026-01-01T00:00:00Z", "{\"ID\":\"t-old\",\"ProjectID\":\"p1\",\"LastActiveAt\":\"2026-01-01T00:00:00Z\"}", "{}");
    try st.upsertThread("t-new", "p1", "/repo/b", 2, "warm", "2026-01-01T00:00:00Z", "{\"ID\":\"t-new\",\"ProjectID\":\"p1\",\"LastActiveAt\":\"2026-12-13T00:00:00Z\"}", "{}");
    try testExec(st,
        \\INSERT INTO runs(id,thread_id,state,ordinal,data) VALUES
        \\  ('r1','t-old','completed',1,'{"ID":"r1","Kind":"agent"}'),
        \\  ('r2','t-new','completed',1,'{"ID":"r2","Kind":"agent","ArtifactID":"art-snap"}'),
        \\  ('r3','t-new','running',2,'{"ID":"r3"}');
        \\INSERT INTO timeline(id,thread_id,seq,data,run_id) VALUES
        \\  ('e1','t-old',1,'{"ID":"e1","Kind":"input","Text":"old q","RunID":"r1"}','r1'),
        \\  ('e2','t-old',2,'{"ID":"e2","Kind":"assistant","Text":"old a","RunID":"r1"}','r1'),
        \\  ('e3','t-new',1,'{"ID":"e3","Kind":"input","Text":"new q","RunID":"r2"}','r2'),
        \\  ('e4','t-new',2,'{"ID":"e4","Kind":"assistant","Text":"new a","RunID":"r2"}','r2'),
        \\  ('e5','t-new',3,'{"ID":"e5","Kind":"input","Text":"live","RunID":"r3"}','r3');
        \\INSERT INTO artifacts(id,run_id,data) VALUES
        \\  ('art-snap','r2','{"Kind":"snapshot"}'),
        \\  ('art-keep','r3','{"Kind":"file","Digest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}');
    );
}

test "maintenance prunes events and commands beyond the retain window" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();
    try testExec(&st,
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 10005)
        \\INSERT INTO events(event_id,kind,source,thread_id,run_id,epoch,at,schema_version)
        \\  SELECT 'ev'||i,'K','test','','',0,'',1 FROM n;
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 2003)
        \\INSERT INTO commands(id,fingerprint,result) SELECT 'c'||i,'f','{}' FROM n;
    );
    var res = try run(a, &st, .{}, .{}, 0);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(i64, 5), res.db.pruned_events);
    try std.testing.expectEqual(@as(i64, 3), res.db.pruned_commands);
    try std.testing.expectEqual(retain_events, try countRows(&st, "SELECT COUNT(*) FROM events"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(&st, "SELECT COUNT(*) FROM commands WHERE id='c2003'"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(&st, "SELECT COUNT(*) FROM commands WHERE id='c3'"));
}

test "maintenance compacts settled runs into chunks and the readers still see them" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();
    try seed(&st);
    var res = try run(a, &st, .{}, .{ .CompactLegacyTimelines = true, .PruneNonTaskSnapshots = true }, 0);
    defer res.deinit(a);
    // r1 and r2 are settled; r3 still runs and keeps its hot row.
    try std.testing.expectEqual(@as(i64, 2), res.db.compacted_runs);
    try std.testing.expectEqual(@as(i64, 4), res.db.compacted_entries);
    try std.testing.expectEqual(@as(i64, 1), try countRows(&st, "SELECT COUNT(*) FROM timeline"));
    try std.testing.expectEqual(@as(i64, 2), try countRows(&st, "SELECT COUNT(*) FROM timeline_chunks"));
    // The snapshot of the non-task agent run r2 goes, and r2 drops its link to it.
    try std.testing.expectEqual(@as(i64, 1), res.db.pruned_snapshot_artifacts);
    try std.testing.expectEqual(@as(i64, 1), try countRows(&st, "SELECT COUNT(*) FROM runs WHERE id='r2' AND json_extract(CAST(data AS TEXT),'$.ArtifactID')=''"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(&st, "SELECT COUNT(*) FROM artifacts"));

    const page = try st.queryThreadTimelinePageAlloc("t-new", 0, 0, 50);
    defer a.free(page.entries_json);
    for ([_][]const u8{ "new q", "new a", "live" }) |want| try std.testing.expect(std.mem.indexOf(u8, page.entries_json, want) != null);

    const r2 = try runEntriesJsonAlloc(a, &st, "r2");
    defer a.free(r2);
    const qi = std.mem.indexOf(u8, r2, "new q") orelse return error.MissingEntry;
    const ai = std.mem.indexOf(u8, r2, "new a") orelse return error.MissingEntry;
    try std.testing.expect(qi < ai);
    try std.testing.expect(std.mem.indexOf(u8, r2, "live") == null);

    // A second pass finds nothing new to compact.
    var again = try run(a, &st, .{}, .{ .CompactLegacyTimelines = true }, 0);
    defer again.deinit(a);
    try std.testing.expectEqual(@as(i64, 0), again.db.compacted_runs);
}

test "maintenance archives idle threads to .karc and removes orphan artifact files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var st = try Store.open(a, dir);
    defer st.close();
    try seed(&st);

    const keep_digest = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const orphan_digest = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    try tmp.dir.createDirPath(io, "artifacts/cua");
    try tmp.dir.writeFile(io, .{ .sub_path = "artifacts/" ++ keep_digest ++ ".json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "artifacts/" ++ orphan_digest ++ ".json.zst", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "artifacts/notes.txt", .data = "x" });
    try tmp.dir.createDirPath(io, "archives");
    try tmp.dir.writeFile(io, .{ .sub_path = "archives/.karc-stale.tmp", .data = "x" });

    // 2026-12-13T00:00:00Z: t-old is idle for 346 days, t-new is active and runs r3.
    const now: i64 = 1_797_120_000;
    var res = try run(a, &st, .{ .auto_archive_days = 14 }, .{ .RunAutoArchive = true }, now);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(i64, 1), res.auto_archived_threads);
    try std.testing.expectEqualStrings("t-old", res.archived_ids[0]);
    try std.testing.expectEqual(@as(i64, 1), res.artifacts_deleted);
    try std.testing.expectEqual(@as(i64, 5), res.artifacts_freed_bytes);
    _ = try tmp.dir.statFile(io, "artifacts/" ++ keep_digest ++ ".json", .{});
    _ = try tmp.dir.statFile(io, "artifacts/notes.txt", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "archives/.karc-stale.tmp", .{}));

    _ = try tmp.dir.statFile(io, "archives/t-old.karc", .{});
    try std.testing.expectEqual(@as(i64, 0), try countRows(&st, "SELECT COUNT(*) FROM timeline WHERE thread_id='t-old'"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(&st,
        \\SELECT COUNT(*) FROM threads WHERE id='t-old' AND storage_tier='archived' AND archive_bytes>0
        \\  AND json_extract(CAST(data AS TEXT),'$.Archived')=1 AND json_extract(CAST(data AS TEXT),'$.StorageTier')='archived'
    ));
    const page = try st.queryThreadTimelinePageAlloc("t-old", 0, 0, 50);
    defer a.free(page.entries_json);
    try std.testing.expect(std.mem.indexOf(u8, page.entries_json, "old q") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.entries_json, "old a") != null);
    const r1 = try runEntriesJsonAlloc(a, &st, "r1");
    defer a.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "old a") != null);
    // New entries continue after the archived ones.
    try std.testing.expectEqual(@as(i64, 3), st.nextTimelineSeq("t-old"));

    // The thread is in the cold tier now: the next pass leaves it alone.
    var again = try run(a, &st, .{ .auto_archive_days = 14 }, .{ .RunAutoArchive = true }, now);
    defer again.deinit(a);
    try std.testing.expectEqual(@as(i64, 0), again.auto_archived_threads);
}

test "maintenance reads the storage policy from settings" {
    const a = std.testing.allocator;
    const c1 = Config.fromSettingsJson(a, "{\"settings\":{\"storage\":{\"auto_archive_days\":30,\"disable_auto_archive\":true}}}");
    try std.testing.expectEqual(@as(i64, 30), c1.auto_archive_days);
    try std.testing.expect(c1.disable_auto_archive);
    const c2 = Config.fromSettingsJson(a, "{\"storage\":{\"auto_archive_days\":0}}");
    try std.testing.expectEqual(@as(i64, 14), c2.auto_archive_days);
    const c3 = Config.fromSettingsJson(a, "not json");
    try std.testing.expectEqual(@as(i64, 14), c3.auto_archive_days);
}
