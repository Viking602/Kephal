//! Sandboxed agent turns: the agent CLI process of a turn (codex, claude, pi, agy,
//! opencode) runs inside the backend chosen in Settings > Sandbox. This ports Go
//! internal/app/sandbox.go (applySandboxToSpec, resolveSandbox with purpose
//! "agent") and the runtime openSandboxed launch helpers.
//!
//! Rules (same as Go):
//! - Backend "none" runs the agent on the host, unchanged.
//! - A backend that cannot run fails the turn with a clear message. There is no
//!   silent fallback to the host.
//! - DimCode runs inside one shared, detached app-server daemon, so it runs on the
//!   host with a warning.
//! - Title turns stay on the host (no tools, no project access).
//! - A DAG agent node uses the sandbox_cfg of its node, like a DAG shell node.
//!
//! The Zig runtimes keep their configuration in the default host locations
//! (~/.claude, ~/.codex, ~/.pi/agent) instead of the profiles that Go stages in
//! the data dir. Those locations are exposed writable as runtime profiles, like
//! the Go profile dirs.
const std = @import("std");
const builtin = @import("builtin");
const launch = @import("launch.zig");
const sandbox = @import("sandbox.zig");
const discover = @import("../runtime/discover.zig");
const Daemon = @import("../core/actor.zig").Daemon;
const router = @import("../core/router.zig");

const Allocator = std.mem.Allocator;

/// Environment variables the sandbox sets for the agent (Go BackendEnv / SignatureEnv).
pub const backend_env = "KEPHAL_SANDBOX";
pub const signature_env = "KEPHAL_SANDBOX_SIG";

/// The sandbox decision of one agent turn. All memory is in `arena`.
pub const Sandbox = struct {
    arena: std.heap.ArenaAllocator,
    /// Effective backend id; "none" runs on the host.
    backend: []const u8 = "none",
    cfg: launch.Config = .{},
    launch: launch.Launch = .{ .cwd = "", .executable = "" },
    /// True when the agent process runs inside a backend.
    active: bool = false,
    /// Set when the turn must fail: the backend cannot run.
    err: []const u8 = "",
    /// Set when isolation is weaker than requested (logged, the turn runs).
    warning: []const u8 = "",
    /// Go Policy.Signature of the resolved policy.
    signature: []const u8 = "",
    /// Warm pool key part: the executable plus the signature.
    exe_key: []const u8 = "",

    pub fn deinit(self: *Sandbox) void {
        self.arena.deinit();
    }
};

/// What a turn needs from Kephal (Go sandboxLaunch with purpose "agent").
pub const Request = struct {
    runtime: []const u8,
    executable: []const u8,
    cwd: []const u8,
    data_dir: []const u8 = "",
    kephal_exe: []const u8 = "",
    /// Thread role (Go Thread.Role).
    role: []const u8 = "",
    /// DAG agent node: the node sandbox and the run dir.
    node: ?launch.NodeSandbox = null,
    run_dir: []const u8 = "",
};

/// Resolve the sandbox of one agent turn. Reads the settings, the thread role and
/// the DAG node of the thread under actor_mu, then resolves the policy without it.
pub fn prepare(gpa: Allocator, daemon: *Daemon, thread_id: []const u8, runtime: []const u8, exe: []const u8, cwd: []const u8) Sandbox {
    var sb: Sandbox = .{ .arena = .init(gpa) };
    const a = sb.arena.allocator();
    var cfg: launch.Config = .{};
    var req: Request = .{ .runtime = runtime, .executable = exe, .cwd = cwd, .data_dir = daemon.data_dir, .kephal_exe = daemon.self_exe };
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        daemon.actor_mu.lockUncancelable(io);
        defer daemon.actor_mu.unlock(io);
        cfg = launch.Config.fromSettings(a, daemon.settings_json) catch .{};
        req.role = threadRole(a, daemon, thread_id);
        if (isDagNodeRole(req.role)) dagNode(a, daemon, thread_id, &req);
    }
    var env = discover.Env.initProcess(a) catch {
        sb.err = "sandbox: cannot read the process environment";
        return sb;
    };
    resolveInto(&sb, cfg, &env, req);
    return sb;
}

/// The decision for `req` (Go applySandboxToSpec + resolveSandbox). Split from
/// prepare so tests can run it without a daemon.
pub fn resolveInto(sb: *Sandbox, cfg: launch.Config, env: *const discover.Env, req: Request) void {
    const a = sb.arena.allocator();
    sb.cfg = cfg;
    sb.exe_key = req.executable;
    // Title turns: tool-less and ephemeral, no project access; they stay on the host.
    if (std.mem.eql(u8, req.role, "title")) return;
    const home = env.get("HOME") orelse "";
    const project = launch.projectRoot(a, req.cwd, home) catch req.cwd;
    const backend = cfg.effectiveBackend(project);
    sb.backend = backend;
    if (std.mem.eql(u8, backend, "none")) {
        if (req.node) |n| if (n.degradesOnHost()) {
            sb.warning = "container/deny isolation degraded: executed on host (no sandbox backend selected)";
        };
        return;
    }
    // DimCode runs turns inside one shared, detached app-server daemon.
    if (std.mem.eql(u8, req.runtime, "dim")) {
        sb.backend = "none";
        sb.warning = "DimCode uses a shared background daemon and cannot be sandboxed per session; running on host";
        return;
    }
    sb.launch = .{
        .cwd = req.cwd,
        .executable = req.executable,
        .run_dir = req.run_dir,
        .data_dir = req.data_dir,
        .node = req.node,
        .kephal_exe = req.kephal_exe,
        .profile_dirs = profileDirs(a, req.runtime, env, req.data_dir) catch &.{},
        .read_only = std.mem.eql(u8, req.role, "subagent-readonly"),
    };
    const d = launch.resolve(a, cfg, env, sb.launch) catch |e| {
        sb.err = std.fmt.allocPrint(a, "sandbox ({s}): cannot resolve the sandbox: {s}", .{ sandbox.backendLabel(backend), @errorName(e) }) catch "sandbox: cannot resolve the sandbox";
        return;
    };
    if (d.warning.len > 0) sb.warning = d.warning;
    const pol = d.policy orelse return;
    if (pol.err.len > 0) {
        sb.err = std.fmt.allocPrint(a, "sandbox ({s}): {s}", .{ sandbox.backendLabel(backend), pol.err }) catch pol.err;
        return;
    }
    // OpenCode runs as a loopback HTTP server that the daemon calls. Every backend
    // cuts the loopback path when the sandbox network is off.
    if (std.mem.eql(u8, req.runtime, "opencode") and !pol.network) {
        sb.err = std.fmt.allocPrint(a, "sandbox ({s}): OpenCode runs as a local HTTP server and needs the sandbox network; turn on Network in Settings > Sandbox or pick another backend", .{sandbox.backendLabel(backend)}) catch "sandbox: OpenCode needs the sandbox network";
        return;
    }
    sb.active = true;
    sb.signature = pol.signature(a) catch "";
    sb.exe_key = std.fmt.allocPrint(a, "{s}\x00{s}", .{ req.executable, sb.signature }) catch req.executable;
}

/// The warm pool key part for the executable: a process started under one sandbox
/// is never reused under another (Go exports the signature for the same reason).
pub fn poolExe(sb: ?*const Sandbox, exe: []const u8) []const u8 {
    const s = sb orelse return exe;
    return if (s.active) s.exe_key else exe;
}

/// Wrap the argv of the agent CLI. With no active sandbox the argv is returned
/// unchanged. Else the policy is resolved again (profile links can appear
/// after prepare), the sandbox variables are set in `env` and the backend argv
/// is put in front (Go Policy.Wrap).
pub fn wrapArgv(sb: ?*Sandbox, argv: []const []const u8, env: *std.process.Environ.Map) ![]const []const u8 {
    const s = sb orelse return argv;
    if (!s.active) return argv;
    const a = s.arena.allocator();
    var penv = discover.Env.initProcess(a) catch return error.SandboxUnavailable;
    const d = try launch.resolve(a, s.cfg, &penv, s.launch);
    const pol = d.policy orelse return error.SandboxUnavailable;
    if (pol.err.len > 0) return error.SandboxUnavailable;
    try env.put(signature_env, s.signature);
    return launch.wrap(a, pol, argv, env);
}

/// Host locations that hold the runtime configuration, sessions and logins.
fn profileDirs(a: Allocator, runtime: []const u8, env: *const discover.Env, data_dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const home = env.get("HOME") orelse "";
    const H = struct {
        fn envOr(e: *const discover.Env, key: []const u8) ?[]const u8 {
            const v = std.mem.trim(u8, e.get(key) orelse "", " \t\r\n");
            return if (v.len > 0) v else null;
        }
    };
    if (std.mem.eql(u8, runtime, "claude")) {
        if (H.envOr(env, "CLAUDE_CONFIG_DIR")) |v| {
            try out.append(a, v);
        } else if (home.len > 0) {
            try out.append(a, try std.fs.path.join(a, &.{ home, ".claude" }));
            try out.append(a, try std.fs.path.join(a, &.{ home, ".claude.json" }));
        }
    } else if (std.mem.eql(u8, runtime, "codex")) {
        if (H.envOr(env, "CODEX_HOME")) |v| try out.append(a, v) else if (home.len > 0) try out.append(a, try std.fs.path.join(a, &.{ home, ".codex" }));
    } else if (std.mem.eql(u8, runtime, "pi")) {
        if (H.envOr(env, "PI_CODING_AGENT_DIR")) |v| try out.append(a, v) else if (home.len > 0) try out.append(a, try std.fs.path.join(a, &.{ home, ".pi", "agent" }));
    } else if (std.mem.eql(u8, runtime, "agy")) {
        // The Kephal AGY profile links its logins to ~/.gemini/antigravity-cli.
        if (data_dir.len > 0) try out.append(a, try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "acp" }));
    }
    return out.items;
}

/// Go domain.IsDAGNodeRole.
fn isDagNodeRole(role: []const u8) bool {
    return std.mem.eql(u8, role, "dag-node") or std.mem.eql(u8, role, "dag-node-readonly");
}

/// The Role of a thread; "" when unknown. Caller holds actor_mu.
fn threadRole(a: Allocator, daemon: *Daemon, thread_id: []const u8) []const u8 {
    if (thread_id.len == 0) return "";
    const raw = (daemon.store.getThreadJsonAlloc(thread_id) catch return "") orelse return "";
    defer daemon.store.allocator.free(raw);
    const T = struct { Role: []const u8 = "" };
    const t = std.json.parseFromSliceLeaky(T, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "";
    return t.Role;
}

/// The node sandbox and run dir of the DAG agent job bound to the thread (Go
/// bindingForAgentRun). Caller holds actor_mu.
fn dagNode(a: Allocator, daemon: *Daemon, thread_id: []const u8, req: *Request) void {
    const route = daemon.extra_router orelse return;
    if (route != &router.Subsystems.route) return;
    const subs: *router.Subsystems = @ptrCast(@alignCast(daemon.extra_router_ctx orelse return));
    const ns = subs.dag.agentNodeSandbox(a, thread_id) orelse return;
    req.node = ns.node;
    req.run_dir = ns.run_dir;
}


// -- tests ------------------------------------------------------------------

fn hasSeq(argv: []const []const u8, seq: []const []const u8) bool {
    if (seq.len > argv.len) return false;
    var i: usize = 0;
    while (i + seq.len <= argv.len) : (i += 1) {
        var ok = true;
        for (seq, 0..) |s, k| if (!std.mem.eql(u8, argv[i + k], s)) {
            ok = false;
            break;
        };
        if (ok) return true;
    }
    return false;
}

fn testEnv(a: Allocator) !discover.Env {
    var env = discover.Env.initEmpty(a);
    env.path_only = true;
    try env.map.put("HOME", "/home/u");
    return env;
}

test "agent sandbox: none, title and dim turns stay on the host" {
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    const req: Request = .{ .runtime = "claude", .executable = "/bin/claude", .cwd = "/nonexistent/p" };

    var none: Sandbox = .{ .arena = .init(std.testing.allocator) };
    defer none.deinit();
    resolveInto(&none, .{}, &env, req);
    try std.testing.expect(!none.active);
    try std.testing.expectEqualStrings("", none.err);
    var argv = [_][]const u8{ "/bin/claude", "-p" };
    var em = std.process.Environ.Map.init(std.testing.allocator);
    defer em.deinit();
    try std.testing.expectEqual(@as([]const []const u8, &argv), try wrapArgv(&none, &argv, &em));
    try std.testing.expectEqual(@as([]const []const u8, &argv), try wrapArgv(null, &argv, &em));
    try std.testing.expectEqualStrings("/bin/claude", poolExe(&none, "/bin/claude"));

    var title: Sandbox = .{ .arena = .init(std.testing.allocator) };
    defer title.deinit();
    var treq = req;
    treq.role = "title";
    resolveInto(&title, .{ .backend = "bwrap" }, &env, treq);
    try std.testing.expect(!title.active);
    try std.testing.expectEqualStrings("", title.err);

    var dim: Sandbox = .{ .arena = .init(std.testing.allocator) };
    defer dim.deinit();
    var dreq = req;
    dreq.runtime = "dim";
    resolveInto(&dim, .{ .backend = "bwrap" }, &env, dreq);
    try std.testing.expect(!dim.active);
    try std.testing.expectEqualStrings("", dim.err);
    try std.testing.expect(std.mem.indexOf(u8, dim.warning, "DimCode") != null);
}

test "agent sandbox: a backend that cannot run fails the turn, never the host" {
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var sb: Sandbox = .{ .arena = .init(std.testing.allocator) };
    defer sb.deinit();
    // No PATH: a host-supported backend executable is not found (or unsupported on Windows).
    const missing_backend = switch (builtin.os.tag) {
        .macos => "docker",
        else => "bwrap",
    };
    resolveInto(&sb, .{ .backend = missing_backend }, &env, .{ .runtime = "codex", .executable = "/bin/codex", .cwd = "/nonexistent/p" });
    try std.testing.expect(!sb.active);
    if (builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.indexOf(u8, sb.err, "not supported") != null);
    } else {
        try std.testing.expect(std.mem.indexOf(u8, sb.err, "not found") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, sb.err, "Bubblewrap") != null or std.mem.indexOf(u8, sb.err, "bwrap") != null or std.mem.indexOf(u8, sb.err, "Docker") != null or std.mem.indexOf(u8, sb.err, "docker") != null);
}

test "agent sandbox: bwrap and landlock argv of an agent turn follow Go" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    // An explicit backend path (Go cfg.Paths) is used as is.
    const cfg_json =
        \\{"backend":"bwrap","network":false,"paths":{"bwrap":"/bin/sh"}}
    ;
    var sb: Sandbox = .{ .arena = .init(std.testing.allocator) };
    defer sb.deinit();
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, sb.arena.allocator(), cfg_json, .{});
    resolveInto(&sb, .{ .backend = "bwrap", .network = false, .raw = raw }, &env, .{
        .runtime = "claude",
        .executable = "/bin/sh",
        .cwd = "/",
        .role = "subagent-readonly",
    });
    try std.testing.expectEqualStrings("", sb.err);
    try std.testing.expect(sb.active);
    try std.testing.expect(sb.signature.len == 64);
    try std.testing.expect(!std.mem.eql(u8, poolExe(&sb, "/bin/sh"), "/bin/sh"));
    const pol = (try launch.resolve(sb.arena.allocator(), sb.cfg, &env, sb.launch)).policy.?;
    const pre = try pol.prefix(sb.arena.allocator(), &.{});
    try std.testing.expectEqualStrings("/bin/sh", pre[0]);
    try std.testing.expect(hasSeq(pre, &.{"--unshare-net"}));
    try std.testing.expect(hasSeq(pre, &.{ "--tmpfs", "/home/u" }));
    try std.testing.expectEqualStrings("--", pre[pre.len - 1]);

    // OpenCode needs the loopback network: with the network off the turn fails.
    var oc: Sandbox = .{ .arena = .init(std.testing.allocator) };
    defer oc.deinit();
    const raw2 = try std.json.parseFromSliceLeaky(std.json.Value, oc.arena.allocator(), cfg_json, .{});
    resolveInto(&oc, .{ .backend = "bwrap", .network = false, .raw = raw2 }, &env, .{ .runtime = "opencode", .executable = "/bin/sh", .cwd = "/" });
    try std.testing.expect(!oc.active);
    try std.testing.expect(std.mem.indexOf(u8, oc.err, "OpenCode") != null);

    // Landlock runs the "sandbox-landlock" helper of the Kephal binary.
    var ll: Sandbox = .{ .arena = .init(std.testing.allocator) };
    defer ll.deinit();
    resolveInto(&ll, .{ .backend = "landlock", .network = false }, &env, .{
        .runtime = "codex",
        .executable = "/bin/sh",
        .cwd = "/",
        .kephal_exe = "/opt/kephal",
    });
    try std.testing.expectEqualStrings("", ll.err);
    try std.testing.expect(ll.active);
    const lpol = (try launch.resolve(ll.arena.allocator(), ll.cfg, &env, ll.launch)).policy.?;
    const lpre = try lpol.prefix(ll.arena.allocator(), &.{});
    try std.testing.expectEqualStrings("/opt/kephal", lpre[0]);
    try std.testing.expectEqualStrings("sandbox-landlock", lpre[1]);
    try std.testing.expect(hasSeq(lpre, &.{ "--hide", "/home/u" }));
    try std.testing.expect(hasSeq(lpre, &.{"--no-net"}));
    try std.testing.expectEqualStrings("--", lpre[lpre.len - 1]);
}

test "agent sandbox: a real Bubblewrap run keeps a fake agent CLI inside the project" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const ta = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(ta);
    defer arena.deinit();
    const a = arena.allocator();
    var penv = try discover.Env.initProcess(a);
    const dirs = try discover.searchDirsAlloc(a, &penv);
    const bwrap = (sandbox.resolveBackendPathAlloc(a, "bwrap", null, &penv, dirs) catch null) orelse return error.SkipZigTest;
    // Unprivileged user namespaces may be off on this host.
    const probe = std.process.run(a, std.testing.io, .{ .argv = &.{ bwrap, "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--unshare-pid", "--", "/bin/sh", "-c", "exit 0" } }) catch return error.SkipZigTest;
    if (probe.term != .exited or probe.term.exited != 0) return error.SkipZigTest;

    // The project lives under the temp dir, outside any git repository.
    const root = @import("../test_tmp.zig").path("agent-bwrap");
    std.Io.Dir.cwd().deleteTree(tio(), root) catch {};
    defer std.Io.Dir.cwd().deleteTree(tio(), root) catch {};
    const proj = try std.fs.path.join(a, &.{ root, "proj" });
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    try std.Io.Dir.cwd().createDirPath(tio(), proj);
    try std.Io.Dir.cwd().createDirPath(tio(), outside);
    const agent = try std.fs.path.join(a, &.{ proj, "fake-agent.sh" });
    try std.Io.Dir.cwd().writeFile(tio(), .{ .sub_path = agent, .data =
        \\#!/bin/sh
        \\echo inside > "$1/inside.txt" && echo wrote-project
        \\echo escape > "$2/escape.txt" 2>/dev/null && echo wrote-outside-view
        \\echo bad > /etc/kephal-agent-escape 2>/dev/null || echo etc-readonly
        \\echo "sandbox=$KEPHAL_SANDBOX"
        \\
    });
    const f = try std.Io.Dir.cwd().openFile(tio(), agent, .{});
    try f.setPermissions(tio(), .fromMode(0o755));
    f.close(tio());

    var sb: Sandbox = .{ .arena = .init(ta) };
    defer sb.deinit();
    var tenv = try discover.Env.initProcess(sb.arena.allocator());
    resolveInto(&sb, .{ .backend = "bwrap" }, &tenv, .{ .runtime = "claude", .executable = agent, .cwd = proj });
    try std.testing.expectEqualStrings("", sb.err);
    try std.testing.expect(sb.active);

    var em = try discover.childEnvAlloc(a);
    const argv = try wrapArgv(&sb, &.{ agent, proj, outside }, &em);
    try std.testing.expectEqualStrings(bwrap, argv[0]);
    const r = try std.process.run(a, std.testing.io, .{ .argv = argv, .cwd = .{ .path = proj }, .environ_map = &em });
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("fake agent: {any}\nstdout: {s}\nstderr: {s}\n", .{ r.term, r.stdout, r.stderr });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "wrote-project") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "etc-readonly") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "sandbox=bwrap") != null);
    // The project write reached the host; the write outside it did not.
    const inside = try std.fs.path.join(a, &.{ proj, "inside.txt" });
    std.Io.Dir.cwd().access(tio(), inside, .{}) catch return error.TestUnexpectedResult;
    const escape = try std.fs.path.join(a, &.{ outside, "escape.txt" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(tio(), escape, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(tio(), "/etc/kephal-agent-escape", .{}));
}

fn tio() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}