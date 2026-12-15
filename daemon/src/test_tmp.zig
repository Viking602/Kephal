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

/// Returns "<temp dir>/kephal-test-<pid>-<name>". The path does not exist yet.
/// The slice stays valid for the whole process; each `name` has its own buffer.
pub fn path(comptime name: []const u8) []const u8 {
    // The struct must use `name`; else every name gets the same type and one shared buffer.
    const S = struct {
        const key = name;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
    };
    _ = S.key;
    return std.fmt.bufPrint(&S.buf, "{s}{c}kephal-test-{d}-{s}", .{ baseDir(), std.fs.path.sep, pid(), name }) catch
        @panic("test temp path too long");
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
