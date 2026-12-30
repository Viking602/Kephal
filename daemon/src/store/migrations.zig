//! SQLite schema migrations 001..010 (100% compatible with existing Go kephal.sqlite)
//! plus Migration 011 (non-destructive normalized snapshot columns for zero-json_remove reads).
const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("../c_libs.zig").sqlite;
const tool_summary = @import("tool_summary.zig");
const Allocator = std.mem.Allocator;

pub const current_version: i64 = 10;

pub const sql_001: [:0]const u8 =
    \\CREATE TABLE projects (
    \\  id TEXT PRIMARY KEY,
    \\  path TEXT NOT NULL UNIQUE,
    \\  data BLOB NOT NULL
    \\);
    \\CREATE TABLE threads (
    \\  id TEXT PRIMARY KEY,
    \\  project_id TEXT NOT NULL REFERENCES projects(id),
    \\  worktree TEXT NOT NULL UNIQUE,
    \\  ordinal INTEGER NOT NULL,
    \\  data BLOB NOT NULL
    \\);
    \\CREATE TABLE runs (
    \\  id TEXT PRIMARY KEY,
    \\  thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  state TEXT NOT NULL,
    \\  ordinal INTEGER NOT NULL,
    \\  data BLOB NOT NULL
    \\);
    \\CREATE INDEX runs_by_thread ON runs(thread_id, ordinal);
    \\CREATE UNIQUE INDEX one_active_run ON runs(thread_id)
    \\  WHERE state IN ('dispatching', 'running', 'cancelling', 'needs_reconcile');
    \\CREATE TABLE leases (
    \\  worktree TEXT PRIMARY KEY,
    \\  run_id TEXT NOT NULL UNIQUE REFERENCES runs(id)
    \\);
    \\CREATE TABLE events (
    \\  seq INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  event_id TEXT NOT NULL UNIQUE,
    \\  kind TEXT NOT NULL,
    \\  source TEXT NOT NULL,
    \\  thread_id TEXT NOT NULL,
    \\  run_id TEXT NOT NULL,
    \\  epoch INTEGER NOT NULL,
    \\  at TEXT NOT NULL,
    \\  schema_version INTEGER NOT NULL
    \\);
    \\CREATE TABLE timeline (
    \\  id TEXT PRIMARY KEY,
    \\  thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  seq INTEGER NOT NULL,
    \\  data BLOB NOT NULL
    \\);
    \\CREATE INDEX timeline_by_thread ON timeline(thread_id, seq DESC);
    \\CREATE TABLE outbox (
    \\  run_id TEXT PRIMARY KEY REFERENCES runs(id),
    \\  state TEXT NOT NULL,
    \\  ordinal INTEGER NOT NULL
    \\);
    \\CREATE INDEX outbox_pending ON outbox(state, ordinal);
    \\CREATE TABLE approvals (
    \\  id TEXT PRIMARY KEY,
    \\  run_id TEXT NOT NULL REFERENCES runs(id),
    \\  state TEXT NOT NULL,
    \\  data BLOB NOT NULL
    \\);
    \\CREATE INDEX approvals_by_run ON approvals(run_id, state);
    \\CREATE TABLE artifacts (
    \\  id TEXT PRIMARY KEY,
    \\  run_id TEXT NOT NULL REFERENCES runs(id),
    \\  data BLOB NOT NULL
    \\);
    \\CREATE TABLE commands (
    \\  id TEXT PRIMARY KEY,
    \\  fingerprint TEXT NOT NULL,
    \\  result BLOB NOT NULL
    \\);
;

pub const sql_002: [:0]const u8 =
    \\CREATE TABLE tasks (
    \\  id TEXT PRIMARY KEY,
    \\  source_thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  target_thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  worker_thread_id TEXT NOT NULL UNIQUE REFERENCES threads(id),
    \\  ordinal INTEGER NOT NULL,
    \\  data BLOB NOT NULL
    \\);
    \\CREATE INDEX tasks_source ON tasks(source_thread_id, ordinal);
    \\CREATE INDEX tasks_target ON tasks(target_thread_id, ordinal);
    \\CREATE TABLE messages (
    \\  id TEXT PRIMARY KEY,
    \\  task_id TEXT NOT NULL REFERENCES tasks(id),
    \\  sender_thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  target_thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  kind TEXT NOT NULL,
    \\  UNIQUE(task_id, kind)
    \\);
;

pub const sql_003: [:0]const u8 =
    \\CREATE TABLE reviews (
    \\  id TEXT PRIMARY KEY,
    \\  task_id TEXT NOT NULL REFERENCES tasks(id),
    \\  run_id TEXT NOT NULL UNIQUE REFERENCES runs(id),
    \\  attempt INTEGER NOT NULL,
    \\  data BLOB NOT NULL,
    \\  UNIQUE(task_id, attempt)
    \\);
;

pub const sql_004: [:0]const u8 =
    \\CREATE TABLE published_artifacts (
    \\  thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  name TEXT NOT NULL,
    \\  revision INTEGER NOT NULL,
    \\  artifact_id TEXT NOT NULL UNIQUE REFERENCES artifacts(id),
    \\  data BLOB NOT NULL,
    \\  PRIMARY KEY(thread_id, name, revision)
    \\);
    \\CREATE TABLE mailbox_notes (
    \\  id TEXT PRIMARY KEY,
    \\  task_id TEXT NOT NULL REFERENCES tasks(id),
    \\  sender_thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  target_thread_id TEXT NOT NULL REFERENCES threads(id)
    \\);
;

pub const sql_005: [:0]const u8 =
    \\CREATE TABLE threads_new (
    \\  id TEXT PRIMARY KEY,
    \\  project_id TEXT NOT NULL REFERENCES projects(id),
    \\  worktree TEXT NOT NULL,
    \\  ordinal INTEGER NOT NULL,
    \\  data BLOB NOT NULL
    \\);
    \\INSERT INTO threads_new(id, project_id, worktree, ordinal, data)
    \\  SELECT id, project_id, worktree, ordinal, data FROM threads;
    \\DROP TABLE threads;
    \\ALTER TABLE threads_new RENAME TO threads;
    \\CREATE INDEX threads_by_worktree ON threads(worktree);
;

pub const sql_006: [:0]const u8 =
    \\CREATE TABLE leases_new (
    \\  thread_id TEXT PRIMARY KEY REFERENCES threads(id),
    \\  run_id TEXT NOT NULL UNIQUE REFERENCES runs(id)
    \\);
    \\INSERT OR IGNORE INTO leases_new(thread_id, run_id)
    \\  SELECT runs.thread_id, leases.run_id FROM leases
    \\  JOIN runs ON runs.id = leases.run_id;
    \\DROP TABLE leases;
    \\ALTER TABLE leases_new RENAME TO leases;
;

pub const sql_007: [:0]const u8 =
    \\ALTER TABLE events ADD COLUMN entry_seq INTEGER;
;

pub const sql_008: [:0]const u8 =
    \\ALTER TABLE timeline ADD COLUMN run_id TEXT;
    \\CREATE INDEX timeline_by_thread_run ON timeline(
    \\    thread_id, coalesce(run_id, json_extract(data, '$.RunID')), seq DESC
    \\);
    \\CREATE INDEX events_by_run_timing ON events(run_id, seq)
    \\    WHERE kind IN ('RunDispatching', 'RunFinished');
;

pub const sql_009: [:0]const u8 =
    \\CREATE INDEX IF NOT EXISTS threads_by_tier_active ON threads(storage_tier, last_active_at);
    \\CREATE TABLE IF NOT EXISTS timeline_chunks (
    \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  run_id TEXT NOT NULL,
    \\  min_seq INTEGER NOT NULL,
    \\  max_seq INTEGER NOT NULL,
    \\  entry_count INTEGER NOT NULL,
    \\  codec TEXT NOT NULL DEFAULT 'zstd',
    \\  raw_bytes INTEGER NOT NULL,
    \\  payload BLOB NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS timeline_chunks_by_thread ON timeline_chunks(thread_id, max_seq DESC);
    \\CREATE INDEX IF NOT EXISTS timeline_chunks_by_run ON timeline_chunks(thread_id, run_id);
    \\CREATE TABLE IF NOT EXISTS run_usage (
    \\  run_id TEXT PRIMARY KEY REFERENCES runs(id),
    \\  thread_id TEXT NOT NULL,
    \\  runtime TEXT NOT NULL DEFAULT '',
    \\  model TEXT NOT NULL DEFAULT '',
    \\  day_key TEXT NOT NULL DEFAULT '',
    \\  total_tokens INTEGER NOT NULL DEFAULT 0,
    \\  input_tokens INTEGER NOT NULL DEFAULT 0,
    \\  output_tokens INTEGER NOT NULL DEFAULT 0,
    \\  cache_read_tokens INTEGER NOT NULL DEFAULT 0,
    \\  cache_write_tokens INTEGER NOT NULL DEFAULT 0,
    \\  duration_ms INTEGER NOT NULL DEFAULT 0,
    \\  tokens_per_sec REAL NOT NULL DEFAULT 0,
    \\  raw_text TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE INDEX IF NOT EXISTS run_usage_by_thread ON run_usage(thread_id);
    \\CREATE INDEX IF NOT EXISTS run_usage_by_day ON run_usage(day_key);
    \\CREATE TABLE IF NOT EXISTS blobs (
    \\  digest TEXT PRIMARY KEY,
    \\  kind TEXT NOT NULL,
    \\  codec TEXT NOT NULL DEFAULT 'raw',
    \\  size_bytes INTEGER NOT NULL DEFAULT 0,
    \\  ref_count INTEGER NOT NULL DEFAULT 1,
    \\  created_at TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS thread_blobs (
    \\  thread_id TEXT NOT NULL REFERENCES threads(id),
    \\  digest TEXT NOT NULL REFERENCES blobs(digest),
    \\  pinned INTEGER NOT NULL DEFAULT 0,
    \\  PRIMARY KEY(thread_id, digest)
    \\);
;

pub const sql_010: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS dag_runs (
    \\    id TEXT PRIMARY KEY,
    \\    kind TEXT NOT NULL DEFAULT 'flow',
    \\    workflow_id TEXT NOT NULL,
    \\    workflow_name TEXT NOT NULL,
    \\    project_id TEXT NOT NULL DEFAULT '',
    \\    cwd TEXT NOT NULL DEFAULT '',
    \\    goal TEXT NOT NULL DEFAULT '',
    \\    props_json TEXT NOT NULL DEFAULT '{}',
    \\    snapshot_json TEXT NOT NULL,
    \\    state TEXT NOT NULL,
    \\    terminal_ports_json TEXT NOT NULL DEFAULT '[]',
    \\    summary TEXT NOT NULL DEFAULT '',
    \\    run_dir TEXT NOT NULL DEFAULT '',
    \\    caller_kind TEXT NOT NULL DEFAULT 'cli',
    \\    caller_pane_id TEXT NOT NULL DEFAULT '',
    \\    human_timeout_sec INTEGER NOT NULL DEFAULT 300,
    \\    error TEXT NOT NULL DEFAULT '',
    \\    created_at INTEGER NOT NULL,
    \\    updated_at INTEGER NOT NULL,
    \\    ended_at INTEGER
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_dag_runs_state_updated ON dag_runs(state, updated_at DESC);
    \\CREATE INDEX IF NOT EXISTS idx_dag_runs_project ON dag_runs(project_id, created_at DESC);
    \\CREATE TABLE IF NOT EXISTS dag_node_states (
    \\    dag_run_id TEXT NOT NULL REFERENCES dag_runs(id) ON DELETE CASCADE,
    \\    node_id TEXT NOT NULL,
    \\    state TEXT NOT NULL,
    \\    attempts INTEGER NOT NULL DEFAULT 0,
    \\    iterations INTEGER NOT NULL DEFAULT 0,
    \\    last_ports_json TEXT NOT NULL DEFAULT '[]',
    \\    last_summary TEXT NOT NULL DEFAULT '',
    \\    last_run_id TEXT NOT NULL DEFAULT '',
    \\    last_output_rel TEXT NOT NULL DEFAULT '',
    \\    blocked_since INTEGER,
    \\    notified_at INTEGER,
    \\    updated_at INTEGER NOT NULL,
    \\    PRIMARY KEY (dag_run_id, node_id)
    \\);
    \\CREATE TABLE IF NOT EXISTS dag_node_attempts (
    \\    dag_run_id TEXT NOT NULL REFERENCES dag_runs(id) ON DELETE CASCADE,
    \\    node_id TEXT NOT NULL,
    \\    attempt INTEGER NOT NULL,
    \\    iteration INTEGER NOT NULL DEFAULT 1,
    \\    thread_id TEXT NOT NULL DEFAULT '',
    \\    run_id TEXT NOT NULL DEFAULT '',
    \\    state TEXT NOT NULL,
    \\    selected_ports_json TEXT NOT NULL DEFAULT '[]',
    \\    summary TEXT NOT NULL DEFAULT '',
    \\    output_rel TEXT NOT NULL DEFAULT '',
    \\    artifacts_json TEXT NOT NULL DEFAULT '[]',
    \\    error TEXT NOT NULL DEFAULT '',
    \\    started_at INTEGER NOT NULL,
    \\    ended_at INTEGER,
    \\    duration_ms INTEGER NOT NULL DEFAULT 0,
    \\    PRIMARY KEY (dag_run_id, node_id, attempt)
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_dag_node_attempts_run_id ON dag_node_attempts(run_id);
;

/// Migration 011: Non-destructive pre-trimmed summary columns so Snapshot reads never run
/// `json_remove(CAST(data AS TEXT), ...)` on hot loops while preserving full rollback to Go.
pub const sql_011: [:0]const u8 =
    \\UPDATE threads SET summary_json = json_remove(CAST(data AS TEXT),'$.Draft') WHERE summary_json IS NULL;
    \\UPDATE runs SET summary_json = CASE WHEN state='queued' THEN CAST(data AS TEXT) ELSE json_remove(CAST(data AS TEXT),'$.Input') END WHERE summary_json IS NULL;
    \\UPDATE tasks SET summary_json = json_remove(CAST(data AS TEXT),'$.Contract','$.Request','$.Check') WHERE summary_json IS NULL;
;

/// Additive lightweight user-turn index so the chat navigator renders all turns
/// immediately without paginating or decompressing full historical timelines.
pub const sql_012: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS timeline_markers (
    \\    thread_id TEXT NOT NULL,
    \\    seq INTEGER NOT NULL,
    \\    id TEXT NOT NULL DEFAULT '',
    \\    kind TEXT NOT NULL,
    \\    title TEXT NOT NULL DEFAULT '',
    \\    preview TEXT NOT NULL DEFAULT '',
    \\    started_at TEXT NOT NULL DEFAULT '',
    \\    PRIMARY KEY (thread_id, seq)
    \\);
    \\CREATE TABLE IF NOT EXISTS timeline_markers_state (
    \\    thread_id TEXT PRIMARY KEY,
    \\    indexed INTEGER NOT NULL DEFAULT 1
    \\);
;

// Dispatch receipts outlive deleted execution threads. A replay must never recreate a run.
pub const sql_013: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS bots (
    \\    id TEXT PRIMARY KEY,
    \\    data TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS bot_messages (
    \\    id TEXT PRIMARY KEY,
    \\    bot_id TEXT NOT NULL,
    \\    conversation_id TEXT NOT NULL DEFAULT '',
    \\    role TEXT NOT NULL,
    \\    content TEXT NOT NULL,
    \\    client_id TEXT,
    \\    fingerprint TEXT NOT NULL DEFAULT '',
    \\    parent_id TEXT,
    \\    UNIQUE(bot_id, client_id)
    \\);
    \\CREATE INDEX IF NOT EXISTS bot_messages_bot ON bot_messages(bot_id);
    \\CREATE INDEX IF NOT EXISTS bot_messages_parent ON bot_messages(bot_id,parent_id);
    \\CREATE INDEX IF NOT EXISTS bot_inbox ON bot_messages(bot_id,role,conversation_id);
    \\CREATE TABLE IF NOT EXISTS bot_routines (
    \\    id TEXT PRIMARY KEY,
    \\    bot_id TEXT NOT NULL,
    \\    conversation_id TEXT NOT NULL,
    \\    data TEXT NOT NULL,
    \\    next_at INTEGER NOT NULL,
    \\    last_message TEXT NOT NULL DEFAULT '',
    \\    create_key TEXT NOT NULL,
    \\    UNIQUE(bot_id,create_key)
    \\);
    \\CREATE INDEX IF NOT EXISTS bot_wake ON bot_routines(next_at) WHERE next_at>0;
    \\CREATE TRIGGER IF NOT EXISTS bot_schedule_scope AFTER UPDATE OF data ON bots
    \\WHEN json_extract(NEW.data,'$.invalidated') OR json_extract(NEW.data,'$.conversation_id')<>json_extract(OLD.data,'$.conversation_id')
    \\ OR (json_extract(NEW.data,'$.model.model_id')='' AND json_extract(OLD.data,'$.model.model_id')<>'')
    \\BEGIN
    \\    UPDATE bot_routines SET next_at=0,data=json_set(data,'$.state','paused','$.version',json_extract(data,'$.version')+1)
    \\    WHERE bot_id=OLD.id AND next_at>0;
    \\END;
    \\CREATE TABLE IF NOT EXISTS bot_steps (
    \\    message_id TEXT NOT NULL,
    \\    step INTEGER NOT NULL,
    \\    name TEXT NOT NULL,
    \\    detail TEXT NOT NULL,
    \\    status TEXT NOT NULL,
    \\    PRIMARY KEY(message_id, step)
    \\);
    \\CREATE TABLE IF NOT EXISTS bot_dispatches (
    \\    bot_id TEXT NOT NULL,
    \\    message_id TEXT NOT NULL,
    \\    step INTEGER NOT NULL,
    \\    project_id TEXT NOT NULL,
    \\    thread_id TEXT NOT NULL,
    \\    run_id TEXT NOT NULL UNIQUE,
    \\    agent TEXT NOT NULL,
    \\    task TEXT NOT NULL,
    \\    requested_thread_id TEXT NOT NULL,
    \\    bot_version INTEGER NOT NULL,
    \\    worktree TEXT NOT NULL,
    \\    model TEXT NOT NULL,
    \\    permission_mode TEXT NOT NULL,
    \\    result TEXT,
    \\    PRIMARY KEY(bot_id, message_id, step)
    \\);
    \\CREATE TRIGGER IF NOT EXISTS bot_project_removed AFTER DELETE ON projects
    \\BEGIN
    \\    UPDATE bots SET data = json_set(data, '$.invalidated', json('true'),
    \\                                     '$.version', json_extract(data, '$.version') + 1)
    \\    WHERE json_extract(data, '$.project_id') = OLD.id;
    \\    UPDATE bot_messages SET role='interrupted' WHERE role='queued' AND
    \\        bot_id IN (SELECT id FROM bots WHERE json_extract(data, '$.project_id')=OLD.id);
    \\END;
;

const all_migrations = [_][:0]const u8{
    sql_001, sql_002, sql_003, sql_004, sql_005,
    sql_006, sql_007, sql_008, sql_009, sql_010,
};

fn queryInt(db: *sqlite.Db, sql: []const u8) !i64 {
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    if (sqlite.sqlite3_step(stmt.?) != sqlite.ROW) return 0;
    return sqlite.sqlite3_column_int64(stmt.?, 0);
}

fn execMigration(db: *sqlite.Db, stage: []const u8, sql: [:0]const u8) !void {
    var errmsg: ?[*:0]u8 = null;
    const rc = sqlite.sqlite3_exec(db, sql.ptr, null, null, &errmsg);
    if (rc != sqlite.OK) {
        if (errmsg) |m| {
            defer sqlite.sqlite3_free(m);
            if (!builtin.is_test) {
                std.log.err("database migration failed at {s} (rc={d}): {s}", .{ stage, rc, std.mem.span(m) });
            }
        } else if (!builtin.is_test) {
            std.log.err("database migration failed at {s} (rc={d}): {s}", .{ stage, rc, std.mem.span(sqlite.sqlite3_errmsg(db)) });
        }
        return error.SqliteExecFailed;
    }
    if (errmsg) |m| sqlite.sqlite3_free(m);
}

fn addColumnIfMissing(db: *sqlite.Db, a: Allocator, table: []const u8, col: []const u8, decl: []const u8) !void {
    const check_sql = try std.fmt.allocPrint(a, "SELECT COUNT(*) FROM pragma_table_info('{s}') WHERE name='{s}'", .{ table, col });
    defer a.free(check_sql);
    if (try queryInt(db, check_sql) > 0) return;
    const alter_sql = try std.fmt.allocPrint(a, "ALTER TABLE {s} ADD COLUMN {s} {s};", .{ table, col, decl });
    defer a.free(alter_sql);
    const z = try a.dupeSentinel(u8, alter_sql, 0);
    defer a.free(z);
    try execMigration(db, table, z);
}

pub fn migrate(db: *sqlite.Db, a: Allocator, backup_dir: ?[]const u8) !void {
    var ver = try queryInt(db, "PRAGMA user_version");
    if (ver == 0) {
        sqlite.exec(db, "PRAGMA auto_vacuum=INCREMENTAL;") catch {};
    }
    // In WAL mode, synchronous=NORMAL is corruption-safe and avoids per-commit F_FULLFSYNC
    // disk storms during streaming token writes (fsync still happens on WAL checkpoints).
    try sqlite.exec(db, "PRAGMA busy_timeout=10000; PRAGMA journal_mode=WAL; PRAGMA journal_size_limit=16777216; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;");

    if (ver > current_version) return error.DatabaseTooNew;

    if (ver < current_version) {
        // Backup existing database before advancing schema version.
        if (ver > 0) {
            if (backup_dir) |bdir| {
                const bak = try std.fmt.allocPrint(a, "VACUUM INTO '{s}/kephal-schema-{d}.sqlite';", .{ bdir, ver });
                defer a.free(bak);
                const z = try a.dupeSentinel(u8, bak, 0);
                defer a.free(z);
                sqlite.exec(db, z) catch {};
            }
        }

        try sqlite.exec(db, "PRAGMA foreign_keys=OFF;");
        errdefer sqlite.exec(db, "PRAGMA foreign_keys=ON;") catch {};

        while (ver < current_version) {
            const next_ver: usize = @intCast(ver + 1);
            try sqlite.exec(db, "BEGIN IMMEDIATE;");
            errdefer sqlite.exec(db, "ROLLBACK;") catch {};

            if (next_ver == 9) {
                try addColumnIfMissing(db, a, "threads", "storage_tier", "TEXT NOT NULL DEFAULT 'hot'");
                try addColumnIfMissing(db, a, "threads", "last_active_at", "TEXT NOT NULL DEFAULT ''");
                try addColumnIfMissing(db, a, "threads", "archived_at", "TEXT NOT NULL DEFAULT ''");
                try addColumnIfMissing(db, a, "threads", "archive_mode", "TEXT NOT NULL DEFAULT ''");
                try addColumnIfMissing(db, a, "threads", "archive_digest", "TEXT NOT NULL DEFAULT ''");
                try addColumnIfMissing(db, a, "threads", "archive_bytes", "INTEGER NOT NULL DEFAULT 0");
            }

            try execMigration(db, "schema_version_step", all_migrations[next_ver - 1]);

            const set_ver = try std.fmt.allocPrint(a, "PRAGMA user_version={d};", .{next_ver});
            defer a.free(set_ver);
            const set_ver_z = try a.dupeSentinel(u8, set_ver, 0);
            defer a.free(set_ver_z);
            try sqlite.exec(db, set_ver_z);
            try sqlite.exec(db, "COMMIT;");
            ver = @intCast(next_ver);
        }

        try sqlite.exec(db, "PRAGMA foreign_keys=ON;");
    }

    // Non-destructive fast-snapshot columns (kept at user_version=10 for 100% Go rollback compatibility).
    try addColumnIfMissing(db, a, "threads", "summary_json", "BLOB");
    try addColumnIfMissing(db, a, "runs", "summary_json", "BLOB");
    try addColumnIfMissing(db, a, "tasks", "summary_json", "BLOB");
    // Pending DAG node attention (agent soft timeout), additive like summary_json.
    try addColumnIfMissing(db, a, "dag_node_states", "attention_json", "TEXT NOT NULL DEFAULT ''");
    try execMigration(db, "sql_011", sql_011);
    // Both startup recovery and every idle send look for pending work.
    try execMigration(db, "queued_runs_by_thread",
        \\CREATE INDEX IF NOT EXISTS queued_runs_by_thread ON runs(thread_id, ordinal) WHERE state='queued';
    );
    try execMigration(db, "sql_012", sql_012);
    try addColumnIfMissing(db, a, "timeline_markers", "started_at", "TEXT NOT NULL DEFAULT ''");
    try execMigration(db, "sql_013", sql_013);
    try addColumnIfMissing(db, a, "bot_messages", "created_at", "TEXT NOT NULL DEFAULT ''");
    try addColumnIfMissing(db, a, "bot_messages", "routine_id", "TEXT NOT NULL DEFAULT ''");
    try addColumnIfMissing(db, a, "bot_messages", "routine_name", "TEXT NOT NULL DEFAULT ''");
    try addColumnIfMissing(db, a, "bot_messages", "scheduled_for", "INTEGER NOT NULL DEFAULT 0");
    try addColumnIfMissing(db, a, "bot_messages", "segment_step", "REAL NOT NULL DEFAULT 999");
    try migrateBotMessagesSegmented(db, a);
    try addColumnIfMissing(db, a, "bot_steps", "commentary", "TEXT NOT NULL DEFAULT ''");
    try addColumnIfMissing(db, a, "bot_dispatches", "result", "TEXT");
    // Capture the final reply before maintenance can move its timeline into a chunk or archive.
    try execMigration(db, "bot_run_completed",
        \\CREATE TRIGGER IF NOT EXISTS bot_run_completed AFTER UPDATE OF state ON runs
        \\WHEN NEW.state='completed' AND OLD.state<>'completed'
        \\BEGIN
        \\ UPDATE bot_dispatches SET result=coalesce((
        \\  SELECT substr(json_extract(CAST(t.data AS TEXT),'$.Text'),1,4096) FROM timeline t
        \\  WHERE t.thread_id=NEW.thread_id AND t.run_id=NEW.id
        \\    AND json_extract(CAST(t.data AS TEXT),'$.Kind')='assistant'
        \\  ORDER BY t.seq DESC LIMIT 1),'')
        \\ WHERE run_id=NEW.id AND thread_id=NEW.thread_id;
        \\END;
    );
    try backfillHistoricalRuntimes(db);
    try indexToolSummaries(db, a);
}

/// SQLite matches expression indexes syntactically. Keep maintenance and
/// the index identical, including the legacy empty run_id fallback. A
/// malformed legacy payload must not prevent the database from opening.
pub fn timelineRunId(comptime prefix: []const u8) []const u8 {
    const data = "CAST(" ++ prefix ++ "data AS TEXT)";
    return "coalesce(nullif(" ++ prefix ++ "run_id,''), CASE WHEN json_valid(" ++ data ++ ") THEN json_extract(" ++ data ++ ",'$.RunID') END, '')";
}

fn indexToolSummaries(db: *sqlite.Db, a: Allocator) !void {
    // Reading run_id from the table can traverse every overflow page
    // because the column follows data.
    const run_id = comptime timelineRunId("");
    try execMigration(db, "timeline_run_sizes", "CREATE INDEX IF NOT EXISTS timeline_run_sizes ON timeline(thread_id," ++
        run_id ++ ",octet_length(data));");
    // Order the range read by sequence and resolve the summary key and
    // length without fetching each original command's table page.
    try execMigration(db, "timeline_summary_lookup", "CREATE INDEX IF NOT EXISTS timeline_summary_lookup ON timeline(thread_id,seq DESC,id,octet_length(data));");
    // An update from an older writer must also invalidate the projection.
    try execMigration(db, "timeline_tool_summaries",
        \\CREATE TABLE IF NOT EXISTS timeline_tool_summaries (
        \\  entry_id TEXT PRIMARY KEY REFERENCES timeline(id) ON DELETE CASCADE,
        \\  summary BLOB NOT NULL
        \\) WITHOUT ROWID;
        \\CREATE TRIGGER IF NOT EXISTS invalidate_tool_summary AFTER UPDATE OF data ON timeline
        \\BEGIN
        \\  DELETE FROM timeline_tool_summaries WHERE entry_id=OLD.id;
        \\END;
    );
    if (try queryInt(db, "SELECT COUNT(*) FROM schema_backfills WHERE name='folded_tool_summaries_v2'") != 0) return;
    try sqlite.exec(db, "BEGIN IMMEDIATE");
    errdefer sqlite.exec(db, "ROLLBACK") catch {};
    // The covering index lets the upgrade skip all ordinary entries.
    const sql =
        \\SELECT id,data FROM timeline INDEXED BY timeline_summary_lookup WHERE octet_length(data)>=?
        \\AND NOT EXISTS(SELECT 1 FROM timeline_tool_summaries WHERE entry_id=timeline.id)
    ;
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    _ = sqlite.sqlite3_bind_int64(stmt.?, 1, tool_summary.threshold);
    while (true) {
        switch (sqlite.sqlite3_step(stmt.?)) {
            sqlite.ROW => try tool_summary.indexSummary(db, a, sqlite.columnSlice(stmt.?, 0), sqlite.columnSlice(stmt.?, 1)),
            sqlite.DONE => break,
            else => return error.SqliteStepFailed,
        }
    }
    try sqlite.exec(db, "INSERT OR IGNORE INTO schema_backfills(name) VALUES('folded_tool_summaries_v2'); COMMIT;");
}

/// One-time idempotent backfill stamping persisted `Runtime` (and `Model` when available)
/// onto existing `runs` and hot `timeline` entries from `run_usage`, `events.source`, and
/// finally the thread's recorded `Runtime` for older unattributed terminal runs, so switching
/// agents in a session never retroactively alters historical turns.
fn backfillHistoricalRuntimes(db: *sqlite.Db) !void {
    try sqlite.exec(db,
        \\CREATE TABLE IF NOT EXISTS schema_backfills (
        \\    name TEXT PRIMARY KEY
        \\);
    );
    if (try queryInt(db, "SELECT COUNT(*) FROM schema_backfills WHERE name='run_and_timeline_runtime_v1'") > 0) return;

    try sqlite.exec(db, "BEGIN IMMEDIATE;");
    errdefer sqlite.exec(db, "ROLLBACK;") catch {};
    try execMigration(db, "backfillHistoricalRuntimes",
        \\CREATE TEMP TABLE _rt_backfill (
        \\    run_id TEXT PRIMARY KEY,
        \\    runtime TEXT NOT NULL,
        \\    model TEXT NOT NULL DEFAULT ''
        \\);
        \\INSERT OR IGNORE INTO _rt_backfill(run_id, runtime, model)
        \\SELECT run_id, lower(trim(runtime)), COALESCE(model, '')
        \\FROM run_usage
        \\WHERE run_id != '' AND trim(runtime) != '';
        \\INSERT OR IGNORE INTO _rt_backfill(run_id, runtime, model)
        \\SELECT run_id, lower(trim(source)), ''
        \\FROM events
        \\WHERE run_id != ''
        \\  AND lower(trim(source)) IN ('codex', 'agy', 'claude', 'dim', 'pi', 'opencode')
        \\GROUP BY run_id;
        \\INSERT OR IGNORE INTO _rt_backfill(run_id, runtime, model)
        \\SELECT r.id,
        \\       lower(trim(COALESCE(json_extract(CAST(r.data AS TEXT), '$.Runtime'), ''))),
        \\       COALESCE(json_extract(CAST(r.data AS TEXT), '$.Model'), '')
        \\FROM runs r
        \\WHERE json_valid(CAST(r.data AS TEXT))
        \\  AND json_type(CAST(r.data AS TEXT)) = 'object'
        \\  AND trim(COALESCE(json_extract(CAST(r.data AS TEXT), '$.Runtime'), '')) != '';
        \\INSERT OR IGNORE INTO _rt_backfill(run_id, runtime, model)
        \\SELECT r.id,
        \\       lower(trim(COALESCE(json_extract(CAST(t.data AS TEXT), '$.Runtime'), ''))),
        \\       ''
        \\FROM runs r
        \\JOIN threads t ON t.id = r.thread_id
        \\WHERE r.state != 'queued'
        \\  AND json_valid(CAST(t.data AS TEXT))
        \\  AND json_type(CAST(t.data AS TEXT)) = 'object'
        \\  AND lower(trim(COALESCE(json_extract(CAST(t.data AS TEXT), '$.Runtime'), ''))) IN ('codex', 'agy', 'claude', 'dim', 'pi', 'opencode');
        \\UPDATE runs
        \\SET data = CAST(
        \\      CASE
        \\        WHEN COALESCE(json_extract(CAST(data AS TEXT), '$.Model'), '') = ''
        \\             AND (SELECT b.model FROM _rt_backfill b WHERE b.run_id = runs.id) != ''
        \\        THEN json_set(CAST(data AS TEXT), '$.Runtime', (SELECT b.runtime FROM _rt_backfill b WHERE b.run_id = runs.id), '$.Model', (SELECT b.model FROM _rt_backfill b WHERE b.run_id = runs.id))
        \\        ELSE json_set(CAST(data AS TEXT), '$.Runtime', (SELECT b.runtime FROM _rt_backfill b WHERE b.run_id = runs.id))
        \\      END AS BLOB
        \\    ),
        \\    summary_json = CAST(
        \\      CASE
        \\        WHEN state = 'queued' THEN
        \\          json_set(CAST(data AS TEXT), '$.Runtime', (SELECT b.runtime FROM _rt_backfill b WHERE b.run_id = runs.id))
        \\        ELSE
        \\          json_remove(
        \\            CASE
        \\              WHEN COALESCE(json_extract(CAST(data AS TEXT), '$.Model'), '') = ''
        \\                   AND (SELECT b.model FROM _rt_backfill b WHERE b.run_id = runs.id) != ''
        \\              THEN json_set(CAST(data AS TEXT), '$.Runtime', (SELECT b.runtime FROM _rt_backfill b WHERE b.run_id = runs.id), '$.Model', (SELECT b.model FROM _rt_backfill b WHERE b.run_id = runs.id))
        \\              ELSE json_set(CAST(data AS TEXT), '$.Runtime', (SELECT b.runtime FROM _rt_backfill b WHERE b.run_id = runs.id))
        \\            END,
        \\            '$.Input'
        \\          )
        \\      END AS BLOB
        \\    )
        \\WHERE json_valid(CAST(data AS TEXT))
        \\  AND json_type(CAST(data AS TEXT)) = 'object'
        \\  AND COALESCE(json_extract(CAST(data AS TEXT), '$.Runtime'), '') = ''
        \\  AND EXISTS (SELECT 1 FROM _rt_backfill b WHERE b.run_id = runs.id);
        \\UPDATE timeline
        \\SET data = CAST(
        \\      json_set(
        \\        CAST(data AS TEXT),
        \\        '$.Runtime',
        \\        (SELECT b.runtime FROM _rt_backfill b WHERE b.run_id = COALESCE(NULLIF(timeline.run_id, ''), json_extract(CAST(timeline.data AS TEXT), '$.RunID')))
        \\      ) AS BLOB
        \\    )
        \\WHERE json_valid(CAST(data AS TEXT))
        \\  AND json_type(CAST(data AS TEXT)) = 'object'
        \\  AND COALESCE(json_extract(CAST(data AS TEXT), '$.Runtime'), '') = ''
        \\  AND EXISTS (
        \\    SELECT 1 FROM _rt_backfill b
        \\    WHERE b.run_id = COALESCE(NULLIF(timeline.run_id, ''), json_extract(CAST(timeline.data AS TEXT), '$.RunID'))
        \\  );
        \\DROP TABLE _rt_backfill;
        \\INSERT OR REPLACE INTO schema_backfills(name) VALUES ('run_and_timeline_runtime_v1');
    );
    try sqlite.exec(db, "COMMIT;");
}

const SavedSchemaObj = struct {
    kind: []u8,
    name: []u8,
    sql: [:0]u8,
};

fn collectDependentSchemaObjs(db: *sqlite.Db, a: Allocator, table: []const u8) !std.ArrayList(SavedSchemaObj) {
    const query =
        \\SELECT type, name, sql FROM sqlite_master
        \\WHERE type IN ('trigger', 'view')
        \\  AND sql IS NOT NULL
        \\  AND (lower(tbl_name) = lower(?1) OR instr(lower(sql), lower(?1)) > 0)
        \\ORDER BY rowid
    ;
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(db, query.ptr, @intCast(query.len), &stmt, null) != sqlite.OK) {
        return error.SqlitePrepareFailed;
    }
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    try sqlite.bindText(stmt.?, 1, table);

    var out: std.ArrayList(SavedSchemaObj) = .empty;
    errdefer {
        for (out.items) |obj| {
            a.free(obj.kind);
            a.free(obj.name);
            a.free(obj.sql);
        }
        out.deinit(a);
    }

    while (true) {
        const rc = sqlite.sqlite3_step(stmt.?);
        if (rc == sqlite.DONE) break;
        if (rc != sqlite.ROW) return error.SqliteStepFailed;
        const kind = try a.dupe(u8, sqlite.columnSlice(stmt.?, 0));
        errdefer a.free(kind);
        const name = try a.dupe(u8, sqlite.columnSlice(stmt.?, 1));
        errdefer a.free(name);
        const sql = try a.dupeSentinel(u8, sqlite.columnSlice(stmt.?, 2), 0);
        errdefer a.free(sql);
        try out.append(a, .{ .kind = kind, .name = name, .sql = sql });
    }
    return out;
}

fn formatDropSchemaObjZ(a: Allocator, kind: []const u8, name: []const u8) ![:0]u8 {
    const keyword = if (std.mem.eql(u8, kind, "view")) "VIEW" else "TRIGGER";
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    try buf.appendSlice(a, "DROP ");
    try buf.appendSlice(a, keyword);
    try buf.appendSlice(a, " IF EXISTS \"");
    for (name) |c| {
        if (c == '"') try buf.append(a, '"');
        try buf.append(a, c);
    }
    try buf.appendSlice(a, "\";");
    return buf.toOwnedSliceSentinel(a, 0);
}

/// Safely runs a SQLite table-rebuild migration (CREATE v2 -> INSERT -> DROP -> ALTER RENAME)
/// following SQLite's 12-step procedure: suspends `PRAGMA foreign_keys` outside the transaction,
/// drops any triggers/views referencing `table` before `DROP TABLE` (preventing `ALTER TABLE
/// RENAME` from failing schema validation against dangling references such as `bot_project_removed`),
/// and atomically restores every dropped trigger/view after the rename completes.
fn rebuildTable(db: *sqlite.Db, a: Allocator, stage: []const u8, table: []const u8, body_sql: [:0]const u8) !void {
    var deps = try collectDependentSchemaObjs(db, a, table);
    defer {
        for (deps.items) |obj| {
            a.free(obj.kind);
            a.free(obj.name);
            a.free(obj.sql);
        }
        deps.deinit(a);
    }

    const prev_fk = try queryInt(db, "PRAGMA foreign_keys");
    if (prev_fk != 0) try execMigration(db, "rebuildTable.fk_off", "PRAGMA foreign_keys=OFF;");
    defer if (prev_fk != 0) sqlite.exec(db, "PRAGMA foreign_keys=ON;") catch {};

    try execMigration(db, "rebuildTable.begin", "BEGIN IMMEDIATE;");
    errdefer sqlite.exec(db, "ROLLBACK;") catch {};

    for (deps.items) |obj| {
        const drop_sql = try formatDropSchemaObjZ(a, obj.kind, obj.name);
        defer a.free(drop_sql);
        try execMigration(db, obj.name, drop_sql);
    }
    try execMigration(db, stage, body_sql);
    for (deps.items) |obj| {
        try execMigration(db, obj.name, obj.sql);
    }
    try execMigration(db, "rebuildTable.commit", "COMMIT;");
}

/// Drops the legacy `UNIQUE(bot_id, parent_id)` constraint on `bot_messages` so one Bot turn
/// can deliver multiple segmented iMessage-style bubbles while preserving all existing rows.
fn migrateBotMessagesSegmented(db: *sqlite.Db, a: Allocator) !void {
    const has_unique = try queryInt(db,
        \\SELECT COUNT(*) FROM sqlite_master
        \\WHERE type='table' AND name='bot_messages' AND instr(replace(sql,' ',''), 'UNIQUE(bot_id,parent_id)') > 0
    );
    if (has_unique == 0) {
        try execMigration(db, "bot_messages_parent", "CREATE INDEX IF NOT EXISTS bot_messages_parent ON bot_messages(bot_id,parent_id);");
        return;
    }
    try rebuildTable(db, a, "migrateBotMessagesSegmented", "bot_messages",
        \\DROP TABLE IF EXISTS bot_messages_v2;
        \\CREATE TABLE bot_messages_v2 (
        \\    id TEXT PRIMARY KEY,
        \\    bot_id TEXT NOT NULL,
        \\    conversation_id TEXT NOT NULL DEFAULT '',
        \\    role TEXT NOT NULL,
        \\    content TEXT NOT NULL,
        \\    client_id TEXT,
        \\    fingerprint TEXT NOT NULL DEFAULT '',
        \\    parent_id TEXT,
        \\    created_at TEXT NOT NULL DEFAULT '',
        \\    routine_id TEXT NOT NULL DEFAULT '',
        \\    routine_name TEXT NOT NULL DEFAULT '',
        \\    scheduled_for INTEGER NOT NULL DEFAULT 0,
        \\    segment_step REAL NOT NULL DEFAULT 999,
        \\    UNIQUE(bot_id, client_id)
        \\);
        \\INSERT INTO bot_messages_v2(
        \\    id, bot_id, conversation_id, role, content, client_id, fingerprint,
        \\    parent_id, created_at, routine_id, routine_name, scheduled_for, segment_step
        \\)
        \\SELECT
        \\    id, bot_id, conversation_id, role, content, client_id, fingerprint,
        \\    parent_id, created_at, routine_id, routine_name, scheduled_for, segment_step
        \\FROM bot_messages ORDER BY rowid;
        \\DROP TABLE bot_messages;
        \\ALTER TABLE bot_messages_v2 RENAME TO bot_messages;
        \\CREATE INDEX IF NOT EXISTS bot_messages_bot ON bot_messages(bot_id);
        \\CREATE INDEX IF NOT EXISTS bot_messages_parent ON bot_messages(bot_id,parent_id);
        \\CREATE INDEX IF NOT EXISTS bot_inbox ON bot_messages(bot_id,role,conversation_id);
    );
}

test "migrateBotMessagesSegmented drops legacy UNIQUE(bot_id, parent_id) while preserving rows" {
    const t = std.testing;
    var db: ?*sqlite.Db = null;
    try t.expectEqual(sqlite.OK, sqlite.sqlite3_open_v2(":memory:", &db, sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE | sqlite.OPEN_FULLMUTEX, null));
    defer _ = sqlite.sqlite3_close_v2(db.?);

    try sqlite.exec(db.?,
        \\CREATE TABLE bot_messages (
        \\    id TEXT PRIMARY KEY,
        \\    bot_id TEXT NOT NULL,
        \\    conversation_id TEXT NOT NULL DEFAULT '',
        \\    role TEXT NOT NULL,
        \\    content TEXT NOT NULL,
        \\    client_id TEXT,
        \\    fingerprint TEXT NOT NULL DEFAULT '',
        \\    parent_id TEXT,
        \\    created_at TEXT NOT NULL DEFAULT '',
        \\    routine_id TEXT NOT NULL DEFAULT '',
        \\    routine_name TEXT NOT NULL DEFAULT '',
        \\    scheduled_for INTEGER NOT NULL DEFAULT 0,
        \\    segment_step REAL NOT NULL DEFAULT 999,
        \\    UNIQUE(bot_id, client_id),
        \\    UNIQUE(bot_id, parent_id)
        \\);
        \\INSERT INTO bot_messages(id,bot_id,conversation_id,role,content) VALUES('u1','b1','c1','user','hi');
        \\INSERT INTO bot_messages(id,bot_id,conversation_id,parent_id,role,content) VALUES('a1','b1','c1','u1','assistant','seg1');
    );
    try migrateBotMessagesSegmented(db.?, t.allocator);
    try sqlite.exec(db.?, "INSERT INTO bot_messages(id,bot_id,conversation_id,parent_id,role,content) VALUES('a2','b1','c1','u1','assistant','seg2');");
    try t.expectEqual(@as(i64, 3), try queryInt(db.?, "SELECT COUNT(*) FROM bot_messages"));
}

test "migrate upgrades legacy bot_messages with bot_project_removed trigger intact and is idempotent" {
    const t = std.testing;
    var db: ?*sqlite.Db = null;
    try t.expectEqual(sqlite.OK, sqlite.sqlite3_open_v2(":memory:", &db, sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE | sqlite.OPEN_FULLMUTEX, null));
    defer _ = sqlite.sqlite3_close_v2(db.?);

    // Seed a real pre-segmentation v10 database: base schema + legacy sql_013
    // (bot_messages with UNIQUE(bot_id, parent_id) AND bot_project_removed trigger on projects).
    try sqlite.exec(db.?, "PRAGMA foreign_keys=OFF;");
    for (all_migrations, 1..) |sql, idx| {
        if (idx == 9) {
            try addColumnIfMissing(db.?, t.allocator, "threads", "storage_tier", "TEXT NOT NULL DEFAULT 'hot'");
            try addColumnIfMissing(db.?, t.allocator, "threads", "last_active_at", "TEXT NOT NULL DEFAULT ''");
            try addColumnIfMissing(db.?, t.allocator, "threads", "archived_at", "TEXT NOT NULL DEFAULT ''");
            try addColumnIfMissing(db.?, t.allocator, "threads", "archive_mode", "TEXT NOT NULL DEFAULT ''");
            try addColumnIfMissing(db.?, t.allocator, "threads", "archive_digest", "TEXT NOT NULL DEFAULT ''");
            try addColumnIfMissing(db.?, t.allocator, "threads", "archive_bytes", "INTEGER NOT NULL DEFAULT 0");
        }
        try sqlite.exec(db.?, sql);
    }
    try sqlite.exec(db.?, "PRAGMA user_version=10; PRAGMA foreign_keys=ON;");
    try sqlite.exec(db.?,
        \\CREATE TABLE bots (
        \\    id TEXT PRIMARY KEY,
        \\    data TEXT NOT NULL
        \\);
        \\CREATE TABLE bot_messages (
        \\    id TEXT PRIMARY KEY,
        \\    bot_id TEXT NOT NULL,
        \\    conversation_id TEXT NOT NULL DEFAULT '',
        \\    role TEXT NOT NULL,
        \\    content TEXT NOT NULL,
        \\    client_id TEXT,
        \\    fingerprint TEXT NOT NULL DEFAULT '',
        \\    parent_id TEXT,
        \\    created_at TEXT NOT NULL DEFAULT '',
        \\    routine_id TEXT NOT NULL DEFAULT '',
        \\    routine_name TEXT NOT NULL DEFAULT '',
        \\    scheduled_for INTEGER NOT NULL DEFAULT 0,
        \\    UNIQUE(bot_id, client_id),
        \\    UNIQUE(bot_id, parent_id)
        \\);
        \\CREATE INDEX bot_messages_bot ON bot_messages(bot_id);
        \\CREATE INDEX bot_inbox ON bot_messages(bot_id,role,conversation_id);
        \\CREATE TRIGGER bot_project_removed AFTER DELETE ON projects
        \\BEGIN
        \\    UPDATE bots SET data = json_set(data, '$.invalidated', json('true'),
        \\                                     '$.version', json_extract(data, '$.version') + 1)
        \\    WHERE json_extract(data, '$.project_id') = OLD.id;
        \\    UPDATE bot_messages SET role='interrupted' WHERE role='queued' AND
        \\        bot_id IN (SELECT id FROM bots WHERE json_extract(data, '$.project_id')=OLD.id);
        \\END;
        \\CREATE VIEW bot_messages_summary AS SELECT id, bot_id, role FROM bot_messages;
        \\INSERT INTO projects(id, path, data) VALUES('p1', '/tmp/p1', '{}');
        \\INSERT INTO bots(id, data) VALUES('b1', '{"id":"b1","project_id":"p1","version":1,"invalidated":false}');
        \\INSERT INTO bot_messages(id, bot_id, conversation_id, role, content) VALUES('u1', 'b1', 'c1', 'user', 'hello');
        \\INSERT INTO bot_messages(id, bot_id, conversation_id, parent_id, role, content) VALUES('a1', 'b1', 'c1', 'u1', 'assistant', 'part1');
        \\INSERT INTO bot_messages(id, bot_id, conversation_id, role, content) VALUES('q1', 'b1', 'c1', 'queued', 'pending');
    );

    // Full migrate must succeed even with bot_project_removed trigger and dependent view present.
    try migrate(db.?, t.allocator, null);
    // Re-running migrate must be a clean no-op.
    try migrate(db.?, t.allocator, null);

    // Foreign keys must remain enabled after table rebuild.
    try t.expectEqual(@as(i64, 1), try queryInt(db.?, "PRAGMA foreign_keys"));
    // Segmented assistant replies sharing (bot_id, parent_id) must now succeed.
    try sqlite.exec(db.?, "INSERT INTO bot_messages(id,bot_id,conversation_id,parent_id,role,content,segment_step) VALUES('a2','b1','c1','u1','assistant','part2',1);");
    try t.expectEqual(@as(i64, 4), try queryInt(db.?, "SELECT COUNT(*) FROM bot_messages"));
    // Dependent view must still exist and query the rebuilt table.
    try t.expectEqual(@as(i64, 4), try queryInt(db.?, "SELECT COUNT(*) FROM bot_messages_summary"));
    // Dependent trigger bot_project_removed must still exist and fire on project deletion.
    try t.expectEqual(@as(i64, 1), try queryInt(db.?, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='bot_project_removed'"));
    try sqlite.exec(db.?, "DELETE FROM projects WHERE id='p1';");
    try t.expectEqual(@as(i64, 1), try queryInt(db.?, "SELECT COUNT(*) FROM bot_messages WHERE id='q1' AND role='interrupted'"));
    try t.expectEqual(@as(i64, 1), try queryInt(db.?, "SELECT COUNT(*) FROM bots WHERE id='b1' AND json_extract(data,'$.invalidated')=1"));
}
