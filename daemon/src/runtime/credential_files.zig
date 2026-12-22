//! Names shared by the AGY probe and the ACP profile. Each CLI reads its own
//! format, so keep both names when present and never rename one into the other.
const std = @import("std");
const builtin = @import("builtin");

pub const agy_tokens = [_][]const u8{
    "antigravity-oauth-token-unified",
    "antigravity-oauth-token",
};

/// Mirror a credential into a Kephal-owned scratch profile. A missing source
/// invalidates the previous copy. A transient read error must not look like a
/// logout. Concurrent CLI probes must never see an empty or half-written file.
pub fn mirror(a: std.mem.Allocator, io: std.Io, source: []const u8, target: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const bytes = cwd.readFileAlloc(io, source, a, .limited(256 << 10)) catch |err| switch (err) {
        error.FileNotFound => {
            cwd.deleteFile(io, target) catch |remove_err| if (remove_err != error.FileNotFound) return remove_err;
            return;
        },
        else => return err,
    };
    defer a.free(bytes);
    var tmp = try cwd.createFileAtomic(io, target, .{
        .replace = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.replace(io);
}
