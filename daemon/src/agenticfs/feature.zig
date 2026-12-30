//! The only authority for new agenticFS allocations in this Kephal data root.
//! When both locks are needed, acquire a project before this short-lived
//! control lock. Never wait for Git, a runtime, or another project under it.
const std = @import("std");
const Db = @import("db.zig");
const fs = @import("path.zig");
const A = std.mem.Allocator;
const Str = []const u8;

pub const State = @import("shared").protocol.AgenticFSControl;

fn directory(a: A, data: Str) !Str {
    const root = try fs.prospective(a, data);
    const dir = try std.fs.path.join(a, &.{ root, "agenticfs", "control" });
    if (!fs.eq(dir, try fs.prospective(a, dir))) return error.InvalidProjectRoot;
    return dir;
}

/// Reading defaults must not initialize storage in a fresh installation.
pub fn read(a: A, data: Str) !State {
    const dir = try directory(a, data);
    if (!try fs.exists(try fs.join(a, dir, "agenticfs.sqlite"))) return .{};
    const db = try Db.open(a, dir);
    defer db.close();
    return current(db);
}

pub fn open(a: A, data: Str) !Db {
    return Db.open(a, try directory(a, data));
}

pub fn current(db: Db) !State {
    return try db.get(State, "meta", "control") orelse .{};
}

/// Successful retries report today's state. In particular, a delayed replay
/// of "enable" cannot undo a later "disable" or publish a stale UI value.
pub fn set(db: Db, enabled: bool, expected: ?u64, request_id: Str, caller: Str) !State {
    if (request_id.len == 0 or request_id.len > 192) return error.InvalidOperationId;
    const sig = try fs.signature(db.a, .{ enabled, expected, caller });
    const state = try current(db);
    if (try db.get(Str, "request", request_id)) |saved| {
        if (!fs.eq(sig, saved)) return error.OperationIdReused;
        return state;
    }
    if (expected) |revision| if (state.revision != revision) return error.AgenticPolicyChanged;
    var next = state;
    if (state.enabled != enabled) {
        next.enabled = enabled;
        next.revision = try std.math.add(u64, state.revision, 1);
    }
    try db.begin();
    errdefer db.rollback();
    try db.put("meta", "control", next);
    try db.put("request", request_id, sig);
    try db.commit();
    return next;
}

/// Hold until the project's creation transaction commits. Even an off/on
/// cycle while capturing a large tree invalidates the original decision.
pub fn guard(a: A, data: Str, revision: u64) !Db {
    const db = try open(a, data);
    errdefer db.close();
    const state = try current(db);
    if (!state.enabled or state.revision != revision) return error.AgenticPolicyChanged;
    return db;
}
