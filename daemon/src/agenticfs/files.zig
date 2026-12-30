//! Disk authority while a workspace is active. Reads never follow a symlink.
//! Capture the index and working tree separately; never stage in the user's repo.
const std = @import("std");
const builtin = @import("builtin");
const Db = @import("db.zig");
const fs = @import("path.zig");
const tree = @import("tree.zig");
const git = @import("git.zig");
const io = fs.io;
const eq = fs.eq;
const Str = []const u8;
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const Entry = tree.Entry;

pub const File = struct {
    bytes: Str,
    mode: tree.Mode,
    stat: std.Io.File.Stat,
};

pub fn stable(x: std.Io.File.Stat, y: std.Io.File.Stat) bool {
    return x.inode == y.inode and x.kind == y.kind and x.size == y.size and x.permissions == y.permissions and
        x.ctime.nanoseconds == y.ctime.nanoseconds and x.mtime.nanoseconds == y.mtime.nanoseconds;
}

pub fn read(a: A, root: Str, path: Str) !?File {
    var dir = fs.parent(root, path, .read) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io());
    return readAt(a, dir, std.fs.path.basename(path), path);
}

fn readAt(a: A, dir: Dir, name: Str, path: Str) !?File {
    const st = dir.statFile(io(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (st.size > Db.object_limit) return error.AgenticObjectTooLarge;
    if (st.kind == .sym_link) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try dir.readLink(io(), name, &buf);
        try fs.validateLink(path, buf[0..len]);
        if (!stable(st, try dir.statFile(io(), name, .{ .follow_symlinks = false }))) return error.ConcurrentWorkspaceChange;
        return .{ .bytes = try a.dupe(u8, buf[0..len]), .mode = .link, .stat = st };
    }
    if (st.kind != .file) return error.UnsupportedAgenticFile;
    const file = try dir.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io());
    if (!stable(st, try file.stat(io()))) return error.ConcurrentWorkspaceChange;
    const bytes = try a.alloc(u8, @intCast(st.size));
    errdefer a.free(bytes);
    if (try file.readPositionalAll(io(), bytes, 0) != st.size or !stable(st, try file.stat(io()))) return error.ConcurrentWorkspaceChange;
    const executable = !fs.windows and st.permissions.toMode() & 0o111 != 0;
    return .{ .bytes = bytes, .mode = if (executable) .executable else .file, .stat = st };
}

pub fn syncDir(dir: Dir) !void {
    if (!fs.windows and std.c.fsync(dir.handle) != 0) return error.DirectorySyncFailed;
}

fn expectAt(a: A, dir: Dir, name: Str, path: Str, before: ?Entry) !?File {
    const cur = try readAt(a, dir, name, path) orelse {
        if (before != null) return error.ConcurrentWorkspaceChange;
        return null;
    };
    const old = before orelse return error.UntrackedPathCollision;
    if (cur.stat.nlink != 1) return error.UnsafeAgenticHardlink;
    if ((!fs.windows and cur.mode != old.mode) or !try old.contentMatches(a, cur.bytes)) return error.ConcurrentWorkspaceChange;
    return cur;
}

/// Mode is journaled separately from the Git tree. Null denotes an absent
/// entry or one for which the platform does not expose Unix permission bits.
pub fn replacementBits(before: ?u16, after: ?Entry) ?u16 {
    const new = after orelse return null;
    if (fs.windows or new.mode == .link) return null;
    const keep = before orelse 0o644;
    if (new.mode == .executable) {
        if (keep & 0o111 != 0) return keep;
        return keep | ((keep & 0o444) >> 2);
    }
    return keep & ~@as(u16, 0o111);
}

pub fn metadata(db: Db, root: Str, path: Str, current: ?File) !?u16 {
    const file = current orelse return null;
    var dir = try fs.parent(root, path, .read);
    defer dir.close(io());
    return metadataAt(db, dir, std.fs.path.basename(path), file);
}

fn metadataAt(db: Db, dir: Dir, name: Str, observed: File) !?u16 {
    if (fs.windows or observed.mode == .link) return null;
    const file = try dir.openFile(io(), name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io());
    const st = try file.stat(io());
    if (!stable(st, observed.stat)) return error.ConcurrentWorkspaceChange;
    if (!reproducible(dir, file, st, db.guard)) return error.UnsupportedWorkspaceMetadata;
    return @intCast(st.permissions.toMode() & 0o777);
}

pub const Modes = struct { before: ?u16, after: ?u16 };

/// Replace just this path, requiring the observed content or proven absence.
/// The recovery journal owns any multi-file transaction around these calls.
pub fn replace(store: Db, base: git.Base, root: Str, path: Str, before: ?Entry, after: ?Entry) !void {
    return replaceChecked(store, base, root, path, before, after, null);
}

pub fn replaceChecked(store: Db, base: git.Base, root: Str, path: Str, before: ?Entry, after: ?Entry, modes: ?Modes) !void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const db = store.withAllocator(scratch.allocator());
    var dir = try fs.parent(root, path, if (after != null) .create else .modify);
    defer dir.close(io());
    const name = std.fs.path.basename(path);
    const original = try expectAt(db.a, dir, name, path, before);
    if (modes) |m| {
        const bits = if (original) |old| try metadataAt(db, dir, name, old) else null;
        if (bits != m.before) return error.ConcurrentWorkspaceChange;
    }
    if (after) |new| {
        const bytes = try new.read(db, base);
        if (new.mode == .link) {
            try fs.validateLink(path, bytes);
            const tmp = try fs.newId(db.a);
            try dir.symLink(io(), bytes, tmp, .{});
            errdefer dir.deleteFile(io(), tmp) catch {};
            if (try expectAt(db.a, dir, name, path, before)) |latest|
                if (!stable(original.?.stat, latest.stat)) return error.ConcurrentWorkspaceChange;
            if (before == null) try dir.renamePreserve(tmp, dir, name, io()) else try dir.rename(tmp, dir, name, io());
        } else {
            var out = try dir.createFileAtomic(io(), name, .{ .replace = before != null, .permissions = fs.private_file });
            defer out.deinit(io());
            try out.file.writeStreamingAll(io(), bytes);
            if (!fs.windows) {
                const keep: ?u16 = if (original != null and original.?.mode != .link) @intCast(original.?.stat.permissions.toMode() & 0o777) else null;
                const perms = (if (modes) |m| m.after else replacementBits(keep, new)) orelse return error.UnsupportedWorkspaceMetadata;
                try out.file.setPermissions(io(), .fromMode(perms));
            }
            try out.file.sync(io());
            if (try expectAt(db.a, dir, name, path, before)) |latest|
                if (!stable(original.?.stat, latest.stat)) return error.ConcurrentWorkspaceChange;
            if (before == null) try out.link(io()) else try out.replace(io());
        }
    } else {
        if (before == null) return error.FileNotFound;
        if (!stable(original.?.stat, try dir.statFile(io(), name, .{ .follow_symlinks = false }))) return error.ConcurrentWorkspaceChange;
        try dir.deleteFile(io(), name);
    }
    try syncDir(dir);
}

pub const State = struct {
    identity: git.Identity,
    index_root: Str,
    root: Str,
    index_digest: Str,
};

pub const Options = struct {
    /// Previously approved, possibly untracked source in an active workspace.
    previous: Str = "",
    index_root: Str = "",
    known: []const Str = &.{},
    new_files: []const Str = &.{},
    /// A local project must still be the original checkout; its branch may advance.
    checkout: ?git.Identity = null,
};

pub fn indexDigest(a: A, id: git.Identity) !Str {
    if (id.git_dir.len == 0) return "";
    const path = try fs.join(a, id.git_dir, "index");
    const raw = Dir.cwd().readFileAlloc(io(), path, a, .limited(Db.object_limit)) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    defer a.free(raw);
    return fs.digest(a, raw);
}

fn staged(db: Db, base: git.Base, root: Str, baseline: []const Entry) ![]Entry {
    const listing = try git.raw(db.a, root, &.{ "ls-files", "-v", "--stage", "-z" });
    var batch = @import("native.zig").Batch{};
    defer batch.close();
    // A native baseline is self-contained. If a rewritten history has
    // pruned the old Git tree, compare by importing the current index.
    const git_base: []const Entry = if (base.protection == .native) blk: {
        const listing_base = git.treeListing(db.a, root, base.source.tree) catch |err| switch (err) {
            error.AgenticGitFailed => break :blk &.{},
            else => return err,
        };
        break :blk (try tree.fromGit(db.a, listing_base, std.math.maxInt(u64))).entries;
    } else baseline;
    var it = std.mem.tokenizeScalar(u8, listing, 0);
    var entries: std.ArrayList(Entry) = .empty;
    while (it.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidGitTree;
        if (!std.mem.startsWith(u8, line, "H ")) return error.UnsupportedGitIndex;
        var parts = std.mem.tokenizeScalar(u8, line[2..tab], ' ');
        const mode = try tree.Mode.decode(parts.next() orelse return error.InvalidGitTree);
        const oid = parts.next() orelse return error.InvalidGitTree;
        if (!git.oidValid(oid) or !eq(parts.next() orelse return error.InvalidGitTree, "0")) return error.UnsupportedGitIndex;
        const path = line[tab + 1 ..];
        try fs.validate(path);
        try tree.authorize(db, path);
        var entry: Entry = .{ .path = path, .id = oid, .mode = mode };
        const original = tree.find(baseline, path);
        if (Entry.matches(entry, tree.find(git_base, path))) {
            entry = original orelse return error.InvalidGitTree;
        } else {
            const bytes = try batch.read(db.a, root, oid);
            defer std.heap.smp_allocator.free(bytes);
            entry = try tree.store(db, base, path, mode, bytes);
        }
        try entries.append(db.a, entry);
    }
    return entries.items;
}

pub fn capturedEntry(db: Db, base: git.Base, root: Str, path: Str, original: ?Entry, index: ?Entry) !?Entry {
    // A request arena can retain a file buffer after allocating its digest.
    // Reclaim the payload immediately, even on projects with GiBs of sources.
    try tree.authorize(db, path);
    const file = try read(std.heap.smp_allocator, root, path) orelse return null;
    defer std.heap.smp_allocator.free(file.bytes);
    var mode = file.mode;
    if (fs.windows and mode == .file and index != null and index.?.mode == .executable) mode = .executable;
    if (original) |e| if (e.mode == mode and try e.contentMatches(db.a, file.bytes)) return e;
    if (index) |e| if (e.mode == mode and try e.contentMatches(db.a, file.bytes)) return e;
    return try tree.store(db, base, path, mode, file.bytes);
}

fn scan(db: Db, base: git.Base, root: Str, opts: Options) !State {
    if (base.protection == .native and (opts.checkout == null or base.source.commit.len == 0))
        return scanNative(db, base, root, opts);
    if (base.protection == .files and opts.checkout != null) return captureSelected(db, base, root, opts.known);
    const id = try git.identify(db.a, root);
    if (opts.checkout) |original| if (!original.sameCheckout(id)) return error.TargetCheckoutChanged;
    if (!eq(id.format, base.source.format)) return error.UnsupportedObjectFormat;
    if (try fs.exists(try fs.join(db.a, id.git_dir, "index.lock"))) return error.WorkspaceBusy;
    const index_digest = try indexDigest(db.a, id);
    const baseline = try tree.list(db, base.root);
    const staged_files = try staged(db, base, root, baseline);
    var allowed: std.StringHashMapUnmanaged(void) = .empty;
    for (staged_files) |entry| try allowed.put(db.a, entry.path, {});
    // Tracked paths removed from the index are still part of the working
    // snapshot if they remain on disk. Ignored and unrelated private files are not.
    const tracked = if (eq(id.commit, base.source.commit)) baseline else (try tree.fromGit(db.a, try git.treeListing(db.a, root, id.tree), std.math.maxInt(u64))).entries;
    for (tracked) |entry| try allowed.put(db.a, entry.path, {});
    if (opts.previous.len > 0) for (try tree.list(db, opts.previous)) |entry| {
        try allowed.put(db.a, entry.path, {});
    };
    for (opts.known) |path| {
        try fs.validate(path);
        try allowed.put(db.a, path, {});
    }
    for (opts.new_files) |path| {
        try fs.validate(path);
        if (!allowed.contains(path)) {
            const ignored = try git.run(db.a, root, &.{ "check-ignore", "--quiet", "--", path });
            if (ignored.exit_code != 1) return error.IgnoredPath;
            try allowed.put(db.a, path, {});
        }
    }
    var work: std.ArrayList(Entry) = .empty;
    var it = allowed.keyIterator();
    while (it.next()) |key| {
        const path = key.*;
        const item = try capturedEntry(db, base, root, path, tree.find(baseline, path), tree.find(staged_files, path));
        if (item) |entry| try work.append(db.a, entry);
    }
    const work_root = try tree.save(db, work.items);
    for (opts.new_files) |path| if (tree.find(work.items, path) == null) return error.FileNotFound;
    return .{ .identity = id, .index_root = try tree.save(db, staged_files), .root = work_root, .index_digest = index_digest };
}

/// Call under a transaction and a writer barrier. Two independent passes
/// catch dirty files and index changes without trusting mtimes or watchers.
pub fn capture(db: Db, base: git.Base, root: Str, opts: Options) !State {
    const x = try scan(db, base, root, opts);
    const y = try scan(db, base, root, opts);
    if (!eq(try fs.signature(db.a, x), try fs.signature(db.a, y)) or !eq(y.index_digest, try indexDigest(db.a, y.identity))) return error.ConcurrentWorkspaceChange;
    return x;
}

/// No Git metadata is present in a native run. Freeze only authorized
/// files, including explicit additions, without walking private output.
fn scanNative(db: Db, base: git.Base, root: Str, opts: Options) !State {
    const native = @import("native.zig");
    const id = if (opts.checkout == null) try native.plainIdentity(db.a, root) else try native.selectedIdentity(db.a, root);
    if (opts.checkout) |origin| if (!origin.sameCheckout(id)) return error.TargetCheckoutChanged;
    const previous = if (opts.previous.len == 0) base.root else opts.previous;
    const entries = try tree.list(db, previous);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var result: std.ArrayList(Entry) = .empty;
    for (entries) |original| {
        const entry = try capturedEntry(db, base, root, original.path, original, original) orelse continue;
        try result.append(db.a, entry);
    }
    for ([_][]const Str{ opts.new_files, opts.known }, 0..) |names, group| {
        for (names) |name| {
            try fs.validate(name);
            if (tree.find(entries, name) != null or (try seen.getOrPut(db.a, name)).found_existing) continue;
            const e = try capturedEntry(db, base, root, name, null, null) orelse {
                if (group == 0) return error.FileNotFound;
                continue;
            };
            try result.append(db.a, e);
        }
    }
    const index_root = if (opts.index_root.len == 0) base.root else opts.index_root;
    return .{ .identity = id, .root = try tree.save(db, result.items), .index_root = index_root, .index_digest = try indexDigest(db.a, id) };
}

fn captureSelected(db: Db, base: git.Base, root: Str, known: []const Str) !State {
    const src = try fs.canonical(db.a, root);
    if (!eq(src, base.source.path) or try fs.inode(src) != base.source.inode) return error.TargetCheckoutChanged;
    if ((try git.run(db.a, src, &.{ "rev-parse", "--verify", "HEAD" })).exit_code == 0) return error.TargetCheckoutChanged;
    const entries = try tree.list(db, base.root);
    var result: std.ArrayList(Entry) = .empty;
    for (entries) |original| {
        const entry = try capturedEntry(db, base, src, original.path, original, null) orelse continue;
        try result.append(db.a, entry);
    }
    for (known) |path| {
        if (tree.find(entries, path) != null) continue;
        const entry = try capturedEntry(db, base, src, path, null, null) orelse continue;
        try result.append(db.a, entry);
    }
    return .{ .identity = base.source, .root = try tree.save(db, result.items), .index_root = base.root, .index_digest = "" };
}

/// Choosing individual new files does not authorize copying staged or
/// unstaged changes to other files, even temporarily into the object store.
pub fn addSelected(db: Db, base: git.Base, root: Str, paths: []const Str) !Str {
    const before = try git.identify(db.a, root);
    if (!base.source.sameCheckout(before) or !eq(base.source.commit, before.commit)) return error.TargetCheckoutChanged;
    const listing = try tree.list(db, base.root);
    const all = try db.a.alloc(Entry, listing.len + paths.len);
    @memcpy(all[0..listing.len], listing);
    const index = try indexDigest(db.a, before);
    for (paths, all[listing.len..]) |path, *entry| {
        try fs.validate(path);
        if (tree.find(listing, path) != null or (try git.cmd(db.a, root, &.{ "ls-files", "-z", "--", path })).len != 0)
            return error.TrackedPathRequiresLocalChanges;
        const ignored = try git.run(db.a, root, &.{ "check-ignore", "--quiet", "--", path });
        if (ignored.exit_code != 1) return error.IgnoredPath;
        entry.* = try capturedEntry(db, base, root, path, null, null) orelse return error.FileNotFound;
    }
    for (all[listing.len..]) |entry| {
        if (!Entry.matches(entry, try capturedEntry(db, base, root, entry.path, entry, null)))
            return error.ConcurrentWorkspaceChange;
    }
    const after = try git.identify(db.a, root);
    if (!before.sameCheckout(after) or !eq(before.commit, after.commit) or !eq(index, try indexDigest(db.a, after)))
        return error.ConcurrentWorkspaceChange;
    return tree.save(db, all);
}

pub fn plainFile(dir: Dir, name: Str, guard: std.Io.File) !bool {
    if (comptime !builtin.os.tag.isDarwin() and builtin.os.tag != .linux) return false;
    const file = try dir.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io());
    const st = try file.stat(io());
    if (st.permissions.toMode() & 0o7777 != 0o644 and st.permissions.toMode() & 0o7777 != 0o755) return false;
    return reproducible(dir, file, st, guard);
}

/// Replacing an inode must not silently remove an extended ACL, foreign
/// ownership or an xattr. A recovery record preserves ordinary permission
/// bits only. Sealing is stricter as the Git tree only preserves +x.
pub fn reproducible(dir: Dir, file: std.Io.File, st: std.Io.File.Stat, guard: std.Io.File) bool {
    if (st.nlink != 1 or st.kind != .file or st.permissions.toMode() & 0o7000 != 0) return false;
    if (comptime builtin.os.tag.isDarwin()) {
        const Mac = struct {
            extern "c" fn acl_get_fd_np(c_int, c_int) ?*anyopaque;
            extern "c" fn acl_free(*anyopaque) c_int;
            extern "c" fn flistxattr(c_int, ?[*]u8, usize, c_int) isize;
            extern "c" fn fgetxattr(c_int, [*:0]const u8, [*]u8, usize, u32, c_int) isize;
        };
        var stat: std.c.Stat = undefined;
        var parent: std.c.Stat = undefined;
        if (std.c.fstat(file.handle, &stat) != 0 or std.c.fstat(dir.handle, &parent) != 0 or
            stat.uid != std.c.geteuid() or stat.gid != parent.gid or stat.flags != 0) return false;
        if (Mac.acl_get_fd_np(file.handle, 0x100)) |acl| {
            _ = Mac.acl_free(acl);
            return false;
        }
        if (std.c.errno(@as(c_int, -1)) != .NOENT) return false;
        // macOS may stamp every file created by this process (and Git)
        // with its own provenance. Accept only that exact, reproducible stamp.
        var names: [128]u8 = undefined;
        const n = Mac.flistxattr(file.handle, &names, names.len, 0);
        if (n == 0) return true;
        const key = "com.apple.provenance";
        if (n != key.len + 1 or !eq(names[0 .. key.len + 1], key ++ "\x00")) return false;
        var own: [128]u8 = undefined;
        var stamp: [128]u8 = undefined;
        const len = Mac.fgetxattr(guard.handle, key, &own, own.len, 0, 0);
        return len > 0 and len == Mac.fgetxattr(file.handle, key, &stamp, stamp.len, 0, 0) and
            eq(own[0..@intCast(len)], stamp[0..@intCast(len)]);
    } else if (comptime builtin.os.tag == .linux) {
        const Linux = struct {
            extern "c" fn flistxattr(c_int, ?[*]u8, usize) isize;
        };
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        var parent: linux.Statx = undefined;
        const mask: linux.STATX = .{ .UID = true, .GID = true, .MODE = true };
        if (linux.statx(file.handle, "", linux.AT.EMPTY_PATH, mask, &stat) != 0 or
            linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, mask, &parent) != 0 or
            !stat.mask.UID or !stat.mask.GID or !parent.mask.MODE or !parent.mask.GID) return false;
        const group = if (parent.mode & 0o2000 != 0) parent.gid else std.c.getegid();
        if (stat.uid != std.c.geteuid() or stat.gid != group or stat.attributes.IMMUTABLE or
            stat.attributes.APPEND or stat.attributes.NODUMP) return false;
        return Linux.flistxattr(file.handle, null, 0) == 0;
    } else return false;
}
