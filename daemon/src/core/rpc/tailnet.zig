//! Audited remote surface. Never dispatch an untrusted method as local IPC.
//! Grants are checked by the manager and checked here against every resource.
const std = @import("std");
const shared = @import("shared");
const wire = shared.protocol.Tailnet;
const Daemon = @import("../actor.zig").Daemon;
const Vault = @import("../../tailnet/state.zig");
const sqlite = @import("../../c_libs.zig").sqlite;
const executor = @import("../../runtime/executor.zig");
const workspace = @import("../../workspace/workspace.zig");
const eq = Vault.eq;
const A = std.mem.Allocator;
const Str = []const u8;
const io = std.Io.Threaded.global_single_threaded.io();

pub const Access = struct {
    host: Str,
    peer_id: Str,
    thread_id: Str,
    control: bool,
    approve: bool,

    fn thread(self: Access, id: Str) !Str {
        if (id.len > 240 or std.mem.indexOfScalar(u8, id, 0) != null) return error.InvalidParams;
        if (self.thread_id.len == 0) return id;
        if (id.len == 0) return self.thread_id;
        if (!eq(self.thread_id, id)) return error.Forbidden;
        return id;
    }
};

pub fn mutation(method: Str) bool {
    return eq(method, "thread.create") or eq(method, "run.send") or eq(method, "run.cancel") or eq(method, "run.steer") or eq(method, "approval.decide");
}

pub fn allowed(method: Str) bool {
    return mutation(method) or eq(method, "ping") or eq(method, "events") or eq(method, "sync") or
        eq(method, "snapshot") or eq(method, "history") or eq(method, "command.receipt");
}

fn parse(comptime T: type, a: A, bytes: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, if (eq(bytes, "null")) "{}" else bytes, .{}) catch return error.InvalidParams;
}

fn project(comptime T: type, a: A, bytes: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

fn json(a: A, value: anytype) !Str {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

/// Only runtime permission cards have a remotely reviewable decision.
/// A user question and a desktop foreground prompt must stay on the host.
fn reviewable(item: wire.Approval) bool {
    if (!eq(item.State, "pending") or item.ID.len == 0 or item.RunID.len == 0 or
        item.Summary.len == 0 or item.Digest.len == 0) return false;
    return std.mem.endsWith(u8, item.Method, "/requestApproval") or eq(item.Method, "session/request_permission");
}

fn approvalFor(auth: Access, item: wire.Approval) wire.Approval {
    var out = item;
    out.Reviewable = auth.approve and reviewable(item);
    if (!out.Reviewable) {
        out.Summary = "";
        out.Digest = "";
        out.Detail = "";
    }
    return out;
}

/// The cursor is a *global event sequence*, not an entry sequence. The
/// store already resolves edits to previously seen streaming messages and
/// falls back to a complete tail when the change window is too old.
fn snapshot(d: *Daemon, a: A, auth: Access, p: wire.SyncParams) !Str {
    const id = try auth.thread(p.ThreadID);
    const valid = p.Cursor > 0 and eq(p.CursorThreadID, id) and eq(p.CursorNodeID, auth.host) and eq(p.CursorPeerID, auth.peer_id);
    const cursor = if (valid) p.Cursor else 0;
    if (cursor > 0 and p.WaitMillis > 0 and (try d.store.maxEventSeq()) == cursor) {
        const events = try d.handleCoreLocked("events", "", try json(a, .{ .After = cursor, .WaitMillis = @min(3500, p.WaitMillis) }), false);
        events.deinit(d.allocator);
    }
    const current = try d.store.maxEventSeq();
    if (cursor > 0 and current == cursor) return json(a, wire.Snapshot{
        .NodeID = auth.host,
        .PeerID = auth.peer_id,
        .ThreadID = id,
        .CutoffSeq = current,
        .Unchanged = true,
    });
    const raw = try d.store.buildSnapshotV1JsonAlloc(id, 0, cursor);
    defer d.allocator.free(raw);
    // Everything below uses the immutable snapshot and the copied grant.
    // Large projections and hashing must not hold up a concurrent run.send.
    d.actor_mu.unlock(io);
    defer d.actor_mu.lockUncancelable(io);
    const full = try project(struct {
        CutoffSeq: i64,
        TimelineDelta: bool,
        HasOlder: bool,
        Projects: ?[]const wire.Project = null,
        Threads: ?[]const wire.Conversation = null,
        Timeline: ?[]const wire.Message = null,
        Runs: ?[]const wire.Run = null,
        Approvals: ?[]const wire.Approval = null,
    }, a, raw);
    var threads: std.ArrayList(wire.Conversation) = .empty;
    var projects: std.ArrayList(wire.Project) = .empty;
    var entries: std.ArrayList(wire.Message) = .empty;
    var runs: std.ArrayList(wire.Run) = .empty;
    var approvals: std.ArrayList(wire.Approval) = .empty;
    // The project list needs activity for all authorized rows. Keep inputs,
    // error text and the full run list scoped to the opened conversation.
    var active: std.StringHashMapUnmanaged(usize) = .empty;
    for (full.Runs orelse &.{}, 0..) |run, i| {
        if (auth.thread_id.len != 0 and !eq(auth.thread_id, run.ThreadID)) continue;
        if (!eq(run.State, "running") and !eq(run.State, "dispatching") and !eq(run.State, "cancelling")) continue;
        const slot = try active.getOrPut(a, run.ThreadID);
        if (!slot.found_existing) slot.value_ptr.* = i;
    }
    var project_id: Str = "";
    for (full.Threads orelse &.{}) |thread| {
        if (auth.thread_id.len > 0 and !eq(auth.thread_id, thread.ID)) continue;
        if (eq(thread.ID, id)) project_id = thread.ProjectID;
        var row = thread;
        if (active.get(thread.ID)) |i| {
            const run = full.Runs.?[i];
            row.ActiveRunID = run.ID;
            row.ActiveState = run.State;
            row.ActiveSince = if (run.StartedAt.len > 0) run.StartedAt else run.CreatedAt;
        }
        try threads.append(a, row);
    }
    for (full.Projects orelse &.{}) |item| {
        if (auth.thread_id.len == 0 or eq(project_id, item.ID)) try projects.append(a, item);
    }
    if (id.len != 0) {
        for (full.Timeline orelse &.{}) |item| if (eq(id, item.ThreadID)) try entries.append(a, item);
        for (full.Runs orelse &.{}) |run| if (eq(id, run.ThreadID)) try runs.append(a, run);
        for (full.Approvals orelse &.{}) |approval| if (eq(id, approval.ThreadID)) try approvals.append(a, approvalFor(auth, approval));
    }
    const meta = try json(a, .{
        .node = auth.host,
        .grant = auth.peer_id,
        .thread = id,
        .projects = projects.items,
        .threads = threads.items,
        .runs = runs.items,
        .approvals = approvals.items,
    });
    const state_id = workspace.sha256Hex(meta);
    a.free(meta);
    const base = if (valid and full.TimelineDelta) p.Reuse else null;
    const same = if (base) |b| eq(b.StateID, &state_id) else false;
    var prefix: ?wire.TextPrefix = null;
    if (base) |b| if (b.Tail) |tail| {
        for (entries.items) |*item| {
            if (!tail.matches(item.*)) continue;
            item.Text = item.Text[tail.Bytes..];
            prefix = tail;
            break;
        }
    };
    return json(a, wire.Snapshot{
        .NodeID = auth.host,
        .PeerID = auth.peer_id,
        .ThreadID = id,
        .CutoffSeq = full.CutoffSeq,
        .StateID = &state_id,
        .SameState = same,
        .AppendTo = prefix,
        .Projects = if (same) &.{} else projects.items,
        .Threads = if (same) &.{} else threads.items,
        .Runs = if (same) &.{} else runs.items,
        .Approvals = if (same) &.{} else approvals.items,
        .Timeline = entries.items,
        .TimelineDelta = full.TimelineDelta,
        .HasOlder = full.HasOlder,
    });
}

fn history(d: *Daemon, a: A, auth: Access, params: Str) !Str {
    const p = try parse(wire.HistoryParams, a, params);
    const thread = try auth.thread(p.ThreadID);
    if (thread.len == 0 or p.Before < 0) return error.InvalidParams;
    const page = try d.store.compactHistory(thread, if (p.Before == 0) std.math.maxInt(i64) else p.Before, 0, std.math.clamp(p.Limit, 1, 240), true);
    defer d.allocator.free(page.entries_json);
    d.actor_mu.unlock(io);
    defer d.actor_mu.lockUncancelable(io);
    const items = try project([]const wire.Message, a, page.entries_json);
    for (items) |item| if (!eq(item.ThreadID, thread)) return error.WrongThread;
    return json(a, wire.History{
        .NodeID = auth.host,
        .PeerID = auth.peer_id,
        .ThreadID = thread,
        .Entries = items,
        .HasOlder = page.has_older,
        .HasNewer = page.has_newer,
    });
}

fn eventPage(d: *Daemon, a: A, auth: Access, params: Str) !Str {
    const p = try parse(shared.protocol.EventsParams, a, params);
    if (p.After < 0) return error.InvalidParams;
    const res = try d.handleCoreLocked("events", "", try json(a, .{ .After = p.After, .WaitMillis = std.math.clamp(p.WaitMillis, 0, 3500) }), false);
    defer res.deinit(d.allocator);
    const Event = struct { seq: i64, event_id: Str, kind: Str, thread_id: Str, run_id: Str, timestamp: Str };
    const events = try project([]const Event, a, res.body);
    var selected: std.ArrayList(Event) = .empty;
    var after = p.After;
    for (events) |event| {
        after = event.seq;
        if (auth.thread_id.len == 0 or eq(auth.thread_id, event.thread_id)) try selected.append(a, event);
    }
    return json(a, .{ .NodeID = auth.host, .PeerID = auth.peer_id, .After = after, .Events = selected.items });
}

fn prepare(d: *Daemon, sql: Str, values: []const Str) !*sqlite.Stmt {
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(d.store.db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    errdefer _ = sqlite.sqlite3_finalize(stmt.?);
    for (values, 1..) |value, i| try sqlite.bindText(stmt.?, @intCast(i), value);
    return stmt.?;
}

fn table(d: *Daemon) !void {
    // Separate from the short-lived general IPC receipt cache. Keep a
    // tombstone even if a conversation is deleted or a daemon restarts.
    try sqlite.exec(d.store.db,
        \\CREATE TABLE IF NOT EXISTS tailnet_receipts(
        \\ peer_id TEXT NOT NULL, command_id TEXT NOT NULL, fingerprint TEXT NOT NULL,
        \\ result TEXT NOT NULL, PRIMARY KEY(peer_id,command_id)
        \\) WITHOUT ROWID
    );
}

fn lookup(d: *Daemon, a: A, peer: Str, id: Str, fp: ?Str) !?Str {
    const st = try prepare(d, "SELECT fingerprint,result FROM tailnet_receipts WHERE peer_id=? AND command_id=?", &.{ peer, id });
    defer _ = sqlite.sqlite3_finalize(st);
    switch (sqlite.sqlite3_step(st)) {
        sqlite.ROW => {
            if (fp) |want| if (!eq(want, sqlite.columnSlice(st, 0))) return error.CommandConflict;
            return try a.dupe(u8, sqlite.columnSlice(st, 1));
        },
        sqlite.DONE => return null,
        else => return error.SqliteStepFailed,
    }
}

fn save(d: *Daemon, peer: Str, id: Str, fp: Str, result: Str) !void {
    const st = try prepare(d,
        \\INSERT INTO tailnet_receipts(peer_id,command_id,fingerprint,result) VALUES(?,?,?,?)
        \\ON CONFLICT(peer_id,command_id) DO UPDATE SET result=excluded.result
        \\WHERE fingerprint=excluded.fingerprint
    , &.{ peer, id, fp, result });
    defer _ = sqlite.sqlite3_finalize(st);
    if (sqlite.sqlite3_step(st) != sqlite.DONE) return error.SqliteStepFailed;
}

fn requireRun(d: *Daemon, a: A, thread: Str, run_id: Str) !void {
    if (run_id.len == 0 or run_id.len > 240) return error.InvalidParams;
    const raw = (try d.store.getRunJsonAlloc(run_id)) orelse return error.NotFound;
    defer d.allocator.free(raw);
    const run = try project(wire.Run, a, raw);
    if (!eq(run.ThreadID, thread)) return error.Forbidden;
}

fn submit(d: *Daemon, a: A, auth: Access, receipt: wire.Receipt, p: wire.RunParams, fp: Str) !Str {
    if (d.draining.load(.acquire)) return error.DaemonRestarting;
    if (d.isBotRunLocked(p.ThreadID)) return error.Forbidden;
    const raw = (try d.store.getThreadJsonAlloc(p.ThreadID)) orelse return error.NotFound;
    defer d.allocator.free(raw);
    var thread = try project(std.json.Value, a, raw);
    if (thread != .object) return error.InvalidState;
    const now = try executor.formatIsoNowAlloc(a);
    // A send from another device must not erase the host's unsent draft.
    try thread.object.put(a, "LastActiveAt", .{ .string = now });
    const run_id = try Vault.randomHex(a, io, 12);
    var accepted = receipt;
    accepted.state = "accepted";
    accepted.run_id = run_id;
    const result = try json(a, accepted);
    {
        try sqlite.exec(d.store.db, "BEGIN IMMEDIATE");
        errdefer sqlite.exec(d.store.db, "ROLLBACK") catch {};
        try d.store.updateThreadJson(p.ThreadID, try json(a, thread));
        const q = try d.queueRunLocked(p.ThreadID, thread.object, run_id, p.Text, &.{}, now, .{});
        defer d.allocator.free(q.raw);
        try save(d, auth.peer_id, receipt.command_id, fp, result);
        try sqlite.exec(d.store.db, "COMMIT");
        d.event_cv.broadcast(io);
        d.broadcastDelta(q.seq, .{ .threads = true, .runs = true }, p.ThreadID, .run_upsert, q.raw);
    }
    d.drainThreadQueueLocked(p.ThreadID);
    return result;
}

fn createThread(d: *Daemon, a: A, auth: Access, id: Str, params: Str) !Str {
    if (!auth.control or auth.thread_id.len != 0) return error.Forbidden;
    if (d.draining.load(.acquire)) return error.DaemonRestarting;
    const p = try parse(wire.CreateParams, a, params);
    if (p.ProjectID.len == 0 or p.ProjectID.len > 240 or std.mem.indexOfScalar(u8, p.ProjectID, 0) != null or
        !eq(p.ProjectID, std.mem.trim(u8, p.ProjectID, " \r\n\t"))) return error.InvalidParams;
    if (std.mem.trim(u8, p.Text, " \t\r\n").len == 0) return error.InvalidParams;
    if (p.Text.len > 256 << 10) return error.TextTooLarge;
    const body = try json(a, p);
    const fp = workspace.sha256Hex(try std.mem.concat(a, u8, &.{ "thread.create\x00", body }));
    try table(d);
    if (try lookup(d, a, auth.peer_id, id, &fp)) |saved| return saved;
    const raw = (try d.store.getProjectJsonAlloc(p.ProjectID)) orelse return error.NotFound;
    defer d.allocator.free(raw);
    const target = try project(wire.Project, a, raw);
    if (target.Archived or !eq(target.ID, p.ProjectID)) return error.Forbidden;

    // The ordinary thread creator defers publishing to its transaction owner.
    // Persist the new ID and command receipt together, even across a lost reply.
    try sqlite.exec(d.store.db, "BEGIN IMMEDIATE");
    errdefer sqlite.exec(d.store.db, "ROLLBACK") catch {};
    const created = try d.handleCoreLocked("thread.create", "", try json(a, .{ .ProjectID = p.ProjectID }), false);
    defer created.deinit(d.allocator);
    const thread = try project(wire.Conversation, a, created.body);
    const seq = try d.store.maxEventSeq();
    const run_id = try Vault.randomHex(a, io, 12);
    const obj = try project(std.json.Value, a, created.body);
    const q = try d.queueRunLocked(thread.ID, obj.object, run_id, p.Text, &.{}, try executor.formatIsoNowAlloc(a), .{});
    defer d.allocator.free(q.raw);
    const result = try json(a, wire.Receipt{ .command_id = id, .method = "thread.create", .thread_id = thread.ID, .run_id = run_id, .state = "accepted" });
    try save(d, auth.peer_id, id, &fp, result);
    try sqlite.exec(d.store.db, "COMMIT");
    d.event_cv.broadcast(io);
    d.broadcastDelta(seq, .{ .threads = true }, thread.ID, .thread_upsert, created.body);
    d.broadcastDelta(q.seq, .{ .threads = true, .runs = true }, thread.ID, .run_upsert, q.raw);
    d.drainThreadQueueLocked(thread.ID);
    return result;
}

fn apply(d: *Daemon, a: A, auth: Access, method: Str, id: Str, params: Str) !Str {
    if (!Vault.deviceId(id) or id.len > 128) return error.CommandIdRequired;
    if (eq(method, "thread.create")) return createThread(d, a, auth, id, params);
    const decision = eq(method, "approval.decide");
    if (if (decision) !auth.approve else !auth.control) return error.Forbidden;
    const action = if (decision) try parse(wire.Decision, a, params) else null;
    const p = if (action) |x| wire.RunParams{ .ThreadID = x.ThreadID } else try parse(wire.RunParams, a, params);
    if (p.ThreadID.len == 0) return error.InvalidParams;
    _ = try auth.thread(p.ThreadID);
    const normalized = if (action) |x| try json(a, x) else try json(a, p);
    const fp = workspace.sha256Hex(try std.mem.concat(a, u8, &.{ method, "\x00", normalized }));
    try table(d);
    if (try lookup(d, a, auth.peer_id, id, &fp)) |saved| return saved;
    if (p.Text.len > 256 << 10) return error.TextTooLarge;
    var receipt = wire.Receipt{ .command_id = id, .method = method, .state = "unknown", .thread_id = p.ThreadID, .run_id = p.RunID };
    if (eq(method, "run.send")) {
        if (p.RunID.len != 0 or std.mem.trim(u8, p.Text, " \r\n\t").len == 0) return error.InvalidParams;
        return submit(d, a, auth, receipt, p, &fp);
    }
    const body = if (action) |approval| blk: {
        if (!eq(approval.Decision, "allow_once") and !eq(approval.Decision, "deny")) return error.InvalidDecision;
        const pending = try project([]const wire.Approval, a, try d.store.cachedApprovals());
        for (pending) |item| {
            if (!eq(item.ID, approval.ID) or !eq(item.ThreadID, p.ThreadID)) continue;
            if (!reviewable(item)) return error.Forbidden;
            if (!eq(item.Digest, approval.Digest)) return error.Conflict;
            receipt.run_id = item.RunID;
            break;
        } else return error.NotFound;
        break :blk try json(a, .{ .ID = approval.ID, .Decision = approval.Decision });
    } else blk: {
        try requireRun(d, a, p.ThreadID, p.RunID);
        if (eq(method, "run.steer")) {
            if (std.mem.trim(u8, p.Text, " \r\n\t").len == 0) return error.InvalidParams;
            break :blk normalized;
        }
        if (!eq(method, "run.cancel") or p.Text.len != 0) return error.InvalidParams;
        break :blk try json(a, .{ .RunID = p.RunID });
    };
    // Runtime actions cannot be committed in a database transaction. Reserve
    // the ID before delivery so a crash cannot cause duplicate side effects.
    try save(d, auth.peer_id, id, &fp, try json(a, receipt));
    if (d.handleCoreLocked(method, "", body, false)) |res| {
        res.deinit(d.allocator);
        receipt.state = "applied";
    } else |err| {
        receipt.detail = @errorName(err);
        if (err == error.NotFound or err == error.InvalidParams or err == error.Conflict or err == error.Forbidden) receipt.state = "rejected";
    }
    const result = try json(a, receipt);
    try save(d, auth.peer_id, id, &fp, result);
    return result;
}

/// Invoked on a bounded worker pool. Reads may long-poll and must not hold
/// the grant lock. Mutations hold it until the durable receipt is recorded.
pub fn dispatch(d: *Daemon, a: A, auth: Access, method: Str, id: Str, params: Str) anyerror!Str {
    if (!allowed(method)) return error.Forbidden;
    if (d.stopping.load(.acquire)) return error.DaemonStopping;
    if (eq(method, "ping")) return json(a, .{ .NodeID = auth.host, .PeerID = auth.peer_id, .Version = d.version });
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    if (d.stopping.load(.acquire)) return error.DaemonStopping;
    if (eq(method, "events")) return eventPage(d, a, auth, params);
    if (eq(method, "history")) return history(d, a, auth, params);
    if (eq(method, "sync") or eq(method, "snapshot")) {
        var p = try parse(wire.SyncParams, a, params);
        if (eq(method, "snapshot")) p.Cursor = 0;
        return snapshot(d, a, auth, p);
    }
    if (eq(method, "command.receipt")) {
        const p = try parse(wire.ReceiptParams, a, params);
        if (!Vault.deviceId(p.CommandID)) return error.InvalidParams;
        try table(d);
        return (try lookup(d, a, auth.peer_id, p.CommandID, null)) orelse try json(a, wire.Receipt{ .command_id = p.CommandID });
    }
    return apply(d, a, auth, method, id, params);
}
