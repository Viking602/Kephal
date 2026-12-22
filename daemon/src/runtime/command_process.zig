//! Bounded CLI processes used for discovery, account checks, and installation.
//! Cancellation applies only to the child tree owned by this invocation.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const processes = @import("thread_lock.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Cancel = ?*const std.atomic.Value(bool);

pub fn canceled(flag: Cancel) bool {
    return if (flag) |f| f.load(.acquire) else false;
}

// A .cmd shim can leave node.exe holding both pipes after the shim exits.
// Keep a kernel reference to this command's tree for cancellation and timeout.
const WinJob = if (windows) struct {
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(std.os.windows.HANDLE, std.os.windows.HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn TerminateJobObject(std.os.windows.HANDLE, u32) callconv(.winapi) i32;
    extern "kernel32" fn WaitForSingleObject(std.os.windows.HANDLE, u32) callconv(.winapi) u32;

    fn attach(id: std.process.Child.Id) ?std.os.windows.HANDLE {
        const group = CreateJobObjectW(null, null) orelse return null;
        if (AssignProcessToJobObject(group, id) != 0) return group;
        std.os.windows.CloseHandle(group);
        return null;
    }
} else void;

// A Windows pipe read can block until the CLI prints something, even when
// MultiReader has a timeout. Watch cancellation independently of pipe activity.
pub const Watch = struct {
    id: std.process.Child.Id,
    group: if (windows) ?std.os.windows.HANDLE else void,
    cancel: Cancel,
    io: std.Io,
    deadline_ms: i64,
    done: std.Io.Event = .unset,
    expired: bool = false,
    thread: std.Thread = undefined,

    pub fn start(w: *Watch, child: *std.process.Child, io: std.Io, timeout_ms: i64, cancel: Cancel) !void {
        errdefer child.kill(io);
        w.* = .{
            .id = child.id.?,
            .group = if (windows) WinJob.attach(child.id.?) else {},
            .cancel = cancel,
            .io = io,
            .deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms,
        };
        errdefer w.closeGroup();
        w.thread = try std.Thread.spawn(@import("shared").worker_thread, monitor, .{w});
    }

    fn closeGroup(w: *Watch) void {
        if (windows) if (w.group) |group| std.os.windows.CloseHandle(group);
    }

    fn stop(w: *Watch) void {
        w.done.set(w.io);
        w.thread.join();
        w.closeGroup();
    }

    /// For interactive probes the reader owns the pipes and reaps the child.
    pub fn finish(w: *Watch, child: *std.process.Child) void {
        w.stop();
        child.kill(w.io);
    }

    fn monitor(w: *Watch) void {
        while (!w.done.isSet()) {
            const left = w.deadline_ms - std.Io.Clock.awake.now(w.io).toMilliseconds();
            w.expired = left <= 0;
            if (w.expired or canceled(w.cancel)) {
                if (windows) if (w.group) |group| {
                    if (WinJob.TerminateJobObject(group, 1) != 0) return;
                };
                // A POSIX wait can complete while the watchdog wakes up.
                // Signal only our process group, never a recycled pid.
                if (windows) processes.terminateChild(w.id, true) else processes.killCancelledGroup(w.id);
                return;
            }
            const wait = if (w.cancel != null) @min(left, 50) else left;
            w.done.waitTimeout(w.io, .{ .duration = .{ .raw = .fromMilliseconds(wait), .clock = .awake } }) catch continue;
            return;
        }
    }
};

pub const Options = struct {
    argv: []const Str,
    environ_map: *const std.process.Environ.Map,
    cwd: std.process.Child.Cwd = .inherit,
    cancel: Cancel,
    timeout_ms: i64,
    stdout_limit: usize = 256 << 10,
    stderr_limit: usize = 256 << 10,
};

/// With a sink, deliver each chunk immediately and leave both result slices empty.
/// Without one, return bounded, separately owned stdout and stderr.
pub fn run(a: Allocator, opts: Options, sink: anytype) !std.process.RunResult {
    if (canceled(opts.cancel)) return error.Canceled;
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    var child = try std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = opts.cwd,
        .environ_map = opts.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = processes.child_pgid,
        .create_no_window = true,
    });
    defer child.kill(io);
    var storage: std.Io.File.MultiReader.Buffer(2) = undefined;
    var streams: std.Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    var watch: Watch = undefined;
    var term: std.process.Child.Term = undefined;
    {
        try watch.start(&child, io, opts.timeout_ms, opts.cancel);
        defer watch.stop();
        while (streams.fill(1024, .none)) |_| {
            for (0..2) |i| {
                const reader = streams.reader(i);
                const bytes = reader.buffered();
                if (comptime @TypeOf(sink) == @TypeOf(null)) {
                    if (bytes.len > (if (i == 0) opts.stdout_limit else opts.stderr_limit)) return error.StreamTooLong;
                } else {
                    if (bytes.len != 0) sink.appendStream(i, bytes);
                    reader.toss(bytes.len);
                }
            }
        } else |err| if (err != error.EndOfStream) return err;
        // Some CLIs close both streams before exiting. Keep monitoring until
        // exit, retaining the Windows handle until the monitor has joined.
        if (windows and WinJob.WaitForSingleObject(watch.id, 0xffffffff) != 0) return error.WaitFailed;
        if (!windows) term = try child.wait(io);
    }
    if (canceled(opts.cancel)) return error.Canceled;
    if (watch.expired) return error.Timeout;
    try streams.checkAnyError();
    if (windows) term = try child.wait(io);
    if (comptime @TypeOf(sink) != @TypeOf(null)) return .{ .term = term, .stdout = &.{}, .stderr = &.{} };
    const out = try streams.toOwnedSlice(0);
    errdefer a.free(out);
    return .{ .term = term, .stdout = out, .stderr = try streams.toOwnedSlice(1) };
}
