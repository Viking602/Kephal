//! CLI command registry. Each file in cli/ owns one subcommand (ping.zig owns
//! `kephal ping`) and exports `pub const commands = [_]Command{ ... }`.
//! `main` calls `dispatch` after it parses the global flags (args.global_value_flags and
//! args.global_bool_flags), so a command registered here needs no edit in main.zig.
const std = @import("std");
pub const args = @import("args.zig");

pub const Ctx = struct {
    a: std.mem.Allocator,
    self_exe: []const u8,
    /// Resolved data directory (--data-dir, KEPHAL_DATA_DIR or the default).
    data_dir: []const u8,
    /// --token value, or "".
    token: []const u8,
    /// --thread-id value, or "".
    thread_id: []const u8,
    /// --command-id value, or "". The daemon stores one receipt per ID, so a retried mutation runs once.
    command_id: []const u8 = "",
    /// Arguments after the command name, flags included.
    args: []const [:0]const u8,
    /// Standard output. Tests pass a std.Io.Writer.Allocating.
    out: *std.Io.Writer,
};

/// `run` returns the process exit code (0 for success).
pub const Command = struct { command: []const u8, run: *const fn (ctx: *const Ctx) anyerror!u8 };

/// Add one line per new command file.
const files = .{
    @import("ping.zig"),
    @import("hook_shim.zig"),
    @import("guard_desktop_input.zig"),
    @import("ctl.zig"),
    @import("workspace.zig"),
    @import("relay.zig"),
    @import("tailnet.zig"),
    @import("history.zig"),
    @import("flow.zig"),
    @import("dag.zig"),
    @import("node.zig"),
    @import("fingerprint.zig"),
};

pub const commands: []const Command = &collect();

/// Runs `cmd` when a command file registers it. Returns false for unknown names.
/// A non-zero exit code flushes `ctx.out` and ends the process with that code.
pub fn dispatch(cmd: []const u8, ctx: *const Ctx) !bool {
    for (commands) |c| if (std.mem.eql(u8, c.command, cmd)) {
        const code = try c.run(ctx);
        if (code != 0) {
            ctx.out.flush() catch {};
            std.process.exit(code);
        }
        return true;
    };
    return false;
}

fn count() usize {
    var n: usize = 0;
    inline for (files) |f| n += f.commands.len;
    return n;
}

fn collect() [count()]Command {
    var out: [count()]Command = undefined;
    var i: usize = 0;
    inline for (files) |f| for (f.commands) |c| {
        for (out[0..i]) |prev| if (std.mem.eql(u8, prev.command, c.command))
            @compileError("CLI command registered twice: " ++ c.command);
        out[i] = c;
        i += 1;
    };
    return out;
}

test {
    inline for (files) |f| _ = f;
    _ = args;
    _ = @import("e2e.zig");
}
