//! SQLite WAL Store + 6-Domain SegmentCache (Zero-Double-Serde Snapshot Engine).
//! - Direct C-ABI `sqlite3.c`: 0 intermediate Go/Zig structs when serving Snapshot domains!
//! - Tracks per-domain monotonic `rev: u64` + pre-assembled raw JSON array byte slices.
//! - Serves BOTH legacy v1 full JSON Snapshot AND v2 `RawSegments` (skipping unchanged domains).
const std = @import("std");
const shared = @import("shared");
const sqlite = @import("../c_libs.zig").sqlite;
const migrations = @import("migrations.zig");
const Allocator = std.mem.Allocator;

pub const DomainSlot = struct {
    rev: u64 = 1,
    valid: bool = false,
    bytes: []u8 = &.{},

    pub fn invalidate(self: *DomainSlot, a: Allocator) void {
        self.rev += 1;
        if (self.bytes.len > 0) a.free(self.bytes);
        self.bytes = &.{};
        self.valid = false;
    }

    pub fn deinit(self: *DomainSlot, a: Allocator) void {
        if (self.bytes.len > 0) a.free(self.bytes);
        self.bytes = &.{};
        self.valid = false;
    }
};

/// 6-Domain Snapshot SegmentCache:
///   [0] projects, [1] threads, [2] runs, [3] approvals, [4] tasks, [5] browser_rev (scalar)
pub const SegmentCache = struct {
    projects: DomainSlot = .{},
    threads: DomainSlot = .{},
    runs: DomainSlot = .{},
    approvals: DomainSlot = .{},
    tasks: DomainSlot = .{},
    browser_rev: u64 = 0,

    pub fn deinit(self: *SegmentCache, a: Allocator) void {
        self.projects.deinit(a);
        self.threads.deinit(a);
        self.runs.deinit(a);
        self.approvals.deinit(a);
        self.tasks.deinit(a);
    }

    pub fn revs(self: *const SegmentCache) [6]u64 {
        return .{
            self.projects.rev,
            self.threads.rev,
            self.runs.rev,
            self.approvals.rev,
            self.tasks.rev,
            self.browser_rev,
        };
    }
};

pub const Store = struct {
    allocator: Allocator,
    db: *sqlite.Db,
    dir: []u8,
    cache: SegmentCache = .{},
    rb: shared.json_raw.RawBuilder = .{},

    pub fn open(a: Allocator, dir: []const u8) !Store {
        const dir_copy = try a.dupe(u8, dir);
        errdefer a.free(dir_copy);

        const is_mem = std.mem.eql(u8, dir, ":memory:");
        const db_path = if (is_mem)
            try a.dupeSentinel(u8, ":memory:", 0)
        else blk: {
            const p = try std.fs.path.join(a, &.{ dir, "kephal.sqlite" });
            defer a.free(p);
            break :blk try a.dupeSentinel(u8, p, 0);
        };
        defer a.free(db_path);

        var db: ?*sqlite.Db = null;
        const flags = sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE | sqlite.OPEN_URI | sqlite.OPEN_FULLMUTEX;
        if (sqlite.sqlite3_open_v2(db_path.ptr, &db, flags, null) != sqlite.OK or db == null) {
            if (db) |d| _ = sqlite.sqlite3_close_v2(d);
            return error.SqliteOpenFailed;
        }
        errdefer _ = sqlite.sqlite3_close_v2(db.?);
        _ = sqlite.sqlite3_busy_timeout(db.?, 10_000);

        const backup_dir: ?[]u8 = if (is_mem) null else try std.fs.path.join(a, &.{ dir, "backups" });
        defer if (backup_dir) |b| a.free(b);
        try migrations.migrate(db.?, a, backup_dir);

        return .{
            .allocator = a,
            .db = db.?,
            .dir = dir_copy,
        };
    }

    pub fn close(self: *Store) void {
        self.cache.deinit(self.allocator);
        self.rb.deinit(self.allocator);
        _ = sqlite.sqlite3_close_v2(self.db);
        self.allocator.free(self.dir);
    }

    pub fn maxEventSeq(self: *Store) !i64 {
        const sql = "SELECT COALESCE(MAX(seq),0) FROM events";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) return sqlite.sqlite3_column_int64(stmt.?, 0);
        return 0;
    }

    pub fn emitEvent(self: *Store, kind: []const u8, source: []const u8, thread_id: []const u8, run_id: []const u8, epoch: i64, entry_seq: ?i64) !i64 {
        var id_raw: [12]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&id_raw) catch @memset(&id_raw, 0x33);
        const event_id = std.fmt.bytesToHex(id_raw, .lower);
        var at_buf: [32]u8 = undefined;
        const now_ms = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
        const at = std.fmt.bufPrint(&at_buf, "{d}", .{now_ms}) catch "0";

        const sql = "INSERT INTO events(event_id,kind,source,thread_id,run_id,epoch,at,schema_version,entry_seq) VALUES(?,?,?,?,?,?,?,1,?)";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, &event_id);
        try sqlite.bindText(stmt.?, 2, kind);
        try sqlite.bindText(stmt.?, 3, source);
        try sqlite.bindText(stmt.?, 4, thread_id);
        try sqlite.bindText(stmt.?, 5, run_id);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 6, epoch);
        try sqlite.bindText(stmt.?, 7, at);
        if (entry_seq) |es| {
            _ = sqlite.sqlite3_bind_int64(stmt.?, 8, es);
        } else {
            _ = sqlite.sqlite3_bind_null(stmt.?, 8);
        }
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        return sqlite.sqlite3_last_insert_rowid(self.db);
    }

    /// Raw-JSON array query helper: reads single BLOB/TEXT column straight into `[]u8`
    /// with ZERO JSON unmarshal and ZERO reflection marshal!
    fn queryRawJsonArray(self: *Store, sql: []const u8, binds: []const []const u8) ![]u8 {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        for (binds, 0..) |b, i| {
            try sqlite.bindText(stmt.?, @intCast(i + 1), b);
        }
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        try rb.beginArray(self.allocator);
        var first = true;
        while (true) {
            const rc = sqlite.sqlite3_step(stmt.?);
            if (rc == sqlite.ROW) {
                const raw = sqlite.columnSlice(stmt.?, 0);
                if (raw.len > 0) try rb.appendArrayRawItem(self.allocator, &first, raw);
            } else if (rc == sqlite.DONE) {
                break;
            } else {
                return error.SqliteStepFailed;
            }
        }
        try rb.endArray(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    // ── Write Primitives (auto-invalidate exact SegmentCache domain) ─────────

    pub fn upsertProject(self: *Store, id: []const u8, path: []const u8, json_data: []const u8) !void {
        const sql = "INSERT INTO projects(id,path,data) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET path=excluded.path, data=excluded.data";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        try sqlite.bindText(stmt.?, 2, path);
        try sqlite.bindBlob(stmt.?, 3, json_data);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        self.cache.projects.invalidate(self.allocator);
    }

    pub fn upsertThread(self: *Store, id: []const u8, project_id: []const u8, worktree: []const u8, ordinal: i64, storage_tier: []const u8, last_active_at: []const u8, json_data: []const u8, summary_json: []const u8) !void {
        const sql =
            \\INSERT INTO threads(id,project_id,worktree,ordinal,storage_tier,last_active_at,data,summary_json) VALUES(?,?,?,?,?,?,?,?)
            \\ON CONFLICT(id) DO UPDATE SET
            \\  worktree=excluded.worktree,
            \\  ordinal=excluded.ordinal,
            \\  storage_tier=excluded.storage_tier,
            \\  last_active_at=CASE WHEN excluded.last_active_at<>'' THEN excluded.last_active_at ELSE threads.last_active_at END,
            \\  data=excluded.data,
            \\  summary_json=excluded.summary_json
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        try sqlite.bindText(stmt.?, 2, project_id);
        try sqlite.bindText(stmt.?, 3, worktree);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 4, ordinal);
        try sqlite.bindText(stmt.?, 5, if (storage_tier.len > 0) storage_tier else "warm");
        try sqlite.bindText(stmt.?, 6, last_active_at);
        try sqlite.bindBlob(stmt.?, 7, json_data);
        try sqlite.bindBlob(stmt.?, 8, summary_json);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        self.cache.threads.invalidate(self.allocator);
    }

    pub fn upsertRun(self: *Store, id: []const u8, thread_id: []const u8, state: []const u8, ordinal: i64, json_data: []const u8, summary_json: []const u8) !void {
        const sql =
            \\INSERT INTO runs(id,thread_id,state,ordinal,data,summary_json) VALUES(?,?,?,?,?,?)
            \\ON CONFLICT(id) DO UPDATE SET state=excluded.state, ordinal=excluded.ordinal, data=excluded.data, summary_json=excluded.summary_json
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        try sqlite.bindText(stmt.?, 2, thread_id);
        try sqlite.bindText(stmt.?, 3, state);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 4, ordinal);
        try sqlite.bindBlob(stmt.?, 5, json_data);
        try sqlite.bindBlob(stmt.?, 6, summary_json);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        self.cache.runs.invalidate(self.allocator);
    }

    pub fn upsertTimelineEntry(self: *Store, id: []const u8, thread_id: []const u8, run_id: []const u8, seq: i64, json_data: []const u8) !void {
        const sql =
            \\INSERT INTO timeline(id,thread_id,seq,data,run_id) VALUES(?,?,?,?,?)
            \\ON CONFLICT(id) DO UPDATE SET seq=excluded.seq, data=excluded.data, run_id=excluded.run_id
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        try sqlite.bindText(stmt.?, 2, thread_id);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 3, seq);
        try sqlite.bindBlob(stmt.?, 4, json_data);
        try sqlite.bindText(stmt.?, 5, run_id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
    }

    pub fn nextTimelineSeq(self: *Store, thread_id: []const u8) i64 {
        const sql = "SELECT COALESCE(MAX(seq),0)+1 FROM timeline WHERE thread_id=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return 1;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        sqlite.bindText(stmt.?, 1, thread_id) catch return 1;
        if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) return sqlite.sqlite3_column_int64(stmt.?, 0);
        return 1;
    }

    fn querySingleBlobAlloc(self: *Store, sql: []const u8, key: []const u8) !?[]u8 {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, key);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.ROW) return null;
        return try self.allocator.dupe(u8, sqlite.columnSlice(stmt.?, 0));
    }

    pub fn getProjectJsonAlloc(self: *Store, id: []const u8) !?[]u8 {
        return self.querySingleBlobAlloc("SELECT data FROM projects WHERE id=? LIMIT 1", id);
    }

    pub fn findProjectByPathAlloc(self: *Store, path: []const u8) !?[]u8 {
        return self.querySingleBlobAlloc("SELECT data FROM projects WHERE path=? LIMIT 1", path);
    }

    pub fn getThreadJsonAlloc(self: *Store, id: []const u8) !?[]u8 {
        return self.querySingleBlobAlloc("SELECT data FROM threads WHERE id=? LIMIT 1", id);
    }

    pub fn getRunJsonAlloc(self: *Store, id: []const u8) !?[]u8 {
        return self.querySingleBlobAlloc("SELECT data FROM runs WHERE id=? LIMIT 1", id);
    }

    pub fn updateProjectJson(self: *Store, id: []const u8, json_data: []const u8) !void {
        const sql = "UPDATE projects SET data=? WHERE id=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindBlob(stmt.?, 1, json_data);
        try sqlite.bindText(stmt.?, 2, id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        self.cache.projects.invalidate(self.allocator);
    }

    pub fn updateThreadJson(self: *Store, id: []const u8, json_data: []const u8) !void {
        const sql = "UPDATE threads SET data=?, summary_json=? WHERE id=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindBlob(stmt.?, 1, json_data);
        try sqlite.bindBlob(stmt.?, 2, json_data);
        try sqlite.bindText(stmt.?, 3, id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        self.cache.threads.invalidate(self.allocator);
    }

    pub fn updateRunJson(self: *Store, id: []const u8, state: []const u8, json_data: []const u8) !void {
        const sql = "UPDATE runs SET state=?, data=?, summary_json=? WHERE id=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, state);
        try sqlite.bindBlob(stmt.?, 2, json_data);
        try sqlite.bindBlob(stmt.?, 3, json_data);
        try sqlite.bindText(stmt.?, 4, id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        self.cache.runs.invalidate(self.allocator);
    }

    fn execDeleteBind(self: *Store, sql: []const u8, binds: []const []const u8) void {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        for (binds, 0..) |b, i| {
            sqlite.bindText(stmt.?, @intCast(i + 1), b) catch return;
        }
        _ = sqlite.sqlite3_step(stmt.?);
    }

    /// Remove a single thread and all its child SQLite records (matching Go `DeleteThread`).
    pub fn deleteThread(self: *Store, id: []const u8) !void {
        const exists = try self.getThreadJsonAlloc(id);
        if (exists) |buf| self.allocator.free(buf) else return error.NotFound;

        self.execDeleteBind("DELETE FROM mailbox_notes WHERE sender_thread_id=? OR target_thread_id=?", &.{ id, id });
        self.execDeleteBind("DELETE FROM messages WHERE sender_thread_id=? OR target_thread_id=?", &.{ id, id });
        self.execDeleteBind("DELETE FROM reviews WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)", &.{id});
        self.execDeleteBind("DELETE FROM tasks WHERE source_thread_id=? OR target_thread_id=? OR worker_thread_id=?", &.{ id, id, id });
        self.execDeleteBind("DELETE FROM published_artifacts WHERE thread_id=?", &.{id});
        self.execDeleteBind("DELETE FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)", &.{id});
        self.execDeleteBind("DELETE FROM approvals WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)", &.{id});
        self.execDeleteBind("DELETE FROM outbox WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?)", &.{id});
        self.execDeleteBind("DELETE FROM leases WHERE thread_id=? OR run_id IN (SELECT id FROM runs WHERE thread_id=?)", &.{ id, id });
        self.execDeleteBind("DELETE FROM timeline WHERE thread_id=?", &.{id});
        self.execDeleteBind("DELETE FROM timeline_chunks WHERE thread_id=?", &.{id});
        self.execDeleteBind("DELETE FROM run_usage WHERE thread_id=? OR run_id IN (SELECT id FROM runs WHERE thread_id=?)", &.{ id, id });
        self.execDeleteBind("DELETE FROM thread_blobs WHERE thread_id=?", &.{id});
        self.execDeleteBind("DELETE FROM runs WHERE thread_id=?", &.{id});
        self.execDeleteBind("DELETE FROM threads WHERE id=?", &.{id});

        self.cache.threads.invalidate(self.allocator);
        self.cache.runs.invalidate(self.allocator);
        self.cache.approvals.invalidate(self.allocator);
        self.cache.tasks.invalidate(self.allocator);
    }

    /// Remove a project and all its associated threads from SQLite (never touches files on disk).
    pub fn deleteProject(self: *Store, id: []const u8) !void {
        const exists = try self.getProjectJsonAlloc(id);
        if (exists) |buf| self.allocator.free(buf) else return error.NotFound;

        var tids: std.ArrayList([]u8) = .empty;
        defer {
            for (tids.items) |t| self.allocator.free(t);
            tids.deinit(self.allocator);
        }
        const sql = "SELECT id FROM threads WHERE project_id=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK) {
            defer _ = sqlite.sqlite3_finalize(stmt.?);
            sqlite.bindText(stmt.?, 1, id) catch {};
            while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                const tid = sqlite.columnSlice(stmt.?, 0);
                if (tid.len > 0) try tids.append(self.allocator, try self.allocator.dupe(u8, tid));
            }
        }
        for (tids.items) |tid| {
            self.deleteThread(tid) catch {};
        }
        self.execDeleteBind("DELETE FROM projects WHERE id=?", &.{id});
        self.cache.projects.invalidate(self.allocator);
    }

    /// Find an existing unstarted empty thread (0 runs, 0 timeline entries, empty ProviderID/Draft)
    /// for a project so repeated "New session" clicks do not accumulate ghost placeholder rows.
    pub fn findReusableEmptyThreadJsonAlloc(self: *Store, project_id: []const u8) !?[]u8 {
        const sql =
            \\SELECT t.data FROM threads t
            \\WHERE t.project_id=?
            \\  AND COALESCE(json_extract(t.data,'$.ProviderID'),'')=''
            \\  AND COALESCE(json_extract(t.data,'$.Draft'),'')=''
            \\  AND COALESCE(json_extract(t.data,'$.Archived'),0)=0
            \\  AND NOT EXISTS (SELECT 1 FROM runs r WHERE r.thread_id=t.id)
            \\  AND NOT EXISTS (SELECT 1 FROM timeline tl WHERE tl.thread_id=t.id)
            \\  AND NOT EXISTS (SELECT 1 FROM timeline_chunks tc WHERE tc.thread_id=t.id)
            \\ORDER BY t.ordinal DESC LIMIT 1
        ;
        return self.querySingleBlobAlloc(sql, project_id);
    }

    /// Sweep orphan unstarted empty placeholder threads on daemon startup (0 runs, 0 timeline,
    /// no ProviderID, no Draft, not archived) so aborted/uncreated sessions never linger forever.
    pub fn pruneUnstartedThreads(self: *Store) void {
        var tids: std.ArrayList([]u8) = .empty;
        defer {
            for (tids.items) |t| self.allocator.free(t);
            tids.deinit(self.allocator);
        }
        const sql =
            \\SELECT t.id FROM threads t
            \\WHERE COALESCE(json_extract(t.data,'$.ProviderID'),'')=''
            \\  AND COALESCE(json_extract(t.data,'$.Draft'),'')=''
            \\  AND COALESCE(json_extract(t.data,'$.Archived'),0)=0
            \\  AND NOT EXISTS (SELECT 1 FROM runs r WHERE r.thread_id=t.id)
            \\  AND NOT EXISTS (SELECT 1 FROM timeline tl WHERE tl.thread_id=t.id)
            \\  AND NOT EXISTS (SELECT 1 FROM timeline_chunks tc WHERE tc.thread_id=t.id)
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            const tid = sqlite.columnSlice(stmt.?, 0);
            if (tid.len > 0) tids.append(self.allocator, self.allocator.dupe(u8, tid) catch continue) catch {};
        }
        for (tids.items) |tid| {
            self.deleteThread(tid) catch {};
        }
    }

    /// Idempotent command receipt lookup. Returns null if command ID has not executed yet.
    pub fn lookupCommandReceipt(self: *Store, id: []const u8, fingerprint: []const u8) !?[]u8 {
        const sql = "SELECT fingerprint, result FROM commands WHERE id=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.ROW) return null;
        const fp = sqlite.columnSlice(stmt.?, 0);
        if (!std.mem.eql(u8, fp, fingerprint)) return error.CommandConflict;
        return try self.allocator.dupe(u8, sqlite.columnSlice(stmt.?, 1));
    }

    pub fn saveCommandReceipt(self: *Store, id: []const u8, fingerprint: []const u8, result: []const u8) !void {
        const sql = "INSERT OR IGNORE INTO commands(id,fingerprint,result) VALUES(?,?,?)";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        try sqlite.bindText(stmt.?, 2, fingerprint);
        try sqlite.bindBlob(stmt.?, 3, result);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
    }

    // ── Cached 6-Domain Segment Readers (Zero Unmarshal / Zero Reflect) ──────

    pub fn cachedProjects(self: *Store) ![]const u8 {
        if (!self.cache.projects.valid) {
            self.cache.projects.bytes = try self.queryRawJsonArray(
                "SELECT data FROM projects WHERE id!='__dag_headless__' ORDER BY path",
                &.{},
            );
            self.cache.projects.valid = true;
        }
        return self.cache.projects.bytes;
    }

    /// Read up to `max_parts` user `"input"` messages from a thread's timeline in chronological order,
    /// joined by `\n` (matching Go `backend/internal/app/title.go:278-289`).
    pub fn queryFirstUserInputsAlloc(self: *Store, thread_id: []const u8, max_parts: usize) ![]u8 {
        if (thread_id.len == 0 or max_parts == 0) return self.allocator.dupe(u8, "");
        const sql =
            \\SELECT COALESCE(json_extract(CAST(data AS TEXT),'$.Text'),'')
            \\FROM timeline
            \\WHERE thread_id=?
            \\  AND COALESCE(json_extract(CAST(data AS TEXT),'$.Kind'),'')='input'
            \\ORDER BY seq ASC
            \\LIMIT 16
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, thread_id);
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        var count: usize = 0;
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW and count < max_parts) {
            const raw = sqlite.columnSlice(stmt.?, 0);
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (count > 0) try buf.append(self.allocator, '\n');
            try buf.appendSlice(self.allocator, trimmed);
            count += 1;
        }
        return buf.toOwnedSlice(self.allocator);
    }

    pub fn cachedThreads(self: *Store) ![]const u8 {
        if (!self.cache.threads.valid) {
            // Matches Go `backend/internal/store/queries.go:432-435`
            self.cache.threads.bytes = try self.queryRawJsonArray(
                \\SELECT COALESCE(t.summary_json, t.data) FROM threads t
                \\WHERE COALESCE(json_extract(CAST(t.data AS TEXT),'$.Role'),'') NOT IN ('dag-node','dag-node-readonly')
                \\ORDER BY t.ordinal DESC
                ,
                &.{},
            );
            self.cache.threads.valid = true;
        }
        return self.cache.threads.bytes;
    }

    pub fn cachedRuns(self: *Store) ![]const u8 {
        if (!self.cache.runs.valid) {
            self.cache.runs.bytes = try self.queryRawJsonArray(
                "SELECT COALESCE(summary_json, data) FROM runs ORDER BY ordinal DESC LIMIT 256",
                &.{},
            );
            self.cache.runs.valid = true;
        }
        return self.cache.runs.bytes;
    }

    pub fn cachedApprovals(self: *Store) ![]const u8 {
        if (!self.cache.approvals.valid) {
            self.cache.approvals.bytes = try self.queryRawJsonArray(
                "SELECT data FROM approvals WHERE state='pending' ORDER BY id",
                &.{},
            );
            self.cache.approvals.valid = true;
        }
        return self.cache.approvals.bytes;
    }

    pub fn cachedTasks(self: *Store) ![]const u8 {
        if (!self.cache.tasks.valid) {
            self.cache.tasks.bytes = try self.queryRawJsonArray(
                "SELECT COALESCE(summary_json, data) FROM tasks ORDER BY ordinal DESC LIMIT 64",
                &.{},
            );
            self.cache.tasks.valid = true;
        }
        return self.cache.tasks.bytes;
    }

    pub fn queryThreadTimelineRaw(self: *Store, thread_id: []const u8, after_seq: i64, limit: i64) ![]u8 {
        if (thread_id.len == 0) return self.allocator.dupe(u8, "[]");
        const sql = if (after_seq > 0)
            "SELECT data FROM timeline WHERE thread_id=? AND seq>? ORDER BY seq ASC LIMIT ?"
        else
            "SELECT data FROM (SELECT seq, data FROM timeline WHERE thread_id=? ORDER BY seq DESC LIMIT ?) ORDER BY seq ASC";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, thread_id);
        if (after_seq > 0) {
            _ = sqlite.sqlite3_bind_int64(stmt.?, 2, after_seq);
            _ = sqlite.sqlite3_bind_int64(stmt.?, 3, limit);
        } else {
            _ = sqlite.sqlite3_bind_int64(stmt.?, 2, limit);
        }
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        try rb.beginArray(self.allocator);
        var first = true;
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            try rb.appendArrayRawItem(self.allocator, &first, sqlite.columnSlice(stmt.?, 0));
        }
        try rb.endArray(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    /// Assemble full v1 JSON Snapshot straight from cached raw byte segments (0 Unmarshal / 0 reflect Marshal!).
    pub fn buildSnapshotV1JsonAlloc(self: *Store, thread_id: []const u8, after_seq: i64) ![]u8 {
        const cutoff = try self.maxEventSeq();
        const projects = try self.cachedProjects();
        const threads = try self.cachedThreads();
        const runs = try self.cachedRuns();
        const approvals = try self.cachedApprovals();
        const tasks = try self.cachedTasks();
        const timeline = try self.queryThreadTimelineRaw(thread_id, after_seq, 240);
        defer self.allocator.free(timeline);

        self.rb.reset(self.allocator);
        var first = true;
        try self.rb.beginObject(self.allocator);
        try self.rb.fieldInt(self.allocator, &first, "CutoffSeq", cutoff);
        try self.rb.fieldInt(self.allocator, &first, "BrowserRevision", self.cache.browser_rev);
        try self.rb.fieldRaw(self.allocator, &first, "Projects", projects);
        try self.rb.fieldRaw(self.allocator, &first, "Threads", threads);
        try self.rb.fieldRaw(self.allocator, &first, "Runs", runs);
        try self.rb.fieldRaw(self.allocator, &first, "Timeline", timeline);
        try self.rb.fieldBool(self.allocator, &first, "TimelineDelta", after_seq > 0);
        try self.rb.fieldRaw(self.allocator, &first, "Approvals", approvals);
        try self.rb.fieldBool(self.allocator, &first, "HasOlder", false);
        try self.rb.fieldRaw(self.allocator, &first, "Tasks", tasks);
        try self.rb.endObject(self.allocator);
        return self.allocator.dupe(u8, self.rb.bytes());
    }

    /// Assemble v2 `RawSegments` binary payload: skips any domain whose rev matches `known_revs`!
    pub fn buildSnapshotV2SegmentsAlloc(self: *Store, thread_id: []const u8, after_seq: i64, known_revs: [6]u64) ![]u8 {
        const cutoff = try self.maxEventSeq();
        var enc: shared.frame.RawSegmentsEncoder = .{};
        defer enc.deinit(self.allocator);
        try enc.begin(self.allocator, cutoff, self.cache.browser_rev);

        if (known_revs[0] != self.cache.projects.rev) {
            try enc.addSegment(self.allocator, .{ .domain = .projects, .rev = self.cache.projects.rev, .bytes = try self.cachedProjects() });
        }
        if (known_revs[1] != self.cache.threads.rev) {
            try enc.addSegment(self.allocator, .{ .domain = .threads, .rev = self.cache.threads.rev, .bytes = try self.cachedThreads() });
        }
        if (known_revs[2] != self.cache.runs.rev) {
            try enc.addSegment(self.allocator, .{ .domain = .runs, .rev = self.cache.runs.rev, .bytes = try self.cachedRuns() });
        }
        if (known_revs[3] != self.cache.approvals.rev) {
            try enc.addSegment(self.allocator, .{ .domain = .approvals, .rev = self.cache.approvals.rev, .bytes = try self.cachedApprovals() });
        }
        if (known_revs[4] != self.cache.tasks.rev) {
            try enc.addSegment(self.allocator, .{ .domain = .tasks, .rev = self.cache.tasks.rev, .bytes = try self.cachedTasks() });
        }
        if (thread_id.len > 0) {
            const tl = try self.queryThreadTimelineRaw(thread_id, after_seq, 240);
            defer self.allocator.free(tl);
            try enc.addSegment(self.allocator, .{
                .domain = .timeline,
                .flags = .{ .delta = after_seq > 0 },
                .rev = @intCast(@max(0, cutoff)),
                .bytes = tl,
            });
        }
        return self.allocator.dupe(u8, enc.finish());
    }

    pub fn queryEventsRawJsonAlloc(self: *Store, after: i64) ![]u8 {
        const sql = "SELECT seq,event_id,kind,source,thread_id,run_id,epoch,at,schema_version FROM events WHERE seq>? ORDER BY seq LIMIT 256";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 1, after);

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        try rb.beginArray(self.allocator);
        var af = true;
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            if (!af) try rb.appendByte(self.allocator, ',') else af = false;
            var f = true;
            try rb.beginObject(self.allocator);
            try rb.fieldInt(self.allocator, &f, "seq", sqlite.sqlite3_column_int64(stmt.?, 0));
            try rb.fieldString(self.allocator, &f, "event_id", sqlite.columnSlice(stmt.?, 1));
            try rb.fieldString(self.allocator, &f, "kind", sqlite.columnSlice(stmt.?, 2));
            try rb.fieldString(self.allocator, &f, "source", sqlite.columnSlice(stmt.?, 3));
            try rb.fieldString(self.allocator, &f, "thread_id", sqlite.columnSlice(stmt.?, 4));
            try rb.fieldString(self.allocator, &f, "run_id", sqlite.columnSlice(stmt.?, 5));
            try rb.fieldInt(self.allocator, &f, "execution_epoch", sqlite.sqlite3_column_int64(stmt.?, 6));
            try rb.fieldString(self.allocator, &f, "timestamp", sqlite.columnSlice(stmt.?, 7));
            try rb.fieldInt(self.allocator, &f, "schema_version", sqlite.sqlite3_column_int64(stmt.?, 8));
            try rb.endObject(self.allocator);
        }
        try rb.endArray(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    /// Resolve a workspace directory path from thread worktree or project path in SQLite.
    pub fn resolveWorkspaceDirAlloc(self: *Store, project_id: []const u8, thread_id: []const u8) !?[]u8 {
        var pid_owned: ?[]u8 = null;
        defer if (pid_owned) |p| self.allocator.free(p);
        var pid = project_id;

        if (thread_id.len > 0) {
            const sql = "SELECT COALESCE(worktree,''), COALESCE(project_id,'') FROM threads WHERE id=? LIMIT 1";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK) {
                defer _ = sqlite.sqlite3_finalize(stmt.?);
                try sqlite.bindText(stmt.?, 1, thread_id);
                if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                    const wt = sqlite.columnSlice(stmt.?, 0);
                    if (wt.len > 0) return try self.allocator.dupe(u8, wt);
                    const tpid = sqlite.columnSlice(stmt.?, 1);
                    if (pid.len == 0 and tpid.len > 0) {
                        pid_owned = try self.allocator.dupe(u8, tpid);
                        pid = pid_owned.?;
                    }
                }
            }
        }

        if (pid.len > 0) {
            const sql = "SELECT COALESCE(path,'') FROM projects WHERE id=? LIMIT 1";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK) {
                defer _ = sqlite.sqlite3_finalize(stmt.?);
                try sqlite.bindText(stmt.?, 1, pid);
                if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                    const p = sqlite.columnSlice(stmt.?, 0);
                    if (p.len > 0) return try self.allocator.dupe(u8, p);
                }
            }
        }
        return null;
    }

    fn queryScalarI64(self: *Store, sql: []const u8) i64 {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return 0;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) return sqlite.sqlite3_column_int64(stmt.?, 0);
        return 0;
    }

    pub fn queryUsageStatsJsonAlloc(self: *Store) ![]u8 {
        const projects = self.queryScalarI64("SELECT COUNT(*) FROM projects WHERE id!='__dag_headless__'");
        const threads = self.queryScalarI64("SELECT COUNT(*) FROM threads");
        const completed = self.queryScalarI64("SELECT COUNT(*) FROM runs WHERE state='completed'");
        const active = self.queryScalarI64("SELECT COUNT(*) FROM runs WHERE state IN ('dispatching','running','cancelling')");
        const failed = self.queryScalarI64("SELECT COUNT(*) FROM runs WHERE state IN ('failed','error')");
        return std.fmt.allocPrint(
            self.allocator,
            "{{\"projects\":{d},\"threads\":{d},\"completed_runs\":{d},\"active_runs\":{d},\"failed_runs\":{d},\"total_tokens\":0,\"daily\":[],\"by_runtime\":[],\"by_model\":[],\"by_project\":[]}}",
            .{ projects, threads, completed, active, failed },
        );
    }

    pub fn queryStorageStatsJsonAlloc(self: *Store) ![]u8 {
        const active_threads = self.queryScalarI64("SELECT COUNT(*) FROM threads");
        const hot_rows = self.queryScalarI64("SELECT COUNT(*) FROM timeline");
        const ev_rows = self.queryScalarI64("SELECT COUNT(*) FROM events");
        const cmd_rows = self.queryScalarI64("SELECT COUNT(*) FROM commands");
        var db_bytes: i64 = 0;
        var wal_bytes: i64 = 0;
        if (!std.mem.eql(u8, self.dir, ":memory:")) {
            const io = std.Io.Threaded.global_single_threaded.io();
            if (std.fs.path.join(self.allocator, &.{ self.dir, "kephal.sqlite" })) |p| {
                defer self.allocator.free(p);
                if (std.Io.Dir.cwd().statFile(io, p, .{})) |st| db_bytes = @intCast(st.size) else |_| {}
            } else |_| {}
            if (std.fs.path.join(self.allocator, &.{ self.dir, "kephal.sqlite-wal" })) |p| {
                defer self.allocator.free(p);
                if (std.Io.Dir.cwd().statFile(io, p, .{})) |st| wal_bytes = @intCast(st.size) else |_| {}
            } else |_| {}
        }
        return std.fmt.allocPrint(
            self.allocator,
            "{{\"store\":{{\"db_bytes\":{d},\"wal_bytes\":{d},\"hot_timeline_rows\":{d},\"active_threads\":{d},\"event_rows\":{d},\"command_rows\":{d}}},\"attachments_bytes\":0,\"total_managed_bytes\":{d},\"storage_config\":{{}}}}",
            .{ db_bytes, wal_bytes, hot_rows, active_threads, ev_rows, cmd_rows, db_bytes + wal_bytes },
        );
    }
};

test "SQLite 001..011 migrations + 6-domain SegmentCache skip + zero-double-serde v1/v2 snapshots" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();

    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    try st.upsertThread("t1", "p1", "/repo", 1, "warm", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Title\":\"Hi\",\"Draft\":\"secret\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Title\":\"Hi\"}");
    try st.upsertTimelineEntry("e1", "t1", "r1", 1, "{\"ID\":\"e1\",\"ThreadID\":\"t1\",\"Seq\":1,\"Kind\":\"user\",\"Text\":\"go\"}");
    _ = try st.emitEvent("EntryCreated", "test", "t1", "r1", 1, 1);

    // 1. v1 JSON Snapshot parses straight into shared.protocol.Snapshot
    const v1_json = try st.buildSnapshotV1JsonAlloc("t1", 0);
    defer a.free(v1_json);
    const parsed = try shared.protocol.parse(shared.protocol.Snapshot, a, v1_json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.Projects.?.len);
    try std.testing.expectEqualStrings("Kephal", parsed.value.Projects.?[0].Name);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.Timeline.?.len);

    // 2. v2 RawSegments skips all 5 static domains when client revs match!
    const revs = st.cache.revs();
    const v2_full = try st.buildSnapshotV2SegmentsAlloc("t1", 0, .{ 0, 0, 0, 0, 0, 0 });
    defer a.free(v2_full);
    const full_view = try shared.frame.RawSegmentsView.parse(v2_full);
    try std.testing.expectEqual(@as(u16, 6), full_view.count); // 5 static + timeline

    const v2_skip = try st.buildSnapshotV2SegmentsAlloc("t1", 1, revs);
    defer a.free(v2_skip);
    const skip_view = try shared.frame.RawSegmentsView.parse(v2_skip);
    try std.testing.expectEqual(@as(u16, 1), skip_view.count); // ONLY delta timeline!
    try std.testing.expect(!skip_view.mask.projects);
    try std.testing.expect(skip_view.mask.timeline);
}
