//! `kephal dag`: the alias of `kephal flow` (docs section 9.1).
const cli = @import("registry.zig");
const args = @import("args.zig");
const flow = @import("flow.zig");

pub const commands = [_]cli.Command{
    .{ .command = "dag", .run = run },
};

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.dispatchGroup(ctx, "dag", &flow.subs);
}
