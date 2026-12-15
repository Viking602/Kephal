//! DAG run persistence: dag_runs, dag_node_states, dag_node_attempts
//! (tables from migration 010). Reads build JSON inside SQLite with
//! json_object, in the exact field names that the GUI parses
//! (gui/src/app/protocol.zig DAGRunRecord, DAGNodeStateRecord,
//! DAGNodeAttemptRecord, DAGRunSnapshot, DAGRunListResult).
const std = @import("std");
const c_libs = @import("../c_libs.zig");
const sqlite = c_libs.sqlite;
const Store = @import("db.zig").Store;
const Allocator = std.mem.Allocator;

/// Bind a tuple: strings as TEXT, integers as INTEGER, null / null optionals as NULL.
fn bindAll(stmt: *sqlite.Stmt, args: anytype) !void {
    inline for (args, 0..) |arg, i| {
        const idx: c_int = @intCast(i + 1);
        try bindOne(stmt, idx, arg);
    }
}

fn bindOne(stmt: *sqlite.Stmt, idx: c_int, arg: anytype) !void {
    const T = @TypeOf(arg);
    switch (@typeInfo(T)) {
        .optional => if (arg) |v| try bindOne(stmt, idx, v) else {
            _ = sqlite.sqlite3_bind_null(stmt, idx);
        },
        .null => _ = sqlite.sqlite3_bind_null(stmt, idx),
        .int, .comptime_int => _ = sqlite.sqlite3_bind_int64(stmt, idx, @intCast(arg)),
        else => try sqlite.bindText(stmt, idx, arg),
    }
}

pub fn exec(st: *Store, sql: []const u8, args: anytype) !void {
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(st.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    try bindAll(stmt.?, args);
    if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
}

/// Run a query whose single column is one JSON text value per row; return a JSON array.
fn jsonArray(st: *Store, a: Allocator, sql: []const u8, args: anytype) ![]u8 {
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(st.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    try bindAll(stmt.?, args);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '[');
    var first = true;
    while (true) {
        const rc = sqlite.sqlite3_step(stmt.?);
        if (rc == sqlite.DONE) break;
        if (rc != sqlite.ROW) return error.SqliteStepFailed;
        if (!first) try out.append(a, ',');
        first = false;
        try out.appendSlice(a, sqlite.columnSlice(stmt.?, 0));
    }
    try out.append(a, ']');
    return out.toOwnedSlice(a);
}

pub fn begin(st: *Store) void {
    sqlite.exec(st.db, "BEGIN IMMEDIATE") catch {};
}
pub fn commit(st: *Store) void {
    sqlite.exec(st.db, "COMMIT") catch {};
}

pub const RunInsert = struct {
    id: []const u8,
    kind: []const u8,
    workflow_id: []const u8,
    workflow_name: []const u8,
    project_id: []const u8,
    cwd: []const u8,
    goal: []const u8,
    props_json: []const u8,
    snapshot_json: []const u8,
    state: []const u8,
    run_dir: []const u8,
    caller_kind: []const u8,
    caller_pane_id: []const u8,
    human_timeout_sec: i64,
    now: i64,
};

pub fn insertRun(st: *Store, r: RunInsert) !void {
    try exec(st,
        \\INSERT INTO dag_runs(id,kind,workflow_id,workflow_name,project_id,cwd,goal,props_json,snapshot_json,state,run_dir,caller_kind,caller_pane_id,human_timeout_sec,created_at,updated_at)
        \\VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
    , .{ r.id, r.kind, r.workflow_id, r.workflow_name, r.project_id, r.cwd, r.goal, r.props_json, r.snapshot_json, r.state, r.run_dir, r.caller_kind, r.caller_pane_id, r.human_timeout_sec, r.now, r.now });
}

pub fn updateRun(st: *Store, id: []const u8, state: []const u8, summary: []const u8, err: []const u8, terminal_ports_json: []const u8, ended_at: ?i64, now: i64) !void {
    try exec(st, "UPDATE dag_runs SET state=?, summary=?, error=?, terminal_ports_json=?, ended_at=?, updated_at=? WHERE id=?", .{ state, summary, err, terminal_ports_json, ended_at, now, id });
}

pub const NodeRow = struct {
    node_id: []const u8,
    state: []const u8,
    attempts: i64,
    iterations: i64,
    last_ports_json: []const u8,
    last_summary: []const u8,
    last_run_id: []const u8,
    last_output_rel: []const u8,
    blocked_since: ?i64,
    /// Pending "possible_timeout" attention as a JSON object, or "" (none).
    attention_json: []const u8 = "",
};

pub fn upsertNode(st: *Store, run_id: []const u8, n: NodeRow, now: i64) !void {
    try exec(st,
        \\INSERT INTO dag_node_states(dag_run_id,node_id,state,attempts,iterations,last_ports_json,last_summary,last_run_id,last_output_rel,blocked_since,attention_json,updated_at)
        \\VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
        \\ON CONFLICT(dag_run_id,node_id) DO UPDATE SET state=excluded.state, attempts=excluded.attempts,
        \\ iterations=excluded.iterations, last_ports_json=excluded.last_ports_json, last_summary=excluded.last_summary,
        \\ last_run_id=excluded.last_run_id, last_output_rel=excluded.last_output_rel, blocked_since=excluded.blocked_since,
        \\ attention_json=excluded.attention_json, updated_at=excluded.updated_at
    , .{ run_id, n.node_id, n.state, n.attempts, n.iterations, n.last_ports_json, n.last_summary, n.last_run_id, n.last_output_rel, n.blocked_since, n.attention_json, now });
}

pub fn insertAttempt(st: *Store, run_id: []const u8, node_id: []const u8, attempt: i64, iteration: i64, output_rel: []const u8, now: i64) !void {
    try exec(st,
        \\INSERT OR REPLACE INTO dag_node_attempts(dag_run_id,node_id,attempt,iteration,state,output_rel,started_at)
        \\VALUES(?,?,?,?,'running',?,?)
    , .{ run_id, node_id, attempt, iteration, output_rel, now });
}

pub const AttemptEnd = struct {
    state: []const u8,
    selected_ports_json: []const u8 = "[]",
    summary: []const u8 = "",
    err: []const u8 = "",
    thread_id: []const u8 = "",
    run_id: []const u8 = "",
};

pub fn finishAttempt(st: *Store, dag_run_id: []const u8, node_id: []const u8, attempt: i64, e: AttemptEnd, now: i64) !void {
    try exec(st,
        \\UPDATE dag_node_attempts SET state=?, selected_ports_json=?, summary=?, error=?, thread_id=?, run_id=?,
        \\ ended_at=?, duration_ms=MAX(0,(? - started_at)*1000) WHERE dag_run_id=? AND node_id=? AND attempt=?
    , .{ e.state, e.selected_ports_json, e.summary, e.err, e.thread_id, e.run_id, now, now, dag_run_id, node_id, attempt });
}

/// List rows also carry the first pending possible_timeout attention of an
/// active run (node_id and elapsed_sec added; no hint), so a caller sees every
/// run that waits for a confirmation, not only the one it reads in full.
const run_obj_list =
    \\json_object('id',id,'kind',kind,'workflow_id',workflow_id,'workflow_name',workflow_name,'project_id',project_id,
    \\'cwd',cwd,'goal',goal,'props_json',props_json,'state',state,'terminal_ports_json',terminal_ports_json,
    \\'summary',summary,'run_dir',run_dir,'caller_kind',caller_kind,'caller_pane_id',caller_pane_id,
    \\'human_timeout_sec',human_timeout_sec,'error',error,'created_at',created_at,'updated_at',updated_at,'ended_at',ended_at,
    \\'attention',json((SELECT json_set(n.attention_json,'$.node_id',n.node_id,'$.elapsed_sec',
    \\MAX(0,CAST(strftime('%s','now') AS INTEGER)-COALESCE(json_extract(n.attention_json,'$.started_at'),0)))
    \\FROM dag_node_states n WHERE n.dag_run_id=dag_runs.id AND n.state='running' AND n.attention_json!=''
    \\AND dag_runs.state IN ('running','waiting_human') ORDER BY n.rowid LIMIT 1)))
;
const run_obj_full =
    \\json_object('id',id,'kind',kind,'workflow_id',workflow_id,'workflow_name',workflow_name,'project_id',project_id,
    \\'cwd',cwd,'goal',goal,'props_json',props_json,'snapshot_json',snapshot_json,'state',state,'terminal_ports_json',terminal_ports_json,
    \\'summary',summary,'run_dir',run_dir,'caller_kind',caller_kind,'caller_pane_id',caller_pane_id,
    \\'human_timeout_sec',human_timeout_sec,'error',error,'created_at',created_at,'updated_at',updated_at,'ended_at',ended_at)
;

/// One run as a DAGRunRecord JSON object (with snapshot_json), or null.
pub fn runJsonAlloc(st: *Store, a: Allocator, id: []const u8) !?[]u8 {
    const arr = try jsonArray(st, a, "SELECT " ++ run_obj_full ++ " FROM dag_runs WHERE id=?", .{id});
    defer a.free(arr);
    if (arr.len <= 2) return null;
    return try a.dupe(u8, arr[1 .. arr.len - 1]);
}

/// DAGNodeStateRecord array of one run.
pub fn nodesJsonAlloc(st: *Store, a: Allocator, id: []const u8) ![]u8 {
    return jsonArray(st, a,
        \\SELECT json_object('dag_run_id',dag_run_id,'node_id',node_id,'state',state,'attempts',attempts,'iterations',iterations,
        \\'last_ports_json',last_ports_json,'last_summary',last_summary,'last_run_id',last_run_id,'last_output_rel',last_output_rel,
        \\'blocked_since',blocked_since,'notified_at',notified_at,'updated_at',updated_at,
        \\'attention',json(NULLIF(attention_json,'')))
        \\FROM dag_node_states WHERE dag_run_id=? ORDER BY rowid
    , .{id});
}

/// DAGRunSnapshot: {"run":{...},"nodes":[...],"attempts":[...]}, or null.
pub fn snapshotJsonAlloc(st: *Store, a: Allocator, id: []const u8) !?[]u8 {
    const run = (try runJsonAlloc(st, a, id)) orelse return null;
    defer a.free(run);
    const nodes = try nodesJsonAlloc(st, a, id);
    defer a.free(nodes);
    const attempts = try jsonArray(st, a,
        \\SELECT json_object('dag_run_id',dag_run_id,'node_id',node_id,'attempt',attempt,'iteration',iteration,'thread_id',thread_id,
        \\'run_id',run_id,'state',state,'selected_ports_json',selected_ports_json,'summary',summary,'output_rel',output_rel,
        \\'artifacts_json',artifacts_json,'error',error,'started_at',started_at,'ended_at',ended_at,'duration_ms',duration_ms)
        \\FROM dag_node_attempts WHERE dag_run_id=? ORDER BY started_at, node_id, attempt
    , .{id});
    defer a.free(attempts);
    return try std.fmt.allocPrint(a, "{{\"run\":{s},\"nodes\":{s},\"attempts\":{s}}}", .{ run, nodes, attempts });
}

/// DAGRunListResult: {"runs":[...]} newest first. Empty project_id lists every project.
pub fn listRunsJsonAlloc(st: *Store, a: Allocator, project_id: []const u8, limit: i64) ![]u8 {
    const lim: i64 = if (limit <= 0 or limit > 500) 50 else limit;
    const arr = try jsonArray(st, a, "SELECT " ++ run_obj_list ++ " FROM dag_runs WHERE (?='' OR project_id=?) ORDER BY created_at DESC, rowid DESC LIMIT ?", .{ project_id, project_id, lim });
    defer a.free(arr);
    return try std.fmt.allocPrint(a, "{{\"runs\":{s}}}", .{arr});
}

pub fn deleteRun(st: *Store, id: []const u8) !void {
    try exec(st, "DELETE FROM dag_node_attempts WHERE dag_run_id=?", .{id});
    try exec(st, "DELETE FROM dag_node_states WHERE dag_run_id=?", .{id});
    try exec(st, "DELETE FROM dag_runs WHERE id=?", .{id});
}

/// Startup recovery: a run that was running when the last daemon stopped has
/// lost its node processes. Park it as interrupted so resume can continue it.
/// Runs that wait for a human keep waiting: the gate needs no process.
pub fn interruptOrphans(st: *Store, now: i64) !void {
    try exec(st,
        \\UPDATE dag_node_attempts SET state='interrupted', error='daemon restarted', ended_at=?
        \\WHERE state='running' AND dag_run_id IN (SELECT id FROM dag_runs WHERE state IN ('pending','running','waiting_human'))
    , .{now});
    try exec(st,
        \\UPDATE dag_node_states SET state='interrupted', updated_at=?
        \\WHERE state IN ('running','ready') AND dag_run_id IN (SELECT id FROM dag_runs WHERE state IN ('pending','running','waiting_human'))
    , .{now});
    try exec(st,
        \\UPDATE dag_runs SET state='interrupted', error='daemon restarted', updated_at=?
        \\WHERE state IN ('pending','running')
        \\   OR (state='waiting_human' AND id IN (SELECT dag_run_id FROM dag_node_states WHERE state='interrupted'))
    , .{now});
}
