//! storage.maintain through the real dispatch path.
const std = @import("std");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;

test "storage.maintain runs a real maintenance pass" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try Subsystems.init(a, "0.2.0-zig", dir, "", &d.store);
    defer subs.deinit();
    subs.attach(d);

    const orphan = "artifacts/cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.json";
    try tmp.dir.createDirPath(io, "artifacts");
    try tmp.dir.writeFile(io, .{ .sub_path = orphan, .data = "{\"x\":1}" });

    const res = try d.dispatchRpc("storage.maintain", "", "{\"PruneNonTaskSnapshots\":true,\"CompactLegacyTimelines\":true,\"RunAutoArchive\":true,\"RunNativeCacheGC\":true}", false);
    defer res.deinit(a);
    const R = struct {
        db: struct { pruned_events: i64 = -1, checkpoint_busy: i64 = -1 } = .{},
        artifacts_deleted: i64 = -1,
        artifacts_freed_bytes: i64 = -1,
        auto_archived_threads: i64 = -1,
    };
    const parsed = try std.json.parseFromSlice(R, a, res.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.artifacts_deleted);
    try std.testing.expectEqual(@as(i64, 7), parsed.value.artifacts_freed_bytes);
    try std.testing.expectEqual(@as(i64, 0), parsed.value.auto_archived_threads);
    try std.testing.expect(parsed.value.db.pruned_events >= 0);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, orphan, .{}));
}
