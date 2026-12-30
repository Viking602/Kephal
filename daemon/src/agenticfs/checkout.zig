//! Logical workspaces have no path until activation. Native snapshots have
//! no Git metadata. Legacy checkouts keep their own private Git state.
const std = @import("std");
const afs = @import("mod.zig");
const Project = afs.Project;
const Workspace = afs.Workspace;
const Binding = afs.Binding;
const Db = afs.Db;
const fs = afs.fs;
const git = afs.git;
const tree = afs.tree;
const files = afs.files;
const clone = @import("clone.zig");
const Str = []const u8;
const Dir = std.Io.Dir;
const io = fs.io;
const eq = fs.eq;
const fmt = std.fmt.allocPrint;

pub const Lease = struct {
    binding: Binding,
    path: Str,
    cache: Str,
};

pub fn runPath(p: Project, id: Str) !Str {
    if (id.len != 32 or std.mem.indexOfNone(u8, id, "0123456789abcdef") != null) return error.WorkspaceNotFound;
    return std.fs.path.join(p.a, &.{ p.db.root, "runs", id });
}

pub fn checkedPath(p: Project, w: Workspace) !Str {
    if (!w.onDisk()) return error.WorkspaceNeedsActivation;
    const path = try runPath(p, w.id);
    if (w.format == .native_v2) {
        const id = afs.native.plainIdentity(p.a, path) catch return error.WorkspaceIdentityChanged;
        if (id.inode != w.run_inode or w.git_inode != 0) return error.WorkspaceIdentityChanged;
        return path;
    }
    const gd = try fs.join(p.a, path, ".git");
    if ((fs.inode(path) catch return error.WorkspaceIdentityChanged) != w.run_inode or
        (fs.inode(gd) catch return error.WorkspaceIdentityChanged) != w.git_inode or
        try fs.exists(try fs.join(p.a, gd, "commondir")) or try fs.exists(try fs.join(p.a, gd, "objects/info/alternates")))
        return error.WorkspaceIdentityChanged;
    return path;
}

pub fn cachePath(p: Project, w: Workspace) !Str {
    _ = try runPath(p, w.id);
    return std.fs.path.join(p.a, &.{ p.db.root, "cache", w.id });
}

fn lease(p: Project, w: Workspace, thread: Str) !Lease {
    const b = try p.binding(thread);
    if (!eq(b.workspace_id, w.id) or b.lease_epoch != w.lease_epoch) return error.StaleWorkspaceBinding;
    const path = try checkedPath(p, w);
    const cache = try afs.cache.open(p, w);
    return .{ .binding = b, .path = path, .cache = cache };
}

pub fn activate(p: Project, expected: Binding) !Lease {
    try p.checkBinding(expected);
    try afs.journal.checkAvailable(p.db, expected.workspace_id);
    var w = try p.get(expected.workspace_id);
    if (w.state == .preparing) w = try reconcile(p, w);
    if (w.state == .active) return lease(p, w, expected.thread_id);
    if (w.state == .retained) {
        // Retention never handed this directory to a new owner. A running
        // terminal still belongs to the same lease, including its split panes.
        _ = try checkedPath(p, w);
        w.state = .active;
        w.retained_reason = "";
        try p.db.put("workspace", w.id, w);
        return lease(p, w, expected.thread_id);
    }
    if (w.state == .quarantined) return error.WorkspaceBusy;
    const destination = try runPath(p, w.id);
    if (w.state == .sealing or (w.state == .suspended and w.run_inode != 0)) {
        w.cloned_files = try afs.recovery.restore(p, w);
    } else {
        const tool = if (w.format == .git_v1) git.selectTool(p.a) else null;
        defer if (tool) |batch| batch.restore();
        const base = try p.baseOf(w);
        base.check(p.db) catch return error.AgenticBaseUnavailable;
        try afs.cache.requireSpace(p, base.bytes);
        if (try fs.exists(destination)) return error.WorkspaceBusy;
        const stage = try fmt(p.a, "{s}.preparing-{s}", .{ destination, try fs.newId(p.a) });
        _ = try Dir.cwd().createDirPathStatus(io(), std.fs.path.dirname(stage).?, fs.private_dir);
        try Dir.cwd().createDir(io(), stage, fs.private_dir);
        defer Dir.cwd().deleteTree(io(), stage) catch {};
        const use_clone = (try p.policy()).native_clone;
        w.cloned_files = try populateNative(p.db, base, stage, w.index_root, w.root, use_clone);
        if (use_clone) try clone.privatePacks(p.db, base, stage);
        w.run_inode = try fs.inode(stage);
        w.git_inode = if (w.format == .native_v2) 0 else try fs.inode(try fs.join(p.a, stage, ".git"));
        w.state = .preparing;
        try p.db.put("workspace", w.id, w);
        try Dir.cwd().renamePreserve(stage, .cwd(), destination, io());
        var parent = try Dir.cwd().openDir(io(), std.fs.path.dirname(stage).?, .{ .iterate = true });
        defer parent.close(io());
        try files.syncDir(parent);
    }
    w.state = .active;
    w.kept_sources = false;
    w.retained_reason = "";
    w.lease_epoch += 1;
    try publish(p, w);
    return lease(p, w, expected.thread_id);
}

fn publish(p: Project, w: Workspace) !void {
    try p.db.begin();
    errdefer p.db.rollback();
    try p.db.put("workspace", w.id, w);
    if (w.state == .active) try p.db.remove("seal", w.id);
    try p.renew(w);
    try p.db.commit();
}

/// Activation can be interrupted before or after rename. A foreign directory
/// is never adopted. Until publication the saved root remains authoritative.
fn reconcile(p: Project, old: Workspace) !Workspace {
    var w = old;
    if (!try fs.exists(try runPath(p, w.id))) {
        w.state = .snapshot;
        w.run_inode = 0;
        w.git_inode = 0;
        w.cloned_files = 0;
    } else {
        w.state = .active;
        _ = try checkedPath(p, w);
        w.lease_epoch += 1;
        try publish(p, w);
        return w;
    }
    try p.db.put("workspace", w.id, w);
    return w;
}

pub fn checkpoint(p: Project, expected: Binding, new_files: []const Str) !Workspace {
    try p.checkBinding(expected);
    try afs.journal.checkAvailable(p.db, expected.workspace_id);
    var w = try p.get(expected.workspace_id);
    if (!w.onDisk()) {
        if (w.state == .snapshot or w.state == .suspended) return w;
        return error.WorkspaceBusy;
    }
    const base = try p.baseOf(w);
    const path = try checkedPath(p, w);
    try p.db.begin();
    errdefer p.db.rollback();
    const captured = try files.capture(p.db, base, path, .{ .previous = w.root, .index_root = w.index_root, .new_files = new_files });
    if (captured.identity.git_inode != w.git_inode or captured.identity.common_inode != w.git_inode)
        return error.WorkspaceIdentityChanged;
    if (!eq(w.root, captured.root) or !eq(w.index_root, captured.index_root)) {
        w.root = captured.root;
        w.index_root = captured.index_root;
        w.revision += 1;
        try p.db.put("workspace", w.id, w);
    }
    try p.db.commit();
    return w;
}

pub fn initPrivate(db: Db, base: git.Base, root: Str) !void {
    return initPrivateWithClone(db, base, root, (try db.get(afs.Policy, "meta", "policy") orelse afs.Policy{}).native_clone);
}

fn initPrivateWithClone(db: Db, base: git.Base, root: Str, allow_clone: bool) !void {
    try git.initRepo(db.a, root, base.source.format, false);
    if (base.protection == .files) return;
    if (!allow_clone or !try clone.privateLoose(db, base, root))
        try git.fetch(db.a, root, try base.repo(db), base.source.commit, "refs/kephal/base");
    _ = try git.cmd(db.a, root, &.{ "update-ref", "HEAD", base.source.commit });
    if (try fs.exists(try fs.join(db.a, root, ".git/objects/info/alternates"))) return error.UnsafeAgenticBase;
}

/// Reconstruct a tree in a *private* index, starting at a known Git base.
/// This is also used to synthesize merge inputs. The source index is never opened for writing.
pub fn indexTree(db: Db, base: git.Base, root: Str, index_root: Str) !Str {
    const a = db.a;
    const baseline = if (base.protection == .files) &[_]tree.Entry{} else try tree.list(db, base.root);
    if (base.protection == .files) {
        _ = try git.cmd(a, root, &.{ "read-tree", "--empty" });
    } else {
        _ = try git.cmd(a, root, &.{ "read-tree", base.source.tree });
    }
    const index = try tree.list(db, index_root);
    for (baseline) |entry| {
        if (tree.find(index, entry.path) == null)
            _ = try git.cmd(a, root, &.{ "update-index", "--force-remove", "--", entry.path });
    }
    for (index) |entry| {
        if (tree.Entry.matches(entry, tree.find(baseline, entry.path))) continue;
        if (entry.blob.len != 0) {
            const name = try fmt(a, ".git/agentic-object-{s}", .{try fs.newId(a)});
            const path = try fs.join(a, root, name);
            const out = try Dir.cwd().createFile(io(), path, .{ .exclusive = true, .permissions = fs.private_file });
            defer Dir.cwd().deleteFile(io(), path) catch {};
            {
                defer out.close(io());
                var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer scratch.deinit();
                try out.writeStreamingAll(io(), try entry.read(db.withAllocator(scratch.allocator()), base));
            }
            const oid = try git.cmd(a, root, &.{ "hash-object", "-w", "--no-filters", "--", name });
            if (!eq(oid, entry.id)) return error.CorruptAgenticObject;
        }
        _ = try git.cmd(a, root, &.{ "update-index", "--add", "--cacheinfo", try fmt(a, "{s},{s},{s}", .{ entry.mode.gitMode(), entry.id, entry.path }) });
    }
    return git.cmd(a, root, &.{"write-tree"});
}

pub fn populate(db: Db, base: git.Base, root: Str, index_root: Str, working_root: Str) !void {
    _ = try populateNative(db, base, root, index_root, working_root, false);
}

// Only used inside an unpublished staging directory. All workers finish
// before the caller can rename or remove it. SQLite remains serialized.
const Materialize = struct {
    db: Db,
    base: git.Base,
    root: Str,
    entries: []const tree.Entry,
    can_clone: bool,
    cursor: std.atomic.Value(usize) = .init(0),

    fn run(self: *Materialize) anyerror!usize {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const db = self.db.withAllocator(scratch.allocator());
        var copied: usize = 0;
        while (true) {
            const index = self.cursor.fetchAdd(1, .monotonic);
            if (index >= self.entries.len) return copied;
            const entry = self.entries[index];
            defer _ = scratch.reset(.retain_capacity);
            try tree.authorize(db, entry.path);
            if (self.can_clone and try clone.tracked(db.a, db, self.base, self.root, entry)) {
                // A live copy must never mask a missing or damaged protected frame.
                _ = try entry.read(db, self.base);
                copied += 1;
            } else try files.replace(db, self.base, self.root, entry.path, null, entry);
        }
    }

    fn populateAll(self: *Materialize) !usize {
        var jobs: [6]std.Io.Future(anyerror!usize) = undefined;
        const count = @min(self.entries.len, jobs.len, std.Thread.getCpuCount() catch 1);
        for (jobs[0..count]) |*job| job.* = io().async(run, .{self});
        var failed: ?anyerror = null;
        var copied: usize = 0;
        for (jobs[0..count]) |*job| {
            copied += job.await(io()) catch |err| {
                failed = err;
                continue;
            };
        }
        if (failed) |err| return err;
        return copied;
    }
};

/// Use a plain checkout for verification and exports. A running workspace
/// can save blocks by reflinking unchanged files from the known source.
pub fn populateNative(db: Db, base: git.Base, root: Str, index_root: Str, working_root: Str, allow_clone: bool) !usize {
    if (base.protection == .native) {
        _ = try Dir.cwd().createDirPathStatus(io(), root, fs.private_dir);
        _ = try afs.native.plainIdentity(db.a, root);
        const can_clone = allow_clone and clone.supported and (fs.inode(base.source.path) catch null) == base.source.inode;
        var workers = Materialize{ .db = db, .base = base, .root = root, .entries = try tree.list(db, working_root), .can_clone = can_clone };
        return workers.populateAll();
    }
    try initPrivateWithClone(db, base, root, allow_clone);
    if (base.protection == .files) {
        _ = try indexTree(db, base, root, base.root);
        _ = try git.cmd(db.a, root, &.{ "commit", "-qm", "Imported source snapshot", "--allow-empty" });
    }
    _ = try indexTree(db, base, root, index_root);
    const index = try tree.list(db, index_root);
    const work = try tree.list(db, working_root);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var cloned: usize = 0;
    var pending: std.ArrayList(Str) = .empty;
    const can_clone = allow_clone and clone.supported and base.protection != .files and
        (fs.inode(base.source.path) catch null) == base.source.inode;
    const baseline = if (!can_clone or eq(base.root, index_root)) index else try tree.list(db, base.root);
    for (index) |entry| {
        defer _ = scratch.reset(.retain_capacity);
        // Leave index-only paths staged. Creating them on disk would leave
        // directories in the way when a working file replaces a subtree.
        const current = tree.find(work, entry.path) orelse continue;
        if (can_clone and tree.Entry.matches(entry, current) and tree.Entry.matches(entry, tree.find(baseline, entry.path)) and
            try clone.tracked(scratch.allocator(), db, base, root, entry))
        {
            cloned += 1;
        } else try pending.append(db.a, entry.path);
    }
    if (pending.items.len == index.len) {
        _ = try git.cmd(db.a, root, &.{ "checkout-index", "--all" });
    } else {
        // Bound both argument count and encoded size, including long paths.
        var start: usize = 0;
        while (start < pending.items.len) {
            var end = start;
            var size: usize = 0;
            while (end < pending.items.len and size < 16 * 1024 and end - start < 128) : (end += 1)
                size += pending.items[end].len + 1;
            _ = try git.cmd(db.a, root, try std.mem.concat(db.a, Str, &.{ &.{ "checkout-index", "--" }, pending.items[start..end] }));
            start = end;
        }
    }
    for (work) |entry| {
        const old = tree.find(index, entry.path);
        if (!tree.Entry.matches(old, entry)) try files.replace(db, base, root, entry.path, old, entry);
        defer _ = scratch.reset(.retain_capacity);
        const file = try files.read(scratch.allocator(), root, entry.path) orelse return error.IncompleteCheckout;
        if ((!fs.windows and file.mode != entry.mode) or !eq(entry.id, try git.blobId(scratch.allocator(), file.bytes, base.isSha256())))
            return error.UnsupportedGitFilter;
    }
    return cloned;
}
