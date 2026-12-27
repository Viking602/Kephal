//! Grant access to managed attachments of the active user request only.
//! Neither the page nor MCP parameters supply a host path.
const std = @import("std");
const S = []const u8;
const Allocator = std.mem.Allocator;

const Source = struct {
    id: S = "",
    name: S = "",
    path: S = "",
    sizeBytes: i64 = 0,
};
const Run = struct {
    State: S = "",
    ThreadID: S = "",
    Attachments: []const Source = &.{},
};

pub const Item = struct { id: S, name: S, size_bytes: u64 };
pub const Available = struct {
    metadata: []const Item = &.{},
    paths: []const S = &.{},

    pub fn path(self: Available, id: S) !S {
        var found: ?S = null;
        for (self.metadata, self.paths) |item, p| {
            if (!std.mem.eql(u8, id, item.id)) continue;
            if (found != null) return error.AttachmentNotAvailable;
            found = p;
        }
        return found orelse error.AttachmentNotAvailable;
    }
};

/// All allocations belong to the short-lived RPC arena. Check the enclosing
/// directory and the resolved file, including symlinks and Windows junctions.
pub fn resolve(a: Allocator, data_dir: S, thread_id: S, run_json: S) !Available {
    if (thread_id.len == 0 or data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return .{};
    const run = try std.json.parseFromSliceLeaky(Run, a, run_json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (!std.mem.eql(u8, run.ThreadID, thread_id) or !std.mem.eql(u8, run.State, "running") or run.Attachments.len == 0) return .{};
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    const root = try std.fs.path.join(a, &.{ data_dir, "attachments" });
    const real_root = cwd.realPathFileAlloc(io, root, a) catch return .{};
    const real_data = cwd.realPathFileAlloc(io, data_dir, a) catch return .{};
    if (!std.mem.eql(u8, std.fs.path.dirname(real_root) orelse return .{}, real_data)) return .{};
    var items: std.ArrayList(Item) = .empty;
    var paths: std.ArrayList(S) = .empty;
    for (run.Attachments) |att| {
        if (att.id.len == 0 or att.id.len > 128 or att.path.len == 0 or
            std.mem.indexOfAny(u8, att.id, "/\\:\x00") != null) continue;
        if (!std.mem.eql(u8, std.fs.path.dirname(att.path) orelse continue, root)) continue;
        const leaf = std.fs.path.basename(att.path);
        if (std.mem.indexOfAny(u8, leaf, ":\x00") != null or !std.mem.eql(u8, std.fs.path.stem(leaf), att.id)) continue;
        const real = cwd.realPathFileAlloc(io, att.path, a) catch continue;
        if (!std.mem.eql(u8, std.fs.path.dirname(real) orelse continue, real_root)) continue;
        if (!std.mem.eql(u8, std.fs.path.basename(real), leaf)) continue;
        const stat = cwd.statFile(io, real, .{}) catch continue;
        if (stat.kind != .file or stat.size > 50 << 20 or (att.sizeBytes > 0 and att.sizeBytes != stat.size)) continue;
        try items.append(a, .{ .id = att.id, .name = std.fs.path.basename(att.name), .size_bytes = stat.size });
        try paths.append(a, real);
    }
    return .{ .metadata = items.items, .paths = paths.items };
}
