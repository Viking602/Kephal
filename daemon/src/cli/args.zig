//! Shared argument parsing and daemon helpers for the command files in cli/.
//!
//! A command file declares each command path and its flags as a `Spec` value:
//!     .path = "relay pair", .flags = &.{ .{ .flag = "--out", .value = true } }
//! scripts/parity/zig-cli.awk reads the `.path` and `.flag` fields of these
//! values to list the CLI surface, so keep each field on one line.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const cli = @import("registry.zig");

pub const Flag = struct {
    flag: []const u8,
    /// True when the flag takes a value (`--limit 20` or `--limit=20`).
    value: bool = false,
};

pub const Spec = struct {
    /// The command words, for example "relay pair".
    path: []const u8,
    usage: []const u8,
    flags: []const Flag = &.{},
    /// Error text style. .go_flag matches the Go "flag" package; .go_history matches Go parseHistoryArgs.
    errors: enum { go_flag, go_history } = .go_flag,
};

/// main.zig reads these flags from every command line. parse() skips them and their values.
pub const global_value_flags = [_][]const u8{ "--data-dir", "--token", "--thread-id", "--command-id" };
/// main.zig reads these flags from every command line. They take no value. parse() skips them.
pub const global_bool_flags = [_][]const u8{"--exit-with-parent"};

pub const max_flags = 16;

pub const Parsed = struct {
    spec: *const Spec,
    values: [max_flags]?[]const u8 = @splat(null),
    positionals: std.ArrayList([]const u8) = .empty,
    help: bool = false,

    pub fn deinit(self: *Parsed, a: std.mem.Allocator) void {
        self.positionals.deinit(a);
    }

    /// The value of a value flag, "true" for a bool flag, or null when absent.
    pub fn get(self: *const Parsed, flag: []const u8) ?[]const u8 {
        for (self.spec.flags, 0..) |f, i| {
            if (std.mem.eql(u8, f.flag, flag)) return self.values[i];
        }
        return null;
    }

    pub fn has(self: *const Parsed, flag: []const u8) bool {
        const v = self.get(flag) orelse return false;
        return !std.mem.eql(u8, v, "false");
    }
};

pub const ParseError = error{ UnknownFlag, MissingValue, OutOfMemory };

/// Parses argv against spec. Accepts "-flag", "--flag", "--flag=value" and "--" (rest is positional).
/// On UnknownFlag or MissingValue, diag holds the argument that failed.
pub fn parse(a: std.mem.Allocator, spec: *const Spec, argv: []const [:0]const u8, diag: *[]const u8) ParseError!Parsed {
    std.debug.assert(spec.flags.len <= max_flags);
    var p: Parsed = .{ .spec = spec };
    errdefer p.deinit(a);
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            for (argv[i + 1 ..]) |rest| try p.positionals.append(a, rest);
            break;
        }
        if (arg.len < 2 or arg[0] != '-') {
            try p.positionals.append(a, arg);
            continue;
        }
        const body = std.mem.trimStart(u8, arg, "-");
        const eq = std.mem.indexOfScalar(u8, body, '=');
        const name = if (eq) |e| body[0..e] else body;
        const inline_value: ?[]const u8 = if (eq) |e| body[e + 1 ..] else null;
        if (std.mem.eql(u8, name, "h") or std.mem.eql(u8, name, "help")) {
            p.help = true;
            continue;
        }
        switch (globalKind(name)) {
            .value => {
                if (inline_value == null) i += 1;
                continue;
            },
            .boolean => continue,
            .none => {},
        }
        const idx = indexOfFlag(spec, name) orelse {
            diag.* = arg;
            return error.UnknownFlag;
        };
        if (spec.flags[idx].value) {
            if (inline_value) |v| {
                p.values[idx] = v;
            } else if (i + 1 < argv.len and !isGlobalFlagArg(argv[i + 1])) {
                // Go removes --data-dir before it parses the command flags, so a global
                // flag after "--limit" leaves "--limit" without a value.
                i += 1;
                p.values[idx] = argv[i];
            } else {
                diag.* = arg;
                return error.MissingValue;
            }
        } else {
            p.values[idx] = inline_value orelse "true";
        }
    }
    return p;
}

fn isGlobalFlagArg(arg: []const u8) bool {
    if (arg.len < 2 or arg[0] != '-') return false;
    const body = std.mem.trimStart(u8, arg, "-");
    const name = body[0 .. std.mem.indexOfScalar(u8, body, '=') orelse body.len];
    return globalKind(name) != .none;
}

/// The first argument that is not a flag and not the value of a global flag.
pub fn firstPositional(argv: []const [:0]const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) return if (i + 1 < argv.len) argv[i + 1] else null;
        if (arg.len < 2 or arg[0] != '-') return arg;
        if (globalKind(std.mem.trimStart(u8, arg, "-")) == .value) i += 1;
    }
    return null;
}

const GlobalKind = enum { none, value, boolean };

fn globalKind(name: []const u8) GlobalKind {
    for (global_value_flags) |g| if (std.mem.eql(u8, g[2..], name)) return .value;
    for (global_bool_flags) |g| if (std.mem.eql(u8, g[2..], name)) return .boolean;
    return .none;
}

fn indexOfFlag(spec: *const Spec, name: []const u8) ?usize {
    for (spec.flags, 0..) |f, i| {
        if (std.mem.eql(u8, std.mem.trimStart(u8, f.flag, "-"), name)) return i;
    }
    return null;
}

/// Parses argv, or writes the Go-compatible error and the usage line to stderr and exits 1.
/// "-h" and "--help" write the usage line to stdout and exit 0.
pub fn parseOrExit(ctx: *const cli.Ctx, spec: *const Spec, argv: []const [:0]const u8) Parsed {
    var diag: []const u8 = "";
    const p = parse(ctx.a, spec, argv, &diag) catch |err| switch (err) {
        error.UnknownFlag => switch (spec.errors) {
            .go_flag => fail("flag provided but not defined: -{s}\n{s}", .{ flagName(diag), spec.usage }),
            .go_history => fail("unknown flag \"{s}\"", .{diag}),
        },
        error.MissingValue => switch (spec.errors) {
            .go_flag => fail("flag needs an argument: -{s}\n{s}", .{ flagName(diag), spec.usage }),
            .go_history => fail("{s} requires a positive integer", .{diag}),
        },
        error.OutOfMemory => fail("out of memory", .{}),
    };
    if (p.help) {
        ctx.out.print("{s}\n", .{spec.usage}) catch {};
        ctx.out.flush() catch {};
        std.process.exit(0);
    }
    return p;
}

fn flagName(arg: []const u8) []const u8 {
    const body = std.mem.trimStart(u8, arg, "-");
    return body[0 .. std.mem.indexOfScalar(u8, body, '=') orelse body.len];
}

/// Writes one line to stderr and exits 1, like the Go CLI on any error.
pub fn fail(comptime fmt: []const u8, fmt_args: anytype) noreturn {
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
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
    return .{ .err = .{ .code = e.code, .message = e.message } };
}

/// One RPC that must succeed: on any error it writes "method: message" to stderr and exits 1.
/// The caller owns the returned JSON body.
pub fn callOrExit(ctx: *const cli.Ctx, method: []const u8, params: []const u8) []u8 {
    var body: ?[]u8 = null;
    const r = call(ctx.a, ctx.data_dir, method, ctx.command_id, params, &body) catch |err|
        fail("{s}: daemon at {s} is not reachable: {s}", .{ method, ctx.data_dir, @errorName(err) });
    switch (r) {
        .ok => |b| return b,
        .err => |e| fail("{s}: {s}", .{ method, if (e.message.len > 0) e.message else e.code }),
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
    const io = std.Io.Threaded.global_single_threaded.io();
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn nowMs() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// Waits until a daemon answers ping on data_dir. Returns its info, or null at the deadline.
pub fn waitReady(a: std.mem.Allocator, data_dir: []const u8, timeout_ms: i64, not_pid: i64) ?PingInfo {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        var raw: ?[]u8 = null;
        const got = ping(a, data_dir, &raw);
        if (raw) |r| a.free(r);
        if (got) |info| {
            if (info.PID != not_pid) return info;
        }
        if (nowMs() >= deadline) return null;
        sleepMs(50);
    }
}

/// Waits until no daemon answers ping on data_dir. Returns false at the deadline.
pub fn waitGone(a: std.mem.Allocator, data_dir: []const u8, timeout_ms: i64) bool {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        var raw: ?[]u8 = null;
        const alive = ping(a, data_dir, &raw) != null;
        if (raw) |r| a.free(r);
        if (!alive) return true;
        if (nowMs() >= deadline) return false;
        sleepMs(50);
    }
}

/// Starts `<self_exe> daemon --data-dir <dir>` detached in its own process group.
/// Output goes to <dir>/logs/daemon.log (rotated at 10 MiB), like the GUI launcher.
pub fn spawnDaemon(a: std.mem.Allocator, self_exe: []const u8, data_dir: []const u8) !void {
    // Process spawn needs an Io with an allocator; global_single_threaded has none.
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    const logs_path = try std.fs.path.join(a, &.{ data_dir, "logs" });
    defer a.free(logs_path);
    var logs = try std.Io.Dir.cwd().createDirPathOpen(io, logs_path, .{});
    defer logs.close(io);
    if (logs.statFile(io, "daemon.log", .{})) |st| {
        if (st.size > 10 << 20) try logs.rename("daemon.log", logs, "daemon.log.1", io);
    } else |err| if (err != error.FileNotFound) return err;
    const log_file = try logs.createFile(io, "daemon.log", .{ .truncate = false });
    defer log_file.close(io);
    var w = log_file.writerStreaming(io, &.{});
    try w.seekTo(try log_file.length(io));

    var env = try (std.process.Environ{ .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) } }).createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "CLAUDECODE", "CODEX_THREAD_ID", "KEPHAL_WORKSPACE_TOKEN", "KEPHAL_THREAD_ID", "OSC7577_TOKEN" }) |key| _ = env.swapRemove(key);
    _ = try std.process.spawn(io, .{
        .argv = &.{ self_exe, "daemon", "--data-dir", data_dir },
        .environ_map = &env,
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
    const t = try std.Thread.spawn(.{}, watchParent, .{dir});
    t.detach();
}

fn watchParent(data_dir: []const u8) void {
    const a = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [512]u8 = undefined;
    var r = std.Io.File.stdin().readerStreaming(io, &buf);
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

test "args.parse: value, bool, inline, global and positional arguments" {
    const a = std.testing.allocator;
    const spec = Spec{ .path = "t", .usage = "usage: t", .flags = &.{ .{ .flag = "--limit", .value = true }, .{ .flag = "--json" } } };
    var diag: []const u8 = "";
    var p = try parse(a, &spec, &.{ "abc", "--data-dir", "/x", "-limit", "7", "--json", "--command-id=c1", "--", "--json" }, &diag);
    defer p.deinit(a);
    try std.testing.expectEqualStrings("7", p.get("--limit").?);
    try std.testing.expect(p.has("--json"));
    try std.testing.expectEqual(@as(usize, 2), p.positionals.items.len);
    try std.testing.expectEqualStrings("--json", p.positionals.items[1]);
    try std.testing.expectError(error.UnknownFlag, parse(a, &spec, &.{"--bogus"}, &diag));
    try std.testing.expectEqualStrings("--bogus", diag);
    try std.testing.expectError(error.MissingValue, parse(a, &spec, &.{"--limit"}, &diag));
}
