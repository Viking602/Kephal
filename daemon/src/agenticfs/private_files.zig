//! A host may explicitly identify ordinary, untracked text files that belong
//! to just one workspace. Retain their original inodes by renaming within the
//! same volume. Never put their bytes in a Git object, snapshot, or receipt.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const io = fs.io;
const eq = fs.eq;
const Project = afs.Project;
const Str = []const u8;
const Dir = std.Io.Dir;
const Vault = struct { name: Str, inode: u64 };

pub const Entry = struct {
    path: Str,
    slot: Str,
    inode: u64,
    digest: Str,
    bits: u16,
};

pub fn contains(entries: []const Entry, path: Str) bool {
    for (entries) |entry| if (eq(entry.path, path)) return true;
    return false;
}

fn checkName(path: Str) !void {
    try fs.validate(path);
    const name = std.fs.path.basename(path);
    for ([_]Str{ ".db", ".db3", ".sqlite", ".sqlite3", ".mdb", ".ldb", ".wal", "-shm", "-wal", "-journal" }) |suffix|
        if (std.ascii.endsWithIgnoreCase(name, suffix)) return error.UnsupportedPrivateFile;
}

fn inspect(p: Project, root: Str, name: Str, path: Str, slot: Str) !?Entry {
    var parent = try fs.parent(root, name, .read);
    defer parent.close(io());
    const st = parent.statFile(io(), std.fs.path.basename(name), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (st.kind != .file or st.nlink != 1 or st.size > 4 << 20) return error.UnsupportedPrivateFile;
    const allocator = std.heap.page_allocator;
    const file = try afs.files.read(allocator, root, name) orelse return error.ConcurrentWorkspaceChange;
    defer {
        std.crypto.secureZero(u8, @constCast(file.bytes));
        allocator.free(file.bytes);
    }
    if (file.mode != .file or file.stat.inode != st.inode or !std.unicode.utf8ValidateSlice(file.bytes) or
        std.mem.indexOfScalar(u8, file.bytes, 0) != null or std.mem.startsWith(u8, file.bytes, "SQLite format 3"))
        return error.UnsupportedPrivateFile;
    const bits = try afs.files.metadata(p.db, root, name, file) orelse return error.UnsupportedPrivateFile;
    // Only the private manifest holds the fingerprint. A per-file random
    // slot also prevents correlating equal values by comparing manifests.
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(slot);
    h.update(file.bytes);
    return .{ .path = path, .slot = slot, .inode = @intCast(st.inode), .bits = bits, .digest = try p.a.dupe(u8, &std.fmt.bytesToHex(h.finalResult(), .lower)) };
}

pub fn capture(p: Project, root: Str, w: afs.Workspace, selected: []const Str) ![]const Entry {
    if (selected.len == 0) return &.{};
    if (fs.windows or selected.len > 128) return error.UnsupportedPrivateFile;
    const entries = try p.a.alloc(Entry, selected.len);
    for (selected, entries, 0..) |path, *out, i| {
        try checkName(path);
        if (try afs.tree.lookup(p.db, w.root, path) != null or try afs.tree.lookup(p.db, w.index_root, path) != null)
            return error.PrivateSourceCollision;
        // A shell could have staged or committed this path since the last
        // snapshot. Reject it before checkpointing would read the bytes.
        if (w.format != .native_v2 and ((try afs.git.raw(p.a, root, &.{ "--literal-pathspecs", "ls-files", "--cached", "-z", "--", path })).len != 0 or
            (try afs.git.raw(p.a, root, &.{ "--literal-pathspecs", "ls-tree", "-z", "HEAD", "--", path })).len != 0))
            return error.PrivateSourceCollision;
        out.* = try inspect(p, root, path, path, try fs.newId(p.a)) orelse return error.FileNotFound;
        for (entries[0..i]) |old| if (old.inode == out.inode) return error.PrivateSourceCollision;
    }
    return entries;
}

/// A suspended edit or child merge may not claim a private path (or one
/// of its parent components) while that file is temporarily out of view.
pub fn checkTree(p: Project, entries: []const Entry, root: Str) !void {
    if (entries.len == 0) return;
    for (try afs.tree.list(p.db, root)) |file| {
        for (entries) |entry| {
            const len = @min(entry.path.len, file.path.len);
            if (!std.ascii.eqlIgnoreCase(file.path[0..len], entry.path[0..len])) continue;
            if (entry.path.len == file.path.len or (entry.path.len > len and entry.path[len] == '/') or
                (file.path.len > len and file.path[len] == '/')) return error.PrivateSourceCollision;
        }
    }
}

pub fn prepare(p: Project, owner: Str) !void {
    if (try p.db.has("private_dir", owner)) {
        _ = try location(p, owner);
        return;
    }
    var root = try Dir.cwd().openDir(io(), p.db.root, .{ .follow_symlinks = false, .iterate = true });
    defer root.close(io());
    const name = try std.fmt.allocPrint(p.a, "private-{s}", .{try fs.newId(p.a)});
    try root.createDir(io(), name, fs.private_dir);
    try afs.files.syncDir(root);
    const vault = Vault{ .name = name, .inode = try fs.inode(try fs.join(p.a, p.db.root, name)) };
    try p.db.put("private_dir", owner, vault);
}

pub fn location(p: Project, owner: Str) !Str {
    const vault = try p.db.get(Vault, "private_dir", owner) orelse return error.MissingRecoveryManifest;
    if (vault.name.len != 40 or !std.mem.startsWith(u8, vault.name, "private-") or
        std.mem.indexOfNone(u8, vault.name[8..], "0123456789abcdef") != null) return error.InvalidProjectRoot;
    const path = try fs.join(p.a, p.db.root, vault.name);
    if (try fs.inode(path) != vault.inode) return error.WorkspaceIdentityChanged;
    return path;
}

const Direction = enum { seal, restore };

fn matches(current: Entry, original: Entry) bool {
    return original.inode == current.inode and original.bits == current.bits and eq(original.digest, current.digest);
}

/// The published seal precedes every move. After interruption either side
/// can contain the original inode, but neither a replacement nor two copies
/// are sufficient evidence. Check the entire set before moving any member.
pub fn transfer(p: Project, owner: Str, run: Str, entries: []const Entry, direction: Direction) !void {
    if (entries.len == 0) return;
    const vault = try location(p, owner);
    var pending: std.ArrayList(Entry) = .empty;
    for (entries) |item| {
        if (item.slot.len != 32 or std.mem.indexOfNone(u8, item.slot, "0123456789abcdef") != null) return error.InvalidProjectRoot;
        const local = try inspect(p, run, item.path, item.path, item.slot);
        const saved = try inspect(p, vault, item.slot, item.path, item.slot);
        if ((local == null) == (saved == null) or !matches(local orelse saved.?, item)) return error.RecoveryConflict;
        if ((direction == .seal) == (local != null)) try pending.append(p.a, item);
    }
    var storage = try Dir.cwd().openDir(io(), vault, .{ .follow_symlinks = false, .iterate = true });
    defer storage.close(io());
    for (pending.items) |item| {
        const from = if (direction == .seal) run else vault;
        const source_name = if (direction == .seal) item.path else item.slot;
        const current = try inspect(p, from, source_name, item.path, item.slot) orelse return error.RecoveryConflict;
        if (!matches(current, item)) return error.RecoveryConflict;
        const name = std.fs.path.basename(item.path);
        var local = try fs.parent(run, item.path, .modify);
        defer local.close(io());
        const source = if (direction == .seal) local else storage;
        const destination = if (direction == .seal) storage else local;
        const src = if (direction == .seal) name else item.slot;
        const dst = if (direction == .seal) item.slot else name;
        const pinned = try source.openFile(io(), src, .{ .follow_symlinks = false, .allow_directory = false });
        defer pinned.close(io());
        if ((try pinned.stat(io())).inode != item.inode) return error.RecoveryConflict;
        try pinned.sync(io());
        try source.renamePreserve(src, destination, dst, io());
        try afs.files.syncDir(destination);
        try afs.files.syncDir(source);
    }
    for (entries) |item| {
        const target = if (direction == .seal) vault else run;
        const name = if (direction == .seal) item.slot else item.path;
        const final = try inspect(p, target, name, item.path, item.slot) orelse return error.RecoveryConflict;
        if (!matches(final, item)) return error.RecoveryConflict;
    }
}
