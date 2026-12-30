//! Three-way integration over changed leaves. The target may be a projection
//! of only the paths in the source delta, or a complete immutable snapshot.
const std = @import("std");
const afs = @import("mod.zig");
const tree = afs.tree;
const Entry = tree.Entry;
const eq = afs.fs.eq;
const Str = []const u8;
const Patch = afs.journal.Patch;
const Decision = union(enum) { take: ?Entry, conflict };
pub const Result = struct { root: Str, conflicts: []const Str, clean: bool };

fn decide(db: afs.Db, base: afs.git.Base, path: Str, old: ?Entry, src: ?Entry, dst: ?Entry) !Decision {
    if (Entry.matches(old, src) or Entry.matches(src, dst)) return .{ .take = dst };
    if (Entry.matches(old, dst)) return .{ .take = src };
    const b = old orelse return .conflict;
    const s = src orelse return .conflict;
    const t = dst orelse return .conflict;
    for ([_]Entry{ b, s, t }) |e| if (e.mode != .file and e.mode != .executable) return .conflict;
    const mode = if (s.mode != b.mode) s.mode else t.mode;
    if (eq(b.id, s.id) or eq(b.id, t.id) or eq(s.id, t.id)) {
        var e = if (eq(b.id, s.id)) t else s;
        e.mode = mode;
        return .{ .take = e };
    }
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = db.withAllocator(scratch.allocator());
    const text = @import("text_merge.zig");
    const before = try b.read(tmp, base);
    if (before.len > text.limit) return .conflict;
    const left = try s.read(tmp, base);
    if (left.len > text.limit) return .conflict;
    const right = try t.read(tmp, base);
    const bytes = try text.merge(tmp.a, before, left, right) orelse return .conflict;
    return .{ .take = try tree.store(db, base, path, mode, bytes) };
}

pub fn movesFor(db: afs.Db, w: afs.Workspace, common: Str, delta: []const Patch) ![]const afs.selection.Move {
    if (w.moves.len == 0) return &.{};
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    for (delta) |change| try touched.put(db.a, change.path, {});
    var moves: std.ArrayList(afs.selection.Move) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var reader = tree.Reader{ .db = db };
    for (w.moves) |move| {
        const left = touched.contains(move.from);
        const right = touched.contains(move.to);
        if (!left and !right) continue;
        if (try reader.get(common, move.from) == null or try reader.get(w.root, move.from) != null or
            try reader.get(w.root, move.to) == null) continue;
        if (try reader.get(common, move.to) != null) return error.AgenticPathCollision;
        if (!left or !right) return error.MergeExceedsScope;
        for ([_]Str{ move.from, move.to }) |path| {
            if ((try seen.getOrPut(db.a, path)).found_existing) return error.AmbiguousRename;
        }
        try moves.append(db.a, move);
    }
    return moves.items;
}

pub fn combine(p: afs.Project, base: afs.git.Base, delta: []const Patch, target: Str, moves: []const afs.selection.Move, scoped: bool) !Result {
    var reader = tree.Reader{ .db = p.db };
    var conflicts: std.ArrayList(Str) = .empty;
    var updates: std.ArrayList(tree.Replacement) = .empty;
    var moved: std.StringHashMapUnmanaged(Patch) = .empty;
    if (moves.len != 0) for (delta) |change| {
        try moved.put(p.a, change.path, change);
    };
    for (moves) |move| {
        const old = moved.get(move.from).?.before orelse return error.AmbiguousRename;
        const src = moved.get(move.to).?.after orelse return error.AmbiguousRename;
        const dst = try reader.get(target, move.from);
        const occupied = try reader.get(target, move.to);
        _ = moved.remove(move.from);
        _ = moved.remove(move.to);
        if (dst == null and Entry.matches(occupied, src)) continue;
        const decision: Decision = if (dst == null or occupied != null or src.mode == .link or dst.?.mode == .link)
            .conflict
        else
            try decide(p.db, base, move.to, old, src, dst);
        switch (decision) {
            .conflict => try conflicts.appendSlice(p.a, &.{ move.from, move.to }),
            .take => |value| {
                try updates.append(p.a, .{ .path = move.from, .value = null });
                try updates.append(p.a, .{ .path = move.to, .value = value.?.renamed(move.to) });
            },
        }
    }
    for (delta) |change| {
        if (moves.len != 0 and !moved.contains(change.path)) continue;
        const dst = try reader.get(target, change.path);
        if (dst != null and dst.?.mode == .directory) return error.AgenticPathCollision;
        // A missing selected target may have moved outside the selected set.
        if (scoped and dst == null and change.before != null and change.after != null) return error.MergeExceedsScope;
        switch (try decide(p.db, base, change.path, change.before, change.after, dst)) {
            .conflict => try conflicts.append(p.a, change.path),
            .take => |value| if (!Entry.matches(value, dst)) try updates.append(p.a, .{ .path = change.path, .value = value }),
        }
    }
    return .{ .root = try tree.overlay(p.db, target, updates.items), .conflicts = conflicts.items, .clean = conflicts.items.len == 0 };
}
