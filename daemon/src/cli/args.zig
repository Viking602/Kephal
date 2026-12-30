//! Shared code of the `kephal flow`, `kephal dag` and `kephal node` commands:
//! subcommand and flag tables, the argument parser, the daemon client, the
//! exit codes, timeouts, caller environment and signal handling.
//!
//! A command group declares its subcommands as rows of a `[_]Sub` table and
//! the flags of each subcommand as rows of a `[_]Flag` table. The parser uses
//! only these tables, and scripts/parity/zig-cli.awk reads the same tables, so
//! the parity gate sees what the parser accepts. Keep one Sub row per line.
//!
//! Commands outside a group (`kephal ctl`, `kephal history`) run one Sub with runSub.
//! A Sub can ask for Go CLI error text (Sub.errors), so ported commands keep the
//! messages and exit codes of the Go reference. The second half of this file holds the
//! daemon helpers of those commands: one RPC, ping, wait, spawn and --exit-with-parent.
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
    /// Error text of parse for this Sub.
    errors: Errors = .kephal,
    /// The Go usage line, printed by the Go error styles.
    usage: []const u8 = "",
    /// False: parsing stops at the first positional, like the Go flag package.
    interspersed: bool = true,
    /// True: --help prints usage to stderr and exits 0, like Go flag.ErrHelp.
    go_help: bool = false,
};

pub const Errors = enum {
    /// "error: <reason>" and the usage line.
    kephal,
    /// The Go flag package: "flag provided but not defined: -x", then the usage line.
    go_flag,
    /// Go parseHistoryArgs: unknown flag "--x", --limit requires a positive integer.
    go_history,
};

/// Global flags that main.zig reads from any position. The parser skips them and their values.
pub const global_value_flags = [_][]const u8{ "--data-dir", "--token", "--thread-id", "--command-id" };
/// Global flags without a value that main.zig reads from any position. The parser skips them.
pub const global_bool_flags = [_][]const u8{ "--exit-with-parent", "--external" };

const GlobalKind = enum { none, value, boolean };

/// Kind of a global flag argument, also in the "--data-dir=x" form.
fn globalKind(arg: []const u8) GlobalKind {
    const name = arg[0 .. std.mem.indexOfScalar(u8, arg, '=') orelse arg.len];
    for (global_value_flags) |g| if (std.mem.eql(u8, name, g)) return .value;
    for (global_bool_flags) |g| if (std.mem.eql(u8, name, g)) return .boolean;
    return .none;
}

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
            if (!sub.interspersed) {
                for (args[i..]) |rest| try p.positionals.append(a, rest);
                break;
            }
            try p.positionals.append(a, x);
            continue;
        }
        switch (globalKind(x)) {
            .value => {
                if (std.mem.indexOfScalar(u8, x, '=') == null) i += 1;
                continue;
            },
            .boolean => continue,
            .none => {},
        }
        if (std.mem.eql(u8, x, "-h") or std.mem.eql(u8, x, "--help") or (sub.errors == .go_flag and std.mem.eql(u8, x, "-help"))) {
            try p.names.append(a, "--help");
            try p.values.append(a, "");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, x, '=');
        const name = if (eq) |e| x[0..e] else x;
        // The Go flag package also accepts one dash before a long name ("-runtime").
        const go_single = sub.errors == .go_flag and name.len > 2 and name[1] != '-';
        const f = for (sub.flags) |f| {
            if (std.mem.eql(u8, name, f.flag) or (f.short.len > 0 and std.mem.eql(u8, name, f.short))) break f;
            if (go_single and std.mem.eql(u8, name, f.flag[1..])) break f;
        } else return badFlag(c, sub, .unknown, x, name);
        var val: []const u8 = "";
        if (f.value) {
            if (eq) |e| {
                val = x[e + 1 ..];
            } else {
                // A global flag in the value position leaves the flag without a value, as in Go,
                // where the global flags are removed before the command flags are parsed.
                if (i + 1 >= args.len or globalKind(args[i + 1]) != .none) return badFlag(c, sub, .needs_value, x, f.flag);
                i += 1;
                val = args[i];
            }
        } else if (eq) |e| {
            // A boolean flag takes "=true" or "=false" (Go strconv.ParseBool). The last one wins.
            const set = goParseBool(x[e + 1 ..]) orelse return badBool(c, sub, x[e + 1 ..], name);
            if (!set) {
                var k: usize = p.names.items.len;
                while (k > 0) {
                    k -= 1;
                    if (!std.mem.eql(u8, p.names.items[k], f.flag)) continue;
                    _ = p.names.orderedRemove(k);
                    _ = p.values.orderedRemove(k);
                }
                continue;
            }
        }
        try p.names.append(a, f.flag);
        try p.values.append(a, val);
    }
    if (p.has("--help")) return p;
    const pos = p.positionals.items;
    if (pos.len < sub.min_args) return switch (sub.errors) {
        .kephal => c.usage(sub, "missing argument: {s}", .{sub.args}),
        .go_flag, .go_history => c.plain("{s}", .{sub.usage}),
    };
    if (pos.len > sub.max_args) return switch (sub.errors) {
        .kephal => c.usage(sub, "unexpected argument: {s}", .{pos[sub.max_args]}),
        .go_flag => c.plain("{s}", .{sub.usage}),
        .go_history => c.plain("unexpected extra arguments: [{s}]", .{try std.mem.join(a, " ", pos[sub.max_args..])}),
    };
    return p;
}

const BadFlag = enum { unknown, needs_value, no_value };

/// Go strconv.ParseBool. Null for any other text.
pub fn goParseBool(s: []const u8) ?bool {
    for ([_][]const u8{ "1", "t", "T", "TRUE", "true", "True" }) |t| if (std.mem.eql(u8, s, t)) return true;
    for ([_][]const u8{ "0", "f", "F", "FALSE", "false", "False" }) |t| if (std.mem.eql(u8, s, t)) return false;
    return null;
}

/// A boolean flag with a value that is not a boolean, in the error style of sub.
fn badBool(c: *Call, sub: Sub, val: []const u8, name: []const u8) error{Usage} {
    return switch (sub.errors) {
        .go_flag => c.plain("invalid boolean value \"{s}\" for -{s}: parse error\n{s}", .{ val, std.mem.trimStart(u8, name, "-"), sub.usage }),
        else => c.usage(sub, "{s} takes no value", .{name}),
    };
}

/// A bad flag in the error style of sub. arg is the argument as typed, flag the flag name.
fn badFlag(c: *Call, sub: Sub, kind: BadFlag, arg: []const u8, flag: []const u8) error{Usage} {
    const bare = std.mem.trimStart(u8, flag, "-");
    return switch (sub.errors) {
        .kephal => switch (kind) {
            .unknown => c.usage(sub, "unknown flag {s}", .{flag}),
            .needs_value => c.usage(sub, "{s} requires a value", .{flag}),
            .no_value => c.usage(sub, "{s} takes no value", .{flag}),
        },
        // The Go flag package names a flag with one dash.
        .go_flag => switch (kind) {
            .unknown => c.plain("flag provided but not defined: -{s}\n{s}", .{ bare, sub.usage }),
            .needs_value => c.plain("flag needs an argument: -{s}\n{s}", .{ bare, sub.usage }),
            .no_value => c.plain("invalid boolean flag -{s}\n{s}", .{ bare, sub.usage }),
        },
        .go_history => switch (kind) {
            .needs_value => c.plain("{s} requires a positive integer", .{arg}),
            .unknown, .no_value => c.plain("unknown flag \"{s}\"", .{arg}),
        },
    };
}

/// The first argument that is not a flag and not the value of a global flag, or "".
pub fn firstPositional(argv: []const []const u8) []const u8 {
    return if (positionalIndex(argv, &.{})) |i| argv[i] else "";
}

/// Index of the first argument that is not a flag and not the value of a global
/// value flag or of a flag in more_value_flags, or null.
pub fn positionalIndex(argv: []const []const u8, more_value_flags: []const []const u8) ?usize {
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const x = argv[i];
        if (std.mem.eql(u8, x, "--")) return if (i + 1 < argv.len) i + 1 else null;
        if (x.len < 2 or x[0] != '-') return i;
        if (std.mem.indexOfScalar(u8, x, '=') != null) continue;
        if (globalKind(x) == .value) {
            i += 1;
        } else for (more_value_flags) |f| if (std.mem.eql(u8, x, f)) {
            i += 1;
            break;
        };
    }
    return null;
}

pub fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "-help") or std.mem.eql(u8, arg, "--help");
}

/// Run one Sub that no subcommand word selects (kephal ctl, kephal history).
/// argv holds all arguments after the command name.
pub fn runSub(ctx: *const cli.Ctx, sub: Sub, argv: []const []const u8) anyerror!u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.File.stderr().writerStreaming(io(), &err_buf);
    var c: Call = .{ .a = arena.allocator(), .ctx = ctx, .out = ctx.out, .err = &err_w.interface };
    defer c.deinit();
    const code = runIn(&c, sub, argv) catch |e| switch (e) {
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

fn runIn(c: *Call, sub: Sub, argv: []const []const u8) !u8 {
    c.sub = sub;
    c.p = try parse(c, sub, argv);
    if (c.p.has("--help")) {
        if (sub.go_help) {
            try c.err.print("{s}\n", .{sub.usage});
        } else try printSubUsage(c.out, sub);
        return exit_ok;
    }
    return sub.run(c);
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
    // Global flags can come before the subcommand word (`kephal dag --data-dir d ls`).
    const at = positionalIndex(args, &.{});
    const word: []const u8 = if (at) |i| args[i] else "";
    const help = std.mem.eql(u8, word, "help") or (at == null and for (args) |x| {
        if (isHelpFlag(x)) break true;
    } else false);
    if (word.len == 0 or help) {
        try printGroupUsage(if (help) c.out else c.err, group, subs);
        return if (help) exit_ok else exit_error;
    }
    for (subs) |sub| {
        const name = sub.path[std.mem.lastIndexOfScalar(u8, sub.path, ' ').? + 1 ..];
        if (!std.mem.eql(u8, name, word)) continue;
        var rest = try c.a.alloc([]const u8, args.len - 1);
        for (args[0..at.?], 0..) |x, i| rest[i] = x;
        for (args[at.? + 1 ..], at.?..) |x, i| rest[i] = x;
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
    // The paths name the main group. Print the word the user typed (`dag` for the alias of `flow`).
    for (subs) |s| try w.print("  {s} {s} {s}\n      {s}\n", .{ group, s.path[std.mem.lastIndexOfScalar(u8, s.path, ' ').? + 1 ..], s.args, s.help });
    try w.print("\nRun \"kephal {s} <subcommand> --help\" for the flags of one subcommand.\n", .{group});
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

    /// Print a message as is, without "error: " (Go CLI style), and return error.Usage.
    pub fn plain(c: *Call, comptime fmt: []const u8, args: anytype) error{Usage} {
        c.err.print(fmt ++ "\n", args) catch {};
        return error.Usage;
    }

    /// Print a message as is, without "error: " (Go CLI style), and return error.Reported.
    pub fn failPlain(c: *Call, comptime fmt: []const u8, args: anytype) error{Reported} {
        c.err.print(fmt ++ "\n", args) catch {};
        c.err.flush() catch {};
        return error.Reported;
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
            const ve = shared.frame.V2Error.decode(reply.body) catch shared.frame.V2Error{ .code = "error", .message = reply.body };
            const msg = try c.a.dupe(u8, ve.message);
            const detail = try c.a.dupe(u8, ve.detail);
            return c.fail("{s}: {s}{s}{s}{s}", .{ method, msg, if (detail.len > 0) ": " else "", detail, explain(msg) });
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
pub fn explain(name: []const u8) []const u8 {
    const table = [_][2][]const u8{
        .{ "UntrustedProjectPackage", " (a project package runs only after a person trusts it: kephal flow trust <flow|path>)" },
        .{ "PackageChangedAfterTrust", " (the package file changed after the trust confirmation: run kephal flow trust again)" },
        .{ "IsolationUnavailable", " (--require-isolation: a node asks for container or deny isolation that the selected sandbox backend does not enforce; pick a backend in Settings > Sandbox)" },
        .{ "NestingTooDeep", " (a DAG node can start runs only up to KEPHAL_DAG_DEPTH 4)" },
        .{ "NotFound", " (no such run, node, workflow or package)" },
        .{ "InvalidState", " (the run is not in a state that allows this action)" },
        .{ "InvalidParams", " (the daemon refused the parameters)" },
        .{ "Busy", " (a node process of the run is still exiting; try again)" },
    };
    for (table) |t| if (std.mem.eql(u8, t[0], name)) return t[1];
    return "";
}

/// Start `kephal daemon` for the data dir as a detached process (see spawnDaemon).
fn startDaemon(c: *Call) !void {
    try spawnDaemon(c.a, c.ctx.self_exe, c.ctx.data_dir);
}

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn env(name: [:0]const u8) []const u8 {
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

// -- daemon helpers of ctl, history and relay ------------------------------

/// Writes one line to stderr and exits 1, like the Go CLI on any error.
pub fn fail(comptime fmt: []const u8, fmt_args: anytype) noreturn {
    const tio = io();
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(tio, &buf);
    w.interface.print(fmt ++ "\n", fmt_args) catch {};
    w.interface.flush() catch {};
    std.process.exit(1);
}

/// Writes a JSON document indented by two spaces, like Go `printJSON`. Non-JSON is written as is.
pub fn printJson(a: std.mem.Allocator, out: *std.Io.Writer, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch {
        try out.writeAll(body);
        try out.writeAll("\n");
        return;
    };
    defer parsed.deinit();
    try std.json.Stringify.value(parsed.value, .{ .whitespace = .indent_2 }, out);
    try out.writeAll("\n");
}

// ── daemon calls ──────────────────────────────────────────────────────

pub const CallError = struct {
    code: []const u8,
    message: []const u8,
    /// Optional short text from the daemon (V2Error tail), for example a gh stderr line.
    detail: []const u8 = "",
};

pub const Reply = union(enum) {
    ok: []u8,
    err: CallError,
};

/// One RPC over a fresh v2 connection. A daemon error comes back as Reply.err (body owned by the caller
/// through the returned buffer). Connection errors are returned.
pub fn call(a: std.mem.Allocator, data_dir: []const u8, method: []const u8, command_id: []const u8, params: []const u8, buf_out: *?[]u8) !Reply {
    var c = try shared.transport.V2Client.connect(a, data_dir);
    defer c.close();
    const r = try c.call(method, command_id, params, 600_000);
    buf_out.* = r.body;
    if (!r.is_error) return .{ .ok = r.body };
    const e = shared.frame.V2Error.decode(r.body) catch return .{ .err = .{ .code = "error", .message = r.body } };
    return .{ .err = .{ .code = e.code, .message = e.message, .detail = e.detail } };
}

/// One RPC that must succeed: on any error it writes "method: message" to stderr and exits 1.
/// The caller owns the returned JSON body.
pub fn callOrExit(ctx: *const cli.Ctx, method: []const u8, params: []const u8) []u8 {
    var body: ?[]u8 = null;
    const r = call(ctx.a, ctx.data_dir, method, ctx.command_id, params, &body) catch |err|
        fail("{s}: daemon at {s} is not reachable: {s}", .{ method, ctx.data_dir, @errorName(err) });
    switch (r) {
        .ok => |b| return b,
        .err => |e| fail("{s}: {s}{s}{s}", .{ method, if (e.message.len > 0) e.message else e.code, if (e.detail.len > 0) ": " else "", e.detail }),
    }
}

/// The fields of the ping reply that the CLI reads.
pub const PingInfo = struct {
    Backend: []const u8 = "",
    BuildID: []const u8 = "",
    PID: i64 = 0,
    ActiveJobs: i64 = 0,
    ActiveRuns: i64 = 0,
    ActiveDAGRuns: i64 = 0,
    ActiveTerminals: i64 = 0,
};

/// Pings the daemon. Returns null when no daemon answers on data_dir. The caller owns raw.
pub fn ping(a: std.mem.Allocator, data_dir: []const u8, raw: *?[]u8) ?PingInfo {
    var body: ?[]u8 = null;
    const r = call(a, data_dir, "ping", "", "null", &body) catch return null;
    switch (r) {
        .ok => |b| {
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            var p = std.json.parseFromSliceLeaky(PingInfo, arena.allocator(), b, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
                a.free(b);
                return null;
            };
            if (!std.mem.eql(u8, p.Backend, "kephal")) {
                a.free(b);
                return null;
            }
            // The caller owns raw only when ping returns info.
            raw.* = b;
            // The strings live in the arena. Callers read the counters and the PID only.
            p.Backend = "";
            p.BuildID = "";
            return p;
        },
        .err => {
            if (body) |b| a.free(b);
            return null;
        },
    }
}

pub fn sleepMs(ms: u64) void {
    const tio = io();
    tio.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

const nowMs = @import("shared").time.awakeMs;

/// Waits until a daemon answers ping on data_dir. Returns its info, or null at the deadline.
pub fn waitReady(a: std.mem.Allocator, data_dir: []const u8, timeout_ms: i64, not_pid: i64) ?PingInfo {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        var raw: ?[]u8 = null;
        const got = ping(a, data_dir, &raw);
        if (raw) |r| a.free(r);
        if (got) |info| {
            if (not_pid < 0 or shared.protocol.isDaemonSuccessor(not_pid, info.PID)) return info;
        }
        if (nowMs() >= deadline) return null;
        sleepMs(50);
    }
}

/// Wait until the old daemon stops responding and relinquishes ownership.
pub fn waitGone(a: std.mem.Allocator, data_dir: []const u8, timeout_ms: i64) bool {
    return waitForHandoff(a, data_dir, timeout_ms, null) == .released;
}

/// During a restart another client may already have launched the successor.
/// A plain shutdown still requires the directory to be free.
pub fn waitForHandoff(a: std.mem.Allocator, data_dir: []const u8, timeout_ms: i64, old_pid: ?i64) enum { released, replaced, timeout } {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        var raw: ?[]u8 = null;
        const reply = ping(a, data_dir, &raw);
        if (raw) |r| a.free(r);
        if (reply) |info| {
            if (old_pid) |pid| if (shared.protocol.isDaemonSuccessor(pid, info.PID)) return .replaced;
        } else if (shared.transport_unix.instanceLockReleased(a, data_dir, old_pid)) return .released;
        if (nowMs() >= deadline) return .timeout;
        sleepMs(50);
    }
}

// Windows CreateProcess inherits all inheritable handles, even with
// STARTF_USESTDHANDLES and a separate log file. A detached daemon must not
// keep the launching CLI's redirected pipes open after that CLI exits.
const CliPipes = struct {
    const Win = std.os.windows;
    extern "kernel32" fn GetHandleInformation(handle: Win.HANDLE, flags: *u32) callconv(.winapi) i32;
    extern "kernel32" fn SetHandleInformation(handle: Win.HANDLE, mask: u32, flags: u32) callconv(.winapi) i32;
    const inherit: u32 = 1;
    saved: [3]?Win.HANDLE = @splat(null),

    fn isolate() CliPipes {
        var pipes: CliPipes = .{};
        if (builtin.os.tag == .windows) {
            const pp = Win.peb().ProcessParameters;
            for ([_]?Win.HANDLE{ pp.hStdInput, pp.hStdOutput, pp.hStdError }, 0..) |opt, i| {
                const handle = opt orelse continue;
                var flags: u32 = 0;
                if (GetHandleInformation(handle, &flags) != 0 and flags & inherit != 0 and
                    SetHandleInformation(handle, inherit, 0) != 0) pipes.saved[i] = handle;
            }
        }
        return pipes;
    }

    fn restore(pipes: CliPipes) void {
        if (builtin.os.tag == .windows) {
            for (pipes.saved) |opt| if (opt) |h| {
                _ = SetHandleInformation(h, inherit, inherit);
            };
        }
    }
};

/// Starts `<self_exe> daemon --data-dir <dir>` detached in its own process group.
/// Output goes to <dir>/logs/daemon.log (rotated at 10 MiB), like the GUI launcher.
pub fn spawnDaemon(a: std.mem.Allocator, self_exe: []const u8, data_dir: []const u8) !void {
    // Process spawn needs an Io with an allocator; global_single_threaded has none.
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const tio = threaded.io();
    try std.Io.Dir.cwd().createDirPath(tio, data_dir);
    const logs_path = try std.fs.path.join(a, &.{ data_dir, "logs" });
    defer a.free(logs_path);
    var logs = try std.Io.Dir.cwd().createDirPathOpen(tio, logs_path, .{});
    defer logs.close(tio);
    if (logs.statFile(tio, "daemon.log", .{})) |st| {
        if (st.size > 10 << 20) try logs.rename("daemon.log", logs, "daemon.log.1", tio);
    } else |err| if (err != error.FileNotFound) return err;
    const log_file = try logs.createFile(tio, "daemon.log", .{ .truncate = false });
    defer log_file.close(tio);
    var w = log_file.writerStreaming(tio, &.{});
    try w.seekTo(try log_file.length(tio));

    var environ = try (std.process.Environ{ .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) } }).createMap(a);
    defer environ.deinit();
    for ([_][]const u8{ "CLAUDECODE", "CODEX_THREAD_ID", "KEPHAL_WORKSPACE_BINDING", "KEPHAL_BUILD_CACHE", "KEPHAL_WORKSPACE_TOKEN", "KEPHAL_THREAD_ID", "OSC7577_TOKEN" }) |key| _ = environ.swapRemove(key);
    const pipes = CliPipes.isolate();
    defer pipes.restore();
    _ = try std.process.spawn(tio, .{
        .argv = &.{ self_exe, "daemon", "--data-dir", data_dir },
        .environ_map = &environ,
        .stdin = .ignore,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    });
}

/// --exit-with-parent (Go runDaemon parentPipe). A thread reads stdin until EOF or a read error.
/// Then it asks the daemon of data_dir to shut down. The parent holds the write end of the pipe,
/// so the daemon stops when the parent process exits, also after a crash.
pub fn exitWithParent(data_dir: []const u8) !void {
    const dir = try std.heap.smp_allocator.dupe(u8, data_dir);
    const t = try std.Thread.spawn(shared.worker_thread, watchParent, .{dir});
    t.detach();
}

fn watchParent(data_dir: []const u8) void {
    const a = std.heap.smp_allocator;
    const tio = io();
    var buf: [512]u8 = undefined;
    var r = std.Io.File.stdin().readerStreaming(tio, &buf);
    _ = r.interface.discardRemaining() catch {};
    // stdin can close before the daemon binds its listener. Retry until the daemon answers.
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        var body: ?[]u8 = null;
        const reply = call(a, data_dir, "shutdown", "", "null", &body);
        if (body) |b| a.free(b);
        if (reply) |_| return else |_| sleepMs(50);
    }
}

/// Returns the running daemon, or starts one and waits up to 8 s for it (Go `EnsureDaemon`).
pub fn ensureDaemon(ctx: *const cli.Ctx) void {
    var raw: ?[]u8 = null;
    if (ping(ctx.a, ctx.data_dir, &raw)) |_| {
        if (raw) |r| ctx.a.free(r);
        return;
    }
    if (raw) |r| ctx.a.free(r);
    spawnDaemon(ctx.a, ctx.self_exe, ctx.data_dir) catch |err|
        fail("spawn detached kephal daemon: {s}", .{@errorName(err)});
    if (waitReady(ctx.a, ctx.data_dir, 8_000, -1) == null)
        fail("timed out waiting for kephal daemon at {s}", .{ctx.data_dir});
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

fn testRun(_: *Call) anyerror!u8 {
    return exit_ok;
}

test "args.parse: value, bool, inline, global and positional arguments" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    const ctx: cli.Ctx = .{ .a = a, .self_exe = "", .data_dir = "", .token = "", .thread_id = "", .args = &.{}, .out = &out.writer };
    var c: Call = .{ .a = arena.allocator(), .ctx = &ctx, .out = &out.writer, .err = &err.writer };
    const flags = [_]Flag{ .{ .flag = "--limit", .value = true }, .{ .flag = "--json" } };
    const sub: Sub = .{ .path = "t", .flags = &flags, .run = testRun, .max_args = 2 };

    const p = try parse(&c, sub, &.{ "abc", "--data-dir", "/x", "--exit-with-parent", "--limit", "7", "--json", "--command-id=c1", "--", "--json" });
    try std.testing.expectEqualStrings("7", p.get("--limit"));
    try std.testing.expect(p.has("--json"));
    try std.testing.expectEqual(@as(usize, 2), p.positionals.items.len);
    try std.testing.expectEqualStrings("--json", p.positionals.items[1]);
    try std.testing.expectEqualStrings("abc", firstPositional(&.{ "--data-dir", "/x", "abc" }));

    try std.testing.expectError(error.Usage, parse(&c, sub, &.{"--bogus"}));
    try std.testing.expect(std.mem.startsWith(u8, err.written(), "error: unknown flag --bogus\n"));
    err.clearRetainingCapacity();
    // A global flag in the value position leaves --limit without a value.
    try std.testing.expectError(error.Usage, parse(&c, sub, &.{ "--limit", "--data-dir", "/x" }));
    try std.testing.expect(std.mem.startsWith(u8, err.written(), "error: --limit requires a value\n"));
    err.clearRetainingCapacity();

    var go = sub;
    go.errors = .go_flag;
    go.usage = "usage: kephal t";
    try std.testing.expectError(error.Usage, parse(&c, go, &.{"--bogus"}));
    try std.testing.expectEqualStrings("flag provided but not defined: -bogus\nusage: kephal t\n", err.written());
    err.clearRetainingCapacity();
    go.errors = .go_history;
    try std.testing.expectError(error.Usage, parse(&c, go, &.{"--limit"}));
    try std.testing.expectEqualStrings("--limit requires a positive integer\n", err.written());
}
