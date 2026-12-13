//! GitHub detail queries run gh outside the actor lock.
const std = @import("std");
const rpc = @import("registry.zig");
const github = @import("../../github/github.zig");

pub const methods = [_]rpc.Method{
    .{ .method = "github.issue.detail", .handle = issueDetail, .blocking = true },
    .{ .method = "github.pr.detail", .handle = prDetail, .blocking = true },
};

fn issueDetail(ctx: *const rpc.Ctx) ![]u8 {
    return detail(ctx, .issue);
}

fn prDetail(ctx: *const rpc.Ctx) ![]u8 {
    return detail(ctx, .pr);
}

fn detail(ctx: *const rpc.Ctx, kind: github.Kind) ![]u8 {
    const p = try ctx.parse(struct {
        ProjectID: []const u8 = "",
        ThreadID: []const u8 = "",
        Path: []const u8 = "",
        Number: u32 = 0,
    });
    defer p.deinit();
    if (p.value.Number == 0) return error.InvalidNumber;

    const d = ctx.daemon;
    const resolved = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        break :blk try d.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
    };
    defer if (resolved) |dir| ctx.a.free(dir);
    const cwd = resolved orelse p.value.Path;
    if (cwd.len == 0) return error.WorkspaceNotFound;
    return github.detailJsonAlloc(ctx.a, cwd, kind, p.value.Number);
}
