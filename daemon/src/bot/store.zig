//! Short Bot reads/writes, serialized by actor_mu. All parsed values belong to the caller arena.
const std = @import("std");
const wire = @import("shared").protocol;
const sql = @import("../c_libs.zig").sqlite;
const Store = @import("../store/db.zig").Store;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const parse_opts: std.json.ParseOptions = .{ .allocate = .alloc_always, .ignore_unknown_fields = true };

pub fn id(ar: Allocator) !Str {
    var bytes: [16]u8 = undefined;
    try std.Io.Threaded.global_single_threaded.io().randomSecure(&bytes);
    return ar.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

pub fn query(comptime T: type, ar: Allocator, st: *Store, statement: Str, values: []const Str) ![]const T {
    const raw = try st.queryRawJsonArray(statement, values);
    defer st.allocator.free(raw);
    return std.json.parseFromSliceLeaky([]const T, ar, raw, parse_opts);
}

pub fn exec(st: *Store, statement: Str, values: []const Str) !void {
    var stmt: ?*sql.Stmt = null;
    if (sql.sqlite3_prepare_v2(st.db, statement.ptr, @intCast(statement.len), &stmt, null) != sql.OK) return error.SqlitePrepareFailed;
    defer _ = sql.sqlite3_finalize(stmt.?);
    for (values, 0..) |v, i| try sql.bindText(stmt.?, @intCast(i + 1), v);
    if (sql.sqlite3_step(stmt.?) != sql.DONE) return error.SqliteStepFailed;
}

pub fn load(ar: Allocator, st: *Store, bot_id: Str) !wire.Bot {
    const rows = try query(wire.Bot, ar, st, "SELECT data FROM bots WHERE id=?", &.{bot_id});
    return if (rows.len == 1) rows[0] else error.BotNotFound;
}

pub fn requireScope(st: *Store, bot: wire.Bot) !void {
    if (bot.invalidated) return error.BotProjectRemoved;
    if (bot.project_id.len > 0) {
        const raw = (try st.getProjectJsonAlloc(bot.project_id)) orelse return error.BotProjectRemoved;
        defer st.allocator.free(raw);
        const project = try wire.parse(struct { Archived: bool = false }, st.allocator, raw);
        defer project.deinit();
        if (project.value.Archived) return error.BotProjectRemoved;
    }
}

pub fn set(ar: Allocator, st: *Store, bot: wire.Bot) !void {
    const data = try std.json.Stringify.valueAlloc(ar, bot, .{});
    try exec(st, "INSERT INTO bots(id,data) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data", &.{ bot.id, data });
}

pub fn remove(st: *Store, bot_id: Str) !void {
    try sql.exec(st.db, "BEGIN IMMEDIATE");
    errdefer sql.exec(st.db, "ROLLBACK") catch {};
    try exec(st, "DELETE FROM bot_dispatches WHERE bot_id=?", &.{bot_id});
    try exec(st, "DELETE FROM bot_routines WHERE bot_id=?", &.{bot_id});
    try exec(st, "DELETE FROM bot_steps WHERE message_id IN (SELECT id FROM bot_messages WHERE bot_id=?)", &.{bot_id});
    try exec(st, "DELETE FROM bot_messages WHERE bot_id=?", &.{bot_id});
    try exec(st, "DELETE FROM bots WHERE id=?", &.{bot_id});
    try sql.exec(st.db, "COMMIT");
}

pub fn active(ar: Allocator, st: *Store, bot_id: Str, message_id: Str) !bool {
    const rows = try query(i64, ar, st,
        \\SELECT 1 FROM bot_dispatches b JOIN runs r ON r.id=b.run_id
        \\WHERE b.bot_id=?1 AND (?2='' OR b.message_id=?2)
        \\AND r.state IN ('dispatching','running','queued','cancelling') LIMIT 1
    , &.{ bot_id, message_id });
    return rows.len > 0;
}

pub fn threads(ar: Allocator, st: *Store, bot: wire.Bot) ![]const wire.BotThread {
    if (bot.invalidated) return &.{};
    return threadPage(ar, st, bot.project_id, "", 0, -1);
}

pub fn threadPage(ar: Allocator, st: *Store, project_id: Str, filter: Str, offset: u32, limit: i64) ![]const wire.BotThread {
    return query(wire.BotThread, ar, st,
        \\SELECT json_object('id',t.id, 'project_id',t.project_id,
        \\ 'title',coalesce(json_extract(t.summary_json,'$.Title'),''),
        \\ 'agent',coalesce(json_extract(t.summary_json,'$.Runtime'),''),
        \\ 'state',coalesce((SELECT r.state FROM runs r WHERE r.thread_id=t.id AND
        \\ r.state IN ('running','queued','dispatching','cancelling','needs_reconcile')
        \\ ORDER BY r.state='queued', r.ordinal LIMIT 1),'idle'),
        \\ 'archived',json(CASE WHEN t.storage_tier='archived' OR json_extract(t.summary_json,'$.Archived') THEN 'true' ELSE 'false' END),
        \\ 'managed',json(CASE WHEN coalesce(json_extract(t.summary_json,'$.TaskID'),'')<>''
        \\ OR coalesce(json_extract(t.summary_json,'$.Role'),'')<>'' THEN 'true' ELSE 'false' END))
        \\FROM threads t JOIN projects p ON p.id=t.project_id
        \\WHERE (?1='' OR t.project_id=?1) AND t.project_id<>'__dag_headless__'
        \\AND NOT coalesce(json_extract(CAST(p.data AS TEXT),'$.Archived'),0)
        \\AND (?2='' OR instr(lower(t.id),lower(?2)) OR instr(lower(json_extract(t.summary_json,'$.Title')),lower(?2))
        \\ OR instr(lower(json_extract(t.summary_json,'$.Runtime')),lower(?2)))
        \\ORDER BY t.last_active_at DESC,t.ordinal DESC,t.id LIMIT ?3 OFFSET ?4
    , &.{ project_id, filter, try std.fmt.allocPrint(ar, "{d}", .{limit}), try std.fmt.allocPrint(ar, "{d}", .{offset}) });
}

pub fn summaries(ar: Allocator, st: *Store) ![]wire.Bot {
    const rows = try st.queryRawJsonArray(
        \\SELECT json_set(b.data,'$.preview',coalesce((
        \\ SELECT substr(replace(replace(coalesce(nullif(m.routine_name,''),nullif(j.result,''),m.content),char(10),' '),char(13),' '),1,100)
        \\ FROM bot_messages m LEFT JOIN bot_dispatches j ON j.bot_id=m.bot_id AND j.message_id=m.id AND m.fingerprint LIKE 'manual/%'
        \\ WHERE m.bot_id=b.id AND m.conversation_id=json_extract(b.data,'$.conversation_id')
        \\ AND (m.role IN ('user','steer','assistant') OR (m.role='queued' AND m.routine_id='')) ORDER BY m.rowid DESC LIMIT 1),''),
        \\ '$.running',json(CASE WHEN EXISTS(
        \\ SELECT 1 FROM bot_dispatches j JOIN runs r ON r.id=j.run_id WHERE j.bot_id=b.id
        \\ AND r.state IN ('running','queued','dispatching','cancelling','needs_reconcile'))
        \\ OR EXISTS(SELECT 1 FROM bot_messages m WHERE m.bot_id=b.id AND m.conversation_id=json_extract(b.data,'$.conversation_id')
        \\ AND m.role='queued' AND m.routine_id='')
        \\ THEN 'true' ELSE 'false' END)) FROM bots b ORDER BY b.rowid
    , &.{});
    defer st.allocator.free(rows);
    return std.json.parseFromSliceLeaky([]wire.Bot, ar, rows, parse_opts);
}

pub fn queued(ar: Allocator, st: *Store, bot: wire.Bot) !usize {
    const count = try query(usize, ar, st, "SELECT count(*) FROM bot_messages WHERE bot_id=? AND conversation_id=? AND role='queued'", &.{ bot.id, bot.conversation_id });
    return count[0];
}

/// At the global worker limit, keep one open chat per Bot. Scheduled
/// prompts have their own identity and cannot absorb a user's message.
pub fn waitingChat(ar: Allocator, st: *Store, bot: wire.Bot) !?Str {
    const rows = try query(Str, ar, st,
        \\SELECT json_quote(id) FROM bot_messages WHERE bot_id=? AND conversation_id=?
        \\AND role='queued' AND routine_id='' ORDER BY rowid LIMIT 1
    , &.{ bot.id, bot.conversation_id });
    return if (rows.len == 0) null else rows[0];
}

pub fn updates(ar: Allocator, st: *Store, bot: wire.Bot, parent: Str) ![]const Str {
    return query(Str, ar, st,
        \\SELECT json_quote(content) FROM bot_messages WHERE bot_id=? AND conversation_id=?
        \\AND parent_id=? AND role='steer' ORDER BY rowid
    , &.{ bot.id, bot.conversation_id, parent });
}

pub fn stopWaiting(ar: Allocator, st: *Store, bot: wire.Bot, message: Str) !void {
    try sql.exec(st.db, "BEGIN IMMEDIATE");
    errdefer sql.exec(st.db, "ROLLBACK") catch {};
    try exec(st, "UPDATE bot_messages SET role='user' WHERE id=? AND role='queued'", &.{message});
    try reply(ar, st, bot, message, "error", "Canceled");
    try sql.exec(st.db, "COMMIT");
}

const run_result =
    \\CASE WHEN r.state='completed' THEN coalesce(b.result,'') ELSE substr(coalesce(json_extract(r.summary_json,'$.Detail'),''),1,1000) END
;

/// Earlier builds kept only the run ID. Resolve those receipts once, including cold storage.
pub fn recoverResults(ar: Allocator, st: *Store) !void {
    const ids = try query(Str, ar, st,
        \\SELECT json_quote(b.run_id) FROM bot_dispatches b JOIN runs r ON r.id=b.run_id AND r.thread_id=b.thread_id
        \\WHERE b.result IS NULL AND r.state='completed'
    , &.{});
    for (ids) |run_id| {
        const raw = @import("../store/maintenance.zig").runEntriesJsonAlloc(st.allocator, st, run_id) catch |err| {
            std.log.warn("Bot result recovery failed: {s}", .{@errorName(err)});
            continue;
        };
        defer st.allocator.free(raw);
        try exec(st,
            \\UPDATE bot_dispatches SET result=coalesce((
            \\ SELECT substr(json_extract(value,'$.Text'),1,4096) FROM json_each(?)
            \\ WHERE json_extract(value,'$.Kind')='assistant' ORDER BY key DESC LIMIT 1),'') WHERE run_id=?
        , &.{ raw, run_id });
    }
}

// Manual assignments have no model turn. Project their own run as the reply.
const manual_replies =
    \\ UNION ALL SELECT t.n,998,0,b.run_id||'/answer',t.id,'assistant',
++ run_result ++
    \\,b.agent,coalesce(r.state,'interrupted'),coalesce(nullif(json_extract(r.summary_json,'$.FinishedAt'),''),t.created_at)
    \\ FROM turns t JOIN bot_dispatches b ON b.message_id=t.id
    \\ LEFT JOIN runs r ON r.id=b.run_id AND r.thread_id=b.thread_id WHERE t.fingerprint LIKE 'manual/%'
;

pub fn history(ar: Allocator, st: *Store, bot: wire.Bot, message_id: Str) ![]const wire.BotMessage {
    // Keep chat history in the same order as messages(), including updates
    // received while the scheduler was persisting routine prompts.
    return query(wire.BotMessage, ar, st,
        \\WITH turns AS (SELECT rowid AS n,id,content,fingerprint,created_at FROM bot_messages
        \\ WHERE bot_id=?1 AND conversation_id=?2 AND role='user' AND id<>?3 ORDER BY rowid DESC LIMIT 40)
        \\SELECT json_object('id',id,'role',role,'content',content,'tool',tool,'status',status) FROM (
        \\ SELECT n,-1 AS step,0 AS sub,id,id AS turn_id,'user' AS role,content,'' AS tool,'' AS status,'' AS created_at FROM turns
        \\ UNION ALL SELECT t.n,m.segment_step,m.rowid,m.id,t.id,CASE m.role WHEN 'steer' THEN 'user' ELSE m.role END,m.content,'','',m.created_at
        \\ FROM turns t JOIN bot_messages m ON m.bot_id=?1 AND m.parent_id=t.id AND m.role IN ('steer','assistant')
    ++ manual_replies ++
        \\ ORDER BY n DESC,step DESC,sub DESC LIMIT 40) ORDER BY n,step,sub
    , &.{ bot.id, bot.conversation_id, message_id });
}

pub fn messages(ar: Allocator, st: *Store, bot: wire.Bot, before: Str, live: ?wire.BotMessage, result: *wire.BotState) !void {
    const recent = try query(wire.BotMessage, ar, st,
        \\WITH page AS (SELECT id,rowid AS n,content,created_at,fingerprint FROM bot_messages
        \\ WHERE bot_id=?1 AND conversation_id=?2 AND (role='user' OR (role='queued' AND id=?4)) AND rowid <
        \\ CASE WHEN ?3='' THEN 9223372036854775807 ELSE (SELECT rowid FROM bot_messages
        \\ WHERE id=?3 AND bot_id=?1 AND conversation_id=?2 AND role='user') END
        \\ ORDER BY rowid DESC LIMIT 51), turns AS (SELECT * FROM page ORDER BY n DESC LIMIT 50)
        \\SELECT json_object('id',e.id,'turn_id',turn_id,'created_at',e.created_at,'role',e.role,'content',e.content,'tool',tool,'status',status,
        \\ 'routine_id',coalesce(src.routine_id,''),'routine_name',coalesce(src.routine_name,''),'scheduled_for',coalesce(src.scheduled_for,0)) FROM (
        \\ SELECT n, -1 AS step, 0 AS sub, id, id AS turn_id, 'user' AS role, content, '' AS tool, '' AS status, created_at FROM turns
        \\ UNION ALL SELECT t.n, s.step-0.5, 0, t.id||'/note/'||s.step, t.id, 'assistant', s.commentary, '', 'completed', ''
        \\ FROM turns t JOIN bot_steps s ON s.message_id=t.id WHERE s.commentary<>''
        \\ UNION ALL SELECT t.n, s.step, 0, t.id||'/'||s.step, t.id, 'tool', s.detail, s.name, s.status, '' FROM turns t JOIN bot_steps s ON s.message_id=t.id
        \\ UNION ALL SELECT t.n, b.step, 0, b.run_id, t.id, 'tool', b.agent, 'dispatch', coalesce(r.state,'interrupted'), '' FROM turns t
        \\ JOIN bot_dispatches b ON b.message_id=t.id LEFT JOIN runs r ON r.id=b.run_id
        \\ WHERE NOT EXISTS(SELECT 1 FROM bot_steps s WHERE s.message_id=t.id AND s.step=b.step)
    ++ manual_replies ++
        \\ UNION ALL SELECT t.n, m.segment_step, m.rowid, m.id, t.id, m.role, m.content, '', '', m.created_at FROM turns t JOIN bot_messages m ON m.bot_id=?1 AND m.parent_id=t.id
        \\ UNION ALL SELECT 0, 0, 0, '', '', 'cursor', '', '', '', '' WHERE (SELECT count(*) FROM page)>50
        \\) e LEFT JOIN bot_messages src ON e.role='user' AND src.id=e.id ORDER BY n, step, sub
    , &.{ bot.id, bot.conversation_id, before, result.active_message });
    result.has_older = recent.len > 0 and std.mem.eql(u8, recent[0].role, "cursor");
    const rows = recent[@intFromBool(result.has_older)..];
    result.messages = if (live) |msg| try std.mem.concat(ar, wire.BotMessage, &.{ rows, &.{msg} }) else rows;
}

pub fn dispatches(ar: Allocator, st: *Store, bot: wire.Bot, message_id: Str) ![]const wire.BotDispatch {
    return query(wire.BotDispatch, ar, st,
        \\SELECT json_object('thread_id',b.thread_id,'project_id',b.project_id,'agent',b.agent,'task',b.task,
        \\ 'run_id',b.run_id,'state',coalesce(r.state,'interrupted'),
        \\ 'result',
    ++ run_result ++
        \\)
        \\FROM bot_dispatches b JOIN bot_messages m ON m.id=b.message_id AND m.bot_id=b.bot_id
        \\LEFT JOIN runs r ON r.id=b.run_id AND r.thread_id=b.thread_id
        \\WHERE b.bot_id=?1 AND m.conversation_id=?2 AND (?3='' OR m.id=?3)
        \\ORDER BY b.rowid DESC LIMIT 50
    , &.{ bot.id, bot.conversation_id, message_id });
}

pub fn previouslySent(ar: Allocator, st: *Store, bot: wire.Bot, client_id: Str, fingerprint: Str) !bool {
    const rows = try query(struct { fingerprint: Str, conversation: Str }, ar, st,
        \\SELECT json_object('fingerprint',fingerprint,'conversation',conversation_id)
        \\FROM bot_messages WHERE bot_id=? AND client_id=?
    , &.{ bot.id, client_id });
    if (rows.len == 0) return false;
    if (!std.mem.eql(u8, rows[0].fingerprint, fingerprint) or !std.mem.eql(u8, rows[0].conversation, bot.conversation_id)) return error.CommandConflict;
    return true;
}

pub fn send(st: *Store, bot: wire.Bot, message_id: Str, client_id: Str, text: Str, fingerprint: Str) !void {
    const role: Str = if (std.mem.startsWith(u8, fingerprint, "send/")) "queued" else "user";
    try exec(st, "INSERT INTO bot_messages(id,bot_id,conversation_id,role,content,client_id,fingerprint,created_at) VALUES(?,?,?,?,?,?,?,strftime('%Y-%m-%dT%H:%M:%SZ','now'))", &.{ message_id, bot.id, bot.conversation_id, role, text, client_id, fingerprint });
}

/// A steer is a child of the running turn. At the same step, rowid orders it
/// between bubbles that were already visible and the next model response.
pub fn steer(ar: Allocator, st: *Store, bot: wire.Bot, parent: Str, step: usize, client_id: Str, text: Str, fingerprint: Str) !void {
    try exec(st,
        \\INSERT INTO bot_messages(id,bot_id,conversation_id,parent_id,role,content,client_id,fingerprint,segment_step,created_at)
        \\VALUES(?,?,?,?,'steer',?,?,?,CAST(? AS INTEGER)-0.5,strftime('%Y-%m-%dT%H:%M:%SZ','now'))
    , &.{ try id(ar), bot.id, bot.conversation_id, parent, text, client_id, fingerprint, try std.fmt.allocPrint(ar, "{d}", .{step}) });
}

pub fn reply(ar: Allocator, st: *Store, bot: wire.Bot, message_id: Str, role: Str, text: Str) !void {
    try appendSegment(ar, st, bot, message_id, 999.0, role, text, true);
}

/// Persists one complete segmented bubble for a Bot turn. Intermediate bubbles carry
/// `fingerprint='segment'` so crash recovery and routine status know whether the turn finished.
pub fn appendSegment(
    ar: Allocator,
    st: *Store,
    bot: wire.Bot,
    message_id: Str,
    step_order: f64,
    role: Str,
    text: Str,
    is_final: bool,
) !void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return;
    const fp: Str = if (is_final) "final" else "segment";
    const step_str = try std.fmt.allocPrint(ar, "{d:.2}", .{step_order});
    try exec(
        st,
        "INSERT INTO bot_messages(id,bot_id,conversation_id,parent_id,role,content,fingerprint,segment_step,created_at) VALUES(?,?,?,?,?,?,?,CAST(? AS REAL),strftime('%Y-%m-%dT%H:%M:%SZ','now'))",
        &.{ try id(ar), bot.id, bot.conversation_id, message_id, role, trimmed, fp, step_str },
    );
}

/// Marks the latest emitted segment of a turn as terminal when all segments were flushed live.
pub fn markTurnFinal(st: *Store, bot_id: Str, message_id: Str) !void {
    try exec(
        st,
        \\UPDATE bot_messages SET fingerprint='final'
        \\WHERE rowid=(SELECT max(rowid) FROM bot_messages WHERE bot_id=? AND parent_id=? AND role='assistant')
    ,
        &.{ bot_id, message_id },
    );
}

pub fn abortSend(st: *Store, message_id: Str) void {
    exec(st, "DELETE FROM bot_messages WHERE id=?1 AND NOT EXISTS(SELECT 1 FROM bot_dispatches WHERE message_id=?1)", &.{message_id}) catch {};
}
