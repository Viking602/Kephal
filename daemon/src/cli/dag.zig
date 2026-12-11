//! `kephal dag`: the alias of `kephal flow` (docs section 9.1).
const cli = @import("registry.zig");
const flow = @import("flow.zig");

pub const commands = [_]cli.Command{
    .{ .command = "dag", .run = flow.run },
};
