//! Reachability is decided under the same lock and transaction that publish
//! new roots. A dry run follows exactly the same references as collection.
//! No directory scan, reflog expiry or age heuristic can delete private data.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const eq = fs.eq;
const Project = afs.Project;
const Str = []const u8;
const Ids = std.StringHashMapUnmanaged(void);
const objects = @import("objects.zig");

pub const Checkpoint = struct {
    id: Str,
    name: Str,
    workspace_id: Str,
    base_id: Str,
    root: Str,
    index_root: Str,
    revision: u64,
    created_ms: i64,
};

pub fn pin(p: Project, b: afs.Binding, request: Str, name: Str, new_files: []const Str) !Checkpoint {
    const sig = try fs.signature(p.a, .{ "checkpoint", b, name, new_files });
    if (try p.replay(Checkpoint, request, sig)) |done| return done;
    if (name.len > 255 or std.mem.indexOfAny(u8, name, "\x00\r\n") != null) return error.InvalidWorkspaceName;
    try afs.journal.checkAvailable(p.db, b.workspace_id);
    const w = try afs.checkout.checkpoint(p, b, new_files);
    const saved: Checkpoint = .{
        .id = try fs.newId(p.a),
        .name = name,
        .workspace_id = w.id,
        .base_id = w.base_id,
        .root = w.root,
        .index_root = w.index_root,
        .revision = w.revision,
        .created_ms = afs.nowMs(),
    };
    try p.db.begin();
    errdefer p.db.rollback();
    try p.db.put("checkpoint", saved.id, saved);
    try p.record(request, sig, saved);
    try p.db.commit();
    return saved;
}

pub fn checkpoints(p: Project, owner: Str) ![]const Checkpoint {
    var items: std.ArrayList(Checkpoint) = .empty;
    for (try p.db.keys("checkpoint")) |id| {
        const saved = (try p.db.get(Checkpoint, "checkpoint", id)).?;
        if (eq(saved.workspace_id, owner)) try items.append(p.a, saved);
    }
    return items.items;
}

const Reachable = struct {
    trees: Ids = .empty,
    blobs: Ids = .empty,
    manifests: Ids = .empty,
    chunks: Ids = .empty,
    patches: Ids = .empty,

    fn markEntry(self: *Reachable, db: afs.Db, entry: afs.tree.Entry, depth: usize) anyerror!void {
        if (entry.mode == .directory) return self.markTree(db, entry.id, depth + 1);
        if (entry.blob.len == 0 or self.blobs.contains(entry.blob) or self.manifests.contains(entry.blob)) return;
        if (try db.has("blob", entry.blob)) {
            // A damaged locator may still point at a valid *different*
            // segment. Verify the logical digest before freeing any files.
            const tmp = std.heap.smp_allocator;
            const payload = try db.withAllocator(tmp).object("blob", entry.blob);
            tmp.free(payload);
            try self.blobs.put(db.a, entry.blob, {});
        } else {
            try db.markChunks(entry.blob, &self.chunks);
            try self.manifests.put(db.a, entry.blob, {});
        }
    }

    fn markTree(self: *Reachable, db: afs.Db, id: Str, depth: usize) anyerror!void {
        if (id.len == 0 or depth > 512) return error.CorruptAgenticObject;
        if ((try self.trees.getOrPut(db.a, id)).found_existing) return;
        for (try db.load([]const afs.tree.Entry, "tree", id)) |entry|
            try self.markEntry(db, entry, depth);
    }

    fn markRoots(self: *Reachable, p: Project) !void {
        const db = p.db;
        for (try db.keys("base")) |key| {
            const base = (try db.get(afs.git.Base, "base", key)).?;
            try self.markTree(db, base.root, 0);
        }
        for (try p.list()) |w| {
            if (!try db.has("base", w.base_id)) return error.AgenticBaseUnavailable;
            for ([_]Str{ w.root, w.fork_root, w.index_root }) |root| try self.markTree(db, root, 0);
            for ([_]Str{ w.initial_root, w.main_root, w.main_progress, w.family_progress }) |root| if (root.len > 0) try self.markTree(db, root, 0);
        }
        for (try db.keys("seal")) |key| {
            const seal = (try db.get(afs.recovery.Seal, "seal", key)).?;
            try self.markTree(db, seal.root, 0);
            if (seal.kept_root.len > 0) try self.markTree(db, seal.kept_root, 0);
        }
        for (try db.keys("checkpoint")) |key| {
            const saved = (try db.get(Checkpoint, "checkpoint", key)).?;
            try self.markTree(db, saved.root, 0);
            try self.markTree(db, saved.index_root, 0);
        }
        for (try db.keys("candidate")) |key| {
            const c = try afs.merge.get(p, key);
            for ([_]Str{ c.common_root, c.source.root, c.sourceRoot(), c.source.index, c.target.root, c.target.index, c.merged_root }) |root|
                try self.markTree(db, root, 0);
        }
        for (try db.keys("journal")) |key| {
            const log = (try db.get(afs.journal.Log, "journal", key)).?;
            // Terminal journals no longer offer undo. Retain the outcome and
            // operation id while dropping the payload only after commit.
            if (!log.pending()) continue;
            try self.patches.put(db.a, log.patch_object, {});
            for (try db.load([]const afs.journal.Patch, "patch", log.patch_object)) |change| {
                if (change.before) |e| try self.markEntry(db, e, 0);
                if (change.after) |e| try self.markEntry(db, e, 0);
            }
        }
    }
};

pub const Report = struct {
    dry_run: bool,
    objects: usize = 0,
    live_objects: usize = 0,
    removable_objects: usize = 0,
    packed_bytes: u64 = 0,
    removable_bytes: u64 = 0,
    database_bytes: u64 = 0,
    reusable_page_bytes: u64 = 0,
    cache: afs.cache.Usage = .{},
};

/// Count Zstd frames and chunk manifests. Free SQLite pages are reused by
/// subsequent edits. File length is reported separately from released bytes.
pub fn run(p: Project, collect: bool, compact: bool) !Report {
    if (compact and !collect) return error.InvalidMaintenanceRequest;
    const db = p.db;
    var report: Report = .{ .dry_run = !collect };
    {
        try db.begin();
        errdefer db.rollback();
        var live = Reachable{};
        try live.markRoots(p);
        var segments: objects.Ids = .empty;
        for ([_]Str{ "blob", "chunk" }, [_]*const Ids{ &live.blobs, &live.chunks }) |kind, set| {
            var it = set.keyIterator();
            while (it.next()) |id| try db.markSegment(kind, id.*, &segments);
        }
        const inventory = try objects.inventory(db, &segments);
        report.packed_bytes += inventory.bytes;
        report.removable_bytes += inventory.removable;
        for ([_]Str{ "tree", "blob", "manifest", "chunk", "patch" }, [_]*const Ids{ &live.trees, &live.blobs, &live.manifests, &live.chunks, &live.patches }) |kind, set| {
            for (try db.keys(kind)) |id| {
                const size = try db.bytesUsed(kind, id);
                report.packed_bytes += size;
                report.objects += 1;
                if (set.contains(id)) {
                    report.live_objects += 1;
                    continue;
                }
                report.removable_objects += 1;
                report.removable_bytes += size;
                if (collect) {
                    try db.remove(kind, id);
                    if (eq(kind, "tree")) try db.remove("restricted", id);
                }
            }
        }
        try db.commit();
        if (collect) try inventory.retire(db);
    }
    const page: u64 = @intCast(try db.scalar("PRAGMA page_size"));
    if (compact and try db.scalar("PRAGMA freelist_count") > 0) {
        const pages: u64 = @intCast(try db.scalar("PRAGMA page_count"));
        try afs.cache.requireSpace(p, 2 *| page *| pages);
        try @import("../c_libs.zig").sqlite.exec(db.handle, "VACUUM");
    }
    report.database_bytes = page * @as(u64, @intCast(try db.scalar("PRAGMA page_count")));
    report.reusable_page_bytes = page * @as(u64, @intCast(try db.scalar("PRAGMA freelist_count")));
    report.cache = try afs.cache.inventory(p, collect, true);
    return report;
}
