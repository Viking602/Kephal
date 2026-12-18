//! One cancellable, non-interactive CLI management job per provider.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const discover = @import("discover.zig");
const auth = @import("auth.zig");
const version = @import("version.zig");
const processes = @import("thread_lock.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const native = @import("native_cli.zig");
const Runtime = native.Runtime;
const Method = enum { official, npm };
const State = enum { idle, running, succeeded, failed, cancelled };
const Daemon = @import("../core/actor.zig").Daemon;
const command_timeout_ms = 300_000;
// A standalone OpenCode update can download over 100 MiB. Keep cancellation
// responsive while giving slow downloads more time than a local CLI command.
const download_timeout_ms = 2 * 60 * 60 * 1000;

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

    pub fn appendStream(r: *Result, _: usize, bytes: Str) void {
        r.append(bytes);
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

    pub fn start(self: *Manager, daemon: *Daemon, params: Params) !void {
        const rt = std.meta.stringToEnum(Runtime, params.Runtime) orelse return error.InvalidParams;
        const method = if (params.Method.len > 0)
            std.meta.stringToEnum(Method, params.Method) orelse return error.InvalidParams
        else
            Method.official;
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

    fn worker(self: *Manager, daemon: *Daemon, rt: Runtime, settings: []u8) void {
        defer daemon.allocator.free(settings);
        const job = &self.jobs[@backingInt(rt)];
        var result: Result = .{ .state = .succeeded };
        var installed_path: ?[]u8 = null;
        defer if (installed_path) |p| daemon.allocator.free(p);
        const latest = if (rt == .opencode and job.upgrade) cachedOpenCodeVersion(daemon) else null;
        defer if (latest) |v| daemon.allocator.free(v);
        execute(daemon.allocator, daemon.data_dir, rt, settings, latest orelse "", job, &result, &installed_path) catch |err| {
            result.state = if (err == error.Canceled or job.cancel.load(.acquire)) .cancelled else .failed;
            result.message = if (result.state == .cancelled) "Canceled" else @errorName(err);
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

fn cachedOpenCodeVersion(daemon: *Daemon) ?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    daemon.actor_mu.lockUncancelable(io);
    defer daemon.actor_mu.unlock(io);
    const Catalog = struct { opencode: struct { LatestVersion: Str = "" } = .{} };
    const parsed = std.json.parseFromSlice(Catalog, daemon.allocator, daemon.probe_json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const latest = parsed.value.opencode.LatestVersion;
    if (latest.len == 0 or !std.mem.eql(u8, latest, version.extractSemver(latest)) or version.majorVersion(latest) != 2) return null;
    return daemon.allocator.dupe(u8, latest) catch null;
}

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
fn resolve(a: Allocator, data_dir: Str, env: *const discover.Env, settings: std.json.Value, rt: Runtime, npm: bool) !?Str {
    const paths: []const Str = if (env.get("KEPHAL_TEST_RUNTIME_DIR")) |dir| &[_]Str{dir} else try discover.searchDirsAlloc(a, env);
    if (npm) return discover.resolveInDirsAlloc(a, "npm", paths, env.get("PATHEXT"));
    const spec = discover.findSpec(@tagName(rt)) orelse return error.InvalidParams;
    const configured = discover.configuredOrEnvExecutable(env, settings, spec);
    return discover.resolveRuntimeAlloc(a, if (env.get("KEPHAL_TEST_RUNTIME_DIR") != null) "" else data_dir, spec, configured, paths, env.get("PATHEXT"));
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
        try runCommand(gpa, argv, env, &job.cancel, result, command_timeout_ms);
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

// A different Node installation can be first on PATH. Only use npm when the
// selected launcher actually belongs to the package under this very prefix.
fn runtimeNpmPrefix(a: Allocator, rt: Runtime, exe: Str) !?Str {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    const pkg: Str = switch (rt) {
        .pi => "@earendil-works/pi-coding-agent",
        .opencode => "@opencode/cli",
        else => return null,
    };
    const bin = std.fs.path.dirname(exe) orelse return null;
    const base = std.fs.path.basename(exe);
    if (windows) {
        if (rt == .pi and !std.ascii.eqlIgnoreCase(base, "pi.cmd")) return null;
        if (rt == .opencode and !std.ascii.eqlIgnoreCase(base, "opencode2.cmd") and !std.ascii.eqlIgnoreCase(base, "opencode.cmd")) return null;
        const manifest = try std.fs.path.join(a, &.{ bin, "node_modules", pkg, "package.json" });
        cwd.access(io, manifest, .{}) catch return null;
        return bin;
    }
    if (!std.mem.eql(u8, std.fs.path.basename(bin), "bin")) return null;
    if (rt == .pi and !std.mem.eql(u8, base, "pi")) return null;
    if (rt == .opencode and !std.mem.eql(u8, base, "opencode") and !std.mem.eql(u8, base, "opencode2")) return null;
    const prefix = std.fs.path.dirname(bin) orelse return null;
    const root = try std.fs.path.join(a, &.{ prefix, "lib", "node_modules", pkg });
    const manifest = try std.fs.path.join(a, &.{ root, "package.json" });
    cwd.access(io, manifest, .{}) catch return null;
    const actual = cwd.realPathFileAlloc(io, exe, a) catch return null;
    const package_dir = cwd.realPathFileAlloc(io, root, a) catch return null;
    if (!std.mem.startsWith(u8, actual, package_dir) or actual.len <= package_dir.len or actual[package_dir.len] != '/') return null;
    return prefix;
}

fn setNpmPrefix(env: *std.process.Environ.Map, prefix: Str) !void {
    _ = env.swapRemove("NPM_CONFIG_PREFIX");
    try env.put("npm_config_prefix", prefix);
}

// npm moves the current CLI out of the way before fetching the package.
// Download and verify in an isolated prefix first. Cancellation and network
// failures during this step leave the working installation intact.
fn upgradeNpmPi(a: Allocator, gpa: Allocator, data_dir: Str, prefix: Str, npm: Str, before: Str, env: *std.process.Environ.Map, job: *Job, result: *Result) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const stage = try std.fs.path.join(a, &.{ data_dir, try std.fmt.allocPrint(a, "pi-update-{s}", .{std.fmt.bytesToHex(nonce, .lower)}) });
    try std.Io.Dir.cwd().createDir(io, stage, if (windows) .default_dir else .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, stage) catch {};
    try setNpmPrefix(env, stage);
    const flags = [_]Str{ "install", "-g", "--ignore-scripts", "--no-fund", "--no-audit" };
    const fetch_args = flags ++ [_]Str{npmPackage(.pi).?};
    const fetch = try discover.fixedCliArgv(a, npm, &fetch_args, env);
    try runCommand(gpa, fetch, env, &job.cancel, result, download_timeout_ms);
    const staged = try std.fs.path.join(a, &.{ stage, if (windows) "pi.cmd" else "bin/pi" });
    const check = try discover.verifyExecutableAlloc(a, staged, 8000, env);
    const target = version.extractSemver(check.version);
    if (!check.available or target.len == 0) return error.VerificationFailed;
    if (!version.isNewerVersion(before, target)) return error.VersionUnchanged;

    // Pin the verified version. Let npm finish the short offline replacement
    // even if a cancellation arrives while it is relinking bin/pi.
    try setNpmPrefix(env, prefix);
    const spec = try std.fmt.allocPrint(a, "@earendil-works/pi-coding-agent@{s}", .{target});
    const install_args = flags ++ [_]Str{ "--offline", spec };
    const install = try discover.fixedCliArgv(a, npm, &install_args, env);
    if (job.cancel.load(.acquire)) return error.Canceled;
    const committing: std.atomic.Value(bool) = .init(false);
    result.output_len = 0;
    try runCommand(gpa, install, env, &committing, result, command_timeout_ms);
}

fn execute(gpa: Allocator, data_dir: Str, rt: Runtime, settings_json: Str, latest: Str, job: *Job, result: *Result, installed_path: *?[]u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, a, settings_json, .{});
    const env: discover.Env = .{ .map = try discover.childEnvAlloc(a) };
    var probe_env = try auth.buildRuntimeEnvAlloc(a, &env.map, settings, @tagName(rt), &.{});
    const spec = discover.findSpec(@tagName(rt)).?;
    const pinned = std.mem.trim(u8, discover.configuredOrEnvExecutable(&env, settings, spec), " \t\r\n").len != 0;
    const managed = job.method == .official and !pinned and env.get("KEPHAL_TEST_RUNTIME_DIR") == null;
    if (!job.upgrade and job.method == .official and !managed) return error.CustomExecutable;
    if (spec.profile_env) |apply| try apply(a, std.Io.Threaded.global_single_threaded.io(), data_dir, &probe_env);
    const exe = try resolve(a, data_dir, &env, settings, rt, false);
    var before: Str = "";
    if (job.upgrade) {
        const prev = try discover.verifyExecutableAlloc(a, exe orelse return error.RuntimeNotFound, 8000, &probe_env);
        if (!prev.available or version.extractSemver(prev.version).len == 0) return error.VerificationFailed;
        if (rt == .opencode and !discover.isOpenCode2(prev.version) and !managed) return error.OpenCode2Required;
        before = prev.version;
    }

    // Automatic installs and upgrades use a private release, even if PATH points at npm.
    if (managed) {
        const stage = try native.prepare(a, data_dir, rt, before, &probe_env, &job.cancel, result);
        errdefer stage.discard();
        const path = try gpa.dupe(u8, stage.exe);
        errdefer gpa.free(path);
        if (rt == .dim and job.upgrade) try stopDimDaemons(a, gpa, data_dir, exe.?, &probe_env, job, result);
        try stage.activate(&job.cancel);
        installed_path.* = path;
        result.setVersion(stage.ver);
        return;
    }
    var child_env = try probe_env.clone(a);
    // Auto checks stay silent and suppressed. Only the explicit update command
    // can opt into the CLI's own updater, never the before/after version probes.
    if (rt == .agy) _ = child_env.swapRemove("AGY_CLI_DISABLE_AUTO_UPDATE");
    if (rt == .claude) _ = child_env.swapRemove("DISABLE_AUTOUPDATER");
    if (rt == .opencode) _ = child_env.swapRemove("OPENCODE_DISABLE_AUTOUPDATE");
    if (rt == .pi) {
        _ = child_env.swapRemove("PI_OFFLINE");
        _ = child_env.swapRemove("PI_SKIP_VERSION_CHECK");
    }
    try child_env.put("NO_COLOR", "1");
    const pi_prefix = if (rt == .pi and job.upgrade) try runtimeNpmPrefix(a, rt, exe.?) else null;
    const npm = job.method == .npm or pi_prefix != null;
    const cmd = if (npm) try resolve(a, data_dir, &env, settings, rt, true) orelse return error.NpmNotFound else exe orelse return error.RuntimeNotFound;
    const args: []const Str = if (npm)
        &.{ "install", "-g", npmPackage(rt) orelse return error.NoSupportedInstaller }
    else switch (rt) {
        .pi => &.{ "update", "--self" },
        // Reuse the version from the provider card. A second check in the CLI
        // can time out or reset even after the daemon found the release.
        .opencode => if (version.isNewerVersion(before, latest)) &.{ "upgrade", latest } else &.{"upgrade"},
        else => &.{"update"},
    };
    if (rt == .dim and job.upgrade) {
        try stopDimDaemons(a, gpa, data_dir, exe.?, &child_env, job, result);
        result.output_len = 0;
    }

    if (pi_prefix) |prefix| {
        try upgradeNpmPi(a, gpa, data_dir, prefix, cmd, before, &child_env, job, result);
    } else {
        const timeout_ms: i64 = if (rt == .pi or rt == .opencode) download_timeout_ms else command_timeout_ms;
        const argv = try discover.fixedCliArgv(a, cmd, args, &child_env);
        runCommand(gpa, argv, &child_env, &job.cancel, result, timeout_ms) catch |err| {
            if (err != error.CommandFailed or npm or !job.upgrade) return err;
            const prefix = if (rt == .dim)
                try dimNpmPrefix(a, cmd, result.output[0..result.output_len]) orelse return err
            else if (rt == .opencode)
                try runtimeNpmPrefix(a, rt, cmd) orelse return err
            else
                return err;
            const npm_path = try resolve(a, data_dir, &env, settings, rt, true) orelse return error.NpmNotFound;
            try setNpmPrefix(&child_env, prefix);
            const retry = try discover.fixedCliArgv(a, npm_path, &.{ "install", "-g", npmPackage(rt) orelse return err }, &child_env);
            result.output_len = 0;
            try runCommand(gpa, retry, &child_env, &job.cancel, result, timeout_ms);
        };
    }

    const installed = try resolve(a, data_dir, &env, settings, rt, false) orelse return error.RuntimeNotFound;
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
    timeout_ms: i64,
    done: std.atomic.Value(bool) = .init(false),
    expired: bool = false,

    fn run(w: *Watch) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + w.timeout_ms;
        while (!w.done.load(.acquire)) {
            w.expired = std.Io.Clock.awake.now(io).toMilliseconds() >= deadline;
            if (w.expired or w.cancel.load(.acquire)) {
                if (windows) if (w.group) |group| {
                    if (WinJob.TerminateJobObject(group, 1) != 0) return;
                };
                // A POSIX wait can complete while the watchdog wakes up.
                // Target the installer's process group only, never a recycled PID.
                if (windows) processes.terminateChild(w.id, true) else processes.killCancelledGroup(w.id);
                return;
            }
            io.sleep(.fromMilliseconds(50), .awake) catch break;
        }
    }
};

fn runCommand(a: Allocator, argv: []const Str, env: *const std.process.Environ.Map, cancel: *const std.atomic.Value(bool), result: *Result, timeout_ms: i64) !void {
    return runStreaming(a, argv, env, cancel, result, timeout_ms);
}

/// Drain both pipes as the installer writes them. A log sink can retain
/// partial lines independently for stdout (0) and stderr (1).
pub fn runStreaming(a: Allocator, argv: []const Str, env: *const std.process.Environ.Map, cancel: *const std.atomic.Value(bool), sink: anytype, timeout_ms: i64) !void {
    if (cancel.load(.acquire)) return error.Canceled;
    const io = @import("../workspace/workspace.zig").sharedProcIo();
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
    var watch: Watch = .{ .id = child.id.?, .group = group, .cancel = cancel, .timeout_ms = timeout_ms };
    var term: std.process.Child.Term = undefined;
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
                if (bytes.len != 0) sink.appendStream(i, bytes);
                reader.toss(bytes.len);
            }
        } else |err| if (err != error.EndOfStream) return err;
        // Installers may close both output streams before finishing. Keep the
        // watchdog alive until the process exits, without releasing its handle.
        if (windows and WinJob.WaitForSingleObject(watch.id, 0xffffffff) != 0) return error.WaitFailed;
        if (!windows) term = try child.wait(io);
    }
    if (watch.expired) return error.Timeout;
    if (cancel.load(.acquire)) return error.Canceled;
    try streams.checkAnyError();
    if (windows) term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.CommandFailed;
}

test "live installer can be cancelled on first output even after both pipes close" {
    if (windows) return error.SkipZigTest;
    const Sink = struct {
        cancel: std.atomic.Value(bool) = .init(false),
        pub fn appendStream(s: *@This(), _: usize, bytes: Str) void {
            if (bytes.len > 0) s.cancel.store(true, .release);
        }
    };
    var sink: Sink = .{};
    var env = discover.Env.initEmpty(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.Canceled, runStreaming(std.testing.allocator, &.{
        "/bin/sh", "-c", "printf downloading; exec 1>&- 2>&-; exec /bin/sleep 5",
    }, &env.map, &sink.cancel, &sink, 2000));
    try std.testing.expect(sink.cancel.load(.acquire));
}

test "installer rejects unrecognized methods and runtimes before starting a process" {
    const t = std.testing;
    const d = try @import("../core/actor.zig").Daemon.init(t.allocator, ":memory:", "test", "test", "test");
    defer d.deinit();
    try t.expectError(error.InvalidParams, d.dispatchRpc("runtime.install", "", "{\"Runtime\":\"unknown\",\"Upgrade\":true}", false));
    try t.expectError(error.InvalidParams, d.dispatchRpc("runtime.install", "", "{\"Runtime\":\"pi\",\"Method\":\"shell\",\"Upgrade\":true}", false));
    try t.expectEqual(@as(usize, 0), d.install_mgr.runningJobCount());
}

test "OpenCode upgrades to the probed v2 release using the selected launcher" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "opencode2", .flags = .{ .permissions = .executable_file }, .data =
        \\#!/bin/sh
        \\if [ "$1" = --version ]; then
        \\  if [ -f "$0.done" ]; then echo 'opencode v2.5.1'; else echo 'opencode v2.2.5'; fi
        \\  exit 0
        \\fi
        \\[ -z "$OPENCODE_DISABLE_AUTOUPDATE" ] && [ "$*" = 'upgrade 2.5.1' ] && echo ok > "$0.done"
    });
    const exe = try tmp.dir.realPathFileAlloc(t.io, "opencode2", a);
    defer a.free(exe);
    const settings = try std.json.Stringify.valueAlloc(a, .{ .runtimes = .{ .opencode = .{
        .executable = exe,
        .env = &.{.{ .key = "OPENCODE_DISABLE_AUTOUPDATE", .value = "true" }},
    } } }, .{});
    defer a.free(settings);
    const d = try Daemon.init(a, ":memory:", "test", "test", "test");
    defer d.deinit();
    for ([_]Str{ "2.5.1 && echo", "1.4.0", "2.5.1" }) |v| {
        const catalog = try std.json.Stringify.valueAlloc(a, .{ .opencode = .{ .LatestVersion = v, .Available = true } }, .{});
        a.free(d.probe_json);
        d.probe_json = catalog;
        if (!std.mem.eql(u8, v, "2.5.1")) try t.expect(cachedOpenCodeVersion(d) == null);
    }
    const target = cachedOpenCodeVersion(d) orelse return error.MissingVersion;
    defer a.free(target);
    var job: Job = .{ .upgrade = true };
    var result: Result = .{};
    var path: ?[]u8 = null;
    defer if (path) |p| a.free(p);
    try execute(a, "", .opencode, settings, target, &job, &result, &path);
    try t.expectEqualStrings(exe, path.?);
    try t.expectEqualStrings("opencode v2.5.1", result.ver[0..result.ver_len]);
}

test "npm Pi stages before replacing the original prefix and refuses failed or stale downloads" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const module = "custom prefix/lib/node_modules/@earendil-works/pi-coding-agent";
    try tmp.dir.createDirPath(t.io, module);
    try tmp.dir.createDirPath(t.io, "custom prefix/bin");
    try tmp.dir.writeFile(t.io, .{ .sub_path = module ++ "/package.json", .data = "{}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = module ++ "/cli.js", .data = "#!/bin/sh\necho 1.9.1\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.symLink(t.io, "../lib/node_modules/@earendil-works/pi-coding-agent/cli.js", "custom prefix/bin/pi", .{});
    const data_dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const exe = try std.fs.path.join(a, &.{ data_dir, "custom prefix/bin/pi" });
    const prefix = try runtimeNpmPrefix(a, .pi, exe) orelse return error.MissingPrefix;
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ data_dir, "custom prefix" }), prefix);
    const npm = try std.fs.path.join(a, &.{ data_dir, "npm" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "npm", .flags = .{ .permissions = .executable_file }, .data =
        \\#!/bin/sh
        \\set -eu
        \\if [ "$npm_config_prefix" = "$EXPECTED_PREFIX" ]; then
        \\  case "$*" in
        \\    *"--offline @earendil-works/pi-coding-agent@1.10.0") echo ok > "$EXPECTED_PREFIX/installed" ;;
        \\    *) exit 10 ;;
        \\  esac
        \\else
        \\  [ "$STAGE" != fail ] || exit 8
        \\  mkdir -p "$npm_config_prefix/bin"
        \\  printf '#!/bin/sh\necho %s\n' "$STAGE" > "$npm_config_prefix/bin/pi"
        \\  chmod +x "$npm_config_prefix/bin/pi"
        \\fi
    });
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("EXPECTED_PREFIX", prefix);
    var job: Job = .{ .upgrade = true };
    var result: Result = .{};
    try env.put("STAGE", "fail");
    try t.expectError(error.CommandFailed, upgradeNpmPi(a, t.allocator, data_dir, prefix, npm, "1.9.1", &env, &job, &result));
    try env.put("STAGE", "1.9.1");
    try t.expectError(error.VersionUnchanged, upgradeNpmPi(a, t.allocator, data_dir, prefix, npm, "1.9.1", &env, &job, &result));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "custom prefix/installed", .{}));
    try env.put("STAGE", "1.10.0");
    try upgradeNpmPi(a, t.allocator, data_dir, prefix, npm, "1.9.1", &env, &job, &result);
    try tmp.dir.access(t.io, "custom prefix/installed", .{});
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
    try t.expectError(error.VersionUnchanged, execute(a, "", .pi, settings, "", &job, &result, &installed_path));
    try tmp.dir.writeFile(t.io, .{ .sub_path = shim, .data = version_only ++ "echo test_failure 1>&2\r\nexit /b 3\r\n" });
    try t.expectError(error.CommandFailed, execute(a, "", .pi, settings, "", &job, &result, &installed_path));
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
    try t.expectError(error.CommandFailed, execute(t.allocator, dir, .dim, settings, "", &job, &result, &installed_path));
    try tmp.dir.access(t.io, "a & b/.kephal/runtime-profiles/dim/home/marker", .{});
    try tmp.dir.access(t.io, "a & b/.vortex/runtime-profiles/dim/home/marker", .{});
    const missing = "Error: npm: program not found";
    try t.expect(try dimNpmPrefix(a, exe, missing) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "node_modules/dimcode-alpha/bin/dimcode.mjs", .data = "" });
    try t.expect(try dimNpmPrefix(a, exe, result.output[0..result.output_len]) == null);
    try t.expectEqualStrings(std.fs.path.dirname(exe).?, (try dimNpmPrefix(a, exe, missing)).?);
}
