//! A quick local preview is a projection. Only paths in the selected source
//! delta are observed. Never certify this tree as a complete build input.
const std = @import("std");
const afs = @import("mod.zig");
const tree = afs.tree;
const git = afs.git;
const fs = afs.fs;
const eq = fs.eq;
const Str = []const u8;

pub fn project(p: afs.Project, base: git.Base, delta: []const afs.journal.Patch, known: []const Str) !afs.merge.View {
    const a = p.a;
    const db = p.db;
    const from_git = base.source.git_dir.len > 0;
    const id = if (base.source.commit.len > 0) try git.identify(a, p.source) else try afs.native.selectedIdentity(a, p.source);
    if (!base.source.sameCheckout(id)) return error.TargetCheckoutChanged;
    if (from_git and try fs.exists(try fs.join(a, id.git_dir, "index.lock"))) return error.WorkspaceBusy;
    const index = try afs.files.indexDigest(a, id);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (known) |name| try names.put(a, name, {});
    const advanced = from_git and !eq(id.commit, base.source.commit);
    if (advanced) {
        const head = try git.raw(a, id.path, &.{ "ls-tree", "-rz", "--name-only", "--full-tree", id.tree });
        var paths = std.mem.tokenizeScalar(u8, head, 0);
        while (paths.next()) |path| try names.put(a, path, {});
    }
    var read_index = false;
    var reader = tree.Reader{ .db = db };
    var updates: std.ArrayList(tree.Replacement) = .empty;
    for (delta) |patch| {
        const path = patch.path;
        try tree.authorize(db, path);
        const original = try reader.get(base.root, path);
        if (original != null and original.?.mode == .directory) return error.AgenticPathCollision;
        if ((advanced or original == null) and !names.contains(path)) {
            if (id.commit.len > 0 and !read_index) {
                const list = try git.raw(a, id.path, &.{ "ls-files", "-z", "--cached" });
                var paths = std.mem.tokenizeScalar(u8, list, 0);
                while (paths.next()) |name| try names.put(a, name, {});
                read_index = true;
            }
            if (!names.contains(path)) {
                // Never read a foreign untracked file into the object store.
                if (try exists(id.path, path)) return error.UntrackedPathCollision;
                if (from_git and patch.after != null and
                    (try git.run(a, id.path, &.{ "check-ignore", "--quiet", "--", path })).exit_code != 1)
                    return error.IgnoredPath;
                if (original != null) try updates.append(a, .{ .path = path, .value = null });
                continue;
            }
        }
        const value = try afs.files.capturedEntry(db, base, id.path, path, original, original);
        if (!tree.Entry.matches(original, value)) try updates.append(a, .{ .path = path, .value = value });
    }
    const root = try tree.overlay(db, base.root, updates.items);
    return .{ .id = "", .root = root, .index = base.root, .revision = 0, .epoch = 0, .disk = .{
        .identity = id,
        .root = root,
        .index_root = base.root,
        .index_digest = index,
    } };
}

fn exists(root: Str, path: Str) !bool {
    var dir = fs.parent(root, path, false) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(fs.io());
    _ = dir.statFile(fs.io(), std.fs.path.basename(path), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}
