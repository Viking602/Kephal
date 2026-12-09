//! Hybrid Mermaid sidecar renderer cache:
//! Fast native Zig GPU handles flowchart/sequence diagrams directly;
//! remaining 12+ Mermaid diagram types (class, state, er, gantt, pie, gitGraph,
//! mindmap, timeline, xychart, C4, quadrant, sankey) cache rendered HiDPI PNGs
//! by `(source_hash, dark)` in `<dataDir>/mermaid-cache/` and leverage the
//! bundled CEF sidecar when available.
const std = @import("std");

pub const Cache = struct {
    a: std.mem.Allocator,
    io: std.Io,
    dir: []u8,
    paths: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    pending: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn init(a: std.mem.Allocator, io: std.Io, data_dir: []const u8) !Cache {
        const dir = if (data_dir.len > 0)
            try std.fs.path.join(a, &.{ data_dir, "mermaid-cache" })
        else
            try a.dupe(u8, "");
        if (dir.len > 0) std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        return .{ .a = a, .io = io, .dir = dir };
    }

    pub fn deinit(self: *Cache) void {
        var it = self.paths.valueIterator();
        while (it.next()) |v| self.a.free(v.*);
        self.paths.deinit(self.a);
        self.pending.deinit(self.a);
        self.a.free(self.dir);
    }

    pub fn keyFor(source: []const u8, dark: bool) u64 {
        return std.hash.Wyhash.hash(if (dark) 0x4d45524d01 else 0x4d45524d00, source);
    }

    pub fn lookup(self: *Cache, source: []const u8, dark: bool) ?[]const u8 {
        const k = keyFor(source, dark);
        if (self.paths.get(k)) |p| return p;
        if (self.dir.len == 0) return null;
        const name = std.fmt.allocPrint(self.a, "{x}.png", .{k}) catch return null;
        defer self.a.free(name);
        const full = std.fs.path.join(self.a, &.{ self.dir, name }) catch return null;
        if (std.Io.Dir.cwd().statFile(self.io, full, .{})) |_| {
            self.paths.put(self.a, k, full) catch {
                self.a.free(full);
                return null;
            };
            return full;
        } else |_| {
            self.a.free(full);
            return null;
        }
    }

    pub fn storePng(self: *Cache, source: []const u8, dark: bool, png_bytes: []const u8) ![]const u8 {
        if (self.dir.len == 0) return error.CacheDisabled;
        const k = keyFor(source, dark);
        const name = try std.fmt.allocPrint(self.a, "{x}.png", .{k});
        defer self.a.free(name);
        const full = try std.fs.path.join(self.a, &.{ self.dir, name });
        errdefer self.a.free(full);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = png_bytes });
        const gop = try self.paths.getOrPut(self.a, k);
        if (gop.found_existing) self.a.free(gop.value_ptr.*);
        gop.value_ptr.* = full;
        _ = self.pending.remove(k);
        return full;
    }

    pub fn markPending(self: *Cache, source: []const u8, dark: bool) bool {
        const k = keyFor(source, dark);
        if (self.pending.contains(k)) return false;
        self.pending.put(self.a, k, {}) catch return false;
        return true;
    }
};
