//! One cancellable, non-interactive CLI management job per provider.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const discover = @import("discover.zig");
const auth = @import("auth.zig");
const version = @import("version.zig");
const processes = @import("thread_lock.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Runtime = enum { codex, claude, agy, pi, dim, opencode };
const Method = enum { official, npm };
const State = enum { idle, running, succeeded, failed, cancelled };

pub const Params = struct {
    Runtime: Str = "",
    Method: Str = "",
    Upgrade: bool = false,
};

const Result = struct {
    state: State = .idle,
    message: Str = "",
    output: [2048]u8 = undefined,
    output_len: usize = 0,
    ver: [160]u8 = undefined,
    ver_len: usize = 0,

    fn setVersion(r: *Result, value: Str) void {
        r.ver_len = @min(value.len, r.ver.len);
        @memcpy(r.ver[0..r.ver_len], value[0..r.ver_len]);
    }

    fn append(r: *Result, bytes: Str) void {
        const n = @min(r.output.len, bytes.len);
        const keep = @min(r.output_len, r.output.len - n);
        std.mem.copyForwards(u8, r.output[0..keep], r.output[r.output_len - keep .. r.output_len]);
        @memcpy(r.output[keep..][0..n], bytes[bytes.len - n ..]);
        r.output_len = keep + n;
    }
};

const Job = struct {
    thread: ?std.Thread = null,
    cancel: std.atomic.Value(bool) = .init(false),
    method: Method = .official,
    upgrade: bool = false,
    result: Result = .{},
};

pub const Manager = struct {
    mu: std.Io.Mutex = .init,
    jobs: [@typeInfo(Runtime).@"enum".field_names.len]Job = @splat(.{}),

    pub fn deinit(self: *Manager) void {
        for (&self.jobs) |*j| j.cancel.store(true, .release);
        for (&self.jobs) |*j| if (j.thread) |th| th.join();
    }

    pub fn runningJobCount(self: *Manager) usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var count: usize = 0;
        for (&self.jobs) |*j| if (j.result.state == .running) {
            count += 1;
        };
        return count;
    }

    pub fn cancel(self: *Manager, id: Str) !void {
        const rt = std.meta.stringToEnum(Runtime, id) orelse return error.InvalidParams;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const j = &self.jobs[@backingInt(rt)];
        if (j.result.state == .running) j.cancel.store(true, .release);
    }

    pub fn start(self: *Manager, daemon: *@import("../core/actor.zig").Daemon, params: Params) !void {
        const rt = std.meta.stringToEnum(Runtime, params.Runtime) orelse return error.InvalidParams;
        const method = if (params.Method.len > 0)
            std.meta.stringToEnum(Method, params.Method) orelse return error.InvalidParams
        else if (params.Upgrade) Method.official else Method.npm;
        if (method == .npm and npmPackage(rt) == null) return error.NoSupportedInstaller;
        const settings = try daemon.snapshotSettingsJsonAlloc();
        errdefer daemon.allocator.free(settings);
        const io = std.Io.Threaded.global_single_threaded.io();
        const j = &self.jobs[@backingInt(rt)];
        self.mu.lockUncancelable(io);
        const previous = j.thread;
        {
            defer self.mu.unlock(io);
            if (j.result.state == .running) return error.InstallAlreadyRunning;
            j.cancel.store(false, .release);
            j.method = method;
            j.upgrade = params.Upgrade;
            j.thread = try std.Thread.spawn(.{}, worker, .{ self, daemon, rt, settings });
            j.result = .{ .state = .running };
        }
        // A finishing worker may still be publishing its event under actor_mu.
        if (previous) |thread| thread.join();
    }

    fn worker(self: *Manager, daemon: *@import("../core/actor.zig").Daemon, rt: Runtime, settings: []u8) void {
        defer daemon.allocator.free(settings);
        const job = &self.jobs[@backingInt(rt)];
        var result: Result = .{ .state = .succeeded };
        var installed_path: ?[]u8 = null;
        defer if (installed_path) |p| daemon.allocator.free(p);
        execute(daemon.allocator, daemon.data_dir, rt, settings, job, &result, &installed_path) catch |err| {
            result.state = if (err == error.Canceled) .cancelled else .failed;
            result.message = @errorName(err);
        };
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        job.result = result;
        self.mu.unlock(io);
        daemon.onRuntimeInstallFinished(
            @tagName(rt),
            if (result.state == .succeeded) (installed_path orelse "") else "",
            if (result.state == .succeeded) result.ver[0..result.ver_len] else "",
        );
    }

    pub fn statusJsonAlloc(self: *Manager, a: Allocator) ![]u8 {
        const Info = struct { runtime: Str, action: Str, method: Str, state: Str, version: Str, message: Str, output: Str };
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        var jobs: std.json.ArrayHashMap(Info) = .{};
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (&self.jobs, 0..) |*j, i| {
            const r = &j.result;
            if (r.state == .idle) continue;
            const id = @tagName(@as(Runtime, @fromBackingInt(@intCast(i))));
            try jobs.map.put(tmp, id, .{
                .runtime = id,
                .action = if (j.upgrade) "update" else "install",
                .method = @tagName(j.method),
                .state = @tagName(r.state),
                .version = r.ver[0..r.ver_len],
                .message = r.message,
                .output = if (r.state == .failed) try discover.dupeUtf8Sanitized(tmp, std.mem.trim(u8, r.output[0..r.output_len], " \r\n\t")) else "",
            });
        }
        return std.json.Stringify.valueAlloc(a, .{ .jobs = jobs, .options = struct {}{} }, .{});
    }
};

fn npmPackage(rt: Runtime) ?Str {
    return switch (rt) {
        .codex => "@openai/codex@latest",
        .claude => "@anthropic-ai/claude-code@latest",
        .pi => "@earendil-works/pi-coding-agent@latest",
        .dim => "dimcode-alpha@alpha",
        .opencode => "@opencode/cli@2",
        .agy => null,
    };
}

// Always resolve through the same configuration and search order as the provider card.
// A test fixture must never fall through to a real installation on the host.
fn resolve(a: Allocator, env: *const discover.Env, settings: std.json.Value, rt: Runtime, npm: bool) !?Str {
    const paths: []const Str = if (env.get("KEPHAL_TEST_RUNTIME_DIR")) |dir| &[_]Str{dir} else try discover.searchDirsAlloc(a, env);
    if (npm) return discover.resolveInDirsAlloc(a, "npm", paths, env.get("PATHEXT"));
    const spec = discover.findSpec(@tagName(rt)) orelse return error.InvalidParams;
    const configured = discover.configuredOrEnvExecutable(env, settings, spec);
    return discover.resolveRuntimeAlloc(a, spec, configured, paths, env.get("PATHEXT"));
}

fn stopDimDaemons(a: Allocator, gpa: Allocator, data_dir: Str, exe: Str, env: *std.process.Environ.Map, job: *Job, result: *Result) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const legacy = if (std.mem.eql(u8, std.fs.path.basename(data_dir), ".kephal"))
        try std.fs.path.join(a, &.{ std.fs.path.dirname(data_dir) orelse ".", ".vortex", "runtime-profiles", "dim", "home" })
    else
        "";
    const current = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "dim", "home" });
    const configured = try a.dupe(u8, std.mem.trim(u8, env.get("DIMCODE_HOME") orelse "", " \t\r\n"));
    // Each product home has a separate server, but they share the updater lock.
    for ([_]?Str{ null, current, legacy, configured }) |home| {
        var args = [_]Str{ "--home", "", "daemon", "stop" };
        if (home) |path| {
            if (path.len == 0) continue;
            const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (stat.kind != .directory) continue;
            args[1] = path;
            // Expand the quoted path once in cmd.exe, including spaces and ampersands.
            if (windows and (std.ascii.endsWithIgnoreCase(exe, ".cmd") or std.ascii.endsWithIgnoreCase(exe, ".bat"))) {
                if (std.mem.indexOfAny(u8, path, "\"\r\n") != null) return error.InvalidPath;
                try env.put("KEPHAL_DIM_STOP_HOME", try std.fmt.allocPrint(a, "\"{s}\"", .{path}));
                args[1] = "%KEPHAL_DIM_STOP_HOME%";
            }
        }
        const argv = try discover.fixedCliArgv(a, exe, if (home == null) args[2..] else &args, env);
        try runCommand(gpa, argv, env, &job.cancel, result);
    }
    io.sleep(.fromMilliseconds(300), .awake) catch {};
}

fn dimNpmPrefix(a: Allocator, exe: Str, output: Str) !?Str {
    if (!windows or !std.ascii.eqlIgnoreCase(std.fs.path.basename(exe), "dima.cmd") or
        std.mem.indexOf(u8, output, "npm: program not found") == null) return null;
    const prefix = std.fs.path.dirname(exe) orelse return null;
    const launcher = try std.fs.path.join(a, &.{ prefix, "node_modules", "dimcode-alpha", "bin", "dimcode.mjs" });
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), launcher, .{}) catch return null;
    return prefix;
}

fn openCodeNpmPrefix(a: Allocator, exe: Str) !?Str {
    if (!windows) return null;
    const base = std.fs.path.basename(exe);
    if (!std.ascii.eqlIgnoreCase(base, "opencode2.cmd") and !std.ascii.eqlIgnoreCase(base, "opencode.cmd")) return null;
    const prefix = std.fs.path.dirname(exe) orelse return null;
    const pkg = try std.fs.path.join(a, &.{ prefix, "node_modules", "@opencode", "cli", "package.json" });
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), pkg, .{}) catch return null;
    return prefix;
}

fn execute(gpa: Allocator, data_dir: Str, rt: Runtime, settings_json: Str, job: *Job, result: *Result, installed_path: *?[]u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, a, settings_json, .{});
    const env: discover.Env = .{ .map = try discover.childEnvAlloc(a) };
    const probe_env = try auth.buildRuntimeEnvAlloc(a, &env.map, settings, @tagName(rt), &.{});
    const exe = try resolve(a, &env, settings, rt, false);
    var before: Str = "";
    if (job.upgrade) {
        const prev = try discover.verifyExecutableAlloc(a, exe orelse return error.RuntimeNotFound, 8000, &probe_env);
        if (!prev.available) return error.VerificationFailed;
        if (rt == .opencode and !discover.isOpenCode2(prev.version)) return error.OpenCode2Required;
        before = prev.version;
    }

    var child_env = try probe_env.clone(a);
    // Auto checks stay silent and suppressed. Only the explicit update command
    // can opt into the CLI's own updater, never the before/after version probes.
    if (rt == .agy) _ = child_env.swapRemove("AGY_CLI_DISABLE_AUTO_UPDATE");
    if (rt == .claude) _ = child_env.swapRemove("DISABLE_AUTOUPDATER");
    if (rt == .pi) {
        _ = child_env.swapRemove("PI_OFFLINE");
        _ = child_env.swapRemove("PI_SKIP_VERSION_CHECK");
    }
    try child_env.put("NO_COLOR", "1");
    const npm = job.method == .npm;
    const cmd = if (npm) try resolve(a, &env, settings, rt, true) orelse return error.NpmNotFound else exe orelse return error.RuntimeNotFound;
    const args: []const Str = if (npm)
        &.{ "install", "-g", npmPackage(rt) orelse return error.NoSupportedInstaller }
    else switch (rt) {
        .pi => &.{ "update", "--self" },
        .opencode => &.{"upgrade"},
        else => &.{"update"},
    };
    if (rt == .dim and job.upgrade) {
        try stopDimDaemons(a, gpa, data_dir, exe.?, &child_env, job, result);
        result.output_len = 0;
    }

    const argv = try discover.fixedCliArgv(a, cmd, args, &child_env);
    runCommand(gpa, argv, &child_env, &job.cancel, result) catch |err| {
        if (err != error.CommandFailed or npm or !job.upgrade) return err;
        const prefix = if (rt == .dim)
            try dimNpmPrefix(a, cmd, result.output[0..result.output_len]) orelse return err
        else if (rt == .opencode)
            try openCodeNpmPrefix(a, cmd) orelse return err
        else
            return err;
        const npm_path = try resolve(a, &env, settings, rt, true) orelse return error.NpmNotFound;
        try child_env.put("npm_config_prefix", prefix);
        const retry = try discover.fixedCliArgv(a, npm_path, &.{ "install", "-g", npmPackage(rt) orelse return err }, &child_env);
        result.output_len = 0;
        try runCommand(gpa, retry, &child_env, &job.cancel, result);
    };

    const installed = try resolve(a, &env, settings, rt, false) orelse return error.RuntimeNotFound;
    const after = try discover.verifyExecutableAlloc(a, installed, 8000, &probe_env);
    if (!after.available or version.extractSemver(after.version).len == 0) return error.VerificationFailed;
    if (rt == .opencode and !discover.isOpenCode2(after.version)) return error.OpenCode2Required;
    result.setVersion(after.version);
    if (job.upgrade and !version.isNewerVersion(before, after.version)) return error.VersionUnchanged;
    installed_path.* = try gpa.dupe(u8, installed);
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
const Watch = struct {
    id: std.process.Child.Id,
    group: if (windows) ?std.os.windows.HANDLE else void,
    cancel: *const std.atomic.Value(bool),
    done: std.atomic.Value(bool) = .init(false),
    expired: bool = false,

    fn run(w: *Watch) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
        while (!w.done.load(.acquire)) {
            w.expired = std.Io.Clock.awake.now(io).toMilliseconds() >= deadline;
            if (w.expired or w.cancel.load(.acquire)) {
                if (windows) if (w.group) |group| {
                    if (WinJob.TerminateJobObject(group, 1) != 0) return;
                };
                processes.terminateChild(w.id, true);
                return;
            }
            io.sleep(.fromMilliseconds(50), .awake) catch break;
        }
    }
};

fn runCommand(a: Allocator, argv: []const Str, env: *const std.process.Environ.Map, cancel: *const std.atomic.Value(bool), result: *Result) !void {
    if (cancel.load(.acquire)) return error.Canceled;
    var threaded = std.Io.Threaded.init(a, .{ .environ = @import("../workspace/workspace.zig").processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = processes.child_pgid,
        .create_no_window = true,
    });
    defer child.kill(io);
    const group = if (windows) WinJob.attach(child.id.?) else {};
    defer if (windows) {
        if (group) |handle| std.os.windows.CloseHandle(handle);
    };
    var storage: std.Io.File.MultiReader.Buffer(2) = undefined;
    var streams: std.Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    var watch: Watch = .{ .id = child.id.?, .group = group, .cancel = cancel };
    {
        const monitor = try std.Thread.spawn(.{}, Watch.run, .{&watch});
        defer {
            watch.done.store(true, .release);
            monitor.join();
        }
        while (streams.fill(1024, .none)) |_| {
            for (0..2) |i| {
                const reader = streams.reader(i);
                const bytes = reader.buffered();
                result.append(bytes);
                reader.toss(bytes.len);
            }
        } else |err| if (err != error.EndOfStream) return err;
        // Installers may close both output streams before finishing. Keep the
        // watchdog alive until the process exits, without releasing its handle.
        if (windows and WinJob.WaitForSingleObject(watch.id, 0xffffffff) != 0) return error.WaitFailed;
    }
    if (watch.expired) return error.Timeout;
    if (cancel.load(.acquire)) return error.Canceled;
    try streams.checkAnyError();
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.CommandFailed;
}

test "installer rejects unrecognized methods and runtimes before starting a process" {
    const t = std.testing;
    const d = try @import("../core/actor.zig").Daemon.init(t.allocator, ":memory:", "test", "test", "test");
    defer d.deinit();
    try t.expectError(error.InvalidParams, d.dispatchRpc("runtime.install", "", "{\"Runtime\":\"unknown\",\"Upgrade\":true}", false));
    try t.expectError(error.InvalidParams, d.dispatchRpc("runtime.install", "", "{\"Runtime\":\"pi\",\"Method\":\"shell\",\"Upgrade\":true}", false));
    try t.expectEqual(@as(usize, 0), d.install_mgr.runningJobCount());
}

test "Windows Pi update rejects a successful exit with an unchanged version and reports command failure" {
    if (!windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const shim = "agent & pi.cmd";
    const version_only = "@echo off\r\nif \"%1\"==\"--version\" (echo 1.8.0 & exit /b 0)\r\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = shim, .data = version_only ++ "if not \"%*\"==\"update --self\" exit /b 1\r\nexit /b 0\r\n" });
    const path = try tmp.dir.realPathFileAlloc(t.io, shim, a);
    defer a.free(path);
    const settings = try std.json.Stringify.valueAlloc(a, .{ .runtimes = .{ .pi = .{ .executable = path } } }, .{});
    defer a.free(settings);
    var job: Job = .{ .upgrade = true };
    var result: Result = .{};
    var installed_path: ?[]u8 = null;
    defer if (installed_path) |p| a.free(p);
    try t.expectError(error.VersionUnchanged, execute(a, "", .pi, settings, &job, &result, &installed_path));
    try tmp.dir.writeFile(t.io, .{ .sub_path = shim, .data = version_only ++ "echo test_failure 1>&2\r\nexit /b 3\r\n" });
    try t.expectError(error.CommandFailed, execute(a, "", .pi, settings, &job, &result, &installed_path));
    try t.expect(std.mem.indexOf(u8, result.output[0..result.output_len], "test_failure") != null);
}

test "Windows Dim stops current and legacy homes and only retries a missing npm launcher" {
    if (!windows) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "a & b/.kephal/runtime-profiles/dim/home", "a & b/.vortex/runtime-profiles/dim/home", "node_modules/dimcode-alpha/bin" }) |path|
        try tmp.dir.createDirPath(t.io, path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "dima.cmd", .data =
        \\@echo off
        \\if "%~1"=="--version" (echo 0.1.0-alpha.32 & exit /b 0)
        \\if "%~1"=="daemon" exit /b 0
        \\if "%~1"=="--home" (
        \\  if not "%~3 %~4"=="daemon stop" exit /b 1
        \\  echo stopped > "%~2\marker"
        \\  exit /b 0
        \\)
        \\echo DimCode is currently running 1>&2
        \\exit /b 1
        \\
    });
    const exe = try tmp.dir.realPathFileAlloc(t.io, "dima.cmd", a);
    const dir = try std.fs.path.join(a, &.{ std.fs.path.dirname(exe).?, "a & b", ".kephal" });
    const settings = try std.json.Stringify.valueAlloc(a, .{ .runtimes = .{ .dim = .{ .executable = exe } } }, .{});
    var job: Job = .{ .upgrade = true };
    var result: Result = .{};
    var installed_path: ?[]u8 = null;
    defer if (installed_path) |p| t.allocator.free(p);
    try t.expectError(error.CommandFailed, execute(t.allocator, dir, .dim, settings, &job, &result, &installed_path));
    try tmp.dir.access(t.io, "a & b/.kephal/runtime-profiles/dim/home/marker", .{});
    try tmp.dir.access(t.io, "a & b/.vortex/runtime-profiles/dim/home/marker", .{});
    const missing = "Error: npm: program not found";
    try t.expect(try dimNpmPrefix(a, exe, missing) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "node_modules/dimcode-alpha/bin/dimcode.mjs", .data = "" });
    try t.expect(try dimNpmPrefix(a, exe, result.output[0..result.output_len]) == null);
    try t.expectEqualStrings(std.fs.path.dirname(exe).?, (try dimNpmPrefix(a, exe, missing)).?);
}
