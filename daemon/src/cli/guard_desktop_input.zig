//! `kephal guard-desktop-input`: the PreToolUse hook that blocks shell-synthesized
//! keyboard and mouse input. Go materializes it into agent hook configs as
//! `guard-desktop-input --runtime <rt> --enabled=<bool>`.
//! Go reference: internal/cli/commands.go runGuardDesktopInput, internal/cua/guard.go.
const std = @import("std");
const cli = @import("registry.zig");
const args = @import("args.zig");
const guard = @import("../cua/guard.zig");
const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "guard-desktop-input", .run = run },
};

pub const subs = [_]args.Sub{
    .{ .path = "guard-desktop-input", .flags = &guard_flags, .run = cmdGuard, .max_args = std.math.maxInt(usize), .errors = .go_flag, .usage = usage, .interspersed = false, .go_help = true, .help = "Block shell desktop input in a PreToolUse hook." },
};

pub const guard_flags = [_]Flag{
    .{ .flag = "--runtime", .value = true },
    .{ .flag = "--enabled" },
};

/// Go flag.PrintDefaults of the guard-desktop-input flag set.
const usage =
    "Usage of guard-desktop-input:\n" ++
    "  -enabled\n" ++
    "    \twhether kephal_computer is currently enabled\n" ++
    "  -runtime string\n" ++
    "    \tagent runtime id (claude, codex, agy, pi, dim)";

/// Go reads at most 1 MiB of hook payload.
const max_payload = 1 << 20;

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.runSub(ctx, subs[0], ctx.args);
}

fn cmdGuard(c: *args.Call) anyerror!u8 {
    var buf: [64 * 1024]u8 = undefined;
    var r = std.Io.File.stdin().readerStreaming(args.io(), &buf);
    var payload: std.ArrayList(u8) = .empty;
    r.interface.appendRemaining(c.a, &payload, .limited(max_payload)) catch |e| switch (e) {
        error.StreamTooLong, error.ReadFailed => {},
        else => |x| return x,
    };
    return guard.runHook(c.a, c.p.get("--runtime"), c.p.has("--enabled"), payload.items, c.out, c.err);
}

test {
    _ = guard;
}
test "e2e: guard-desktop-input blocks shell desktop input per runtime" {
    const e2e = @import("e2e.zig");
    var env = try e2e.Env.init(std.testing.allocator);
    defer env.deinit();
    const bad = "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"xdotool type hello\"}}";
    var claude = try env.run(&.{ "guard-desktop-input", "--runtime", "claude", "--enabled=true" }, bad);
    defer claude.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 2), claude.code);
    try std.testing.expectEqualStrings(comptime guard.denialReason(true) ++ "\n", claude.stderr);

    var agy = try env.run(&.{ "guard-desktop-input", "--runtime", "agy", "--enabled=false" }, bad);
    defer agy.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 0), agy.code);
    try std.testing.expect(std.mem.startsWith(u8, agy.stdout, "{\"decision\":\"deny\",\"reason\":\"SHELL_DESKTOP_INPUT_NOT_ALLOWED: desktop automation is currently disabled"));

    var ok = try env.run(&.{ "guard-desktop-input", "--runtime", "codex" }, "{\"tool_input\":{\"command\":\"go test ./...\"}}");
    defer ok.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 0), ok.code);
    try std.testing.expectEqualStrings("", ok.stdout);

    var bad_bool = try env.run(&.{ "guard-desktop-input", "--enabled=maybe" }, null);
    defer bad_bool.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 1), bad_bool.code);
    try std.testing.expectEqualStrings("invalid boolean value \"maybe\" for -enabled: parse error\n" ++ usage ++ "\n", bad_bool.stderr);
}
