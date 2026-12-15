//! Saved workflows and node plugins. The store has no table for them (the
//! schema gate shows 22 of 22 tables), so they live as JSON files:
//!   <data_dir>/dag/workflows/<hex(id)>.json
//!   <data_dir>/dag/nodes/<hex(id)>.json
//! The file name is the hex of the id because the GUI uses the display name
//! as the id of a new workflow (gui/src/desktop/actions.zig:1355).
//! The Go daemon layout is read too: <data_dir>/workflows/<id>/flow.json,
//! <data_dir>/nodes/<id>/node.json and the flat <data_dir>/<workflows|nodes>/<id>.json.
//! A ":memory:" data dir (tests) has no catalog: lists are empty and saves fail.
const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    workflows,
    nodes,
    fn dirName(k: Kind) []const u8 {
        return switch (k) {
            .workflows => "workflows",
            .nodes => "nodes",
        };
    }
    /// The JSON file of a Go package directory.
    fn packageFile(k: Kind) []const u8 {
        return switch (k) {
            .workflows => "flow.json",
            .nodes => "node.json",
        };
    }
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn dirPathAlloc(a: Allocator, data_dir: []const u8, k: Kind) ![]u8 {
    if (std.mem.eql(u8, data_dir, ":memory:")) return error.NotOnDisk;
    return std.fs.path.join(a, &.{ data_dir, "dag", k.dirName() });
}

fn filePathAlloc(a: Allocator, data_dir: []const u8, k: Kind, id: []const u8) ![]u8 {
    if (!model.validId(id)) return error.InvalidParams;
    const dir = try dirPathAlloc(a, data_dir, k);
    defer a.free(dir);
    const hex = try a.alloc(u8, id.len * 2);
    defer a.free(hex);
    const digits = "0123456789abcdef";
    for (id, 0..) |c, i| {
        hex[i * 2] = digits[c >> 4];
        hex[i * 2 + 1] = digits[c & 15];
    }
    const name = try std.fmt.allocPrint(a, "{s}.json", .{hex});
    defer a.free(name);
    return std.fs.path.join(a, &.{ dir, name });
}

pub fn loadAlloc(a: Allocator, data_dir: []const u8, k: Kind, id: []const u8) !?[]u8 {
    const path = filePathAlloc(a, data_dir, k, id) catch |e| switch (e) {
        error.NotOnDisk, error.InvalidParams => return null,
        else => return e,
    };
    defer a.free(path);
    if (std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(8 << 20))) |raw| {
        return raw;
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }
    // Fallback to the Go daemon layout: <data_dir>/<workflows|nodes>/<id>/<flow|node>.json,
    // then <data_dir>/<workflows|nodes>/<id>.json.
    if (std.mem.indexOfAny(u8, id, "/\\") == null and !std.mem.eql(u8, id, "..") and !std.mem.eql(u8, id, ".")) {
        const package_path = try std.fs.path.join(a, &.{ data_dir, k.dirName(), id, k.packageFile() });
        defer a.free(package_path);
        if (std.Io.Dir.cwd().readFileAlloc(io(), package_path, a, .limited(8 << 20))) |raw| {
            return raw;
        } else |e| switch (e) {
            error.FileNotFound, error.NotDir => {},
            else => return e,
        }
        const legacy_name = try std.fmt.allocPrint(a, "{s}.json", .{id});
        defer a.free(legacy_name);
        const legacy_path = try std.fs.path.join(a, &.{ data_dir, k.dirName(), legacy_name });
        defer a.free(legacy_path);
        return std.Io.Dir.cwd().readFileAlloc(io(), legacy_path, a, .limited(8 << 20)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }
    return null;
}

pub fn save(a: Allocator, data_dir: []const u8, k: Kind, id: []const u8, json: []const u8) !void {
    const dir = try dirPathAlloc(a, data_dir, k);
    defer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    const path = try filePathAlloc(a, data_dir, k, id);
    defer a.free(path);
    const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
    defer a.free(tmp);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = tmp, .data = json });
    try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path, io());
}

pub fn delete(a: Allocator, data_dir: []const u8, k: Kind, id: []const u8) !void {
    const path = try filePathAlloc(a, data_dir, k, id);
    defer a.free(path);
    std.Io.Dir.cwd().deleteFile(io(), path) catch |e| switch (e) {
        error.FileNotFound => return error.NotFound,
        else => return e,
    };
}

/// Appends every <name>.json file of dir_path and, for the Go package layout,
/// every <name>/<flow|node>.json, sorted by name.
fn appendJsonDir(a: Allocator, dir_path: []const u8, k: Kind, out: *std.ArrayList([]u8)) !void {
    var dir = std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return,
        else => return e,
    };
    defer dir.close(io());
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        if (entry.kind == .directory) {
            try names.append(a, try std.fs.path.join(a, &.{ entry.name, k.packageFile() }));
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    for (names.items) |n| {
        const raw = dir.readFileAlloc(io(), n, a, .limited(8 << 20)) catch continue;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '{') {
            a.free(raw);
            continue;
        }
        try out.append(a, raw);
    }
}

/// Raw JSON texts of every saved entry, sorted by file name for a stable order.
pub fn listAlloc(a: Allocator, data_dir: []const u8, k: Kind) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |x| a.free(x);
        out.deinit(a);
    }
    const dir_path = dirPathAlloc(a, data_dir, k) catch |e| switch (e) {
        error.NotOnDisk => return out.toOwnedSlice(a),
        else => return e,
    };
    defer a.free(dir_path);
    try appendJsonDir(a, dir_path, k, &out);
    // The Go layout stays readable after the first save in the new layout. A saved
    // entry wins over a Go entry with the same id.
    const legacy_dir = try std.fs.path.join(a, &.{ data_dir, k.dirName() });
    defer a.free(legacy_dir);
    const saved = out.items.len;
    try appendJsonDir(a, legacy_dir, k, &out);
    var i = saved;
    while (i < out.items.len) {
        const id = idOf(a, out.items[i]);
        defer if (id) |x| a.free(x);
        const dup = for (out.items[0..i]) |prev| {
            const prev_id = idOf(a, prev) orelse continue;
            defer a.free(prev_id);
            if (id != null and std.mem.eql(u8, prev_id, id.?)) break true;
        } else false;
        if (dup) {
            a.free(out.orderedRemove(i));
        } else i += 1;
    }
    return out.toOwnedSlice(a);
}

fn idOf(a: Allocator, raw: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(struct { id: []const u8 = "" }, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    return a.dupe(u8, parsed.value.id) catch null;
}

pub fn freeList(a: Allocator, list: [][]u8) void {
    for (list) |x| a.free(x);
    a.free(list);
}

test "catalog save, list, load and delete through files" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(root);
    try save(a, root, .workflows, "My Flow", "{\"id\":\"My Flow\"}");
    try save(a, root, .workflows, "b", "{\"id\":\"b\"}");
    const list = try listAlloc(a, root, .workflows);
    defer freeList(a, list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    const one = (try loadAlloc(a, root, .workflows, "My Flow")).?;
    defer a.free(one);
    try std.testing.expectEqualStrings("{\"id\":\"My Flow\"}", one);
    try delete(a, root, .workflows, "My Flow");
    try std.testing.expect((try loadAlloc(a, root, .workflows, "My Flow")) == null);
    try std.testing.expectError(error.NotFound, delete(a, root, .workflows, "My Flow"));
    const mem = try listAlloc(a, ":memory:", .nodes);
    defer freeList(a, mem);
    try std.testing.expectEqual(@as(usize, 0), mem.len);
}

test "catalog lists and loads the Go package layout next to saved entries" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(root);
    // The layout that the Go daemon wrote (~/.kephal/workflows/<id>/flow.json, nodes/<id>/node.json).
    try tmp.dir.createDirPath(io(), "workflows/go_flow");
    try tmp.dir.writeFile(io(), .{ .sub_path = "workflows/go_flow/flow.json", .data = "{\"id\":\"go_flow\"}" });
    try tmp.dir.writeFile(io(), .{ .sub_path = "workflows/go_flow/flow.json.bak-1", .data = "{\"id\":\"stale\"}" });
    try tmp.dir.writeFile(io(), .{ .sub_path = "workflows/flat.json", .data = "{\"id\":\"flat\"}" });
    try tmp.dir.createDirPath(io(), "nodes/go_node");
    try tmp.dir.writeFile(io(), .{ .sub_path = "nodes/go_node/node.json", .data = "{\"id\":\"go_node\"}" });

    const flows = try listAlloc(a, root, .workflows);
    defer freeList(a, flows);
    try std.testing.expectEqual(@as(usize, 2), flows.len);
    try std.testing.expectEqualStrings("{\"id\":\"flat\"}", flows[0]);
    try std.testing.expectEqualStrings("{\"id\":\"go_flow\"}", flows[1]);
    const nodes = try listAlloc(a, root, .nodes);
    defer freeList(a, nodes);
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    const one = (try loadAlloc(a, root, .workflows, "go_flow")).?;
    defer a.free(one);
    try std.testing.expectEqualStrings("{\"id\":\"go_flow\"}", one);

    // A save in the new layout keeps the Go entries listed, and the saved copy wins.
    try save(a, root, .workflows, "go_flow", "{\"id\":\"go_flow\",\"name\":\"new\"}");
    const after = try listAlloc(a, root, .workflows);
    defer freeList(a, after);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqualStrings("{\"id\":\"go_flow\",\"name\":\"new\"}", after[0]);
    try std.testing.expectEqualStrings("{\"id\":\"flat\"}", after[1]);
}
