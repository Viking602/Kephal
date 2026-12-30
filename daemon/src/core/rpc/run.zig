//! run.check: a verification command in a session worktree. Port of the
//! "run.check" case of Go internal/app/mutations.go. The check run itself is
//! the task check run of task_life.zig. The other run.* methods are in the
//! actor.
const std = @import("std");
const rpc = @import("registry.zig");
const task_life = @import("../task_life.zig");

pub const methods = [_]rpc.Method{
    .{ .method = "run.check", .handle = runCheck },
};

/// Params: ThreadID, Text (the command). Result: the run, "running" or
/// "queued" when the session is busy.
fn runCheck(ctx: *const rpc.Ctx) ![]u8 {
    const P = struct { ThreadID: []const u8 = "", WorkspaceToken: []const u8 = "", Text: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const thread = std.mem.trim(u8, p.value.ThreadID, " \t\r\n");
    if (!ctx.daemon.pty.bindings.current(thread, p.value.WorkspaceToken)) return error.StaleWorkspaceBinding;
    return task_life.runCheckLocked(ctx.daemon, ctx.a, thread, p.value.Text);
}
