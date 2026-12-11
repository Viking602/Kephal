//! dag.* RPC methods (workflow DAG studio and runs).
const std = @import("std");
const rpc = @import("registry.zig");

pub const methods = [_]rpc.Method{
    .{ .method = "dag.studio.get", .handle = studioGet },
    .{ .method = "dag.run.list", .handle = runList },
};

fn studioGet(ctx: *const rpc.Ctx) anyerror![]u8 {
    return ctx.a.dupe(u8, "{\"workflow\":{},\"workflows\":[],\"nodes\":[]}");
}

fn runList(ctx: *const rpc.Ctx) anyerror![]u8 {
    return ctx.a.dupe(u8, "{\"runs\":[]}");
}

test "rpc seam: methods registered only in core/rpc/dag.zig answer through Daemon.dispatchRpc" {
    const actor = @import("../actor.zig");
    const router = @import("../router.zig");
    const a = std.testing.allocator;
    const d = try actor.Daemon.init(a, ":memory:", "test", "release:1:2", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try router.Subsystems.init(a, "test", ":memory:", "", &d.store);
    defer subs.deinit();
    subs.attach(d);

    const cases = [_][2][]const u8{
        .{ "dag.studio.get", "{\"workflow\":{},\"workflows\":[],\"nodes\":[]}" },
        .{ "dag.run.list", "{\"runs\":[]}" },
    };
    for (cases) |c| {
        try std.testing.expect(rpc.find(c[0]) != null);
        const res = try d.dispatchRpc(c[0], "", "{}", false);
        defer res.deinit(a);
        try std.testing.expectEqualStrings(c[1], res.body);
    }
    try std.testing.expectError(error.MethodNotFound, d.dispatchRpc("dag.no_such_method", "", "{}", false));
}
test {
    _ = @import("../../dag/model.zig");
    _ = @import("../../dag/sched.zig");
    _ = @import("../../dag/catalog.zig");
}
