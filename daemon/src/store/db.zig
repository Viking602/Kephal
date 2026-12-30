//! SQLite WAL Store + 6-Domain SegmentCache (Zero-Double-Serde Snapshot Engine).
//! - Direct C-ABI `sqlite3.c`: 0 intermediate Go/Zig structs when serving Snapshot domains!
//! - Tracks per-domain monotonic `rev: u64` + pre-assembled raw JSON array byte slices.
//! - Serves BOTH legacy v1 full JSON Snapshot AND v2 `RawSegments` (skipping unchanged domains).
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const c_libs = @import("../c_libs.zig");
const sqlite = c_libs.sqlite;
const tool_summary = @import("tool_summary.zig");
const migrations = @import("migrations.zig");
const archive = @import("archive.zig");
const Allocator = std.mem.Allocator;

const UsageLocalTime = extern struct {
    second: c_int,
    minute: c_int,
    hour: c_int,
    day: c_int,
    month: c_int,
    year: c_int,
    weekday: c_int,
    yearday: c_int,
    dst: c_int,
    offset: c_long,
    zone: ?[*:0]const u8,

    extern "c" fn _localtime64_s(out: *UsageLocalTime, stamp: *const i64) c_int;
    extern "c" fn localtime_r(stamp: *const std.c.time_t, out: *UsageLocalTime) ?*UsageLocalTime;

    fn from(stamp: i64) ?UsageLocalTime {
        if (stamp <= 0 or stamp > 253402300799) return null;
        var res: UsageLocalTime = std.mem.zeroes(UsageLocalTime);
        if (builtin.os.tag == .windows) {
            if (_localtime64_s(&res, &stamp) != 0) return null;
        } else {
            const raw = std.math.cast(std.c.time_t, stamp) orelse return null;
            _ = localtime_r(&raw, &res) orelse return null;
        }
        return res;
    }
};

const daysFromCivil = @import("shared").time.daysFromCivil;

const civilFromDays = @import("shared").time.civilFromDays;

/// Parses RFC3339 (`2026-12-10T14:23:01.123Z` or `+08:00`) into Unix milliseconds.
fn parseRfc3339Ms(raw: []const u8) ?i64 {
    return (shared.time.parseStored(raw) orelse return null).milliseconds();
}

fn formatLocalDateBuf(lt: UsageLocalTime, buf: *[10]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        @as(u32, @intCast(@max(0, lt.year + 1900))),
        @as(u8, @intCast(@max(1, lt.month + 1))),
        @as(u8, @intCast(@max(1, lt.day))),
    }) catch "1970-01-01";
}

fn appendFieldF64OneDec(rb: *shared.json_raw.RawBuilder, a: Allocator, first: *bool, key: []const u8, val: f64) !void {
    try rb.fieldKey(a, first, key);
    var tmp: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d:.1}", .{val}) catch "0.0";
    try rb.appendRaw(a, s);
}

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
    archive_cache: archive.ReadCache = .{},
    /// Borrowed by the dedicated page connection. It has the same allocator
    /// and closes before the actor store.
    shared_archive_cache: ?*archive.ReadCache = null,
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

    /// Open a reader without migrations or maintenance. Only one worker
    /// may use this connection at a time, and only within a short snapshot.
    pub fn openReader(a: Allocator, dir: []const u8) !Store {
        return openWorker(a, dir, false);
    }

    /// Private connection to the existing WAL database. Never migrate, create
    /// a missing file, or wait on another connection during maintenance.
    pub fn openMaintenance(a: Allocator, dir: []const u8) !Store {
        return openWorker(a, dir, true);
    }

    fn openWorker(a: Allocator, dir: []const u8, writable: bool) !Store {
        const path = try std.fs.path.join(a, &.{ dir, "kephal.sqlite" });
        defer a.free(path);
        const z = try a.dupeSentinel(u8, path, 0);
        defer a.free(z);
        var db: ?*sqlite.Db = null;
        errdefer if (db) |handle| {
            _ = sqlite.sqlite3_close_v2(handle);
        };
        const mode = if (writable) sqlite.OPEN_READWRITE else sqlite.OPEN_READONLY;
        if (sqlite.sqlite3_open_v2(z.ptr, &db, mode | sqlite.OPEN_NOMUTEX, null) != sqlite.OK or db == null) return error.SqliteOpenFailed;
        if (writable) {
            try sqlite.exec(db.?, "PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL; PRAGMA wal_autocheckpoint=0;");
        } else {
            _ = sqlite.sqlite3_busy_timeout(db.?, 1500);
        }
        return .{ .allocator = a, .db = db.?, .dir = try a.dupe(u8, dir) };
    }

    pub fn readHistory(a: Allocator, dir: []const u8, thread_id: []const u8, before: i64, summaries: bool) ![]u8 {
        var reader = try openReader(a, dir);
        defer reader.close();
        try sqlite.exec(reader.db, "BEGIN");
        defer sqlite.exec(reader.db, "ROLLBACK") catch {};
        return reader.exportHistory(thread_id, before, summaries);
    }

    pub fn close(self: *Store) void {
        self.archive_cache.deinit(self.allocator);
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
    pub fn queryRawJsonArray(self: *Store, sql: []const u8, binds: []const []const u8) ![]u8 {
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

    fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
        if (s.len <= max_bytes) return s;
        var end = max_bytes;
        while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
        return s[0..end];
    }

    const ParsedNavMarker = struct {
        id: []u8,
        seq: i64,
        kind: []u8,
        title: []u8,
        preview: []u8,
        started_at: []u8,

        fn deinit(self: ParsedNavMarker, a: Allocator) void {
            if (self.id.len > 0) a.free(self.id);
            if (self.kind.len > 0) a.free(self.kind);
            if (self.title.len > 0) a.free(self.title);
            if (self.preview.len > 0) a.free(self.preview);
            if (self.started_at.len > 0) a.free(self.started_at);
        }
    };

    fn maybeUserMarkerJson(raw: []const u8) bool {
        // A tool result can be several MiB. Reject common non-user entries
        // from their compact top-level Kind before scanning the entire body
        // three times. Keep the full parser for nested or legacy encodings.
        if (raw.len > 256 and raw[0] == '{') {
            const prefix = raw[1..256];
            const field = "\"Kind\":";
            if (std.mem.indexOf(u8, prefix, field)) |at| {
                if (std.mem.indexOfAny(u8, prefix[0..at], "{[") == null) {
                    const value = prefix[at + field.len ..];
                    if (std.mem.startsWith(u8, value, "\"tool\"") or
                        std.mem.startsWith(u8, value, "\"assistant\"") or
                        std.mem.startsWith(u8, value, "\"reasoning\"")) return false;
                }
            }
        }
        return std.mem.indexOf(u8, raw, "\"input\"") != null or
            std.mem.indexOf(u8, raw, "\"user\"") != null or
            std.mem.indexOf(u8, raw, "\"steer\"") != null;
    }

    fn queryRunTimestampAlloc(self: *Store, a: Allocator, run_id: []const u8) ?[]u8 {
        if (run_id.len == 0) return null;
        const sql =
            \\SELECT COALESCE(
            \\  NULLIF(json_extract(CAST(data AS TEXT),'$.CreatedAt'),''),
            \\  NULLIF(json_extract(CAST(data AS TEXT),'$.StartedAt'),''),
            \\  ''
            \\) FROM runs WHERE id=?1
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return null;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        sqlite.bindText(stmt.?, 1, run_id) catch return null;
        if (sqlite.sqlite3_step(stmt.?) != sqlite.ROW) return null;
        const raw = std.mem.trim(u8, sqlite.columnSlice(stmt.?, 0), " \t\r\n");
        if (raw.len == 0) return null;
        return a.dupe(u8, truncateUtf8(raw, 64)) catch null;
    }

    fn extractNavMarker(self: *Store, a: Allocator, raw: []const u8, fallback_id: []const u8, fallback_seq: i64, fallback_run_id: []const u8) !?ParsedNavMarker {
        if (!maybeUserMarkerJson(raw)) return null;
        const EntryView = struct {
            ID: []const u8 = "",
            Seq: i64 = 0,
            Kind: []const u8 = "",
            AskReply: ?shared.protocol.QuestionReply = null,
            Text: []const u8 = "",
            StartedAt: []const u8 = "",
            RunID: []const u8 = "",
        };
        const parsed = shared.timeline_json.parse(EntryView, a, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        defer parsed.deinit();
        if (parsed.value.AskReply != null) return null;
        const k = parsed.value.Kind;
        if (!std.mem.eql(u8, k, "input") and !std.mem.eql(u8, k, "user") and !std.mem.eql(u8, k, "steer")) return null;
        const seq = if (parsed.value.Seq > 0) parsed.value.Seq else fallback_seq;
        if (seq <= 0) return null;
        const id_src = if (parsed.value.ID.len > 0) parsed.value.ID else fallback_id;
        const trimmed = std.mem.trim(u8, parsed.value.Text, " \t\r\n");
        var title_raw: []const u8 = trimmed;
        var preview_raw: []const u8 = "";
        if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
            title_raw = std.mem.trim(u8, trimmed[0..nl], " \t\r");
            preview_raw = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r\n");
        }
        const id_dup = try a.dupe(u8, id_src);
        errdefer if (id_dup.len > 0) a.free(id_dup);
        const kind_dup = try a.dupe(u8, k);
        errdefer if (kind_dup.len > 0) a.free(kind_dup);
        const title_dup = try a.dupe(u8, truncateUtf8(title_raw, 160));
        errdefer if (title_dup.len > 0) a.free(title_dup);
        const preview_dup = try a.dupe(u8, truncateUtf8(preview_raw, 200));
        errdefer if (preview_dup.len > 0) a.free(preview_dup);
        const started_raw = std.mem.trim(u8, parsed.value.StartedAt, " \t\r\n");
        const started_dup: []u8 = if (started_raw.len > 0)
            try a.dupe(u8, truncateUtf8(started_raw, 64))
        else blk: {
            const rid = if (parsed.value.RunID.len > 0) parsed.value.RunID else fallback_run_id;
            break :blk self.queryRunTimestampAlloc(a, rid) orelse &.{};
        };
        return .{
            .id = id_dup,
            .seq = seq,
            .kind = kind_dup,
            .title = title_dup,
            .preview = preview_dup,
            .started_at = started_dup,
        };
    }

    fn prepareMarkerUpsert(self: *Store, thread_id: []const u8, backfill: bool) !*sqlite.Stmt {
        // A live edit may already have replaced the older marker we just
        // scanned. Backfill missing timestamps but never revert the edit.
        const sql = if (backfill)
            \\INSERT INTO timeline_markers(thread_id,seq,id,kind,title,preview,started_at) VALUES(?,?,?,?,?,?,?)
            \\ON CONFLICT(thread_id,seq) DO UPDATE SET started_at=excluded.started_at
            \\WHERE timeline_markers.id=excluded.id AND timeline_markers.started_at='' AND excluded.started_at<>''
        else
            \\INSERT INTO timeline_markers(thread_id,seq,id,kind,title,preview,started_at) VALUES(?,?,?,?,?,?,?)
            \\ON CONFLICT(thread_id,seq) DO UPDATE SET
            \\  id=excluded.id,
            \\  kind=excluded.kind,
            \\  title=excluded.title,
            \\  preview=excluded.preview,
            \\  started_at=CASE WHEN excluded.started_at<>'' THEN excluded.started_at ELSE timeline_markers.started_at END
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        errdefer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, thread_id);
        return stmt.?;
    }

    fn writeMarker(stmt: *sqlite.Stmt, m: ParsedNavMarker) !void {
        // Reset retains the thread binding. All other fields are overwritten.
        defer _ = sqlite.sqlite3_reset(stmt);
        if (sqlite.sqlite3_bind_int64(stmt, 2, m.seq) != sqlite.OK) return error.SqliteBindFailed;
        try sqlite.bindText(stmt, 3, m.id);
        try sqlite.bindText(stmt, 4, m.kind);
        try sqlite.bindText(stmt, 5, m.title);
        try sqlite.bindText(stmt, 6, m.preview);
        try sqlite.bindText(stmt, 7, m.started_at);
        if (sqlite.sqlite3_step(stmt) != sqlite.DONE) return error.SqliteStepFailed;
    }

    pub fn upsertTimelineEntry(self: *Store, id: []const u8, thread_id: []const u8, run_id: []const u8, seq: i64, json_data: []const u8) !void {
        // Standalone imports may not have an enclosing event transaction.
        const own_tx = json_data.len >= tool_summary.threshold and sqlite.sqlite3_get_autocommit(self.db) != 0;
        if (own_tx) try sqlite.exec(self.db, "BEGIN IMMEDIATE");
        errdefer if (own_tx) sqlite.exec(self.db, "ROLLBACK") catch {};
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
        try tool_summary.indexSummary(self.db, self.allocator, id, json_data);
        if (own_tx) try sqlite.exec(self.db, "COMMIT");
        // Incrementally keep the lightweight turn marker index updated for user/steer rows.
        if (self.extractNavMarker(self.allocator, json_data, id, seq, run_id) catch null) |marker| {
            defer marker.deinit(self.allocator);
            const insert = self.prepareMarkerUpsert(thread_id, false) catch return;
            defer _ = sqlite.sqlite3_finalize(insert);
            writeMarker(insert, marker) catch {};
        }
    }

    /// Atomically upsert a timeline entry and emit its corresponding event in a single
    /// SQLite transaction (halving WAL commits compared to separate autocommit calls).
    pub fn upsertTimelineEntryWithEvent(
        self: *Store,
        id: []const u8,
        thread_id: []const u8,
        run_id: []const u8,
        seq: i64,
        json_data: []const u8,
        event_kind: []const u8,
        source: []const u8,
        epoch: i64,
    ) !i64 {
        const own_tx = sqlite.sqlite3_get_autocommit(self.db) != 0;
        if (own_tx) try sqlite.exec(self.db, "BEGIN IMMEDIATE");
        errdefer if (own_tx) sqlite.exec(self.db, "ROLLBACK") catch {};
        try self.upsertTimelineEntry(id, thread_id, run_id, seq, json_data);
        const ev_seq = try self.emitEvent(event_kind, source, thread_id, run_id, epoch, seq);
        if (own_tx) try sqlite.exec(self.db, "COMMIT");
        return ev_seq;
    }

    /// Insert or update one approval row. `cachedApprovals` lists the rows whose
    /// state is `pending`; any other state takes the row off the approval cards.
    pub fn upsertApproval(self: *Store, id: []const u8, run_id: []const u8, state: []const u8, json_data: []const u8) !void {
        const sql = "INSERT INTO approvals(id,run_id,state,data) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET state=excluded.state, data=excluded.data";
        try self.execWrite(sql, &.{ id, run_id, state }, json_data);
        self.cache.approvals.invalidate(self.allocator);
    }

    /// Returns true if any `pending` approval / ask_user card exists for `run_id` or `thread_id`,
    /// excluding `exclude_id` (used by TurnStallWatchdog so it ignores its own prompt card).
    pub fn hasPendingApprovalForThreadOrRun(
        self: *Store,
        thread_id: []const u8,
        run_id: []const u8,
        exclude_id: []const u8,
    ) bool {
        const sql = "SELECT id, run_id, data FROM approvals WHERE state='pending'";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return false;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            const row_id = sqlite.columnSlice(stmt.?, 0);
            if (exclude_id.len > 0 and std.mem.eql(u8, row_id, exclude_id)) continue;
            const row_run_id = sqlite.columnSlice(stmt.?, 1);
            if (run_id.len > 0 and std.mem.eql(u8, row_run_id, run_id)) return true;
            if (thread_id.len > 0) {
                const raw = sqlite.columnSlice(stmt.?, 2);
                if (jsonStringFieldEquals(raw, "ThreadID", thread_id)) return true;
            }
        }
        return false;
    }

    /// Returns true if `thread_id` has an active delegated child task or worker run in progress.
    pub fn hasActiveChildTaskForThread(self: *Store, thread_id: []const u8) bool {
        if (thread_id.len == 0) return false;
        {
            const sql =
                \\SELECT 1 FROM runs
                \\WHERE state IN ('queued','running')
                \\  AND thread_id IN (SELECT worker_thread_id FROM tasks WHERE source_thread_id=?1 AND worker_thread_id != '')
                \\LIMIT 1
            ;
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK) {
                defer _ = sqlite.sqlite3_finalize(stmt.?);
                if (sqlite.bindText(stmt.?, 1, thread_id)) |_| {
                    if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) return true;
                } else |_| {}
            }
        }
        const sql = "SELECT data FROM tasks WHERE source_thread_id=?1";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return false;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        sqlite.bindText(stmt.?, 1, thread_id) catch return false;
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            const raw = sqlite.columnSlice(stmt.?, 0);
            for ([_][]const u8{ "queued", "pending", "running", "implementing", "reviewing", "waiting_approval" }) |st| {
                if (jsonStringFieldEquals(raw, "State", st)) return true;
            }
        }
        return false;
    }

    fn jsonStringFieldEquals(raw: []const u8, key: []const u8, expected: []const u8) bool {
        if (raw.len == 0 or key.len == 0 or expected.len == 0) return false;
        var pat_buf: [192]u8 = undefined;
        const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\":\"{s}\"", .{ key, expected }) catch return false;
        if (std.mem.indexOf(u8, raw, pat) != null) return true;
        // Fallback when there is whitespace after ':' in formatted JSON.
        var key_buf: [96]u8 = undefined;
        const kpat = std.fmt.bufPrint(&key_buf, "\"{s}\"", .{key}) catch return false;
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, raw, pos, kpat)) |idx| {
            var i = idx + kpat.len;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
            if (i < raw.len and raw[i] == ':') {
                i += 1;
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
                if (i + expected.len + 2 <= raw.len and raw[i] == '"' and raw[i + 1 + expected.len] == '"' and
                    std.mem.eql(u8, raw[i + 1 .. i + 1 + expected.len], expected))
                {
                    return true;
                }
            }
            pos = idx + kpat.len;
        }
        return false;
    }

    /// Store an artifact body that belongs to a run.
    pub fn insertArtifact(self: *Store, id: []const u8, run_id: []const u8, json_data: []const u8) !void {
        try self.execWrite("INSERT INTO artifacts(id,run_id,data) VALUES(?,?,?)", &.{ id, run_id }, json_data);
    }

    /// The next free revision number of a published artifact name in a thread.
    pub fn nextArtifactRevision(self: *Store, thread_id: []const u8, name: []const u8) !i64 {
        const sql = "SELECT COALESCE(MAX(revision),0)+1 FROM published_artifacts WHERE thread_id=? AND name=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, thread_id);
        try sqlite.bindText(stmt.?, 2, name);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.ROW) return error.SqliteStepFailed;
        return sqlite.sqlite3_column_int64(stmt.?, 0);
    }

    /// Publish an artifact as revision `revision` of `name` in `thread_id`.
    pub fn insertPublishedArtifact(self: *Store, thread_id: []const u8, name: []const u8, revision: i64, artifact_id: []const u8, json_data: []const u8) !void {
        const sql = "INSERT INTO published_artifacts(thread_id,name,revision,artifact_id,data) VALUES(?,?,?,?,?)";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, thread_id);
        try sqlite.bindText(stmt.?, 2, name);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 3, revision);
        try sqlite.bindText(stmt.?, 4, artifact_id);
        try sqlite.bindBlob(stmt.?, 5, json_data);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
    }

    /// Insert a handoff task row with the next ordinal, then store its JSON
    /// (and summary) through updateTaskJson.
    pub fn insertTask(self: *Store, id: []const u8, source: []const u8, target: []const u8, worker: []const u8, json_data: []const u8) !void {
        try self.execWrite(
            "INSERT INTO tasks(id,source_thread_id,target_thread_id,worker_thread_id,ordinal,data) VALUES(?,?,?,?,(SELECT COALESCE(MAX(ordinal),0)+1 FROM tasks),?)",
            &.{ id, source, target, worker },
            json_data,
        );
        try self.updateTaskJson(id, json_data);
    }

    /// Record a task mailbox message. The table keeps one message per task and
    /// kind (UNIQUE(task_id, kind)), so a repeated kind is ignored.
    pub fn insertTaskMessage(self: *Store, id: []const u8, task_id: []const u8, sender: []const u8, target: []const u8, kind: []const u8) !void {
        const sql = "INSERT OR IGNORE INTO messages(id,task_id,sender_thread_id,target_thread_id,kind) VALUES(?,?,?,?,?)";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        for ([_][]const u8{ id, task_id, sender, target, kind }, 0..) |t, i| try sqlite.bindText(stmt.?, @intCast(i + 1), t);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
    }

    /// Store the review of one task attempt.
    pub fn insertReview(self: *Store, id: []const u8, task_id: []const u8, run_id: []const u8, attempt: i64, json_data: []const u8) !void {
        var buf: [24]u8 = undefined;
        const attempt_text = std.fmt.bufPrint(&buf, "{d}", .{attempt}) catch unreachable;
        try self.execWrite(
            "INSERT INTO reviews(id,task_id,run_id,attempt,data) VALUES(?,?,?,CAST(? AS INTEGER),?)",
            &.{ id, task_id, run_id, attempt_text },
            json_data,
        );
    }

    /// Run one write statement: `texts` bind to the first parameters, `blob` to the last.
    fn execWrite(self: *Store, sql: []const u8, texts: []const []const u8, blob: []const u8) !void {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        for (texts, 0..) |t, i| try sqlite.bindText(stmt.?, @intCast(i + 1), t);
        try sqlite.bindBlob(stmt.?, @intCast(texts.len + 1), blob);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
    }

    fn isSafeArchiveThreadId(thread_id: []const u8) bool {
        if (thread_id.len == 0 or thread_id.len > 128) return false;
        for (thread_id) |ch| {
            if (ch == '/' or ch == '\\' or ch == 0) return false;
        }
        return std.mem.indexOf(u8, thread_id, "..") == null;
    }

    fn archivePathAlloc(self: *Store, thread_id: []const u8) ?[]u8 {
        if (self.dir.len == 0 or std.mem.eql(u8, self.dir, ":memory:")) return null;
        if (!isSafeArchiveThreadId(thread_id)) return null;
        const fname = std.fmt.allocPrint(self.allocator, "{s}.karc", .{thread_id}) catch return null;
        defer self.allocator.free(fname);
        return std.fs.path.join(self.allocator, &.{ self.dir, "archives", fname }) catch null;
    }

    fn readArchiveBytesAlloc(self: *Store, thread_id: []const u8) ?[]u8 {
        const path = self.archivePathAlloc(thread_id) orelse return null;
        defer self.allocator.free(path);
        const io = std.Io.Threaded.global_single_threaded.io();
        return std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(64 << 20)) catch null;
    }

    pub fn nextTimelineSeq(self: *Store, thread_id: []const u8) i64 {
        const sql =
            \\SELECT MAX(
            \\  COALESCE((SELECT MAX(seq) FROM timeline WHERE thread_id=?), 0),
            \\  COALESCE((SELECT MAX(max_seq) FROM timeline_chunks WHERE thread_id=?), 0)
            \\) + 1
        ;
        var next_seq: i64 = 1;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK) {
            defer _ = sqlite.sqlite3_finalize(stmt.?);
            if (sqlite.bindText(stmt.?, 1, thread_id)) |_| {
                if (sqlite.bindText(stmt.?, 2, thread_id)) |_| {
                    if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                        next_seq = sqlite.sqlite3_column_int64(stmt.?, 0);
                    }
                } else |_| {}
            } else |_| {}
        }
        if (next_seq <= 1) {
            if (self.archivePathAlloc(thread_id)) |path| {
                defer self.allocator.free(path);
                // Read ONLY the 32B header + trailing JSON index (zero Zstd decompression).
                if (archive.readIndexFromFileAlloc(self.allocator, path)) |idx| {
                    defer self.allocator.free(idx);
                    var max_arch_seq: i64 = 0;
                    for (idx) |fe| {
                        if (fe.max_seq > max_arch_seq) max_arch_seq = fe.max_seq;
                    }
                    if (max_arch_seq + 1 > next_seq) next_seq = max_arch_seq + 1;
                } else |_| {}
            }
        }
        return next_seq;
    }

    fn querySingleBlobAlloc(self: *Store, sql: []const u8, key: []const u8) !?[]u8 {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, key);
        return switch (sqlite.sqlite3_step(stmt.?)) {
            sqlite.ROW => try self.allocator.dupe(u8, sqlite.columnSlice(stmt.?, 0)),
            sqlite.DONE => null,
            else => error.SqliteStepFailed,
        };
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

    pub const NativeParent = struct {
        runtime: []const u8 = "",
        provider_id: []const u8 = "",
        cwd: []const u8 = "",
    };

    /// Resolve the run and its thread in one snapshot. An inactive runtime
    /// may only reuse its own session after the thread switches providers.
    /// The returned strings belong to the request arena.
    pub fn nativeParent(self: *Store, arena: Allocator, run_id: []const u8, live: NativeParent) !NativeParent {
        const sql =
            \\WITH parent AS (
            \\ SELECT coalesce(nullif(?2,''),json_extract(CAST(r.data AS TEXT),'$.Runtime')) AS rt,
            \\        coalesce(nullif(?3,''),nullif(json_extract(CAST(r.data AS TEXT),'$.ProviderID'),'')) AS provider,
            \\        CAST(t.data AS TEXT) AS thread, coalesce(nullif(t.worktree,''),p.path) AS cwd
            \\ FROM runs r JOIN threads t ON t.id=r.thread_id
            \\ LEFT JOIN projects p ON p.id=t.project_id WHERE r.id=?1
            \\)
            \\SELECT rt, coalesce(provider, nullif(json_extract(thread,'$.RuntimeSessions.'||rt),''),
            \\    CASE WHEN json_extract(thread,'$.Runtime')=rt THEN json_extract(thread,'$.ProviderID') END),
            \\    CASE WHEN rt='claude' THEN cwd END
            \\FROM parent WHERE rt IN ('codex','claude','agy','opencode')
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        const s = stmt.?;
        defer _ = sqlite.sqlite3_finalize(s);
        try sqlite.bindText(s, 1, run_id);
        try sqlite.bindText(s, 2, live.runtime);
        try sqlite.bindText(s, 3, live.provider_id);
        return switch (sqlite.sqlite3_step(s)) {
            sqlite.ROW => .{
                .runtime = try arena.dupe(u8, sqlite.columnSlice(s, 0)),
                .provider_id = try arena.dupe(u8, sqlite.columnSlice(s, 1)),
                .cwd = try arena.dupe(u8, sqlite.columnSlice(s, 2)),
            },
            sqlite.DONE => live,
            else => error.SqliteStepFailed,
        };
    }

    pub fn getActiveRunJsonForThreadAlloc(self: *Store, thread_id: []const u8) !?[]u8 {
        return self.querySingleBlobAlloc(
            "SELECT data FROM runs WHERE thread_id=? AND state IN ('dispatching','running','cancelling','needs_reconcile') ORDER BY ordinal ASC, rowid ASC LIMIT 1",
            thread_id,
        );
    }

    pub const QueuedRun = struct {
        id: []u8,
        data: []u8,

        pub fn deinit(self: QueuedRun, a: Allocator) void {
            a.free(self.id);
            a.free(self.data);
        }
    };

    /// Keep the database key even if the payload is damaged, so a bad head can be failed.
    pub fn nextQueuedRunAlloc(self: *Store, thread_id: []const u8) !?QueuedRun {
        const sql = "SELECT id, data FROM runs WHERE thread_id=? AND state='queued' ORDER BY ordinal, rowid LIMIT 1";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, thread_id);
        switch (sqlite.sqlite3_step(stmt.?)) {
            sqlite.ROW => {},
            sqlite.DONE => return null,
            else => return error.SqliteStepFailed,
        }
        const id = try self.allocator.dupe(u8, sqlite.columnSlice(stmt.?, 0));
        errdefer self.allocator.free(id);
        return .{ .id = id, .data = try self.allocator.dupe(u8, sqlite.columnSlice(stmt.?, 1)) };
    }

    /// Global monotonic ordinal across ALL runs (matching Go store so `cachedRuns`
    /// `ORDER BY ordinal DESC` never drops newly created runs on fresh threads).
    pub fn nextRunOrdinal(self: *Store, _: []const u8) i64 {
        const sql = "SELECT COALESCE(MAX(ordinal),0)+1 FROM runs";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return 1;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) return sqlite.sqlite3_column_int64(stmt.?, 0);
        return 1;
    }

    pub fn minQueuedOrdinal(self: *Store, thread_id: []const u8) i64 {
        const sql = "SELECT COALESCE(MIN(ordinal),1) FROM runs WHERE thread_id=? AND state='queued'";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return 1;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        sqlite.bindText(stmt.?, 1, thread_id) catch return 1;
        if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) return sqlite.sqlite3_column_int64(stmt.?, 0);
        return 1;
    }

    pub fn updateRunOrdinal(self: *Store, id: []const u8, ordinal: i64) !void {
        const sql = "UPDATE runs SET ordinal=? WHERE id=?";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 1, ordinal);
        try sqlite.bindText(stmt.?, 2, id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        self.cache.runs.invalidate(self.allocator);
    }

    /// Atomically reassign `ordinal` slots for queued runs on `thread_id` according to
    /// `ordered_ids` (index 0 = highest priority / executes next). Any currently queued
    /// run not listed in `ordered_ids` (e.g. a concurrent enqueue) is preserved at the tail.
    pub fn reorderQueuedRuns(self: *Store, a: std.mem.Allocator, thread_id: []const u8, ordered_ids: []const []const u8) !usize {
        const Row = struct { id: []u8, ordinal: i64 };
        var current: std.ArrayList(Row) = .empty;
        defer {
            for (current.items) |row| a.free(row.id);
            current.deinit(a);
        }

        const sel = "SELECT id, ordinal FROM runs WHERE thread_id=? AND state='queued' ORDER BY ordinal ASC, rowid ASC";
        var sstmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sel.ptr, @intCast(sel.len), &sstmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(sstmt.?);
        try sqlite.bindText(sstmt.?, 1, thread_id);
        while (sqlite.sqlite3_step(sstmt.?) == sqlite.ROW) {
            const raw_id = sqlite.columnSlice(sstmt.?, 0);
            const ord = sqlite.sqlite3_column_int64(sstmt.?, 1);
            try current.append(a, .{ .id = try a.dupe(u8, raw_id), .ordinal = ord });
        }
        if (current.items.len <= 1) return current.items.len;

        var final_ids: std.ArrayList([]const u8) = .empty;
        defer final_ids.deinit(a);
        const used = try a.alloc(bool, current.items.len);
        defer a.free(used);
        @memset(used, false);

        for (ordered_ids) |req_id| {
            for (current.items, 0..) |row, idx| {
                if (!used[idx] and std.mem.eql(u8, row.id, req_id)) {
                    used[idx] = true;
                    try final_ids.append(a, row.id);
                    break;
                }
            }
        }
        for (current.items, 0..) |row, idx| {
            if (!used[idx]) try final_ids.append(a, row.id);
        }

        // Reuse the existing sorted ordinal values (ensuring strict monotonicity) so
        // queued runs stay ordered relative to non-queued history runs.
        const ordinals = try a.alloc(i64, final_ids.items.len);
        defer a.free(ordinals);
        for (current.items, 0..) |row, i| {
            ordinals[i] = if (i > 0 and row.ordinal <= ordinals[i - 1]) ordinals[i - 1] + 1 else row.ordinal;
        }

        const upd = "UPDATE runs SET ordinal=? WHERE id=? AND thread_id=? AND state='queued'";
        var ustmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, upd.ptr, @intCast(upd.len), &ustmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(ustmt.?);

        for (final_ids.items, ordinals) |id, ord| {
            _ = sqlite.sqlite3_reset(ustmt.?);
            _ = sqlite.sqlite3_clear_bindings(ustmt.?);
            _ = sqlite.sqlite3_bind_int64(ustmt.?, 1, ord);
            try sqlite.bindText(ustmt.?, 2, id);
            try sqlite.bindText(ustmt.?, 3, thread_id);
            if (sqlite.sqlite3_step(ustmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        }
        self.cache.runs.invalidate(self.allocator);
        return final_ids.items.len;
    }

    /// Reconcile any active runs left behind by a previously crashed daemon so threads do not stay locked.
    pub fn reconcileOrphanedRunsOnStartup(self: *Store) void {
        const sql = "SELECT id, data FROM runs WHERE state IN ('dispatching','running','cancelling')";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return;
        defer _ = sqlite.sqlite3_finalize(stmt.?);

        const Entry = struct { id: []u8, data: []u8 };
        var orphans: std.ArrayList(Entry) = .empty;
        defer {
            for (orphans.items) |it| {
                self.allocator.free(it.id);
                self.allocator.free(it.data);
            }
            orphans.deinit(self.allocator);
        }
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            const rid = self.allocator.dupe(u8, sqlite.columnSlice(stmt.?, 0)) catch continue;
            const raw = self.allocator.dupe(u8, sqlite.columnSlice(stmt.?, 1)) catch {
                self.allocator.free(rid);
                continue;
            };
            orphans.append(self.allocator, .{ .id = rid, .data = raw }) catch {
                self.allocator.free(rid);
                self.allocator.free(raw);
            };
        }
        for (orphans.items) |it| {
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, it.data, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const arena = parsed.arena.allocator();
            parsed.value.object.put(arena, "State", .{ .string = "interrupted" }) catch continue;
            parsed.value.object.put(arena, "Detail", .{ .string = "Interrupted by previous daemon shutdown" }) catch {};
            const updated = std.json.Stringify.valueAlloc(self.allocator, parsed.value, .{}) catch continue;
            defer self.allocator.free(updated);
            self.updateRunJson(it.id, "interrupted", updated) catch {};
        }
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

    /// Replace a task row. summary_json drops the long text fields, as migration 011 does.
    pub fn updateTaskJson(self: *Store, id: []const u8, json_data: []const u8) !void {
        try self.execWrite("UPDATE tasks SET data=?2, summary_json=json_remove(CAST(?2 AS TEXT),'$.Contract','$.Request','$.Check') WHERE id=?1", &.{id}, json_data);
        self.cache.tasks.invalidate(self.allocator);
    }

    /// Publish binding metadata and its path in the same projection update.
    /// agenticFS remains authoritative after a crash between the two stores.
    pub fn updateWorkspaceThread(self: *Store, id: []const u8, path: []const u8, raw: []const u8) !void {
        const sql = "UPDATE threads SET data=?1,summary_json=?1,worktree=?2 WHERE id=?3";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindBlob(stmt.?, 1, raw);
        try sqlite.bindText(stmt.?, 2, path);
        try sqlite.bindText(stmt.?, 3, id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
        if (sqlite.sqlite3_changes(self.db) != 1) return error.NotFound;
        self.cache.threads.invalidate(self.allocator);
    }

    pub fn updateThreadJson(self: *Store, id: []const u8, json_data: []const u8) !void {
        const sql = "UPDATE threads SET data=?1, summary_json=?2, last_active_at=COALESCE(NULLIF(json_extract(CAST(?1 AS TEXT),'$.LastActiveAt'),''), last_active_at) WHERE id=?3";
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

    pub fn upsertRunUsage(
        self: *Store,
        run_id: []const u8,
        thread_id: []const u8,
        runtime: []const u8,
        model: []const u8,
        day_key: []const u8,
        total_tokens: i64,
        input_tokens: i64,
        output_tokens: i64,
        cache_read_tokens: i64,
        cache_write_tokens: i64,
        duration_ms: i64,
        tokens_per_sec: f64,
        raw_text: []const u8,
    ) !void {
        if (run_id.len == 0 or thread_id.len == 0) return;
        const sql =
            \\INSERT OR REPLACE INTO run_usage(
            \\  run_id, thread_id, runtime, model, day_key,
            \\  total_tokens, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
            \\  duration_ms, tokens_per_sec, raw_text
            \\) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, run_id);
        try sqlite.bindText(stmt.?, 2, thread_id);
        try sqlite.bindText(stmt.?, 3, runtime);
        try sqlite.bindText(stmt.?, 4, model);
        try sqlite.bindText(stmt.?, 5, day_key);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 6, total_tokens);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 7, input_tokens);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 8, output_tokens);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 9, cache_read_tokens);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 10, cache_write_tokens);
        _ = sqlite.sqlite3_bind_int64(stmt.?, 11, duration_ms);
        _ = sqlite.sqlite3_bind_double(stmt.?, 12, tokens_per_sec);
        try sqlite.bindText(stmt.?, 13, raw_text);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
    }

    fn appendMissingRunUsageEntriesAlloc(
        self: *Store,
        a: Allocator,
        thread_id: []const u8,
        anchor_seq: i64,
        present_runs: *const std.StringHashMapUnmanaged(void),
        out: *std.ArrayList([]u8),
    ) void {
        const sql = "SELECT run_id, runtime, raw_text FROM run_usage WHERE thread_id=? AND raw_text<>'' ORDER BY rowid ASC";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK or stmt == null) return;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        sqlite.bindText(stmt.?, 1, thread_id) catch return;
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            const rid = sqlite.columnSlice(stmt.?, 0);
            const rt = sqlite.columnSlice(stmt.?, 1);
            const raw_text = sqlite.columnSlice(stmt.?, 2);
            if (raw_text.len == 0) continue;
            if (rid.len > 0 and present_runs.contains(rid)) continue;
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            rb.beginObject(a) catch continue;
            rb.fieldInt(a, &f, "Seq", anchor_seq) catch continue;
            var id_buf: [96]u8 = undefined;
            const eid = std.fmt.bufPrint(&id_buf, "{s}-usage-ctx", .{if (rid.len > 0) rid else thread_id}) catch "usage-ctx";
            rb.fieldString(a, &f, "ID", eid) catch continue;
            if (rid.len > 0) rb.fieldString(a, &f, "RunID", rid) catch continue;
            if (rt.len > 0) rb.fieldString(a, &f, "Runtime", rt) catch continue;
            rb.fieldString(a, &f, "Kind", "usage") catch continue;
            rb.fieldString(a, &f, "Title", "Usage") catch continue;
            rb.fieldString(a, &f, "Text", raw_text) catch continue;
            rb.fieldString(a, &f, "Status", "completed") catch continue;
            rb.endObject(a) catch continue;
            const owned = rb.buf.toOwnedSlice(a) catch continue;
            out.append(a, owned) catch a.free(owned);
        }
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

    /// Every row a thread owns, children before parents so each statement holds under
    /// `foreign_keys=ON`. Each statement binds the thread id once, as `?1`.
    /// Rows of other threads that point at this thread's tasks, runs or artifacts go too.
    /// `blobs` rows stay: they are content-addressed and shared; only the `thread_blobs` links go.
    /// DAG history stays: an attempt or node state that used the thread loses the link instead.
    const thread_owned_rows = [_][]const u8{
        "DELETE FROM mailbox_notes WHERE sender_thread_id=?1 OR target_thread_id=?1 OR task_id IN (SELECT id FROM tasks WHERE source_thread_id=?1 OR target_thread_id=?1 OR worker_thread_id=?1)",
        "DELETE FROM messages WHERE sender_thread_id=?1 OR target_thread_id=?1 OR task_id IN (SELECT id FROM tasks WHERE source_thread_id=?1 OR target_thread_id=?1 OR worker_thread_id=?1)",
        "DELETE FROM reviews WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?1) OR task_id IN (SELECT id FROM tasks WHERE source_thread_id=?1 OR target_thread_id=?1 OR worker_thread_id=?1)",
        "DELETE FROM tasks WHERE source_thread_id=?1 OR target_thread_id=?1 OR worker_thread_id=?1",
        "DELETE FROM published_artifacts WHERE thread_id=?1 OR artifact_id IN (SELECT id FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?1))",
        "DELETE FROM artifacts WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?1)",
        "DELETE FROM approvals WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?1)",
        "DELETE FROM outbox WHERE run_id IN (SELECT id FROM runs WHERE thread_id=?1)",
        "DELETE FROM leases WHERE thread_id=?1 OR run_id IN (SELECT id FROM runs WHERE thread_id=?1)",
        "DELETE FROM run_usage WHERE thread_id=?1 OR run_id IN (SELECT id FROM runs WHERE thread_id=?1)",
        "UPDATE dag_node_states SET last_run_id='' WHERE last_run_id IN (SELECT id FROM runs WHERE thread_id=?1)",
        "UPDATE dag_node_attempts SET thread_id='', run_id='' WHERE thread_id=?1 OR run_id IN (SELECT id FROM runs WHERE thread_id=?1)",
        "DELETE FROM events WHERE thread_id=?1",
        "DELETE FROM timeline WHERE thread_id=?1",
        "DELETE FROM timeline_chunks WHERE thread_id=?1",
        "DELETE FROM timeline_markers WHERE thread_id=?1",
        "DELETE FROM timeline_markers_state WHERE thread_id=?1",
        "DELETE FROM thread_blobs WHERE thread_id=?1",
        "DELETE FROM runs WHERE thread_id=?1",
        "DELETE FROM threads WHERE id=?1",
    };

    /// Permanently delete one thread and every row it owns, in one transaction.
    /// A thread with an active run is refused with `error.ThreadRunning` and stays complete.
    /// Subagent worker threads stay: they are threads of their own in the list.
    pub fn deleteThread(self: *Store, id: []const u8) !void {
        try sqlite.exec(self.db, "BEGIN IMMEDIATE");
        errdefer sqlite.exec(self.db, "ROLLBACK") catch {};
        if (!try self.hasRow("SELECT 1 FROM threads WHERE id=?1", id)) return error.NotFound;
        if (try self.hasRow("SELECT 1 FROM runs WHERE thread_id=?1 AND state IN ('dispatching','running','cancelling','needs_reconcile')", id))
            return error.ThreadRunning;
        for (thread_owned_rows) |sql| try self.stepBound(sql, id);
        try sqlite.exec(self.db, "COMMIT");

        self.cache.threads.invalidate(self.allocator);
        self.cache.runs.invalidate(self.allocator);
        self.cache.approvals.invalidate(self.allocator);
        self.cache.tasks.invalidate(self.allocator);
        self.deleteArchiveFile(id);
    }

    fn hasRow(self: *Store, sql: []const u8, id: []const u8) !bool {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        return switch (sqlite.sqlite3_step(stmt.?)) {
            sqlite.ROW => true,
            sqlite.DONE => false,
            else => error.SqliteStepFailed,
        };
    }

    fn stepBound(self: *Store, sql: []const u8, id: []const u8) !void {
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, id);
        if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
    }

    /// The cold-tier `.karc` copy of a deleted thread's timeline (read by `readArchiveBytesAlloc`).
    fn deleteArchiveFile(self: *Store, thread_id: []const u8) void {
        if (self.dir.len == 0 or std.mem.eql(u8, self.dir, ":memory:") or !isSafeArchiveThreadId(thread_id)) return;
        const fname = std.fmt.allocPrint(self.allocator, "{s}.karc", .{thread_id}) catch return;
        defer self.allocator.free(fname);
        const path = std.fs.path.join(self.allocator, &.{ self.dir, "archives", fname }) catch return;
        defer self.allocator.free(path);
        std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {};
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
            self.cache.threads.bytes = try self.queryRawJsonArray(
                \\SELECT COALESCE(t.summary_json, t.data) FROM threads t
                \\WHERE COALESCE(json_extract(CAST(t.data AS TEXT),'$.Role'),'') NOT IN ('dag-node','dag-node-readonly')
                \\ORDER BY COALESCE(julianday(NULLIF(json_extract(CAST(t.data AS TEXT),'$.LastActiveAt'),'')), julianday(NULLIF(t.last_active_at,'')), 0) DESC, t.ordinal DESC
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
                \\SELECT CASE WHEN state='queued' THEN data ELSE COALESCE(summary_json, data) END FROM runs
                \\WHERE state IN ('dispatching','running','cancelling','needs_reconcile','queued')
                \\   OR id IN (SELECT id FROM runs ORDER BY ordinal DESC LIMIT 256)
                \\ORDER BY ordinal DESC
            ,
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

    pub const TimelinePage = struct {
        entries_json: []u8,
        has_older: bool,
        has_newer: bool = false,
        first_seq: i64 = 0,
        before: i64 = 0,
    };

    const RawTimelineItem = struct {
        id: []const u8,
        seq: i64,
        raw: []const u8,
        // Charge the bytes actually read, before on-the-fly projection.
        source_len: usize,
        from_hot: bool,
        pinned: bool = false,
    };

    fn deinitRawTimelineItems(a: Allocator, list: *std.ArrayList(RawTimelineItem)) void {
        for (list.items) |it| {
            if (it.pinned) continue;
            a.free(it.id);
            a.free(it.raw);
        }
        list.deinit(a);
    }

    fn lessBySeq(_: void, lhs: RawTimelineItem, rhs: RawTimelineItem) bool {
        if (lhs.seq != rhs.seq) return lhs.seq < rhs.seq;
        return std.mem.order(u8, lhs.id, rhs.id) == .lt;
    }

    fn parseEntryMeta(a: Allocator, raw: []const u8) !struct { id: []u8, seq: i64 } {
        const Meta = struct { ID: []const u8 = "", Seq: i64 };
        var buf: [512]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&buf);
        var overflow: ?std.json.Parsed(Meta) = null;
        defer if (overflow) |parsed| parsed.deinit();
        const opts = std.json.ParseOptions{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last };
        const meta = shared.timeline_json.parseLeaky(Meta, scratch.allocator(), raw, opts) catch |err| switch (err) {
            error.OutOfMemory => blk: {
                overflow = try shared.timeline_json.parse(Meta, a, raw, opts);
                break :blk overflow.?.value;
            },
            else => return err,
        };
        if (meta.Seq < 0) return error.InvalidHistoryEntry;
        return .{ .id = try a.dupe(u8, meta.ID), .seq = meta.Seq };
    }

    fn stepRow(stmt: *sqlite.Stmt) !bool {
        return switch (sqlite.sqlite3_step(stmt)) {
            sqlite.ROW => true,
            sqlite.DONE => false,
            else => error.SqliteStepFailed,
        };
    }

    // The visitor owns only the rows in the requested range. Boundary rows
    // outside that range and the decoded archive frame are never duplicated.
    const PageRows = struct {
        a: Allocator,
        out: *std.ArrayList(RawTimelineItem),
        after: i64,
        before: i64,
        summaries: bool,
        pins: archive.Projection.Pins = .{},

        pub fn onLine(self: *PageRows, line: []const u8) !void {
            try self.onSummaryLine(line, null);
        }

        pub fn onProjectedRows(self: *PageRows, frame: *archive.Projection) !void {
            var pinned: ?bool = null;
            for (frame.rows.items) |row| {
                if (row.seq <= self.after or row.seq >= self.before) continue;
                if (pinned == null) pinned = self.pins.pin(frame);
                const id = if (pinned.?) row.id else try self.a.dupe(u8, row.id);
                errdefer if (!pinned.?) self.a.free(id);
                const raw = if (pinned.?) row.raw else try self.a.dupe(u8, row.raw);
                errdefer if (!pinned.?) self.a.free(raw);
                try self.out.append(self.a, .{
                    .id = id,
                    .raw = raw,
                    .seq = row.seq,
                    .source_len = row.source_len,
                    .from_hot = false,
                    .pinned = pinned.?,
                });
            }
        }

        pub fn onSummaryLine(self: *PageRows, line: []const u8, capture: ?*archive.Projection) !void {
            const raw = std.mem.trim(u8, line, " \r\t");
            if (raw.len < 2 or raw[0] != '{') return;
            // Project while the frame is borrowed. Large folded outputs
            // need neither a second scan for metadata nor a page-owned copy.
            var projected = if (self.summaries) try tool_summary.summary(self.a, raw) else null;
            defer if (projected) |bytes| self.a.free(bytes);
            const meta = try parseEntryMeta(self.a, projected orelse raw);
            errdefer self.a.free(meta.id);
            // Capture the entire frame before applying this query's exclusive
            // bounds. Hot rows still win in the normal merge after a cache hit.
            if (capture) |frame| {
                frame.remember(.{
                    .seq = meta.seq,
                    .id = meta.id,
                    .raw = projected orelse raw,
                    .source_len = raw.len,
                });
                if (frame.complete) {
                    self.a.free(meta.id);
                    return;
                }
                // The next row would exceed the capture limit, or storage
                // ran out. Flush the prefix once, then continue in order.
                try self.onProjectedRows(frame);
            }
            if (meta.seq <= self.after or meta.seq >= self.before) {
                self.a.free(meta.id);
                return;
            }
            const owned = projected orelse try self.a.dupe(u8, raw);
            projected = null;
            errdefer self.a.free(owned);
            try self.out.append(self.a, .{
                .id = meta.id,
                .seq = meta.seq,
                .raw = owned,
                .source_len = raw.len,
                .from_hot = false,
            });
        }
    };

    fn appendChunkLines(rows: *PageRows, codec: []const u8, payload: []const u8) !usize {
        if (payload.len == 0) return 0;
        const a = rows.a;
        const decoded = if (std.mem.eql(u8, codec, "zstd"))
            try c_libs.zstd.decompressAlloc(a, payload, 32 << 20)
        else if (codec.len == 0 or std.mem.eql(u8, codec, "raw") or std.mem.eql(u8, codec, "none"))
            null
        else
            return error.InvalidHistoryCodec;
        defer if (decoded) |buf| a.free(buf);
        const start = rows.out.items.len;
        var lines = std.mem.splitScalar(u8, decoded orelse payload, '\n');
        while (lines.next()) |line| try rows.onLine(line);
        return rows.out.items.len - start;
    }

    // The on-disk index orders chunks by max_seq. When min_seq order is
    // required, sort only rowids and look up payloads for the selected
    // chunks. This keeps large BLOBs out of SQLite's temporary sorter.
    const ChunkReader = struct {
        stmt: ?*sqlite.Stmt = null,

        fn deinit(self: *ChunkReader) void {
            if (self.stmt) |stmt| _ = sqlite.sqlite3_finalize(stmt);
        }

        fn fetch(self: *ChunkReader, db: *sqlite.Db, rowid: i64) !*sqlite.Stmt {
            if (self.stmt == null) {
                const sql = "SELECT codec, payload FROM timeline_chunks WHERE rowid=?";
                if (sqlite.sqlite3_prepare_v2(db, sql, -1, &self.stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
            }
            const stmt = self.stmt.?;
            if (sqlite.sqlite3_reset(stmt) != sqlite.OK or sqlite.sqlite3_bind_int64(stmt, 1, rowid) != sqlite.OK or
                sqlite.sqlite3_step(stmt) != sqlite.ROW) return error.SqliteStepFailed;
            return stmt;
        }
    };

    const HistoryExport = struct {
        store: *Store,
        thread: []const u8,
        before: i64,
        summaries: bool,
        hot: *sqlite.Stmt,
        hot_seq: ?i64 = null,
        writer: archive.Writer,
        raw_bytes: usize = 0,
        runtimes: std.StringHashMapUnmanaged([]u8) = .empty,
        looked_up_runtimes: bool = false,

        fn deinit(self: *HistoryExport) void {
            const a = self.store.allocator;
            self.writer.deinit();
            var it = self.runtimes.iterator();
            while (it.next()) |kv| {
                a.free(kv.key_ptr.*);
                a.free(kv.value_ptr.*);
            }
            self.runtimes.deinit(a);
        }

        fn advanceHot(self: *HistoryExport) !void {
            self.hot_seq = switch (sqlite.sqlite3_step(self.hot)) {
                sqlite.ROW => sqlite.sqlite3_column_int64(self.hot, 0),
                sqlite.DONE => null,
                else => return error.SqliteStepFailed,
            };
        }

        fn needsRuntime(line: []const u8) bool {
            return std.mem.indexOf(u8, line, "\"Runtime\":") == null and std.mem.indexOf(u8, line, "\"RunID\":") != null;
        }

        fn ensureRuntimes(self: *HistoryExport) void {
            if (self.looked_up_runtimes) return;
            self.store.loadThreadRunRuntimes(self.thread, &self.runtimes);
            self.looked_up_runtimes = true;
        }

        fn append(self: *HistoryExport, seq: i64, line: []const u8) !void {
            // Never publish a partial or ambiguous index. Interleaved legacy
            // chunks that cannot be merged in one pass use the page reader.
            if (seq <= self.writer.last or line.len < 2 or line[0] != '{' or line[line.len - 1] != '}') return error.InvalidHistoryOrder;
            // The transfer limit applies to the projected row. Even a large
            // stored log can have a small, fully navigable representation.
            const a = self.store.allocator;
            const projected = if (self.summaries) try tool_summary.summary(a, line) else null;
            defer if (projected) |buf| a.free(buf);
            const record = projected orelse line;
            if (record.len >= shared.karc.max_history_frame) return error.HistoryTooLarge;
            var enriched: ?[]u8 = null;
            defer if (enriched) |bytes| a.free(bytes);
            if (needsRuntime(record)) {
                self.ensureRuntimes();
                if (self.runtimes.count() > 0) {
                    if (extractRunIdAlloc(a, record)) |rid| {
                        defer a.free(rid);
                        if (self.runtimes.get(rid)) |rt| enriched = try injectRuntimeJsonAlloc(a, record, rt);
                    }
                }
            }
            const raw = enriched orelse record;
            self.raw_bytes += raw.len + 1;
            if (self.raw_bytes > shared.karc.max_history_raw or raw.len >= shared.karc.max_history_frame) return error.HistoryTooLarge;
            try self.writer.append(raw, seq);
        }

        fn flushHotBefore(self: *HistoryExport, upper: i64) !void {
            while (self.hot_seq) |seq| {
                if (seq >= upper) break;
                const line = std.mem.trim(u8, sqlite.columnSlice(self.hot, 1), " \r\n\t");
                try self.append(seq, line);
                try self.advanceHot();
            }
        }

        pub fn onFrame(self: *HistoryExport, fe: archive.FrameIndexEntry, bytes: []const u8) !void {
            // Inspect only selected frames. An oversized frame elsewhere
            // must not invalidate the on-disk index or the next sequence.
            if (fe.raw_len > 16 << 20) return error.HistoryTooLarge;
            try self.flushHotBefore(fe.min_seq);
            const whole = fe.max_seq < self.before and fe.raw_len <= shared.karc.max_history_frame and
                (self.hot_seq == null or self.hot_seq.? > fe.max_seq);
            const a = self.store.allocator;
            // Old archives have no completeness bit for Runtime. If this thread
            // can supply missing fields, check the lines before forwarding.
            if (whole) self.ensureRuntimes();
            const check_tools = self.summaries and fe.raw_len >= tool_summary.threshold;
            const inspect = !whole or self.runtimes.count() != 0 or check_tools;
            const decoded = if (inspect and fe.codec == archive.codec_zstd)
                try c_libs.zstd.decompressAlloc(a, bytes, fe.raw_len)
            else
                null;
            defer if (decoded) |buf| a.free(buf);
            const raw = decoded orelse bytes;
            if (inspect and raw.len != fe.raw_len) return error.CorruptKarc;
            if (whole) {
                const rewrite = if (!inspect) false else blk: {
                    var rows = std.mem.splitScalar(u8, raw, '\n');
                    while (rows.next()) |line| {
                        if (self.runtimes.count() != 0 and needsRuntime(line)) break :blk true;
                        if (check_tools and line.len >= tool_summary.threshold and std.mem.indexOf(u8, line, "\"tool\"") != null)
                            break :blk true;
                    }
                    break :blk false;
                };
                if (!rewrite) {
                    self.raw_bytes += fe.raw_len;
                    if (self.raw_bytes > shared.karc.max_history_raw) return error.HistoryTooLarge;
                    return self.writer.appendEncoded(fe, bytes);
                }
            }

            // A cutoff, hot replacement, oversized frame or enrichment needs
            // the normal row merger. Verify before giving the new bytes a CRC.
            if (shared.karc.archiveCrc(raw) != fe.crc32) return error.CorruptKarc;
            var rows = std.mem.splitScalar(u8, raw, '\n');
            while (rows.next()) |row| {
                const line = std.mem.trim(u8, row, " \t\r");
                if (line.len != 0) try self.onLine(line);
            }
        }

        pub fn onLine(self: *HistoryExport, line: []const u8) !void {
            const seq = try shared.karc.entrySeq(self.store.allocator, line);
            if (seq >= self.before) return;
            try self.flushHotBefore(seq);
            if (self.hot_seq == seq) return; // current copy supersedes archived row
            try self.append(seq, line);
        }
    };

    const HotRange = union(enum) {
        prefix: i64,
        page: struct { after: i64, before: i64, limit: i64 },
        changes: i64,
    };

    /// Every read of the hot timeline negotiates summaries the same way.
    /// CASE and COALESCE short circuit before SQLite loads the original BLOB.
    /// Pages fetch a sentinel row so callers can detect a truncated range.
    fn hotRows(self: *Store, thread_id: []const u8, summaries: bool, range: HotRange) !*sqlite.Stmt {
        const data = "CASE WHEN ?1 AND octet_length(data)>=" ++ std.fmt.comptimePrint("{d}", .{tool_summary.threshold}) ++
            " THEN coalesce((SELECT summary FROM timeline_tool_summaries WHERE entry_id=timeline.id),data) ELSE data END";
        const source = " FROM timeline INDEXED BY timeline_summary_lookup WHERE thread_id=?2 AND ";
        const page = "SELECT id,seq," ++ data ++ source;
        const sql: [:0]const u8 = switch (range) {
            .prefix => "SELECT seq," ++ data ++ source ++ "seq<?3 ORDER BY seq",
            .page => |p| if (p.after > 0)
                page ++ "seq>?3 AND seq<?4 ORDER BY seq LIMIT ?5"
            else
                page ++ "seq<?4 ORDER BY seq DESC LIMIT ?5",
            .changes => "SELECT " ++ data ++ " FROM timeline WHERE thread_id=?2 AND seq IN " ++
                "(SELECT CASE WHEN entry_seq=0 THEN seq ELSE entry_seq END FROM events WHERE seq>?3 AND thread_id=?2) ORDER BY seq",
        };
        var raw: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, -1, &raw, null) != sqlite.OK) return error.SqlitePrepareFailed;
        const stmt = raw.?;
        errdefer _ = sqlite.sqlite3_finalize(stmt);
        if (sqlite.sqlite3_bind_int64(stmt, 1, @intFromBool(summaries)) != sqlite.OK) return error.SqliteBindFailed;
        try sqlite.bindText(stmt, 2, thread_id);
        switch (range) {
            .prefix, .changes => |seq| if (sqlite.sqlite3_bind_int64(stmt, 3, seq) != sqlite.OK) return error.SqliteBindFailed,
            .page => |p| {
                if (sqlite.sqlite3_bind_int64(stmt, 3, p.after) != sqlite.OK or
                    sqlite.sqlite3_bind_int64(stmt, 4, p.before) != sqlite.OK or
                    sqlite.sqlite3_bind_int64(stmt, 5, p.limit + 1) != sqlite.OK) return error.SqliteBindFailed;
            },
        }
        return stmt;
    }

    /// Emit a single seekable image, keeping the current KARC block and at
    /// most one decoded warm chunk beside the compressed result.
    pub fn exportHistory(self: *Store, thread_id: []const u8, before: i64, summaries: bool) ![]u8 {
        const a = self.allocator;
        const hot = try self.hotRows(thread_id, summaries, .{ .prefix = before });
        defer _ = sqlite.sqlite3_finalize(hot);
        var out = HistoryExport{
            .store = self,
            .thread = thread_id,
            .before = before,
            .summaries = summaries,
            .hot = hot,
            .writer = try archive.Writer.init(a, .{
                .level = 1,
                .limit = shared.karc.max_history_bytes,
                .row_limit = 256,
                .group_large_rows = true,
            }),
        };
        defer out.deinit();
        try out.advanceHot();
        if (self.archivePathAlloc(thread_id)) |path| {
            defer a.free(path);
            archive.visitEncodedPrefix(a, path, before, &out) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        var chunks: ChunkReader = .{};
        defer chunks.deinit();
        const warm_sql = "SELECT rowid FROM timeline_chunks WHERE thread_id=? AND min_seq<? ORDER BY min_seq";
        var warm: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, warm_sql, -1, &warm, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(warm.?);
        try sqlite.bindText(warm.?, 1, thread_id);
        _ = sqlite.sqlite3_bind_int64(warm.?, 2, before);
        while (true) {
            switch (sqlite.sqlite3_step(warm.?)) {
                sqlite.ROW => {},
                sqlite.DONE => break,
                else => return error.SqliteStepFailed,
            }
            const data = try chunks.fetch(self.db, sqlite.sqlite3_column_int64(warm.?, 0));
            const codec = sqlite.columnSlice(data, 0);
            const payload = sqlite.columnSlice(data, 1);
            const decoded = if (std.mem.eql(u8, codec, "zstd"))
                try c_libs.zstd.decompressAlloc(a, payload, 32 << 20)
            else if (codec.len == 0 or std.mem.eql(u8, codec, "raw") or std.mem.eql(u8, codec, "none"))
                null
            else
                return error.InvalidHistoryCodec;
            defer if (decoded) |buf| a.free(buf);
            var lines = std.mem.splitScalar(u8, decoded orelse payload, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \r\t");
                if (trimmed.len != 0) try out.onLine(trimmed);
            }
        }
        try out.flushHotBefore(before);
        return out.writer.finish(false);
    }

    /// Query chronological timeline page merging BOTH hot `timeline` rows and warm-tier
    /// `timeline_chunks` (zstd/raw NDJSON), deduplicating by `ID` (hot wins).
    pub fn queryThreadTimelinePageAlloc(
        self: *Store,
        thread_id: []const u8,
        after_seq: i64,
        before_seq: i64,
        limit_in: i64,
    ) !TimelinePage {
        return self.timelinePage(thread_id, after_seq, before_seq, limit_in, 0, false);
    }

    /// Bound the initial JSON in bytes as well as rows. Explicit history
    /// reads, runtime handoffs and cursor deltas retain their own contracts.
    fn snapshotTail(self: *Store, thread_id: []const u8, after_seq: i64, summaries: bool) !TimelinePage {
        return self.timelinePage(thread_id, after_seq, 0, SnapshotTail.rows, SnapshotTail.byteLimit(after_seq), summaries);
    }

    const SnapshotTail = struct {
        store: *Store,
        thread: []const u8,
        after: i64,
        summaries: bool,

        const rows = 240;
        fn byteLimit(after: i64) usize {
            return if (after == 0) shared.karc.window_bytes else 0;
        }

        pub fn appendTo(self: @This(), _: Allocator, buffer: *std.ArrayList(u8)) !shared.frame.SegmentFlags {
            // Return even a partially grown allocation to the encoder on
            // error. addGenerated rolls its length back to the last segment.
            var rb = shared.json_raw.RawBuilder{ .buf = buffer.* };
            defer buffer.* = rb.buf;
            const page = try self.store.appendTimelinePage(&rb, self.thread, self.after, 0, rows, byteLimit(self.after), self.summaries);
            return .{ .delta = self.after > 0, .has_older = page.has_older };
        }
    };

    /// Read towards the live tail without skipping sparse sequences or a
    /// byte-limited range of large tools.
    pub fn forwardHistory(self: *Store, thread_id: []const u8, after: i64, before: i64, limit: i64, summaries: bool) !TimelinePage {
        if (after <= 0 or before <= after) return error.InvalidHistoryRange;
        return self.timelinePage(thread_id, after, before, limit, shared.karc.window_bytes, summaries);
    }

    /// Start near a navigation target instead of reading the tail first.
    /// If large tools crowd it out, use the observed span to leave room
    /// for the reply, then fall back to a page ending on the target itself.
    pub fn compactHistory(self: *Store, thread_id: []const u8, before: i64, target: i64, limit: i64, summaries: bool) !TimelinePage {
        if (before <= 0) return error.InvalidHistoryRange;
        var end = if (target > 0 and target < before)
            @min(before, target +| @max(1, @divTrunc(@min(limit, 1000), 2)))
        else
            before;
        var centered = false;
        while (true) {
            const page = try self.timelinePage(thread_id, 0, end, limit, shared.karc.window_bytes, summaries);
            if (target <= 0 or target >= end - 1 or page.first_seq <= target) return page;
            self.allocator.free(page.entries_json);
            const room = if (centered) 1 else @max(1, @divTrunc(end - page.first_seq, 2));
            end = target + room;
            centered = true;
        }
    }

    fn timelinePage(
        self: *Store,
        thread_id: []const u8,
        after_seq: i64,
        before_seq: i64,
        limit_in: i64,
        byte_limit: usize,
        summaries: bool,
    ) !TimelinePage {
        const a = self.allocator;
        if (thread_id.len == 0) return .{ .entries_json = try a.dupe(u8, "[]"), .has_older = false };
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var page = try self.appendTimelinePage(&rb, thread_id, after_seq, before_seq, limit_in, byte_limit, summaries);
        page.entries_json = try rb.buf.toOwnedSlice(a);
        return page;
    }

    /// Append the same JSON to a standalone page or a v2 frame. The returned
    /// slice borrows rb until the caller hands off its backing allocation.
    fn appendTimelinePage(
        self: *Store,
        rb: *shared.json_raw.RawBuilder,
        thread_id: []const u8,
        after_seq: i64,
        before_seq: i64,
        limit_in: i64,
        byte_limit: usize,
        summaries: bool,
    ) !TimelinePage {
        const a = self.allocator;
        std.debug.assert(thread_id.len != 0);
        const limit: usize = @intCast(@max(1, @min(limit_in, 1000)));
        const upper: i64 = if (before_seq > 0) before_seq else std.math.maxInt(i64);

        var items: std.ArrayList(RawTimelineItem) = .empty;
        defer deinitRawTimelineItems(a, &items);

        // 1. Hot rows from `timeline`
        var hot_count: usize = 0;
        var hot_bytes: usize = 0;
        var byte_cutoff = false;
        // Only skip older storage outside the range that can still affect
        // this page. A hot edit can be surrounded by older archived rows.
        var lower = if (after_seq > 0) after_seq else std.math.minInt(i64);
        var colder_upper = upper;
        {
            const stmt = try self.hotRows(thread_id, summaries, .{ .page = .{
                .after = after_seq,
                .before = upper,
                .limit = @intCast(limit),
            } });
            defer _ = sqlite.sqlite3_finalize(stmt);
            while (try stepRow(stmt)) {
                const raw_id = sqlite.columnSlice(stmt, 0);
                const seq = sqlite.sqlite3_column_int64(stmt, 1);
                const raw_data = sqlite.columnSlice(stmt, 2);
                if (raw_data.len == 0) continue;
                if (byte_limit != 0 and hot_count != 0 and hot_bytes + raw_data.len > byte_limit) {
                    byte_cutoff = true;
                    if (after_seq > 0) colder_upper = seq else lower = seq;
                    break;
                }
                hot_bytes += raw_data.len;
                const id_dup = try a.dupe(u8, raw_id);
                errdefer a.free(id_dup);
                const projected = if (summaries) try tool_summary.summary(a, raw_data) else null;
                const owned = projected orelse try a.dupe(u8, raw_data);
                errdefer a.free(owned);
                try items.append(a, .{
                    .id = id_dup,
                    .seq = seq,
                    .raw = owned,
                    .source_len = raw_data.len,
                    .from_hot = true,
                });
                hot_count += 1;
                if (hot_count == limit + 1) {
                    if (after_seq > 0) colder_upper = seq else lower = seq;
                }
            }
        }

        // 2. Merge all tiers in the overlapping range. Use indexed
        // max_seq order for backwards reads, small rowids for forwards.
        var rows = PageRows{ .a = a, .out = &items, .after = lower, .before = colder_upper, .summaries = summaries };
        defer rows.pins.deinit();
        var has_older_chunks = false;
        {
            const sql = if (after_seq > 0)
                "SELECT rowid FROM timeline_chunks WHERE thread_id=? AND max_seq>? AND min_seq<? ORDER BY min_seq ASC"
            else
                "SELECT codec, payload FROM timeline_chunks WHERE thread_id=? AND max_seq>? AND min_seq<? ORDER BY max_seq DESC";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
            defer _ = sqlite.sqlite3_finalize(stmt.?);
            try sqlite.bindText(stmt.?, 1, thread_id);
            _ = sqlite.sqlite3_bind_int64(stmt.?, 2, lower);
            _ = sqlite.sqlite3_bind_int64(stmt.?, 3, colder_upper);
            var chunks: ChunkReader = .{};
            defer chunks.deinit();
            var chunk_entries: usize = 0;
            var chunk_bytes: usize = 0;
            while (try stepRow(stmt.?)) {
                if ((after_seq <= 0 or byte_limit != 0) and (chunk_entries >= limit + 1 or
                    (byte_limit != 0 and chunk_entries > 1 and chunk_bytes > byte_limit)))
                {
                    has_older_chunks = true;
                    break;
                }
                const data = if (after_seq > 0)
                    try chunks.fetch(self.db, sqlite.sqlite3_column_int64(stmt.?, 0))
                else
                    stmt.?;
                const codec = sqlite.columnSlice(data, 0);
                const payload = sqlite.columnSlice(data, 1);
                const start = items.items.len;
                chunk_entries += try appendChunkLines(&rows, codec, payload);
                if (byte_limit != 0) {
                    for (items.items[start..]) |it| chunk_bytes += it.source_len;
                }
            }
        }

        // A full set of SQLite rows cannot rule out interleaved archived
        // messages. Seek only the overlapping frames, nearest boundary first.
        if (self.archivePathAlloc(thread_id)) |karc_path| {
            defer a.free(karc_path);
            archive.visitRangeFromFile(a, karc_path, lower, colder_upper, .{
                .rows = limit + 1,
                .bytes = byte_limit,
                .newest_first = after_seq <= 0,
                .cache = self.shared_archive_cache orelse &self.archive_cache,
            }, &rows) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }

        // 3. Deduplicate by ID (prefer hot rows over warm/archive rows) and sort chronologically.
        var by_id: std.StringHashMapUnmanaged(usize) = .empty;
        defer by_id.deinit(a);
        var deduped: std.ArrayList(RawTimelineItem) = .empty;
        defer deduped.deinit(a); // borrows slices owned by `items`
        try deduped.ensureTotalCapacityPrecise(a, items.items.len);
        try by_id.ensureTotalCapacity(a, @intCast(@min(items.items.len, limit + 1)));
        for (items.items) |it| {
            if (it.id.len == 0) {
                deduped.appendAssumeCapacity(it);
                continue;
            }
            const slot = try by_id.getOrPut(a, it.id);
            if (slot.found_existing) {
                const idx = slot.value_ptr.*;
                if (it.from_hot and !deduped.items[idx].from_hot) {
                    deduped.items[idx] = it;
                }
            } else {
                slot.value_ptr.* = deduped.items.len;
                deduped.appendAssumeCapacity(it);
            }
        }
        std.mem.sort(RawTimelineItem, deduped.items, {}, lessBySeq);

        var has_older = after_seq <= 0 and byte_cutoff;
        var has_newer = false;
        var view = deduped.items;
        if (after_seq > 0) {
            has_newer = byte_cutoff or has_older_chunks or view.len > limit;
            if (view.len > limit) view = view[0..limit];
            if (byte_limit != 0 and view.len > 1) {
                var bytes = view[0].source_len;
                var end: usize = 1;
                while (end < view.len and bytes + view[end].source_len <= byte_limit) : (end += 1) bytes += view[end].source_len;
                if (end < view.len) has_newer = true;
                view = view[0..end];
            }
        } else {
            if (view.len > limit) {
                has_older = true;
                view = view[view.len - limit ..];
            } else if (has_older_chunks) {
                has_older = true;
            }
            if (byte_limit != 0 and view.len > 1) {
                var first = view.len - 1;
                var bytes = view[first].source_len;
                while (first != 0 and bytes + view[first - 1].source_len <= byte_limit) {
                    first -= 1;
                    bytes += view[first].source_len;
                }
                if (first > 0) has_older = true;
                view = view[first..];
            }
        }

        // On an initial tail snapshot (`after_seq <= 0` and `before_seq <= 0`), carry forward
        // any thread `run_usage` records whose `run_id` scrolled past the visible window (e.g.
        // long tool-heavy threads or legacy compacted runs) right after the first row (preserving
        // `view[0].Seq` for older-history pagination) so session totals, cache hit %, and context %
        // stay complete across the whole thread without double-counting when older pages load.
        var fallback_usages: std.ArrayList([]u8) = .empty;
        defer {
            for (fallback_usages.items) |u| a.free(u);
            fallback_usages.deinit(a);
        }
        if (after_seq <= 0 and before_seq <= 0 and view.len > 0) {
            var present_usage_runs: std.StringHashMapUnmanaged(void) = .empty;
            defer {
                var kit = present_usage_runs.keyIterator();
                while (kit.next()) |k| a.free(k.*);
                present_usage_runs.deinit(a);
            }
            for (view) |it| {
                if (std.mem.indexOf(u8, it.raw, "\"Kind\":\"usage\"") == null) continue;
                if (extractRunIdAlloc(a, it.raw)) |rid| {
                    if (present_usage_runs.contains(rid)) {
                        a.free(rid);
                    } else {
                        present_usage_runs.put(a, rid, {}) catch a.free(rid);
                    }
                }
            }
            self.appendMissingRunUsageEntriesAlloc(a, thread_id, view[0].seq, &present_usage_runs, &fallback_usages);
        }

        // Enrich legacy warm-chunk / cold-archive entries that predate persisted `"Runtime"`
        // using this thread's run records (zero extra queries on the fast path).
        var run_runtimes: std.StringHashMapUnmanaged([]u8) = .empty;
        defer {
            var it_rt = run_runtimes.iterator();
            while (it_rt.next()) |kv| {
                a.free(kv.key_ptr.*);
                a.free(kv.value_ptr.*);
            }
            run_runtimes.deinit(a);
        }
        const need_runtime_enrich = for (view) |it| {
            if (std.mem.indexOf(u8, it.raw, "\"Runtime\":") == null and std.mem.indexOf(u8, it.raw, "\"RunID\":") != null) break true;
        } else false;
        if (need_runtime_enrich) {
            self.loadThreadRunRuntimes(thread_id, &run_runtimes);
        }

        // Reserve the exact JSON array size on the common path, before any
        // legacy runtime expansion. Avoid moving the prefix on every growth.
        const offset = rb.buf.items.len;
        var page_len: usize = 2 + (view.len + fallback_usages.items.len -| 1);
        for (view) |it| page_len += it.raw.len;
        for (fallback_usages.items) |row| page_len += row.len;
        try rb.buf.ensureTotalCapacityPrecise(a, try std.math.add(usize, offset, page_len));
        try rb.beginArray(a);
        var first = true;
        for (view, 0..) |it, idx| {
            var enriched: ?[]u8 = null;
            defer if (enriched) |buf| a.free(buf);
            if (run_runtimes.count() > 0 and std.mem.indexOf(u8, it.raw, "\"Runtime\":") == null) {
                if (extractRunIdAlloc(a, it.raw)) |rid| {
                    defer a.free(rid);
                    if (run_runtimes.get(rid)) |rt| {
                        enriched = injectRuntimeJsonAlloc(a, it.raw, rt) catch null;
                    }
                }
            }
            try rb.appendArrayRawItem(a, &first, enriched orelse it.raw);
            if (idx == 0) {
                for (fallback_usages.items) |u_raw| try rb.appendArrayRawItem(a, &first, u_raw);
            }
        }
        try rb.endArray(a);
        return .{
            .entries_json = rb.buf.items[offset..],
            .has_older = has_older,
            .has_newer = has_newer,
            .first_seq = if (view.len > 0) view[0].seq else 0,
            .before = before_seq,
        };
    }

    fn loadThreadRunRuntimes(self: *Store, thread_id: []const u8, out: *std.StringHashMapUnmanaged([]u8)) void {
        const a = self.allocator;
        const sql =
            \\SELECT r.id,
            \\       COALESCE(NULLIF(json_extract(CAST(r.data AS TEXT), '$.Runtime'), ''), u.runtime, '')
            \\FROM runs r
            \\LEFT JOIN run_usage u ON u.run_id = r.id
            \\WHERE r.thread_id = ?
        ;
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK or stmt == null) return;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        sqlite.bindText(stmt.?, 1, thread_id) catch return;
        while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
            const rid = sqlite.columnSlice(stmt.?, 0);
            const rt = std.mem.trim(u8, sqlite.columnSlice(stmt.?, 1), " \t\r\n");
            if (rid.len == 0 or rt.len == 0 or out.contains(rid)) continue;
            const k = a.dupe(u8, rid) catch continue;
            const v = a.dupe(u8, rt) catch {
                a.free(k);
                continue;
            };
            out.put(a, k, v) catch {
                a.free(k);
                a.free(v);
            };
        }
    }

    fn extractRunIdAlloc(a: Allocator, raw: []const u8) ?[]u8 {
        const View = struct { RunID: []const u8 = "" };
        const parsed = shared.timeline_json.parse(View, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        if (parsed.value.RunID.len == 0) return null;
        return a.dupe(u8, parsed.value.RunID) catch null;
    }

    fn injectRuntimeJsonAlloc(a: Allocator, raw: []const u8, rt: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return a.dupe(u8, raw);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "Runtime", rt);
        const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
        if (inner.len > 0) {
            try rb.appendRaw(a, ",");
            try rb.appendRaw(a, inner);
        }
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    const MarkerBatch = struct {
        store: *Store,
        markers: std.ArrayList(ParsedNavMarker) = .empty,

        fn deinit(batch: *MarkerBatch) void {
            for (batch.markers.items) |m| m.deinit(batch.store.allocator);
            batch.markers.deinit(batch.store.allocator);
        }

        fn collect(batch: *MarkerBatch, raw: []const u8, id: []const u8, seq: i64, run_id: []const u8) !void {
            const a = batch.store.allocator;
            const m = try batch.store.extractNavMarker(a, raw, id, seq, run_id) orelse return;
            errdefer m.deinit(a);
            try batch.markers.append(a, m);
        }

        pub fn onLine(batch: *MarkerBatch, line: []const u8) !void {
            try batch.collect(line, "", 0, "");
        }
    };

    fn markersReady(self: *Store, thread_id: []const u8) !bool {
        return self.hasRow("SELECT 1 FROM timeline_markers_state WHERE thread_id=?1 AND indexed>=2", thread_id);
    }

    fn scanMarkers(self: *Store, thread_id: []const u8) !MarkerBatch {
        const a = self.allocator;
        var batch = MarkerBatch{ .store = self };
        errdefer batch.deinit();

        // 1. Hot timeline rows (only decode rows matching user/input/steer).
        {
            // Projected tools cannot contain user markers. Exclude them
            // before loading either data or the trailing run_id column.
            const sql =
                \\SELECT id,seq,coalesce(run_id,''),data FROM timeline
                \\WHERE thread_id=? AND NOT EXISTS(SELECT 1 FROM timeline_tool_summaries WHERE entry_id=timeline.id)
                \\ORDER BY seq ASC
            ;
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
            defer _ = sqlite.sqlite3_finalize(stmt.?);
            try sqlite.bindText(stmt.?, 1, thread_id);
            while (true) {
                switch (sqlite.sqlite3_step(stmt.?)) {
                    sqlite.ROW => {},
                    sqlite.DONE => break,
                    else => return error.SqliteStepFailed,
                }
                const raw_id = sqlite.columnSlice(stmt.?, 0);
                const seq = sqlite.sqlite3_column_int64(stmt.?, 1);
                const raw_run_id = sqlite.columnSlice(stmt.?, 2);
                const raw_data = sqlite.columnSlice(stmt.?, 3);
                try batch.collect(raw_data, raw_id, seq, raw_run_id);
            }
        }

        // 2. Warm chunks from `timeline_chunks` (one-time backfill per thread).
        {
            const sql = "SELECT run_id, codec, payload FROM timeline_chunks WHERE thread_id=? ORDER BY max_seq ASC";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
            defer _ = sqlite.sqlite3_finalize(stmt.?);
            try sqlite.bindText(stmt.?, 1, thread_id);
            while (true) {
                switch (sqlite.sqlite3_step(stmt.?)) {
                    sqlite.ROW => {},
                    sqlite.DONE => break,
                    else => return error.SqliteStepFailed,
                }
                const chunk_run_id = sqlite.columnSlice(stmt.?, 0);
                const codec = sqlite.columnSlice(stmt.?, 1);
                const payload = sqlite.columnSlice(stmt.?, 2);
                if (payload.len == 0) continue;
                const compressed = std.mem.eql(u8, codec, "zstd");
                if (!compressed and codec.len > 0 and !std.mem.eql(u8, codec, "raw") and !std.mem.eql(u8, codec, "none")) return error.UnsupportedChunkCodec;
                const decoded = if (compressed) try c_libs.zstd.decompressAlloc(a, payload, 32 << 20) else null;
                defer if (decoded) |bytes| a.free(bytes);
                var lines = std.mem.splitScalar(u8, decoded orelse payload, '\n');
                while (lines.next()) |line| {
                    const trimmed = std.mem.trim(u8, line, " \r\t");
                    if (trimmed.len < 2 or trimmed[0] != '{') continue;
                    try batch.collect(trimmed, "", 0, chunk_run_id);
                }
            }
        }

        // 3. Cold `.karc` archive (one-time backfill per archived thread).
        if (self.archivePathAlloc(thread_id)) |karc_path| {
            defer a.free(karc_path);
            archive.visitRangeFromFile(a, karc_path, std.math.minInt(i64), std.math.maxInt(i64), .{}, &batch) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }

        return batch;
    }

    fn persistMarkers(self: *Store, thread_id: []const u8, batch: *const MarkerBatch) !void {
        // Persist all discovered markers + mark thread indexed in a single transaction.
        const own_tx = sqlite.sqlite3_get_autocommit(self.db) != 0;
        if (own_tx) try sqlite.exec(self.db, "BEGIN IMMEDIATE");
        errdefer if (own_tx) sqlite.exec(self.db, "ROLLBACK") catch {};
        if (batch.markers.items.len != 0) {
            const insert = try self.prepareMarkerUpsert(thread_id, true);
            defer _ = sqlite.sqlite3_finalize(insert);
            for (batch.markers.items) |m| try writeMarker(insert, m);
        }
        try self.stepBound("INSERT OR REPLACE INTO timeline_markers_state(thread_id,indexed) VALUES(?1,2)", thread_id);
        if (own_tx) try sqlite.exec(self.db, "COMMIT");
    }

    /// The caller's RPC thread owns this reader. Only the short transaction
    /// publishing a completed index needs to synchronise with the writer.
    pub fn readNavMarkers(self: *Store, writer: *Store, mu: *std.Io.Mutex, thread_id: []const u8) ![]u8 {
        if (thread_id.len == 0) return self.allocator.dupe(u8, "[]");
        if (!try self.markersReady(thread_id)) {
            var batch = try self.scanMarkers(thread_id);
            defer batch.deinit();
            const io = std.Io.Threaded.global_single_threaded.io();
            mu.lockUncancelable(io);
            defer mu.unlock(io);
            if (!try writer.hasRow("SELECT 1 FROM threads WHERE id=?1", thread_id)) return self.allocator.dupe(u8, "[]");
            if (!try writer.markersReady(thread_id)) try writer.persistMarkers(thread_id, &batch);
        }
        return self.indexedMarkers(thread_id);
    }

    pub fn queryThreadNavMarkersAlloc(self: *Store, thread_id: []const u8) ![]u8 {
        if (thread_id.len == 0) return self.allocator.dupe(u8, "[]");
        if (!try self.markersReady(thread_id)) {
            var batch = try self.scanMarkers(thread_id);
            defer batch.deinit();
            try self.persistMarkers(thread_id, &batch);
        }
        return self.indexedMarkers(thread_id);
    }

    fn indexedMarkers(self: *Store, thread_id: []const u8) ![]u8 {
        const a = self.allocator;

        const sql = "SELECT id, seq, kind, title, preview, started_at FROM timeline_markers WHERE thread_id=? ORDER BY seq ASC";
        var stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = sqlite.sqlite3_finalize(stmt.?);
        try sqlite.bindText(stmt.?, 1, thread_id);

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try rb.beginArray(a);
        var first_item = true;
        while (try stepRow(stmt.?)) {
            if (!first_item) try rb.appendRaw(a, ",");
            first_item = false;
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "ID", sqlite.columnSlice(stmt.?, 0));
            try rb.fieldInt(a, &f, "Seq", sqlite.sqlite3_column_int64(stmt.?, 1));
            try rb.fieldString(a, &f, "Kind", sqlite.columnSlice(stmt.?, 2));
            try rb.fieldString(a, &f, "Title", sqlite.columnSlice(stmt.?, 3));
            const prev = sqlite.columnSlice(stmt.?, 4);
            if (prev.len > 0) try rb.fieldString(a, &f, "Preview", prev);
            const started = sqlite.columnSlice(stmt.?, 5);
            if (started.len > 0) try rb.fieldString(a, &f, "StartedAt", started);
            try rb.endObject(a);
        }
        try rb.endArray(a);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn queryThreadTimelineRaw(self: *Store, thread_id: []const u8, after_seq: i64, limit: i64) ![]u8 {
        const page = try self.queryThreadTimelinePageAlloc(thread_id, after_seq, 0, limit);
        return page.entries_json;
    }

    /// A client cursor further behind than this gets a full page (Go deltaPageCap).
    const delta_page_cap: i64 = 1000;

    /// Timeline rows of `thread_id` that events after the event seq `cursor` changed,
    /// as a JSON array. Null when one of those events has no entry (a run or thread
    /// lifecycle change, a removal): then only a full page is correct. DraftSaved and
    /// QuotaUpdated never touch the timeline, so they keep the delta.
    pub fn changedTimelineEntriesAlloc(self: *Store, thread_id: []const u8, cursor: i64) !?[]u8 {
        return self.changedEntries(thread_id, cursor, false);
    }

    fn changedEntries(self: *Store, thread_id: []const u8, cursor: i64, summaries: bool) !?[]u8 {
        if (thread_id.len == 0) return null;
        {
            const sql = "SELECT COALESCE(MIN(seq), 0) FROM events";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
            defer _ = sqlite.sqlite3_finalize(stmt.?);
            if (sqlite.sqlite3_step(stmt.?) != sqlite.ROW) return error.SqliteStepFailed;
            const min_seq = sqlite.sqlite3_column_int64(stmt.?, 0);
            // If maintenance pruned events at or right after `cursor + 1`, the event log
            // no longer proves which timeline entries changed — force a full page.
            if ((min_seq == 0 and cursor > 0) or min_seq > cursor + 1) return null;
        }
        {
            const sql = "SELECT EXISTS(SELECT 1 FROM events WHERE seq>? AND (thread_id=? OR thread_id='') AND entry_seq IS NULL AND kind NOT IN ('DraftSaved','QuotaUpdated'))";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
            defer _ = sqlite.sqlite3_finalize(stmt.?);
            _ = sqlite.sqlite3_bind_int64(stmt.?, 1, cursor);
            try sqlite.bindText(stmt.?, 2, thread_id);
            if (sqlite.sqlite3_step(stmt.?) != sqlite.ROW) return error.SqliteStepFailed;
            if (sqlite.sqlite3_column_int64(stmt.?, 0) != 0) return null;
        }
        const stmt = try self.hotRows(thread_id, summaries, .{ .changes = cursor });
        defer _ = sqlite.sqlite3_finalize(stmt);
        const a = self.allocator;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.append(a, '[');
        var first = true;
        while (try stepRow(stmt)) {
            if (!first) try out.append(a, ',');
            first = false;
            const raw = sqlite.columnSlice(stmt, 0);
            const summary = if (summaries) try tool_summary.summary(a, raw) else null;
            defer if (summary) |bytes| a.free(bytes);
            try out.appendSlice(a, summary orelse raw);
        }
        try out.append(a, ']');
        return try out.toOwnedSlice(a);
    }

    /// Assemble full v1 JSON Snapshot straight from cached raw byte segments (0 Unmarshal / 0 reflect Marshal!).
    /// `cursor` is the CutoffSeq of the last snapshot that the client applied for this
    /// thread (TimelineCursors), or 0. With a recent cursor the timeline is a delta.
    pub fn buildSnapshotV1JsonAlloc(self: *Store, thread_id: []const u8, after_seq: i64, cursor: i64) ![]u8 {
        const cutoff = try self.maxEventSeq();
        const projects = try self.cachedProjects();
        const threads = try self.cachedThreads();
        const runs = try self.cachedRuns();
        const approvals = try self.cachedApprovals();
        const tasks = try self.cachedTasks();
        const use_cursor = after_seq == 0 and cursor > 0 and cursor <= cutoff and cutoff - cursor <= delta_page_cap;
        const delta = if (use_cursor) try self.changedTimelineEntriesAlloc(thread_id, cursor) else null;
        const page: TimelinePage = if (delta) |entries|
            .{ .entries_json = entries, .has_older = false }
        else
            try self.snapshotTail(thread_id, after_seq, false);
        defer self.allocator.free(page.entries_json);

        const is_delta = after_seq > 0 or delta != null;
        const nav_markers: ?[]u8 = if (!is_delta and thread_id.len > 0)
            self.queryThreadNavMarkersAlloc(thread_id) catch null
        else
            null;
        defer if (nav_markers) |nm| self.allocator.free(nm);

        self.rb.reset(self.allocator);
        var first = true;
        try self.rb.beginObject(self.allocator);
        try self.rb.fieldInt(self.allocator, &first, "CutoffSeq", cutoff);
        try self.rb.fieldInt(self.allocator, &first, "BrowserRevision", self.cache.browser_rev);
        try self.rb.fieldRaw(self.allocator, &first, "Projects", projects);
        try self.rb.fieldRaw(self.allocator, &first, "Threads", threads);
        try self.rb.fieldRaw(self.allocator, &first, "Runs", runs);
        try self.rb.fieldRaw(self.allocator, &first, "Timeline", page.entries_json);
        try self.rb.fieldBool(self.allocator, &first, "TimelineDelta", is_delta);
        try self.rb.fieldRaw(self.allocator, &first, "Approvals", approvals);
        try self.rb.fieldBool(self.allocator, &first, "HasOlder", page.has_older);
        if (nav_markers) |nm| try self.rb.fieldRaw(self.allocator, &first, "NavMarkers", nm);
        try self.rb.fieldRaw(self.allocator, &first, "Tasks", tasks);
        try self.rb.endObject(self.allocator);
        return self.allocator.dupe(u8, self.rb.bytes());
    }

    /// Assemble v2 `RawSegments` binary payload: skips any domain whose rev matches `known_revs`!
    /// When `cursor` (`TimelineCursors[thread_id]`) is recent, emits only changed timeline rows as a delta.
    pub fn buildSnapshotV2SegmentsAlloc(self: *Store, thread_id: []const u8, after_seq: i64, cursor: i64, known_revs: [6]u64) ![]u8 {
        return self.snapshotSegments(thread_id, after_seq, cursor, known_revs, false);
    }

    pub fn snapshotSegments(self: *Store, thread_id: []const u8, after_seq: i64, cursor: i64, known_revs: [6]u64, summaries: bool) ![]u8 {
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
            // A positive cursor equal to MAX(events.seq) proves there is
            // no event to replay at this cutoff. Preserve the empty delta
            // on the wire, including any separately changed static domains.
            if (after_seq == 0 and cursor > 0 and cursor == cutoff) {
                return enc.finishOwned(self.allocator, .{
                    .domain = .timeline,
                    .flags = .{ .delta = true },
                    .rev = @intCast(cutoff),
                    .bytes = "[]",
                });
            }
            const use_cursor = after_seq == 0 and cursor > 0 and cursor <= cutoff and cutoff - cursor <= delta_page_cap;
            const delta = if (use_cursor) try self.changedEntries(thread_id, cursor, summaries) else null;
            const rev: u64 = @intCast(@max(0, cutoff));
            if (delta) |entries| {
                defer self.allocator.free(entries);
                return enc.finishOwned(self.allocator, .{
                    .domain = .timeline,
                    .flags = .{ .delta = true },
                    .rev = rev,
                    .bytes = entries,
                });
            }
            try enc.addGenerated(self.allocator, .timeline, rev, SnapshotTail{
                .store = self,
                .thread = thread_id,
                .after = after_seq,
                .summaries = summaries,
            });
        }
        return enc.finishOwned(self.allocator, null);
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
            const sql = "SELECT COALESCE(worktree,''), COALESCE(project_id,''), json_extract(CAST(data AS TEXT),'$.WorkspaceMode'), json_extract(CAST(data AS TEXT),'$.WorkspaceInode') FROM threads WHERE id=? LIMIT 1";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK) {
                defer _ = sqlite.sqlite3_finalize(stmt.?);
                try sqlite.bindText(stmt.?, 1, thread_id);
                if (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                    const wt = sqlite.columnSlice(stmt.?, 0);
                    if (std.mem.eql(u8, sqlite.columnSlice(stmt.?, 2), "agenticfs")) {
                        if (wt.len == 0) return error.WorkspaceNeedsActivation;
                        const inode = @import("../agenticfs/path.zig").inode(wt) catch return error.WorkspaceIdentityChanged;
                        if (inode != @as(u64, @bitCast(sqlite.sqlite3_column_int64(stmt.?, 3)))) return error.WorkspaceIdentityChanged;
                    }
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
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const tmp = arena.allocator();

        const projects_count = self.queryScalarI64("SELECT COUNT(*) FROM projects WHERE id!='__dag_headless__'");

        const now_sec = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
        const today_lt = UsageLocalTime.from(now_sec) orelse UsageLocalTime{
            .second = 0,
            .minute = 0,
            .hour = 0,
            .day = 1,
            .month = 0,
            .year = 126,
            .weekday = 4,
            .yearday = 0,
            .dst = 0,
            .offset = 0,
            .zone = null,
        };
        const today_civil = daysFromCivil(today_lt.year + 1900, @intCast(today_lt.month + 1), @intCast(today_lt.day));
        const start_civil = today_civil - 29;

        const DayBucket = struct {
            date: [10]u8 = undefined,
            turns: i64 = 0,
            total_tokens: i64 = 0,
            input_tokens: i64 = 0,
            output_tokens: i64 = 0,
            cache_read_tokens: i64 = 0,
            cache_write_tokens: i64 = 0,
        };
        var daily: [30]DayBucket = @splat(.{});
        var day_index: std.StringHashMapUnmanaged(usize) = .empty;
        for (0..30) |i| {
            const c = civilFromDays(start_civil + @as(i64, @intCast(i)));
            _ = std.fmt.bufPrint(&daily[i].date, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(@max(0, c.y))), c.m, c.d }) catch {};
            try day_index.put(tmp, daily[i].date[0..10], i);
        }

        var hourly_turns: [24]i64 = @splat(0);
        var weekday_turns: [7]i64 = @splat(0);

        const ThreadMeta = struct {
            runtime: []const u8,
            model: []const u8,
            project_id: []const u8,
        };
        var thread_map: std.StringHashMapUnmanaged(ThreadMeta) = .empty;

        const RtAccum = struct {
            runtime: []const u8,
            threads: i64 = 0,
            turns: i64 = 0,
            total_tokens: i64 = 0,
            input_tokens: i64 = 0,
            output_tokens: i64 = 0,
            cache_read_tokens: i64 = 0,
            cache_write_tokens: i64 = 0,
            speed: shared.token_rate.Average = .{},
        };
        var rt_map: std.StringHashMapUnmanaged(*RtAccum) = .empty;
        const canonical_rts = [_][]const u8{ "codex", "claude", "agy", "pi", "dim" };
        for (canonical_rts) |cid| {
            const slot = try tmp.create(RtAccum);
            slot.* = .{ .runtime = cid };
            try rt_map.put(tmp, cid, slot);
        }

        const ProjAccum = struct {
            project_id: []const u8,
            threads: i64 = 0,
            turns: i64 = 0,
            total_tokens: i64 = 0,
        };
        var proj_map: std.StringHashMapUnmanaged(*ProjAccum) = .empty;

        const ModelAccum = struct {
            runtime: []const u8,
            model: []const u8,
            turns: i64 = 0,
            total_tokens: i64 = 0,
            input_tokens: i64 = 0,
            output_tokens: i64 = 0,
            cache_read_tokens: i64 = 0,
            cache_write_tokens: i64 = 0,
            speed: shared.token_rate.Average = .{},
        };
        var model_map: std.StringHashMapUnmanaged(*ModelAccum) = .empty;

        const ensureRt = struct {
            fn run(alloc: Allocator, map: *std.StringHashMapUnmanaged(*RtAccum), raw: []const u8) !*RtAccum {
                const tr = std.mem.trim(u8, raw, " \t\r\n");
                const key = if (tr.len > 0) try std.ascii.allocLowerString(alloc, tr) else "unknown";
                if (map.get(key)) |existing| return existing;
                const slot = try alloc.create(RtAccum);
                slot.* = .{ .runtime = key };
                try map.put(alloc, key, slot);
                return slot;
            }
        }.run;

        const ensureProj = struct {
            fn run(alloc: Allocator, map: *std.StringHashMapUnmanaged(*ProjAccum), pid: []const u8) !?*ProjAccum {
                if (pid.len == 0 or std.mem.eql(u8, pid, "__dag_headless__")) return null;
                if (map.get(pid)) |existing| return existing;
                const key = try alloc.dupe(u8, pid);
                const slot = try alloc.create(ProjAccum);
                slot.* = .{ .project_id = key };
                try map.put(alloc, key, slot);
                return slot;
            }
        }.run;

        const ensureModel = struct {
            fn run(alloc: Allocator, map: *std.StringHashMapUnmanaged(*ModelAccum), rt: []const u8, model_raw: []const u8) !?*ModelAccum {
                const trimmed = std.mem.trim(u8, model_raw, " \t\r\n");
                if (trimmed.len == 0) return null;
                const lower_m = try std.ascii.allocLowerString(alloc, trimmed);
                const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ rt, lower_m });
                if (map.get(key)) |existing| return existing;
                const slot = try alloc.create(ModelAccum);
                slot.* = .{ .runtime = rt, .model = try alloc.dupe(u8, trimmed) };
                try map.put(alloc, key, slot);
                return slot;
            }
        }.run;

        var threads_count: i64 = 0;
        {
            const sql = "SELECT id, project_id, COALESCE(json_extract(CAST(data AS TEXT),'$.Runtime'),''), COALESCE(json_extract(CAST(data AS TEXT),'$.Model'),'') FROM threads";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK and stmt != null) {
                defer _ = sqlite.sqlite3_finalize(stmt.?);
                while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                    threads_count += 1;
                    const tid = try tmp.dupe(u8, sqlite.columnSlice(stmt.?, 0));
                    const pid = try tmp.dupe(u8, sqlite.columnSlice(stmt.?, 1));
                    const rt_raw = sqlite.columnSlice(stmt.?, 2);
                    const model_raw = sqlite.columnSlice(stmt.?, 3);
                    const ra = try ensureRt(tmp, &rt_map, rt_raw);
                    ra.threads += 1;
                    if (try ensureProj(tmp, &proj_map, pid)) |ps| ps.threads += 1;
                    try thread_map.put(tmp, tid, .{
                        .runtime = ra.runtime,
                        .model = try tmp.dupe(u8, std.mem.trim(u8, model_raw, " \t\r\n")),
                        .project_id = pid,
                    });
                }
            }
        }

        const RunMeta = struct {
            thread_id: []const u8,
            day_key: []const u8,
            dur_ms: i64,
        };
        var run_map: std.StringHashMapUnmanaged(RunMeta) = .empty;
        var completed_runs: i64 = 0;
        var active_runs: i64 = 0;
        var failed_runs: i64 = 0;
        var total_duration_ms: i64 = 0;

        {
            const sql = "SELECT id, thread_id, state, COALESCE(json_extract(CAST(data AS TEXT),'$.CreatedAt'),''), COALESCE(json_extract(CAST(data AS TEXT),'$.StartedAt'),''), COALESCE(json_extract(CAST(data AS TEXT),'$.FinishedAt'),'') FROM runs";
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK and stmt != null) {
                defer _ = sqlite.sqlite3_finalize(stmt.?);
                while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                    const rid = try tmp.dupe(u8, sqlite.columnSlice(stmt.?, 0));
                    const tid = try tmp.dupe(u8, sqlite.columnSlice(stmt.?, 1));
                    const state = sqlite.columnSlice(stmt.?, 2);
                    const created_ms = parseRfc3339Ms(sqlite.columnSlice(stmt.?, 3));
                    const started_ms = parseRfc3339Ms(sqlite.columnSlice(stmt.?, 4));
                    const finished_ms = parseRfc3339Ms(sqlite.columnSlice(stmt.?, 5));
                    const ts_ms = created_ms orelse started_ms orelse finished_ms;

                    var day_key: []const u8 = "";
                    var lt_opt: ?UsageLocalTime = null;
                    if (ts_ms) |ms| {
                        if (UsageLocalTime.from(@divTrunc(ms, 1000))) |lt| {
                            lt_opt = lt;
                            var dbuf: [10]u8 = undefined;
                            day_key = try tmp.dupe(u8, formatLocalDateBuf(lt, &dbuf));
                        }
                    }
                    var dur_ms: i64 = 0;
                    if (started_ms != null and finished_ms != null and finished_ms.? > started_ms.?) {
                        dur_ms = finished_ms.? - started_ms.?;
                    }
                    try run_map.put(tmp, rid, .{ .thread_id = tid, .day_key = day_key, .dur_ms = dur_ms });

                    if (std.mem.eql(u8, state, "completed")) {
                        completed_runs += 1;
                    } else if (std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "dispatching") or std.mem.eql(u8, state, "cancelling")) {
                        active_runs += 1;
                    } else if (std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "error") or std.mem.eql(u8, state, "interrupted")) {
                        failed_runs += 1;
                    }
                    if (dur_ms > 0) total_duration_ms += dur_ms;

                    if (!std.mem.eql(u8, state, "queued") and !std.mem.eql(u8, state, "cancelled")) {
                        if (day_key.len > 0) {
                            if (day_index.get(day_key)) |idx| daily[idx].turns += 1;
                        }
                        if (lt_opt) |lt| {
                            if (lt.hour >= 0 and lt.hour < 24) hourly_turns[@intCast(lt.hour)] += 1;
                            const wd: usize = @intCast(@mod(lt.weekday + 6, 7));
                            weekday_turns[wd] += 1;
                        }
                        if (thread_map.get(tid)) |tm| {
                            const ra = try ensureRt(tmp, &rt_map, tm.runtime);
                            ra.turns += 1;
                            if (try ensureProj(tmp, &proj_map, tm.project_id)) |ps| ps.turns += 1;
                            if (try ensureModel(tmp, &model_map, tm.runtime, tm.model)) |ma| {
                                ma.turns += 1;
                            }
                        }
                    }
                }
            }
        }

        var total_tokens: i64 = 0;
        var input_tokens: i64 = 0;
        var output_tokens: i64 = 0;
        var cache_read_tokens: i64 = 0;
        var cache_write_tokens: i64 = 0;
        var usage_dur_ms: i64 = 0;
        var global_speed: shared.token_rate.Average = .{};

        {
            const sql =
                \\SELECT run_id, thread_id, day_key, total_tokens, input_tokens, output_tokens,
                \\       cache_read_tokens, cache_write_tokens, duration_ms, tokens_per_sec, runtime,
                \\       CASE WHEN json_valid(raw_text) THEN json_extract(raw_text, '$.usage_scope') END,
                \\       CASE WHEN json_valid(raw_text) THEN json_type(raw_text, '$.cache_known') IS NOT NULL END
                \\FROM run_usage
            ;
            var stmt: ?*sqlite.Stmt = null;
            if (sqlite.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) == sqlite.OK and stmt != null) {
                defer _ = sqlite.sqlite3_finalize(stmt.?);
                while (sqlite.sqlite3_step(stmt.?) == sqlite.ROW) {
                    const rid = sqlite.columnSlice(stmt.?, 0);
                    var tid = sqlite.columnSlice(stmt.?, 1);
                    const stored_day = sqlite.columnSlice(stmt.?, 2);
                    var tot = sqlite.sqlite3_column_int64(stmt.?, 3);
                    const inp = sqlite.sqlite3_column_int64(stmt.?, 4);
                    const out_t = sqlite.sqlite3_column_int64(stmt.?, 5);
                    const cr = sqlite.sqlite3_column_int64(stmt.?, 6);
                    const cw = sqlite.sqlite3_column_int64(stmt.?, 7);
                    const dms = sqlite.sqlite3_column_int64(stmt.?, 8);
                    const reported = sqlite.sqlite3_column_double(stmt.?, 9);
                    const runtime = sqlite.columnSlice(stmt.?, 10);
                    const scope = sqlite.columnSlice(stmt.?, 11);
                    const has_cache_field = sqlite.sqlite3_column_int64(stmt.?, 12) != 0;

                    if (tot == 0 and (inp > 0 or cr > 0 or cw > 0 or out_t > 0)) {
                        tot = inp + cr + cw + out_t;
                    }
                    total_tokens += tot;
                    input_tokens += inp;
                    output_tokens += out_t;
                    cache_read_tokens += cr;
                    cache_write_tokens += cw;
                    if (dms > 0) usage_dur_ms += dms;
                    var day_key: []const u8 = stored_day;
                    var elapsed_ms = dms;
                    if (rid.len > 0) {
                        if (run_map.get(rid)) |rm| {
                            if (tid.len == 0) tid = rm.thread_id;
                            if (rm.day_key.len > 0) day_key = rm.day_key;
                            if (elapsed_ms == 0) elapsed_ms = rm.dur_ms;
                        }
                    }
                    const meta = thread_map.get(tid);
                    const rt = if (runtime.len == 0 and meta != null) meta.?.runtime else runtime;
                    const source = shared.token_rate.Scope.resolve(rt, scope, has_cache_field);
                    const tps = source.rate(out_t, elapsed_ms, 0, reported);
                    global_speed.add(out_t, tps);
                    if (day_key.len > 0) {
                        if (day_index.get(day_key)) |idx| {
                            daily[idx].total_tokens += tot;
                            daily[idx].input_tokens += inp;
                            daily[idx].output_tokens += out_t;
                            daily[idx].cache_read_tokens += cr;
                            daily[idx].cache_write_tokens += cw;
                        }
                    }
                    if (meta) |tm| {
                        const ra = try ensureRt(tmp, &rt_map, tm.runtime);
                        ra.total_tokens += tot;
                        ra.input_tokens += inp;
                        ra.output_tokens += out_t;
                        ra.cache_read_tokens += cr;
                        ra.cache_write_tokens += cw;
                        ra.speed.add(out_t, tps);
                        if (try ensureProj(tmp, &proj_map, tm.project_id)) |ps| ps.total_tokens += tot;
                        if (try ensureModel(tmp, &model_map, tm.runtime, tm.model)) |ma| {
                            ma.total_tokens += tot;
                            ma.input_tokens += inp;
                            ma.output_tokens += out_t;
                            ma.cache_read_tokens += cr;
                            ma.cache_write_tokens += cw;
                            ma.speed.add(out_t, tps);
                        }
                    }
                }
            }
        }

        if (usage_dur_ms > total_duration_ms) total_duration_ms = usage_dur_ms;

        // Collect sorted lists
        var rts_out: std.ArrayList(*RtAccum) = .empty;
        for (canonical_rts) |cid| {
            if (rt_map.get(cid)) |ra| try rts_out.append(tmp, ra);
        }
        var rt_it = rt_map.iterator();
        while (rt_it.next()) |kv| {
            const k = kv.key_ptr.*;
            var is_canon = false;
            for (canonical_rts) |cid| if (std.mem.eql(u8, k, cid)) {
                is_canon = true;
                break;
            };
            const ra = kv.value_ptr.*;
            if (!is_canon and (ra.threads > 0 or ra.turns > 0 or ra.total_tokens > 0)) {
                try rts_out.append(tmp, ra);
            }
        }

        var models_out: std.ArrayList(*ModelAccum) = .empty;
        var m_it = model_map.valueIterator();
        while (m_it.next()) |mp| {
            if (mp.*.turns > 0 or mp.*.total_tokens > 0) try models_out.append(tmp, mp.*);
        }
        std.mem.sort(*ModelAccum, models_out.items, {}, struct {
            fn lt(_: void, x: *ModelAccum, y: *ModelAccum) bool {
                if (x.total_tokens != y.total_tokens) return x.total_tokens > y.total_tokens;
                if (x.turns != y.turns) return x.turns > y.turns;
                return std.mem.lessThan(u8, x.model, y.model);
            }
        }.lt);

        var projs_out: std.ArrayList(*ProjAccum) = .empty;
        var p_it = proj_map.valueIterator();
        while (p_it.next()) |pp| try projs_out.append(tmp, pp.*);
        std.mem.sort(*ProjAccum, projs_out.items, {}, struct {
            fn lt(_: void, x: *ProjAccum, y: *ProjAccum) bool {
                if (x.total_tokens != y.total_tokens) return x.total_tokens > y.total_tokens;
                if (x.turns != y.turns) return x.turns > y.turns;
                if (x.threads != y.threads) return x.threads > y.threads;
                return std.mem.lessThan(u8, x.project_id, y.project_id);
            }
        }.lt);

        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &f, "projects", projects_count);
        try rb.fieldInt(a, &f, "threads", threads_count);
        try rb.fieldInt(a, &f, "completed_runs", completed_runs);
        try rb.fieldInt(a, &f, "active_runs", active_runs);
        try rb.fieldInt(a, &f, "failed_runs", failed_runs);
        try rb.fieldInt(a, &f, "total_tokens", total_tokens);
        try rb.fieldInt(a, &f, "input_tokens", input_tokens);
        try rb.fieldInt(a, &f, "output_tokens", output_tokens);
        try rb.fieldInt(a, &f, "cache_read_tokens", cache_read_tokens);
        try rb.fieldInt(a, &f, "cache_write_tokens", cache_write_tokens);
        try rb.fieldInt(a, &f, "total_duration_ms", total_duration_ms);
        try appendFieldF64OneDec(&rb, a, &f, "avg_tok_per_sec", global_speed.value());

        try rb.fieldKey(a, &f, "daily");
        try rb.beginArray(a);
        for (daily, 0..) |d, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var fd = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &fd, "date", d.date[0..10]);
            try rb.fieldInt(a, &fd, "turns", d.turns);
            try rb.fieldInt(a, &fd, "total_tokens", d.total_tokens);
            try rb.fieldInt(a, &fd, "input_tokens", d.input_tokens);
            try rb.fieldInt(a, &fd, "output_tokens", d.output_tokens);
            try rb.fieldInt(a, &fd, "cache_read_tokens", d.cache_read_tokens);
            try rb.fieldInt(a, &fd, "cache_write_tokens", d.cache_write_tokens);
            try rb.endObject(a);
        }
        try rb.endArray(a);

        try rb.fieldKey(a, &f, "hourly_turns");
        try rb.beginArray(a);
        for (hourly_turns, 0..) |hv, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var b: [24]u8 = undefined;
            try rb.appendRaw(a, std.fmt.bufPrint(&b, "{d}", .{hv}) catch "0");
        }
        try rb.endArray(a);

        try rb.fieldKey(a, &f, "weekday_turns");
        try rb.beginArray(a);
        for (weekday_turns, 0..) |wv, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var b: [24]u8 = undefined;
            try rb.appendRaw(a, std.fmt.bufPrint(&b, "{d}", .{wv}) catch "0");
        }
        try rb.endArray(a);

        try rb.fieldKey(a, &f, "by_runtime");
        try rb.beginArray(a);
        for (rts_out.items, 0..) |ra, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var fr = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &fr, "runtime", ra.runtime);
            try rb.fieldInt(a, &fr, "threads", ra.threads);
            try rb.fieldInt(a, &fr, "turns", ra.turns);
            try rb.fieldInt(a, &fr, "total_tokens", ra.total_tokens);
            try rb.fieldInt(a, &fr, "input_tokens", ra.input_tokens);
            try rb.fieldInt(a, &fr, "output_tokens", ra.output_tokens);
            try rb.fieldInt(a, &fr, "cache_read_tokens", ra.cache_read_tokens);
            try rb.fieldInt(a, &fr, "cache_write_tokens", ra.cache_write_tokens);
            try appendFieldF64OneDec(&rb, a, &fr, "avg_tok_per_sec", ra.speed.value());
            try rb.endObject(a);
        }
        try rb.endArray(a);

        try rb.fieldKey(a, &f, "by_model");
        try rb.beginArray(a);
        for (models_out.items, 0..) |ma, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var fm = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &fm, "runtime", ma.runtime);
            try rb.fieldString(a, &fm, "model", ma.model);
            try rb.fieldInt(a, &fm, "turns", ma.turns);
            try rb.fieldInt(a, &fm, "total_tokens", ma.total_tokens);
            try rb.fieldInt(a, &fm, "input_tokens", ma.input_tokens);
            try rb.fieldInt(a, &fm, "cache_read_tokens", ma.cache_read_tokens);
            try rb.fieldInt(a, &fm, "cache_write_tokens", ma.cache_write_tokens);
            try appendFieldF64OneDec(&rb, a, &fm, "avg_tok_per_sec", ma.speed.value());
            try rb.endObject(a);
        }
        try rb.endArray(a);

        try rb.fieldKey(a, &f, "by_project");
        try rb.beginArray(a);
        for (projs_out.items, 0..) |ps, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var fp = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &fp, "project_id", ps.project_id);
            try rb.fieldInt(a, &fp, "threads", ps.threads);
            try rb.fieldInt(a, &fp, "turns", ps.turns);
            try rb.fieldInt(a, &fp, "total_tokens", ps.total_tokens);
            try rb.endObject(a);
        }
        try rb.endArray(a);

        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    fn sumDirBytes(io: std.Io, base: []const u8, sub: []const u8) i64 {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ base, sub }) catch return 0;
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
        defer dir.close(io);
        var total: i64 = 0;
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind != .file) continue;
            if (dir.statFile(io, ent.name, .{ .follow_symlinks = false })) |st| {
                total +|= @intCast(st.size);
            } else |_| {}
        }
        return total;
    }

    pub fn queryStorageStatsJsonAlloc(self: *Store) ![]u8 {
        const active_threads = self.queryScalarI64("SELECT COUNT(*) FROM threads WHERE storage_tier <> 'archived'");
        const archived_threads = self.queryScalarI64("SELECT COUNT(*) FROM threads WHERE storage_tier = 'archived'");
        const hot_rows = self.queryScalarI64("SELECT COUNT(*) FROM timeline");
        const warm_chunk_rows = self.queryScalarI64("SELECT COUNT(*) FROM timeline_chunks");
        const ev_rows = self.queryScalarI64("SELECT COUNT(*) FROM events");
        const cmd_rows = self.queryScalarI64("SELECT COUNT(*) FROM commands");
        const page_size = self.queryScalarI64("PRAGMA page_size");
        const freelist_count = self.queryScalarI64("PRAGMA freelist_count");
        const reclaimable_bytes = page_size *| freelist_count;
        var db_bytes: i64 = 0;
        var wal_bytes: i64 = 0;
        var archives_bytes: i64 = 0;
        var artifacts_bytes: i64 = 0;
        var backups_bytes: i64 = 0;
        var attachments_bytes: i64 = 0;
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
            archives_bytes = sumDirBytes(io, self.dir, "archives");
            artifacts_bytes = sumDirBytes(io, self.dir, "artifacts");
            backups_bytes = sumDirBytes(io, self.dir, "backups");
            attachments_bytes = sumDirBytes(io, self.dir, "attachments");
        }
        const total_managed = db_bytes +| wal_bytes +| archives_bytes +| artifacts_bytes +| backups_bytes +| attachments_bytes;
        return std.fmt.allocPrint(
            self.allocator,
            "{{\"store\":{{\"db_bytes\":{d},\"wal_bytes\":{d},\"archives_bytes\":{d},\"artifacts_bytes\":{d},\"backups_bytes\":{d},\"reclaimable_bytes\":{d},\"hot_timeline_rows\":{d},\"warm_chunk_rows\":{d},\"archived_threads\":{d},\"active_threads\":{d},\"event_rows\":{d},\"command_rows\":{d}}},\"attachments_bytes\":{d},\"total_managed_bytes\":{d},\"storage_config\":{{}}}}",
            .{ db_bytes, wal_bytes, archives_bytes, artifacts_bytes, backups_bytes, reclaimable_bytes, hot_rows, warm_chunk_rows, archived_threads, active_threads, ev_rows, cmd_rows, attachments_bytes, total_managed },
        );
    }
};

test "unchanged cursor preserves the empty timeline delta without masking paging or static updates" {
    const t = std.testing;
    const a = t.allocator;
    var db = try Store.open(a, ":memory:");
    defer db.close();
    try db.upsertProject("p", "/repo", "{\"ID\":\"p\"}");
    try db.upsertThread("t", "p", "/repo", 1, "hot", "", "{\"ID\":\"t\"}", "{\"ID\":\"t\"}");
    const entry = "{\"ID\":\"e\",\"ThreadID\":\"t\",\"Seq\":2,\"Text\":\"retained\"}";
    try db.upsertTimelineEntry("e", "t", "", 2, entry);
    const cursor = try db.emitEvent("EntryUpdated", "codex", "t", "", 0, 2);
    try t.expect(cursor > 0);
    for ([_]struct { after: i64, cursor: i64, delta: bool, empty: bool }{
        .{ .after = 0, .cursor = cursor, .delta = true, .empty = true },
        .{ .after = 1, .cursor = cursor, .delta = true, .empty = false },
        .{ .after = 0, .cursor = cursor + 1, .delta = false, .empty = false },
        .{ .after = 0, .cursor = 0, .delta = false, .empty = false },
    }) |case| {
        const bytes = try db.snapshotSegments("t", case.after, case.cursor, @splat(0), true);
        defer a.free(bytes);
        const segments = try shared.frame.RawSegmentsView.parse(bytes);
        try t.expectEqual(cursor, segments.cutoff_seq);
        var it = segments.iterator();
        var timeline = false;
        var projects = false;
        while (try it.next()) |seg| switch (seg.domain) {
            .projects => projects = true,
            .timeline => {
                timeline = true;
                try t.expectEqual(case.delta, seg.flags.delta);
                try t.expectEqualStrings(if (case.empty) "[]" else "[" ++ entry ++ "]", seg.bytes);
            },
            else => {},
        };
        try t.expect(projects and timeline);
    }
}

test "oversized in-progress tools never displace the live tail and retain exact details" {
    const t = std.testing;
    const a = t.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();
    try st.upsertProject("p", "/repo", "{}");
    try st.upsertThread("t", "p", "/repo", 1, "hot", "", "{}", "{}");
    try st.upsertTimelineEntry("first", "t", "r", 1,
        \\{"ID":"first","Seq":1,"Kind":"input","Text":"question"}
    );
    const cursor = try st.emitEvent("EntryUpdated", "codex", "t", "r", 0, 1);
    const output = try a.alloc(u8, shared.karc.max_history_frame);
    defer a.free(output);
    @memset(output, 'x');
    const line = try std.json.Stringify.valueAlloc(a, .{
        .ID = "big",
        .Seq = 2,
        .Kind = "tool",
        .Title = "Shell · test",
        .Text = output,
        .Status = "inProgress",
    }, .{});
    defer a.free(line);
    _ = try st.upsertTimelineEntryWithEvent("big", "t", "r", 2, line, "EntryUpdated", "codex", 0);
    try st.upsertTimelineEntry("latest", "t", "r", 3,
        \\{"ID":"latest","Seq":3,"Kind":"steer","Text":"stop"}
    );
    try t.expectEqual(1, st.queryScalarI64("SELECT COUNT(*) FROM timeline_tool_summaries"));
    // Simulate the first upgrade of an interrupted legacy session.
    try sqlite.exec(st.db,
        \\DELETE FROM timeline_tool_summaries;
        \\DELETE FROM schema_backfills WHERE name='folded_tool_summaries_v2';
        \\DROP INDEX timeline_run_sizes;
        \\INSERT INTO timeline(id,thread_id,seq,data,run_id) VALUES('legacy','t',4,'malformed','');
    );
    try migrations.migrate(st.db, a, null);
    try sqlite.exec(st.db, "DELETE FROM timeline WHERE id='legacy'");
    try migrations.migrate(st.db, a, null);
    try t.expectEqual(1, st.queryScalarI64("SELECT COUNT(*) FROM timeline_tool_summaries"));
    const tail = try st.snapshotTail("t", 0, true);
    defer a.free(tail.entries_json);
    try t.expect(!tail.has_older and tail.first_seq == 1 and tail.entries_json.len < 512);
    const rows = try shared.protocol.parse([]const shared.protocol.Entry, a, tail.entries_json);
    defer rows.deinit();
    try t.expectEqual(3, rows.value.len);
    try t.expect(rows.value[1].DetailDeferred == true);
    try t.expectEqualStrings("inProgress", rows.value[1].Status);
    const delta = (try st.changedEntries("t", cursor, true)).?;
    defer a.free(delta);
    try t.expect(delta.len < 256 and std.mem.indexOf(u8, delta, "\"DetailDeferred\":true") != null);
    const image = try st.exportHistory("t", 3, true);
    defer a.free(image);
    try t.expect(image.len < 1024);
    const detail = try st.forwardHistory("t", 1, 3, 1, false);
    defer a.free(detail.entries_json);
    try t.expectEqualStrings(line, detail.entries_json[1 .. detail.entries_json.len - 1]);
    // Same identity, new contents, including a rollback to an older writer.
    try sqlite.exec(st.db,
        \\UPDATE timeline SET data='{"ID":"big","Seq":2,"Kind":"tool","Text":"new"}' WHERE id='big'
    );
    try t.expectEqual(0, st.queryScalarI64("SELECT COUNT(*) FROM timeline_tool_summaries"));
    try st.upsertTimelineEntry("big", "t", "r", 2, line);
    try sqlite.exec(st.db, "DELETE FROM timeline WHERE id='big'");
    try t.expectEqual(0, st.queryScalarI64("SELECT COUNT(*) FROM timeline_tool_summaries"));
}

test "a byte-limited snapshot keeps whole rows and exports every omitted message once" {
    const t = std.testing;
    const a = t.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();
    try st.upsertProject("p", "/repo", "{\"ID\":\"p\"}");
    try st.upsertThread("t", "p", "/repo", 1, "hot", "", "{\"ID\":\"t\",\"ProjectID\":\"p\"}", "{}");
    const payload = try a.alloc(u8, shared.karc.window_bytes / 2);
    defer a.free(payload);
    @memset(payload, 'a');
    for ([_][]const u8{ "a", "b", "c" }, 0..) |id, i| {
        const line = try std.json.Stringify.valueAlloc(a, .{
            .ID = id,
            .Seq = i + 1,
            .Kind = "tool",
            .Title = "Shell",
            .Status = "completed",
            .Text = payload,
        }, .{});
        defer a.free(line);
        try st.upsertTimelineEntry(id, "t", "r", @intCast(i + 1), line);
        // A borrowed warm/cold line can be much larger than the entire
        // allocation budget available to gather a folded page.
        var scratch: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&scratch);
        var items: std.ArrayList(Store.RawTimelineItem) = .empty;
        defer Store.deinitRawTimelineItems(fixed.allocator(), &items);
        var rows = Store.PageRows{ .a = fixed.allocator(), .out = &items, .after = 0, .before = 4, .summaries = true };
        try rows.onLine(line);
        try t.expectEqual(1, items.items.len);
        try t.expectEqual(line.len, items.items[0].source_len);
        try t.expect(items.items[0].raw.len < 256);
    }
    // Precomputed summaries fit on one page without reading the original
    // blobs. A legacy writer can leave the same rows without that index,
    // in which case projecting on read must still respect the byte limit.
    const indexed = try st.snapshotTail("t", 0, true);
    defer a.free(indexed.entries_json);
    try t.expect(!indexed.has_older and indexed.first_seq == 1 and indexed.entries_json.len < 3 * 256);
    const summaries = try shared.protocol.parse([]const shared.protocol.Entry, a, indexed.entries_json);
    defer summaries.deinit();
    try t.expectEqual(3, summaries.value.len);
    for (summaries.value, 1..) |entry, i| {
        try t.expectEqual(@as(i64, @intCast(i)), entry.Seq);
        try t.expect(entry.DetailDeferred == true);
    }
    try sqlite.exec(st.db, "DELETE FROM timeline_tool_summaries");
    const folded = try st.snapshotTail("t", 0, true);
    defer a.free(folded.entries_json);
    try t.expect(folded.has_older and folded.first_seq == 3 and folded.entries_json.len < 256);
    const tail = try st.snapshotTail("t", 0, false);
    defer a.free(tail.entries_json);
    const parsed = try shared.protocol.parse([]const shared.protocol.Entry, a, tail.entries_json);
    defer parsed.deinit();
    try t.expect(tail.has_older and parsed.value.len == 1);
    try t.expectEqual(3, parsed.value[0].Seq);
    try t.expectEqualStrings(payload, parsed.value[0].Text);
    const packed_rows = try st.exportHistory("t", parsed.value[0].Seq, false);
    defer a.free(packed_rows);
    var lines = try archive.decodeRangeAlloc(a, packed_rows, 0, 3);
    defer {
        for (lines.items) |line| a.free(line);
        lines.deinit(a);
    }
    try t.expectEqual(2, lines.items.len);
    for (lines.items, 1..) |line, i| try t.expectEqual(@as(i64, @intCast(i)), try shared.karc.entrySeq(a, line));
    const jump = try st.compactHistory("t", 4, 1, 240, false);
    defer a.free(jump.entries_json);
    try t.expectEqual(1, jump.first_seq);
    try t.expectEqual(2, jump.before);
    try t.expect(!jump.has_older and jump.entries_json.len < shared.karc.window_bytes);
    const newer = try st.compactHistory("t", 4, jump.before, 240, false);
    defer a.free(newer.entries_json);
    try t.expectEqual(2, newer.first_seq);
    try t.expectEqual(3, newer.before);
    try t.expect(newer.has_older);
    const forward = try st.forwardHistory("t", 1, 4, 128, false);
    defer a.free(forward.entries_json);
    try t.expectEqual(2, forward.first_seq);
    try t.expect(forward.has_newer and forward.entries_json.len < shared.karc.window_bytes);
    const last = try st.forwardHistory("t", 2, 4, 128, false);
    defer a.free(last.entries_json);
    try t.expectEqual(3, last.first_seq);
    try t.expect(!last.has_newer);
    try t.expectError(error.InvalidHistoryRange, st.forwardHistory("t", 2, 2, 128, false));
    // Existing runtime and command clients still receive the requested page.
    const all = try st.queryThreadTimelinePageAlloc("t", 0, 0, 3);
    defer a.free(all.entries_json);
    try t.expect(!all.has_older and all.entries_json.len > shared.karc.window_bytes);
}

test "v1 snapshot sends a timeline delta after a cursor and a full page after a lifecycle event" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();
    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    try st.upsertThread("t1", "p1", "/repo", 1, "warm", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\"}");
    try st.upsertTimelineEntry("e1", "t1", "r1", 1, "{\"ID\":\"e1\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"go\"}");
    const cursor = try st.emitEvent("RunStarted", "test", "t1", "r1", 1, 1);
    try st.upsertTimelineEntry("e2", "t1", "r1", 2, "{\"ID\":\"e2\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"hi\"}");
    _ = try st.emitEvent("EntryUpdated", "test", "t1", "r1", 1, 2);
    _ = try st.emitEvent("DraftSaved", "host", "t1", "", 0, null);

    const delta_json = try st.buildSnapshotV1JsonAlloc("t1", 0, cursor);
    defer a.free(delta_json);
    const delta = try shared.protocol.parse(shared.protocol.Snapshot, a, delta_json);
    defer delta.deinit();
    try std.testing.expect(delta.value.TimelineDelta);
    try std.testing.expectEqual(@as(usize, 1), delta.value.Timeline.?.len);
    try std.testing.expectEqualStrings("e2", delta.value.Timeline.?[0].ID);

    // A lifecycle event without an entry can remove rows, so the client gets a full page.
    _ = try st.emitEvent("RunFinished", "core", "t1", "r1", 1, null);
    const full_json = try st.buildSnapshotV1JsonAlloc("t1", 0, cursor);
    defer a.free(full_json);
    const full = try shared.protocol.parse(shared.protocol.Snapshot, a, full_json);
    defer full.deinit();
    try std.testing.expect(!full.value.TimelineDelta);
    try std.testing.expectEqual(@as(usize, 2), full.value.Timeline.?.len);
}

test "SQLite 001..011 migrations + 6-domain SegmentCache skip + zero-double-serde v1/v2 snapshots" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();

    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    try st.upsertThread("t1", "p1", "/repo", 1, "warm", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Title\":\"Hi\",\"Draft\":\"secret\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Title\":\"Hi\"}");
    try st.upsertTimelineEntry("e1", "t1", "r1", 1, "{\"ID\":\"e1\",\"ThreadID\":\"t1\",\"Seq\":1,\"Kind\":\"user\",\"Text\":\"go\"}");
    _ = try st.emitEvent("EntryCreated", "test", "t1", "r1", 1, 1);

    // 1. v1 JSON Snapshot parses straight into shared.protocol.Snapshot
    const v1_json = try st.buildSnapshotV1JsonAlloc("t1", 0, 0);
    defer a.free(v1_json);
    const parsed = try shared.protocol.parse(shared.protocol.Snapshot, a, v1_json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.Projects.?.len);
    try std.testing.expectEqualStrings("Kephal", parsed.value.Projects.?[0].Name);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.Timeline.?.len);

    // 2. v2 RawSegments skips all 5 static domains when client revs match!
    const revs = st.cache.revs();
    const v2_full = try st.buildSnapshotV2SegmentsAlloc("t1", 0, 0, .{ 0, 0, 0, 0, 0, 0 });
    defer a.free(v2_full);
    const full_view = try shared.frame.RawSegmentsView.parse(v2_full);
    try std.testing.expectEqual(@as(u16, 6), full_view.count); // 5 static + timeline

    const v2_skip = try st.buildSnapshotV2SegmentsAlloc("t1", 1, 0, revs);
    defer a.free(v2_skip);
    const skip_view = try shared.frame.RawSegmentsView.parse(v2_skip);
    try std.testing.expectEqual(@as(u16, 1), skip_view.count); // ONLY delta timeline!
    try std.testing.expect(!skip_view.mask.projects);
    try std.testing.expect(skip_view.mask.timeline);

    // 3. UsageStats aggregates runs + run_usage across daily, hourly, runtime, model, project
    try sqlite.exec(st.db, "UPDATE threads SET data='{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"codex\",\"Model\":\"gpt-5.4\"}' WHERE id='t1'");
    try sqlite.exec(st.db, "INSERT INTO runs(id,thread_id,state,ordinal,data) VALUES('r1','t1','completed',1,'{\"ID\":\"r1\",\"ThreadID\":\"t1\",\"State\":\"completed\",\"CreatedAt\":\"2026-12-10T10:00:00Z\",\"StartedAt\":\"2026-12-10T10:00:00Z\",\"FinishedAt\":\"2026-12-10T10:00:10Z\"}')");
    try st.upsertRunUsage("r1", "t1", "codex", "gpt-5.4", "2026-12-10", 10000, 1000, 500, 8500, 0, 10000, 2000.0,
        \\{"usage_scope":"turn","cache_known":true,"stream_duration_ms":250,"tok_per_sec":2000}
    );
    const stats_json = try st.queryUsageStatsJsonAlloc();
    defer a.free(stats_json);
    try std.testing.expect(std.mem.indexOf(u8, stats_json, "\"total_tokens\":10000") != null);
    try std.testing.expect(std.mem.indexOf(u8, stats_json, "\"cache_read_tokens\":8500") != null);
    try std.testing.expect(std.mem.indexOf(u8, stats_json, "\"completed_runs\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, stats_json, "\"model\":\"gpt-5.4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, stats_json, "\"project_id\":\"p1\"") != null);
    try std.testing.expectEqual(3, std.mem.count(u8, stats_json, "\"avg_tok_per_sec\":50.0"));

    // The total, runtime and model average use 550 tokens / 12 seconds.
    // A legacy thread-wide counter has no matching turn duration.
    try sqlite.exec(st.db,
        \\INSERT INTO runs(id,thread_id,state,ordinal,data) VALUES
        \\ ('r2','t1','completed',2,'{"ID":"r2","ThreadID":"t1","State":"completed"}'),
        \\ ('r3','t1','completed',3,'{"ID":"r3","ThreadID":"t1","State":"completed"}')
    );
    try st.upsertRunUsage("r2", "t1", "codex", "gpt-5.4", "2026-12-10", 50, 0, 50, 0, 0, 2000, 25, "{\"usage_scope\":\"turn\"}");
    try st.upsertRunUsage("r3", "t1", "codex", "gpt-5.4", "2026-12-10", 50000, 0, 50000, 0, 0, 1000, 50000, "{\"cache_known\":true,\"cache_write_tokens\":0}");
    const weighted = try st.queryUsageStatsJsonAlloc();
    defer a.free(weighted);
    try std.testing.expectEqual(3, std.mem.count(u8, weighted, "\"avg_tok_per_sec\":45.8"));
}

test "navigation marker scan accepts a nested Kind, retries a corrupt archive and commits only complete indexes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    var st = try Store.open(a, dir);
    defer st.close();
    const filler: [320]u8 = @splat('x');
    const nested = "{\"ID\":\"q\",\"Seq\":1,\"Meta\":{\"Kind\":\"tool\"},\"Kind\":\"user\",\"Text\":\"History " ++ filler ++ "\"}";
    const ignored = "{\"ID\":\"r\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"Answer " ++ filler ++ "\"}";
    const file = try archive.encodeArchiveAlloc(a, &.{ nested, ignored }, &.{ 1, 2 }, true);
    defer a.free(file);
    try tmp.dir.createDirPath(t.io, "archives");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "archives/batch.karc", .data = file[0 .. file.len - 1] });
    try t.expectError(error.CorruptKarc, st.queryThreadNavMarkersAlloc("batch"));
    try t.expect(!try st.hasRow("SELECT 1 FROM timeline_markers_state WHERE thread_id=?1", "batch"));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "archives/batch.karc", .data = file });
    const markers = try st.queryThreadNavMarkersAlloc("batch");
    defer a.free(markers);
    try t.expect(std.mem.indexOf(u8, markers, "History") != null);
    try t.expect(std.mem.indexOf(u8, markers, "Answer") == null);
    try t.expect(try st.hasRow("SELECT 1 FROM timeline_markers_state WHERE thread_id=?1 AND indexed=2", "batch"));
}

test "summary pages copy rows if the pin limit is reached and clean up a failed append" {
    const t = std.testing;
    const a = t.allocator;
    var frame = archive.Projection{ .arena = .init(a) };
    defer frame.arena.deinit();
    frame.remember(.{ .id = "row", .seq = 2, .raw = "{}", .source_len = 15 });
    var items: std.ArrayList(Store.RawTimelineItem) = .empty;
    defer Store.deinitRawTimelineItems(a, &items);
    var rows = Store.PageRows{ .a = a, .out = &items, .after = 1, .before = 3, .summaries = true };
    defer rows.pins.deinit();
    while (rows.pins.pin(&frame)) {}
    try rows.onProjectedRows(&frame);
    try t.expectEqual(1, items.items.len);
    try t.expect(!items.items[0].pinned);
    try t.expect(items.items[0].id.ptr != frame.rows.items[0].id.ptr);
    try t.expect(items.items[0].raw.ptr != frame.rows.items[0].raw.ptr);
    try t.expectEqualStrings("{}", items.items[0].raw);
    rows.pins.deinit();
    {
        var failing = std.heap.FixedBufferAllocator.init(&.{});
        var empty: std.ArrayList(Store.RawTimelineItem) = .empty;
        defer Store.deinitRawTimelineItems(failing.allocator(), &empty);
        var other = Store.PageRows{ .a = failing.allocator(), .out = &empty, .after = 1, .before = 3, .summaries = true };
        defer other.pins.deinit();
        try t.expectError(error.OutOfMemory, other.onProjectedRows(&frame));
        try t.expectEqual(0, empty.items.len);
    }
    try t.expectEqual(1, frame.refs.load(.acquire));
}

test "an oversized projection flushes its prefix once and leaves the entire frame readable" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const text = try a.alloc(u8, 130 << 10);
    defer a.free(text);
    @memset(text, 'a');
    const large = try std.json.Stringify.valueAlloc(a, .{ .ID = "large", .Seq = 2, .Kind = "input", .Text = text }, .{});
    defer a.free(large);
    const lines = [_][]const u8{ "{\"ID\":\"a\",\"Seq\":1}", large, "{\"ID\":\"z\",\"Seq\":3}" };
    const bytes = try archive.encodeArchiveAlloc(a, &lines, &.{ 1, 2, 3 }, false);
    defer a.free(bytes);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "inline.karc", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(t.io, "inline.karc", a);
    defer a.free(path);
    var stats: archive.ReadStats = .{};
    var cache = archive.ReadCache{ .stats = &stats };
    defer cache.deinit(a);
    for (0..2) |_| {
        var items: std.ArrayList(Store.RawTimelineItem) = .empty;
        defer Store.deinitRawTimelineItems(a, &items);
        var rows = Store.PageRows{ .a = a, .out = &items, .after = 0, .before = 4, .summaries = true };
        defer rows.pins.deinit();
        try archive.visitRangeFromFile(a, path, 0, 4, .{ .cache = &cache }, &rows);
        try t.expectEqual(3, items.items.len);
        for (items.items, lines, 0..) |item, line, i| {
            try t.expectEqual(i == 0, item.pinned);
            try t.expectEqualStrings(line, item.raw);
        }
    }
    try t.expectEqual(2, stats.frames);
    try t.expectEqual(0, stats.projected_hits);
}

test "archive summaries reuse validated frames across bounds but not edits, details or replacements" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    var st = try Store.open(a, dir);
    defer st.close();
    try st.upsertProject("p", "/repo", "{\"ID\":\"p\"}");
    try st.upsertThread("t", "p", "/repo", 1, "archived", "", "{\"ID\":\"t\",\"ProjectID\":\"p\"}", "{}");
    try st.upsertRun("r", "t", "completed", 1, "{\"ID\":\"r\"}", "{}");
    var stats: archive.ReadStats = .{};
    st.archive_cache.stats = &stats;
    defer st.archive_cache.stats = null;
    try tmp.dir.createDirPath(t.io, "archives");
    const output: [8192]u8 = @splat('v');
    const tool = "{\"ID\":\"tool\",\"Seq\":20,\"Kind\":\"tool\",\"Status\":\"completed\",\"Title\":\"Shell\",\"Text\":\"" ++ output ++ "\"}";
    const input = "{\"ID\":\"question\",\"Seq\":10,\"Kind\":\"input\",\"Text\":\"old\"}";
    const reply = "{\"ID\":\"answer\",\"Seq\":30,\"Kind\":\"assistant\",\"Text\":\"first version\"}";
    const bytes = try archive.encodeArchiveAlloc(a, &.{ input, tool, reply }, &.{ 10, 20, 30 }, false);
    defer a.free(bytes);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "archives/t.karc", .data = bytes });
    const one = try st.forwardHistory("t", 10, 30, 1, true);
    defer a.free(one.entries_json);
    try t.expect(std.mem.indexOf(u8, one.entries_json, "\"DetailDeferred\":true") != null);
    try t.expectEqual(0, stats.projected_hits);
    const decoded = stats.decoded_bytes;
    try t.expect(decoded > output.len);
    const wide = try st.snapshotTail("t", 0, true);
    defer a.free(wide.entries_json);
    try t.expectEqual(1, stats.projected_hits);
    try t.expectEqual(decoded, stats.decoded_bytes);
    try t.expectEqual(10, wide.first_seq);
    try t.expect(std.mem.indexOf(u8, wide.entries_json, "first version") != null);
    const limited = try st.timelinePage("t", 0, 31, 3, 2048, true);
    defer a.free(limited.entries_json);
    try t.expect(limited.has_older and limited.first_seq == 30);
    const full = try st.forwardHistory("t", 19, 21, 1, false);
    defer a.free(full.entries_json);
    try t.expect(std.mem.indexOf(u8, full.entries_json, &output) != null);
    try t.expect(stats.decoded_bytes > decoded);
    try st.upsertTimelineEntry("question", "t", "r", 10, "{\"ID\":\"question\",\"Seq\":10,\"Kind\":\"input\",\"Text\":\"edited\"}");
    const changed = try st.snapshotTail("t", 0, true);
    defer a.free(changed.entries_json);
    try t.expect(std.mem.indexOf(u8, changed.entries_json, "edited") != null);
    try t.expect(std.mem.indexOf(u8, changed.entries_json, "\"old\"") == null);
    // Pause a page between visiting the archive and serializing its reply.
    // Another query must be able to replace the cache in the meantime.
    const path = st.archivePathAlloc("t") orelse return error.NoArchive;
    defer a.free(path);
    var previous: std.ArrayList(Store.RawTimelineItem) = .empty;
    defer Store.deinitRawTimelineItems(a, &previous);
    var reader = Store.PageRows{ .a = a, .out = &previous, .after = 25, .before = 31, .summaries = true };
    defer reader.pins.deinit();
    try archive.visitRangeFromFile(a, path, 25, 31, .{ .cache = &st.archive_cache }, &reader);
    try t.expectEqual(1, reader.pins.count);
    try t.expectEqual(1, previous.items.len);
    try t.expect(previous.items[0].pinned);
    const replacement = try archive.encodeArchiveAlloc(a, &.{
        input,                                                                               tool,
        "{\"ID\":\"answer\",\"Seq\":30,\"Kind\":\"assistant\",\"Text\":\"second version\"}",
    }, &.{ 10, 20, 30 }, false);
    defer a.free(replacement);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "archives/new.karc", .data = replacement });
    try std.Io.Dir.rename(tmp.dir, "archives/new.karc", tmp.dir, "archives/t.karc", t.io);
    const fresh = try st.snapshotTail("t", 0, true);
    defer a.free(fresh.entries_json);
    try t.expect(std.mem.indexOf(u8, fresh.entries_json, "second version") != null);
    try t.expect(std.mem.indexOf(u8, fresh.entries_json, "first version") == null);
    try t.expectEqualStrings("answer", previous.items[0].id);
    try t.expectEqualStrings(reply, previous.items[0].raw);
    try t.expect(st.archive_cache.used <= 2 << 20);

    // Exercise the standalone JSON and direct-to-frame destinations with
    // a hot edit, an archived tool, a positive lower bound and an empty tail.
    for ([_]bool{ false, true }) |summaries| {
        for ([_]i64{ 0, 19, 30 }) |after| {
            const page = try st.snapshotTail("t", after, summaries);
            defer a.free(page.entries_json);
            const wire = try st.snapshotSegments("t", after, 0, @splat(0), summaries);
            defer a.free(wire);
            const segments = try shared.frame.RawSegmentsView.parse(wire);
            var it = segments.iterator();
            var found = false;
            while (try it.next()) |seg| {
                if (seg.domain != .timeline) continue;
                try t.expect(!found);
                found = true;
                try t.expectEqualStrings(page.entries_json, seg.bytes);
                try t.expectEqual(page.has_older, seg.flags.has_older);
                try t.expectEqual(after > 0, seg.flags.delta);
            }
            try t.expect(found);
            try t.expectEqual(segments.rest.len, it.pos);
        }
    }
}

test "Store reads warm timeline_chunks + cold .karc archive and sets has_older on v2 snapshots" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);

    var st = try Store.open(a, dir);
    defer st.close();

    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    try st.upsertThread("t-arch", "p1", "/repo", 1, "archived", "", "{\"ID\":\"t-arch\",\"ProjectID\":\"p1\",\"Title\":\"Old\"}", "{\"ID\":\"t-arch\",\"ProjectID\":\"p1\",\"Title\":\"Old\"}");

    // Write a cold .karc archive for t-arch (seq 10, 20)
    const arch_entries = [_][]const u8{
        "{\"ID\":\"a1\",\"ThreadID\":\"t-arch\",\"Seq\":10,\"Kind\":\"input\",\"Text\":\"archived q\"}",
        "{\"ID\":\"a2\",\"ThreadID\":\"t-arch\",\"Seq\":20,\"Kind\":\"assistant\",\"Text\":\"archived ans\"}",
    };
    const arch_seqs = [_]i64{ 10, 20 };
    const karc = try archive.encodeArchiveAlloc(a, &arch_entries, &arch_seqs, false);
    defer a.free(karc);
    try tmp.dir.createDirPath(io, "archives");
    try tmp.dir.writeFile(io, .{ .sub_path = "archives/t-arch.karc", .data = karc });

    // nextTimelineSeq respects archive max seq
    try std.testing.expectEqual(@as(i64, 21), st.nextTimelineSeq("t-arch"));

    // Page query reads archive entries cleanly
    const page1 = try st.queryThreadTimelinePageAlloc("t-arch", 0, 0, 1);
    defer a.free(page1.entries_json);
    try std.testing.expect(page1.has_older);
    try std.testing.expect(std.mem.indexOf(u8, page1.entries_json, "archived ans") != null);

    // Hot timeline entry overrides/merges with archive
    try st.upsertTimelineEntry("h3", "t-arch", "r2", 30, "{\"ID\":\"h3\",\"ThreadID\":\"t-arch\",\"Seq\":30,\"Kind\":\"input\",\"Text\":\"new q\"}");
    const page2 = try st.queryThreadTimelinePageAlloc("t-arch", 0, 0, 10);
    defer a.free(page2.entries_json);
    try std.testing.expect(!page2.has_older);
    const idx1 = std.mem.indexOf(u8, page2.entries_json, "archived q") orelse return error.MissingArchive1;
    const idx2 = std.mem.indexOf(u8, page2.entries_json, "archived ans") orelse return error.MissingArchive2;
    const idx3 = std.mem.indexOf(u8, page2.entries_json, "new q") orelse return error.MissingHot3;
    try std.testing.expect(idx1 < idx2 and idx2 < idx3);

    // The closest row is cold. A full hot result cannot skip it. The
    // exclusive upper bound also applies to hot rows in forward queries.
    const older = try st.forwardHistory("t-arch", 10, 31, 1, false);
    defer a.free(older.entries_json);
    try std.testing.expect(older.has_newer and older.first_seq == 20);
    const middle = try st.forwardHistory("t-arch", 10, 30, 2, false);
    defer a.free(middle.entries_json);
    try std.testing.expect(!middle.has_newer and middle.first_seq == 20);
    try std.testing.expect(std.mem.indexOf(u8, middle.entries_json, "new q") == null);

    // Persistent nav markers index spans both cold .karc and hot timeline and ignores assistant rows.
    const markers1 = try st.queryThreadNavMarkersAlloc("t-arch");
    defer a.free(markers1);
    try std.testing.expect(std.mem.indexOf(u8, markers1, "\"archived q\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, markers1, "\"new q\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, markers1, "archived ans") == null);

    // Subsequent incremental user upsert updates timeline_markers without re-reading archive.
    const ev_seq = try st.upsertTimelineEntryWithEvent("h4", "t-arch", "r2", 40, "{\"ID\":\"h4\",\"ThreadID\":\"t-arch\",\"Seq\":40,\"Kind\":\"steer\",\"Text\":\"steer title\\nsecond line\"}", "EntryUpdated", "test", 1);
    try std.testing.expect(ev_seq > 0);
    const markers2 = try st.queryThreadNavMarkersAlloc("t-arch");
    defer a.free(markers2);
    try std.testing.expect(std.mem.indexOf(u8, markers2, "\"steer title\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, markers2, "\"second line\"") != null);

    // Two older hot edits fill a one-row query, yet the archived reply
    // still has priority. A revised hot row takes priority at equal ID.
    try st.upsertTimelineEntry("h0", "t-arch", "r2", 5, "{\"ID\":\"h0\",\"Seq\":5,\"Kind\":\"tool\"}");
    try st.upsertTimelineEntry("a1", "t-arch", "r2", 10, "{\"ID\":\"a1\",\"Seq\":10,\"Kind\":\"input\",\"Text\":\"edited\"}");
    const latest = try st.compactHistory("t-arch", 30, 0, 1, true);
    defer a.free(latest.entries_json);
    try std.testing.expect(latest.has_older and latest.first_seq == 20);
    const edits = try st.compactHistory("t-arch", 30, 0, 2, false);
    defer a.free(edits.entries_json);
    try std.testing.expect(edits.has_older and edits.first_seq == 10);
    try std.testing.expect(std.mem.indexOf(u8, edits.entries_json, "edited") != null);
    try std.testing.expect(std.mem.indexOf(u8, edits.entries_json, "archived q") == null);

    // WAL mode runs with PRAGMA synchronous=NORMAL (1), not FULL (2).
    var sync_stmt: ?*sqlite.Stmt = null;
    try std.testing.expectEqual(sqlite.OK, sqlite.sqlite3_prepare_v2(st.db, "PRAGMA synchronous", 18, &sync_stmt, null));
    defer _ = sqlite.sqlite3_finalize(sync_stmt.?);
    try std.testing.expectEqual(sqlite.ROW, sqlite.sqlite3_step(sync_stmt.?));
    try std.testing.expectEqual(@as(i64, 1), sqlite.sqlite3_column_int64(sync_stmt.?, 0));
}

test "cachedThreads sorts by LastActiveAt descending across UTC and timezone offsets and syncs last_active_at column" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();

    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    // Older creation ordinal (1), newer activity later via updateThreadJson.
    try st.upsertThread("t-old", "p1", "/repo", 1, "hot", "2026-12-14T03:00:00Z", "{\"ID\":\"t-old\",\"ProjectID\":\"p1\",\"Title\":\"Old\",\"LastActiveAt\":\"2026-12-14T03:00:00Z\"}", "{\"ID\":\"t-old\",\"ProjectID\":\"p1\",\"Title\":\"Old\",\"LastActiveAt\":\"2026-12-14T03:00:00Z\"}");
    // Newer creation ordinal (2), timestamp with +08:00 offset (= 07:00:00Z).
    try st.upsertThread("t-mid", "p1", "/repo", 2, "hot", "2026-12-14T15:00:00+08:00", "{\"ID\":\"t-mid\",\"ProjectID\":\"p1\",\"Title\":\"Mid\",\"LastActiveAt\":\"2026-12-14T15:00:00+08:00\"}", "{\"ID\":\"t-mid\",\"ProjectID\":\"p1\",\"Title\":\"Mid\",\"LastActiveAt\":\"2026-12-14T15:00:00+08:00\"}");
    // Newest creation ordinal (3), earlier activity (05:00:00Z).
    try st.upsertThread("t-new", "p1", "/repo", 3, "hot", "2026-12-14T05:00:00Z", "{\"ID\":\"t-new\",\"ProjectID\":\"p1\",\"Title\":\"New\",\"LastActiveAt\":\"2026-12-14T05:00:00Z\"}", "{\"ID\":\"t-new\",\"ProjectID\":\"p1\",\"Title\":\"New\",\"LastActiveAt\":\"2026-12-14T05:00:00Z\"}");

    // Initial order: t-mid (07:00Z) > t-new (05:00Z) > t-old (03:00Z).
    {
        const raw = try st.cachedThreads();
        const i_mid = std.mem.indexOf(u8, raw, "\"t-mid\"") orelse return error.MissingMid;
        const i_new = std.mem.indexOf(u8, raw, "\"t-new\"") orelse return error.MissingNew;
        const i_old = std.mem.indexOf(u8, raw, "\"t-old\"") orelse return error.MissingOld;
        try std.testing.expect(i_mid < i_new and i_new < i_old);
    }

    // Sending a new message in historical thread t-old bumps LastActiveAt to 08:15:00Z -> pins t-old to the top!
    try st.updateThreadJson("t-old", "{\"ID\":\"t-old\",\"ProjectID\":\"p1\",\"Title\":\"Old\",\"LastActiveAt\":\"2026-12-14T08:15:00Z\"}");
    {
        const raw = try st.cachedThreads();
        const i_old = std.mem.indexOf(u8, raw, "\"t-old\"") orelse return error.MissingOld;
        const i_mid = std.mem.indexOf(u8, raw, "\"t-mid\"") orelse return error.MissingMid;
        const i_new = std.mem.indexOf(u8, raw, "\"t-new\"") orelse return error.MissingNew;
        try std.testing.expect(i_old < i_mid and i_mid < i_new);
    }
    const col = try st.queryRawJsonArray("SELECT json_quote(last_active_at) FROM threads WHERE id=?", &.{"t-old"});
    defer a.free(col);
    try std.testing.expect(std.mem.indexOf(u8, col, "2026-12-14T08:15:00Z") != null);
}

test "backfillHistoricalRuntimes stamps legacy runs and timeline entries and enriches warm chunks" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();

    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    try st.upsertThread("t1", "p1", "/repo", 1, "hot", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"agy\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"agy\"}");

    // Seed pre-fix legacy runs and timeline entries lacking `Runtime`.
    try st.upsertRun("r1", "t1", "completed", 1, "{\"ID\":\"r1\",\"ThreadID\":\"t1\",\"State\":\"completed\"}", "{\"ID\":\"r1\",\"ThreadID\":\"t1\",\"State\":\"completed\"}");
    try st.upsertRun("r2", "t1", "completed", 2, "{\"ID\":\"r2\",\"ThreadID\":\"t1\",\"State\":\"completed\"}", "{\"ID\":\"r2\",\"ThreadID\":\"t1\",\"State\":\"completed\"}");
    try st.upsertRun("r3", "t1", "completed", 3, "{\"ID\":\"r3\",\"ThreadID\":\"t1\",\"State\":\"completed\"}", "{\"ID\":\"r3\",\"ThreadID\":\"t1\",\"State\":\"completed\"}");
    try st.upsertRunUsage("r1", "t1", "codex", "gpt-5.4", "2026-12-16", 100, 60, 40, 0, 0, 1000, 40.0, "{}");
    _ = try st.emitEvent("RunStarted", "claude", "t1", "r2", 1, 3);
    try st.upsertTimelineEntry("e1", "t1", "r1", 1, "{\"ID\":\"e1\",\"ThreadID\":\"t1\",\"RunID\":\"r1\",\"Seq\":1,\"Kind\":\"assistant\",\"Text\":\"from codex\"}");
    try st.upsertTimelineEntry("e2", "t1", "r2", 2, "{\"ID\":\"e2\",\"ThreadID\":\"t1\",\"RunID\":\"r2\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"from claude\"}");
    try st.upsertTimelineEntry("e3", "t1", "r3", 3, "{\"ID\":\"e3\",\"ThreadID\":\"t1\",\"RunID\":\"r3\",\"Seq\":3,\"Kind\":\"assistant\",\"Text\":\"from agy\"}");

    // Also add a warm timeline_chunks row lacking `"Runtime"` for r1 to test read-time enrichment.
    try sqlite.exec(st.db,
        \\INSERT INTO timeline_chunks(thread_id,run_id,min_seq,max_seq,entry_count,codec,raw_bytes,payload)
        \\VALUES('t1','r1',0,0,1,'raw',75,'{"ID":"w0","ThreadID":"t1","RunID":"r1","Seq":0,"Kind":"input","Text":"hi"}');
    );

    // Clear backfill marker and re-run migrations to simulate upgrading an existing database.
    try sqlite.exec(st.db, "DELETE FROM schema_backfills WHERE name='run_and_timeline_runtime_v1';");
    try migrations.migrate(st.db, a, null);

    // Switch thread to opencode AFTER backfill — historical runs/entries must remain untouched!
    try st.updateThreadJson("t1", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"opencode\"}");

    const r1_json = (try st.getRunJsonAlloc("r1")).?;
    defer a.free(r1_json);
    const r2_json = (try st.getRunJsonAlloc("r2")).?;
    defer a.free(r2_json);
    const r3_json = (try st.getRunJsonAlloc("r3")).?;
    defer a.free(r3_json);
    try std.testing.expect(std.mem.indexOf(u8, r1_json, "\"Runtime\":\"codex\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1_json, "\"Model\":\"gpt-5.4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2_json, "\"Runtime\":\"claude\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3_json, "\"Runtime\":\"agy\"") != null);

    const page = try st.queryThreadTimelinePageAlloc("t1", 0, 0, 20);
    defer a.free(page.entries_json);
    const parsed = try shared.protocol.parse([]const shared.protocol.Entry, a, page.entries_json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 5), parsed.value.len);
    // Warm chunk entry seq=0 enriched from r1 -> codex; synthesized fallback usage entry -> codex;
    // hot rows e1/e2/e3 keep codex/claude/agy even after thread switched to opencode.
    try std.testing.expectEqualStrings("w0", parsed.value[0].ID);
    try std.testing.expectEqualStrings("codex", parsed.value[0].Runtime);
    try std.testing.expectEqualStrings("usage", parsed.value[1].Kind);
    try std.testing.expectEqualStrings("codex", parsed.value[1].Runtime);
    try std.testing.expectEqualStrings("e1", parsed.value[2].ID);
    try std.testing.expectEqualStrings("codex", parsed.value[2].Runtime);
    try std.testing.expectEqualStrings("e2", parsed.value[3].ID);
    try std.testing.expectEqualStrings("claude", parsed.value[3].Runtime);
    try std.testing.expectEqualStrings("e3", parsed.value[4].ID);
    try std.testing.expectEqualStrings("agy", parsed.value[4].Runtime);
}

test "whole conversation keeps all turns and folds only large completed tools in clean archive frames" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    var st = try Store.open(a, dir);
    defer st.close();
    try st.upsertProject("p", "/repo", "{}");
    try st.upsertThread("t", "p", "/repo", 1, "archived", "", "{}", "{}");
    var w = try archive.Writer.init(a, .{ .row_limit = 3 });
    defer w.deinit();
    const payload: [8192]u8 = @splat('q');
    for ([_][]const u8{ "input", "tool", "assistant" }, 1..) |kind, seq| {
        const row = try std.json.Stringify.valueAlloc(a, .{
            .Seq = seq,
            .ID = kind,
            .Kind = kind,
            .Runtime = "codex",
            .Title = "Shell · ls",
            .Status = "completed",
            .Text = @as([]const u8, &payload),
        }, .{});
        defer a.free(row);
        try w.append(row, @intCast(seq));
    }
    const original = try w.finish(false);
    defer a.free(original);
    try tmp.dir.createDirPath(t.io, "archives");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "archives/t.karc", .data = original });
    for ([_]bool{ true, false }) |fold| {
        const image = try Store.readHistory(a, dir, "t", 4, fold);
        defer a.free(image);
        var lines = try archive.decodeRangeAlloc(a, image, 0, 4);
        defer {
            for (lines.items) |line| a.free(line);
            lines.deinit(a);
        }
        try t.expectEqual(3, lines.items.len);
        for (lines.items, 1..) |line, seq| {
            const entry = try shared.protocol.parse(shared.protocol.Entry, a, line);
            defer entry.deinit();
            try t.expectEqual(@as(i64, @intCast(seq)), entry.value.Seq);
            try t.expectEqual(fold and seq == 2, entry.value.DetailDeferred orelse false);
            if (fold and seq == 2) try t.expectEqual(0, entry.value.Text.len) else try t.expectEqualStrings(&payload, entry.value.Text);
        }
    }
}

test "whole history forwards clean frames, repairs legacy and hot rows, and excludes the live boundary" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    var st = try Store.open(a, dir);
    defer st.close();
    try st.upsertProject("p", "/repo", "{}");
    try st.upsertThread("t", "p", "/repo", 1, "archived", "", "{}", "{}");
    try st.upsertRun("r", "t", "completed", 1, "{\"Runtime\":\"pi\"}", "{}");

    var w = try archive.Writer.init(a, .{ .row_limit = 2 });
    defer w.deinit();
    try w.append("{\"Seq\":1,\"ID\":\"a\",\"Runtime\":\"agy\"}", 1);
    try w.append("{\"Seq\":2,\"ID\":\"b\",\"Runtime\":\"pi\"}", 2);
    try w.append("{\"Seq\":3,\"ID\":\"c\",\"RunID\":\"r\"}", 3);
    try w.append("{\"Seq\":4,\"ID\":\"d\",\"Text\":\"stale\"}", 4);
    try w.append("{\"Seq\":6,\"ID\":\"f\"}", 6);
    try w.append("{\"Seq\":7,\"ID\":\"g\"}", 7);
    try w.append("{\"Seq\":8,\"ID\":\"h\"}", 8);
    try w.append("{\"Seq\":9,\"ID\":\"live\"}", 9);
    const original = try w.finish(false);
    defer a.free(original);
    try tmp.dir.createDirPath(t.io, "archives");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "archives/t.karc", .data = original });
    try st.upsertTimelineEntry("d", "t", "r", 4, "{\"Seq\":4,\"ID\":\"d\",\"Text\":\"updated\"}");
    try st.upsertTimelineEntry("e", "t", "r", 5, "{\"Seq\":5,\"ID\":\"e\"}");
    const output = try Store.readHistory(a, dir, "t", 9, false);
    defer a.free(output);
    const src = try shared.karc.parseIndex(a, original);
    defer src.deinit();
    const dst = try shared.karc.parseIndex(a, output);
    defer dst.deinit();
    // The original two-row frame is retained even though the IPC writer
    // could fit every row of this fixture in a single frame.
    try t.expectEqualDeep(src.value[0], dst.value[0]);
    const end = archive.header_size + dst.value[0].comp_len;
    try t.expectEqualSlices(u8, original[0..end][archive.header_size..], output[0..end][archive.header_size..]);
    var lines = try archive.decodeRangeAlloc(a, output, 0, 100);
    defer {
        for (lines.items) |line| a.free(line);
        lines.deinit(a);
    }
    try t.expectEqual(8, lines.items.len);
    for (lines.items, 1..) |line, i| try t.expectEqual(@as(i64, @intCast(i)), try shared.karc.entrySeq(a, line));
    try t.expect(std.mem.indexOf(u8, lines.items[2], "\"Runtime\":\"pi\"") != null);
    try t.expect(std.mem.indexOf(u8, lines.items[3], "updated") != null);
}

test "nav markers persist StartedAt across cold archive, warm chunks, hot rows, and backfill v1 index" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);

    var st = try Store.open(a, dir);
    defer st.close();

    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    try st.upsertThread("t-nav", "p1", "/repo", 1, "hot", "", "{\"ID\":\"t-nav\",\"ProjectID\":\"p1\",\"Title\":\"Nav\"}", "{\"ID\":\"t-nav\",\"ProjectID\":\"p1\",\"Title\":\"Nav\"}");
    try st.upsertRun("r-chunk", "t-nav", "completed", 1, "{\"ID\":\"r-chunk\",\"ThreadID\":\"t-nav\",\"State\":\"completed\",\"CreatedAt\":\"2026-12-18T09:30:00Z\"}", "{\"ID\":\"r-chunk\",\"ThreadID\":\"t-nav\",\"State\":\"completed\",\"CreatedAt\":\"2026-12-18T09:30:00Z\"}");

    // 1. Cold .karc archive with explicit StartedAt (day before yesterday).
    const arch_entries = [_][]const u8{
        "{\"ID\":\"a1\",\"ThreadID\":\"t-nav\",\"Seq\":10,\"Kind\":\"input\",\"StartedAt\":\"2026-12-17T08:15:00Z\",\"Text\":\"day before yesterday\"}",
        "{\"ID\":\"a2\",\"ThreadID\":\"t-nav\",\"Seq\":11,\"Kind\":\"assistant\",\"Text\":\"reply\"}",
    };
    const arch_seqs = [_]i64{ 10, 11 };
    const karc = try archive.encodeArchiveAlloc(a, &arch_entries, &arch_seqs, false);
    defer a.free(karc);
    try tmp.dir.createDirPath(io, "archives");
    try tmp.dir.writeFile(io, .{ .sub_path = "archives/t-nav.karc", .data = karc });

    // 2. Warm timeline_chunks row omitting StartedAt -> falls back to r-chunk CreatedAt (yesterday).
    try sqlite.exec(st.db,
        \\INSERT INTO timeline_chunks(thread_id,run_id,min_seq,max_seq,entry_count,codec,raw_bytes,payload)
        \\VALUES('t-nav','r-chunk',20,20,1,'raw',76,'{"ID":"w1","ThreadID":"t-nav","Seq":20,"Kind":"input","Text":"yesterday q"}');
    );

    // 3. Hot timeline row with explicit StartedAt (today).
    try st.upsertTimelineEntry("h1", "t-nav", "r-hot", 30, "{\"ID\":\"h1\",\"ThreadID\":\"t-nav\",\"Seq\":30,\"Kind\":\"input\",\"StartedAt\":\"2026-12-19T14:20:00Z\",\"Text\":\"today prompt\\nmore detail\"}");

    // Read just the history prefix in a separate WAL snapshot, with no
    // duplicate of the first live row at the exclusive boundary.
    const image = try Store.readHistory(a, dir, "t-nav", 30, false);
    defer a.free(image);
    var history = try archive.decodeRangeAlloc(a, image, 0, 30);
    defer {
        for (history.items) |line| a.free(line);
        history.deinit(a);
    }
    try std.testing.expectEqual(3, history.items.len);
    try std.testing.expectEqualStrings(arch_entries[0], history.items[0]);
    try std.testing.expectEqualStrings(arch_entries[1], history.items[1]);
    try std.testing.expectEqual(20, try shared.karc.entrySeq(a, history.items[2]));

    // Initial index builds version-2 markers with StartedAt for all 3 sources.
    const raw1 = try st.queryThreadNavMarkersAlloc("t-nav");
    defer a.free(raw1);
    const parsed1 = try shared.protocol.parse([]const shared.protocol.NavMarker, a, raw1);
    defer parsed1.deinit();
    try std.testing.expectEqual(@as(usize, 3), parsed1.value.len);
    try std.testing.expectEqualStrings("2026-12-17T08:15:00Z", parsed1.value[0].StartedAt);
    try std.testing.expectEqualStrings("2026-12-18T09:30:00Z", parsed1.value[1].StartedAt);
    try std.testing.expectEqualStrings("2026-12-19T14:20:00Z", parsed1.value[2].StartedAt);

    // Simulate legacy v1 database where markers were indexed before `started_at` existed.
    try sqlite.exec(st.db, "UPDATE timeline_markers SET started_at='' WHERE thread_id='t-nav'; UPDATE timeline_markers_state SET indexed=1 WHERE thread_id='t-nav';");

    const raw2 = try st.queryThreadNavMarkersAlloc("t-nav");
    defer a.free(raw2);
    const parsed2 = try shared.protocol.parse([]const shared.protocol.NavMarker, a, raw2);
    defer parsed2.deinit();
    try std.testing.expectEqual(@as(usize, 3), parsed2.value.len);
    try std.testing.expectEqualStrings("2026-12-17T08:15:00Z", parsed2.value[0].StartedAt);
    try std.testing.expectEqualStrings("2026-12-18T09:30:00Z", parsed2.value[1].StartedAt);
    try std.testing.expectEqualStrings("2026-12-19T14:20:00Z", parsed2.value[2].StartedAt);
    try std.testing.expect(try st.hasRow("SELECT 1 FROM timeline_markers_state WHERE thread_id=?1 AND indexed=2", "t-nav"));

    // Incremental steer upsert persists StartedAt without needing re-index.
    _ = try st.upsertTimelineEntryWithEvent("h2", "t-nav", "r-hot", 40, "{\"ID\":\"h2\",\"ThreadID\":\"t-nav\",\"Seq\":40,\"Kind\":\"steer\",\"StartedAt\":\"2026-12-19T15:00:00Z\",\"Text\":\"follow up\"}", "EntryUpdated", "test", 1);
    const raw3 = try st.queryThreadNavMarkersAlloc("t-nav");
    defer a.free(raw3);
    const parsed3 = try shared.protocol.parse([]const shared.protocol.NavMarker, a, raw3);
    defer parsed3.deinit();
    try std.testing.expectEqual(@as(usize, 4), parsed3.value.len);
    try std.testing.expectEqualStrings("2026-12-19T15:00:00Z", parsed3.value[3].StartedAt);
}

test "Issue #61: changedTimelineEntriesAlloc falls back to full page when events after cursor were pruned" {
    const a = std.testing.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();

    try st.upsertProject("p1", "/repo", "{\"ID\":\"p1\",\"Name\":\"Kephal\",\"Path\":\"/repo\"}");
    try st.upsertThread("t1", "p1", "/repo", 1, "hot", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\"}");

    const s1 = try st.upsertTimelineEntryWithEvent("e1", "t1", "r1", 1, "{\"ID\":\"e1\",\"ThreadID\":\"t1\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"one\"}", "EntryUpdated", "test", 1);
    const s2 = try st.upsertTimelineEntryWithEvent("e2", "t1", "r1", 2, "{\"ID\":\"e2\",\"ThreadID\":\"t1\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"two\"}", "EntryUpdated", "test", 1);
    const s3 = try st.upsertTimelineEntryWithEvent("e3", "t1", "r1", 3, "{\"ID\":\"e3\",\"ThreadID\":\"t1\",\"Seq\":3,\"Kind\":\"assistant\",\"Text\":\"three\"}", "EntryUpdated", "test", 1);
    try std.testing.expect(s1 < s2 and s2 < s3);

    // Before pruning: cursor=s1 yields a valid delta containing e2 and e3.
    const delta_ok = (try st.changedTimelineEntriesAlloc("t1", s1)) orelse return error.ExpectedDelta;
    defer a.free(delta_ok);
    try std.testing.expect(std.mem.indexOf(u8, delta_ok, "\"e2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, delta_ok, "\"e3\"") != null);

    // Prune events up through s2 (leaving min(seq) == s3 > s1 + 1).
    try sqlite.exec(st.db, "DELETE FROM events WHERE seq <= 2;");

    // Cursor s1 can no longer trust delta (s2 was pruned) -> returns null and full snapshot page!
    try std.testing.expect((try st.changedTimelineEntriesAlloc("t1", s1)) == null);
    const snap = try st.buildSnapshotV1JsonAlloc("t1", 0, s1);
    defer a.free(snap);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"TimelineDelta\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"e1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"e2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"e3\"") != null);

    // Cursor s2 still has contiguous events from s2 + 1 == s3 -> delta remains valid.
    const delta_s2 = (try st.changedTimelineEntriesAlloc("t1", s2)) orelse return error.ExpectedDelta;
    defer a.free(delta_s2);
    try std.testing.expect(std.mem.indexOf(u8, delta_s2, "\"e3\"") != null);
}

test "indexed Shell previews cover selection, delta, legacy upgrade and lossless details" {
    const t = std.testing;
    const a = t.allocator;
    var st = try Store.open(a, ":memory:");
    defer st.close();
    try st.upsertProject("p", "/repo", "{}");
    try st.upsertThread("t", "p", "/repo", 1, "hot", "", "{}", "{}");
    const filler: [3000]u8 = @splat('x');
    const title = "Shell \u{b7} pwsh -Command \"@'\n" ++ filler ++ "\n'@ | python -\"";
    const line = try std.json.Stringify.valueAlloc(a, .{
        .Kind = "tool",
        .ID = "cmd",
        .Seq = 5,
        .Text = "command result",
        .Status = "completed",
        .Title = title,
        .ExitCode = 0,
        .Extra = .{ .Title = "nested" },
    }, .{});
    defer a.free(line);
    const cursor = try st.emitEvent("EntryUpdated", "codex", "t", "r", 0, 1);
    _ = try st.upsertTimelineEntryWithEvent("cmd", "t", "r", 5, line, "EntryUpdated", "codex", 0);
    try t.expectEqual(1, st.queryScalarI64("SELECT count(*) FROM timeline_tool_summaries"));
    const tail = try st.snapshotTail("t", 0, true);
    defer a.free(tail.entries_json);
    const entries = try shared.protocol.parse([]const shared.protocol.Entry, a, tail.entries_json);
    defer entries.deinit();
    try t.expectEqualStrings("Shell \u{b7} pwsh -Command python -", entries.value[0].Title);
    try t.expect(entries.value[0].DetailDeferred == true and entries.value[0].Text.len == 0);
    try t.expect(std.mem.indexOf(u8, tail.entries_json, "\"Title\":\"nested\"") != null);
    const delta = (try st.changedEntries("t", cursor, true)).?;
    defer a.free(delta);
    try t.expectEqualStrings(tail.entries_json, delta);
    try sqlite.exec(st.db,
        \\DELETE FROM timeline_tool_summaries;
        \\DELETE FROM schema_backfills WHERE name='folded_tool_summaries_v2';
        \\INSERT OR IGNORE INTO schema_backfills(name) VALUES('large_tool_outputs_v1');
    );
    try migrations.migrate(st.db, a, null);
    try t.expectEqual(1, st.queryScalarI64("SELECT count(*) FROM timeline_tool_summaries"));
    const detail = try st.forwardHistory("t", 4, 6, 1, false);
    defer a.free(detail.entries_json);
    try t.expectEqualStrings(line, detail.entries_json[1 .. detail.entries_json.len - 1]);
    try st.upsertTimelineEntry("cmd", "t", "r", 5, "{\"ID\":\"cmd\",\"Seq\":5,\"Text\":\"new\"}");
    try t.expectEqual(0, st.queryScalarI64("SELECT count(*) FROM timeline_tool_summaries"));
}
