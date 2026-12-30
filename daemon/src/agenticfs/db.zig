//! Separate from the chat database. One owner (including checkpoints) per project,
//! even across daemon instances. Never publish a root before its objects are durable.
const std = @import("std");
const sql = @import("../c_libs.zig").sqlite;
const zstd = @import("shared").zstd;
const chunks = @import("chunks.zig");
const objects = @import("objects.zig");
const Policy = @import("mod.zig").Policy;
const fs = @import("path.zig");
const io = fs.io;
const Str = []const u8;
const A = std.mem.Allocator;
const Db = @This();

a: A,
handle: *sql.Db,
guard: std.Io.File,
root: Str,

pub const object_limit = 64 << 20;

pub fn open(a: A, root: Str) !Db {
    _ = try std.Io.Dir.cwd().createDirPathStatus(io(), root, fs.private_dir);
    return acquire(a, root, false);
}

/// A global inventory must never create a missing project or block a busy one.
pub fn tryExisting(a: A, root: Str) !Db {
    return acquire(a, root, true);
}

fn acquire(a: A, root: Str, existing: bool) !Db {
    _ = try fs.inode(root);
    const cwd = std.Io.Dir.cwd();
    const lock = try fs.join(a, root, "owner.lock");
    const guard = while (true) {
        break cwd.openFile(io(), lock, .{ .mode = .read_write, .follow_symlinks = false, .lock = .exclusive, .lock_nonblocking = existing }) catch |err| {
            if (existing or err != error.FileNotFound) return err;
            break cwd.createFile(io(), lock, .{ .exclusive = true, .lock = .exclusive, .permissions = fs.private_file }) catch |create_err| {
                if (create_err == error.PathAlreadyExists) continue;
                return create_err;
            };
        };
    };
    errdefer guard.close(io());
    const lock_stat = try guard.stat(io());
    if (lock_stat.kind != .file or lock_stat.nlink != 1) return error.InvalidProjectRoot;
    const canonical = try fs.canonical(a, root);
    for ([_]Str{ "agenticfs.sqlite", "agenticfs.sqlite-wal", "agenticfs.sqlite-shm", "agenticfs.sqlite-journal" }) |name| {
        const st = cwd.statFile(io(), try fs.join(a, canonical, name), .{ .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound) continue;
            return err;
        };
        if (st.kind != .file or st.nlink != 1) return error.InvalidProjectRoot;
    }
    const file = try a.dupeSentinel(u8, try fs.join(a, canonical, "agenticfs.sqlite"), 0);
    var opt: ?*sql.Db = null;
    const flags = sql.OPEN_READWRITE | sql.OPEN_NOFOLLOW | sql.OPEN_FULLMUTEX;
    const rc = sql.sqlite3_open_v2(file, &opt, if (existing) flags else flags | sql.OPEN_CREATE, null);
    const handle = opt orelse return error.AgenticStorageUnavailable;
    errdefer _ = sql.sqlite3_close_v2(handle);
    if (rc != sql.OK) return error.AgenticStorageUnavailable;
    const self: Db = .{ .a = a, .handle = handle, .guard = guard, .root = root };
    const version = try self.scalar("PRAGMA user_version");
    if (version > 2 or (existing and version == 0)) return error.UnsupportedAgenticVersion;
    try sql.exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF;");
    if (try self.scalar("PRAGMA synchronous") != 2 or try self.scalar("PRAGMA foreign_keys") != 1 or
        try self.scalar("SELECT count(*) FROM pragma_journal_mode WHERE journal_mode='wal'") != 1 or
        (@import("builtin").os.tag == .macos and try self.scalar("PRAGMA fullfsync") != 1)) return error.DurabilityUnavailable;
    if (version == 0) try sql.exec(handle,
        \\BEGIN IMMEDIATE;
        \\CREATE TABLE records(kind TEXT NOT NULL, id TEXT NOT NULL, value BLOB NOT NULL,
        \\                     PRIMARY KEY(kind,id)) WITHOUT ROWID;
        \\PRAGMA user_version=1;
        \\COMMIT;
    );
    return self;
}

pub fn close(self: Db) void {
    _ = sql.sqlite3_close_v2(self.handle);
    self.guard.close(io());
}

pub fn begin(self: Db) !void {
    try sql.exec(self.handle, "BEGIN IMMEDIATE");
}

/// Set in the same transaction as the first v2 object or merge record. A v1
/// daemon must not collect a root whose new references it cannot enumerate.
pub fn requireV2(self: Db) !void {
    if (try self.scalar("PRAGMA user_version") < 2)
        try sql.exec(self.handle, "PRAGMA user_version=2");
}

pub fn commit(self: Db) !void {
    sql.exec(self.handle, "COMMIT") catch return error.AgenticCommitOutcomeUnknown;
}

pub fn rollback(self: Db) void {
    sql.exec(self.handle, "ROLLBACK") catch {};
}

fn prepare(self: Db, query: Str, args: []const Str) !*sql.Stmt {
    var stmt: ?*sql.Stmt = null;
    if (sql.sqlite3_prepare_v2(self.handle, query.ptr, @intCast(query.len), &stmt, null) != sql.OK)
        return error.AgenticStorageUnavailable;
    const s = stmt orelse return error.AgenticStorageUnavailable;
    errdefer _ = sql.sqlite3_finalize(s);
    for (args, 1..) |arg, idx| try sql.bindText(s, @intCast(idx), arg);
    return s;
}

fn step(s: *sql.Stmt) !bool {
    return switch (sql.sqlite3_step(s)) {
        sql.ROW => true,
        sql.DONE => false,
        13 => error.NoSpaceLeft,
        else => error.AgenticStorageFailed,
    };
}

pub fn scalar(self: Db, query: Str) !i64 {
    const s = try self.prepare(query, &.{});
    defer _ = sql.sqlite3_finalize(s);
    if (!try step(s)) return error.AgenticStorageFailed;
    return sql.sqlite3_column_int64(s, 0);
}

pub fn keys(self: Db, kind: Str) ![]const Str {
    const s = try self.prepare("SELECT id FROM records WHERE kind=? ORDER BY id", &.{kind});
    defer _ = sql.sqlite3_finalize(s);
    var ids: std.ArrayList(Str) = .empty;
    while (try step(s)) try ids.append(self.a, try self.a.dupe(u8, sql.columnSlice(s, 0)));
    return ids.items;
}

pub fn has(self: Db, kind: Str, id: Str) !bool {
    const s = try self.prepare("SELECT 1 FROM records WHERE kind=? AND id=?", &.{ kind, id });
    defer _ = sql.sqlite3_finalize(s);
    return step(s);
}

pub fn bytesUsed(self: Db, kind: Str, id: Str) !u64 {
    const s = try self.prepare("SELECT length(value) FROM records WHERE kind=? AND id=?", &.{ kind, id });
    defer _ = sql.sqlite3_finalize(s);
    if (!try step(s)) return error.MissingAgenticObject;
    return @intCast(sql.sqlite3_column_int64(s, 0));
}

fn bytes(self: Db, kind: Str, id: Str) !?Str {
    const s = try self.prepare("SELECT value FROM records WHERE kind=? AND id=?", &.{ kind, id });
    defer _ = sql.sqlite3_finalize(s);
    if (!try step(s)) return null;
    return try self.a.dupe(u8, sql.columnSlice(s, 0));
}

fn write(self: Db, kind: Str, id: Str, value: Str) !void {
    const s = try self.prepare("INSERT INTO records VALUES(?,?,?) ON CONFLICT(kind,id) DO UPDATE SET value=excluded.value", &.{ kind, id });
    defer _ = sql.sqlite3_finalize(s);
    try sql.bindBlob(s, 3, value);
    _ = try step(s);
}

pub fn remove(self: Db, kind: Str, id: Str) !void {
    const s = try self.prepare("DELETE FROM records WHERE kind=? AND id=?", &.{ kind, id });
    defer _ = sql.sqlite3_finalize(s);
    _ = try step(s);
}

pub fn get(self: Db, comptime T: type, kind: Str, id: Str) !?T {
    const raw = try self.bytes(kind, id) orelse return null;
    if (T == Policy and std.mem.indexOf(u8, raw, "\"enabled\"") != null) {
        // Early builds embedded an enable flag in each project. It carries
        // no authority globally. Keep strict decoding for every other field.
        var data = try std.json.parseFromSliceLeaky(std.json.Value, self.a, raw, .{});
        if (data == .object) _ = data.object.swapRemove("enabled");
        return try std.json.parseFromValueLeaky(T, self.a, data, .{});
    }
    return try std.json.parseFromSliceLeaky(T, self.a, raw, .{});
}

pub fn put(self: Db, kind: Str, id: Str, value: anytype) !void {
    try self.write(kind, id, try std.json.Stringify.valueAlloc(self.a, value, .{}));
}

/// The SQLite handle is serialized. Each worker uses its own scratch allocator.
pub fn withAllocator(self: Db, allocator: A) Db {
    var tmp = self;
    tmp.a = allocator;
    return tmp;
}

pub fn intern(self: Db, kind: Str, raw: Str) !Str {
    if (raw.len > object_limit) return error.AgenticObjectTooLarge;
    const id = try fs.digest(self.a, raw);
    const temp = std.heap.smp_allocator;
    const large = raw.len >= chunks.threshold and fs.eq(kind, "blob");
    if (try self.has(kind, id) or (large and try self.has("manifest", id))) {
        // A digest row alone is not proof that a duplicate is recoverable.
        const existing = try self.withAllocator(temp).object(kind, id);
        defer temp.free(existing);
        if (!fs.eq(raw, existing)) return error.CorruptAgenticObject;
    } else {
        const compressed = try zstd.compressAlloc(temp, raw, 3);
        defer temp.free(compressed);
        if (large and chunks.worthwhile(raw.len, compressed.len) and
            (try self.get(Policy, "meta", "policy") orelse Policy{}).chunk_large_files)
        {
            // Most inserts already belong to a root or journal transaction.
            // Standalone inserts must also publish all parts atomically.
            const own = sql.sqlite3_get_autocommit(self.handle) != 0;
            if (own) try self.begin();
            errdefer if (own) self.rollback();
            const manifest = try chunks.encode(self.withAllocator(temp), raw);
            defer temp.free(manifest);
            try self.write("manifest", id, manifest);
            if (own) try self.commit();
        } else if (fs.eq(kind, "blob") or fs.eq(kind, "chunk")) {
            const segment = try objects.publish(self, compressed);
            try self.requireV2();
            try self.write(kind, id, &objects.locator(&segment, 0, compressed.len, false));
        } else try self.write(kind, id, compressed);
    }
    return id;
}

/// Bulk import writes only compact locators to SQLite. The writer is
/// request-local and never shared by the parallel file readers.
pub const Importer = struct {
    db: Db,
    insert: *sql.Stmt,
    lookup: *sql.Stmt,

    pub fn init(db: Db) !Importer {
        const lookup = try db.prepare("SELECT 1 FROM records WHERE kind IN ('blob','manifest') AND id=? LIMIT 1", &.{});
        errdefer _ = sql.sqlite3_finalize(lookup);
        return .{ .db = db, .lookup = lookup, .insert = try db.prepare("INSERT INTO records VALUES('blob',?,?)", &.{}) };
    }

    pub fn deinit(self: Importer) void {
        _ = sql.sqlite3_finalize(self.lookup);
        _ = sql.sqlite3_finalize(self.insert);
    }

    pub fn exists(self: Importer, id: Str) !bool {
        defer _ = sql.sqlite3_reset(self.lookup);
        try sql.bindText(self.lookup, 1, id);
        if (!try step(self.lookup)) return false;
        const tmp = std.heap.smp_allocator;
        const raw = try self.db.withAllocator(tmp).object("blob", id);
        tmp.free(raw);
        return true;
    }

    pub fn add(self: Importer, id: Str, ref: objects.Locator) !void {
        defer _ = sql.sqlite3_reset(self.insert);
        try sql.bindText(self.insert, 1, id);
        try sql.bindBlob(self.insert, 2, &ref);
        _ = try step(self.insert);
    }
};

pub fn markSegment(self: Db, kind: Str, id: Str, live: *objects.Ids) !void {
    const tmp = std.heap.smp_allocator;
    const value = try self.withAllocator(tmp).bytes(kind, id) orelse return error.MissingAgenticObject;
    defer tmp.free(value);
    if (try objects.Ref.decode(value)) |ref| {
        if (!live.contains(ref.id)) try live.put(self.a, try self.a.dupe(u8, ref.id), {});
    }
}

fn splitObject(self: Db, id: Str, live: ?*chunks.Ids) !Str {
    const data = try self.bytes("manifest", id) orelse return error.MissingAgenticObject;
    defer self.a.free(data);
    return chunks.decode(self, id, data, live);
}

pub fn markChunks(self: Db, id: Str, live: *chunks.Ids) !void {
    _ = try self.splitObject(id, live);
}

pub fn object(self: Db, kind: Str, id: Str) !Str {
    const packed_data = try self.bytes(kind, id) orelse {
        if (fs.eq(kind, "blob")) return self.splitObject(id, null);
        return error.MissingAgenticObject;
    };
    defer self.a.free(packed_data);
    const limit: usize = if (fs.eq(kind, "chunk")) chunks.maximum else object_limit;
    const ref = if (fs.eq(kind, "blob") or fs.eq(kind, "chunk")) try objects.Ref.decode(packed_data) else null;
    const payload = if (ref) |file| file.read(self) catch |err| switch (err) {
        error.FileNotFound => return error.MissingAgenticObject,
        else => return err,
    } else packed_data;
    if (ref != null and ref.?.raw) {
        if (payload.len > limit or !fs.eq(id, &fs.hash(payload))) {
            self.a.free(payload);
            return error.CorruptAgenticObject;
        }
        return payload;
    }
    defer if (ref != null) self.a.free(payload);
    const raw = zstd.decompressAlloc(self.a, payload, limit) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.CorruptAgenticObject,
    };
    errdefer self.a.free(raw);
    if (!fs.eq(id, &fs.hash(raw))) return error.CorruptAgenticObject;
    return raw;
}

pub fn save(self: Db, kind: Str, value: anytype) !Str {
    const raw = try std.json.Stringify.valueAlloc(self.a, value, .{});
    defer self.a.free(raw);
    return self.intern(kind, raw);
}

pub fn load(self: Db, comptime T: type, kind: Str, id: Str) !T {
    return std.json.parseFromSliceLeaky(T, self.a, try self.object(kind, id), .{});
}
