//! Conservative sealing. Unknown files, unsupported metadata, live writers,
//! incomplete storage, and external Git dependencies keep the original path.
//! We never lend that path to another workspace. Its private .git stays put.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const private = afs.private_files;
const io = fs.io;
const Dir = std.Io.Dir;
const Str = []const u8;
const Project = afs.Project;
const Workspace = afs.Workspace;
const eq = fs.eq;

pub const Seal = struct {
    checkout: afs.git.Identity,
    index_digest: Str,
    root: Str,
    private_files: []const private.Entry = &.{},
    kept_root: Str = "",
};

pub const Suspension = struct {
    workspace: Workspace,
    released_source_bytes: u64 = 0,
    released_cache_bytes: u64 = 0,
    preserved_private_files: usize = 0,
};

fn retain(p: Project, old: Workspace, reason: Str) !Suspension {
    var w = old;
    w.state = .retained;
    w.retained_reason = reason;
    try p.db.put("workspace", w.id, w);
    return .{ .workspace = w };
}

fn unclassified(p: Project, root: Str, entries: []const afs.tree.Entry, selected: []const private.Entry) !bool {
    var dir = try Dir.cwd().openDir(io(), root, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io());
    var walker = try dir.walkSelectively(p.a);
    defer walker.deinit();
    while (try walker.next(io())) |item| {
        if (eq(item.path, ".git") and item.kind == .directory) continue;
        if (item.kind == .directory) {
            try walker.enter(io(), item);
            continue;
        }
        if (item.kind == .file and private.contains(selected, item.path)) continue;
        if (item.kind != .file or afs.tree.find(entries, item.path) == null or !try afs.files.plainFile(item.dir, item.basename, p.db.guard)) return true;
    }
    return false;
}

/// Prove that both saved trees are recoverable *before* dropping any file.
/// fsck verifies the Git store. The directory index also has to name those
/// exact protected blobs, or a verified, decompressible private payload.
fn verifyTrees(p: Project, w: Workspace, base: afs.git.Base, entries: []const afs.tree.Entry) !void {
    var protected: std.StringHashMapUnmanaged(void) = .empty;
    if (base.protection == .copy) {
        _ = try afs.git.cmd(p.a, try base.repo(p.db), &.{ "fsck", "--full", "--no-dangling", "--no-reflogs", base.source.commit });
        for (try afs.tree.list(p.db, base.root)) |e| try protected.put(p.a, e.id, {});
    }
    const staged = if (eq(w.index_root, w.root)) &[_]afs.tree.Entry{} else try afs.tree.list(p.db, w.index_root);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for ([_][]const afs.tree.Entry{ entries, staged }) |tree| {
        for (tree) |e| {
            if (e.blob.len == 0) {
                if (!protected.contains(e.id)) return error.MissingAgenticObject;
                continue;
            }
            defer _ = scratch.reset(.retain_capacity);
            const payload = try p.db.withAllocator(scratch.allocator()).object("blob", e.blob);
            if (!try e.contentMatches(scratch.allocator(), payload)) return error.CorruptAgenticObject;
        }
    }
}

/// The caller fences new writers and verifies terminal, keeper, runtime and
/// external ownership. Without that proof retain the authoritative path.
pub fn suspendWorkspace(p: Project, expected: afs.Binding, exclusive: bool, new_files: []const Str) !Suspension {
    return suspendSelected(p, expected, exclusive, .{ .new_files = new_files });
}

pub const SuspendOptions = struct {
    new_files: []const Str = &.{},
    private_files: []const Str = &.{},
    keep_sources: bool = false,
};

pub fn suspendSelected(p: Project, expected: afs.Binding, exclusive: bool, options: SuspendOptions) !Suspension {
    const new_files = options.new_files;
    const private_files = options.private_files;
    try p.checkBinding(expected);
    var w = try p.get(expected.workspace_id);
    if (w.state == .snapshot or w.state == .suspended) return .{ .workspace = w };
    if (!w.onDisk()) return error.WorkspaceBusy;
    try afs.journal.checkAvailable(p.db, w.id);
    if (!exclusive and private_files.len != 0) return retain(p, w, "writers_not_excluded");
    const path = try afs.checkout.checkedPath(p, w);
    for (private_files) |name| for (new_files) |added| {
        if (std.ascii.eqlIgnoreCase(name, added)) return error.PrivateSourceCollision;
    };
    if (fs.windows and private_files.len > 0) return retain(p, w, "unsupported_private_file");
    const selected: []const private.Entry = if (fs.windows) &.{} else private.capture(p, path, w, private_files) catch |err| switch (err) {
        error.UnsupportedPrivateFile, error.UnsupportedWorkspaceMetadata => return retain(p, w, "unsupported_private_file"),
        else => return err,
    };
    // Even a non-exclusive request promises to capture tracked edits. A
    // concurrent write stops publication and always leaves the checkout intact.
    w = try afs.checkout.checkpoint(p, expected, new_files);
    if (!exclusive) return retain(p, w, "writers_not_excluded");
    const base = try p.baseOf(w);
    if (base.protection == .borrow) return retain(p, w, "borrowed_base");
    const entries = try afs.tree.list(p.db, w.root);
    try private.checkTree(p, selected, w.root);
    if (try unclassified(p, path, entries, selected)) return retain(p, w, "private_files_or_metadata");
    base.check(p.db) catch return retain(p, w, "base_unavailable");
    try verifyTrees(p, w, base, entries);
    const id = if (w.format == .native_v2) try afs.native.plainIdentity(p.a, path) else try afs.git.identify(p.a, path);
    if (selected.len > 0) try private.prepare(p, w.id);
    const seal = Seal{
        .checkout = id,
        .index_digest = try afs.files.indexDigest(p.a, id),
        .root = w.root,
        .private_files = selected,
        .kept_root = if (options.keep_sources) w.root else "",
    };
    // A complete manifest and root are durable before any unlink. Resume can
    // populate missing paths after interruption at any point in this loop.
    {
        try p.db.begin();
        errdefer p.db.rollback();
        w.state = .sealing;
        w.kept_sources = options.keep_sources;
        w.lease_epoch += 1;
        try p.db.put("seal", w.id, seal);
        try p.db.put("workspace", w.id, w);
        try p.renew(w);
        try p.db.commit();
    }
    try private.transfer(p, w.id, path, selected, .seal);
    var released: u64 = 0;
    if (!options.keep_sources) for (entries) |entry| {
        var dir = try fs.parent(path, entry.path, .read);
        defer dir.close(io());
        const name = std.fs.path.basename(entry.path);
        if (!try afs.files.plainFile(dir, name, p.db.guard)) return error.ConcurrentWorkspaceChange;
        const st = try dir.statFile(io(), name, .{ .follow_symlinks = false });
        try afs.files.replace(p.db, base, path, entry.path, entry, null);
        released += st.size;
    };
    w.state = .suspended;
    if (!options.keep_sources) w.cloned_files = 0;
    w.retained_reason = "";
    try p.db.put("workspace", w.id, w);
    try afs.cache.release(p, w);
    const summary = try afs.cache.budget(p, true);
    return .{ .workspace = w, .released_source_bytes = released, .released_cache_bytes = summary.removed_bytes, .preserved_private_files = selected.len };
}

/// A suspended workspace can still be edited or receive a child merge.
/// Advance its recovery root in the same transaction as its visible root.
pub fn advanceSeal(p: Project, w: Workspace, next: Str) !void {
    if (w.state != .suspended) return;
    var seal = try p.db.get(Seal, "seal", w.id) orelse return error.MissingRecoveryManifest;
    if (!eq(seal.root, w.root)) return error.RecoveryConflict;
    try private.checkTree(p, seal.private_files, next);
    seal.root = next;
    try p.db.put("seal", w.id, seal);
}

pub fn restore(p: Project, w: Workspace) !usize {
    const seal = try p.db.get(Seal, "seal", w.id) orelse return error.MissingRecoveryManifest;
    if (!eq(w.root, seal.root)) return error.RecoveryConflict;
    var check = w;
    check.state = .retained;
    const path = try afs.checkout.checkedPath(p, check);
    const id = if (w.format == .native_v2) try afs.native.plainIdentity(p.a, path) else try afs.git.identify(p.a, path);
    if (!id.sameCheckout(seal.checkout) or !eq(id.commit, seal.checkout.commit) or
        !eq(seal.index_digest, try afs.files.indexDigest(p.a, id))) return error.WorkspaceIdentityChanged;
    const base = try p.baseOf(w);
    base.check(p.db) catch return error.AgenticBaseUnavailable;
    if (w.kept_sources != (seal.kept_root.len > 0)) return error.MissingRecoveryManifest;
    if (w.kept_sources) return restoreKept(p, w, base, path, seal);
    try afs.cache.requireSpace(p, base.bytes);
    const stage = try std.fs.path.join(p.a, &.{ p.db.root, "recovery", try fs.newId(p.a) });
    defer Dir.cwd().deleteTree(io(), stage) catch {};
    const entries = try afs.tree.list(p.db, w.root);
    var missing: std.ArrayList(afs.tree.Entry) = .empty;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (entries) |entry| {
        defer _ = scratch.reset(.retain_capacity);
        if (try afs.files.read(scratch.allocator(), path, entry.path)) |existing| {
            if (existing.stat.nlink != 1 or existing.mode != entry.mode or
                !try entry.contentMatches(scratch.allocator(), existing.bytes))
                return error.RecoveryConflict;
        } else try missing.append(p.a, entry);
    }
    try private.checkTree(p, seal.private_files, w.root);
    try beginRestore(p, w);
    try private.transfer(p, w.id, path, seal.private_files, .restore);
    if (missing.items.len == 0) return 0;
    const cloned = try afs.checkout.populateNative(p.db, base, stage, w.index_root, w.root, (try p.policy()).native_clone);
    for (missing.items) |entry| {
        var from = try fs.parent(stage, entry.path, .modify);
        defer from.close(io());
        var to = try fs.parent(path, entry.path, .create);
        defer to.close(io());
        const name = std.fs.path.basename(entry.path);
        try from.renamePreserve(name, to, name, io());
        try afs.files.syncDir(to);
    }
    // An interrupted seal can leave a mixture of older and newer files.
    // Only claim a clone count when every working file came from this stage.
    return if (missing.items.len == entries.len) cloned else 0;
}

pub const Export = struct { path: Str, index_path: Str = "", workspace_id: Str, root: Str, index_root: Str };

pub fn separateIndex(w: Workspace, base: afs.git.Base) bool {
    return base.protection == .native and base.source.commit.len != 0 and !fs.eq(w.root, w.index_root);
}

const WindowsExport = struct {
    const win = std.os.windows;
    const File = std.Io.File;
    extern "kernel32" fn ReOpenFile(handle: win.HANDLE, access: u32, share: u32, flags: u32) callconv(.winapi) win.HANDLE;

    // Zig 0.17.1 reports .default_file for File.Stat.permissions on Windows.
    fn permissions(file: File) !File.Permissions {
        var status: win.IO_STATUS_BLOCK = undefined;
        var info: win.FILE.BASIC_INFORMATION = undefined;
        if (win.ntdll.NtQueryInformationFile(file.handle, &status, &info, @sizeOf(win.FILE.BASIC_INFORMATION), .Basic) != .SUCCESS)
            return error.UnavailableFileAttributes;
        return @fromBackingInt(@as(u32, @bitCast(info.FileAttributes)));
    }

    fn reopen(file: File, access: u32) !File {
        const handle = ReOpenFile(file.handle, access, 7, 0); // share read, write and delete
        if (handle == win.INVALID_HANDLE_VALUE) return error.AccessDenied;
        return .{ .handle = handle, .flags = .{ .nonblocking = false } };
    }

    // Git marks loose objects and packs read-only. Windows needs a write
    // handle to flush. Reopen the pinned file, never a replacement by name.
    fn sync(file: File) !void {
        const stat = try file.stat(io());
        const original = try permissions(file);
        var attrs = original.toAttributes();
        if (stat.kind != .file or stat.nlink != 1 or attrs.REPARSE_POINT) return error.UnsafeAgenticHardlink;
        if (attrs.READONLY) {
            // Wine may deny reopening a read-only file for FILE_WRITE_ATTRIBUTES
            // while allowing its owner to change attributes on the original handle.
            const attr_handle: ?File = reopen(file, 0x100) catch null;
            defer if (attr_handle) |handle| handle.close(io());
            const metadata = attr_handle orelse file;
            attrs.READONLY = false;
            if (@as(u32, @bitCast(attrs)) == 0) attrs.NORMAL = true;
            try metadata.setPermissions(io(), @fromBackingInt(@as(u32, @bitCast(attrs))));
            errdefer metadata.setPermissions(io(), original) catch {};
            const writer = try reopen(file, 0x40000000); // GENERIC_WRITE
            defer writer.close(io());
            try metadata.setPermissions(io(), original);
            return writer.sync(io());
        }
        const writer = try reopen(file, 0x40000000);
        defer writer.close(io());
        try writer.sync(io());
    }
};

// A Git export can become the only copy after release. checkout-index and
// the private repository have their own writers. Flush them before publishing
// the export receipt, without following links into the user's filesystem.
fn syncGitExport(parent: Dir, name: Str, depth: usize) anyerror!void {
    if (depth > 160) return error.InvalidAgenticPath;
    var dir = try parent.openDir(io(), name, .{ .follow_symlinks = false, .iterate = true });
    defer dir.close(io());
    var it = dir.iterate();
    while (try it.next(io())) |entry| switch (entry.kind) {
        .directory => try syncGitExport(dir, entry.name, depth + 1),
        .file => {
            const file = try dir.openFile(io(), entry.name, .{
                .follow_symlinks = false,
                .allow_directory = false,
            });
            defer file.close(io());
            if (fs.windows) try WindowsExport.sync(file) else try file.sync(io());
        },
        .sym_link => {}, // The containing directory persists the link itself.
        else => return error.UnsupportedAgenticFile,
    };
    try afs.files.syncDir(dir);
}

test "agenticFS Windows export sync preserves read-only Git object attributes" {
    if (!fs.windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const original = blk: {
        const file = try tmp.dir.createFile(io(), "object", .{ .read = true });
        defer file.close(io());
        try file.writeStreamingAll(io(), "fixture");
        var attrs = (try WindowsExport.permissions(file)).toAttributes();
        attrs.READONLY = true;
        attrs.NORMAL = false;
        const expected: std.Io.File.Permissions = @fromBackingInt(@as(u32, @bitCast(attrs)));
        try file.setPermissions(io(), expected);
        try std.testing.expectEqual(expected, try WindowsExport.permissions(file));
        break :blk expected;
    };
    try tmp.dir.writeFile(io(), .{ .sub_path = "index", .data = "staged" });
    try syncGitExport(tmp.dir, ".", 0);
    const after = try tmp.dir.openFile(io(), "object", .{ .follow_symlinks = false });
    defer after.close(io());
    try std.testing.expectEqual(original, try WindowsExport.permissions(after));
    try std.testing.expectEqual(7, (try after.stat(io())).size);
}

/// Explicit source + index export. Native work and staged snapshots share
/// a single publication directory when both are needed. Never overwrite
/// an existing directory or include unapproved private files, refs or caches.
pub fn exportSource(p: Project, b: afs.Binding, request_id: Str, new_files: []const Str) !Export {
    const sig = try fs.signature(p.a, .{ "export", b, new_files });
    if (try p.replay(Export, request_id, sig)) |result| return result;
    const w = try afs.checkout.checkpoint(p, b, new_files);
    const base = try p.baseOf(w);
    try base.check(p.db);
    const path = try std.fs.path.join(p.a, &.{ p.db.root, "exports", try fs.digest(p.a, request_id) });
    const temp = try std.fmt.allocPrint(p.a, "{s}.preparing-{s}", .{ path, try fs.newId(p.a) });
    defer Dir.cwd().deleteTree(io(), temp) catch {};
    if (try fs.exists(path)) return error.ExportOutcomeUnknown;
    const separate = separateIndex(w, base);
    const working = if (separate) try fs.join(p.a, temp, "work") else temp;
    try afs.checkout.populate(p.db, base, working, w.index_root, w.root);
    if (separate) {
        try afs.checkout.populate(p.db, base, try fs.join(p.a, temp, "index"), w.index_root, w.index_root);
        var dir = try Dir.cwd().openDir(io(), temp, .{ .iterate = true });
        defer dir.close(io());
        try afs.files.syncDir(dir);
    }
    if (base.protection != .native) {
        _ = try afs.git.cmd(p.a, temp, &.{ "fsck", "--full", "--no-dangling", "--no-reflogs" });
        try syncGitExport(.cwd(), temp, 0);
    }
    try Dir.cwd().renamePreserve(temp, .cwd(), path, io());
    var parent = try Dir.cwd().openDir(io(), std.fs.path.dirname(path).?, .{ .iterate = true });
    defer parent.close(io());
    try afs.files.syncDir(parent);
    try afs.lifecycle.syncParent(std.fs.path.dirname(path).?);
    const result = Export{
        .path = if (separate) try fs.join(p.a, path, "work") else path,
        .index_path = if (separate) try fs.join(p.a, path, "index") else "",
        .workspace_id = w.id,
        .root = w.root,
        .index_root = w.index_root,
    };
    try p.db.begin();
    errdefer p.db.rollback();
    try p.db.put("last_export", w.id, result);
    try p.record(request_id, sig, result);
    try p.db.commit();
    return result;
}

/// Once a restore has touched disk, no snapshot edit or cache collector may
/// change its inputs before the retry. Both the original and desired roots
/// stay reachable through the seal until activation publishes a new lease.
fn beginRestore(p: Project, w: Workspace) !void {
    if (w.state == .sealing) return;
    var pending = w;
    pending.state = .sealing;
    try p.db.put("workspace", pending.id, pending);
}

fn checkKept(p: Project, path: Str, files: []const afs.tree.Entry, next: []const afs.tree.Entry) !void {
    for (files) |entry| {
        if (!afs.tree.Entry.matches(entry, afs.tree.find(next, entry.path))) continue;
        const value = try afs.files.read(std.heap.smp_allocator, path, entry.path) orelse return error.RecoveryConflict;
        defer std.heap.smp_allocator.free(value.bytes);
        if (!try afs.journal.matches(p.db, value, entry)) return error.RecoveryConflict;
    }
}

/// A warm suspension never lends the directory to another owner. When the
/// snapshot advances, the two durable trees are the complete redo record.
/// Do not touch an unchanged inode: some compilers record it in their cache.
fn restoreKept(p: Project, w: Workspace, base: afs.git.Base, path: Str, seal: Seal) !usize {
    const old = try afs.tree.list(p.db, seal.kept_root);
    const same = eq(w.root, seal.kept_root);
    const next = if (same) old else try afs.tree.list(p.db, w.root);
    try private.checkTree(p, seal.private_files, w.root);
    try checkKept(p, path, old, next);
    const changes = try afs.journal.diff(p.db, seal.kept_root, w.root);
    var pending: std.ArrayList(afs.journal.Patch) = .empty;
    for (changes) |patch| {
        const current = try afs.files.read(std.heap.smp_allocator, path, patch.path);
        defer if (current) |file| std.heap.smp_allocator.free(file.bytes);
        if (try afs.journal.matches(p.db, current, patch.after)) continue;
        if (!try afs.journal.matches(p.db, current, patch.before)) return error.RecoveryConflict;
        if (current != null) {
            var dir = try fs.parent(path, patch.path, .read);
            defer dir.close(io());
            if (!try afs.files.plainFile(dir, std.fs.path.basename(patch.path), p.db.guard)) return error.RecoveryConflict;
        }
        try pending.append(p.a, patch);
    }
    try afs.journal.preflight(p.db, path, pending.items);
    var bytes: u64 = 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    for (pending.items) |patch| {
        const entry = patch.after orelse continue;
        defer _ = arena.reset(.retain_capacity);
        const content = try entry.read(p.db.withAllocator(arena.allocator()), base);
        if (!try entry.contentMatches(arena.allocator(), content)) return error.CorruptAgenticObject;
        bytes +|= content.len;
    }
    try afs.cache.requireSpace(p, bytes);
    try beginRestore(p, w);
    try private.transfer(p, w.id, path, seal.private_files, .restore);
    for (pending.items) |patch| {
        try afs.files.replaceChecked(p.db, base, path, patch.path, patch.before, patch.after, .{ .before = patch.before_bits, .after = patch.after_bits });
    }
    if (!same) try checkKept(p, path, next, next);
    return if (same) w.cloned_files else 0;
}
