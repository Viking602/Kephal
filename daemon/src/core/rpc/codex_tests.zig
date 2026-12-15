//! Tests of codex.quota.reset through the real dispatch path with a fake app server.
const std = @import("std");
const builtin = @import("builtin");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const reset = @import("../../runtime/codex_quota_reset.zig");

const Env = struct {
    tmp: std.testing.TmpDir,
    dir: [:0]u8,
    d: *Daemon,
    subs: *Subsystems,

    fn create(a: std.mem.Allocator, outcome: []const u8) !Env {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
        errdefer a.free(dir);
        const exe = try reset.writeFakeAppServerAlloc(a, io, dir, outcome);
        defer a.free(exe);
        const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", dir);
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);

        a.free(d.settings_json);
        d.settings_json = try std.fmt.allocPrint(a, "{{\"runtimes\":{{\"codex\":{{\"executable\":\"{s}\"}}}}}}", .{exe});
        a.free(d.probe_json);
        d.probe_json = try a.dupe(u8,
            \\{"codex":{"ID":"codex","Available":true,
            \\"Account":{"logged_in":true,"auth_method":"chatgpt","email":"Reset@Example.test","workspace":"Personal"},
            \\"Quota":{"buckets":[{"id":"codex:secondary","label":"Weekly","window_minutes":10080,"used_percent":74}],"reset_credits":1,"reset_credits_known":true}}}
        );
        return .{ .tmp = tmp, .dir = dir, .d = d, .subs = subs };
    }

    fn destroy(env: *Env, a: std.mem.Allocator) void {
        env.subs.deinit();
        env.d.deinit();
        a.free(env.dir);
        env.tmp.cleanup();
    }
};

const params =
    \\{"email":" reset@example.test ","workspace":"Personal","idempotency_key":"one-reset-key"}
;

test "codex.quota.reset spends the credit and replaces the cached usage and balance" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try Env.create(a, "reset");
    defer env.destroy(a);

    const res = try env.d.dispatchRpc("codex.quota.reset", "cmd-reset-1", params, false);
    defer res.deinit(a);
    const got = try std.json.parseFromSlice(std.json.Value, a, res.body, .{});
    defer got.deinit();
    try std.testing.expectEqualStrings("reset", got.value.object.get("outcome").?.string);
    const quota = got.value.object.get("quota").?.object;
    try std.testing.expectEqual(@as(i64, 0), quota.get("reset_credits").?.integer);
    try std.testing.expect(quota.get("reset_credits_known").?.bool);

    // The probe cache holds the merged usage of the same account.
    const cache = try std.json.parseFromSlice(std.json.Value, a, env.d.probe_json, .{});
    defer cache.deinit();
    const cached = cache.value.object.get("codex").?.object.get("Quota").?.object;
    try std.testing.expectEqual(@as(i64, 0), cached.get("reset_credits").?.integer);
    const bucket = cached.get("buckets").?.array.items[0].object;
    try std.testing.expectEqualStrings("codex:secondary", bucket.get("id").?.string);
    const used = bucket.get("used_percent").?;
    try std.testing.expectEqual(@as(f64, 0), if (used == .float) used.float else @as(f64, @floatFromInt(used.integer)));
    try std.testing.expectEqual(@as(i64, 10080), bucket.get("window_minutes").?.integer);
}

test "codex.quota.reset keeps the cache when the signed-in account changed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try Env.create(a, "accountChanged");
    defer env.destroy(a);
    const before = try a.dupe(u8, env.d.probe_json);
    defer a.free(before);

    const res = try env.d.dispatchRpc("codex.quota.reset", "", params, false);
    defer res.deinit(a);
    try std.testing.expectEqualStrings("{\"outcome\":\"accountChanged\"}", res.body);
    try std.testing.expectEqualStrings(before, env.d.probe_json);
}

test "codex.quota.reset rejects a request without a valid idempotency key" {
    const a = std.testing.allocator;
    var env = try Env.create(a, "reset");
    defer env.destroy(a);
    try std.testing.expectError(error.InvalidParams, env.d.dispatchRpc("codex.quota.reset", "", "{\"email\":\"reset@example.test\",\"idempotency_key\":\"short\"}", false));
}
