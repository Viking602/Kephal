//! Per-process temp paths for tests. Two test runs at the same time (for
//! example two worktrees) must not share a listener lock or a fixture file,
//! so every path has the process id in it and sits under the system temp dir.
const std = @import("std");
const builtin = @import("builtin");

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

fn pid() u32 {
    if (builtin.os.tag == .windows) return GetCurrentProcessId();
    return @intCast(std.c.getpid());
}

/// TMPDIR (TEMP on Windows), else the platform default.
fn baseDir() []const u8 {
    const name = if (builtin.os.tag == .windows) "TEMP" else "TMPDIR";
    const fallback = if (builtin.os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";
    const raw = if (std.c.getenv(name)) |v| std.mem.span(v) else fallback;
    const trimmed = std.mem.trimEnd(u8, raw, "/\\");
    return if (trimmed.len == 0) fallback else trimmed;
}

fn formatPath(buf: []u8, base: []const u8, name: []const u8, suffix: []const u8) ![]u8 {
    return std.fmt.bufPrint(buf, "{s}{c}kephal-test-{d}-{s}{s}", .{ base, std.fs.path.sep, pid(), name, suffix });
}

/// Returns "<temp dir>/kephal-test-<pid>-<name>" without creating it.
/// The slice stays valid for the whole process; each `name` has its own buffer.
pub fn path(comptime name: []const u8) []const u8 {
    // The struct must use `name`; else every name gets the same type and one shared buffer.
    const S = struct {
        const key = name;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
    };
    _ = S.key;
    return formatPath(&S.buf, baseDir(), name, "") catch @panic("test temp path too long");
}

/// Create a private directory and return its physical path for Git and mount
/// tools. The caller removes the tree and frees the returned path.
pub fn createDirAlloc(a: std.mem.Allocator, io: std.Io, comptime name: []const u8) ![:0]u8 {
    return createDirUnder(a, io, baseDir(), name);
}

fn createDirUnder(a: std.mem.Allocator, io: std.Io, base: []const u8, name: []const u8) ![:0]u8 {
    var nonce: [12]u8 = undefined;
    try io.randomSecure(&nonce);
    const suffix = "-" ++ std.fmt.bytesToHex(nonce, .lower);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const scratch = try formatPath(&buf, base, name, suffix);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, scratch, if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700));
    errdefer cwd.deleteTree(io, scratch) catch {};
    return cwd.realPathFileAlloc(io, scratch, a);
}

test "path is unique per process, stable per name and under the temp dir" {
    const p1 = path("unit");
    try std.testing.expectEqualStrings(p1, path("unit"));
    const p2 = path("other");
    try std.testing.expect(std.mem.endsWith(u8, p2, "-other"));
    // A call for another name leaves earlier slices intact.
    try std.testing.expect(std.mem.endsWith(u8, p1, "-unit"));
    try std.testing.expect(std.mem.startsWith(u8, p1, baseDir()));
    var want: [32]u8 = undefined;
    const tail = try std.fmt.bufPrint(&want, "kephal-test-{d}-unit", .{pid()});
    try std.testing.expect(std.mem.endsWith(u8, p1, tail));
}

test "temporary projects use the physical directory beneath a symlinked temp path" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "temp root", .default_dir);
    try tmp.dir.symLink(t.io, "temp root", "logical", .{ .is_directory = true });
    const parent = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(parent);
    const alias = try std.fs.path.join(t.allocator, &.{ parent, "logical" });
    defer t.allocator.free(alias);
    const root = try createDirUnder(t.allocator, t.io, alias, "project");
    defer t.allocator.free(root);
    const physical = try tmp.dir.realPathFileAlloc(t.io, "temp root", t.allocator);
    defer t.allocator.free(physical);
    try t.expectEqualStrings(physical, std.fs.path.dirname(root).?);
    try std.Io.Dir.cwd().access(t.io, root, .{});
}
