//! Immutable files below the project store. SQLite contains only a fixed
//! size locator for each payload. A segment must be durable before its
//! locators can commit. Rollbacks can therefore leave unreferenced files.
const std = @import("std");
const fs = @import("path.zig");
const io = fs.io;
const Dir = std.Io.Dir;
const Db = @import("db.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const temp = std.heap.smp_allocator;
const folder = "objects-v2";
const max_size = 80 << 20;
const encoded = "KFO2";
const plain = "KFR2";
pub const Locator = [76]u8;
pub const Ids = std.StringHashMapUnmanaged(void);

pub fn locator(id: Str, offset: usize, length: usize, raw: bool) Locator {
    var bytes: Locator = undefined;
    @memcpy(bytes[0..4], if (raw) plain else encoded);
    @memcpy(bytes[4..68], id);
    std.mem.writeInt(u32, bytes[68..72], @intCast(offset), .little);
    std.mem.writeInt(u32, bytes[72..76], @intCast(length), .little);
    return bytes;
}

fn valid(id: Str) bool {
    return id.len == 64 and std.mem.indexOfNone(u8, id, "0123456789abcdef") == null;
}

pub const Ref = struct {
    id: Str,
    offset: u32,
    length: u32,
    raw: bool,

    /// V1 records are Zstd frames in SQLite. Never interpret their contents
    /// as a filesystem path, even when restoring old checkpoints or journals.
    pub fn decode(bytes: Str) !?Ref {
        const raw = std.mem.startsWith(u8, bytes, plain);
        if (!raw and !std.mem.startsWith(u8, bytes, encoded)) {
            if (std.mem.startsWith(u8, bytes, "\x28\xb5\x2f\xfd")) return null;
            return error.CorruptAgenticObject;
        }
        if (bytes.len != 76 or !valid(bytes[4..68])) return error.CorruptAgenticObject;
        const offset = std.mem.readInt(u32, bytes[68..72], .little);
        const length = std.mem.readInt(u32, bytes[72..76], .little);
        if (offset +| length > max_size or (raw and offset != 0)) return error.CorruptAgenticObject;
        return .{ .id = bytes[4..68], .offset = offset, .length = length, .raw = raw };
    }

    pub fn read(ref: Ref, db: Db) !Str {
        var dir = try open(db, false);
        defer dir.close(io());
        const file = try dir.openFile(io(), ref.id, .{ .follow_symlinks = false, .allow_directory = false });
        defer file.close(io());
        const st = try file.stat(io());
        if (st.kind != .file or st.nlink != 1 or st.size > max_size or st.size < ref.offset + ref.length or
            (ref.raw and st.size != ref.length)) return error.CorruptAgenticObject;
        const bytes = try db.a.alloc(u8, ref.length);
        errdefer db.a.free(bytes);
        if (try file.readPositionalAll(io(), bytes, ref.offset) != bytes.len) return error.CorruptAgenticObject;
        return bytes;
    }
};

pub fn open(db: Db, create: bool) !Dir {
    var root = try Dir.cwd().openDir(io(), db.root, .{ .follow_symlinks = false, .iterate = create });
    defer root.close(io());
    if (create) {
        if (root.createDir(io(), folder, fs.private_dir)) |_| {
            try @import("files.zig").syncDir(root);
        } else |err| if (err != error.PathAlreadyExists) return err;
    }
    return root.openDir(io(), folder, .{ .follow_symlinks = false, .iterate = true });
}

pub fn verify(dir: Dir, name: Str, expected: ?Str) !u64 {
    const st = try dir.statFile(io(), name, .{ .follow_symlinks = false });
    if (st.kind != .file or st.nlink != 1 or st.size > max_size) return error.CorruptAgenticObject;
    const file = try dir.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io());
    const data = try temp.alloc(u8, @intCast(st.size));
    defer temp.free(data);
    if (try file.readPositionalAll(io(), data, 0) != data.len or !fs.eq(&fs.hash(data), name) or
        (expected != null and !fs.eq(data, expected.?))) return error.CorruptAgenticObject;
    const end = try dir.statFile(io(), name, .{ .follow_symlinks = false });
    if (end.inode != st.inode or end.ctime.nanoseconds != st.ctime.nanoseconds) return error.ConcurrentWorkspaceChange;
    return st.size;
}

/// The final name hashes the physical representation. Logical IDs always
/// hash uncompressed bytes. Reusing an orphan requires rechecking its bytes.
pub fn publish(db: Db, frame: Str) ![64]u8 {
    if (frame.len > max_size) return error.AgenticObjectTooLarge;
    const name = fs.hash(frame);
    var dir = try open(db, true);
    defer dir.close(io());
    var output = try dir.createFileAtomic(io(), &name, .{ .replace = false, .permissions = fs.private_file });
    defer output.deinit(io());
    try output.file.writeStreamingAll(io(), frame);
    try output.file.sync(io());
    output.link(io()) catch |err| switch (err) {
        error.PathAlreadyExists => _ = try verify(dir, &name, frame),
        else => return err,
    };
    try @import("files.zig").syncDir(dir);
    return name;
}

pub const Inventory = struct {
    stale: std.ArrayList(Str) = .empty,
    bytes: u64 = 0,
    removable: u64 = 0,

    /// Called after committing the metadata sweep, under the project lock.
    /// Never unlink an unknown file or follow a link during reclamation.
    pub fn retire(self: Inventory, db: Db) !void {
        if (self.stale.items.len == 0) return;
        var dir = try open(db, false);
        defer dir.close(io());
        for (self.stale.items) |name| {
            _ = try verify(dir, name, null);
            try dir.deleteFile(io(), name);
        }
        try @import("files.zig").syncDir(dir);
    }
};

pub fn inventory(db: Db, live: *Ids) !Inventory {
    var dir = open(db, false) catch |err| switch (err) {
        error.FileNotFound => if (live.count() == 0) return .{} else return error.MissingAgenticObject,
        else => return err,
    };
    defer dir.close(io());
    var result = Inventory{};
    var iterator = dir.iterate();
    while (try iterator.next(io())) |entry| {
        if (entry.kind != .file or !valid(entry.name)) continue;
        const size = try verify(dir, entry.name, null);
        result.bytes += size;
        if (!live.remove(entry.name)) {
            result.removable += size;
            try result.stale.append(db.a, try db.a.dupe(u8, entry.name));
        }
    }
    if (live.count() != 0) return error.MissingAgenticObject;
    return result;
}
