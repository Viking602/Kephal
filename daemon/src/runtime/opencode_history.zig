//! Read a native OpenCode 2 child session's messages, reasoning, and tool calls
//! directly from `<data_dir>/runtime-profiles/opencode/data/opencode/opencode.db`
//! in read-only SQLite mode. Verifies parent session ownership via `session_v2.parent_id`
//! or `job.child_session_id` before serving any rows.
const std = @import("std");
const shared = @import("shared");
const c_sqlite = @import("../c_libs.zig").sqlite;
const wire = shared.protocol;
const A = std.mem.Allocator;
const Str = []const u8;
const field = shared.fields.string;

const native = @import("native_history.zig");
const bounded = native.bounded;

fn same(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

fn query(db: *c_sqlite.Db, sql: [:0]const u8, child_id: Str) !*c_sqlite.Stmt {
    var stmt: ?*c_sqlite.Stmt = null;
    if (c_sqlite.sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != c_sqlite.OK) return error.SqlitePrepareFailed;
    errdefer _ = c_sqlite.sqlite3_finalize(stmt.?);
    try c_sqlite.bindText(stmt.?, 1, child_id);
    return stmt.?;
}

fn step(stmt: *c_sqlite.Stmt) !bool {
    return switch (c_sqlite.sqlite3_step(stmt)) {
        c_sqlite.ROW => true,
        c_sqlite.DONE => false,
        else => error.SqliteStepFailed,
    };
}

fn verifyOwnership(db: *c_sqlite.Db, parent: Str, child_id: Str) !bool {
    // A recorded parent takes precedence over a stale job association.
    if (query(db, "SELECT parent_id FROM session_v2 WHERE id=?1", child_id)) |stmt| {
        defer _ = c_sqlite.sqlite3_finalize(stmt);
        if (try step(stmt)) {
            const id = c_sqlite.columnSlice(stmt, 0);
            if (id.len != 0) return same(id, parent);
        }
    } else |err| if (err != error.SqlitePrepareFailed) return err;
    const stmt = query(db, "SELECT 1 FROM job WHERE child_session_id=?1 AND session_id=?2 LIMIT 1", child_id) catch |err| switch (err) {
        error.SqlitePrepareFailed => return false,
        else => return err,
    };
    defer _ = c_sqlite.sqlite3_finalize(stmt);
    try c_sqlite.bindText(stmt, 2, parent);
    return step(stmt);
}

// Sort only small keys, once. SQLite can step past an arbitrary number of
// unsupported records without materializing their blobs or reranking the
// session. Both statements belong to the same verified read transaction.
const Cursor = struct {
    keys: *c_sqlite.Stmt,
    payload: *c_sqlite.Stmt,
    revision: std.hash.Wyhash = std.hash.Wyhash.init(0x0c2e_50ba_6e01),

    const Row = struct { seq: i64, role: Str, kind: Str, call: Str, data: Str };

    fn init(db: *c_sqlite.Db, params: wire.HistoryParams) !Cursor {
        const keys = try query(db,
            \\WITH ordered AS (
            \\ SELECT m.id, p.ordinal, m.type AS role, coalesce(p.type,'text') AS kind, p.call_id,
            \\        row_number() OVER (ORDER BY m.seq,m.id,p.ordinal) AS n
            \\ FROM session_message m LEFT JOIN session_part p
            \\ ON p.message_id=m.id AND p.session_id=m.session_id
            \\ WHERE m.session_id=?1
            \\)
            \\SELECT id,ordinal,role,kind,call_id,n FROM ordered
            \\WHERE n<?2 AND (kind IN ('text','reasoning') OR substr(kind,1,4)='tool')
            \\ORDER BY n DESC
        , params.ThreadID);
        errdefer _ = c_sqlite.sqlite3_finalize(keys);
        const before = if (params.Before > 0) params.Before else std.math.maxInt(i64);
        if (c_sqlite.sqlite3_bind_int64(keys, 2, before) != c_sqlite.OK) return error.SqliteBindFailed;
        const payload = try query(db,
            \\SELECT coalesce(
            \\ (SELECT data FROM session_part WHERE session_id=?1 AND message_id=?2 AND ordinal=?3),
            \\ (SELECT data FROM session_message WHERE session_id=?1 AND id=?2))
        , params.ThreadID);
        var cursor = Cursor{ .keys = keys, .payload = payload };
        cursor.revision.update(std.mem.asBytes(&before));
        cursor.revision.update(std.mem.asBytes(&params.Limit));
        cursor.revision.update(params.ThreadID);
        return cursor;
    }

    fn deinit(self: Cursor) void {
        _ = c_sqlite.sqlite3_finalize(self.payload);
        _ = c_sqlite.sqlite3_finalize(self.keys);
    }

    /// Borrowed until the next step. Millisecond timestamps and byte lengths
    /// cannot distinguish equal-sized edits made in a single provider tick.
    fn next(self: *Cursor) !?Row {
        if (!try step(self.keys)) return null;
        if (c_sqlite.sqlite3_reset(self.payload) != c_sqlite.OK) return error.SqliteStepFailed;
        try c_sqlite.bindText(self.payload, 2, c_sqlite.columnSlice(self.keys, 0));
        const rc = if (c_sqlite.sqlite3_column_type(self.keys, 1) == c_sqlite.TYPE_NULL)
            c_sqlite.sqlite3_bind_null(self.payload, 3)
        else
            c_sqlite.sqlite3_bind_int64(self.payload, 3, c_sqlite.sqlite3_column_int64(self.keys, 1));
        if (rc != c_sqlite.OK) return error.SqliteBindFailed;
        if (!try step(self.payload)) return error.SqliteStepFailed;
        const row = Row{
            .role = c_sqlite.columnSlice(self.keys, 2),
            .kind = c_sqlite.columnSlice(self.keys, 3),
            .call = c_sqlite.columnSlice(self.keys, 4),
            .seq = c_sqlite.sqlite3_column_int64(self.keys, 5),
            .data = c_sqlite.columnSlice(self.payload, 0),
        };
        self.revision.update(std.mem.asBytes(&row.seq));
        for ([_]Str{ row.role, row.kind, row.call, row.data }) |value| {
            self.revision.update(std.mem.asBytes(&value.len));
            self.revision.update(value);
        }
        return row;
    }
};

fn getObj(m: std.json.ObjectMap, k: Str) ?std.json.ObjectMap {
    const v = m.get(k) orelse return null;
    return if (v == .object) v.object else null;
}

fn extractTextField(a: A, obj: std.json.ObjectMap, key: Str) !Str {
    const v = obj.get(key) orelse return "";
    return switch (v) {
        .string => |s| s,
        .array => |arr| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items) |it| {
                const txt = switch (it) {
                    .string => |s| s,
                    .object => |o| field(o, "text"),
                    else => "",
                };
                if (txt.len == 0) continue;
                if (out.items.len > 0) try out.append(a, '\n');
                try out.appendSlice(a, txt);
            }
            break :blk out.items;
        },
        else => "",
    };
}

fn projectRow(a: A, scratch: A, child: Str, row: Cursor.Row) !?wire.Entry {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, row.data, .{ .allocate = .alloc_if_needed }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (parsed != .object) return null;
    const po = parsed.object;
    var entry: wire.Entry = .{ .ThreadID = child, .Runtime = "opencode", .Seq = row.seq, .Status = "completed" };
    if (same(row.kind, "reasoning") or same(row.kind, "text")) {
        const text = std.mem.trim(u8, try extractTextField(scratch, po, "text"), " \t\r\n");
        if (text.len == 0) return null;
        const thought = same(row.kind, "reasoning");
        entry.ID = try std.fmt.allocPrint(a, "oc-{s}-{d}", .{ if (thought) "r" else "m", row.seq });
        entry.Kind = if (thought) "reasoning" else if (same(row.role, "user")) "input" else "assistant";
        if (thought) entry.Title = "Thinking";
        entry.Text = try a.dupe(u8, bounded(text, if (thought) 16384 else 32768));
        return entry;
    }
    if (!std.mem.startsWith(u8, row.kind, "tool")) return null;
    const name = if (field(po, "name").len > 0) field(po, "name") else field(po, "tool");
    if (name.len == 0) return null;
    const state = getObj(po, "state");
    const input = (if (state) |s| s.get("input") else null) orelse po.get("input") orelse po.get("args") orelse .null;
    const args: Str = switch (input) {
        .null => "",
        .string => |s| s,
        else => try std.json.Stringify.valueAlloc(scratch, input, .{}),
    };
    const output = blk: {
        if (state) |s| {
            const text = try extractTextField(scratch, s, "output");
            if (text.len > 0) break :blk text;
            const err = field(s, "error");
            if (err.len > 0) break :blk err;
        }
        for ([_]Str{ "content", "output" }) |key| {
            const text = try extractTextField(scratch, po, key);
            if (text.len > 0) break :blk text;
        }
        break :blk if (getObj(po, "error")) |e| field(e, "message") else @as(Str, "");
    };
    const status = field(state orelse po, "status");
    if (same(status, "error") or same(status, "failed")) {
        entry.Status = "failed";
    } else if (same(status, "running") or same(status, "pending")) {
        entry.Status = "inProgress";
    }
    entry.ID = if (row.call.len > 0) try a.dupe(u8, row.call) else try std.fmt.allocPrint(a, "oc-t-{d}", .{row.seq});
    entry.Kind = "tool";
    entry.Title = try a.dupe(u8, name);
    entry.Text = try a.dupe(u8, bounded(args, 16384));
    entry.OutputHead = try a.dupe(u8, bounded(output, 8192));
    return entry;
}

fn projectDb(a: A, db: *c_sqlite.Db, params: wire.HistoryParams) !wire.History {
    var cursor = try Cursor.init(db, params);
    defer cursor.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var verified = native.Verified{ .params = params, .revision = 0 };
    var entries: std.ArrayList(wire.Entry) = .empty;
    const want = verified.limit() + 1;
    while (entries.items.len < want) {
        const row = try cursor.next() orelse break;
        defer _ = scratch.reset(.retain_capacity);
        const entry = try projectRow(a, scratch.allocator(), params.ThreadID, row) orelse continue;
        try entries.append(a, entry);
    }
    verified.revision = cursor.revision.final();
    if (verified.cached()) |hit| return hit;
    std.mem.reverse(wire.Entry, entries.items);
    return verified.page(a, entries.items, false);
}

fn historyInDbPath(a: A, db_path: Str, parent: Str, params: wire.HistoryParams) !wire.History {
    if (db_path.len == 0 or !native.validPair(parent, params.ThreadID)) return .{};
    const path_z = try a.dupeSentinel(u8, db_path, 0);
    var db: ?*c_sqlite.Db = null;
    if (c_sqlite.sqlite3_open_v2(path_z.ptr, &db, c_sqlite.OPEN_READONLY | c_sqlite.OPEN_NOMUTEX | c_sqlite.OPEN_NOFOLLOW, null) != c_sqlite.OK) {
        if (db) |d| _ = c_sqlite.sqlite3_close_v2(d);
        return .{};
    }
    const handle = db orelse return .{};
    defer _ = c_sqlite.sqlite3_close_v2(handle);
    _ = c_sqlite.sqlite3_busy_timeout(handle, 500);

    try c_sqlite.exec(handle, "BEGIN");
    defer c_sqlite.exec(handle, "ROLLBACK") catch {};
    if (!try verifyOwnership(handle, parent, params.ThreadID)) return .{};
    return projectDb(a, handle, params);
}

pub fn history(a: A, io: std.Io, data_dir: Str, parent: Str, params: wire.HistoryParams) !wire.History {
    if (data_dir.len == 0 or same(data_dir, ":memory:")) return .{};
    const db_path = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "opencode", "data", "opencode", "opencode.db" });
    _ = std.Io.Dir.cwd().statFile(io, db_path, .{}) catch return .{};
    return historyInDbPath(a, db_path, parent, params);
}

test "OpenCode 2 child history verifies session_v2.parent_id and projects messages and parts" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const db_path = try std.fs.path.join(a, &.{ dir, "opencode.db" });
    const db_z = try a.dupeSentinel(u8, db_path, 0);
    var db: ?*c_sqlite.Db = null;
    try t.expectEqual(c_sqlite.OK, c_sqlite.sqlite3_open_v2(db_z.ptr, &db, c_sqlite.OPEN_READWRITE | c_sqlite.OPEN_CREATE, null));
    const h = db.?;
    try c_sqlite.exec(h,
        \\CREATE TABLE session_v2 (id text PRIMARY KEY, parent_id text);
        \\CREATE TABLE job (notification_id text PRIMARY KEY, id text, session_id text, child_session_id text);
        \\CREATE TABLE session_message (id text PRIMARY KEY, session_id text, type text, seq integer, time_created integer, time_updated integer, data text);
        \\CREATE TABLE session_part (message_id text, session_id text, ordinal integer, type text, call_id text, time_created integer, time_updated integer, data text);
        \\INSERT INTO session_v2 VALUES ('ses_parent', NULL), ('ses_child', 'ses_parent');
        \\INSERT INTO session_message VALUES ('m1', 'ses_child', 'user', 1, 100, 100, '{}');
        \\INSERT INTO session_message VALUES ('m2', 'ses_child', 'assistant', 2, 101, 105, '{}');
        \\INSERT INTO session_part VALUES ('m1', 'ses_child', 0, 'text', NULL, 100, 100, '{"text":"Audit router"}');
        \\INSERT INTO session_part VALUES ('m2', 'ses_child', 0, 'reasoning', NULL, 101, 101, '{"text":"Reading router.zig"}');
        \\INSERT INTO session_part VALUES ('m2', 'ses_child', 1, 'tool', 'call_1', 102, 103, '{"name":"read","state":{"status":"completed","input":{"path":"router.zig"},"output":"pub fn route() {}"}}');
        \\INSERT INTO session_part VALUES ('m2', 'ses_child', 2, 'text', NULL, 104, 105, '{"text":"Router is healthy."}');
    );
    defer _ = c_sqlite.sqlite3_close_v2(h);

    const denied = try historyInDbPath(a, db_path, "ses_wrong", .{ .ThreadID = "ses_child" });
    try t.expect(denied.Entries == null and denied.NativeBytes == null);

    const page = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child" });
    const rows = page.Entries orelse return error.MissingOpenCodeHistory;
    try t.expectEqual(@as(usize, 4), rows.len);
    try t.expectEqualStrings("input", rows[0].Kind);
    try t.expectEqualStrings("Audit router", rows[0].Text);
    try t.expectEqualStrings("reasoning", rows[1].Kind);
    try t.expectEqualStrings("tool", rows[2].Kind);
    try t.expectEqualStrings("read", rows[2].Title);
    try t.expectEqualStrings("pub fn route() {}", rows[2].OutputHead);
    try t.expectEqualStrings("assistant", rows[3].Kind);
    try t.expectEqualStrings("Router is healthy.", rows[3].Text);
    try t.expect(page.NativeBytes != null);

    const same_rev = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child", .NativeKnownBytes = page.NativeBytes });
    try t.expect(same_rev.Entries == null and same_rev.NativeBytes == page.NativeBytes);

    // Equal timestamps and equal byte counts still represent different output.
    try c_sqlite.exec(h, "UPDATE session_part SET data=replace(data,'healthy','offline') WHERE message_id='m2' AND ordinal=2");
    const changed = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child", .NativeKnownBytes = page.NativeBytes });
    try t.expect(changed.NativeBytes != page.NativeBytes);
    try t.expectEqualStrings("Router is offline.", changed.Entries.?[3].Text);
    try c_sqlite.exec(h, "UPDATE session_part SET data=replace(data,'offline','healthy') WHERE message_id='m2' AND ordinal=2");

    const older = try historyInDbPath(a, db_path, "ses_parent", .{
        .ThreadID = "ses_child",
        .Before = rows[3].Seq,
        .Limit = 2,
        .NativeKnownBytes = page.NativeBytes,
    });
    try t.expect(older.HasOlder);
    try t.expectEqualDeep(rows[1..3], older.Entries.?);
    try c_sqlite.exec(h,
        \\UPDATE session_message SET data='{"text":"Earlier prompt"}', time_updated=110 WHERE id='m1';
        \\DELETE FROM session_part WHERE message_id='m1';
    );
    const updated = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child", .NativeKnownBytes = page.NativeBytes });
    try t.expect(updated.NativeBytes != page.NativeBytes);
    try t.expectEqualStrings("Earlier prompt", updated.Entries.?[0].Text);
    try c_sqlite.exec(h,
        \\INSERT INTO job VALUES ('n','j','ses_parent','ses_child');
        \\UPDATE session_v2 SET parent_id='ses_other' WHERE id='ses_child';
    );
    const moved = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child", .NativeKnownBytes = updated.NativeBytes });
    try t.expect(moved.Entries == null and moved.NativeBytes == null);
    try c_sqlite.exec(h, "UPDATE session_v2 SET parent_id=NULL WHERE id='ses_child'");
    const legacy = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child" });
    try t.expectEqualDeep(updated, legacy);

    // Neither unsupported payloads nor malformed text can hide earlier rows.
    try c_sqlite.exec(h,
        \\CREATE INDEX by_part ON session_part(session_id,message_id,ordinal);
        \\WITH RECURSIVE ord(k) AS (VALUES(3) UNION ALL SELECT k+1 FROM ord WHERE k<2048)
        \\INSERT INTO session_part SELECT 'm2','ses_child',k,CASE WHEN k%64=0 THEN 'text' ELSE 'meta' END,NULL,105,105,'{' FROM ord;
    );
    const filtered = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child", .Limit = 1 });
    try t.expect(filtered.HasOlder);
    try t.expectEqualDeep(rows[3..4], filtered.Entries.?);
}
