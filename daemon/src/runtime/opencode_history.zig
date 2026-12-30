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

fn computeRevision(db: *c_sqlite.Db, child_id: Str) !u64 {
    var h = std.hash.Wyhash.init(0x0c2e_50ba_6e01);
    // octet_length reads the size from SQLite's record header even for TEXT.
    // A failed read must never produce an apparently valid cache token.
    inline for (.{ "session_message", "session_part" }) |table| {
        const stmt = try query(
            db,
            "SELECT count(*),max(time_updated),sum(octet_length(data)),total(time_updated) FROM " ++ table ++ " WHERE session_id=?1",
            child_id,
        );
        defer _ = c_sqlite.sqlite3_finalize(stmt);
        if (!try step(stmt)) return error.SqliteStepFailed;
        for (0..4) |i| {
            const value = c_sqlite.sqlite3_column_int64(stmt, @intCast(i));
            h.update(std.mem.asBytes(&value));
        }
    }
    return h.final();
}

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

fn projectDb(a: A, db: *c_sqlite.Db, verified: native.Verified) !wire.History {
    const child_id = verified.params.ThreadID;
    var entries: std.ArrayList(wire.Entry) = .empty;
    // Number the keys, not the blobs. Only fetch visible rows and one
    // predecessor. A prompt may have no parts even when later replies do.
    const sql =
        \\WITH ordered AS (
        \\ SELECT m.id, p.ordinal, row_number() OVER (ORDER BY m.seq,m.id,p.ordinal) AS n
        \\ FROM session_message m LEFT JOIN session_part p
        \\ ON p.message_id=m.id AND p.session_id=m.session_id
        \\ WHERE m.session_id=?1
        \\), visible AS MATERIALIZED (
        \\ SELECT * FROM ordered WHERE n<?2 ORDER BY n DESC LIMIT ?3
        \\)
        \\SELECT m.type,coalesce(p.type,'text'),p.call_id,coalesce(p.data,m.data),o.n
        \\FROM visible o JOIN session_message m ON m.id=o.id AND m.session_id=?1
        \\LEFT JOIN session_part p ON p.message_id=o.id AND p.session_id=?1 AND p.ordinal=o.ordinal
        \\ORDER BY o.n DESC
    ;
    const stmt = try query(db, sql, child_id);
    defer _ = c_sqlite.sqlite3_finalize(stmt);
    const want = verified.limit() + 1;
    var before = if (verified.params.Before > 0) verified.params.Before else std.math.maxInt(i64);
    // Malformed or unsupported parts consume a key but no visible row.
    // Advance past them without sorting unbounded payloads in SQLite.
    while (entries.items.len < want) {
        const batch = @max(16, want - entries.items.len);
        if (c_sqlite.sqlite3_bind_int64(stmt, 2, before) != c_sqlite.OK or
            c_sqlite.sqlite3_bind_int64(stmt, 3, @intCast(batch)) != c_sqlite.OK) return error.SqliteBindFailed;
        var keys: usize = 0;
        while (entries.items.len < want and try step(stmt)) {
            keys += 1;
            const msg_type = c_sqlite.columnSlice(stmt, 0);
            const part_type = c_sqlite.columnSlice(stmt, 1);
            const call_id = c_sqlite.columnSlice(stmt, 2);
            const seq = c_sqlite.sqlite3_column_int64(stmt, 4);
            before = seq;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, c_sqlite.columnSlice(stmt, 3), .{ .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            if (parsed != .object) continue;
            const po = parsed.object;

            if (same(part_type, "reasoning")) {
                const txt = std.mem.trim(u8, try extractTextField(a, po, "text"), " \t\r\n");
                if (txt.len == 0) continue;
                try entries.append(a, .{
                    .ThreadID = child_id,
                    .Runtime = "opencode",
                    .ID = try std.fmt.allocPrint(a, "oc-r-{d}", .{seq}),
                    .Seq = seq,
                    .Kind = "reasoning",
                    .Title = "Thinking",
                    .Text = bounded(txt, 16384),
                    .Status = "completed",
                });
            } else if (same(part_type, "text")) {
                const txt = std.mem.trim(u8, try extractTextField(a, po, "text"), " \t\r\n");
                if (txt.len == 0) continue;
                const is_user = same(msg_type, "user");
                try entries.append(a, .{
                    .ThreadID = child_id,
                    .Runtime = "opencode",
                    .ID = try std.fmt.allocPrint(a, "oc-m-{d}", .{seq}),
                    .Seq = seq,
                    .Kind = if (is_user) "input" else "assistant",
                    .Text = bounded(txt, 32768),
                    .Status = "completed",
                });
            } else if (std.mem.startsWith(u8, part_type, "tool")) {
                const tname = blk: {
                    const n1 = field(po, "name");
                    if (n1.len > 0) break :blk n1;
                    break :blk field(po, "tool");
                };
                if (tname.len == 0) continue;
                const state_obj = getObj(po, "state");
                const input_val = (if (state_obj) |so| so.get("input") else null) orelse po.get("input") orelse po.get("args");
                const input_json = if (input_val) |iv| blk: {
                    if (iv == .null) break :blk @as(Str, "");
                    if (iv == .string) break :blk iv.string;
                    break :blk try std.json.Stringify.valueAlloc(a, iv, .{});
                } else "";
                const out_txt = blk: {
                    if (state_obj) |so| {
                        const o1 = try extractTextField(a, so, "output");
                        if (o1.len > 0) break :blk o1;
                        const o2 = field(so, "error");
                        if (o2.len > 0) break :blk o2;
                    }
                    const o3 = try extractTextField(a, po, "content");
                    if (o3.len > 0) break :blk o3;
                    const o4 = try extractTextField(a, po, "output");
                    if (o4.len > 0) break :blk o4;
                    if (getObj(po, "error")) |eo| break :blk field(eo, "message");
                    break :blk @as(Str, "");
                };
                const raw_st = if (state_obj) |so| field(so, "status") else field(po, "status");
                const st: Str = if (same(raw_st, "error") or same(raw_st, "failed"))
                    "failed"
                else if (same(raw_st, "running") or same(raw_st, "pending"))
                    "inProgress"
                else
                    "completed";
                try entries.append(a, .{
                    .ThreadID = child_id,
                    .Runtime = "opencode",
                    .ID = if (call_id.len > 0) try a.dupe(u8, call_id) else try std.fmt.allocPrint(a, "oc-t-{d}", .{seq}),
                    .Seq = seq,
                    .Kind = "tool",
                    .Title = tname,
                    .Text = bounded(input_json, 16384),
                    .OutputHead = bounded(out_txt, 8192),
                    .Status = st,
                });
            }
        }
        if (keys < batch or entries.items.len == want or before <= 1) break;
        if (c_sqlite.sqlite3_reset(stmt) != c_sqlite.OK) return error.SqliteStepFailed;
    }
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
    const verified = native.Verified{ .params = params, .revision = try computeRevision(handle, params.ThreadID) };
    if (verified.cached()) |hit| return hit;
    return projectDb(a, handle, verified);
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

    // One full batch of non-renderable parts must not hide earlier rows.
    try c_sqlite.exec(h,
        \\WITH RECURSIVE ord(k) AS (VALUES(3) UNION ALL SELECT k+1 FROM ord WHERE k<21)
        \\INSERT INTO session_part SELECT 'm2','ses_child',k,'meta',NULL,105,105,'{}' FROM ord;
    );
    const filtered = try historyInDbPath(a, db_path, "ses_parent", .{ .ThreadID = "ses_child", .Limit = 1 });
    try t.expect(filtered.HasOlder);
    try t.expectEqualDeep(rows[3..4], filtered.Entries.?);
}
