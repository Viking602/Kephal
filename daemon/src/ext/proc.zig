//! Runs one child process with optional stdin bytes and a hard timeout.
//! Used by Pi package installs and the hook dry run.
const std = @import("std");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

pub const EnvVar = struct { key: []const u8, val: []const u8 };

pub const Options = struct {
    argv: []const []const u8,
    /// Empty: inherit the daemon working directory.
    cwd: []const u8 = "",
    /// Added to the daemon environment.
    env: []const EnvVar = &.{},
    /// Written to the child stdin, then stdin is closed. Empty: stdin is /dev/null.
    stdin: []const u8 = "",
    timeout_ms: i64 = 30_000,
    /// Each output stream keeps at most this many bytes.
    max_output: usize = 1 << 20,
    /// Optional cooperative cancellation flag polled every 200ms while waiting.
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Output = struct {
    /// Exit status. -1 when a signal, cancel, or timeout stopped the process.
    exit_code: i32,
    timed_out: bool,
    canceled: bool = false,
    truncated: bool = false,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Output, a: Allocator) void {
        a.free(self.stdout);
        a.free(self.stderr);
    }
};

pub fn run(a: Allocator, opts: Options) !Output {
    const io = workspace.sharedProcIo();
    if (opts.cancel) |flag| if (flag.load(.acquire)) {
        return .{
            .exit_code = -1,
            .timed_out = false,
            .canceled = true,
            .stdout = try a.alloc(u8, 0),
            .stderr = try a.alloc(u8, 0),
        };
    };

    var env_map = try workspace.processEnviron().createMap(a);
    defer env_map.deinit();
    for (opts.env) |kv| try env_map.put(kv.key, kv.val);

    var child = try std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd.len > 0) .{ .path = opts.cwd } else .inherit,
        .environ_map = &env_map,
        .stdin = if (opts.stdin.len > 0) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    var reaped = false;
    defer if (!reaped) child.kill(io);

    if (child.stdin) |f| {
        // A child that exits without reading its input closes the pipe; that is not an error.
        f.writeStreamingAll(io, opts.stdin) catch {};
        f.close(io);
        child.stdin = null;
    }

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(a, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const timeout_ms = @max(opts.timeout_ms, 1);
    const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const deadline_ms = start_ms + timeout_ms;
    var timed_out = false;
    var canceled = false;
    var truncated = false;
    while (true) {
        if (opts.cancel) |flag| if (flag.load(.acquire)) {
            canceled = true;
            break;
        };
        const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
        const rem_ms = deadline_ms - now_ms;
        if (rem_ms <= 0) {
            timed_out = true;
            break;
        }
        const slice_ms: i64 = if (opts.cancel != null) @min(rem_ms, 200) else rem_ms;
        const slice = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }).toDeadline(io);
        if (mr.fill(256, slice)) |_| {
            if (mr.reader(0).buffered().len > opts.max_output or mr.reader(1).buffered().len > opts.max_output) {
                truncated = true;
                break;
            }
        } else |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {
                if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline_ms) {
                    timed_out = true;
                    break;
                }
            },
            else => |e| return e,
        }
    }

    var exit_code: i32 = -1;
    if (timed_out or canceled or truncated) {
        child.kill(io);
    } else {
        const term = try child.wait(io);
        exit_code = switch (term) {
            .exited => |c| c,
            else => -1,
        };
    }
    reaped = true;

    const out = try capped(a, try mr.toOwnedSlice(0), opts.max_output);
    errdefer a.free(out);
    const err_out = try capped(a, try mr.toOwnedSlice(1), opts.max_output);
    return .{
        .exit_code = exit_code,
        .timed_out = timed_out,
        .canceled = canceled,
        .truncated = truncated,
        .stdout = out,
        .stderr = err_out,
    };
}

fn capped(a: Allocator, buf: []u8, max: usize) ![]u8 {
    if (buf.len <= max) return buf;
    defer a.free(buf);
    return a.dupe(u8, buf[0..max]);
}

test "proc.run passes stdin and env, and reports the exit code" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const out = try run(a, .{
        .argv = &.{ "/bin/sh", "-c", "read line; echo \"$line-$KX\"; echo warn >&2; exit 3" },
        .env = &.{.{ .key = "KX", .val = "env" }},
        .stdin = "hello\n",
    });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(i32, 3), out.exit_code);
    try std.testing.expect(!out.timed_out);
    try std.testing.expectEqualStrings("hello-env\n", out.stdout);
    try std.testing.expectEqualStrings("warn\n", out.stderr);
}

test "proc.run stops a process at the timeout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const out = try run(a, .{ .argv = &.{ "/bin/sh", "-c", "echo start; sleep 5" }, .timeout_ms = 300 });
    defer out.deinit(a);
    try std.testing.expect(out.timed_out);
    try std.testing.expectEqual(@as(i32, -1), out.exit_code);
}
