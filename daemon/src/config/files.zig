//! The daemon actor is the only writer. Each batch uses an arena. The undo
//! journal is durable before publishing any of the new files (manifest last).
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const cwd = std.Io.Dir.cwd;
const journal = "config/.settings-undo.json";
const max_document = 64 << 20;
const max_journal = 256 << 20;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn memory(dir: Str) bool {
    return dir.len == 0 or std.mem.eql(u8, dir, ":memory:");
}

pub fn safeId(id: Str) bool {
    if (id.len == 0 or id.len > 160) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    for ([_]Str{ "con", "prn", "aux", "nul" }) |reserved| if (std.ascii.eqlIgnoreCase(id, reserved)) return false;
    if (id.len == 4 and std.ascii.isDigit(id[3]) and (std.ascii.eqlIgnoreCase(id[0..3], "com") or std.ascii.eqlIgnoreCase(id[0..3], "lpt"))) return false;
    return true;
}

/// Never consume arbitrary file names supplied by a manifest or an undo record.
fn allowed(rel: Str) bool {
    for ([_]Str{ "settings.json", "extensions.json", "config/sandbox.json", "config/runtimes.json" }) |name| {
        if (std.mem.eql(u8, rel, name)) return true;
    }
    for ([_]Str{ "config/providers/", "config/projects/" }) |prefix| {
        if (std.mem.startsWith(u8, rel, prefix) and std.mem.endsWith(u8, rel, ".json") and rel.len > prefix.len + 5)
            return safeId(rel[prefix.len .. rel.len - 5]);
    }
    return false;
}

pub fn path(a: Allocator, dir: Str, rel: Str) !Str {
    var parts = std.mem.splitScalar(u8, rel, '/');
    var p = dir;
    while (parts.next()) |part| {
        p = try std.fs.path.join(a, &.{ p, part });
        const st = cwd().statFile(io(), p, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (st.kind == .sym_link) return error.UnsafeConfigPath;
        if (parts.peek() != null and st.kind != .directory) return error.NotDir;
        if (parts.peek() == null and st.kind != .file) return error.InvalidConfigFile;
    }
    return p;
}

fn atomic(p: Str, data: ?Str) !void {
    const bytes = data orelse {
        cwd().deleteFile(io(), p) catch |err| if (err != error.FileNotFound) return err;
        return;
    };
    var file = try cwd().createFileAtomic(io(), p, .{
        .replace = true,
        .make_path = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.deinit(io());
    try file.file.writeStreamingAll(io(), bytes);
    try file.file.sync(io());
    try file.replace(io());
}

fn read(a: Allocator, dir: Str, rel: Str) !?Str {
    if (memory(dir)) return null;
    const p = try path(a, dir, rel);
    return cwd().readFileAlloc(io(), p, a, .limited(if (std.mem.eql(u8, rel, journal)) max_journal else max_document)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn backup(a: Allocator, rel: Str) !Str {
    return std.fmt.allocPrint(a, "{s}.bak", .{rel});
}

pub fn parse(a: Allocator, raw: Str) !Value {
    const obj = std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidConfigFile,
    };
    if (obj != .object) return error.InvalidConfigFile;
    return obj;
}

const Change = struct { name: Str, bytes: ?Str };

fn publish(a: Allocator, dir: Str, change: Change) !void {
    if (!allowed(change.name)) return error.UnsafeConfigPath;
    try atomic(try path(a, dir, change.name), change.bytes);
    try atomic(try path(a, dir, try backup(a, change.name)), change.bytes);
}

/// Safe to repeat after a crash during rollback. Called only by daemon startup.
pub fn recover(a: Allocator, dir: Str) !void {
    const raw = try read(a, dir, journal) orelse return;
    const undo = try std.json.parseFromSliceLeaky([]const Change, a, raw, .{});
    for (undo) |entry| if (!allowed(entry.name)) return error.UnsafeConfigPath;
    for (undo) |entry| try publish(a, dir, entry);
    try atomic(try path(a, dir, journal), null);
}

pub const Batch = struct {
    a: Allocator,
    dir: Str,
    changes: std.ArrayList(Change) = .empty,
    repair: bool = false,
    // Cache reads only for this transaction. A project file may be edited by
    // both the sandbox and extension projections within one operation.
    originals: std.StringHashMapUnmanaged(?Str) = .empty,

    pub fn original(b: *Batch, rel: Str) !?Str {
        if (b.originals.get(rel)) |entry| return entry;
        const bytes = try read(b.a, b.dir, rel);
        try b.originals.put(b.a, rel, bytes);
        return bytes;
    }

    pub fn document(b: *Batch, rel: Str) !?Value {
        for (b.changes.items) |entry| if (std.mem.eql(u8, entry.name, rel)) {
            // Deletions in progress must not resurrect a section from .bak.
            return if (entry.bytes) |data| try parse(b.a, data) else null;
        };
        const bytes = try b.original(rel);
        if (bytes) |buf| {
            if (parse(b.a, buf)) |v| return v else |err| if (err != error.InvalidConfigFile) return err;
        }
        if (try read(b.a, b.dir, try backup(b.a, rel))) |copy| {
            const v = try parse(b.a, copy);
            std.log.warn("using backup of {s}", .{rel});
            if (b.repair) try b.set(rel, copy);
            // Rollback must restore the readable copy even outside startup.
            try b.originals.put(b.a, rel, copy);
            return v;
        }
        if (bytes != null) return error.InvalidConfigFile;
        return null;
    }

    pub fn required(b: *Batch, rel: Str) !Value {
        return try b.document(rel) orelse error.MissingConfigFile;
    }

    pub fn set(b: *Batch, rel: Str, bytes: ?Str) !void {
        if (!allowed(rel)) return error.UnsafeConfigPath;
        if (bytes) |buf| if (buf.len > max_document) return error.ConfigTooLarge;
        for (b.changes.items) |*entry| if (std.mem.eql(u8, entry.name, rel)) {
            entry.bytes = bytes;
            return;
        };
        const old = try b.original(rel);
        if (old == null) {
            // Deleting a missing primary still has to remove its credential-bearing backup.
            const copy = try read(b.a, b.dir, try backup(b.a, rel));
            if (copy == null and bytes == null) return;
            if (copy != null) try b.originals.put(b.a, rel, copy);
        }
        if (old != null and bytes != null and std.mem.eql(u8, old.?, bytes.?)) return;
        try b.changes.append(b.a, .{ .name = rel, .bytes = bytes });
    }

    pub fn put(b: *Batch, rel: Str, obj: anytype) !void {
        try b.set(rel, try std.json.Stringify.valueAlloc(b.a, obj, .{}));
    }

    pub fn preserveLegacy(b: *Batch, rel: Str) !void {
        const old = try b.original(rel) orelse return;
        const name = try std.fmt.allocPrint(b.a, "{s}.v1.bak", .{rel});
        if (try read(b.a, b.dir, name) == null) try atomic(try path(b.a, b.dir, name), old);
    }

    pub fn commit(b: *Batch) !void {
        if (memory(b.dir) or b.changes.items.len == 0) return;
        if (try read(b.a, b.dir, journal) != null) return error.ConfigRecoveryRequired;
        const undo = try b.a.alloc(Change, b.changes.items.len);
        for (b.changes.items, undo) |entry, *prev| {
            _ = try path(b.a, b.dir, try backup(b.a, entry.name));
            prev.* = .{ .name = entry.name, .bytes = try b.original(entry.name) };
        }
        const bytes = try std.json.Stringify.valueAlloc(b.a, undo, .{});
        if (bytes.len > max_journal) return error.ConfigTooLarge;
        const log = try path(b.a, b.dir, journal);
        try atomic(log, bytes);
        errdefer recover(b.a, b.dir) catch |err| {
            std.log.err("configuration rollback pending: {s}", .{@errorName(err)});
        };
        for (b.changes.items) |entry| try publish(b.a, b.dir, entry);
        try atomic(log, null);
    }
};
