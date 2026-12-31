//! Optional reflink acceleration. Only an exact, plain, already-authorized
//! source object may be cloned. A lookup failure falls back to a private checkout.
//! No links to a mutable inode and no dependency on the live source afterward.
const std = @import("std");
const builtin = @import("builtin");
const afs = @import("mod.zig");
const fs = afs.fs;
const io = fs.io;
const A = std.mem.Allocator;
const Str = []const u8;
const Dir = std.Io.Dir;
const File = std.Io.File;

pub const supported = builtin.os.tag == .macos or builtin.os.tag == .linux;

fn native(source: File, dest: Dir, name: [:0]const u8) !bool {
    if (comptime builtin.os.tag == .macos) {
        const Mac = struct {
            extern "c" fn fclonefileat(c_int, c_int, [*:0]const u8, u32) c_int;
        };
        // CLONE_NOOWNERCOPY. No CLONE_ACL. Both handles have already been
        // opened without following any user-controlled symlink components.
        return Mac.fclonefileat(source.handle, dest.handle, name, 0x0002) == 0;
    }
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const out = try dest.createFile(io(), name, .{ .exclusive = true, .permissions = fs.private_file });
        defer out.close(io());
        const ficlone = linux.IOCTL.IOW(0x94, 9, c_int);
        if (linux.ioctl(out.handle, ficlone, @intCast(source.handle)) == 0) return true;
        try dest.deleteFile(io(), name);
    }
    return false;
}

fn sameBytes(left: File, right: File, size: u64) !bool {
    var lhs: [32 * 1024]u8 = undefined;
    var rhs: [32 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        const n: usize = @intCast(@min(size - offset, lhs.len));
        if (try left.readPositionalAll(io(), lhs[0..n], offset) != n or
            try right.readPositionalAll(io(), rhs[0..n], offset) != n or !fs.eq(lhs[0..n], rhs[0..n])) return false;
        offset += n;
    }
    return true;
}

const Bucket = std.ArrayList(Str);
const LooseCopy = struct {
    source: Dir,
    target: Dir,
    guard: File,
    buckets: *const [256]Bucket,

    fn copy(self: LooseCopy, offset: usize, stride: usize) anyerror!void {
        var i = offset;
        while (i < self.buckets.len) : (i += stride) {
            const group = self.buckets[i].items;
            if (group.len == 0) continue;
            const prefix = group[0][0..2];
            var from = try self.source.openDir(io(), prefix, .{ .follow_symlinks = false });
            defer from.close(io());
            try self.target.createDir(io(), prefix, fs.private_dir);
            var dest = try self.target.openDir(io(), prefix, .{ .iterate = true, .follow_symlinks = false });
            defer dest.close(io());
            for (group) |id| {
                var buf: [65]u8 = undefined;
                const len = id.len - 2;
                @memcpy(buf[0..len], id[2..]);
                buf[len] = 0;
                const name = buf[0..len :0];
                const before = try from.statFile(io(), name, .{ .follow_symlinks = false });
                if (before.kind != .file or before.nlink != 1 or before.size > afs.Db.object_limit + (1 << 20)) return error.NotCloneable;
                const file = try from.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
                defer file.close(io());
                const st = try file.stat(io());
                if (st.inode != before.inode or st.kind != .file or st.size != before.size or st.nlink != 1)
                    return error.NotCloneable;
                if (!try native(file, dest, name)) return error.NotCloneable;
                const out = try dest.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
                defer out.close(io());
                const after = try out.stat(io());
                if (after.inode == st.inode or after.size != st.size or !afs.files.reproducible(dest, out, after, self.guard))
                    return error.NotCloneable;
                if (!try sameBytes(file, out, after.size)) return error.NotCloneable;
                try out.setPermissions(io(), .fromMode(0o444));
                out.sync(io()) catch return error.DirectorySyncFailed;
            }
            try afs.files.syncDir(dest);
        }
    }
};

/// Clone exactly the approved IDs into a private staging directory. An absent
/// object (e.g. concurrent git gc), extra metadata or an unsupported filesystem
/// abandons the whole attempt before any bucket is installed. The caller must
/// run full Git verification on the resulting independent repository.
pub fn looseObjects(db: afs.Db, source: Str, git_dir: Str, ids: []const Str) !bool {
    if (!supported or ids.len == 0) return false;
    var from = Dir.cwd().openDir(io(), source, .{ .follow_symlinks = false }) catch return false;
    defer from.close(io());
    var objects = try Dir.cwd().openDir(io(), try fs.join(db.a, git_dir, "objects"), .{ .iterate = true, .follow_symlinks = false });
    defer objects.close(io());
    const tmp = try fs.newId(db.a);
    try objects.createDir(io(), tmp, fs.private_dir);
    errdefer objects.deleteTree(io(), tmp) catch {};
    var staging = try objects.openDir(io(), tmp, .{ .iterate = true, .follow_symlinks = false });
    defer staging.close(io());
    var buckets: [256]Bucket = @splat(.empty);
    for (ids) |id| {
        if (!afs.git.oidValid(id)) return error.InvalidGitTree;
        const prefix = try std.fmt.parseUnsigned(u8, id[0..2], 16);
        try buckets[prefix].append(db.a, id);
    }
    const job: LooseCopy = .{ .source = from, .target = staging, .guard = db.guard, .buckets = &buckets };
    var tasks: [6]std.Io.Future(anyerror!void) = undefined;
    const n = @min(tasks.len, std.Thread.getCpuCount() catch 1);
    for (tasks[0..n], 0..) |*task, i| task.* = io().async(LooseCopy.copy, .{ job, i, n });
    var failed: ?anyerror = null;
    for (tasks[0..n]) |*task| task.await(io()) catch |err| {
        // Join every worker before removing its private directory. Never
        // turn a durability failure or cancellation into a successful import.
        if (failed == null or err == error.Canceled or err == error.DirectorySyncFailed or err == error.NoSpaceLeft)
            failed = err;
    };
    if (failed) |err| {
        try objects.deleteTree(io(), tmp);
        if (err == error.Canceled or err == error.DirectorySyncFailed or err == error.NoSpaceLeft) return err;
        return false;
    }
    for (&buckets) |*bucket| {
        if (bucket.items.len == 0) continue;
        const prefix = bucket.items[0][0..2];
        try staging.renamePreserve(prefix, objects, prefix, io());
    }
    try objects.deleteDir(io(), tmp);
    try afs.files.syncDir(objects);
    return true;
}

/// Protect a large, already verified file in the object directory. The
/// importer syncs that directory once after draining the entire batch.
pub fn protect(db: afs.Db, dir: Dir, root: Str, path: Str, file: afs.files.File, digest: Str) !bool {
    if (comptime !supported) return false;
    if (file.stat.kind != .file or file.stat.nlink != 1) return false;
    if (try db.has("blob", digest) or try db.has("manifest", digest)) return false;
    var from = fs.parent(root, path, .read) catch return false;
    defer from.close(io());
    const source = from.openFile(io(), std.fs.path.basename(path), .{ .follow_symlinks = false, .allow_directory = false }) catch return false;
    defer source.close(io());
    const stat = source.stat(io()) catch return false;
    if (!afs.files.stable(stat, file.stat) or !afs.files.reproducible(from, source, stat, db.guard)) return false;
    const tmp = try db.a.dupeSentinel(u8, try fs.newId(db.a), 0);
    if (!try native(source, dir, tmp)) return false;
    var installed = false;
    defer if (!installed) dir.deleteFile(io(), tmp) catch {};
    const copy = try dir.openFile(io(), tmp, .{ .follow_symlinks = false, .allow_directory = false });
    defer copy.close(io());
    const st = try copy.stat(io());
    if (st.kind != .file or st.inode == stat.inode or st.nlink != 1 or st.size != file.bytes.len or
        !afs.files.reproducible(dir, copy, st, db.guard)) return false;
    var buf: [32 * 1024]u8 = undefined;
    var pos: usize = 0;
    while (pos < file.bytes.len) {
        const n = @min(file.bytes.len - pos, buf.len);
        if (try copy.readPositionalAll(io(), buf[0..n], pos) != n or !fs.eq(file.bytes[pos..][0..n], buf[0..n])) return false;
        pos += n;
    }
    try copy.setPermissions(io(), .fromMode(0o400));
    try copy.sync(io());
    dir.renamePreserve(tmp, dir, digest, io()) catch |err| switch (err) {
        error.PathAlreadyExists => {
            _ = try @import("objects.zig").verify(dir, digest, file.bytes);
            return true;
        },
        else => return err,
    };
    installed = true;
    return true;
}

/// Recheck the cloned bytes and metadata *before* the stage is publishable.
/// mtime is deliberately current, including when a cache survives a restore.
pub fn tracked(a: A, db: afs.Db, base: afs.git.Base, root: Str, entry: afs.tree.Entry) !bool {
    if (!supported or (entry.blob.len != 0 and base.protection != .native) or (entry.mode != .file and entry.mode != .executable)) return false;
    var from = fs.parent(base.source.path, entry.path, .read) catch return false;
    defer from.close(io());
    const name = try a.dupeSentinel(u8, std.fs.path.basename(entry.path), 0);
    const stat = from.statFile(io(), name, .{ .follow_symlinks = false }) catch return false;
    if (stat.kind != .file or stat.size == 0 or stat.size > afs.Db.object_limit or stat.nlink != 1) return false;
    if (!(afs.files.plainFile(from, name, db.guard) catch return false)) return false;
    const source = from.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false }) catch return false;
    defer source.close(io());
    const st = source.stat(io()) catch return false;
    if (st.inode != stat.inode or st.size != stat.size or st.kind != .file) return false;
    const bytes = try a.alloc(u8, @intCast(stat.size));
    if ((source.readPositionalAll(io(), bytes, 0) catch return false) != stat.size or
        !try entry.contentMatches(a, bytes)) return false;
    var dest = try fs.parent(root, entry.path, .create);
    defer dest.close(io());
    if (!try native(source, dest, name)) return false;
    var accepted = false;
    defer if (!accepted) dest.deleteFile(io(), name) catch {};
    const cloned = try dest.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
    defer cloned.close(io());
    const copy = try cloned.stat(io());
    if (copy.nlink != 1 or copy.inode == st.inode or copy.size != stat.size) return false;
    if (try cloned.readPositionalAll(io(), bytes, 0) != copy.size or
        !try entry.contentMatches(a, bytes)) return false;
    try cloned.setPermissions(io(), .fromMode(if (entry.mode == .executable) 0o755 else 0o644));
    if (!try afs.files.plainFile(dest, name, db.guard)) return false;
    try cloned.setTimestampsNow(io());
    if (base.protection == .native) {
        try cloned.sync(io());
        try afs.files.syncDir(dest);
    }
    accepted = true;
    return true;
}

/// Avoid recompressing loose objects from an independent base on activation.
/// Ask Git for the tip's reachable objects, never copy arbitrary files, refs
/// or extra objects that may have appeared in the bare repository.
pub fn privateLoose(db: afs.Db, base: afs.git.Base, root: Str) !bool {
    if (!supported or base.protection != .copy or base.bytes < @import("pack.zig").min_bytes) return false;
    const repo = try base.repo(db);
    const commit = base.source.commit;
    if (!afs.git.oidValid(commit)) return error.InvalidGitTree;
    const source = try fs.join(db.a, repo, "objects");
    if (!try fs.exists(try std.fs.path.join(db.a, &.{ source, commit[0..2], commit[2..] }))) return false;
    const list = try afs.git.raw(db.a, repo, &.{ "rev-list", "--objects", "--no-object-names", "--max-count=1", commit, "--" });
    var it = std.mem.tokenizeScalar(u8, list, '\n');
    var ids: std.ArrayList(Str) = .empty;
    while (it.next()) |id| try ids.append(db.a, id);
    const dest = try fs.join(db.a, root, ".git");
    if (!try @import("pack.zig").cloneSubset(db, source, dest, ids.items)) return false;
    try @import("pack.zig").installTip(db.a, dest, commit, "refs/kephal/base");
    var check = try afs.git.verifyObjects(db.a, root, commit);
    defer check.kill(io());
    if (!(try check.wait(io())).eql(.success)) return error.AgenticGitFailed;
    return true;
}

/// A private Git fetch always decides what objects are authorized. Only if
/// the protected bare repository holds a byte-identical pack do we exchange
/// the newly fetched file for an independent clone. No alternates, hooks,
/// mutable refs, index, logs or worktree state are ever copied.
pub fn privatePacks(db: afs.Db, base: afs.git.Base, stage: Str) !void {
    if (!supported or base.protection != .copy) return;
    const src = try fs.join(db.a, try base.repo(db), "objects/pack");
    const dst = try fs.join(db.a, stage, ".git/objects/pack");
    var source = Dir.cwd().openDir(io(), src, .{ .follow_symlinks = false }) catch return;
    defer source.close(io());
    var dest = Dir.cwd().openDir(io(), dst, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dest.close(io());
    var it = dest.iterate();
    var names: std.ArrayList(Str) = .empty;
    while (try it.next(io())) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "pack-") or
            (!std.mem.endsWith(u8, entry.name, ".pack") and !std.mem.endsWith(u8, entry.name, ".idx"))) continue;
        const end = std.mem.lastIndexOfScalar(u8, entry.name, '.') orelse continue;
        if (!afs.git.oidValid(entry.name[5..end])) continue;
        try names.append(db.a, try db.a.dupe(u8, entry.name));
    }
    for (names.items) |name| try deduplicate(db, source, dest, name);
}

fn deduplicate(db: afs.Db, source: Dir, dest: Dir, name: Str) !void {
    const original = source.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false }) catch return;
    defer original.close(io());
    const fetched = try dest.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
    defer fetched.close(io());
    const before = try fetched.stat(io());
    const st = try original.stat(io());
    if (st.kind != .file or before.kind != .file or st.size != before.size or st.nlink != 1 or before.nlink != 1) return;
    const tmp = try db.a.dupeSentinel(u8, try fs.newId(db.a), 0);
    if (!try native(original, dest, tmp)) return;
    var moved = false;
    defer if (!moved) dest.deleteFile(io(), tmp) catch {};
    const copy = try dest.openFile(io(), tmp, .{ .follow_symlinks = false, .allow_directory = false });
    defer copy.close(io());
    const cloned = try copy.stat(io());
    if (cloned.inode == st.inode or cloned.size != before.size or cloned.nlink != 1) return;
    if (!try sameBytes(copy, fetched, before.size)) return;
    try copy.setPermissions(io(), before.permissions);
    try copy.sync(io());
    try dest.rename(tmp, dest, name, io());
    moved = true;
    try afs.files.syncDir(dest);
}
