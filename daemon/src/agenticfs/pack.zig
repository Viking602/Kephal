//! Build an independent shallow base from exact object IDs. Workers receive
//! only object IDs from the authorized tree, never revision expressions or
//! filenames. They share no refs or writable files with the source repository.
const std = @import("std");
const git = @import("git.zig");
const fs = @import("path.zig");
const Db = @import("db.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const io = fs.io;
const Dir = std.Io.Dir;
const max_workers = 6;
const max_clone_entries = 4096;
pub const min_bytes = 8 << 20;

pub const Object = struct {
    id: Str,
    bytes: u64,

    fn larger(_: void, x: Object, y: Object) bool {
        if (x.bytes != y.bytes) return x.bytes > y.bytes;
        return std.mem.lessThan(u8, x.id, y.id);
    }
};

const Batch = struct {
    ids: std.ArrayList(u8) = .empty,
    weight: u64 = 0,

    fn add(self: *Batch, a: A, id: Str, bytes: u64) !void {
        try self.ids.appendSlice(a, id);
        try self.ids.append(a, '\n');
        self.weight += @max(bytes, 1);
    }
};

pub const Plan = struct {
    source_objects: Str,
    batches: []const Batch,
    clone_ids: []const Str = &.{},

    /// A process-local read path is used only by the pack writers. The ref
    /// update, repack and full fsck all run without it. Nothing in the final
    /// repository depends on a live project, its refs, or its object store.
    pub fn write(self: Plan, db: Db, stage: Str, base: git.Base) !void {
        const cloned = try cloneSubset(db, self.source_objects, stage, self.clone_ids);
        if (!cloned) try self.compress(db.a, stage);
        try installTip(db.a, stage, base.source.commit, base.ref);
        if (!cloned and self.batches.len > 1) {
            // Keep a single pack eligible for the checkout's byte-verified CoW.
            const threads = try std.fmt.allocPrint(db.a, "--threads={d}", .{self.batches.len});
            _ = try git.cmd(db.a, stage, &.{ "repack", "-a", "-d", "-q", "--no-write-bitmap-index", threads });
        }
    }

    fn compress(self: Plan, a: A, stage: Str) !void {
        // Reuse available compressed objects and deltas. Searching for new
        // deltas among anonymous IDs can compare unrelated large files.
        var command = try git.invocation(a, &.{
            "pack-objects", "-q", "--threads=1", "--window=0", "--delta-base-offset", try fs.join(a, stage, "objects/pack/pack"),
        });
        try command.env.put("GIT_ALTERNATE_OBJECT_DIRECTORIES", self.source_objects);
        var children: [max_workers]std.process.Child = undefined;
        var started: usize = 0;
        defer for (children[0..started]) |*child| child.kill(io());
        for (self.batches) |batch| {
            const child = &children[started];
            child.* = try std.process.spawn(io(), .{
                .argv = command.argv,
                .environ_map = &command.env,
                .cwd = .{ .path = stage },
                .stdin = .pipe,
                .stdout = .ignore,
                .stderr = .ignore,
                .create_no_window = true,
            });
            started += 1;
            const input = child.stdin.?;
            try input.writeStreamingAll(io(), batch.ids.items);
            input.close(io());
            child.stdin = null;
        }
        for (children[0..started]) |*child| {
            if (!(try child.wait(io())).eql(.success)) return error.AgenticGitFailed;
        }
    }
};

/// A repository can have both loose and packed objects. Clone only the
/// authorized loose files and copy the rest by exact ID in a single pack.
/// False means the stage is still clean and the caller can fall back.
pub fn cloneSubset(db: Db, source: Str, stage: Str, ids: []const Str) !bool {
    const clone = @import("clone.zig");
    if (!clone.supported or ids.len == 0 or ids.len > max_clone_entries + 2 or
        std.mem.indexOfScalar(u8, source, std.fs.path.delimiter) != null) return false;
    var loose: std.ArrayList(Str) = .empty;
    var rest: Batch = .{};
    for (ids) |id| {
        if (!git.oidValid(id)) return error.InvalidGitTree;
        const path = try std.fs.path.join(db.a, &.{ source, id[0..2], id[2..] });
        if (fs.exists(path) catch return false) {
            try loose.append(db.a, id);
        } else try rest.add(db.a, id, 0);
    }
    if (!try clone.looseObjects(db, source, stage, loose.items)) return false;
    if (rest.ids.items.len != 0) {
        const plan = Plan{ .source_objects = source, .batches = &.{rest} };
        try plan.compress(db.a, stage);
    }
    return true;
}

pub fn installTip(a: A, stage: Str, commit: Str, ref: Str) !void {
    // Exactly one commit is included, even when HEAD is a merge commit.
    // Set the boundary before Git traverses its (intentionally absent) parents.
    var dir = try Dir.cwd().openDir(io(), stage, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io());
    {
        const shallow = try dir.createFile(io(), "shallow", .{ .exclusive = true, .permissions = fs.private_file });
        defer shallow.close(io());
        try shallow.writeStreamingAll(io(), try std.fmt.allocPrint(a, "{s}\n", .{commit}));
        try shallow.sync(io());
    }
    try @import("files.zig").syncDir(dir);
    _ = try git.cmd(a, stage, &.{ "update-ref", "--no-deref", ref, commit });
}

/// Use the original shallow fetch for small bases and for source paths that
/// cannot be represented as a single alternate. No alternate is persisted.
pub fn planCopy(db: Db, base: git.Base, objects: []Object, headroom: u64, native_clone: bool) !?Plan {
    if (base.protection != .copy or base.bytes < min_bytes or objects.len < 2) return null;
    const a = db.a;
    const src = try fs.join(a, base.source.common_dir, "objects");
    if (std.mem.indexOfScalar(u8, src, std.fs.path.delimiter) != null) return null;
    // Preserve tree order to match Git's pack order on subsequent checkouts.
    // Equal subtrees and repeated blobs must be copied only once.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var unique: std.ArrayList(Object) = .empty;
    var bytes: u64 = 0;
    for (objects) |obj| {
        if (obj.id.len != base.source.commit.len or !git.oidValid(obj.id)) return error.InvalidGitTree;
        if ((try seen.getOrPut(a, obj.id)).found_existing) continue;
        try unique.append(a, obj);
        bytes += obj.bytes;
    }
    if (bytes < min_bytes) return null;
    const n = @min(16, unique.items.len);
    var loose: usize = 0;
    for (0..n) |i| {
        const id = unique.items[i * unique.items.len / n].id;
        const path = try std.fs.path.join(a, &.{ src, id[0..2], id[2..] });
        if (fs.exists(path) catch return null) loose += 1;
    }
    const clone_ids = if (native_clone and unique.items.len <= max_clone_entries and @import("clone.zig").supported) blk: {
        const ids = try a.alloc(Str, unique.items.len + 2);
        ids[0] = base.source.commit;
        ids[1] = base.source.tree;
        for (unique.items, ids[2..]) |obj, *id| id.* = obj.id;
        break :blk ids;
    } else &[_]Str{};
    // Already-packed objects can go straight to one pack. Give Git only exact
    // hashes, without --revs, so neither parents nor other refs are traversed.
    if (loose * 2 < n) {
        const batch = try a.create(Batch);
        batch.* = .{};
        try batch.add(a, base.source.commit, 0);
        try batch.add(a, base.source.tree, 0);
        for (unique.items) |obj| try batch.add(a, obj.id, obj.bytes);
        return .{ .source_objects = src, .batches = batch[0..1], .clone_ids = clone_ids };
    }
    // Parallel compression needs room for both intermediate and final packs.
    const count: usize = @intCast(@min(std.Thread.getCpuCount() catch 1, max_workers, 1 + bytes / (4 << 20)));
    if (headroom < bytes +| (4 << 20) or count < 2) return null;
    std.mem.sortUnstable(Object, unique.items, {}, Object.larger);
    if (clone_ids.len == 0 and bytes - unique.items[0].bytes < min_bytes / 2) return null;
    const batches = try a.alloc(Batch, @min(count, unique.items.len));
    @memset(batches, .{});
    for (unique.items) |obj| {
        var next = &batches[0];
        for (batches[1..]) |*batch| {
            if (batch.weight < next.weight) next = batch;
        }
        try next.add(a, obj.id, obj.bytes);
    }
    try batches[0].add(a, base.source.tree, 0);
    try batches[0].add(a, base.source.commit, 0);
    return .{ .source_objects = src, .batches = batches, .clone_ids = clone_ids };
}
