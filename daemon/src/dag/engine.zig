//! DAG run engine: owns the runs that are in flight, starts node work, and
//! persists every state change.
//!
//! Data shape (see report b2-dag-engine.md):
//!   - The store holds the truth: dag_runs (one row per run; snapshot_json is
//!     the resolved workflow), dag_node_states (one row per node),
//!     dag_node_attempts (one row per node attempt). Every Sched transition is
//!     written before the lock is released.
//!   - Memory holds only what a process needs: the Run (arena with the parsed
//!     workflow, scheduler state) while it has live jobs or is active, and one
//!     Job per running node (process group id, agent run id, cancel flag).
//!   - A run that is not in memory is loaded from the store on demand
//!     (resolve, resume, cancel after a restart).
//!
//! Locking: every function that touches Engine or Run state runs under
//! daemon.actor_mu. RPC handlers already hold it. Worker threads take it
//! when they report a result.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const model = @import("model.zig");
const sched = @import("sched.zig");
const catalog = @import("catalog.zig");
const dagstore = @import("../store/dag.zig");
const workspace = @import("../workspace/workspace.zig");
const thread_lock = @import("../runtime/thread_lock.zig");
const launch = @import("../sandbox/launch.zig");
const discover = @import("../runtime/discover.zig");
const judge = @import("../judge/judge.zig");
const Daemon = @import("../core/actor.zig").Daemon;
const Store = @import("../store/db.zig").Store;
const Allocator = std.mem.Allocator;

pub const headless_project = "__dag_headless__";
const summary_max = 4000;

fn gio() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn nowSec() i64 {
    return std.Io.Clock.real.now(gio()).toSeconds();
}

/// What a node attempt produced.
pub const Outcome = union(enum) {
    /// Selected port ("" = default) and summary text.
    ok: struct { port: []const u8, summary: []const u8 },
    failed: []const u8,
    /// The node lost something it cannot recover alone; the run parks.
    interrupted: struct { code: []const u8, msg: []const u8 },
    cancelled,
    /// The caller confirmed "cancel" after a possible timeout: the node ends
    /// cancelled for good (not failed); the message is its error text.
    timeout_cancelled: []const u8,
};

/// Agent node input, copied out of the run so the worker needs no lock to read it.
pub const AgentJob = struct {
    project_id: []const u8,
    cwd: []const u8,
    title: []const u8,
    runtime: []const u8,
    model: []const u8,
    effort: []const u8,
    prompt: []const u8,
    outputs: []const []const u8,
    judge: bool,
    timeout_sec: i64,
    /// Soft timeout window in seconds (0 = off): past it the run asks the
    /// waiting caller to confirm, and the turn keeps running.
    soft_timeout_sec: i64 = 0,
    /// Snapshot of daemon settings_json + System One criteria when running a Jev judge node.
    jev_settings_json: []const u8 = "",
    jev_state_json: []const u8 = "",
    jev_instructions: []const u8 = "",
    jev_criteria: []const [2][]const u8 = &.{},
    jev_min_confidence: f64 = 0,
};

/// Default agent_soft_timeout_sec (30 minutes).
pub const default_agent_soft_timeout_sec: i64 = 1800;

/// A pending question to the caller that waits on the run. Kind
/// "possible_timeout": an agent turn ran past its soft timeout. Persisted in
/// dag_node_states.attention_json, so it survives a restart and every waiter sees it.
pub const Attention = struct {
    kind: []const u8 = "possible_timeout",
    attempt: i64 = 0,
    /// Unix seconds when the attempt's turn started.
    started_at: i64 = 0,
    /// Unix seconds when the attention was raised.
    since: i64 = 0,
    soft_timeout_sec: i64 = 0,
};

/// Agent result. Strings are allocated with the engine allocator; the engine frees them.
pub const AgentResult = struct {
    ok: bool,
    text: []u8 = &.{},
    err: []u8 = &.{},
    thread_id: []u8 = &.{},
    run_id: []u8 = &.{},
    auth_lost: bool = false,
    cancelled: bool = false,
    /// The turn stopped because the caller confirmed "cancel" after a possible timeout.
    soft_cancelled: bool = false,
};

/// The agent runner. The default runs a real agent turn through the daemon
/// executor (thread.create + run.send). Tests replace it.
pub const AgentFn = *const fn (eng: *Engine, job: *Job, req: AgentJob) AgentResult;

/// A human gate starts to wait (docs section 7, scheme A). Runs under
/// actor_mu, so it must not wait. The default shows a desktop notification;
/// tests replace it.
pub const NotifyFn = *const fn (eng: *Engine, gate: GateNotice) void;

/// A port report that an agent node sent with the MCP tool dag_node_result
/// (Go dagAgentRunBinding.setReport). Allocated with the engine allocator.
pub const NodeReport = struct {
    ports: [][]u8,
    summary: []u8,

    pub fn deinit(r: NodeReport, a: Allocator) void {
        for (r.ports) |p| a.free(p);
        a.free(r.ports);
        a.free(r.summary);
    }
};

/// Go dagNodeSummaryMaxRunes: the longest summary a node report keeps.
pub const report_summary_max_runes: usize = 1000;

pub const GateNotice = struct {
    run_id: []const u8,
    node_id: []const u8,
    workflow: []const u8,
    title: []const u8,
    ports: []const []const u8,
    /// .possible_timeout: an agent node ran past its soft timeout (ports are the
    /// confirm actions, not gate ports).
    kind: enum { gate, possible_timeout } = .gate,
};

pub const Job = struct {
    eng: *Engine,
    run: *Run,
    node: usize,
    attempt: u32,
    arena: std.heap.ArenaAllocator,
    exec: model.Exec,
    // shell
    argv: []const []const u8 = &.{},
    script_path: []const u8 = "",
    script_body: []const u8 = "",
    cwd: []const u8 = "",
    log_path: []const u8 = "",
    env_extra: []const [2][]const u8 = &.{},
    outputs: []const []const u8 = &.{},
    timeout_sec: i64 = 0,
    agent: ?AgentJob = null,
    /// Process group of the shell node; 0 when no process is alive.
    pgid: std.atomic.Value(i32) = .init(0),
    /// Windows: process handle of the shell node; 0 when no process is alive.
    win_child: std.atomic.Value(usize) = .init(0),
    /// Shell node sandbox from Settings > Sandbox and the node sandbox_cfg (job
    /// arena). Null: the node runs on the host (backend "none").
    sandbox: ?launch.Policy = null,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
    /// Agent turn ids, set under actor_mu, read by stop() under actor_mu.
    agent_run_id: []const u8 = "",
    /// Thread of the agent turn (job arena), set under actor_mu. The MCP tool
    /// dag_node_result finds the node attempt of the calling session by it.
    agent_thread_id: []const u8 = "",
    /// Explicit port report from dag_node_result (engine allocator), under actor_mu.
    report: ?NodeReport = null,
    /// Set under actor_mu when the worker took the report: later reports are refused.
    report_closed: bool = false,
    /// Soft timeout: awake-clock ms when the current window started (0 = not yet).
    soft_window_ms: std.atomic.Value(i64) = .init(0),
    /// A possible_timeout attention is pending for this attempt.
    attention_pending: std.atomic.Value(bool) = .init(false),
    /// The caller confirmed "cancel" for a possible timeout: stop the turn.
    soft_cancel: std.atomic.Value(bool) = .init(false),
    /// Unix seconds when the agent turn started.
    started_at: std.atomic.Value(i64) = .init(0),

    /// Stop the work: kill the whole process group of a shell node; an agent
    /// worker sees the flag and cancels its turn.
    pub fn stop(job: *Job) void {
        job.cancel.store(true, .seq_cst);
        job.killProcess();
    }

    /// Kill the process tree of a running shell node with the helpers that
    /// run.cancel uses for runtime children (runtime/thread_lock.zig). POSIX:
    /// SIGKILL to the process group. Windows: `taskkill /T /F` on the tree,
    /// then TerminateProcess on the node process.
    fn killProcess(job: *Job) void {
        if (builtin.os.tag == .windows) {
            const h = job.win_child.load(.seq_cst);
            if (h != 0) thread_lock.terminateChild(@ptrFromInt(h), true);
        } else killGroup(job.pgid.load(.seq_cst));
    }
};

/// SIGKILL the process group of a shell node (POSIX). On Windows a node has
/// no process group; Job.killProcess walks the tree by parent pid instead.
fn killGroup(pgid: i32) void {
    if (builtin.os.tag != .windows) thread_lock.killCancelledGroup(pgid);
}

/// The shell of a prompt command: /bin/sh -c on POSIX. On Windows the Go
/// runner choice (internal/workspace/verify.go checkCommand): pwsh, else
/// powershell, with a UTF-8 prelude, the exit code of the last native
/// command, and the script as -EncodedCommand (base64 of UTF-16LE).
pub fn shellArgv(a: Allocator, text: []const u8) ![]const []const u8 {
    if (builtin.os.tag != .windows) return a.dupe([]const u8, &.{ "/bin/sh", "-c", text });
    const script = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ ps_prelude, text, ps_epilogue });
    const utf16 = try std.unicode.utf8ToUtf16LeAlloc(a, script);
    for (utf16) |*u| u.* = std.mem.nativeToLittle(u16, u.*);
    const bytes = std.mem.sliceAsBytes(utf16);
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(bytes.len));
    _ = enc.encode(b64, bytes);
    return a.dupe([]const u8, &.{ windowsShell(), "-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", b64 });
}

const ps_prelude = "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n" ++
    "$OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n" ++
    "$PSDefaultParameterValues['*:Encoding'] = 'utf8'\n" ++
    "$ProgressPreference = 'SilentlyContinue'\n$global:LASTEXITCODE = 0\n";
const ps_epilogue = "\n$kephalSucceeded = $?\nif ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; if (-not $kephalSucceeded) { exit 1 }\nexit 0";

/// "pwsh" when pwsh.exe is on PATH, else "powershell" (Windows only).
fn windowsShell() []const u8 {
    const path = std.c.getenv("PATH") orelse return "powershell";
    var it = std.mem.tokenizeScalar(u8, std.mem.span(path), ';');
    var buf: [1024]u8 = undefined;
    while (it.next()) |dir| {
        const p = std.fmt.bufPrint(&buf, "{s}\\pwsh.exe", .{std.mem.trimEnd(u8, dir, "\\/")}) catch continue;
        std.Io.Dir.cwd().access(gio(), p, .{}) catch continue;
        return "pwsh";
    }
    return "powershell";
}

/// The command for a plugin script without a runner command: sh on POSIX.
/// On Windows by extension: .ps1 through PowerShell, .cmd/.bat through
/// cmd.exe, any other script through sh (Git for Windows).
fn scriptArgv(a: Allocator, path: []const u8) ![]const []const u8 {
    if (builtin.os.tag != .windows) return a.dupe([]const u8, &.{ "/bin/sh", path });
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".ps1"))
        return a.dupe([]const u8, &.{ windowsShell(), "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", path });
    if (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))
        return a.dupe([]const u8, &.{ "cmd.exe", "/C", path });
    return a.dupe([]const u8, &.{ "sh", path });
}

const NodeExtra = struct {
    summary: []const u8 = "",
    run_ref: []const u8 = "",
    output_rel: []const u8 = "",
    blocked_since: ?i64 = null,
    /// Pending question to the waiting caller (run arena), only while the node runs.
    attention: ?Attention = null,
    job: ?*Job = null,
};

pub const Run = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    project_id: []const u8,
    cwd: []const u8,
    goal: []const u8,
    run_dir: []const u8,
    lead_agent: []const u8,
    /// Nesting depth of this run (KEPHAL_DAG_DEPTH of its shell nodes).
    depth: i64 = 0,
    wf: model.Workflow,
    g: sched.Graph,
    nodes: []sched.NodeRun,
    extra: []NodeExtra,
    s: sched.Sched,
    summary: []const u8 = "",
    err_text: []const u8 = "",
    ended_at: ?i64 = null,
    deleted: bool = false,

    fn liveJobs(r: *const Run) usize {
        var n: usize = 0;
        for (r.extra) |e| if (e.job != null) {
            n += 1;
        };
        return n;
    }

    fn node(r: *const Run, i: usize) model.Node {
        return r.wf.nodes.?[i];
    }
};

pub const Engine = struct {
    allocator: Allocator,
    daemon: ?*Daemon = null,
    runs: std.StringHashMapUnmanaged(*Run) = .empty,
    workers: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    agent_fn: AgentFn = runAgentTurn,
    notify_fn: NotifyFn = desktopNotify,

    /// Startup: park runs whose processes died with the last daemon.
    pub fn attach(self: *Engine, d: *Daemon) void {
        self.daemon = d;
        dagstore.interruptOrphans(&d.store, nowSec()) catch {};
    }

    /// Shutdown: stop every node process, let the workers record the runs as
    /// interrupted, then free memory. Must be called without actor_mu held.
    pub fn deinit(self: *Engine) void {
        self.stopping.store(true, .release);
        if (self.daemon) |d| {
            {
                d.actor_mu.lockUncancelable(gio());
                defer d.actor_mu.unlock(gio());
                var it = self.runs.valueIterator();
                while (it.next()) |r| for (r.*.extra) |e| if (e.job) |j| j.stop();
            }
            while (self.workers.load(.acquire) != 0) gio().sleep(.fromMilliseconds(10), .awake) catch {};
        }
        var it = self.runs.valueIterator();
        while (it.next()) |r| self.freeRun(r.*);
        self.runs.deinit(self.allocator);
    }

    fn store(self: *Engine) *Store {
        return &self.daemon.?.store;
    }

    fn dataDir(self: *Engine) []const u8 {
        return self.daemon.?.data_dir;
    }

    fn freeRun(self: *Engine, r: *Run) void {
        r.arena.deinit();
        self.allocator.destroy(r);
    }

    // ── start ──────────────────────────────────────────────────────────

    pub const StartSpec = struct {
        kind: []const u8 = "flow",
        workflow_json: []const u8,
        project_id: []const u8 = "",
        cwd: []const u8 = "",
        goal: []const u8 = "",
        lead_agent: []const u8 = "",
        caller_kind: []const u8 = "gui",
        caller_pane_id: []const u8 = "",
        /// JSON object of run properties (string values). They override the
        /// prop_values of every node (same rule as Go mergeAttemptProps).
        props_json: []const u8 = "",
        /// Nesting depth: 1 for a run started by a person or an agent, +1 for
        /// each run that a DAG node starts (KEPHAL_DAG_DEPTH).
        depth: i64 = 0,
        /// Refuse the run when a node declares container or deny isolation that
        /// the selected sandbox backend does not enforce (Go dagIsolation).
        require_isolation: bool = false,
        /// Stored human gate timeout for waiters (Go dagEngine.StartRun): != 0
        /// wins (-1 = no limit); 0 takes the workflow value, else 300.
        human_timeout_sec: i64 = 0,
    };

    /// Deepest allowed nesting of runs that start runs.
    pub const max_depth: i64 = 4;

    /// Create, persist and start a run. Returns the run id, allocated with `ra`.
    pub fn start(self: *Engine, ra: Allocator, spec: StartSpec) ![]u8 {
        const a = self.allocator;
        var id_buf: [32]u8 = undefined;
        var id_len: usize = 0;
        {
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const aa = arena.allocator();
            var wf = std.json.parseFromSliceLeaky(model.Workflow, aa, spec.workflow_json, parse_opts) catch return error.InvalidParams;
            // Resolve plugin nodes now, so a resume after restart runs the same code.
            if (spec.depth > max_depth) return error.NestingTooDeep;
            const run_props: ?std.json.Value = if (spec.props_json.len > 0) blk: {
                const v = std.json.parseFromSliceLeaky(std.json.Value, aa, spec.props_json, parse_opts) catch return error.InvalidParams;
                if (v != .object) return error.InvalidParams;
                break :blk v;
            } else null;
            if (wf.nodes) |nodes| {
                const copy = try aa.dupe(model.Node, nodes);
                for (copy) |*n| {
                    try self.resolvePlugin(aa, n);
                    if (run_props) |rp| n.prop_values = try mergeProps(aa, n.prop_values, rp);
                }
                wf.nodes = copy;
            }
            _ = sched.Graph.build(aa, wf) catch return error.InvalidParams;
            if (spec.require_isolation) {
                const iso_cwd = if (spec.cwd.len > 0) spec.cwd else (try self.projectPathAlloc(aa, spec.project_id)) orelse "";
                try self.checkIsolation(aa, iso_cwd, wf.nodes orelse &.{});
            }
            var rnd: [8]u8 = undefined;
            gio().randomSecure(&rnd) catch @memset(&rnd, 0x5a);
            const id = try std.fmt.bufPrint(&id_buf, "dag-{s}", .{&std.fmt.bytesToHex(rnd, .lower)});
            id_len = id.len;
            const run_dir = try self.runDirAlloc(aa, id);
            std.Io.Dir.cwd().createDirPath(gio(), run_dir) catch return error.RunDirFailed;
            const project_path = if (spec.cwd.len > 0) null else try self.projectPathAlloc(aa, spec.project_id);
            const cwd = if (spec.cwd.len > 0) spec.cwd else project_path orelse run_dir;
            if (spec.cwd.len == 0 and project_path == null)
                std.log.warn("dag run {s}: workflow={s} project={s} has no path; cwd falls back to run dir {s}", .{ id, wf.id, spec.project_id, run_dir })
            else
                std.log.info("dag run {s}: workflow={s} project={s} caller={s} cwd={s}", .{ id, wf.id, spec.project_id, spec.caller_kind, cwd });
            const snapshot = try std.json.Stringify.valueAlloc(aa, wf, model.stringify_options);
            const props = try std.json.Stringify.valueAlloc(aa, .{ .lead_agent = spec.lead_agent, .depth = spec.depth, .props = run_props }, .{});
            const now = nowSec();
            const st = self.store();
            dagstore.begin(st);
            defer dagstore.commit(st);
            try dagstore.insertRun(st, .{
                .id = id,
                .kind = spec.kind,
                .workflow_id = wf.id,
                .workflow_name = if (wf.name.len > 0) wf.name else wf.id,
                .project_id = spec.project_id,
                .cwd = cwd,
                .goal = spec.goal,
                .props_json = props,
                .snapshot_json = snapshot,
                .state = "pending",
                .run_dir = run_dir,
                .caller_kind = spec.caller_kind,
                .caller_pane_id = spec.caller_pane_id,
                .human_timeout_sec = if (spec.human_timeout_sec != 0) spec.human_timeout_sec else if (wf.human_timeout_sec > 0) wf.human_timeout_sec else 300,
                .now = now,
            });
            for (wf.nodes.?) |n| try dagstore.upsertNode(st, id, .{ .node_id = n.id, .state = "pending", .attempts = 0, .iterations = 0, .last_ports_json = "[]", .last_summary = "", .last_run_id = "", .last_output_rel = "", .blocked_since = null }, now);
        }
        const id = id_buf[0..id_len];
        const r = try self.get(id);
        defer self.gc(r);
        r.s.start() catch return error.InvalidState;
        self.pump(r);
        return ra.dupe(u8, id);
    }

    /// The in-memory run, loaded from the store when needed.
    pub fn get(self: *Engine, id: []const u8) !*Run {
        if (self.runs.get(id)) |r| return r;
        return self.load(id);
    }

    const RunRow = struct {
        id: []const u8 = "",
        project_id: []const u8 = "",
        cwd: []const u8 = "",
        goal: []const u8 = "",
        props_json: []const u8 = "{}",
        snapshot_json: []const u8 = "{}",
        state: []const u8 = "",
        summary: []const u8 = "",
        run_dir: []const u8 = "",
        @"error": []const u8 = "",
        ended_at: ?i64 = null,
    };
    const NodeRow = struct {
        node_id: []const u8 = "",
        state: []const u8 = "",
        attempts: i64 = 0,
        iterations: i64 = 0,
        last_ports_json: []const u8 = "[]",
        last_summary: []const u8 = "",
        last_run_id: []const u8 = "",
        last_output_rel: []const u8 = "",
        blocked_since: ?i64 = null,
        attention: ?Attention = null,
    };

    fn load(self: *Engine, id: []const u8) !*Run {
        const a = self.allocator;
        const st = self.store();
        const row_json = (try dagstore.runJsonAlloc(st, a, id)) orelse return error.NotFound;
        defer a.free(row_json);
        const nodes_json = try dagstore.nodesJsonAlloc(st, a, id);
        defer a.free(nodes_json);
        const r = try a.create(Run);
        errdefer a.destroy(r);
        r.arena = .init(a);
        errdefer r.arena.deinit();
        const aa = r.arena.allocator();
        const row = try std.json.parseFromSliceLeaky(RunRow, aa, row_json, parse_opts);
        const wf = try std.json.parseFromSliceLeaky(model.Workflow, aa, row.snapshot_json, parse_opts);
        const g = try sched.Graph.build(aa, wf);
        const nodes = try aa.alloc(sched.NodeRun, g.len());
        @memset(nodes, .{});
        const extra = try aa.alloc(NodeExtra, g.len());
        @memset(extra, .{});
        const rows = try std.json.parseFromSliceLeaky([]const NodeRow, aa, nodes_json, parse_opts);
        for (rows) |nr| {
            const i = g.indexOf(nr.node_id) orelse continue;
            nodes[i] = .{
                .state = std.meta.stringToEnum(sched.NodeState, nr.state) orelse .pending,
                .attempts = @intCast(@max(0, nr.attempts)),
                .iterations = @intCast(@max(0, nr.iterations)),
                .port = portFromJson(aa, g.outputs[i], nr.last_ports_json),
                .final_cancel = std.mem.eql(u8, nr.state, "cancelled") and nr.attention != null and std.mem.eql(u8, nr.attention.?.kind, "timeout_cancelled"),
            };
            extra[i] = .{ .summary = nr.last_summary, .run_ref = nr.last_run_id, .output_rel = nr.last_output_rel, .blocked_since = nr.blocked_since, .attention = if (nodes[i].state == .running) nr.attention else null };
        }
        const Props = struct { lead_agent: []const u8 = "", depth: i64 = 0 };
        const props = std.json.parseFromSliceLeaky(Props, aa, row.props_json, parse_opts) catch Props{};
        r.* = .{
            .arena = r.arena,
            .id = row.id,
            .project_id = row.project_id,
            .cwd = row.cwd,
            .goal = row.goal,
            .run_dir = row.run_dir,
            .lead_agent = props.lead_agent,
            .depth = props.depth,
            .wf = wf,
            .g = g,
            .nodes = nodes,
            .extra = extra,
            .s = .{ .g = undefined, .nodes = nodes, .state = std.meta.stringToEnum(sched.RunState, row.state) orelse .interrupted },
            .summary = row.summary,
            .err_text = row.@"error",
            .ended_at = row.ended_at,
        };
        r.s.g = &r.g;
        try self.runs.put(a, r.id, r);
        return r;
    }

    /// Free a run that no longer needs memory: not active and no live job.
    pub fn gc(self: *Engine, r: *Run) void {
        if (!r.deleted and r.s.state.isActive()) return;
        if (r.liveJobs() != 0) return;
        _ = self.runs.remove(r.id);
        self.freeRun(r);
    }

    // ── transitions (all under actor_mu) ───────────────────────────────

    pub fn cancel(self: *Engine, id: []const u8, reason: []const u8) !void {
        const r = try self.get(id);
        defer self.gc(r);
        r.s.cancel() catch return error.InvalidState;
        if (reason.len > 0) {
            r.err_text = try r.arena.allocator().dupe(u8, reason);
        } else if (r.err_text.len == 0) r.err_text = "cancelled";
        for (r.nodes, 0..) |n, i| if (n.state == .cancelled and r.g.exec[i] == .human and r.extra[i].blocked_since != null) {
            r.extra[i].blocked_since = null;
            dagstore.finishAttempt(self.store(), r.id, r.g.ids[i], n.attempts, .{ .state = "cancelled" }, nowSec()) catch {};
        };
        self.pump(r);
    }

    pub fn resumeRun(self: *Engine, id: []const u8) !void {
        const r = try self.get(id);
        defer self.gc(r);
        // A node process of the stopped attempt may still be exiting; a new
        // attempt must not share its slot.
        if (r.liveJobs() != 0) return error.Busy;
        r.s.resumeRun() catch return error.InvalidState;
        r.err_text = "";
        r.ended_at = null;
        self.pump(r);
    }

    /// Resolve a human gate. `decision` is a port name of the gate, or
    /// approve/reject words that map to its first/second port.
    pub fn resolve(self: *Engine, id: []const u8, node_id: []const u8, decision: []const u8, note: []const u8) !void {
        const r = try self.get(id);
        defer self.gc(r);
        const i = if (node_id.len > 0)
            r.g.indexOf(node_id) orelse return error.NotFound
        else for (r.nodes, 0..) |n, k| {
            if (n.state == .waiting_human) break k;
        } else return error.InvalidState;
        if (r.nodes[i].state != .waiting_human) return error.InvalidState;
        const port = mapDecision(r.g.outputs[i], decision);
        r.s.finish(i, port) catch |e| return switch (e) {
            error.InvalidPort => error.InvalidParams,
            else => error.InvalidState,
        };
        const ra = r.arena.allocator();
        const chosen = r.nodes[i].port orelse "";
        r.extra[i].blocked_since = null;
        r.extra[i].summary = if (note.len > 0)
            try std.fmt.allocPrint(ra, "resolved: {s}: {s}", .{ chosen, note })
        else
            try std.fmt.allocPrint(ra, "resolved: {s}", .{chosen});
        const ports = try std.json.Stringify.valueAlloc(ra, &[_][]const u8{chosen}, .{});
        dagstore.finishAttempt(self.store(), r.id, r.g.ids[i], r.nodes[i].attempts, .{ .state = "done", .selected_ports_json = ports, .summary = r.extra[i].summary }, nowSec()) catch {};
        self.pump(r);
    }

    /// MCP tool dag_node_result (Go toolRPC "tool.dag_node_result"): record the
    /// explicit port report of the agent node attempt that runs in `thread_id`.
    /// Runs under actor_mu. The reply is JSON; a refused report has ok=false and
    /// an "error" text the agent can act on (the bridge drops daemon error names).
    pub fn reportNodeResult(self: *Engine, a: Allocator, thread_id: []const u8, ports: []const []const u8, summary: []const u8, artifacts: []const []const u8) ![]u8 {
        const Refused = struct { ok: bool = false, @"error": []const u8 };
        const j = self.jobForThread(thread_id) orelse
            return std.json.Stringify.valueAlloc(a, Refused{ .@"error" = "invalid: run is not bound to an active DAG node attempt" }, .{});
        if (j.report_closed)
            return std.json.Stringify.valueAlloc(a, Refused{ .@"error" = "invalid: the DAG node attempt has already finished" }, .{});
        var clean: std.ArrayList([]const u8) = .empty;
        defer clean.deinit(a);
        for (ports) |raw| {
            const port = std.mem.trim(u8, raw, " \t\r\n");
            if (port.len == 0 or sched.contains(clean.items, port)) continue;
            try clean.append(a, port);
        }
        const valid = try std.mem.join(a, ", ", j.outputs);
        defer a.free(valid);
        if (clean.items.len == 0) {
            const msg = try std.fmt.allocPrint(a, "invalid: ports must be a non-empty array; valid outputs: [{s}]", .{valid});
            defer a.free(msg);
            return std.json.Stringify.valueAlloc(a, Refused{ .@"error" = msg }, .{});
        }
        for (clean.items) |port| if (!sched.contains(j.outputs, port)) {
            const msg = try std.fmt.allocPrint(a, "invalid: invalid output port \"{s}\"; valid outputs are [{s}]", .{ port, valid });
            defer a.free(msg);
            return std.json.Stringify.valueAlloc(a, Refused{ .@"error" = msg }, .{});
        };
        const kept = truncateRunes(std.mem.trim(u8, summary, " \t\r\n"), report_summary_max_runes);
        const ea = self.allocator;
        const owned = try ea.alloc([]u8, clean.items.len);
        var n: usize = 0;
        errdefer {
            for (owned[0..n]) |p| ea.free(p);
            ea.free(owned);
        }
        for (clean.items) |port| {
            owned[n] = try ea.dupe(u8, port);
            n += 1;
        }
        const sum = try ea.dupe(u8, kept);
        if (j.report) |old| old.deinit(ea);
        j.report = .{ .ports = owned, .summary = sum };
        return std.json.Stringify.valueAlloc(a, .{ .ok = true, .ports = clean.items, .summary = kept, .artifacts = artifacts }, .{});
    }

    /// MCP tool context (Go toolRPC "tool.dag_node_context"): tells the MCP bridge of
    /// `thread_id` whether its turn belongs to a DAG node attempt, which output ports
    /// it declares, and whether the node allows subagents and ask_user (node props
    /// "allow_subagents" / "allow_ask_user", as Go dagRunnerAgent). Under actor_mu.
    pub fn nodeToolContextJsonAlloc(self: *Engine, a: Allocator, thread_id: []const u8) ![]u8 {
        const j = self.jobForThread(thread_id) orelse return a.dupe(u8, "{\"bound\":false}");
        const n = j.run.node(j.node);
        return std.json.Stringify.valueAlloc(a, .{
            .bound = true,
            .dag_run_id = j.run.id,
            .node_id = n.id,
            .attempt = j.attempt,
            .outputs = j.outputs,
            .allow_subagents = propIsTrue(n.prop_values, "allow_subagents"),
            .allow_ask_user = propIsTrue(n.prop_values, "allow_ask_user"),
        }, .{});
    }

    /// The live agent or judge job whose turn runs in `thread_id`. Under actor_mu.
    fn jobForThread(self: *Engine, thread_id: []const u8) ?*Job {
        if (thread_id.len == 0) return null;
        var it = self.runs.valueIterator();
        while (it.next()) |r| for (r.*.extra) |e| if (e.job) |j| {
            if (j.exec != .agent and j.exec != .judge) continue;
            if (std.mem.eql(u8, j.agent_thread_id, thread_id)) return j;
        };
        return null;
    }

    /// The sandbox of the DAG agent node whose turn runs in `thread_id` (Go
    /// bindingForAgentRun: node sandbox_cfg and run dir), copied into `a`. Null
    /// when the thread runs no node. Under actor_mu.
    pub fn agentNodeSandbox(self: *Engine, a: Allocator, thread_id: []const u8) ?AgentNodeSandbox {
        const j = self.jobForThread(thread_id) orelse return null;
        const n = j.run.node(j.node);
        return .{ .node = launch.nodeSandbox(a, n.sandbox_cfg), .run_dir = a.dupe(u8, j.run.run_dir) catch return null };
    }

    pub const AgentNodeSandbox = struct { node: launch.NodeSandbox, run_dir: []const u8 };

    /// The worker takes the report once its turn ended; later reports are refused.
    fn takeReport(self: *Engine, j: *Job) ?NodeReport {
        const d = self.daemon orelse return null;
        d.actor_mu.lockUncancelable(gio());
        defer d.actor_mu.unlock(gio());
        j.report_closed = true;
        const rep = j.report;
        j.report = null;
        return rep;
    }

    /// The agent turn of `j` ran past its soft timeout window: record a pending
    /// possible_timeout attention, persist it, and tell waiters and the desktop.
    /// The turn keeps running. Takes actor_mu.
    fn raiseAttention(self: *Engine, j: *Job, soft_timeout_sec: i64) void {
        const d = self.daemon orelse return;
        d.actor_mu.lockUncancelable(gio());
        defer d.actor_mu.unlock(gio());
        const r = j.run;
        const i = j.node;
        if (r.deleted or r.extra[i].job != j or r.nodes[i].state != .running) return;
        if (j.attention_pending.load(.acquire)) return;
        j.attention_pending.store(true, .release);
        r.extra[i].attention = .{
            .attempt = j.attempt,
            .started_at = j.started_at.load(.acquire),
            .since = nowSec(),
            .soft_timeout_sec = soft_timeout_sec,
        };
        self.persist(r);
        _ = self.store().emitEvent("DAGRunAttention", "dag", "", r.id, 0, null) catch {};
        d.event_cv.broadcast(gio());
        self.notify_fn(self, .{
            .run_id = r.id,
            .node_id = r.g.ids[i],
            .workflow = if (r.wf.name.len > 0) r.wf.name else r.wf.id,
            .title = r.g.ids[i],
            .ports = &.{ "continue", "cancel" },
            .kind = .possible_timeout,
        });
    }

    /// The caller's answer to a possible_timeout attention (dag.node.confirm_timeout):
    /// "continue" clears it and starts a new soft timeout window; "cancel" stops
    /// the turn the way a hard timeout_sec does, so the node fails. Under actor_mu.
    pub fn confirmTimeout(self: *Engine, id: []const u8, node_id: []const u8, action: []const u8) !void {
        const cont = std.mem.eql(u8, action, "continue");
        if (!cont and !std.mem.eql(u8, action, "cancel")) return error.InvalidParams;
        const r = try self.get(id);
        defer self.gc(r);
        const i = r.g.indexOf(node_id) orelse return error.NotFound;
        if (r.extra[i].attention == null) return error.InvalidState;
        const j = r.extra[i].job orelse return error.InvalidState;
        r.extra[i].attention = null;
        if (cont) {
            j.soft_window_ms.store(std.Io.Clock.awake.now(gio()).toMilliseconds(), .release);
            j.attention_pending.store(false, .release);
        } else {
            j.soft_cancel.store(true, .release);
        }
        self.persist(r);
    }

    /// Remove a run and its files. A live run is stopped first.
    pub fn delete(self: *Engine, id: []const u8) !void {
        const a = self.allocator;
        const st = self.store();
        const row_json = (try dagstore.runJsonAlloc(st, a, id)) orelse return error.NotFound;
        defer a.free(row_json);
        const row = try std.json.parseFromSlice(RunRow, a, row_json, parse_opts);
        defer row.deinit();
        if (self.runs.get(id)) |r| {
            r.s.cancel() catch {};
            self.stopJobs(r);
            r.deleted = true;
            self.gc(r);
        }
        try dagstore.deleteRun(st, id);
        std.log.info("dag run {s}: deleted (state={s} run_dir={s})", .{ id, row.value.state, row.value.run_dir });
        if (row.value.run_dir.len > 0 and std.mem.indexOf(u8, row.value.run_dir, "dag") != null)
            std.Io.Dir.cwd().deleteTree(gio(), row.value.run_dir) catch {};
        self.notify(id);
    }

    fn stopJobs(_: *Engine, r: *Run) void {
        for (r.extra) |e| if (e.job) |j| j.stop();
    }

    /// Dispatch ready nodes until nothing changes, then persist.
    fn pump(self: *Engine, r: *Run) void {
        if (self.stopping.load(.acquire) and r.s.state.isActive()) {
            r.s.interrupt(null, "daemon_stopped") catch {};
        }
        const st = self.store();
        while (r.s.state == .running or r.s.state == .waiting_human) {
            const idx = r.s.dispatch(self.allocator) catch break;
            defer self.allocator.free(idx);
            if (idx.len == 0) break;
            const now = nowSec();
            const ra = r.arena.allocator();
            for (idx) |i| {
                const attempt = r.nodes[i].attempts;
                // The graph order is fixed by the run snapshot. A distinct
                // filename avoids collisions with normalized shell node IDs.
                r.extra[i].output_rel = switch (r.g.exec[i]) {
                    .agent, .judge => std.fmt.allocPrint(ra, ".agent-{d}-{d}.log", .{ i, attempt }) catch "",
                    .shell, .human => std.fmt.allocPrint(ra, "{s}/{d}.log", .{ safeName(ra, r.g.ids[i]), attempt }) catch "",
                };
                r.extra[i].run_ref = "";
                dagstore.insertAttempt(st, r.id, r.g.ids[i], attempt, r.nodes[i].iterations, r.extra[i].output_rel, now) catch {};
                if (r.g.exec[i] == .human) {
                    r.extra[i].blocked_since = now;
                    const n = r.node(i);
                    self.notify_fn(self, .{
                        .run_id = r.id,
                        .node_id = n.id,
                        .workflow = if (r.wf.name.len > 0) r.wf.name else r.wf.id,
                        .title = if (n.title.len > 0) n.title else n.id,
                        .ports = r.g.outputs[i],
                    });
                    continue;
                }
                self.startJob(r, i) catch |e| {
                    r.err_text = std.fmt.allocPrint(ra, "node {s}: cannot start: {s}", .{ r.g.ids[i], @errorName(e) }) catch "cannot start node";
                    dagstore.finishAttempt(st, r.id, r.g.ids[i], attempt, .{ .state = "failed", .err = r.err_text }, now) catch {};
                    r.s.fail(i, "start_failed") catch {};
                    break;
                };
            }
        }
        if (!r.s.state.isActive()) self.stopJobs(r);
        if (r.s.state.isTerminal() and r.ended_at == null) r.ended_at = nowSec();
        self.persist(r);
    }

    fn persist(self: *Engine, r: *Run) void {
        if (r.deleted) return;
        const st = self.store();
        const ra = r.arena.allocator();
        const now = nowSec();
        var term: std.ArrayList([]const u8) = .empty;
        for (r.nodes, 0..) |n, i| if (n.state == .done) {
            const p = n.port orelse continue;
            const routed = for (r.g.edges) |e| {
                if (e.from == i and (e.port.len == 0 or std.mem.eql(u8, e.port, p))) break true;
            } else false;
            if (!routed and p.len > 0 and !sched.contains(term.items, p)) term.append(ra, p) catch {};
        };
        const term_json = std.json.Stringify.valueAlloc(ra, term.items, .{}) catch "[]";
        dagstore.begin(st);
        dagstore.updateRun(st, r.id, @tagName(r.s.state), r.summary, if (r.s.state == .completed) "" else r.err_text, term_json, r.ended_at, now) catch {};
        for (r.nodes, 0..) |n, i| {
            const ports = if (n.port) |p| (std.json.Stringify.valueAlloc(ra, &[_][]const u8{p}, .{}) catch "[]") else "[]";
            dagstore.upsertNode(st, r.id, .{
                .node_id = r.g.ids[i],
                .state = @tagName(n.state),
                .attempts = n.attempts,
                .iterations = n.iterations,
                .last_ports_json = ports,
                .last_summary = r.extra[i].summary,
                .last_run_id = r.extra[i].run_ref,
                .last_output_rel = r.extra[i].output_rel,
                .blocked_since = if (n.state == .waiting_human) r.extra[i].blocked_since else null,
                .attention_json = if (n.state == .running)
                    attentionJson(ra, r.extra[i].attention)
                else if (n.state == .cancelled and n.final_cancel)
                    // A marker, so a resume after a restart keeps the node cancelled.
                    final_cancel_marker
                else
                    "",
            }, now) catch {};
        }
        dagstore.commit(st);
        self.notify(r.id);
    }

    /// Tell clients a run changed; GUI reloads the studio on "dag*" events
    /// (gui/src/desktop/data.zig:1300).
    fn notify(self: *Engine, run_id: []const u8) void {
        const d = self.daemon.?;
        _ = d.store.emitEvent("DAGRunUpdated", "dag", "", run_id, 0, null) catch {};
        var active: i64 = 0;
        var it = self.runs.valueIterator();
        while (it.next()) |r| if (!r.*.deleted and r.*.s.state.isActive()) {
            active += 1;
        };
        d.active_dag_runs.store(active, .release);
        d.event_cv.broadcast(gio());
    }

    // ── jobs ───────────────────────────────────────────────────────────

    /// The sandbox of a shell node (Go dagShellRunner.sandbox -> resolveSandbox,
    /// purpose dag-shell). Runs under actor_mu, which guards settings_json.
    fn shellSandbox(self: *Engine, ja: Allocator, r: *Run, n: model.Node) !?launch.Policy {
        const d = self.daemon orelse return null;
        const cfg = launch.Config.fromSettings(ja, d.settings_json) catch return null;
        var env = try discover.Env.initProcess(ja);
        // The Kephal binary (daemon self_exe): kept runnable for "kephal flow" and
        // the "sandbox-landlock" helper of the Landlock backend.
        const exe = if (d.self_exe.len > 0) d.self_exe else std.process.executablePathAlloc(gio(), ja) catch "";
        const dec = try launch.resolve(ja, cfg, &env, .{
            .cwd = r.cwd,
            .executable = if (builtin.os.tag == .windows) windowsShell() else "/bin/sh",
            .run_dir = r.run_dir,
            .data_dir = self.dataDir(),
            .node = launch.nodeSandbox(ja, n.sandbox_cfg),
            .kephal_exe = exe,
        });
        return dec.policy;
    }

    /// Go dagIsolation for --require-isolation: refuse the run when a node
    /// declares container or deny isolation that the selected backend does not
    /// enforce. Runs under actor_mu.
    fn checkIsolation(self: *Engine, a: Allocator, cwd: []const u8, nodes: []const model.Node) !void {
        const d = self.daemon orelse return error.IsolationUnavailable;
        const cfg = launch.Config.fromSettings(a, d.settings_json) catch return error.IsolationUnavailable;
        var env = try discover.Env.initProcess(a);
        const sbs = try a.alloc(launch.NodeSandbox, nodes.len);
        for (nodes, sbs) |n, *sb| sb.* = launch.nodeSandbox(a, n.sandbox_cfg);
        const iso = try launch.isolation(a, cfg, cwd, env.get("HOME") orelse "", sbs);
        if (std.mem.eql(u8, iso.state, "degraded")) return error.IsolationUnavailable;
    }

    fn startJob(self: *Engine, r: *Run, i: usize) !void {
        const a = self.allocator;
        const j = try a.create(Job);
        j.* = .{ .eng = self, .run = r, .node = i, .attempt = r.nodes[i].attempts, .arena = .init(a), .exec = r.g.exec[i] };
        errdefer {
            j.arena.deinit();
            a.destroy(j);
        }
        const ja = j.arena.allocator();
        const n = r.node(i);
        j.cwd = r.cwd;
        j.outputs = r.g.outputs[i];
        j.timeout_sec = n.timeout_sec;
        j.log_path = try std.fs.path.join(ja, &.{ r.run_dir, r.extra[i].output_rel });
        switch (j.exec) {
            .shell => {
                const node_dir = std.fs.path.dirname(j.log_path) orelse r.run_dir;
                if (n.script_body) |body| {
                    j.script_body = body;
                    j.script_path = try std.fs.path.join(ja, &.{ node_dir, std.fs.path.basename(n.script_name orelse "script.sh") });
                }
                if (n.prompt.len > 0) {
                    j.argv = try shellArgv(ja, n.prompt);
                } else if (n.command) |cmd| if (cmd.len > 0) {
                    const argv = try ja.dupe([]const u8, cmd);
                    if (n.script_name) |sn| for (argv) |*arg| {
                        if (std.mem.eql(u8, arg.*, sn) or (std.mem.startsWith(u8, arg.*, "./") and std.mem.eql(u8, arg.*[2..], sn))) arg.* = j.script_path;
                    };
                    j.argv = argv;
                };
                if (j.argv.len == 0 and j.script_path.len > 0) j.argv = try scriptArgv(ja, j.script_path);
                if (j.argv.len == 0) return error.NoCommand;
                const props = if (n.prop_values) |pv| try std.json.Stringify.valueAlloc(ja, pv, .{}) else "{}";
                j.env_extra = try ja.dupe([2][]const u8, &.{
                    .{ "KEPHAL_DAG_RUN_ID", r.id },
                    .{ "KEPHAL_DAG_NODE_ID", n.id },
                    .{ "KEPHAL_DAG_GOAL", r.goal },
                    .{ "KEPHAL_NODE_PROPS_JSON", props },
                    .{ "KEPHAL_DAG_DEPTH", try std.fmt.allocPrint(ja, "{d}", .{r.depth}) },
                });
                j.sandbox = try self.shellSandbox(ja, r, n);
            },
            .agent, .judge => {
                const runtime = model.resolveRunner(n, r.lead_agent);
                const is_jev = j.exec == .judge and model.isJevRunner(runtime);
                var jev_settings: []const u8 = "";
                var jev_state: []const u8 = "";
                var jev_instructions: []const u8 = "";
                var jev_criteria: []const [2][]const u8 = &.{};
                var jev_min_conf: f64 = 0;
                if (is_jev) {
                    if (self.daemon) |d| jev_settings = try ja.dupe(u8, d.settings_json);
                    jev_state = try buildJevStateJson(ja, r, i);
                    jev_instructions = try ja.dupe(u8, if (n.prompt.len > 0) n.prompt else if (n.desc.len > 0) n.desc else if (n.title.len > 0) n.title else "Choose the next output port for this workflow node.");
                    jev_criteria = try buildJevCriteria(ja, r, i, j.outputs);
                    jev_min_conf = extractMinConfidence(n);
                }
                j.agent = .{
                    .project_id = r.project_id,
                    .cwd = r.cwd,
                    .title = if (n.title.len > 0) n.title else n.id,
                    .runtime = runtime,
                    .model = n.model,
                    .effort = n.effort,
                    .prompt = try buildPrompt(ja, r, i),
                    .outputs = j.outputs,
                    .judge = j.exec == .judge,
                    .timeout_sec = n.timeout_sec,
                    .soft_timeout_sec = if (is_jev) 0 else softTimeoutOf(n.agent_soft_timeout_sec, r.wf.agent_soft_timeout_sec),
                    .jev_settings_json = jev_settings,
                    .jev_state_json = jev_state,
                    .jev_instructions = jev_instructions,
                    .jev_criteria = jev_criteria,
                    .jev_min_confidence = jev_min_conf,
                };
            },
            .human => unreachable,
        }
        _ = self.workers.fetchAdd(1, .acq_rel);
        const t = std.Thread.spawn(shared.worker_thread, workerMain, .{j}) catch |e| {
            _ = self.workers.fetchSub(1, .acq_rel);
            return e;
        };
        t.detach();
        r.extra[i].job = j;
    }

    fn onJobDone(self: *Engine, j: *Job, outcome: Outcome, thread_id: []const u8, agent_run_id: []const u8) void {
        const d = self.daemon.?;
        d.actor_mu.lockUncancelable(gio());
        defer d.actor_mu.unlock(gio());
        const r = j.run;
        const i = j.node;
        if (r.extra[i].job == j) {
            r.extra[i].job = null;
            // The attempt ended: its possible_timeout question is moot.
            r.extra[i].attention = null;
        }
        defer self.gc(r);
        if (r.deleted) return;
        const ra = r.arena.allocator();
        const now = nowSec();
        const st = self.store();
        const id = r.g.ids[i];
        if (agent_run_id.len > 0) r.extra[i].run_ref = ra.dupe(u8, agent_run_id) catch "";
        var end: dagstore.AttemptEnd = .{ .state = "cancelled", .thread_id = thread_id, .run_id = agent_run_id };
        switch (outcome) {
            .ok => |ok| {
                end.state = "done";
                end.summary = ok.summary;
                end.selected_ports_json = std.json.Stringify.valueAlloc(ra, &[_][]const u8{ok.port}, .{}) catch "[]";
            },
            .failed => |msg| {
                end.state = "failed";
                end.err = msg;
            },
            .interrupted => |x| {
                end.state = "interrupted";
                end.err = x.msg;
            },
            .cancelled => {},
            .timeout_cancelled => |msg| {
                end.state = "cancelled";
                end.err = msg;
            },
        }
        dagstore.finishAttempt(st, r.id, id, j.attempt, end, now) catch {};
        const current = r.s.state.isActive() and r.nodes[i].state == .running and r.nodes[i].attempts == j.attempt;
        if (!current) {
            self.persist(r);
            return;
        }
        switch (outcome) {
            .ok => |ok| {
                r.extra[i].summary = ra.dupe(u8, ok.summary) catch "";
                if (ok.summary.len > 0) r.summary = r.extra[i].summary;
                r.s.finish(i, ok.port) catch {
                    r.err_text = std.fmt.allocPrint(ra, "node {s} selected undeclared port \"{s}\"", .{ id, ok.port }) catch "invalid port";
                    r.s.fail(i, "invalid_port") catch {};
                };
            },
            .failed => |msg| {
                r.extra[i].summary = ra.dupe(u8, msg) catch "";
                r.err_text = std.fmt.allocPrint(ra, "node {s}: {s}", .{ id, msg }) catch "node failed";
                r.s.fail(i, "node_failed") catch {};
            },
            .interrupted => |x| {
                r.err_text = std.fmt.allocPrint(ra, "node {s}: {s}", .{ id, x.msg }) catch "interrupted";
                r.s.interrupt(i, x.code) catch {};
            },
            .cancelled => {
                r.err_text = "daemon stopped";
                r.s.interrupt(i, "daemon_stopped") catch {};
            },
            .timeout_cancelled => |msg| {
                // Not a failure: no failure route; dependents are cancelled, other
                // branches go on, and the run ends "cancelled" unless a node fails.
                r.extra[i].summary = ra.dupe(u8, msg) catch "";
                r.err_text = std.fmt.allocPrint(ra, "node {s}: {s}", .{ id, msg }) catch "node cancelled";
                r.s.cancelNode(i) catch {};
            },
        }
        self.pump(r);
    }

    fn runDirAlloc(self: *Engine, a: Allocator, id: []const u8) ![]u8 {
        const dd = self.dataDir();
        if (std.mem.eql(u8, dd, ":memory:")) return std.fs.path.join(a, &.{ "/tmp", "kephal-dag", id });
        return std.fs.path.join(a, &.{ dd, "dag", "runs", id });
    }

    fn projectPathAlloc(self: *Engine, a: Allocator, project_id: []const u8) !?[]const u8 {
        if (project_id.len == 0) return null;
        const raw = (try self.store().getProjectJsonAlloc(project_id)) orelse return null;
        defer self.store().allocator.free(raw);
        const P = struct { Path: []const u8 = "" };
        const p = std.json.parseFromSliceLeaky(P, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
        return if (p.Path.len > 0) p.Path else null;
    }

    /// Node prop_values with the run properties on top (run wins, as in Go).
    fn mergeProps(a: Allocator, node_props: ?std.json.Value, run_props: std.json.Value) !std.json.Value {
        var out: std.json.ObjectMap = .empty;
        if (node_props) |np| if (np == .object) {
            var it = np.object.iterator();
            while (it.next()) |kv| try out.put(a, kv.key_ptr.*, kv.value_ptr.*);
        };
        var it = run_props.object.iterator();
        while (it.next()) |kv| try out.put(a, kv.key_ptr.*, kv.value_ptr.*);
        return .{ .object = out };
    }

    /// Copy the plugin runner of a node into the node itself.
    fn resolvePlugin(self: *Engine, a: Allocator, n: *model.Node) !void {
        if (n.plugin_id.len == 0) return;
        if (n.command != null or n.script_body != null) return;
        const raw = (try catalog.loadAlloc(a, self.dataDir(), .nodes, n.plugin_id)) orelse return;
        const plug = std.json.parseFromSliceLeaky(model.Plugin, a, raw, shared.protocol.parse_options) catch return;
        applyPlugin(n, plug);
    }
};

pub fn applyPlugin(n: *model.Node, plug: model.Plugin) void {
    if (n.kind.len == 0 and plug.runner.kind.len > 0) n.kind = plug.runner.kind;
    if (n.runner.len == 0 and plug.runner.runtime.len > 0) n.runner = plug.runner.runtime;
    if (n.outputs == null) n.outputs = plug.outputs;
    if (n.model.len == 0) n.model = plug.runner.model;
    if (n.effort.len == 0) n.effort = plug.runner.effort;
    if (n.title.len == 0) n.title = plug.name;
    n.command = plug.runner.command;
    // Go ResolveWorkflow: the node's sandbox_cfg wins, else the plugin sandbox.
    if (n.sandbox_cfg == null) n.sandbox_cfg = plug.sandbox;
    if (plug.script_body.len > 0) {
        n.script_body = plug.script_body;
        n.script_name = if (plug.script_name.len > 0) plug.script_name else "script.sh";
    }
}

const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

/// Go: strings.EqualFold(strings.TrimSpace(props[key]), "true"). A JSON bool true counts too.
fn propIsTrue(props: ?std.json.Value, key: []const u8) bool {
    const pv = props orelse return false;
    if (pv != .object) return false;
    const v = pv.object.get(key) orelse return false;
    return switch (v) {
        .bool => |b| b,
        .string => |s| std.ascii.eqlIgnoreCase(std.mem.trim(u8, s, " \t\r\n"), "true"),
        else => false,
    };
}

fn portFromJson(a: Allocator, outputs: []const []const u8, raw: []const u8) ?[]const u8 {
    const ports = std.json.parseFromSliceLeaky([]const []const u8, a, raw, parse_opts) catch return null;
    if (ports.len == 0) return null;
    for (outputs) |o| if (std.mem.eql(u8, o, ports[0])) return o;
    return if (ports[0].len == 0) "" else null;
}

fn mapDecision(outputs: []const []const u8, decision: []const u8) []const u8 {
    const d = std.mem.trim(u8, decision, " \t\r\n");
    for (outputs) |o| if (std.mem.eql(u8, o, d)) return o;
    const yes = [_][]const u8{ "approve", "approved", "accept", "yes", "ok", "pass" };
    const no = [_][]const u8{ "reject", "rejected", "revise", "no", "deny", "fail" };
    for (yes) |w| if (std.ascii.eqlIgnoreCase(d, w)) return if (outputs.len > 0) outputs[0] else "";
    for (no) |w| if (std.ascii.eqlIgnoreCase(d, w)) return if (outputs.len > 1) outputs[1] else d;
    return d;
}

fn safeName(a: Allocator, id: []const u8) []const u8 {
    const out = a.dupe(u8, id) catch return "node";
    for (out) |*c| if (!(std.ascii.isAlphanumeric(c.*) or c.* == '-' or c.* == '_' or c.* == '.')) {
        c.* = '_';
    };
    if (out.len == 0 or out[0] == '.') return "node";
    return out;
}

fn buildPrompt(a: Allocator, r: *Run, i: usize) ![]const u8 {
    const n = r.node(i);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "You run the node \"{s}\" of the workflow \"{s}\".\n", .{ if (n.title.len > 0) n.title else n.id, if (r.wf.name.len > 0) r.wf.name else r.wf.id });
    if (r.goal.len > 0) try out.print(a, "\nGoal:\n{s}\n", .{r.goal});
    const task = if (n.prompt.len > 0) n.prompt else if (n.desc.len > 0) n.desc else n.title;
    if (task.len > 0) try out.print(a, "\nTask:\n{s}\n", .{task});
    var header = false;
    for (r.g.edges) |e| if (!e.back and e.to == i and r.nodes[e.from].state == .done and r.extra[e.from].summary.len > 0) {
        if (!header) try out.appendSlice(a, "\nResults of the previous nodes:\n");
        header = true;
        try out.print(a, "- {s}: {s}\n", .{ r.g.ids[e.from], r.extra[e.from].summary });
    };
    const outs = r.g.outputs[i];
    if (outs.len > 1 or r.g.exec[i] == .judge) {
        try out.appendSlice(a, "\nReport the result with the dag_node_result MCP tool (ports, summary), or end your reply with one last line of JSON: {\"port\":\"<port>\",\"summary\":\"<one sentence>\"}. Valid ports:");
        for (outs) |o| try out.print(a, " {s}", .{o});
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

/// A last non-empty line of the form {"port":"x","summary":"..."} selects the port.
pub fn lastLinePort(a: Allocator, text: []const u8) ?struct { port: []const u8, summary: []const u8 } {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] != '{' or line[line.len - 1] != '}') return null;
        const P = struct { port: []const u8 = "", ports: ?[]const []const u8 = null, summary: []const u8 = "" };
        const p = std.json.parseFromSliceLeaky(P, a, line, parse_opts) catch return null;
        const port = if (p.port.len > 0) p.port else if (p.ports) |ps| (if (ps.len > 0) ps[0] else "") else "";
        if (port.len == 0) return null;
        return .{ .port = port, .summary = p.summary };
    }
    return null;
}

/// The first `max` code points of `s` (whole UTF-8 sequences only).
fn truncateRunes(s: []const u8, max: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (count += 1) {
        if (count == max) return s[0..i];
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(s.len, i + n);
    }
    return s;
}

/// Effective soft timeout of an agent node: the node value, else the workflow
/// value, else 1800 s. A negative value turns it off (0).
fn softTimeoutOf(node_sec: i64, wf_sec: i64) i64 {
    const v = if (node_sec != 0) node_sec else if (wf_sec != 0) wf_sec else default_agent_soft_timeout_sec;
    return if (v < 0) 0 else v;
}

/// attention_json of a node the caller cancelled after a possible timeout.
const final_cancel_marker = "{\"kind\":\"timeout_cancelled\"}";

/// The persisted form of a pending attention ("" = none).
fn attentionJson(a: Allocator, att: ?Attention) []const u8 {
    const v = att orelse return "";
    return std.json.Stringify.valueAlloc(a, v, .{}) catch "";
}

fn tail(text: []const u8, max: usize) []const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len <= max) return t;
    var start = t.len - max;
    while (start < t.len and (t[start] & 0xC0) == 0x80) start += 1;
    return t[start..];
}

/// Pick the output port of a finished shell process.
fn shellOutcome(a: Allocator, outputs: []const []const u8, out_text: []const u8, code: u8) Outcome {
    if (code == 126 or code == 127) return .{ .failed = std.fmt.allocPrint(a, "command not runnable (exit {d}): {s}", .{ code, tail(out_text, 400) }) catch "command not runnable" };
    if (lastLinePort(a, out_text)) |p| {
        if (outputs.len > 0 and !sched.contains(outputs, p.port))
            return .{ .failed = std.fmt.allocPrint(a, "selected undeclared port \"{s}\"", .{p.port}) catch "undeclared port" };
        return .{ .ok = .{ .port = p.port, .summary = if (p.summary.len > 0) p.summary else tail(out_text, summary_max) } };
    }
    const summary = tail(out_text, summary_max);
    if (code == 0) return .{ .ok = .{ .port = if (outputs.len > 0) outputs[0] else "", .summary = summary } };
    if (outputs.len >= 2) return .{ .ok = .{ .port = outputs[1], .summary = summary } };
    return .{ .failed = std.fmt.allocPrint(a, "exited with code {d}: {s}", .{ code, tail(out_text, 400) }) catch "exited with error" };
}

fn workerMain(j: *Job) void {
    const eng = j.eng;
    var thread_id: []const u8 = "";
    var agent_run: []const u8 = "";
    const outcome: Outcome = switch (j.exec) {
        .shell => runShell(j),
        .agent, .judge => blk: {
            const req = j.agent.?;
            if (j.exec == .judge and model.isJevRunner(req.runtime)) {
                break :blk runJevJudge(j, req);
            }
            const res = eng.agent_fn(eng, j, req);
            const report = eng.takeReport(j);
            defer if (report) |rep| rep.deinit(eng.allocator);
            const ja = j.arena.allocator();
            defer {
                eng.allocator.free(res.text);
                eng.allocator.free(res.err);
                eng.allocator.free(res.thread_id);
                eng.allocator.free(res.run_id);
            }
            thread_id = ja.dupe(u8, res.thread_id) catch "";
            agent_run = ja.dupe(u8, res.run_id) catch "";
            if (res.cancelled or j.cancel.load(.seq_cst)) break :blk .cancelled;
            const err = ja.dupe(u8, res.err) catch "";
            if (res.soft_cancelled) break :blk .{ .timeout_cancelled = if (err.len > 0) err else "cancelled after possible timeout" };
            if (res.auth_lost) break :blk .{ .interrupted = .{ .code = "auth_expired", .msg = err } };
            if (!res.ok) break :blk .{ .failed = if (err.len > 0) err else "agent turn failed" };
            const text = ja.dupe(u8, res.text) catch "";
            // 1. An explicit dag_node_result report wins (Go dagAgentRunner.Run).
            // The scheduler routes one port, so the first reported port selects.
            if (report) |rep| {
                const port = ja.dupe(u8, rep.ports[0]) catch "";
                const summary = if (rep.summary.len > 0) ja.dupe(u8, rep.summary) catch "" else tail(text, summary_max);
                break :blk .{ .ok = .{ .port = port, .summary = summary } };
            }
            // 2. The last line of the reply as JSON.
            if (lastLinePort(ja, text)) |p| {
                if (j.outputs.len > 0 and !sched.contains(j.outputs, p.port)) break :blk .{ .failed = std.fmt.allocPrint(ja, "selected undeclared port \"{s}\"", .{p.port}) catch "undeclared port" };
                break :blk .{ .ok = .{ .port = p.port, .summary = if (p.summary.len > 0) p.summary else tail(text, summary_max) } };
            }
            if (j.exec == .judge and j.outputs.len > 1) break :blk .{ .failed = "judge did not select a port" };
            break :blk .{ .ok = .{ .port = if (j.outputs.len > 0) j.outputs[0] else "", .summary = tail(text, summary_max) } };
        },
        .human => unreachable,
    };
    if (j.exec != .shell) switch (outcome) {
        .failed, .timeout_cancelled => |msg| writeAgentLog(j, msg),
        .interrupted => |x| writeAgentLog(j, x.msg),
        .ok, .cancelled => {},
    };
    eng.onJobDone(j, outcome, thread_id, agent_run);
    j.arena.deinit();
    eng.allocator.destroy(j);
    _ = eng.workers.fetchSub(1, .acq_rel);
}

fn extractMinConfidence(n: model.Node) f64 {
    for ([_]?std.json.Value{ n.prop_values, n.extra }) |maybe_v| {
        const v = maybe_v orelse continue;
        if (v != .object) continue;
        if (v.object.get("min_confidence")) |mc| {
            return switch (mc) {
                .float => |f| std.math.clamp(f, 0.0, 1.0),
                .integer => |iv| std.math.clamp(@as(f64, @floatFromInt(iv)), 0.0, 1.0),
                .string => |s| std.math.clamp(std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t")) catch 0.0, 0.0, 1.0),
                else => 0.0,
            };
        }
    }
    return 0.0;
}

fn buildJevStateJson(a: Allocator, r: *Run, i: usize) ![]const u8 {
    const n = r.node(i);
    var rb: shared.json_raw.RawBuilder = .{};
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "workflow", if (r.wf.name.len > 0) r.wf.name else r.wf.id);
    try rb.fieldString(a, &f, "goal", r.goal);
    try rb.fieldString(a, &f, "node_id", n.id);
    try rb.fieldString(a, &f, "node_title", if (n.title.len > 0) n.title else n.id);
    try rb.fieldKey(a, &f, "upstream");
    try rb.beginObject(a);
    var uf = true;
    for (r.g.edges) |e| if (!e.back and e.to == i and r.nodes[e.from].state == .done and r.extra[e.from].summary.len > 0) {
        try rb.fieldString(a, &uf, r.g.ids[e.from], r.extra[e.from].summary);
    };
    try rb.endObject(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn buildJevCriteria(a: Allocator, r: *Run, i: usize, outputs: []const []const u8) ![]const [2][]const u8 {
    var list: std.ArrayList([2][]const u8) = .empty;
    for (outputs) |port| {
        var desc: []const u8 = port;
        for (r.wf.edges orelse &.{}) |e| {
            if (std.mem.eql(u8, e.from, r.g.ids[i]) and std.mem.eql(u8, e.fromPort, port) and std.mem.trim(u8, e.label, " \t\r\n").len > 0) {
                desc = std.mem.trim(u8, e.label, " \t\r\n");
                break;
            }
        }
        try list.append(a, .{ try a.dupe(u8, port), try a.dupe(u8, desc) });
    }
    return list.toOwnedSlice(a);
}

fn runJevJudge(j: *Job, req: AgentJob) Outcome {
    const ja = j.arena.allocator();
    if (j.cancel.load(.seq_cst)) return .cancelled;

    const cfg = judge.resolveForModel(ja, req.jev_settings_json, req.model);
    if (!cfg.isConfigured()) {
        return .{ .failed = "Jev provider is not configured or enabled in Settings > Model Providers" };
    }
    if (!cfg.canUseForDag()) {
        return .{ .failed = "Jev DAG judge is disabled; enable it manually in Settings > Model Providers" };
    }
    const prov = cfg.provider.?;

    var rb: shared.json_raw.RawBuilder = .{};
    var f = true;
    rb.beginObject(ja) catch return .{ .failed = "out of memory" };
    rb.fieldString(ja, &f, "model", prov.model) catch return .{ .failed = "out of memory" };
    rb.fieldRaw(ja, &f, "state", if (req.jev_state_json.len > 0) req.jev_state_json else "{}") catch return .{ .failed = "out of memory" };
    rb.fieldKey(ja, &f, "questions") catch return .{ .failed = "out of memory" };
    rb.beginObject(ja) catch return .{ .failed = "out of memory" };
    var qf = true;
    if (req.outputs.len >= 2) {
        rb.fieldKey(ja, &qf, "route") catch return .{ .failed = "out of memory" };
        rb.beginObject(ja) catch return .{ .failed = "out of memory" };
        var rf = true;
        rb.fieldString(ja, &rf, "type", "choice") catch return .{ .failed = "out of memory" };
        rb.fieldString(ja, &rf, "instructions", req.jev_instructions) catch return .{ .failed = "out of memory" };
        rb.fieldKey(ja, &rf, "criteria") catch return .{ .failed = "out of memory" };
        rb.beginObject(ja) catch return .{ .failed = "out of memory" };
        var cf = true;
        for (req.jev_criteria) |pair| {
            rb.fieldString(ja, &cf, pair[0], pair[1]) catch return .{ .failed = "out of memory" };
        }
        rb.endObject(ja) catch return .{ .failed = "out of memory" };
        rb.endObject(ja) catch return .{ .failed = "out of memory" };
    } else {
        rb.fieldKey(ja, &qf, "proceed") catch return .{ .failed = "out of memory" };
        rb.beginObject(ja) catch return .{ .failed = "out of memory" };
        var rf = true;
        rb.fieldString(ja, &rf, "type", "noul") catch return .{ .failed = "out of memory" };
        rb.fieldString(ja, &rf, "instructions", req.jev_instructions) catch return .{ .failed = "out of memory" };
        rb.endObject(ja) catch return .{ .failed = "out of memory" };
    }
    rb.endObject(ja) catch return .{ .failed = "out of memory" };
    rb.endObject(ja) catch return .{ .failed = "out of memory" };

    const timeout_ms: u32 = if (req.timeout_sec > 0)
        @intCast(@min(@as(i64, 300_000), req.timeout_sec * 1000))
    else
        judge.default_timeout_ms;

    const resp = judge.decideWithCancel(ja, prov, rb.buf.items, timeout_ms, &j.cancel) catch |err| {
        if (j.cancel.load(.acquire)) return .cancelled;
        if (sched.contains(req.outputs, "human")) {
            const summary = std.fmt.allocPrint(ja, "Jev unavailable ({s}); escalated to human", .{@errorName(err)}) catch "Jev unavailable; escalated to human";
            return .{ .ok = .{ .port = "human", .summary = summary } };
        }
        return .{ .failed = std.fmt.allocPrint(ja, "Jev request failed: {s}", .{@errorName(err)}) catch "Jev request failed" };
    };
    if (j.cancel.load(.acquire)) return .cancelled;
    const resp_model = if (resp.model.len > 0) resp.model else prov.model;

    if (req.outputs.len >= 2) {
        const ans = resp.answers.get("route") orelse return .{ .failed = "Jev response missing route answer" };
        var chosen = ans.choice;
        if (!sched.contains(req.outputs, chosen)) {
            const mapped = mapDecision(req.outputs, chosen);
            if (!sched.contains(req.outputs, mapped)) {
                return .{ .failed = std.fmt.allocPrint(ja, "Jev selected undeclared port \"{s}\"", .{chosen}) catch "undeclared port" };
            }
            chosen = mapped;
        }
        if (req.jev_min_confidence > 0 and ans.confidence < req.jev_min_confidence and sched.contains(req.outputs, "human")) {
            const summary = std.fmt.allocPrint(ja, "Jev ({s}) confidence {d:.1}% < {d:.1}%; escalated to human ({d}ms)", .{
                resp_model, ans.confidence * 100.0, req.jev_min_confidence * 100.0, resp.latency_ms,
            }) catch "Jev low confidence; escalated to human";
            return .{ .ok = .{ .port = "human", .summary = summary } };
        }
        const summary = std.fmt.allocPrint(ja, "Jev ({s}) -> {s} (confidence {d:.1}%, {d}ms)", .{
            resp_model, chosen, ans.confidence * 100.0, resp.latency_ms,
        }) catch "Jev routed";
        return .{ .ok = .{ .port = chosen, .summary = summary } };
    }

    const p_ok = resp.probability("proceed") orelse return .{ .failed = "Jev response missing a valid proceed probability" };
    if (!jevMayProceed(p_ok, req.jev_min_confidence)) {
        return .{ .failed = std.fmt.allocPrint(ja, "Jev did not authorize proceeding ({d:.1}%)", .{p_ok * 100.0}) catch "Jev did not authorize proceeding" };
    }
    const port = if (req.outputs.len > 0) req.outputs[0] else "";
    const summary = std.fmt.allocPrint(ja, "Jev ({s}) noul={d:.1}% ({d}ms)", .{
        resp_model, p_ok * 100.0, resp.latency_ms,
    }) catch "Jev evaluated";
    return .{ .ok = .{ .port = port, .summary = summary } };
}

fn jevMayProceed(probability: f64, min_confidence: f64) bool {
    return probability > 0.5 and probability >= min_confidence;
}

test "single-output Jev judge requires affirmative probability and configured confidence" {
    try std.testing.expect(!jevMayProceed(0.1, 0));
    try std.testing.expect(!jevMayProceed(0.5, 0));
    try std.testing.expect(!jevMayProceed(0.7, 0.8));
    try std.testing.expect(jevMayProceed(0.8, 0.8));
}

/// Write the error of a failed agent or judge attempt to its node log. The
/// node thread holds the transcript, but a turn that fails before the CLI
/// starts has no transcript. The run result and `kephal flow logs` point to
/// this file.
fn writeAgentLog(j: *Job, msg: []const u8) void {
    const io = gio();
    // start() owns the run directory. A worker finishing after run.delete
    // must never recreate it or replace a file that is already there.
    const line = std.fmt.allocPrint(j.arena.allocator(), "{s}\n", .{msg}) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = j.log_path, .data = line, .flags = .{ .exclusive = true } }) catch {};
}

fn watchdog(j: *Job, deadline_ms: i64) void {
    const io = gio();
    while (!j.done.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline_ms) {
            j.timed_out.store(true, .release);
            j.killProcess();
            return;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch return;
    }
}

fn runShell(j: *Job) Outcome {
    const ja = j.arena.allocator();
    if (j.cancel.load(.seq_cst)) return .cancelled;
    const fail = struct {
        fn f(a: Allocator, what: []const u8, e: anyerror) Outcome {
            return .{ .failed = std.fmt.allocPrint(a, "{s}: {s}", .{ what, @errorName(e) }) catch what };
        }
    }.f;
    const io = workspace.sharedProcIo();
    if (std.fs.path.dirname(j.log_path)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch |e| return fail(ja, "create node dir", e);
    if (j.script_path.len > 0) std.Io.Dir.cwd().writeFile(io, .{ .sub_path = j.script_path, .data = j.script_body }) catch |e| return fail(ja, "write script", e);
    var env = workspace.processEnviron().createMap(ja) catch |e| return fail(ja, "environment", e);
    for (j.env_extra) |kv| env.put(kv[0], kv[1]) catch {};
    @import("../runtime/command_output.zig").prepareEnv(&env) catch |e| return fail(ja, "environment", e);
    // Go dagShellRunner: a selected sandbox wraps the command; an unusable one
    // fails the node instead of running it on the host.
    var argv = j.argv;
    var cwd = j.cwd;
    if (j.sandbox) |sb| {
        if (sb.err.len > 0) return .{ .failed = std.fmt.allocPrint(ja, "sandbox ({s}): {s}", .{ @import("../sandbox/sandbox.zig").backendLabel(sb.backend), sb.err }) catch sb.err };
        argv = launch.wrap(ja, sb, j.argv, &env) catch |e| return fail(ja, "sandbox", e);
        std.Io.Dir.cwd().access(io, cwd, .{}) catch {
            cwd = sb.cwd;
        };
    }
    const log = std.Io.Dir.cwd().createFile(io, j.log_path, .{ .truncate = true }) catch |e| return fail(ja, "create log", e);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
        .pgid = thread_lock.child_pgid,
        .create_no_window = true,
    }) catch |e| {
        log.close(io);
        return fail(ja, "spawn", e);
    };
    log.close(io);
    const pid: i32 = if (builtin.os.tag == .windows) 0 else @intCast(child.id.?);
    j.pgid.store(pid, .seq_cst);
    if (builtin.os.tag == .windows) j.win_child.store(@intFromPtr(child.id.?), .seq_cst);
    if (j.cancel.load(.seq_cst)) j.killProcess();
    var wd: ?std.Thread = null;
    if (j.timeout_sec > 0) {
        const deadline = std.Io.Clock.awake.now(gio()).toMilliseconds() + j.timeout_sec * 1000;
        wd = std.Thread.spawn(shared.worker_thread, watchdog, .{ j, deadline }) catch null;
    }
    const term = child.wait(io);
    // wait closed the Windows handle: stop() must not use it any more.
    j.win_child.store(0, .seq_cst);
    // The node is over: no process of its group may outlive it.
    killGroup(pid);
    j.pgid.store(0, .seq_cst);
    j.done.store(true, .release);
    if (wd) |t| t.join();
    const raw_out = std.Io.Dir.cwd().readFileAlloc(io, j.log_path, ja, .limited(4 << 20)) catch "";
    const decoded = @import("../runtime/command_output.zig").decodeIfNeeded(ja, raw_out) catch null;
    // Windows shells end lines with CRLF; summaries and ports use LF.
    const text = decoded orelse raw_out;
    const out_text = std.mem.replaceOwned(u8, ja, text, "\r\n", "\n") catch text;
    if (j.cancel.load(.seq_cst)) return .cancelled;
    if (j.timed_out.load(.acquire)) return .{ .failed = std.fmt.allocPrint(ja, "timed out after {d}s", .{j.timeout_sec}) catch "timed out" };
    const t = term catch |e| return fail(ja, "wait", e);
    return switch (t) {
        .exited => |code| shellOutcome(ja, j.outputs, out_text, code),
        else => .{ .failed = std.fmt.allocPrint(ja, "terminated: {f}", .{t}) catch "terminated" },
    };
}

// ── human gate notification ───────────────────────────────────────────

/// Show "approval needed" on the desktop: notify-send on Linux, osascript on
/// macOS. Windows has no notifier without the GUI; the GUI shows the gate.
/// KEPHAL_DAG_NOTIFY=0 turns it off (tests). The process runs on its own
/// thread, so the caller does not wait.
fn desktopNotify(eng: *Engine, gate: GateNotice) void {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return;
    if (std.c.getenv("KEPHAL_DAG_NOTIFY")) |v| if (std.mem.eql(u8, std.mem.span(v), "0")) return;
    const a = eng.allocator;
    if (gate.kind == .possible_timeout) {
        const t_title = std.fmt.allocPrint(a, "[Kephal] Agent node may have timed out: {s}", .{gate.workflow}) catch return;
        const t_body = std.fmt.allocPrint(a, "Node {s} runs past its soft timeout and still runs.\nkephal flow confirm-timeout {s} {s} --action <continue|cancel>", .{ gate.node_id, gate.run_id, gate.node_id }) catch {
            a.free(t_title);
            return;
        };
        const tt = std.Thread.spawn(.{}, notifyMain, .{ a, t_title, t_body }) catch {
            a.free(t_title);
            a.free(t_body);
            return;
        };
        tt.detach();
        return;
    }
    const title = std.fmt.allocPrint(a, "[Kephal] Approval needed: {s}", .{gate.workflow}) catch return;
    const ports = std.mem.join(a, "|", gate.ports) catch {
        a.free(title);
        return;
    };
    defer a.free(ports);
    const body = std.fmt.allocPrint(a, "{s}\nkephal flow resolve {s} {s} --port <{s}>", .{ gate.title, gate.run_id, gate.node_id, ports }) catch {
        a.free(title);
        return;
    };
    const t = std.Thread.spawn(.{}, notifyMain, .{ a, title, body }) catch {
        a.free(title);
        a.free(body);
        return;
    };
    t.detach();
}

fn notifyMain(a: Allocator, title: []u8, body: []u8) void {
    defer a.free(title);
    defer a.free(body);
    const io = workspace.sharedProcIo();
    const argv: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "osascript", "-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run", title, body }
    else
        &.{ "notify-send", "-a", "Kephal", "-u", "critical", title, body };
    var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true }) catch return;
    _ = child.wait(io) catch {};
}

// ── agent runner over the daemon executor ─────────────────────────────

/// Words of runtime errors that mean the login is gone. The run parks as
/// interrupted; the user logs in again and resumes.
pub fn isAuthError(msg: []const u8) bool {
    const kws = [_][]const u8{ "unauthenticated", "unauthorized", "not logged in", "not signed in", "please log in", "please login", "login required", "auth_expired", "authentication", "invalid api key", "401", "you are not logged into" };
    for (kws) |k| if (std.ascii.findIgnoreCase(msg, k) != null) return true;
    return false;
}

fn ensureHeadlessProject(eng: *Engine) !void {
    const st = eng.store();
    if (try st.getProjectJsonAlloc(headless_project)) |raw| {
        st.allocator.free(raw);
        return;
    }
    const a = eng.allocator;
    const dd = eng.dataDir();
    const path = if (std.mem.eql(u8, dd, ":memory:")) try a.dupe(u8, "/tmp/kephal-dag/workspace") else try std.fs.path.join(a, &.{ dd, "dag", "workspace" });
    defer a.free(path);
    std.Io.Dir.cwd().createDirPath(gio(), path) catch {};
    const json = try std.json.Stringify.valueAlloc(a, .{ .ID = headless_project, .Name = "DAG runs", .Path = path }, .{});
    defer a.free(json);
    try st.upsertProject(headless_project, path, json);
}

/// Both the executor (thread JSON) and file RPCs (worktree column) must use
/// the run directory, including for legacy "__dag_headless__" projects.
fn bindRunDirectory(eng: *Engine, thread_id: []const u8, cwd: []const u8) !void {
    if (cwd.len == 0) return;
    const st = eng.store();
    const a = eng.allocator;
    const raw = (try st.getThreadJsonAlloc(thread_id)) orelse return error.NotFound;
    defer st.allocator.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidState;
    try parsed.value.object.put(parsed.arena.allocator(), "Worktree", .{ .string = cwd });
    const out = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
    defer a.free(out);
    try st.updateWorkspaceThread(thread_id, cwd, out);
}

fn rpcId(a: Allocator, d: *Daemon, method: []const u8, params: []const u8) ![]u8 {
    const res = try d.dispatchRpc(method, "", params, false);
    defer res.deinit(d.allocator);
    const P = struct { ID: []const u8 = "" };
    const p = try std.json.parseFromSlice(P, a, res.body, parse_opts);
    defer p.deinit();
    if (p.value.ID.len == 0) return error.InvalidState;
    return a.dupe(u8, p.value.ID);
}

fn runAgentTurn(eng: *Engine, job: *Job, req: AgentJob) AgentResult {
    const a = eng.allocator;
    const d = eng.daemon.?;
    const io = gio();
    const errRes = struct {
        fn f(al: Allocator, what: []const u8, e: anyerror) AgentResult {
            return .{ .ok = false, .err = std.fmt.allocPrint(al, "{s}: {s}", .{ what, @errorName(e) }) catch &.{} };
        }
    }.f;
    const project = if (req.project_id.len > 0) req.project_id else headless_project;
    if (req.project_id.len == 0) {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        ensureHeadlessProject(eng) catch |e| return errRes(a, "headless project", e);
    }
    // The DAG already selected a shared run directory. Inheriting the project's
    // isolation default would allocate a separate checkout for every node.
    const tparams = std.json.Stringify.valueAlloc(a, .{
        .ProjectID = project,
        .Title = req.title,
        .Runtime = req.runtime,
        .Model = req.model,
        .Effort = req.effort,
        .Role = "dag-node",
        .WorkspaceMode = "local",
    }, .{}) catch |e| return errRes(a, "params", e);
    defer a.free(tparams);
    const thread_id = rpcId(a, d, "thread.create", tparams) catch |e| return errRes(a, "thread.create", e);
    // The job arena copy outlives res.thread_id, which workerMain frees before onJobDone.
    const bound_thread = job.arena.allocator().dupe(u8, thread_id) catch "";
    {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        bindRunDirectory(eng, thread_id, req.cwd) catch |e| {
            var r = errRes(a, "DAG working directory", e);
            r.thread_id = thread_id;
            return r;
        };
        job.agent_thread_id = bound_thread;
    }
    const sparams = std.json.Stringify.valueAlloc(a, .{ .ThreadID = thread_id, .Text = req.prompt }, .{}) catch |e| {
        a.free(thread_id);
        return errRes(a, "params", e);
    };
    defer a.free(sparams);
    const run_id = rpcId(a, d, "run.send", sparams) catch |e| {
        var r = errRes(a, "run.send", e);
        r.thread_id = thread_id;
        return r;
    };
    {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        job.agent_run_id = run_id;
    }
    var res: AgentResult = .{ .ok = false, .thread_id = thread_id, .run_id = run_id };
    const deadline: ?i64 = if (req.timeout_sec > 0) std.Io.Clock.awake.now(io).toMilliseconds() + req.timeout_sec * 1000 else null;
    const turn_start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    job.started_at.store(nowSec(), .release);
    job.soft_window_ms.store(turn_start_ms, .release);
    var cancel_sent = false;
    var give_up_ms: ?i64 = null;
    const RunState = struct { State: []const u8 = "", Detail: []const u8 = "" };
    while (true) {
        // Daemon shutdown: the executor got run.cancel; do not hold shutdown
        // longer than 10 s for a turn that does not end.
        if (eng.stopping.load(.acquire) and cancel_sent) {
            const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
            if (give_up_ms == null) give_up_ms = now_ms + 10_000;
            if (now_ms >= give_up_ms.?) {
                res.cancelled = true;
                return res;
            }
        }
        // Soft timeout: ask the waiting caller once per window; the turn goes on.
        if (req.soft_timeout_sec > 0 and !cancel_sent and !job.attention_pending.load(.acquire)) {
            const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now_ms - job.soft_window_ms.load(.acquire) >= req.soft_timeout_sec * 1000) eng.raiseAttention(job, req.soft_timeout_sec);
        }
        // A hard timeout_sec stops the turn whether or not a question is pending.
        const want_cancel = job.cancel.load(.seq_cst) or job.soft_cancel.load(.acquire) or
            (deadline != null and std.Io.Clock.awake.now(io).toMilliseconds() >= deadline.?);
        if (want_cancel and !cancel_sent) {
            cancel_sent = true;
            const cp = std.json.Stringify.valueAlloc(a, .{ .RunID = run_id }, .{}) catch null;
            if (cp) |p| {
                defer a.free(p);
                if (d.dispatchRpc("run.cancel", "", p, false)) |cr| cr.deinit(d.allocator) else |_| {}
            }
        }
        var state_buf: [32]u8 = undefined;
        var state: []const u8 = "";
        var detail: []u8 = &.{};
        // Go waitForDomainRunTerminal: a run row that cannot be read ends the wait
        // with an error instead of polling forever.
        var lost = false;
        {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            const row = d.store.getRunJsonAlloc(run_id) catch null;
            if (row == null) lost = true;
            if (row) |raw| {
                defer d.store.allocator.free(raw);
                if (std.json.parseFromSlice(RunState, a, raw, parse_opts)) |p| {
                    defer p.deinit();
                    const n = @min(p.value.State.len, state_buf.len);
                    @memcpy(state_buf[0..n], p.value.State[0..n]);
                    state = state_buf[0..n];
                    detail = a.dupe(u8, p.value.Detail) catch &.{};
                } else |_| {}
            }
        }
        if (lost) {
            res.err = std.fmt.allocPrint(a, "agent run {s} could not be read from the store", .{run_id}) catch &.{};
            return res;
        }
        // Terminal states match Go waitForDomainRunTerminal, including needs_reconcile.
        const done = std.mem.eql(u8, state, "completed") or std.mem.eql(u8, state, "failed") or
            std.mem.eql(u8, state, "cancelled") or std.mem.eql(u8, state, "interrupted") or
            std.mem.eql(u8, state, "needs_reconcile");
        if (!done) {
            a.free(detail);
            io.sleep(.fromMilliseconds(250), .awake) catch {};
            continue;
        }
        if (std.mem.eql(u8, state, "completed")) {
            a.free(detail);
            res.ok = true;
            res.text = finalAssistantText(eng, thread_id, run_id) catch &.{};
        } else {
            if (detail.len == 0) {
                a.free(detail);
                detail = std.fmt.allocPrint(a, "agent run {s} ended with state {s}", .{ run_id, state }) catch &.{};
            }
            res.err = detail;
            res.cancelled = cancel_sent and job.cancel.load(.seq_cst);
            if (cancel_sent and !res.cancelled) {
                a.free(res.err);
                const hard = deadline != null and std.Io.Clock.awake.now(io).toMilliseconds() >= deadline.?;
                res.soft_cancelled = job.soft_cancel.load(.acquire) and !hard;
                res.err = if (res.soft_cancelled)
                    std.fmt.allocPrint(a, "cancelled after possible timeout ({d}s; the caller confirmed cancel)", .{@divTrunc(std.Io.Clock.awake.now(io).toMilliseconds() - turn_start_ms, 1000)}) catch &.{}
                else
                    std.fmt.allocPrint(a, "agent turn timed out after {d}s", .{req.timeout_sec}) catch &.{};
            }
            res.auth_lost = !cancel_sent and isAuthError(res.err);
        }
        return res;
    }
}

fn finalAssistantText(eng: *Engine, thread_id: []const u8, run_id: []const u8) ![]u8 {
    const a = eng.allocator;
    const d = eng.daemon.?;
    d.actor_mu.lockUncancelable(gio());
    defer d.actor_mu.unlock(gio());
    const raw = try d.store.queryThreadTimelineRaw(thread_id, 0, 1000);
    defer d.store.allocator.free(raw);
    const E = struct { RunID: []const u8 = "", Kind: []const u8 = "", Text: []const u8 = "", Phase: ?shared.protocol.AssistantPhase = null };
    const p = try std.json.parseFromSlice([]const E, a, raw, parse_opts);
    defer p.deinit();
    var answer: shared.protocol.TurnReply = .{};
    for (p.value, 0..) |e, i| if (std.mem.eql(u8, e.Kind, "assistant") and std.mem.eql(u8, e.RunID, run_id) and std.mem.trim(u8, e.Text, " \t\r\n").len != 0) {
        answer.observe(i, e.Phase);
    };
    return a.dupe(u8, if (answer.last) |i| p.value[i].Text else "");
}

test "shell outcome maps exit codes and last-line JSON to ports" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two: []const []const u8 = &.{ "pass", "fail" };
    try std.testing.expectEqualStrings("pass", shellOutcome(a, two, "ok\n", 0).ok.port);
    try std.testing.expectEqualStrings("fail", shellOutcome(a, two, "bad\n", 1).ok.port);
    try std.testing.expectEqualStrings("fail", shellOutcome(a, two, "x\n{\"port\":\"fail\",\"summary\":\"s\"}\n", 0).ok.port);
    try std.testing.expect(shellOutcome(a, two, "{\"port\":\"other\"}", 0) == .failed);
    try std.testing.expect(shellOutcome(a, &.{"next"}, "boom", 2) == .failed);
    try std.testing.expect(shellOutcome(a, &.{"next"}, "", 127) == .failed);
    try std.testing.expect(isAuthError("Error: 401 Unauthorized"));
    try std.testing.expect(!isAuthError("compile error"));
    try std.testing.expectEqualStrings("approved", mapDecision(&.{ "approved", "rejected" }, "approve"));
    try std.testing.expectEqualStrings("rejected", mapDecision(&.{ "approved", "rejected" }, "rejected"));
}
