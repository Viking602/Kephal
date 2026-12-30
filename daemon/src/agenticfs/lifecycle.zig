//! Explicit host-side release. A normal collect only reclaims unreachable
//! payloads. Changing the set of roots requires a preview of that exact record.
//! External cleanup happens only after the last reference is durably removed
//! or a verified independent copy has been published.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const git = afs.git;
const eq = fs.eq;
const io = fs.io;
const Str = []const u8;
const Dir = std.Io.Dir;
const Project = afs.Project;
const Base = git.Base;

pub const Kind = enum { workspace, checkpoint, candidate, base, detach };
pub const Request = struct { kind: Kind, id: Str, proof: Str = "" };
pub const Result = struct {
    kind: Kind,
    id: Str,
    proof: Str,
    base_id: Str,
    name: Str = "",
    protection: ?git.Protection = null,
    owned_ref: Str = "",
    logical_bytes: u64 = 0,
    committed: bool = false,
    cleanup_pending: bool = false,
    cleanup_error: Str = "",
};

const Pending = struct { old: Base, result: Result };
const Member = struct { path: Str, inode: u64, digest: Str = "" };
const Inventory = struct { inode: u64, entries: []const Member };

fn fileDigest(a: std.mem.Allocator, dir: Dir, name: Str, st: std.Io.File.Stat) !Str {
    if (st.kind != .file or st.nlink != 1) return error.UnrecognizedBaseEntry;
    const file = try dir.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io());
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var bytes: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < st.size) {
        const chunk = bytes[0..@min(bytes.len, st.size - offset)];
        if (try file.readPositionalAll(io(), chunk, offset) != chunk.len) return error.UnrecognizedBaseEntry;
        hasher.update(chunk);
        offset += chunk.len;
    }
    const after = try file.stat(io());
    if (st.inode != after.inode or st.size != after.size or st.ctime.nanoseconds != after.ctime.nanoseconds)
        return error.UnrecognizedBaseEntry;
    return a.dupe(u8, &std.fmt.bytesToHex(hasher.finalResult(), .lower));
}

/// Record the *newly created* bare repository before it first becomes visible.
/// An existing directory is never enrolled by a cleanup request.
pub fn inventory(db: afs.Db, base: Base, stage: Str) !void {
    // Both readers inspect the same private, finished stage. A failed check
    // or manifest walk prevents either the receipt or the repo being published.
    var check = try git.verifyObjects(db.a, stage, base.source.commit);
    defer check.kill(io());
    var entries: std.ArrayList(Member) = .empty;
    var dir = try Dir.cwd().openDir(io(), stage, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io());
    var walker = try dir.walkSelectively(db.a);
    defer walker.deinit();
    while (try walker.next(io())) |item| {
        const path = try db.a.dupe(u8, item.path);
        if (fs.windows) std.mem.replaceScalar(u8, path, '\\', '/');
        try fs.validate(path);
        const st = try item.dir.statFile(io(), item.basename, .{ .follow_symlinks = false });
        const digest = if (st.kind == .directory) blk: {
            try walker.enter(io(), item);
            break :blk "";
        } else try fileDigest(db.a, item.dir, item.basename, st);
        try entries.append(db.a, .{ .path = path, .inode = @intCast(st.inode), .digest = digest });
    }
    if (!(try check.wait(io())).success()) return error.AgenticGitFailed;
    try db.put("base_inventory", base.id, Inventory{ .inode = try fs.inode(stage), .entries = entries.items });
}

fn checkMember(a: std.mem.Allocator, dir: Dir, name: Str, member: Member) !void {
    const st = try dir.statFile(io(), name, .{ .follow_symlinks = false });
    if (st.inode != member.inode) return error.UnrecognizedBaseEntry;
    if (member.digest.len == 0) {
        if (st.kind != .directory) return error.UnrecognizedBaseEntry;
    } else if (!eq(try fileDigest(a, dir, name, st), member.digest)) return error.UnrecognizedBaseEntry;
}

/// The manifest also makes a partial removal resumable. Do not deleteTree()
/// a repository that may since have acquired additional files or refs.
fn checkCopy(db: afs.Db, base: Base, removing: bool) !void {
    const receipt = try db.get(Inventory, "base_inventory", base.id) orelse return error.UnknownBaseOwner;
    const root = try base.repo(db);
    if (removing and !try fs.exists(root)) return;
    if (try fs.inode(root) != receipt.inode) return error.UnknownBaseOwner;
    var known: std.StringHashMapUnmanaged(Member) = .empty;
    for (receipt.entries) |entry| try known.put(db.a, entry.path, entry);
    var dir = try Dir.cwd().openDir(io(), root, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io());
    var walker = try dir.walkSelectively(db.a);
    defer walker.deinit();
    var present: std.ArrayList(Member) = .empty;
    while (try walker.next(io())) |item| {
        const path = try db.a.dupe(u8, item.path);
        if (fs.windows) std.mem.replaceScalar(u8, path, '\\', '/');
        const entry = known.get(path) orelse return error.UnrecognizedBaseEntry;
        try checkMember(db.a, item.dir, item.basename, entry);
        if (entry.digest.len == 0) try walker.enter(io(), item);
        try present.append(db.a, entry);
    }
    if (!removing) {
        if (present.items.len != receipt.entries.len) return error.UnrecognizedBaseEntry;
        return;
    }
    var i = present.items.len;
    while (i != 0) {
        i -= 1;
        const entry = present.items[i];
        var parent = try fs.parent(root, entry.path, .modify);
        defer parent.close(io());
        const name = std.fs.path.basename(entry.path);
        try checkMember(db.a, parent, name, entry);
        if (entry.digest.len == 0) try parent.deleteDir(io(), name) else try parent.deleteFile(io(), name);
    }
    if (try fs.inode(root) != receipt.inode) return error.UnknownBaseOwner;
    try Dir.cwd().deleteDir(io(), root);
    try syncParent(root);
}

pub fn syncParent(path: Str) !void {
    var parent = try Dir.cwd().openDir(io(), std.fs.path.dirname(path) orelse return error.InvalidProjectRoot, .{ .iterate = true, .follow_symlinks = false });
    defer parent.close(io());
    try afs.files.syncDir(parent);
}

fn dropBorrow(db: afs.Db, base: Base) !void {
    // Ref names contain an unguessable owner component and the exact base key.
    // Never follow a symref or remove a ref pointing at somebody else's OID.
    const prefix = "refs/kephal/agenticfs/";
    if (!std.mem.startsWith(u8, base.ref, prefix) or base.ref.len != prefix.len + 33 + base.id.len or
        base.ref[prefix.len + 32] != '/' or !eq(base.ref[prefix.len + 33 ..], base.id) or
        std.mem.indexOfNone(u8, base.ref[prefix.len..][0..32], "0123456789abcdef") != null)
        return error.UnknownBaseOwner;
    const path = base.source.path;
    if (try fs.inode(path) != base.source.inode or try fs.inode(base.source.common_dir) != base.source.common_inode or
        !eq(try git.cmd(db.a, path, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }), base.source.common_dir))
        return error.AgenticBaseUnavailable;
    if ((try git.run(db.a, path, &.{ "symbolic-ref", "-q", base.ref })).exit_code != 1) return error.UnknownBaseOwner;
    const ref = try git.run(db.a, path, &.{ "rev-parse", "-q", "--verify", base.ref });
    if (ref.exit_code == 1) return; // Already released before interruption.
    try base.check(db);
    _ = try git.cmd(db.a, path, &.{ "update-ref", "--no-deref", "-d", base.ref, base.source.commit });
}

fn finish(p: Project, intent: Pending) !void {
    const base = intent.old;
    switch (base.protection) {
        .borrow => try dropBorrow(p.db, base),
        .copy => try checkCopy(p.db, base, true),
        .files, .native => {},
    }
    try p.db.begin();
    errdefer p.db.rollback();
    if (base.protection == .copy) try p.db.remove("base_inventory", base.id);
    try p.db.remove("retiring", base.id);
    try p.db.commit();
}

fn cleanup(p: Project, result: Result) !Result {
    var status = result;
    if (try p.db.get(Pending, "retiring", result.base_id)) |intent| {
        // An old receipt cannot authorize cleanup of a replacement.
        if (eq(intent.result.proof, result.proof)) finish(p, intent) catch |err| {
            status.cleanup_pending = true;
            status.cleanup_error = @errorName(err);
        };
    }
    return status;
}

fn verifyExport(p: Project, w: afs.Workspace, base: Base) !void {
    const saved = try p.db.get(afs.recovery.Export, "last_export", w.id) orelse return error.WorkspaceExportRequired;
    if (!eq(saved.root, w.root) or !eq(saved.index_root, w.index_root) or !eq(saved.workspace_id, w.id) or
        !fs.within(try fs.join(p.a, p.db.root, "exports"), saved.path) or !try fs.exists(saved.path))
        return error.WorkspaceExportRequired;
    // Recheck the exported data in a rolled-back transaction. The exported
    // repository must still contain *both* versions, not just a matching HEAD.
    if (base.protection != .native) _ = try git.cmd(p.a, saved.path, &.{ "fsck", "--full", "--no-dangling", "--no-reflogs" });
    try p.db.begin();
    defer p.db.rollback();
    const check = try afs.files.capture(p.db, base, saved.path, .{ .previous = w.root, .index_root = w.index_root });
    if (!eq(check.root, w.root) or !eq(check.index_root, w.index_root)) return error.WorkspaceExportRequired;
    if (afs.recovery.separateIndex(w, base)) {
        const parent = std.fs.path.dirname(saved.path) orelse return error.WorkspaceExportRequired;
        if (!eq(saved.index_path, try fs.join(p.a, parent, "index")) or !try fs.exists(saved.index_path))
            return error.WorkspaceExportRequired;
        const staged = try afs.files.capture(p.db, base, saved.index_path, .{ .previous = w.index_root, .index_root = w.index_root });
        if (!eq(staged.root, w.index_root)) return error.WorkspaceExportRequired;
    }
}

fn checkWorkspace(p: Project, w: afs.Workspace) !void {
    // A materialized directory may include independent Git-only work, even
    // after sealing. It is deliberately outside this metadata-only operation.
    if (w.state != .snapshot or w.run_inode != 0 or w.git_inode != 0 or
        try p.db.has("seal", w.id) or try p.db.has("cache", w.id) or
        try fs.exists(try afs.checkout.runPath(p, w.id)) or try fs.exists(try afs.checkout.cachePath(p, w)))
        return error.WorkspaceHasPrivateState;
    for (try p.db.keys("binding")) |tid| {
        if (eq((try p.binding(tid)).workspace_id, w.id)) return error.WorkspaceStillBound;
    }
    for (try p.list()) |other| if (eq(other.parent_id, w.id)) return error.WorkspaceHasChildren;
    if ((try afs.maintenance.checkpoints(p, w.id)).len != 0) return error.WorkspaceHasCheckpoints;
    for (try p.db.keys("candidate")) |id| {
        const c = try afs.merge.get(p, id);
        if (eq(c.target.id, w.id) or eq(c.source.id, w.id)) return error.WorkspaceHasCandidates;
    }
    const base = try p.baseOf(w);
    if (base.source.commit.len == 0 or !eq(w.root, base.root) or !eq(w.index_root, base.root)) try verifyExport(p, w, base);
}

fn checkBase(p: Project, base: Base) !void {
    for (try p.list()) |w| if (eq(w.base_id, base.id)) return error.BaseInUse;
    for (try p.db.keys("checkpoint")) |key| {
        const s = (try p.db.get(afs.maintenance.Checkpoint, "checkpoint", key)).?;
        if (eq(s.base_id, base.id)) return error.BaseInUse;
    }
    for (try p.db.keys("candidate")) |key| {
        const c = try afs.merge.get(p, key);
        if (eq(c.base_id, base.id)) return error.BaseInUse;
    }
    if (base.protection == .copy) try checkCopy(p.db, base, false);
}

fn describe(p: Project, req: Request) !Result {
    const db = p.db;
    if (req.id.len == 0 or req.id.len > 64 or std.mem.indexOfNone(u8, req.id, "0123456789abcdef") != null)
        return error.InvalidMaintenanceRequest;
    var result = Result{ .kind = req.kind, .id = req.id, .base_id = "", .proof = "" };
    const revision = switch (req.kind) {
        .workspace => blk: {
            const w = try p.get(req.id);
            try checkWorkspace(p, w);
            result.base_id = w.base_id;
            result.name = w.name;
            break :blk try fs.signature(p.a, w);
        },
        .candidate => blk: {
            const c = try afs.merge.get(p, req.id);
            if (c.source_validation.state == .running or c.candidate_validation.state == .running)
                return error.VerificationInProgress;
            result.base_id = c.base_id;
            break :blk try fs.signature(p.a, c);
        },
        .checkpoint => blk: {
            const pin = try db.get(afs.maintenance.Checkpoint, "checkpoint", req.id) orelse return error.CheckpointNotFound;
            result.name = pin.name;
            result.base_id = pin.base_id;
            break :blk try fs.signature(p.a, pin);
        },
        .base, .detach => blk: {
            const base = try db.get(Base, "base", req.id) orelse return error.AgenticBaseUnavailable;
            if (!eq(base.id, req.id) or try db.has("preparing", base.id)) return error.BaseInUse;
            try base.check(db);
            if (req.kind == .detach and base.protection != .borrow) return error.NotBorrowed;
            if (req.kind == .base) try checkBase(p, base);
            result.base_id = base.id;
            result.protection = base.protection;
            result.owned_ref = if (base.protection == .borrow) base.ref else "";
            result.logical_bytes = base.bytes;
            // Bind approval to this exact incarnation, including a re-created
            // bare repo with the same project and commit.
            const inventory_id = if (base.protection == .copy) (try db.get(Inventory, "base_inventory", base.id)).?.inode else 0;
            break :blk try fs.signature(p.a, .{ base, inventory_id });
        },
    };
    if (try db.has("retiring", result.base_id)) return error.BaseCleanupPending;
    for (try db.keys("journal")) |id| {
        const j = (try db.get(afs.journal.Log, "journal", id)).?;
        if (j.pending() and eq(j.base_id, result.base_id)) return error.WorkspaceRecoveryRequired;
    }
    result.proof = try fs.signature(p.a, .{ "release/v1", p.id, req.kind, req.id, revision });
    return result;
}

fn independent(p: Project, base: Base) !Base {
    try afs.cache.requireSpace(p, base.bytes);
    var copy = base;
    copy.protection = .copy;
    copy.ref = "refs/heads/base";
    if (try fs.exists(try copy.repo(p.db))) {
        try checkCopy(p.db, copy, false);
        try copy.check(p.db);
    } else try git.prepare(p.db, copy);
    _ = try git.cmd(p.a, try copy.repo(p.db), &.{ "fsck", "--full", "--no-dangling", "--no-reflogs", copy.source.commit });
    try syncParent(try copy.repo(p.db));
    return copy;
}

/// Explicit confirmation is not interchangeable between operations, branches,
/// project roots or versions. The caller holds the single project writer lock.
pub fn release(p: Project, req: Request, confirmed: bool, operation: Str) !Result {
    const db = p.db;
    const sig = try fs.signature(p.a, .{ "release", req });
    if (confirmed) {
        if (try p.replay(Result, operation, sig)) |done| return cleanup(p, done);
    }
    if (req.kind == .base or req.kind == .detach) {
        if (try db.get(Pending, "retiring", req.id)) |intent| {
            if (intent.result.kind != req.kind) return error.BaseCleanupPending;
            var status = intent.result;
            status.cleanup_pending = true;
            if (!confirmed) return status;
            if (!eq(req.proof, status.proof)) return error.StaleReleasePreview;
            return cleanup(p, intent.result);
        }
    }
    var result = try describe(p, req);
    if (!confirmed) return result;
    if (req.proof.len == 0 or !eq(req.proof, result.proof)) return error.StaleReleasePreview;
    const base = try db.get(Base, "base", result.base_id) orelse return error.AgenticBaseUnavailable;
    const copy = if (req.kind == .detach) try independent(p, base) else null;
    result.committed = true;
    try db.begin();
    errdefer db.rollback();
    switch (req.kind) {
        .workspace => {
            try db.remove("workspace", req.id);
            try db.remove("last_export", req.id);
            try db.put("released", req.id, true);
        },
        .candidate => {
            const c = try afs.merge.get(p, req.id);
            if (try db.get(Str, "latest_candidate", c.source.id)) |latest| {
                if (eq(latest, req.id)) try db.remove("latest_candidate", c.source.id);
            }
            // The failed-input guard remains even if the preview is forgotten.
            try db.remove("candidate", req.id);
        },
        .checkpoint => try db.remove("checkpoint", req.id),
        .base, .detach => {
            if (copy) |ind| try db.put("base", base.id, ind) else try db.remove("base", base.id);
            if (base.protection == .copy or base.protection == .borrow) try db.put("retiring", base.id, Pending{ .old = base, .result = result });
        },
    }
    try p.record(operation, sig, result);
    try db.commit();
    return cleanup(p, result);
}
