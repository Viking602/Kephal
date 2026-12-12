//! Project packages and their trust records.
//!
//! A project package is a workflow or node plugin JSON file outside the
//! data-dir catalog: a path that a caller gives, or a file in the project:
//!   <cwd>/.kephal/flows/<id>.json   or  <cwd>/.kephal/flows/<id>/flow.json
//!   <cwd>/.kephal/nodes/<id>.json   or  <cwd>/.kephal/nodes/<id>/node.json
//! A package can contain shell commands, so the engine runs it only when a
//! person confirmed it with `kephal flow trust`. The record keeps the SHA-256
//! of the file. A change to the file after the confirmation makes it untrusted
//! again. Records live in <data_dir>/dag/trust.json:
//!   {"packages":{"<absolute path>":{"hash":"sha256:<hex>","trusted_at":<unix s>}}}
const std = @import("std");
const builtin = @import("builtin");
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;

pub const Kind = catalog.Kind;

pub const State = enum { trusted, untrusted, changed };

const max_package = 8 << 20;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowSec() i64 {
    return std.Io.Clock.real.now(io()).toSeconds();
}

fn subDir(k: Kind) []const u8 {
    return switch (k) {
        .workflows => "flows",
        .nodes => "nodes",
    };
}

fn manifest(k: Kind) []const u8 {
    return switch (k) {
        .workflows => "flow.json",
        .nodes => "node.json",
    };
}

fn isFile(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return false;
    return st.kind == .file;
}

fn isDir(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return false;
    return st.kind == .directory;
}

/// "sha256:<hex>" of the package bytes.
pub fn hashAlloc(a: Allocator, bytes: []const u8) ![]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(d, .lower)});
}

/// The absolute path of the package file that `target` names, or null.
/// A target with a path separator or a ".json" end is a path (relative to cwd).
/// Any other target is an id under <cwd>/.kephal.
pub fn resolveAlloc(a: Allocator, cwd: []const u8, target: []const u8, k: Kind) !?[]u8 {
    if (target.len == 0) return null;
    const is_path = std.mem.indexOfAny(u8, target, "/\\") != null or std.mem.endsWith(u8, target, ".json");
    if (is_path) {
        const p = if (std.fs.path.isAbsolute(target)) try std.fs.path.resolve(a, &.{target}) else blk: {
            if (cwd.len == 0) return null;
            break :blk try std.fs.path.resolve(a, &.{ cwd, target });
        };
        if (isFile(p)) return p;
        defer a.free(p);
        if (isDir(p)) {
            const m = try std.fs.path.join(a, &.{ p, manifest(k) });
            if (isFile(m)) return m;
            a.free(m);
        }
        return null;
    }
    if (cwd.len == 0 or std.mem.indexOf(u8, target, "..") != null) return null;
    const name = try std.fmt.allocPrint(a, "{s}.json", .{target});
    defer a.free(name);
    const flat = try std.fs.path.join(a, &.{ cwd, ".kephal", subDir(k), name });
    if (isFile(flat)) return flat;
    a.free(flat);
    const nested = try std.fs.path.join(a, &.{ cwd, ".kephal", subDir(k), target, manifest(k) });
    if (isFile(nested)) return nested;
    a.free(nested);
    return null;
}

pub fn readAlloc(a: Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(max_package));
}

fn storePathAlloc(a: Allocator, data_dir: []const u8) ![]u8 {
    if (std.mem.eql(u8, data_dir, ":memory:")) return error.NotOnDisk;
    return std.fs.path.join(a, &.{ data_dir, "dag", "trust.json" });
}

const Record = struct { hash: []const u8 = "", trusted_at: i64 = 0 };

/// Parsed trust store. An absent or empty file is an empty store.
const Store = struct {
    arena: std.heap.ArenaAllocator,
    map: std.json.ObjectMap = .empty,

    fn load(a: Allocator, data_dir: []const u8) !Store {
        var s: Store = .{ .arena = .init(a) };
        errdefer s.arena.deinit();
        const aa = s.arena.allocator();
        const path = storePathAlloc(aa, data_dir) catch |e| switch (e) {
            error.NotOnDisk => return s,
            else => return e,
        };
        const raw = std.Io.Dir.cwd().readFileAlloc(io(), path, aa, .limited(max_package)) catch |e| switch (e) {
            error.FileNotFound => return s,
            else => return e,
        };
        if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return s;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, aa, raw, .{ .allocate = .alloc_always });
        if (v == .object) if (v.object.get("packages")) |p| if (p == .object) {
            s.map = p.object;
        };
        return s;
    }

    fn deinit(s: *Store) void {
        s.arena.deinit();
    }

    fn get(s: *const Store, path: []const u8) ?Record {
        const v = s.map.get(path) orelse return null;
        if (v != .object) return null;
        var r: Record = .{};
        if (v.object.get("hash")) |h| if (h == .string) {
            r.hash = h.string;
        };
        if (v.object.get("trusted_at")) |t| if (t == .integer) {
            r.trusted_at = t.integer;
        };
        return r;
    }

    fn save(s: *Store, data_dir: []const u8) !void {
        const aa = s.arena.allocator();
        const path = try storePathAlloc(aa, data_dir);
        try std.Io.Dir.cwd().createDirPath(io(), std.fs.path.dirname(path).?);
        const json = try std.json.Stringify.valueAlloc(aa, .{ .packages = std.json.Value{ .object = s.map } }, .{ .whitespace = .indent_2 });
        const tmp = try std.fmt.allocPrint(aa, "{s}.tmp", .{path});
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = tmp, .data = json, .flags = .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) } });
        try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path, io());
    }
};

/// Trust state of the package at `path` whose content is `bytes`.
pub fn check(a: Allocator, data_dir: []const u8, path: []const u8, bytes: []const u8) !State {
    var s = try Store.load(a, data_dir);
    defer s.deinit();
    const rec = s.get(path) orelse return .untrusted;
    const h = try hashAlloc(a, bytes);
    defer a.free(h);
    return if (std.mem.eql(u8, h, rec.hash)) .trusted else .changed;
}

/// Record (trusted = true) or remove (false) the trust of the package file at
/// the absolute `path`. Returns the recorded hash, or "" after a removal.
pub fn set(a: Allocator, data_dir: []const u8, path: []const u8, trusted: bool) ![]u8 {
    var s = try Store.load(a, data_dir);
    defer s.deinit();
    const aa = s.arena.allocator();
    if (!trusted) {
        _ = s.map.orderedRemove(path);
        try s.save(data_dir);
        return a.dupe(u8, "");
    }
    const bytes = try readAlloc(aa, path);
    const h = try hashAlloc(aa, bytes);
    var rec: std.json.ObjectMap = .empty;
    try rec.put(aa, "hash", .{ .string = h });
    try rec.put(aa, "trusted_at", .{ .integer = nowSec() });
    try s.map.put(aa, try aa.dupe(u8, path), .{ .object = rec });
    try s.save(data_dir);
    return a.dupe(u8, h);
}

const Entry = struct {
    path: []const u8,
    kind: []const u8,
    id: []const u8 = "",
    name: []const u8 = "",
    state: []const u8,
    hash: []const u8 = "",
    trusted_at: i64 = 0,
};

fn kindName(k: Kind) []const u8 {
    return switch (k) {
        .workflows => "flow",
        .nodes => "node",
    };
}

/// {"packages":[...]}: every trust record, plus every package found under
/// <cwd>/.kephal (trusted or not), each once.
pub fn listJsonAlloc(a: Allocator, data_dir: []const u8, cwd: []const u8) ![]u8 {
    var s = try Store.load(a, data_dir);
    defer s.deinit();
    const aa = s.arena.allocator();
    var out: std.ArrayList(Entry) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    if (cwd.len > 0) for ([_]Kind{ .workflows, .nodes }) |k| {
        const dir_path = try std.fs.path.join(aa, &.{ cwd, ".kephal", subDir(k) });
        var dir = std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io());
        var it = dir.iterate();
        while (it.next(io()) catch null) |e| {
            const file_path = switch (e.kind) {
                .file => if (std.mem.endsWith(u8, e.name, ".json")) try std.fs.path.join(aa, &.{ dir_path, e.name }) else continue,
                .directory => try std.fs.path.join(aa, &.{ dir_path, e.name, manifest(k) }),
                else => continue,
            };
            const bytes = readAlloc(aa, file_path) catch continue;
            try seen.put(aa, file_path, {});
            try out.append(aa, try entryOf(aa, &s, k, file_path, bytes));
        }
    };
    var it = s.map.iterator();
    while (it.next()) |kv| {
        if (seen.contains(kv.key_ptr.*)) continue;
        const k: Kind = if (std.mem.endsWith(u8, kv.key_ptr.*, "node.json") or std.mem.indexOf(u8, kv.key_ptr.*, "/.kephal/nodes/") != null) .nodes else .workflows;
        const bytes = readAlloc(aa, kv.key_ptr.*) catch "";
        try out.append(aa, try entryOf(aa, &s, k, kv.key_ptr.*, bytes));
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return std.json.Stringify.valueAlloc(a, .{ .packages = out.items }, .{});
}

fn entryOf(aa: Allocator, s: *const Store, k: Kind, path: []const u8, bytes: []const u8) !Entry {
    const Meta = struct { id: []const u8 = "", name: []const u8 = "" };
    const meta = std.json.parseFromSliceLeaky(Meta, aa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch Meta{};
    var e: Entry = .{ .path = path, .kind = kindName(k), .id = meta.id, .name = meta.name, .state = "untrusted" };
    if (s.get(path)) |rec| {
        e.hash = rec.hash;
        e.trusted_at = rec.trusted_at;
        const h = try hashAlloc(aa, bytes);
        e.state = if (bytes.len > 0 and std.mem.eql(u8, h, rec.hash)) "trusted" else "changed";
    }
    return e;
}

test "trust follows the package content" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io(), ".kephal/flows");
    try tmp.dir.writeFile(io(), .{ .sub_path = ".kephal/flows/p.json", .data = "{\"id\":\"p\"}" });
    const path = (try resolveAlloc(a, root, "p", .workflows)).?;
    defer a.free(path);
    const expected = try std.fs.path.join(a, &.{ root, ".kephal", "flows", "p.json" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, path);
    const same = (try resolveAlloc(a, root, ".kephal/flows/p.json", .workflows)).?;
    defer a.free(same);
    try std.testing.expectEqualStrings(path, same);
    try std.testing.expect((try resolveAlloc(a, root, "missing", .workflows)) == null);

    try std.testing.expectEqual(State.untrusted, try check(a, root, path, "{\"id\":\"p\"}"));
    const h = try set(a, root, path, true);
    defer a.free(h);
    try std.testing.expect(std.mem.startsWith(u8, h, "sha256:"));
    try std.testing.expectEqual(State.trusted, try check(a, root, path, "{\"id\":\"p\"}"));
    try std.testing.expectEqual(State.changed, try check(a, root, path, "{\"id\":\"p\",\"x\":1}"));
    const list = try listJsonAlloc(a, root, root);
    defer a.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"state\":\"trusted\"") != null);
    const gone = try set(a, root, path, false);
    defer a.free(gone);
    try std.testing.expectEqual(State.untrusted, try check(a, root, path, "{\"id\":\"p\"}"));
}
