//! The local sender's journal is independent of the host's receipt table.
//! The manager holds its grant lock around changes. Each database operation
//! briefly takes the actor lock, never across a network operation.
const std = @import("std");
const wire = @import("shared").protocol.Tailnet;
const Daemon = @import("../core/actor.zig").Daemon;
const sqlite = @import("../c_libs.zig").sqlite;
const Vault = @import("state.zig");
const sha256Hex = @import("../workspace/workspace.zig").sha256Hex;
const eq = Vault.eq;
const Box = @This();
const A = std.mem.Allocator;
const Str = []const u8;
const io = std.Io.Threaded.global_single_threaded.io();
const Delivery = wire.Delivery;
const State = Delivery.State;
pub const lifetime_ms = 30 * std.time.ms_per_min;
const retention_ms = 7 * std.time.ms_per_day;
const max_count = 128;
const max_total = 4 << 20;
const columns = "peer,thread,command,state,created,expires,due,attempts,uncertain,message,run,detail,binding,failures,seq";
const active = "('queued','confirming','sending','checking')";
const Record = struct {
    item: Delivery,
    binding: Str,
    failures: u32,
    seq: i64,
};
pub const Work = struct {
    record: Record,
    check: bool,
};

daemon: *Daemon,
ready: bool = false,
waiting: bool = true,
prune_at: i64 = 0,

fn prepare(b: *Box, sql: Str, params: anytype) !*sqlite.Stmt {
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(b.daemon.store.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    errdefer _ = sqlite.sqlite3_finalize(stmt.?);
    inline for (params, 1..) |value, i| {
        switch (@typeInfo(@TypeOf(value))) {
            .int, .comptime_int => if (sqlite.sqlite3_bind_int64(stmt.?, i, @intCast(value)) != sqlite.OK) return error.SqliteBindFailed,
            .@"enum" => try sqlite.bindText(stmt.?, i, @tagName(value)),
            else => try sqlite.bindText(stmt.?, i, value),
        }
    }
    return stmt.?;
}

fn execute(b: *Box, sql: Str, params: anytype) !void {
    const st = try b.prepare(sql, params);
    defer _ = sqlite.sqlite3_finalize(st);
    if (sqlite.sqlite3_step(st) != sqlite.DONE) return error.SqliteStepFailed;
}

fn step(st: *sqlite.Stmt) !bool {
    return switch (sqlite.sqlite3_step(st)) {
        sqlite.ROW => true,
        sqlite.DONE => false,
        else => error.SqliteStepFailed,
    };
}

fn initLocked(b: *Box) !void {
    if (b.ready) return;
    try sqlite.exec(b.daemon.store.db,
        \\CREATE TABLE IF NOT EXISTS tailnet_outbox(
        \\ seq INTEGER PRIMARY KEY, peer TEXT NOT NULL, thread TEXT NOT NULL, command TEXT NOT NULL,
        \\ binding TEXT NOT NULL, mode TEXT NOT NULL, fingerprint TEXT NOT NULL,
        \\ state TEXT NOT NULL, created INTEGER NOT NULL, expires INTEGER NOT NULL, due INTEGER NOT NULL,
        \\ attempts INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0,
        \\ uncertain INTEGER NOT NULL DEFAULT 0, message TEXT NOT NULL, run TEXT NOT NULL DEFAULT '',
        \\ detail TEXT NOT NULL DEFAULT '', visible INTEGER NOT NULL DEFAULT 1,
        \\ UNIQUE(peer,command)
        \\);
        \\CREATE INDEX IF NOT EXISTS tailnet_outbox_order ON tailnet_outbox(peer,thread,seq);
        \\CREATE INDEX IF NOT EXISTS tailnet_outbox_due ON tailnet_outbox(state,due);
        \\UPDATE tailnet_outbox SET state='confirming', uncertain=1, due=0
        \\ WHERE state IN ('sending','checking');
    );
    b.ready = true;
}

fn enter(b: *Box) !void {
    b.daemon.actor_mu.lockUncancelable(io);
    errdefer b.leave();
    try b.initLocked();
}

fn leave(b: *Box) void {
    b.daemon.actor_mu.unlock(io);
}

fn expire(b: *Box, now: i64) !void {
    if (now >= b.prune_at) {
        try b.execute("DELETE FROM tailnet_outbox WHERE created<? AND state NOT IN " ++ active, .{now -| retention_ms});
        b.prune_at = now +| std.time.ms_per_hour;
    }
    try b.execute(
        \\UPDATE tailnet_outbox SET state=CASE WHEN uncertain THEN 'unknown' ELSE 'expired' END,
        \\ due=0, detail='DeliveryExpired' WHERE state IN ('queued','confirming') AND expires<=?
    , .{now});
}

fn identity(a: A, data: Vault.Data, g: Vault.Grant) !Str {
    return std.fmt.allocPrint(a, "{s}/{s}/{s}/{s}/{s}/{s}", .{
        data.node_id, @tagName(g.peer.mode), g.local_id, g.peer.device_id, g.peer.node_id, g.peer.peer_id,
    });
}

fn grant(data: Vault.Data, peer: Str, thread: Str) !Vault.Grant {
    const g = data.byId(peer) orelse return error.Unpaired;
    if (!g.peer.outgoing or g.peer.pending or !g.peer.control) return error.Forbidden;
    if (thread.len == 0 or thread.len > 240 or std.mem.indexOfScalar(u8, thread, 0) != null) return error.InvalidParams;
    if (g.peer.thread_id.len != 0 and !eq(thread, g.peer.thread_id)) return error.Forbidden;
    return g;
}

pub fn allowed(a: A, data: Vault.Data, job: Work) !Vault.Grant {
    const item = job.record.item;
    const g = try grant(data, item.peer_id, item.thread_id);
    if (!eq(try identity(a, data, g), job.record.binding)) return error.WrongTarget;
    return g;
}

fn text(st: *sqlite.Stmt, a: A, i: c_int) !Str {
    return a.dupe(u8, sqlite.columnSlice(st, i));
}

fn decode(st: *sqlite.Stmt, a: A) !Record {
    const num = sqlite.sqlite3_column_int64;
    return .{
        .item = .{
            .peer_id = try text(st, a, 0),
            .thread_id = try text(st, a, 1),
            .command_id = try text(st, a, 2),
            .state = std.meta.stringToEnum(State, sqlite.columnSlice(st, 3)) orelse return error.InvalidState,
            .created_ms = num(st, 4),
            .expires_ms = num(st, 5),
            .retry_at_ms = num(st, 6),
            .attempts = std.math.cast(u32, num(st, 7)) orelse return error.InvalidState,
            .uncertain = num(st, 8) != 0,
            .text = try text(st, a, 9),
            .run_id = try text(st, a, 10),
            .detail = try text(st, a, 11),
        },
        .binding = try text(st, a, 12),
        .failures = std.math.cast(u32, num(st, 13)) orelse return error.InvalidState,
        .seq = num(st, 14),
    };
}

pub fn enqueue(b: *Box, a: A, data: Vault.Data, p: wire.EnqueueParams, now: i64) !Delivery {
    const g = try grant(data, p.peer_id, p.thread_id);
    if (!data.mode(g.peer.mode).enabled) return error.Offline;
    if (p.text.len > 256 << 10) return error.TextTooLarge;
    if (std.mem.trim(u8, p.text, " \n\r\t").len == 0) return error.InvalidParams;
    if (!Vault.deviceId(p.command_id) or p.command_id.len > 128) return error.CommandIdRequired;
    const binding = try identity(a, data, g);
    const fp = sha256Hex(p.text);
    try b.enter();
    defer b.leave();
    try b.expire(now);
    {
        const st = try b.prepare("SELECT " ++ columns ++ ",fingerprint FROM tailnet_outbox WHERE peer=? AND command=?", .{ p.peer_id, p.command_id });
        defer _ = sqlite.sqlite3_finalize(st);
        if (try step(st)) {
            const row = try decode(st, a);
            if (!eq(row.binding, binding) or !eq(row.item.thread_id, p.thread_id) or !eq(&fp, sqlite.columnSlice(st, 15))) return error.CommandConflict;
            return row.item;
        }
    }
    {
        const st = try b.prepare("SELECT count(*),coalesce(sum(length(CAST(message AS BLOB))),0) FROM tailnet_outbox WHERE message<>''", .{});
        defer _ = sqlite.sqlite3_finalize(st);
        if (!try step(st)) return error.SqliteStepFailed;
        if (sqlite.sqlite3_column_int64(st, 0) >= max_count or sqlite.sqlite3_column_int64(st, 1) > max_total - p.text.len) return error.OutboxFull;
    }
    const expires = now + lifetime_ms;
    try b.execute(
        \\INSERT INTO tailnet_outbox(peer,thread,command,binding,mode,fingerprint,state,created,expires,due,message)
        \\ VALUES(?,?,?,?,?,?,'queued',?,?,?,?)
    , .{ p.peer_id, p.thread_id, p.command_id, binding, g.peer.mode, &fp, now, expires, now, p.text });
    return .{ .peer_id = p.peer_id, .thread_id = p.thread_id, .command_id = p.command_id, .state = .queued, .text = p.text, .created_ms = now, .expires_ms = expires, .retry_at_ms = now };
}

/// Select the head of each thread and reserve at most one worker per peer.
/// A slow peer with multiple conversations cannot occupy both workers.
pub fn take(b: *Box, a: A, data: Vault.Data, now: i64, wake: *?i64) !?Work {
    try b.enter();
    defer b.leave();
    try b.expire(now);
    const row = blk: {
        const st = try b.prepare("SELECT " ++ columns ++ " FROM tailnet_outbox AS q WHERE state IN ('queued','confirming')" ++
            " AND ((mode='system' AND ?) OR (mode='embedded' AND ?) OR (mode='lan' AND ?))" ++
            " AND NOT EXISTS (SELECT 1 FROM tailnet_outbox busy WHERE busy.peer=q.peer AND busy.state IN ('sending','checking'))" ++
            " AND NOT EXISTS (SELECT 1 FROM tailnet_outbox h WHERE h.peer=q.peer AND h.thread=q.thread AND h.seq<q.seq AND h.state IN " ++ active ++ ")" ++
            " ORDER BY due,seq LIMIT 1", .{ @intFromBool(data.system.enabled), @intFromBool(data.embedded.enabled), @intFromBool(data.lan.enabled) });
        defer _ = sqlite.sqlite3_finalize(st);
        if (!try step(st)) return null;
        const due = sqlite.sqlite3_column_int64(st, 6);
        if (due > now) {
            wake.* = @min(due, sqlite.sqlite3_column_int64(st, 5));
            return null;
        }
        break :blk try decode(st, a);
    };
    const check = row.item.state == .confirming;
    try b.execute("UPDATE tailnet_outbox SET state=?,due=0,attempts=attempts+? WHERE seq=?", .{
        @as(State, if (check) .checking else .sending), @intFromBool(!check), row.seq,
    });
    return .{ .record = row, .check = check };
}

pub fn delayMs(id: Str, failures: u32) i64 {
    const base: u64 = @min(@as(u64, 500) << @intCast(@min(failures, 6)), 30_000);
    return @intCast(base + std.hash.Wyhash.hash(failures, id) % (base / 4));
}

pub const Result = union(enum) {
    accepted: Str,
    retry: Str,
    verify: Str,
    rejected: Str,
    unknown: Str,
};

/// The seq and binding prevent a completion arriving after revocation from
/// updating a different grant or a subsequently created row.
pub fn finish(b: *Box, job: Work, result: Result, now: i64) !void {
    const rec = job.record;
    const r = rec.item;
    var state: State = switch (result) {
        .accepted => .accepted,
        .retry => .queued,
        .verify => .confirming,
        .rejected => .failed,
        .unknown => .unknown,
    };
    const uncertain = state == .confirming or state == .unknown or (state == .queued and r.uncertain);
    if ((state == .queued or state == .confirming) and now >= r.expires_ms) state = if (uncertain) .unknown else .expired;
    // An acknowledgement lost immediately after reconnecting should not
    // inherit a long offline backoff. Resume the short interval on a change
    // between sending and checking, then back off within the new phase.
    const failures = if ((state == .confirming) != job.check) 0 else rec.failures;
    const due = if (state == .confirming or state == .queued)
        @min(r.expires_ms, now + delayMs(r.command_id, failures))
    else
        0;
    const detail = switch (result) {
        .accepted => "",
        inline else => |value| value,
    };
    try b.enter();
    defer b.leave();
    try b.execute(
        \\UPDATE tailnet_outbox SET state=?,due=?,failures=?,uncertain=?,run=?,detail=?,
        \\ message=CASE WHEN ? THEN '' ELSE message END WHERE seq=? AND binding=? AND command=? AND state IN ('checking','sending')
    , .{ state, due, failures +| 1, @intFromBool(uncertain), if (result == .accepted) result.accepted else "", detail, @intFromBool(result == .accepted), rec.seq, rec.binding, r.command_id });
    if (due != 0) b.waiting = true;
}

pub fn list(b: *Box, a: A, data: Vault.Data, p: wire.OutboxParams, now: i64) !wire.Outbox {
    const g = try grant(data, p.peer_id, p.thread_id);
    const binding = try identity(a, data, g);
    if (p.action != .list and p.command_id.len == 0) return error.CommandIdRequired;
    try b.enter();
    defer b.leave();
    try b.expire(now);
    if (p.action != .list) {
        const condition = " WHERE binding=? AND thread=? AND command=?";
        const args = .{ binding, p.thread_id, p.command_id };
        switch (p.action) {
            .retry => try b.execute("UPDATE tailnet_outbox SET due=0,failures=0" ++ condition ++ " AND state IN ('queued','confirming')", args),
            .cancel => try b.execute("UPDATE tailnet_outbox SET state='canceled',message='',detail='',due=0,visible=0" ++ condition ++ " AND state='queued' AND uncertain=0", args),
            .dismiss => try b.execute("UPDATE tailnet_outbox SET visible=0,message=''" ++ condition ++ " AND state NOT IN " ++ active, args),
            .list => unreachable,
        }
        if (sqlite.sqlite3_changes(b.daemon.store.db) == 0) return error.DeliveryChanged;
    }
    const filter = if (p.action == .list) p.command_id else "";
    const st = try b.prepare("SELECT " ++ columns ++ " FROM tailnet_outbox WHERE binding=? AND thread=? " ++
        "AND ((?<>'' AND command=?) OR (?='' AND visible=1 AND (message<>'' OR seq=(SELECT MAX(seq) FROM tailnet_outbox WHERE binding=? AND thread=? AND state='accepted')))) ORDER BY seq", .{ binding, p.thread_id, filter, filter, filter, binding, p.thread_id });
    defer _ = sqlite.sqlite3_finalize(st);
    var items: std.ArrayList(Delivery) = .empty;
    while (try step(st)) {
        const rec = try decode(st, a);
        try items.append(a, rec.item);
    }
    return .{ .peer_id = p.peer_id, .thread_id = p.thread_id, .items = items.items };
}

pub fn purge(b: *Box, peer: Str) !void {
    try b.enter();
    defer b.leave();
    try b.execute("DELETE FROM tailnet_outbox WHERE peer=?", .{peer});
}

pub fn purgeEmbedded(b: *Box) !void {
    try b.enter();
    defer b.leave();
    try b.execute("DELETE FROM tailnet_outbox WHERE mode='embedded'", .{});
}

/// Waking a previously disabled network checks ambiguous attempts before
/// sending. The local clock cannot move a delivery past its expiration.
pub fn wakeMode(b: *Box, kind: wire.Mode) !void {
    try b.enter();
    defer b.leave();
    try b.execute("UPDATE tailnet_outbox SET due=0,failures=0 WHERE mode=? AND state IN ('queued','confirming')", .{kind});
}

/// A successful read is evidence the same peer can be reached again. Wake
/// only this grant's waiting rows, never change the verification phase.
pub fn reachable(b: *Box, peer: Str, now: i64) !bool {
    if (!b.waiting) return false;
    try b.enter();
    defer b.leave();
    try b.execute(
        \\UPDATE tailnet_outbox SET due=0,failures=0 WHERE peer=? AND due>? AND expires>?
        \\ AND state IN ('queued','confirming') AND detail IN ('Offline','NotConnected','PeerUnavailable','UnknownPeer','AddressUnavailable','DeliveryUnknown','NodeExpired')
    , .{ peer, now, now });
    const changed = sqlite.sqlite3_changes(b.daemon.store.db) != 0;
    const st = try b.prepare("SELECT 1 FROM tailnet_outbox WHERE due>? AND state IN ('queued','confirming') LIMIT 1", .{now});
    defer _ = sqlite.sqlite3_finalize(st);
    b.waiting = try step(st);
    return changed;
}
