//! Shared code of the `kephal flow`, `kephal dag` and `kephal node` commands:
//! subcommand and flag tables, the argument parser, the daemon client, the
//! exit codes, timeouts, caller environment and signal handling.
//!
//! A command group declares its subcommands as rows of a `[_]Sub` table and
//! the flags of each subcommand as rows of a `[_]Flag` table. The parser uses
//! only these tables, and scripts/parity/zig-cli.awk reads the same tables, so
//! the parity gate sees what the parser accepts. Keep one Sub row per line.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const cli = @import("registry.zig");
const Allocator = std.mem.Allocator;

/// Exit codes of docs/headless-dag-orchestration.md section 9.1.
pub const exit_ok: u8 = 0;
/// Engine failure, bad arguments, or a failed, cancelled or interrupted run.
pub const exit_error: u8 = 1;
/// Handoff: the run waits for a person, or still runs when the wait ends.
pub const exit_waiting: u8 = 2;
/// The run completed with a terminal port outside success_ports.
pub const exit_negative: u8 = 3;

pub const Flag = struct {
    /// Long name, for example "--goal".
    flag: []const u8,
    /// Optional short name, for example "-w".
    short: []const u8 = "",
    /// True when the flag takes a value ("--goal x" or "--goal=x").
    value: bool = false,
    /// True when the flag can occur more than once (--prop).
    many: bool = false,
};

pub const Sub = struct {
    /// "group sub", for example "flow run".
    path: []const u8,
    flags: []const Flag,
    run: *const fn (c: *Call) anyerror!u8,
    /// Positional arguments after the flags, for the usage text.
    args: []const u8 = "",
    min_args: usize = 0,
    max_args: usize = 1,
    help: []const u8 = "",
};

/// Global flags that main.zig reads from any position. The parser skips them.
const global_value_flags = [_][]const u8{ "--data-dir", "--token", "--thread-id" };

pub const Parsed = struct {
    names: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList([]const u8) = .empty,
    positionals: std.ArrayList([]const u8) = .empty,

    pub fn has(p: *const Parsed, flag: []const u8) bool {
        for (p.names.items) |n| if (std.mem.eql(u8, n, flag)) return true;
        return false;
    }

    /// Last value of a value flag, or "".
    pub fn get(p: *const Parsed, flag: []const u8) []const u8 {
        var out: []const u8 = "";
        for (p.names.items, p.values.items) |n, v| if (std.mem.eql(u8, n, flag)) {
            out = v;
        };
        return out;
    }

    /// Positional argument i, or "".
    pub fn arg(p: *const Parsed, i: usize) []const u8 {
        return if (i < p.positionals.items.len) p.positionals.items[i] else "";
    }
};

/// Parse `args` (after the subcommand word) with the flag table of `sub`.
/// Writes the reason to `c.err` and returns error.Usage on a bad argument.
pub fn parse(c: *Call, sub: Sub, args: []const []const u8) !Parsed {
    const a = c.a;
    var p: Parsed = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (std.mem.eql(u8, x, "--")) {
            for (args[i + 1 ..]) |rest| try p.positionals.append(a, rest);
            break;
        }
        if (x.len < 2 or x[0] != '-') {
            try p.positionals.append(a, x);
            continue;
        }
        var global = false;
        for (global_value_flags) |g| if (std.mem.eql(u8, x, g)) {
            global = true;
        };
        if (global) {
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, x, "-h") or std.mem.eql(u8, x, "--help")) {
            try p.names.append(a, "--help");
            try p.values.append(a, "");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, x, '=');
        const name = if (eq) |e| x[0..e] else x;
        const f = for (sub.flags) |f| {
            if (std.mem.eql(u8, name, f.flag) or (f.short.len > 0 and std.mem.eql(u8, name, f.short))) break f;
        } else return c.usage(sub, "unknown flag {s}", .{name});
        var val: []const u8 = "";
        if (f.value) {
            if (eq) |e| {
                val = x[e + 1 ..];
            } else {
                if (i + 1 >= args.len) return c.usage(sub, "{s} requires a value", .{f.flag});
                i += 1;
                val = args[i];
            }
        } else if (eq != null) return c.usage(sub, "{s} takes no value", .{f.flag});
        try p.names.append(a, f.flag);
        try p.values.append(a, val);
    }
    if (p.has("--help")) return p;
    if (p.positionals.items.len < sub.min_args) return c.usage(sub, "missing argument: {s}", .{sub.args});
    if (p.positionals.items.len > sub.max_args) return c.usage(sub, "unexpected argument: {s}", .{p.positionals.items[sub.max_args]});
    return p;
}

/// Run the subcommand of a group. `group` is the word the user typed ("flow"
/// or its alias "dag"); the table paths use the main name.
pub fn dispatchGroup(ctx: *const cli.Ctx, group: []const u8, subs: []const Sub) anyerror!u8 {
    var arena: std.heap.ArenaAllocator = .init(ctx.a);
    defer arena.deinit();
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.File.stderr().writerStreaming(io(), &err_buf);
    var c: Call = .{ .a = arena.allocator(), .ctx = ctx, .out = ctx.out, .err = &err_w.interface };
    defer c.deinit();
    const code = dispatchIn(&c, group, subs) catch |e| switch (e) {
        error.Usage, error.Reported => exit_error,
        else => blk: {
            c.err.print("error: {s}\n", .{@errorName(e)}) catch {};
            break :blk exit_error;
        },
    };
    c.out.flush() catch {};
    c.err.flush() catch {};
    return code;
}

fn dispatchIn(c: *Call, group: []const u8, subs: []const Sub) !u8 {
    const args = c.ctx.args;
    const word: []const u8 = if (args.len > 0) args[0] else "";
    if (word.len == 0 or std.mem.eql(u8, word, "-h") or std.mem.eql(u8, word, "--help") or std.mem.eql(u8, word, "help")) {
        try printGroupUsage(if (word.len == 0) c.err else c.out, group, subs);
        return if (word.len == 0) exit_error else exit_ok;
    }
    for (subs) |sub| {
        const name = sub.path[std.mem.lastIndexOfScalar(u8, sub.path, ' ').? + 1 ..];
        if (!std.mem.eql(u8, name, word)) continue;
        var rest = try c.a.alloc([]const u8, args.len - 1);
        for (args[1..], 0..) |x, i| rest[i] = x;
        c.sub = sub;
        c.p = try parse(c, sub, rest);
        if (c.p.has("--help")) {
            try printSubUsage(c.out, sub);
            return exit_ok;
        }
        return sub.run(c);
    }
    try c.err.print("error: unknown {s} subcommand \"{s}\"\n", .{ group, word });
    try printGroupUsage(c.err, group, subs);
    return exit_error;
}

fn printGroupUsage(w: *std.Io.Writer, group: []const u8, subs: []const Sub) !void {
    try w.print("Usage: kephal {s} <subcommand> [flags]\n\nSubcommands:\n", .{group});
    for (subs) |s| try w.print("  {s} {s}\n      {s}\n", .{ s.path, s.args, s.help });
    try w.writeAll("\nRun \"kephal <group> <subcommand> --help\" for the flags of one subcommand.\n");
}

fn printSubUsage(w: *std.Io.Writer, sub: Sub) !void {
    try w.print("Usage: kephal {s} {s} [flags]\n{s}\n", .{ sub.path, sub.args, sub.help });
    if (sub.flags.len > 0) try w.writeAll("\nFlags:\n");
    for (sub.flags) |f| {
        try w.print("  {s}", .{f.flag});
        if (f.short.len > 0) try w.print(", {s}", .{f.short});
        if (f.value) try w.writeAll(" <value>");
        if (f.many) try w.writeAll(" (repeatable)");
        try w.writeAll("\n");
    }
}

/// One CLI invocation: arena, writers, parsed flags and the daemon client.
pub const Call = struct {
    a: Allocator,
    ctx: *const cli.Ctx,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    sub: Sub = undefined,
    p: Parsed = .{},
    client: ?shared.transport.V2Client = null,

    pub fn deinit(c: *Call) void {
        if (c.client) |*cl| cl.close();
    }

    /// Print a usage error for `sub` and return error.Usage.
    pub fn usage(c: *Call, sub: Sub, comptime fmt: []const u8, args: anytype) error{Usage} {
        c.err.print("error: " ++ fmt ++ "\n", args) catch {};
        c.err.print("usage: kephal {s} {s} [flags] (see --help)\n", .{ sub.path, sub.args }) catch {};
        return error.Usage;
    }

    /// Print an error line and return error.Reported.
    pub fn fail(c: *Call, comptime fmt: []const u8, args: anytype) error{Reported} {
        c.err.print("error: " ++ fmt ++ "\n", args) catch {};
        c.err.flush() catch {};
        return error.Reported;
    }

    /// Call a daemon RPC. Returns the reply body. A daemon error prints a
    /// readable line and returns error.Reported.
    pub fn rpc(c: *Call, method: []const u8, params: anytype) ![]u8 {
        const body = try std.json.Stringify.valueAlloc(c.a, params, .{ .emit_null_optional_fields = false });
        return c.rpcRaw(method, body);
    }

    pub fn rpcRaw(c: *Call, method: []const u8, params_json: []const u8) ![]u8 {
        const cl = try c.connect();
        const reply = cl.call(method, "", params_json, 600_000) catch |e|
            return c.fail("daemon call {s} failed: {s}", .{ method, @errorName(e) });
        defer reply.deinit(cl.allocator);
        if (reply.is_error) {
            const msg = try c.a.dupe(u8, if (shared.frame.V2Error.decode(reply.body)) |e| e.message else |_| reply.body);
            return c.fail("{s}: {s}{s}", .{ method, msg, explain(msg) });
        }
        return c.a.dupe(u8, reply.body);
    }

    fn connect(c: *Call) !*shared.transport.V2Client {
        if (c.client) |*cl| return cl;
        const dir = c.ctx.data_dir;
        c.client = shared.transport.V2Client.connect(c.ctx.a, dir) catch blk: {
            startDaemon(c) catch |e| return c.fail("cannot start the Kephal daemon for {s}: {s}", .{ dir, @errorName(e) });
            var tries: usize = 0;
            while (tries < 100) : (tries += 1) {
                if (shared.transport.V2Client.connect(c.ctx.a, dir)) |cl| break :blk cl else |_| {}
                io().sleep(.fromMilliseconds(100), .awake) catch {};
            }
            return c.fail("the Kephal daemon for {s} did not start (see {s}/logs/daemon.log)", .{ dir, dir });
        };
        return &c.client.?;
    }
};

/// A readable reason for the error names that the dag.* handlers return.
fn explain(name: []const u8) []const u8 {
    const table = [_][2][]const u8{
        .{ "UntrustedProjectPackage", " (a project package runs only after a person trusts it: kephal flow trust <flow|path>)" },
        .{ "PackageChangedAfterTrust", " (the package file changed after the trust confirmation: run kephal flow trust again)" },
        .{ "IsolationUnavailable", " (--require-isolation: the workflow has a shell, agent or judge node, and the engine runs nodes on the host without a node sandbox)" },
        .{ "NestingTooDeep", " (a DAG node can start runs only up to KEPHAL_DAG_DEPTH 4)" },
        .{ "NotFound", " (no such run, node, workflow or package)" },
        .{ "InvalidState", " (the run is not in a state that allows this action)" },
        .{ "InvalidParams", " (the daemon refused the parameters)" },
        .{ "Busy", " (a node process of the run is still exiting; try again)" },
    };
    for (table) |t| if (std.mem.eql(u8, t[0], name)) return t[1];
    return "";
}

/// Start `kephal daemon` for the data dir as a detached process. Its output
/// goes to <data_dir>/logs/daemon.log.
fn startDaemon(c: *Call) !void {
    const a = c.a;
    const dir = c.ctx.data_dir;
    const logs = try std.fs.path.join(a, &.{ dir, "logs" });
    try std.Io.Dir.cwd().createDirPath(io(), logs);
    const log_path = try std.fs.path.join(a, &.{ logs, "daemon.log" });
    const log = try std.Io.Dir.cwd().createFile(io(), log_path, .{ .truncate = false });
    defer log.close(io());
    var threaded = std.Io.Threaded.init(a, .{ .environ = .{ .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    _ = try std.process.spawn(threaded.io(), .{
        .argv = &.{ c.ctx.self_exe, "daemon", "--data-dir", dir },
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
        .pgid = if (builtin.os.tag == .windows) null else 0,
    });
}

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn env(name: [:0]const u8) []const u8 {
    if (builtin.os.tag == .windows) return "";
    const v = std.c.getenv(name) orelse return "";
    return std.mem.trim(u8, std.mem.span(v), " \t\r\n");
}

pub fn isTty(f: std.Io.File) bool {
    return f.isTty(io()) catch false;
}

/// Absolute form of `p` (the process cwd when empty).
pub fn absPath(a: Allocator, p: []const u8) ![]const u8 {
    const cwd: []const u8 = try std.Io.Dir.cwd().realPathFileAlloc(io(), ".", a);
    if (p.len == 0) return cwd;
    return std.fs.path.resolve(a, &.{ cwd, p });
}

// -- timeouts (docs section 9.1) -----------------------------------------------

pub const Timeouts = struct {
    /// Total wait in ms. 0 means no limit.
    wait_ms: i64,
    /// Seconds a human gate may wait before the CLI hands off: -1 no limit, 0 at once.
    human_sec: i64,
};

/// Defaults: stdout is a TTY (a person) -> no limits; else wait 100 s, human 5 min.
/// KEPHAL_WAIT_TIMEOUT and KEPHAL_HUMAN_TIMEOUT override the defaults; flags
/// override both.
pub fn resolveTimeouts(c: *Call, stdout_tty: bool, wait_flag: []const u8, human_flag: []const u8) !Timeouts {
    var t: Timeouts = if (stdout_tty) .{ .wait_ms = 0, .human_sec = -1 } else .{ .wait_ms = 100_000, .human_sec = 300 };
    const w = if (wait_flag.len > 0) wait_flag else env("KEPHAL_WAIT_TIMEOUT");
    if (w.len > 0) {
        const d = parseDuration(w, true) orelse return c.fail("invalid wait timeout \"{s}\" (use 100s, 5m, 0 or infinite)", .{w});
        t.wait_ms = if (d < 0) 0 else d;
    }
    const h = if (human_flag.len > 0) human_flag else env("KEPHAL_HUMAN_TIMEOUT");
    if (h.len > 0) {
        const d = parseDuration(h, false) orelse return c.fail("invalid human timeout \"{s}\" (use 5m, 0s or infinite)", .{h});
        t.human_sec = if (d < 0) -1 else @divTrunc(d + 999, 1000);
    }
    return t;
}

/// Milliseconds of "100s", "5m", "2h", "1500ms" or plain seconds. -1 means no
/// limit ("infinite", "inf", "none", "-1"; and "0" when zero_is_infinite).
pub fn parseDuration(raw: []const u8, zero_is_infinite: bool) ?i64 {
    const s = std.mem.trim(u8, raw, " \t");
    for ([_][]const u8{ "infinite", "inf", "unlimited", "none", "-1" }) |w| if (std.ascii.eqlIgnoreCase(s, w)) return -1;
    var i: usize = 0;
    var total: i64 = 0;
    var any = false;
    while (i < s.len) {
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == start) return null;
        const n = std.fmt.parseInt(i64, s[start..i], 10) catch return null;
        const ustart = i;
        while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
        const unit = s[ustart..i];
        const mul: i64 = if (unit.len == 0 or std.mem.eql(u8, unit, "s")) 1000 else if (std.mem.eql(u8, unit, "ms")) 1 else if (std.mem.eql(u8, unit, "m")) 60_000 else if (std.mem.eql(u8, unit, "h")) 3_600_000 else return null;
        total += n * mul;
        any = true;
    }
    if (!any) return null;
    if (total == 0 and zero_is_infinite) return -1;
    return total;
}

// -- caller environment ---------------------------------------------------------

/// The agent CLI that runs this command, from its environment, or "".
pub fn callerAgent() []const u8 {
    const named = env("KEPHAL_CALLER_AGENT");
    if (named.len > 0) return named;
    if (env("CLAUDECODE").len > 0 or env("CLAUDE_CODE_ENTRYPOINT").len > 0) return "claude";
    if (env("CODEX_THREAD_ID").len > 0 or env("CODEX_SANDBOX").len > 0) return "codex";
    if (env("ANTIGRAVITY_CLI").len > 0 or env("GEMINI_CLI").len > 0) return "agy";
    if (env("PI_CODING_AGENT_DIR").len > 0) return "pi";
    return "";
}

/// Depth for a new run: KEPHAL_DAG_DEPTH + 1 (1 outside a DAG node).
pub fn nextDepth() i64 {
    const raw = env("KEPHAL_DAG_DEPTH");
    const n = std.fmt.parseInt(i64, raw, 10) catch 0;
    return @max(n, 0) + 1;
}

// -- signals ----------------------------------------------------------------------

/// Set by SIGINT, SIGTERM or SIGHUP during a wait. The run goes on in the
/// daemon: only `kephal flow cancel` cancels a run.
pub var interrupted: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

/// Catch SIGINT, SIGTERM and SIGHUP so that a wait ends with a handoff (exit 2)
/// instead of a kill. On Windows, Ctrl+C ends the process; the run goes on.
pub fn catchSignals() void {
    if (builtin.os.tag == .windows) return;
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.HUP, &act, null);
}

test "parse durations" {
    try std.testing.expectEqual(@as(?i64, 100_000), parseDuration("100s", true));
    try std.testing.expectEqual(@as(?i64, 300_000), parseDuration("5m", false));
    try std.testing.expectEqual(@as(?i64, 90_000), parseDuration("1m30s", false));
    try std.testing.expectEqual(@as(?i64, 1500), parseDuration("1500ms", false));
    try std.testing.expectEqual(@as(?i64, 7000), parseDuration("7", false));
    try std.testing.expectEqual(@as(?i64, -1), parseDuration("0", true));
    try std.testing.expectEqual(@as(?i64, 0), parseDuration("0s", false));
    try std.testing.expectEqual(@as(?i64, -1), parseDuration("infinite", false));
    try std.testing.expectEqual(@as(?i64, null), parseDuration("5x", false));
    try std.testing.expectEqual(@as(?i64, null), parseDuration("", false));
}
