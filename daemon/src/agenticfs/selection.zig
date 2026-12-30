//! Select the source before merging. Manual conflict decisions create a
//! separate immutable candidate. They never edit the live target or index.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const tree = afs.tree;
const Db = afs.Db;
const Str = []const u8;
const Names = std.StringHashMapUnmanaged(void);
const Entry = tree.Entry;

fn names(db: Db, paths: []const Str) !Names {
    if (paths.len == 0 or paths.len > 4096) return error.InvalidMergeScope;
    var set: Names = .empty;
    for (paths) |path| {
        try fs.validate(path);
        try tree.authorize(db, path);
        if ((try set.getOrPut(db.a, path)).found_existing) return error.InvalidMergeScope;
    }
    return set;
}

pub const Move = struct { from: Str, to: Str };

/// Only an explicit rename carries edits across paths. A delete plus a
/// coincidentally identical addition does not establish provenance.
pub fn track(db: Db, w: afs.Workspace, changes: []const tree.Change) ![]const Move {
    var moves: std.ArrayList(Move) = .empty;
    for (w.moves) |move| {
        var valid = true;
        for (changes) |change| {
            if (fs.eq(move.from, change.path) or tree.under(move.from, change.path) or
                (change.action == .delete and (fs.eq(move.to, change.path) or tree.under(move.to, change.path)))) valid = false;
        }
        if (valid) try moves.append(db.a, move);
    }
    for (changes) |change| {
        if (change.action != .rename) continue;
        const e = (try tree.lookup(db, w.root, change.path)) orelse return error.FileNotFound;
        if (e.mode == .directory) {
            for (try tree.list(db, e.id)) |leaf| {
                const from = try std.mem.concat(db.a, u8, &.{ change.path, "/", leaf.path });
                const to = try std.mem.concat(db.a, u8, &.{ change.to, "/", leaf.path });
                try moveOne(db, &moves, from, to);
            }
        } else try moveOne(db, &moves, change.path, change.to);
    }
    return moves.items;
}

fn moveOne(db: Db, moves: *std.ArrayList(Move), from: Str, to: Str) !void {
    var i: usize = 0;
    while (i < moves.items.len) {
        const m = &moves.items[i];
        if (fs.eq(m.from, to)) {
            _ = moves.swapRemove(i);
            continue;
        }
        if (fs.eq(m.to, from)) m.to = to;
        i += 1;
    }
    try moves.append(db.a, .{ .from = from, .to = to });
}

/// Project onto the last accepted source, touching only selected ancestors.
pub fn project(db: Db, common: Str, actual: Str, paths: ?[]const Str) !Str {
    _ = try names(db, paths orelse return actual);
    var reader = tree.Reader{ .db = db };
    const ops = try db.a.alloc(tree.Replacement, paths.?.len);
    for (paths.?, ops) |path, *op| {
        const old = try reader.get(common, path);
        const new = try reader.get(actual, path);
        if (Entry.matches(old, new)) return error.UnchangedMergePath;
        op.* = .{ .path = path, .value = new };
    }
    return tree.overlay(db, common, ops);
}

pub fn check(db: Db, paths: ?[]const Str, patches: []const afs.journal.Patch, conflicts: []const Str) !void {
    const selected = try names(db, paths orelse return);
    // Rename detection can route a change onto a different target path.
    for (patches) |patch| if (!selected.contains(patch.path)) return error.MergeExceedsScope;
    for (conflicts) |path| if (!selected.contains(path)) return error.MergeExceedsScope;
}

pub const Resolution = struct {
    path: Str,
    take: enum { source, target, base, delete, text },
    content: ?Str = null,
    mode: ?enum { file, executable } = null,
};

pub fn resolve(db: Db, base: afs.git.Base, c: afs.merge.Candidate, answers: []const Resolution) !Str {
    if (c.clean or c.applied or c.conflicts.len == 0 or answers.len != c.conflicts.len) return error.IncompleteConflictResolution;
    var unresolved = try names(db, c.conflicts);
    const original = try tree.list(db, c.merged_root);
    var resolved: std.ArrayList(Entry) = .empty;
    for (original) |e| if (!unresolved.contains(e.path)) try resolved.append(db.a, e);
    for (answers) |answer| {
        if (!unresolved.remove(answer.path)) return error.InvalidConflictResolution;
        if (answer.take != .text and (answer.content != null or answer.mode != null)) return error.InvalidConflictResolution;
        switch (answer.take) {
            .delete => {},
            .text => {
                const bytes = answer.content orelse return error.InvalidConflictResolution;
                if (bytes.len > 4 << 20 or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidConflictResolution;
                const previous = tree.find(original, answer.path);
                const mode: tree.Mode = if (answer.mode) |m|
                    if (m == .executable) .executable else .file
                else if (previous) |v| v.mode else .file;
                if (mode == .link or mode == .directory) return error.InvalidConflictResolution;
                try resolved.append(db.a, try tree.store(db, base, answer.path, mode, bytes));
            },
            .base, .source, .target => {
                const root = switch (answer.take) {
                    .base => c.common_root,
                    .source => c.sourceRoot(),
                    .target => c.target.root,
                    else => unreachable,
                };
                const entry = try tree.lookup(db, root, answer.path) orelse return error.MissingConflictVersion;
                if (entry.mode == .directory) return error.InvalidConflictResolution;
                try resolved.append(db.a, entry);
            },
        }
    }
    return tree.save(db, resolved.items);
}

const Version = struct {
    mode: tree.Mode,
    digest: Str,
    size: usize,
    binary: bool,
    content: ?Str,
};

const Review = struct {
    candidate_id: Str,
    path: Str,
    conflict: bool,
    base: ?Version,
    source: ?Version,
    target: ?Version,
    merged: ?Version,
};

fn version(p: afs.Project, base: afs.git.Base, root: Str, path: Str) !?Version {
    const file = try tree.lookup(p.db, root, path) orelse return null;
    if (file.mode == .directory) return error.IsDir;
    var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work.deinit();
    const bytes = try file.read(p.db.withAllocator(work.allocator()), base);
    const binary = std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes);
    return .{ .mode = file.mode, .digest = try fs.digest(p.a, bytes), .size = bytes.len, .binary = binary, .content = if (binary or bytes.len > 1 << 20) null else try p.a.dupe(u8, bytes) };
}

/// Return only a versioned path from the named preview. No request here
/// reads arbitrary paths from the live target, and no check is certified.
pub fn inspect(p: afs.Project, b: afs.Binding, id: Str, path: Str) !Review {
    try p.checkBinding(b);
    const c = try afs.merge.get(p, id);
    if (!fs.eq(c.source.id, b.workspace_id)) return error.StaleWorkspaceBinding;
    try fs.validate(path);
    try tree.authorize(p.db, path);
    const conflict = includes(c.conflicts, path);
    if (!conflict and !includes(c.changes, path)) return error.NotInCandidate;
    const base = try p.baseOf(try p.get(c.source.id));
    return .{
        .candidate_id = id,
        .path = path,
        .conflict = conflict,
        .base = try version(p, base, c.common_root, path),
        .source = try version(p, base, c.sourceRoot(), path),
        .target = try version(p, base, c.target.root, path),
        .merged = try version(p, base, c.merged_root, path),
    };
}

fn includes(paths: []const Str, path: Str) bool {
    for (paths) |name| if (fs.eq(name, path)) return true;
    return false;
}
