//! Single-Thread Core Actor Hub + Persistent Dual-Mode IPC Server (v1 legacy + v2 multiplexed).
//! Eliminates Go's 130+ Mutexes: all Store writes, 6-domain SegmentCache invalidations,
//! PUSH_DELTA subscriber broadcasts, and Hot-Restart Drain transitions execute deterministically.
const std = @import("std");
const config_store = @import("../config/mod.zig");
const effort_levels = @import("../runtime/effort.zig");
const builtin = @import("builtin");
const shared = @import("shared");
const Store = @import("../store/db.zig").Store;
const PtyManager = @import("../pty/pty.zig").PtyManager;
const pty_mod = @import("../pty/pty.zig");
const workspace = @import("../workspace/workspace.zig");
const workspace_dirs = @import("workspace_dirs.zig");
const executor = @import("../runtime/executor.zig");
const session_context = @import("../runtime/session_context.zig");
const rt_core = @import("../runtime/core.zig");
const codex_rt = @import("../runtime/codex.zig");
const pi_rt = @import("../runtime/pi.zig");
const dim_steer = @import("../runtime/dim_steer.zig");
const thread_lock = @import("../runtime/thread_lock.zig");
const title_gen = @import("../runtime/title.zig");
const discover = @import("../runtime/discover.zig");
const rt_preview = @import("../runtime/preview.zig");
const version_check = @import("../runtime/version.zig");
const auth_probe = @import("../runtime/auth.zig");
const installer = @import("../runtime/install.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const ext = @import("../ext/ext.zig");
const cua = @import("../cua/cua.zig");
const providers_mod = @import("../providers/providers.zig");
const updater_mod = @import("../updater/updater.zig");
const relay_mod = @import("../relay/relay.zig");
const TailnetManager = @import("../tailnet/manager.zig");
const err_detail = @import("rpc/err_detail.zig");
const app_proxy = @import("../net/proxy.zig");
const task_life = @import("task_life.zig");
const agentic = @import("agentic.zig");
const bot_dispatch = @import("../bot/dispatch.zig");
const Allocator = std.mem.Allocator;

pub const TitleGenHookFn = *const fn (ctx: ?*anyopaque, a: Allocator, runtime: []const u8, model: []const u8, prompt: []const u8) anyerror![]u8;
pub const TurnRunnerHookFn = *const fn (ctx: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void;

pub const ThreadLease = struct {
    run_id: []u8,
    writer_id: []u8,
    runtime: []u8 = &.{},
    epoch: u64,
    has_live_worker: bool = false,
    cancelling: bool = false,
    bot_dispatch: bool = false,
    /// Borrowed from run.promote only while awaiting an OpenCode acknowledgement.
    promoting_id: []const u8 = "",
    workspace_binding: [64]u8 = @splat(0),
    workspace_path: [64]u8 = @splat(0),

    pub fn binding(self: *const ThreadLease) []const u8 {
        return if (self.workspace_binding[0] == 0) "" else &self.workspace_binding;
    }

    pub fn deinit(self: *ThreadLease, a: Allocator) void {
        a.free(self.run_id);
        a.free(self.writer_id);
        if (self.runtime.len > 0) a.free(self.runtime);
        self.run_id = &.{};
        self.writer_id = &.{};
        self.runtime = &.{};
    }
};

const SteerTarget = union(enum) {
    codex: *std.Io.File,
    agy: *std.Io.File,
    claude: *std.Io.File,
    pi: *std.Io.File,
    dim: *dim_steer.Inbox,
    opencode: *executor.OpenCodeControl,
};

pub const LiveControl = struct {
    target: SteerTarget,
    thread_id: []u8,
    epoch: u64,
    io: std.Io,
    codex_thread_id: []u8 = &.{},
    codex_turn_id: []u8 = &.{},
    next_rpc_id: i64 = 100,
    agy_in_flight: ?*std.atomic.Value(i32) = null,
    steer_split: ?*std.atomic.Value(bool) = null,

    pub fn deinit(self: *LiveControl, a: Allocator) void {
        a.free(self.thread_id);
        if (self.codex_thread_id.len > 0) a.free(self.codex_thread_id);
        if (self.codex_turn_id.len > 0) a.free(self.codex_turn_id);
    }
};

pub const ExtraRpcFn = *const fn (ctx: *anyopaque, method: []const u8, command_id: []const u8, params_json: []const u8) anyerror!?[]u8;

pub const RpcResult = struct {
    codec: shared.frame.Codec = .json,
    body: []u8,

    pub fn deinit(self: RpcResult, a: Allocator) void {
        a.free(self.body);
    }
};

pub const Subscriber = struct {
    conn: *shared.transport.Conn,
    write_mu: *std.Io.Mutex,
    thread_id: []u8,
};

pub const Daemon = struct {
    allocator: Allocator,
    /// Live child processes share one spawn mutex and an allocator for argv, cwd and env.
    /// The global single-threaded Io uses Allocator.failing and cannot spawn processes;
    /// all spawns share `workspace.sharedProcIo()` so Windows `process_spawn_mutex` is unified.
    data_dir: []u8,
    /// Read under actor_mu. New allocations also verify this durable revision
    /// just before publication, outside the actor.
    agenticfs: shared.protocol.AgenticFSControl = .{},
    version: []const u8,
    build_id: []u8,
    self_exe: []u8,
    store: Store,
    history_mu: std.Io.Mutex = .init,
    history_reader: ?Store = null,
    marker_mu: std.Io.Mutex = .init,
    pty: PtyManager,
    auth_mgr: auth_probe.RuntimeAuthManager,
    install_mgr: installer.Manager = .{},
    relay_mgr: *relay_mod.RelayManager,
    tailnet_mgr: ?*TailnetManager = null,
    tailnet_error: []const u8 = "",
    bot_http: shared.HttpClient,
    actor_mu: std.Io.Mutex = .init, // serializes Core Actor execution cleanly across I/O reader threads
    storage_mu: std.Io.Mutex = .init, // one maintenance pass at a time, always acquired before actor_mu
    event_cv: std.Io.Condition = .init,
    /// Existing desktop long polls double as a liveness check. A daemon can
    /// outlive its window and continue serving headless browser tools.
    last_gui_poll_ms: std.atomic.Value(i64) = .init(-1),
    stopping: std.atomic.Value(bool) = .init(false),
    draining: std.atomic.Value(bool) = .init(false),
    active_runs: std.atomic.Value(i64) = .init(0),
    active_dag_runs: std.atomic.Value(i64) = .init(0),
    active_bot_jobs: std.atomic.Value(i64) = .init(0),
    connected_clients: std.atomic.Value(i64) = .init(0),
    clients_mu: std.Io.Mutex = .init,
    connections: std.DoublyLinkedList = .{},
    connections_empty: std.Io.Condition = .init,
    client_pids: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    anon_clients: usize = 0,
    settings_json: []u8,
    extensions_settings_json: ?[]u8 = null,
    probe_json: []u8,
    subscribers: std.ArrayList(Subscriber) = .empty,
    extra_router: ?ExtraRpcFn = null,
    extra_router_ctx: ?*anyopaque = null,
    /// Routes RPCs that wait (tool.ask_user, tool.subagent_wait). `dispatchRpc` calls it
    /// before it takes `actor_mu`; the router returns null for every other method.
    blocking_router: ?ExtraRpcFn = null,
    pid_mu: std.Io.Mutex = .init,
    /// Serializes live runtime CLI probes (`probe` RPC) so concurrent GUI refreshes share one pass.
    probe_mu: std.Io.Mutex = .init,
    last_full_probe_ms: ?i64 = null,
    /// Incremented whenever an install or sign-in change updates `probe_json` so an in-flight
    /// older probe retries against the new catalog instead of overwriting it with stale data.
    probe_generation: u64 = 0,
    active_pids: std.StringHashMapUnmanaged(std.process.Child.Id) = .empty,
    cancelled_runs: std.StringHashMapUnmanaged(void) = .empty,
    /// Live Codex stdin control channels keyed by `run_id` (protected by `pid_mu`).
    active_controls: std.StringHashMapUnmanaged(LiveControl) = .empty,
    /// Single-writer per-thread leases keyed by `thread_id` (protected by `actor_mu`).
    thread_leases: std.StringHashMapUnmanaged(ThreadLease) = .empty,
    /// Strictly monotonically increasing writer fencing epoch (protected by `actor_mu`).
    writer_epoch_seq: u64 = 0,
    /// Optional test hook overriding the ephemeral CLI invocation in `thread.generate_title`.
    title_gen_hook: ?TitleGenHookFn = null,
    title_gen_hook_ctx: ?*anyopaque = null,
    /// Optional test hook overriding `executor.runLiveTurnThread` for deterministic concurrency tests.
    turn_runner_hook: ?TurnRunnerHookFn = null,
    turn_runner_hook_ctx: ?*anyopaque = null,

    pub fn init(a: Allocator, data_dir: []const u8, version: []const u8, build_id: []const u8, self_exe: []const u8) !*Daemon {
        const self = try a.create(Daemon);
        errdefer a.destroy(self);
        const dir_copy = try a.dupe(u8, data_dir);
        errdefer a.free(dir_copy);
        const bid_copy = try a.dupe(u8, build_id);
        errdefer a.free(bid_copy);
        const exe_copy = try a.dupe(u8, self_exe);
        errdefer a.free(exe_copy);
        var st = try Store.open(a, data_dir);
        errdefer st.close();
        st.reconcileOrphanedRunsOnStartup();
        const def_settings = try config_store.load(a, data_dir, try st.cachedProjects());
        errdefer a.free(def_settings);
        // The disk catalog can supply models and account metadata. Availability is
        // verified against this process's environment on the first probe.
        const def_probe = loadProbeMapJsonAlloc(a, data_dir) catch try a.dupe(u8, "{}");
        errdefer a.free(def_probe);
        const rm = try relay_mod.RelayManager.init(a, data_dir, def_settings);
        errdefer rm.deinit();

        self.* = .{
            .allocator = a,
            .data_dir = dir_copy,
            .version = version,
            .build_id = bid_copy,
            .self_exe = exe_copy,
            .store = st,
            .pty = .{ .allocator = a, .data_dir = dir_copy },
            .auth_mgr = .{ .allocator = a, .data_dir = dir_copy },
            .relay_mgr = rm,
            .bot_http = .init(a, workspace.sharedProcIo(), .{ .max_in_flight = 16 }),
            .settings_json = def_settings,
            .probe_json = def_probe,
        };
        // A corrupt or unavailable optional profile must not break local IPC.
        self.tailnet_mgr = TailnetManager.init(self) catch |err| blk: {
            self.tailnet_error = @errorName(err);
            break :blk null;
        };
        app_proxy.installFromSettings(def_settings) catch {};
        self.pty.setExitCallback(self, onCliTabExited);
        self.pty.applySettingsJson(a, def_settings) catch {};
        self.auth_mgr.setNotify(self, onRuntimeAuthChanged);
        cua.setNotify(self, onComputerInstallFinished);
        auth_probe.detachLegacyCodexAuthHardlinks(a, dir_copy);
        agentic.reconcile(self) catch |err| std.log.warn("agenticFS startup recovery: {s}", .{@errorName(err)});
        return self;
    }

    fn onComputerInstallFinished(ctx: *anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        if (self.stopping.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (self.stopping.load(.acquire)) return;
        _ = self.store.emitEvent("ComputerInstallFinished", "cua", "", "", 0, null) catch {};
        self.event_cv.broadcast(io);
    }

    fn onRuntimeAuthChanged(ctx: *anyopaque, runtime_id: []const u8, finished: bool) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        if (self.stopping.load(.acquire)) return;
        if (finished and (std.mem.eql(u8, runtime_id, "pi") or std.mem.eql(u8, runtime_id, "codex"))) {
            self.refreshLocalAccount(runtime_id) catch {};
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (self.stopping.load(.acquire)) return;
        _ = self.store.emitEvent(if (finished) "RuntimeAuthFinished" else "RuntimeAuthUpdated", "auth", runtime_id, "", 0, null) catch {};
        self.event_cv.broadcast(io);
    }

    // Publish a runtime's local auth.json state (Pi / Codex) before the GUI sees
    // RuntimeAuthFinished. A full model or quota probe may still be on the network.
    fn refreshLocalAccount(self: *Daemon, runtime_id: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const settings = try self.snapshotSettingsJsonAlloc();
        defer self.allocator.free(settings);
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, settings, .{});
        const env = try discover.Env.initProcess(a);
        const status = try auth_probe.probeRuntimeStatusAlloc(a, runtime_id, "", &env.map, root, self.data_dir, 0, false, &self.stopping);
        const account = status.account orelse return;
        const account_json = try account.toJsonAlloc(a);

        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (self.stopping.load(.acquire) or !std.mem.eql(u8, settings, self.settings_json)) return;
        var map = try std.json.parseFromSliceLeaky(std.json.Value, a, self.probe_json, .{});
        if (map != .object) return;
        const entry = map.object.getPtr(runtime_id) orelse return;
        if (entry.* != .object) return;
        if (!account.canReuseQuota(entry.object.get("Account"))) _ = entry.object.swapRemove("Quota");
        try entry.object.put(a, "Account", try std.json.parseFromSliceLeaky(std.json.Value, a, account_json, .{}));
        const updated = try std.json.Stringify.valueAlloc(self.allocator, map, .{});
        self.allocator.free(self.probe_json);
        self.probe_json = updated;
        self.probe_generation +%= 1;
        saveProbeMapJson(self.allocator, self.data_dir, updated);
    }

    pub fn onRuntimeInstallFinished(self: *Daemon, runtime_id: []const u8, installed_path: []const u8, verified_version: []const u8) void {
        if (self.stopping.load(.acquire)) return;
        version_check.invalidateVersionCache(runtime_id);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (self.stopping.load(.acquire)) return;
        if (installed_path.len > 0 and verified_version.len > 0) {
            if (discover.mergeVerifiedRuntimeJsonAlloc(self.allocator, self.probe_json, self.settings_json, runtime_id, installed_path, verified_version)) |merged| {
                self.allocator.free(self.probe_json);
                self.probe_json = merged;
                self.probe_generation +%= 1;
                saveProbeMapJson(self.allocator, self.data_dir, self.probe_json);
            } else |_| {}
        }
        _ = self.store.emitEvent("RuntimeInstallFinished", "installer", runtime_id, "", 0, null) catch return;
        self.event_cv.broadcast(io);
    }

    fn onCliTabExited(ctx: *anyopaque, block_id: []const u8, _: i32) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        if (self.stopping.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (self.stopping.load(.acquire)) return;
        _ = self.store.emitEvent("cli.closed", "cli", block_id, "", 0, null) catch {};
        self.event_cv.broadcast(io);
    }

    pub fn loadSettingsStateJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
        return config_store.load(a, dir, null);
    }
    fn loadProbeMapJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
        if (std.mem.eql(u8, dir, ":memory:")) return error.NotOnDisk;
        const io = std.Io.Threaded.global_single_threaded.io();
        const p = try std.fs.path.join(a, &.{ dir, "probe_cache.json" });
        defer a.free(p);
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(8 << 20));
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidProbeCache;
        const entries_v = parsed.value.object.get("entries") orelse return error.InvalidProbeCache;
        if (entries_v != .object) return error.InvalidProbeCache;
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        var it = entries_v.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .object) continue;
            const info_v = kv.value_ptr.object.get("info") orelse continue;
            const info_json = try std.json.Stringify.valueAlloc(a, info_v, .{});
            defer a.free(info_json);
            try rb.fieldRaw(a, &f, kv.key_ptr.*, info_json);
        }
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn saveProbeMapJson(a: Allocator, dir: []const u8, probe_map_json: []const u8) void {
        if (dir.len == 0 or std.mem.eql(u8, dir, ":memory:")) return;
        const parsed = std.json.parseFromSlice(std.json.Value, a, probe_map_json, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;

        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        rb.beginObject(a) catch return;
        rb.fieldInt(a, &f, "version", 4) catch return;
        rb.fieldKey(a, &f, "entries") catch return;
        rb.beginObject(a) catch return;
        var ef = true;
        var it = parsed.value.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .object) continue;
            const avail = if (kv.value_ptr.object.get("Available")) |v| (v == .bool and v.bool) else false;
            if (!avail) continue;
            const info_raw = std.json.Stringify.valueAlloc(a, kv.value_ptr.*, .{}) catch continue;
            defer a.free(info_raw);
            rb.fieldKey(a, &ef, kv.key_ptr.*) catch return;
            rb.appendRaw(a, "{\"info\":") catch return;
            rb.appendRaw(a, info_raw) catch return;
            rb.appendRaw(a, "}") catch return;
        }
        rb.endObject(a) catch return;
        rb.endObject(a) catch return;

        const io = std.Io.Threaded.global_single_threaded.io();
        const dst = std.fs.path.join(a, &.{ dir, "probe_cache.json" }) catch return;
        defer a.free(dst);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = rb.buf.items }) catch {};
    }

    fn persistRelay(ctx: *anyopaque, raw: []const u8) anyerror!void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        try config_store.edits.replaceSection(self, "relay", raw);
    }
    fn settingsStateWithAuthJsonAlloc(self: *Daemon) ![]u8 {
        const a = self.allocator;
        const trimmed = std.mem.trim(u8, self.settings_json, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
            return a.dupe(u8, self.settings_json);
        }
        const codex_auth = auth_probe.codexAuthJsonAlloc(a, trimmed) catch try a.dupe(u8, "null");
        defer a.free(codex_auth);
        const proxy_status = app_proxy.statusJsonAlloc(a) catch try a.dupe(u8, "null");
        defer a.free(proxy_status);
        // Go SettingsState.previews: launch previews for every registered runtime.
        var ids: [discover.runtime_specs.len][]const u8 = undefined;
        for (discover.runtime_specs, 0..) |s, i| ids[i] = s.id;
        const previews = rt_preview.previewsMapJsonAlloc(a, &ids, trimmed, self.probe_json) catch try a.dupe(u8, "{}");
        defer a.free(previews);
        const body = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
        // This read-only projection lives outside "settings". Saving unrelated
        // preferences, even from an older GUI, cannot roll back the switch.
        const control = try std.json.Stringify.valueAlloc(a, self.agenticfs, .{});
        defer a.free(control);
        return std.fmt.allocPrint(a, "{{{s}{s}\"agenticfs\":{s},\"previews\":{s},\"codex_auth\":{s},\"proxy_status\":{s}}}", .{
            body, if (body.len == 0) @as([]const u8, "") else ",", control, previews, codex_auth, proxy_status,
        });
    }

    pub fn deinit(self: *Daemon) void {
        self.stopping.store(true, .release);
        self.closeTailnet();
        cua.clearNotify(self);
        @import("../cua/driver_mcp.zig").closeAll();
        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        @import("../runtime/warm_pool.zig").shutdownAll();
        self.install_mgr.deinit();
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.pid_mu.lockUncancelable(io);
            var pit = self.active_pids.iterator();
            while (pit.next()) |kv| thread_lock.terminateChild(kv.value_ptr.*, false);
            self.pid_mu.unlock(io);
        }
        {
            // Run workers are detached threads. They still use active_pids, active_controls and the
            // store until their last step. Their children are terminated above, so they end soon.
            // Wait for them, so that "shutdown" with an active run does not free state under a worker.
            const io = std.Io.Threaded.global_single_threaded.io();
            const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 10_000;
            while (self.active_runs.load(.acquire) > 0 and std.Io.Clock.awake.now(io).toMilliseconds() < deadline) {
                io.sleep(.fromMilliseconds(20), .awake) catch break;
            }
        }
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.pid_mu.lockUncancelable(io);
            var pit = self.active_pids.iterator();
            while (pit.next()) |kv| self.allocator.free(kv.key_ptr.*);
            self.active_pids.deinit(self.allocator);
            var cit = self.cancelled_runs.keyIterator();
            while (cit.next()) |k| self.allocator.free(k.*);
            self.cancelled_runs.deinit(self.allocator);
            var ctrl_it = self.active_controls.iterator();
            while (ctrl_it.next()) |kv| {
                self.allocator.free(kv.key_ptr.*);
                kv.value_ptr.deinit(self.allocator);
            }
            self.active_controls.deinit(self.allocator);
            self.pid_mu.unlock(io);
        }
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.actor_mu.lockUncancelable(io);
            var lit = self.thread_leases.iterator();
            while (lit.next()) |kv| {
                self.allocator.free(kv.key_ptr.*);
                kv.value_ptr.deinit(self.allocator);
            }
            self.thread_leases.deinit(self.allocator);
            self.actor_mu.unlock(io);
        }
        self.subscribers.deinit(self.allocator);
        self.client_pids.deinit(self.allocator);
        self.bot_http.deinit();
        self.relay_mgr.deinit();
        self.auth_mgr.deinit();
        self.pty.deinit();
        if (self.history_reader) |*reader| reader.close();
        self.store.close();
        self.allocator.free(self.probe_json);
        if (self.extensions_settings_json) |ej| self.allocator.free(ej);
        self.allocator.free(self.settings_json);
        self.allocator.free(self.self_exe);
        self.allocator.free(self.build_id);
        self.allocator.free(self.data_dir);
        self.allocator.destroy(self);
    }

    fn registerClient(self: *Daemon, ctx: *ConnCtx) void {
        _ = self.connected_clients.fetchAdd(1, .acq_rel);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.clients_mu.lockUncancelable(io);
        defer self.clients_mu.unlock(io);
        self.connections.prepend(&ctx.node);
        if (ctx.peer_pid) |pid| {
            const gop = self.client_pids.getOrPut(self.allocator, pid) catch {
                self.anon_clients += 1;
                return;
            };
            if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
        } else {
            self.anon_clients += 1;
        }
    }

    fn closeClient(self: *Daemon, ctx: *ConnCtx) void {
        _ = self.connected_clients.fetchSub(1, .acq_rel);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.clients_mu.lockUncancelable(io);
        defer self.clients_mu.unlock(io);
        defer {
            self.connections.remove(&ctx.node);
            ctx.conn.close(self.allocator);
            self.allocator.destroy(ctx);
            if (self.connections.first == null) self.connections_empty.signal(io);
        }
        if (ctx.peer_pid) |pid| {
            if (self.client_pids.getPtr(pid)) |cnt| {
                if (cnt.* <= 1) {
                    _ = self.client_pids.remove(pid);
                } else {
                    cnt.* -= 1;
                }
                return;
            }
        }
        if (self.anon_clients > 0) self.anon_clients -= 1;
    }

    fn activeClientCount(self: *Daemon) i64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.clients_mu.lockUncancelable(io);
        defer self.clients_mu.unlock(io);
        return @intCast(self.client_pids.count() + self.anon_clients);
    }

    pub fn setExtraRouter(self: *Daemon, ctx: *anyopaque, router: ExtraRpcFn) void {
        self.extra_router_ctx = ctx;
        self.extra_router = router;
    }

    /// Installs the router for blocking RPCs. It shares `extra_router_ctx`.
    pub fn setBlockingRouter(self: *Daemon, router: ExtraRpcFn) void {
        self.blocking_router = router;
    }

    pub fn registerActivePid(self: *Daemon, run_id: []const u8, pid: std.process.Child.Id) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        if (self.active_pids.getPtr(run_id)) |slot| {
            slot.* = pid;
        } else {
            const k = self.allocator.dupe(u8, run_id) catch return;
            self.active_pids.put(self.allocator, k, pid) catch self.allocator.free(k);
        }
    }

    pub fn unregisterActivePid(self: *Daemon, run_id: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        if (self.active_pids.fetchRemove(run_id)) |kv| {
            self.allocator.free(kv.key);
        }
    }

    pub fn getActivePid(self: *Daemon, run_id: []const u8) ?std.process.Child.Id {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        return self.active_pids.get(run_id);
    }

    pub fn isRunSteerInFlight(self: *Daemon, run_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        const ctrl = self.active_controls.getPtr(run_id) orelse return false;
        if (ctrl.agy_in_flight) |cnt| {
            if (cnt.load(.acquire) > 1) return true;
        }
        if (ctrl.steer_split) |flag| {
            if (flag.load(.acquire)) return true;
        }
        if (ctrl.target == .dim and ctrl.target.dim.hasPending()) return true;
        return false;
    }

    pub fn isRunCancelled(self: *Daemon, run_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        return self.cancelled_runs.contains(run_id);
    }

    pub fn isCurrentWriterLocked(self: *const Daemon, thread_id: []const u8, run_id: []const u8, epoch: u64) bool {
        if (epoch == 0) return true; // legacy unit-test helper without lease
        const lease = self.thread_leases.get(thread_id) orelse return false;
        return lease.epoch == epoch and std.mem.eql(u8, lease.run_id, run_id);
    }

    pub fn isCurrentWriter(self: *Daemon, thread_id: []const u8, run_id: []const u8, epoch: u64) bool {
        if (epoch == 0) return true;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        return self.isCurrentWriterLocked(thread_id, run_id, epoch);
    }

    pub fn registerCodexControl(
        self: *Daemon,
        run_id: []const u8,
        thread_id: []const u8,
        epoch: u64,
        io: std.Io,
        stdin_f: *std.Io.File,
        codex_thread_id: []const u8,
    ) void {
        self.registerCodexControlWithSplit(run_id, thread_id, epoch, io, stdin_f, codex_thread_id, null);
    }

    pub fn registerCodexControlWithSplit(
        self: *Daemon,
        run_id: []const u8,
        thread_id: []const u8,
        epoch: u64,
        io: std.Io,
        stdin_f: *std.Io.File,
        codex_thread_id: []const u8,
        steer_split: ?*std.atomic.Value(bool),
    ) void {
        self.registerLiveControl(.{ .codex = stdin_f }, run_id, thread_id, epoch, io, codex_thread_id, null, steer_split);
    }

    pub fn registerAgyControl(
        self: *Daemon,
        run_id: []const u8,
        thread_id: []const u8,
        epoch: u64,
        io: std.Io,
        stdin_f: *std.Io.File,
        session_id: []const u8,
        in_flight: ?*std.atomic.Value(i32),
        steer_split: ?*std.atomic.Value(bool),
    ) void {
        self.registerLiveControl(.{ .agy = stdin_f }, run_id, thread_id, epoch, io, session_id, in_flight, steer_split);
    }

    pub fn registerClaudeControl(
        self: *Daemon,
        run_id: []const u8,
        thread_id: []const u8,
        epoch: u64,
        io: std.Io,
        stdin_f: *std.Io.File,
        in_flight: ?*std.atomic.Value(i32),
        steer_split: ?*std.atomic.Value(bool),
    ) void {
        self.registerLiveControl(.{ .claude = stdin_f }, run_id, thread_id, epoch, io, "", in_flight, steer_split);
    }

    /// Atomically consume one `result` event for a live Claude run under `pid_mu`.
    /// Returns true while a steered follow-up turn is still in flight; returns false
    /// on the final result and unregisters the control so no late steer can race into `warm_pool`.
    pub fn consumeClaudeResult(self: *Daemon, run_id: []const u8) bool {
        const g_io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(g_io);
        defer self.pid_mu.unlock(g_io);
        const ctrl = self.active_controls.getPtr(run_id) orelse return false;
        if (ctrl.agy_in_flight) |cnt| {
            const remaining = cnt.fetchSub(1, .acq_rel) - 1;
            if (remaining > 0) return true;
        }
        if (self.active_controls.fetchRemove(run_id)) |kv| {
            self.allocator.free(kv.key);
            var v = kv.value;
            v.deinit(self.allocator);
        }
        return false;
    }

    pub fn registerPiControl(
        self: *Daemon,
        run_id: []const u8,
        thread_id: []const u8,
        epoch: u64,
        io: std.Io,
        stdin_f: *std.Io.File,
        steer_split: ?*std.atomic.Value(bool),
    ) void {
        self.registerLiveControl(.{ .pi = stdin_f }, run_id, thread_id, epoch, io, "", null, steer_split);
    }

    /// DimAgent: steering goes to the turn's inbox, not to a child stdin.
    pub fn registerDimControl(self: *Daemon, run_id: []const u8, thread_id: []const u8, epoch: u64, inbox: *dim_steer.Inbox, steer_split: ?*std.atomic.Value(bool)) void {
        self.registerLiveControl(.{ .dim = inbox }, run_id, thread_id, epoch, std.Io.Threaded.global_single_threaded.io(), "", null, steer_split);
    }

    pub fn registerOpenCodeControl(self: *Daemon, run_id: []const u8, thread_id: []const u8, epoch: u64, control: *executor.OpenCodeControl) void {
        self.registerLiveControl(.{ .opencode = control }, run_id, thread_id, epoch, std.Io.Threaded.global_single_threaded.io(), "", null, null);
    }

    fn registerLiveControl(
        self: *Daemon,
        target: SteerTarget,
        run_id: []const u8,
        thread_id: []const u8,
        epoch: u64,
        io: std.Io,
        session_id: []const u8,
        agy_in_flight: ?*std.atomic.Value(i32),
        steer_split: ?*std.atomic.Value(bool),
    ) void {
        const g_io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(g_io);
        defer self.pid_mu.unlock(g_io);
        if (self.active_controls.fetchRemove(run_id)) |old| {
            self.allocator.free(old.key);
            var v = old.value;
            v.deinit(self.allocator);
        }
        const k = self.allocator.dupe(u8, run_id) catch return;
        const tid = self.allocator.dupe(u8, thread_id) catch {
            self.allocator.free(k);
            return;
        };
        const sid = if (session_id.len > 0) (self.allocator.dupe(u8, session_id) catch {
            self.allocator.free(k);
            self.allocator.free(tid);
            return;
        }) else @as([]u8, &.{});
        self.active_controls.put(self.allocator, k, .{
            .target = target,
            .thread_id = tid,
            .epoch = epoch,
            .io = io,
            .codex_thread_id = sid,
            .agy_in_flight = agy_in_flight,
            .steer_split = steer_split,
        }) catch {
            self.allocator.free(k);
            self.allocator.free(tid);
            if (sid.len > 0) self.allocator.free(sid);
        };
    }

    pub fn updateCodexTurnId(self: *Daemon, run_id: []const u8, turn_id: []const u8) void {
        if (turn_id.len == 0) return;
        const g_io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(g_io);
        defer self.pid_mu.unlock(g_io);
        if (self.active_controls.getPtr(run_id)) |ctrl| {
            if (ctrl.codex_turn_id.len > 0) self.allocator.free(ctrl.codex_turn_id);
            ctrl.codex_turn_id = self.allocator.dupe(u8, turn_id) catch &.{};
        }
    }

    pub fn unregisterCodexControl(self: *Daemon, run_id: []const u8) void {
        const g_io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(g_io);
        defer self.pid_mu.unlock(g_io);
        if (self.active_controls.fetchRemove(run_id)) |kv| {
            self.allocator.free(kv.key);
            var v = kv.value;
            v.deinit(self.allocator);
        }
    }

    pub fn canSteerRun(self: *Daemon, run_id: []const u8) bool {
        const g_io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(g_io);
        defer self.pid_mu.unlock(g_io);
        if (self.cancelled_runs.contains(run_id)) return false;
        const ctrl = self.active_controls.getPtr(run_id) orelse return false;
        return switch (ctrl.target) {
            .codex => ctrl.codex_thread_id.len > 0 and ctrl.codex_turn_id.len > 0,
            .agy => ctrl.codex_thread_id.len > 0,
            .claude, .pi, .dim, .opencode => true,
        };
    }

    /// Pin the turn before dropping either daemon lock. Teardown removes the
    /// control first, then waits for this one request before recycling the server.
    fn pinOpenCodeControl(self: *Daemon, lease: ThreadLease) !?*executor.OpenCodeControl {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        if (self.cancelled_runs.contains(lease.run_id)) return error.Conflict;
        const ctrl = self.active_controls.get(lease.run_id) orelse return error.Conflict;
        if (ctrl.target != .opencode) return null;
        if (ctrl.epoch != lease.epoch or !ctrl.target.opencode.steer_mu.tryLock()) return error.Conflict;
        return ctrl.target.opencode;
    }

    const SteerEntry = struct { id: []u8, seq: i64 };

    // The request crossed the process boundary while the actor was unlocked.
    // Only a definite rejection permits callers to retry as a normal send.
    fn finishOpenCodeSteer(current: ?*ThreadLease, lease: ThreadLease, response: anyerror!bool) !void {
        const live = current orelse return error.SteerDeliveryUnknown;
        if (live.epoch != lease.epoch or live.run_id.ptr != lease.run_id.ptr) return error.SteerDeliveryUnknown;
        live.promoting_id = "";
        const accepted = response catch return error.SteerDeliveryUnknown;
        if (!accepted) return error.Conflict;
    }

    fn deliverSteerLocked(self: *Daemon, thread_id: []const u8, lease: ThreadLease, queued_id: ?[]const u8, text: []const u8, attachments: []const rt_core.OwnedAttachment, structured: bool) !SteerEntry {
        if (!self.pty.bindings.current(thread_id, lease.binding())) return error.StaleWorkspaceBinding;
        const io = std.Io.Threaded.global_single_threaded.io();
        const prompt = try session_context.expandLocked(self.allocator, &self.store, thread_id, text, 0);
        defer if (prompt) |owned| self.allocator.free(owned);
        const control = try self.pinOpenCodeControl(lease);
        if (control) |oc| {
            defer oc.steer_mu.unlock(io);
            if (attachments.len != 0 or structured or std.mem.trim(u8, text, " \t\r\n").len == 0) return error.Conflict;
            self.thread_leases.getPtr(thread_id).?.promoting_id = queued_id orelse "";
            self.actor_mu.unlock(io);
            const response = oc.steer(self.allocator, queued_id, prompt orelse text);
            self.actor_mu.lockUncancelable(io);
            try finishOpenCodeSteer(self.thread_leases.getPtr(thread_id), lease, response);
        }

        // Streaming entries may have advanced the sequence during the HTTP request.
        const seq = self.store.nextTimelineSeq(thread_id);
        const id = try std.fmt.allocPrint(self.allocator, "{s}-{s}-{d}", .{ lease.run_id, if (queued_id != null) "psteer" else "steer", seq });
        errdefer self.allocator.free(id);
        if (control == null and !self.tryDeliverSteer(lease.run_id, id, prompt orelse text, attachments)) return error.Conflict;
        return .{ .id = id, .seq = seq };
    }

    fn isPromotingLocked(self: *Daemon, thread_id: []const u8, run_id: []const u8) bool {
        const lease = self.thread_leases.get(thread_id) orelse return false;
        return std.mem.eql(u8, lease.promoting_id, run_id);
    }

    pub fn tryDeliverCodexSteer(self: *Daemon, run_id: []const u8, steer_id: []const u8, text: []const u8, attachments: []const rt_core.OwnedAttachment) bool {
        return self.tryDeliverSteer(run_id, steer_id, text, attachments);
    }

    /// Inject over a live stdin or Dim inbox. HTTP controls use deliverSteerLocked.
    /// Returns true ONLY if the message was written to the active single writer; never spawns a second process.
    pub fn tryDeliverSteer(self: *Daemon, run_id: []const u8, steer_id: []const u8, text: []const u8, attachments: []const rt_core.OwnedAttachment) bool {
        const g_io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(g_io);
        defer self.pid_mu.unlock(g_io);
        if (self.cancelled_runs.contains(run_id)) return false;
        const ctrl = self.active_controls.getPtr(run_id) orelse return false;

        switch (ctrl.target) {
            .codex => |stdin_f| {
                if (ctrl.codex_thread_id.len == 0 or ctrl.codex_turn_id.len == 0) return false;
                const rpc_id = ctrl.next_rpc_id;
                ctrl.next_rpc_id += 1;
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(self.allocator);
                var f = true;
                rb.beginObject(self.allocator) catch return false;
                rb.fieldString(self.allocator, &f, "jsonrpc", "2.0") catch return false;
                rb.fieldInt(self.allocator, &f, "id", rpc_id) catch return false;
                rb.fieldString(self.allocator, &f, "method", "turn/steer") catch return false;
                rb.fieldKey(self.allocator, &f, "params") catch return false;
                var pf = true;
                rb.beginObject(self.allocator) catch return false;
                rb.fieldString(self.allocator, &pf, "threadId", ctrl.codex_thread_id) catch return false;
                rb.fieldString(self.allocator, &pf, "expectedTurnId", ctrl.codex_turn_id) catch return false;
                rb.fieldString(self.allocator, &pf, "clientUserMessageId", steer_id) catch return false;
                rb.fieldKey(self.allocator, &pf, "input") catch return false;
                codex_rt.CodexAdapter.appendTurnInputArray(self.allocator, &rb, text, attachments) catch return false;
                rb.endObject(self.allocator) catch return false;
                rb.endObject(self.allocator) catch return false;
                if (ctrl.steer_split) |flag| flag.store(true, .release);
                executor.writeJsonLine(ctrl.io, stdin_f, rb.bytes()) catch return false;
                return true;
            },
            // HTTP delivery needs a turn pin and runs outside the actor lock.
            .opencode => return false,
            .dim => |box| {
                const base_text = if (std.mem.trim(u8, text, " \t\r\n").len == 0 and attachments.len > 0) "Please inspect the attachments." else text;
                const full = rt_core.appendAttachmentPathsAlloc(self.allocator, base_text, attachments) catch return false;
                defer self.allocator.free(full);
                if (!box.push(full)) return false;
                if (ctrl.steer_split) |flag| flag.store(true, .release);
                return true;
            },
            .agy => |stdin_f| {
                if (ctrl.codex_thread_id.len == 0) return false;
                const base_text = if (std.mem.trim(u8, text, " \t\r\n").len == 0 and attachments.len > 0)
                    "Please inspect the attachments."
                else
                    text;
                const full_prompt = rt_core.appendAttachmentPathsAlloc(self.allocator, base_text, attachments) catch return false;
                defer self.allocator.free(full_prompt);
                const rpc_id = ctrl.next_rpc_id;
                ctrl.next_rpc_id += 1;
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(self.allocator);
                var f = true;
                rb.beginObject(self.allocator) catch return false;
                rb.fieldString(self.allocator, &f, "jsonrpc", "2.0") catch return false;
                rb.fieldInt(self.allocator, &f, "id", rpc_id) catch return false;
                rb.fieldString(self.allocator, &f, "method", "session/prompt") catch return false;
                rb.fieldKey(self.allocator, &f, "params") catch return false;
                var pf = true;
                rb.beginObject(self.allocator) catch return false;
                rb.fieldString(self.allocator, &pf, "sessionId", ctrl.codex_thread_id) catch return false;
                rb.fieldKey(self.allocator, &pf, "prompt") catch return false;
                rb.appendRaw(self.allocator, "[{\"type\":\"text\",\"text\":") catch return false;
                rb.appendQuoted(self.allocator, full_prompt) catch return false;
                rb.appendRaw(self.allocator, "}]") catch return false;
                rb.endObject(self.allocator) catch return false;
                rb.endObject(self.allocator) catch return false;
                if (ctrl.agy_in_flight) |cnt| _ = cnt.fetchAdd(1, .acq_rel);
                if (ctrl.steer_split) |flag| flag.store(true, .release);
                executor.writeJsonLine(ctrl.io, stdin_f, rb.bytes()) catch {
                    if (ctrl.agy_in_flight) |cnt| _ = cnt.fetchSub(1, .acq_rel);
                    return false;
                };
                return true;
            },
            .claude => |stdin_f| {
                const rpc_id = ctrl.next_rpc_id;
                ctrl.next_rpc_id += 1;
                const user_line = executor.buildClaudeUserMessageAlloc(self.allocator, ctrl.io, text, attachments) catch return false;
                defer self.allocator.free(user_line);
                // Serialize interrupt + user message into a single payload written in one call
                // so a write failure cannot interrupt the active turn without delivering the steer.
                const payload = std.fmt.allocPrint(
                    self.allocator,
                    "{{\"type\":\"control_request\",\"request_id\":\"steer-int-{d}\",\"request\":{{\"subtype\":\"interrupt\"}}}}\n{s}\n",
                    .{ rpc_id, user_line },
                ) catch return false;
                defer self.allocator.free(payload);
                if (ctrl.agy_in_flight) |cnt| _ = cnt.fetchAdd(1, .acq_rel);
                if (ctrl.steer_split) |flag| flag.store(true, .release);
                executor.writeRaw(ctrl.io, stdin_f, payload) catch {
                    if (ctrl.agy_in_flight) |cnt| _ = cnt.fetchSub(1, .acq_rel);
                    return false;
                };
                return true;
            },
            .pi => |stdin_f| {
                var img_inputs: std.ArrayList(pi_rt.PiImageInput) = .empty;
                defer {
                    for (img_inputs.items) |im| self.allocator.free(im.base64_data);
                    img_inputs.deinit(self.allocator);
                }
                var non_images: std.ArrayList(rt_core.OwnedAttachment) = .empty;
                defer non_images.deinit(self.allocator);
                for (attachments) |att| {
                    const mime = rt_core.imageMimeFor(att.mime_type, att.path, att.name);
                    if (mime.len > 0 and att.path.len > 0) {
                        if (executor.readBase64ImageAlloc(self.allocator, ctrl.io, att.path) catch null) |b64| {
                            img_inputs.append(self.allocator, .{ .mime_type = mime, .base64_data = b64 }) catch {
                                self.allocator.free(b64);
                            };
                            continue;
                        }
                    }
                    non_images.append(self.allocator, att) catch {};
                }
                const base_msg = if (std.mem.trim(u8, text, " \t\r\n").len == 0 and img_inputs.items.len > 0)
                    "Please inspect the attached image(s)."
                else
                    text;
                const msg_text = rt_core.appendAttachmentPathsAlloc(self.allocator, base_msg, non_images.items) catch return false;
                defer self.allocator.free(msg_text);
                const rpc_id = ctrl.next_rpc_id;
                ctrl.next_rpc_id += 1;
                var id_buf: [32]u8 = undefined;
                const req_id = std.fmt.bufPrint(&id_buf, "steer-{d}", .{rpc_id}) catch "steer";
                const cmd = pi_rt.PiAdapter.buildSteerCommandWithImagesAlloc(self.allocator, req_id, msg_text, img_inputs.items) catch return false;
                defer self.allocator.free(cmd);
                if (ctrl.steer_split) |flag| flag.store(true, .release);
                executor.writeJsonLine(ctrl.io, stdin_f, cmd) catch return false;
                return true;
            },
        }
    }

    fn sendControlInterruptLocked(self: *Daemon, run_id: []const u8) bool {
        const ctrl = self.active_controls.getPtr(run_id) orelse return false;
        switch (ctrl.target) {
            .codex => |stdin_f| if (ctrl.codex_thread_id.len > 0 and ctrl.codex_turn_id.len > 0) {
                const rpc_id = ctrl.next_rpc_id;
                ctrl.next_rpc_id += 1;
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(self.allocator);
                var f = true;
                if (rb.beginObject(self.allocator)) |_| {
                    rb.fieldString(self.allocator, &f, "jsonrpc", "2.0") catch {};
                    rb.fieldInt(self.allocator, &f, "id", rpc_id) catch {};
                    rb.fieldString(self.allocator, &f, "method", "turn/interrupt") catch {};
                    rb.fieldKey(self.allocator, &f, "params") catch {};
                    var pf = true;
                    rb.beginObject(self.allocator) catch {};
                    rb.fieldString(self.allocator, &pf, "threadId", ctrl.codex_thread_id) catch {};
                    rb.fieldString(self.allocator, &pf, "turnId", ctrl.codex_turn_id) catch {};
                    rb.endObject(self.allocator) catch {};
                    rb.endObject(self.allocator) catch {};
                    executor.writeJsonLine(ctrl.io, stdin_f, rb.bytes()) catch return false;
                    return true;
                } else |_| {}
            },
            .agy => |stdin_f| if (ctrl.codex_thread_id.len > 0) {
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(self.allocator);
                var f = true;
                if (rb.beginObject(self.allocator)) |_| {
                    rb.fieldString(self.allocator, &f, "jsonrpc", "2.0") catch {};
                    rb.fieldString(self.allocator, &f, "method", "session/cancel") catch {};
                    rb.fieldKey(self.allocator, &f, "params") catch {};
                    var pf = true;
                    rb.beginObject(self.allocator) catch {};
                    rb.fieldString(self.allocator, &pf, "sessionId", ctrl.codex_thread_id) catch {};
                    rb.endObject(self.allocator) catch {};
                    rb.endObject(self.allocator) catch {};
                    executor.writeJsonLine(ctrl.io, stdin_f, rb.bytes()) catch return false;
                    return true;
                } else |_| {}
            },
            .claude => |stdin_f| {
                const rpc_id = ctrl.next_rpc_id;
                ctrl.next_rpc_id += 1;
                var int_buf: [160]u8 = undefined;
                if (std.fmt.bufPrint(
                    &int_buf,
                    "{{\"type\":\"control_request\",\"request_id\":\"cancel-{d}\",\"request\":{{\"subtype\":\"interrupt\"}}}}",
                    .{rpc_id},
                )) |int_line| {
                    executor.writeJsonLine(ctrl.io, stdin_f, int_line) catch return false;
                    return true;
                } else |_| {}
            },
            .pi => |stdin_f| {
                executor.writeJsonLine(ctrl.io, stdin_f, "{\"type\":\"clear_queue\"}") catch {};
                executor.writeJsonLine(ctrl.io, stdin_f, "{\"type\":\"abort\"}") catch return false;
                return true;
            },
            // The Dim turn loop polls the cancel / watchdog flag and stops the session itself.
            .dim => return true,
            // The watchdog uses the turn's HTTP interrupt. User cancellation stops its process.
            .opencode => return false,
        }
        return false;
    }

    /// Gracefully ask an active runtime to stop its current turn on stdin without
    /// marking the run user-cancelled (`cancelled_runs`) or terminating the OS process.
    /// Used by `TurnStallWatchdog` so already-completed replies settle as `completed`.
    pub fn sendGracefulTurnInterrupt(self: *Daemon, run_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        return self.sendControlInterruptLocked(run_id);
    }

    pub fn cancelActiveRun(self: *Daemon, run_id: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        if (!self.cancelled_runs.contains(run_id)) {
            if (self.allocator.dupe(u8, run_id)) |k| {
                self.cancelled_runs.put(self.allocator, k, {}) catch self.allocator.free(k);
            } else |_| {}
        }
        // Gracefully signal runtime interrupt/cancel on the live stdin before terminating OS process.
        _ = self.sendControlInterruptLocked(run_id);
        if (self.active_pids.get(run_id)) |pid| {
            thread_lock.terminateChild(pid, false);
        }
    }

    // Cancellation is a live worker signal. Durable history records terminal
    // status separately. Retire the signal only after the matching writer exits.
    fn forgetCancellation(self: *Daemon, run_id: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        if (self.cancelled_runs.fetchRemove(run_id)) |kv| self.allocator.free(kv.key);
    }

    /// A Bot may temporarily execute on a human's thread with stricter permissions.
    /// Authorize nested tool calls by the current writer, never the saved thread mode.
    pub fn isBotRunLocked(self: *Daemon, thread_id: []const u8) bool {
        const lease = self.thread_leases.get(thread_id) orelse return false;
        return lease.bot_dispatch;
    }

    pub fn isBotRun(self: *Daemon, thread_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        return self.isBotRunLocked(thread_id);
    }

    pub fn hasWatchdogExternalBlocker(self: *Daemon, thread_id: []const u8, run_id: []const u8, exclude_card_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (self.store.hasPendingApprovalForThreadOrRun(thread_id, run_id, exclude_card_id)) return true;
        if (self.store.hasActiveChildTaskForThread(thread_id)) return true;
        return false;
    }

    fn releaseThreadLeaseLocked(self: *Daemon, thread_id: []const u8, run_id: []const u8, epoch: u64) bool {
        const lease = self.thread_leases.get(thread_id) orelse return false;
        if (lease.epoch != epoch or !std.mem.eql(u8, lease.run_id, run_id)) return false;
        if (self.thread_leases.fetchRemove(thread_id)) |kv| {
            self.allocator.free(kv.key);
            var v = kv.value;
            v.deinit(self.allocator);
        }
        return true;
    }

    /// Called by `runLiveTurnThread` ONLY AFTER the child process has exited & OS locks have been released.
    pub fn finishThreadLeaseAndDrain(self: *Daemon, thread_id: []const u8, run_id: []const u8, epoch: u64) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (!self.releaseThreadLeaseLocked(thread_id, run_id, epoch)) return;
        self.forgetCancellation(run_id);
        task_life.onRunEndedLocked(self, run_id);
        self.drainThreadQueueLocked(thread_id);
    }

    fn runWorkerEntry(daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
        if (daemon.turn_runner_hook) |hook| {
            hook(daemon.turn_runner_hook_ctx, daemon, spec);
        } else {
            executor.runLiveTurnThread(daemon, spec);
        }
    }

    fn freeOwnedAttachments(a: Allocator, atts: []rt_core.OwnedAttachment) void {
        for (atts) |*att| att.deinit(a);
        if (atts.len > 0) a.free(atts);
    }

    fn dupeOwnedAttachmentsAlloc(a: Allocator, atts: []const rt_core.OwnedAttachment) ![]rt_core.OwnedAttachment {
        if (atts.len == 0) return &.{};
        var out = try a.alloc(rt_core.OwnedAttachment, atts.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |*att| att.deinit(a);
            a.free(out);
        }
        for (atts, 0..) |att, i| {
            const id = try a.dupe(u8, att.id);
            errdefer a.free(id);
            const name = try a.dupe(u8, att.name);
            errdefer a.free(name);
            const path = try a.dupe(u8, att.path);
            errdefer a.free(path);
            const mime = try a.dupe(u8, att.mime_type);
            out[i] = .{
                .id = id,
                .name = name,
                .path = path,
                .mime_type = mime,
                .size_bytes = att.size_bytes,
            };
            filled = i + 1;
        }
        return out;
    }

    fn appendAskReply(a: Allocator, rb: *shared.json_raw.RawBuilder, first: *bool, reply: ?shared.protocol.QuestionReply) !void {
        const value = reply orelse return;
        const raw = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(raw);
        try rb.fieldRaw(a, first, "AskReply", raw);
    }

    fn queuedAskReply(arena: Allocator, obj: std.json.ObjectMap) ?shared.protocol.QuestionReply {
        const value = obj.get("AskReply") orelse return null;
        return std.json.parseFromValueLeaky(shared.protocol.QuestionReply, arena, value, .{ .ignore_unknown_fields = true }) catch null;
    }

    fn appendAttachmentsField(a: Allocator, rb: *shared.json_raw.RawBuilder, first: *bool, atts: []const rt_core.OwnedAttachment) !void {
        if (atts.len == 0) return;
        try rb.fieldKey(a, first, "Attachments");
        try rb.beginArray(a);
        var first_item = true;
        for (atts) |att| {
            if (!first_item) try rb.appendByte(a, ',') else first_item = false;
            var af = true;
            try rb.beginObject(a);
            if (att.id.len > 0) try rb.fieldString(a, &af, "id", att.id);
            try rb.fieldString(a, &af, "name", att.name);
            try rb.fieldString(a, &af, "path", att.path);
            if (att.mime_type.len > 0) try rb.fieldString(a, &af, "mimeType", att.mime_type);
            if (att.size_bytes > 0) try rb.fieldInt(a, &af, "sizeBytes", att.size_bytes);
            try rb.endObject(a);
        }
        try rb.endArray(a);
    }

    fn normalizeAttachmentsAlloc(self: *Daemon, raw_atts: []const shared.protocol.Attachment) ![]rt_core.OwnedAttachment {
        const a = self.allocator;
        if (raw_atts.len > 10) return error.InvalidParams;
        if (raw_atts.len == 0) return &.{};
        const io = std.Io.Threaded.global_single_threaded.io();
        const persist_dir = if (!std.mem.eql(u8, self.data_dir, ":memory:") and self.data_dir.len > 0)
            try std.fs.path.join(a, &.{ self.data_dir, "attachments" })
        else
            null;
        defer if (persist_dir) |d| a.free(d);
        if (persist_dir) |d| std.Io.Dir.cwd().createDirPath(io, d) catch {};

        var list: std.ArrayList(rt_core.OwnedAttachment) = .empty;
        errdefer {
            for (list.items) |*att| att.deinit(a);
            list.deinit(a);
        }

        for (raw_atts) |raw| {
            const orig_path = std.mem.trim(u8, raw.path, " \t\r\n");
            if (orig_path.len == 0) continue;
            const raw_name = std.mem.trim(u8, raw.name, " \t\r\n");
            const name_src = if (raw_name.len > 0) raw_name else std.fs.path.basename(orig_path);
            const raw_mime = std.mem.trim(u8, raw.mimeType, " \t\r\n");
            const mime_src = if (raw_mime.len > 0)
                raw_mime
            else blk: {
                const m1 = rt_core.inferMimeType(orig_path);
                break :blk if (m1.len > 0) m1 else rt_core.inferMimeType(name_src);
            };

            var id_buf: [26]u8 = undefined;
            const raw_id = std.mem.trim(u8, raw.id, " \t\r\n");
            const id_src: []const u8 = if (raw_id.len > 0) raw_id else blk: {
                var rnd: [13]u8 = undefined;
                io.randomSecure(&rnd) catch @memset(&rnd, 0x41);
                const hex = std.fmt.bytesToHex(rnd, .upper);
                @memcpy(&id_buf, &hex);
                break :blk &id_buf;
            };

            var size_bytes: i64 = raw.sizeBytes;
            if (size_bytes <= 0) {
                if (std.Io.Dir.cwd().statFile(io, orig_path, .{})) |st| {
                    size_bytes = @intCast(st.size);
                } else |_| {}
            }

            // Copy into `<data_dir>/attachments/<id><ext>` when durable disk storage is active and
            // the source file is outside `<data_dir>/attachments/` so pasted/user images stay valid in history.
            var final_path: []u8 = &.{};
            if (persist_dir) |pdir| {
                const already_managed = std.mem.startsWith(u8, orig_path, pdir) and
                    orig_path.len > pdir.len and
                    (orig_path[pdir.len] == '/' or orig_path[pdir.len] == '\\');
                if (!already_managed) {
                    if (std.Io.Dir.cwd().readFileAlloc(io, orig_path, a, .limited(50 << 20))) |bytes| {
                        defer a.free(bytes);
                        size_bytes = @intCast(bytes.len);
                        const ext_raw = std.fs.path.extension(if (std.fs.path.extension(orig_path).len > 0) orig_path else name_src);
                        const fname = try std.fmt.allocPrint(a, "{s}{s}", .{ id_src, ext_raw });
                        defer a.free(fname);
                        const dest = try std.fs.path.join(a, &.{ pdir, fname });
                        if (std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = bytes })) |_| {
                            final_path = dest;
                        } else |_| {
                            a.free(dest);
                        }
                    } else |_| {}
                }
            }
            if (final_path.len == 0) final_path = try a.dupe(u8, orig_path);
            errdefer a.free(final_path);

            const id_dup = try a.dupe(u8, id_src);
            errdefer a.free(id_dup);
            const name_dup = try a.dupe(u8, name_src);
            errdefer a.free(name_dup);
            const mime_dup = try a.dupe(u8, mime_src);
            errdefer a.free(mime_dup);

            try list.append(a, .{
                .id = id_dup,
                .name = name_dup,
                .path = final_path,
                .mime_type = mime_dup,
                .size_bytes = size_bytes,
            });
        }
        return list.toOwnedSlice(a);
    }

    fn parseAttachmentsFromJsonValueAlloc(a: Allocator, val_opt: ?std.json.Value) ![]rt_core.OwnedAttachment {
        const val = val_opt orelse return &.{};
        if (val != .array or val.array.items.len == 0) return &.{};
        var list: std.ArrayList(rt_core.OwnedAttachment) = .empty;
        errdefer {
            for (list.items) |*att| att.deinit(a);
            list.deinit(a);
        }
        for (val.array.items) |it| {
            if (it != .object) continue;
            const p = jsonGetStr(it.object, "path");
            if (p.len == 0) continue;
            const id = try a.dupe(u8, jsonGetStr(it.object, "id"));
            errdefer a.free(id);
            const name = try a.dupe(u8, jsonGetStr(it.object, "name"));
            errdefer a.free(name);
            const path = try a.dupe(u8, p);
            errdefer a.free(path);
            const mime = try a.dupe(u8, jsonGetStr(it.object, "mimeType"));
            errdefer a.free(mime);
            const sz: i64 = if (it.object.get("sizeBytes")) |sv| (if (sv == .integer) sv.integer else 0) else 0;
            try list.append(a, .{
                .id = id,
                .name = name,
                .path = path,
                .mime_type = mime,
                .size_bytes = sz,
            });
        }
        return list.toOwnedSlice(a);
    }

    /// Persist only. A Bot must commit the dispatch receipt and queued run together
    /// before notifying subscribers or allowing the worker to start.
    pub fn queueRunLocked(
        self: *Daemon,
        thread_id: []const u8,
        thread: std.json.ObjectMap,
        run_id: []const u8,
        text: []const u8,
        attachments: []const rt_core.OwnedAttachment,
        created_at: []const u8,
        source: struct { bot_id: []const u8 = "", ask_reply: ?shared.protocol.QuestionReply = null },
    ) !struct { raw: []u8, seq: i64 } {
        const a = self.allocator;
        const rt = jsonGetStr(thread, "Runtime");
        const runtime = if (rt.len > 0) rt else "codex";
        const model = jsonGetStr(thread, "Model");
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "ID", run_id);
        try rb.fieldString(a, &f, "ThreadID", thread_id);
        try rb.fieldString(a, &f, "Kind", "agent");
        try rb.fieldString(a, &f, "Runtime", runtime);
        if (model.len > 0) try rb.fieldString(a, &f, "Model", model);
        if (source.bot_id.len > 0) try rb.fieldString(a, &f, "BotID", source.bot_id);
        try rb.fieldString(a, &f, "Input", text);
        try appendAskReply(a, &rb, &f, source.ask_reply);
        try appendAttachmentsField(a, &rb, &f, attachments);
        try rb.fieldString(a, &f, "ProviderID", jsonGetStr(thread, "ProviderID"));
        try rb.fieldString(a, &f, "State", "queued");
        try rb.fieldString(a, &f, "WorkspaceToken", jsonGetStr(thread, "WorkspaceToken"));
        try rb.fieldInt(a, &f, "Epoch", @as(i64, 0));
        try rb.fieldString(a, &f, "CreatedAt", created_at);
        try rb.endObject(a);
        const raw = try rb.buf.toOwnedSlice(a);
        errdefer a.free(raw);
        try self.store.upsertRun(run_id, thread_id, "queued", self.store.nextRunOrdinal(thread_id), raw, raw);
        return .{ .raw = raw, .seq = try self.store.emitEvent("RunQueued", runtime, thread_id, run_id, 0, null) };
    }

    fn startRunImmediateLocked(
        self: *Daemon,
        thread_id: []const u8,
        run_id: []const u8,
        text: []const u8,
        attachments: []const rt_core.OwnedAttachment,
        created_at: []const u8,
        queued: ?std.json.ObjectMap,
        ask_reply: ?shared.protocol.QuestionReply,
    ) ![]u8 {
        const a = self.allocator;
        const t_raw = (try self.store.getThreadJsonAlloc(thread_id)) orelse return error.NotFound;
        defer a.free(t_raw);
        var t_parsed = try std.json.parseFromSlice(std.json.Value, a, t_raw, .{});
        defer t_parsed.deinit();
        if (t_parsed.value != .object) return error.InvalidState;
        const t_obj = t_parsed.value.object;
        const proj_id = jsonGetStr(t_obj, "ProjectID");
        const worktree_str = jsonGetStr(t_obj, "Worktree");
        const workspace_token = jsonGetStr(t_obj, "WorkspaceToken");
        if (!self.pty.bindings.current(thread_id, workspace_token)) return error.StaleWorkspaceBinding;
        if (queued) |q| if (!std.mem.eql(u8, jsonGetStr(q, "WorkspaceToken"), workspace_token)) return error.StaleWorkspaceBinding;
        const logical = std.mem.eql(u8, jsonGetStr(t_obj, "WorkspaceMode"), "agenticfs");
        if (logical and workspace_token.len == 0) return error.MissingWorkspaceBinding;
        const rt = jsonGetStr(t_obj, "Runtime");
        const model = jsonGetStr(t_obj, "Model");
        const effort = try effort_levels.resolve(a, self.probe_json, rt, model, jsonGetStr(t_obj, "Effort"));
        const bot_id = if (queued) |q| jsonGetStr(q, "BotID") else "";
        const saved_permission = jsonGetStr(t_obj, "PermissionMode");
        const perm = if (bot_id.len > 0 and !std.mem.eql(u8, saved_permission, "plan")) "approval-required" else saved_permission;
        const tier = jsonGetStr(t_obj, "ServiceTier");
        const prov_id = jsonGetStr(t_obj, "ProviderID");
        const cwd_opt = if (logical) null else if (worktree_str.len > 0)
            try a.dupe(u8, worktree_str)
        else
            try self.store.resolveWorkspaceDirAlloc(proj_id, thread_id);
        defer if (cwd_opt) |d| a.free(d);
        try self.pty.requireDirectory(cwd_opt orelse worktree_str);

        const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
        defer a.free(iso_now);
        const created = if (created_at.len > 0) created_at else iso_now;

        // Allocate strictly monotonic writer epoch + unique writer ID for fencing.
        self.writer_epoch_seq += 1;
        const epoch = self.writer_epoch_seq;
        var wrnd: [8]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&wrnd) catch @memset(&wrnd, 0x33);
        const writer_hex = std.fmt.bytesToHex(wrnd, .lower);

        const spawn_worker = (!std.mem.eql(u8, self.data_dir, ":memory:")) or (self.turn_runner_hook != null);

        const effective_rt = if (rt.len > 0) rt else "codex";

        // Reserve per-thread single-writer lease BEFORE persisting/spawning.
        {
            const lease_key = try a.dupe(u8, thread_id);
            errdefer a.free(lease_key);
            const lease_run = try a.dupe(u8, run_id);
            errdefer a.free(lease_run);
            const writer = try a.dupe(u8, &writer_hex);
            errdefer a.free(writer);
            const runtime = try a.dupe(u8, effective_rt);
            errdefer a.free(runtime);
            try self.thread_leases.put(a, lease_key, .{
                .run_id = lease_run,
                .writer_id = writer,
                .runtime = runtime,
                .epoch = epoch,
                .has_live_worker = spawn_worker,
                .bot_dispatch = bot_id.len > 0,
                .workspace_path = @import("../agenticfs/path.zig").leaseKey(cwd_opt orelse worktree_str),
                .workspace_binding = if (workspace_token.len == 64) workspace_token[0..64].* else @splat(0),
            });
        }
        errdefer _ = self.releaseThreadLeaseLocked(thread_id, run_id, epoch);

        // Persist Run record with State = "running" & Writer Epoch.
        var rrb: shared.json_raw.RawBuilder = .{};
        errdefer rrb.deinit(a);
        var rf = true;
        try rrb.beginObject(a);
        try rrb.fieldString(a, &rf, "ID", run_id);
        try rrb.fieldString(a, &rf, "ThreadID", thread_id);
        try rrb.fieldString(a, &rf, "Kind", "agent");
        if (workspace_token.len > 0) try rrb.fieldString(a, &rf, "WorkspaceID", jsonGetStr(t_obj, "WorkspaceID"));
        try rrb.fieldString(a, &rf, "Runtime", effective_rt);
        if (bot_id.len > 0) try rrb.fieldString(a, &rf, "BotID", bot_id);
        if (model.len > 0) try rrb.fieldString(a, &rf, "Model", model);
        try rrb.fieldString(a, &rf, "Input", text);
        try appendAskReply(a, &rrb, &rf, ask_reply);
        try appendAttachmentsField(a, &rrb, &rf, attachments);
        try rrb.fieldString(a, &rf, "ProviderID", prov_id);
        try rrb.fieldString(a, &rf, "WriterID", &writer_hex);
        try rrb.fieldString(a, &rf, "State", "running");
        try rrb.fieldInt(a, &rf, "Epoch", @as(i64, @intCast(epoch)));
        try rrb.fieldString(a, &rf, "CreatedAt", created);
        try rrb.fieldString(a, &rf, "StartedAt", iso_now);
        try rrb.endObject(a);
        const run_json = try rrb.buf.toOwnedSlice(a);
        errdefer a.free(run_json);

        if (queued != null) {
            try self.store.updateRunJson(run_id, "running", run_json);
        } else {
            const ord = self.store.nextRunOrdinal(thread_id);
            try self.store.upsertRun(run_id, thread_id, "running", ord, run_json, run_json);
        }

        // Persist immediate User ("input") timeline entry including Attachments.
        const user_seq = self.store.nextTimelineSeq(thread_id);
        var eid_buf: [64]u8 = undefined;
        const user_eid = std.fmt.bufPrint(&eid_buf, "{s}-input-{d}", .{ run_id, user_seq }) catch "input";
        var urb: shared.json_raw.RawBuilder = .{};
        defer urb.deinit(a);
        var uf = true;
        try urb.beginObject(a);
        try urb.fieldString(a, &uf, "ID", user_eid);
        try urb.fieldString(a, &uf, "ThreadID", thread_id);
        try urb.fieldString(a, &uf, "RunID", run_id);
        try urb.fieldString(a, &uf, "Runtime", effective_rt);
        try urb.fieldInt(a, &uf, "Seq", user_seq);
        try urb.fieldString(a, &uf, "Kind", "input");
        if (bot_id.len > 0) try urb.fieldString(a, &uf, "BotID", bot_id);
        try urb.fieldString(a, &uf, "Text", text);
        try appendAskReply(a, &urb, &uf, ask_reply);
        try appendAttachmentsField(a, &urb, &uf, attachments);
        try urb.fieldString(a, &uf, "Status", "completed");
        try urb.fieldString(a, &uf, "StartedAt", iso_now);
        try urb.endObject(a);
        try self.store.upsertTimelineEntry(user_eid, thread_id, run_id, user_seq, urb.bytes());

        const ev_seq = try self.store.emitEvent("RunStarted", if (rt.len > 0) rt else "codex", thread_id, run_id, @as(i64, @intCast(epoch)), user_seq);
        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        self.broadcastDelta(ev_seq, .{ .runs = true, .threads = true, .timeline = true }, thread_id, .run_upsert, run_json);

        if (spawn_worker) {
            // If this thread belongs to a multi-folder Workspace and this is the initial turn,
            // prepend a concise folder map so every runtime knows all bound subfolders immediately.
            var prompt_text: []u8 = undefined;
            if (prov_id.len == 0) {
                const pid_for_ws = jsonGetStr(t_obj, "ProjectID");
                if (pid_for_ws.len > 0) {
                    if (try self.buildWorkspacePromptPrefixAlloc(a, pid_for_ws, text)) |prefixed| {
                        prompt_text = prefixed;
                    } else {
                        prompt_text = try a.dupe(u8, text);
                    }
                } else {
                    prompt_text = try a.dupe(u8, text);
                }
            } else {
                prompt_text = try a.dupe(u8, text);
            }
            const spec = try a.create(executor.LiveTurnSpec);
            errdefer {
                a.free(prompt_text);
                a.destroy(spec);
            }
            spec.* = .{
                .thread_id = try a.dupe(u8, thread_id),
                .run_id = try a.dupe(u8, run_id),
                .writer_id = try a.dupe(u8, &writer_hex),
                .epoch = epoch,
                .runtime = try a.dupe(u8, if (rt.len > 0) rt else "codex"),
                .model = try a.dupe(u8, model),
                .effort = try a.dupe(u8, effort),
                .permission_mode = try a.dupe(u8, perm),
                .service_tier = try a.dupe(u8, tier),
                .role = try a.dupe(u8, jsonGetStr(t_obj, "Role")),
                .provider_id = try a.dupe(u8, prov_id),
                .cwd = try a.dupe(u8, cwd_opt orelse ""),
                .workspace_token = try a.dupe(u8, workspace_token),
                .prompt = prompt_text,
                .user_offset = prompt_text.len - text.len,
                .attachments = try dupeOwnedAttachmentsAlloc(a, attachments),
                .created_at = try a.dupe(u8, created),
                .started_at = try a.dupe(u8, iso_now),
                .branch = jsonGetStr(t_obj, "ForkedFrom").len > 0,
            };
            _ = self.active_runs.fetchAdd(1, .acq_rel);
            if (std.Thread.spawn(shared.worker_thread, runWorkerEntry, .{ self, spec })) |worker_thr| {
                worker_thr.detach();
            } else |_| {
                _ = self.active_runs.fetchSub(1, .acq_rel);
                spec.deinit(a);
                a.destroy(spec);
                _ = self.releaseThreadLeaseLocked(thread_id, run_id, epoch);
                // Mark failed, append a visible timeline error, and broadcast RunFinished so
                // neither the thread lease nor clients stay stuck on worker thread spawn failure.
                const spawn_err = "Failed to spawn turn worker thread";
                var frb: shared.json_raw.RawBuilder = .{};
                defer frb.deinit(a);
                const built = (struct {
                    fn build(
                        alloc: Allocator,
                        b: *shared.json_raw.RawBuilder,
                        rid: []const u8,
                        tid: []const u8,
                        rt_name: []const u8,
                        bid: []const u8,
                        mdl: []const u8,
                        inp: []const u8,
                        detail: []const u8,
                        ep: u64,
                        cr: []const u8,
                        now_ts: []const u8,
                    ) !void {
                        var ff = true;
                        try b.beginObject(alloc);
                        try b.fieldString(alloc, &ff, "ID", rid);
                        try b.fieldString(alloc, &ff, "ThreadID", tid);
                        try b.fieldString(alloc, &ff, "Kind", "agent");
                        try b.fieldString(alloc, &ff, "Runtime", rt_name);
                        if (bid.len > 0) try b.fieldString(alloc, &ff, "BotID", bid);
                        if (mdl.len > 0) try b.fieldString(alloc, &ff, "Model", mdl);
                        try b.fieldString(alloc, &ff, "Input", inp);
                        try b.fieldString(alloc, &ff, "State", "failed");
                        try b.fieldString(alloc, &ff, "Detail", detail);
                        try b.fieldInt(alloc, &ff, "Epoch", @as(i64, @intCast(ep)));
                        try b.fieldString(alloc, &ff, "CreatedAt", cr);
                        try b.fieldString(alloc, &ff, "StartedAt", now_ts);
                        try b.fieldString(alloc, &ff, "FinishedAt", now_ts);
                        try b.endObject(alloc);
                    }
                }).build(a, &frb, run_id, thread_id, effective_rt, bot_id, model, text, spawn_err, epoch, created, iso_now);
                var fb_buf: [512]u8 = undefined;
                const failed_bytes: []const u8 = if (built) |_|
                    frb.bytes()
                else |_|
                    std.fmt.bufPrint(
                        &fb_buf,
                        "{{\"ID\":{f},\"ThreadID\":{f},\"Kind\":\"agent\",\"State\":\"failed\",\"Detail\":\"Failed to spawn turn worker thread\",\"FinishedAt\":\"{s}\"}}",
                        .{ std.json.fmt(run_id, .{}), std.json.fmt(thread_id, .{}), iso_now },
                    ) catch "{\"State\":\"failed\",\"Detail\":\"Failed to spawn turn worker thread\"}";
                self.store.updateRunJson(run_id, "failed", failed_bytes) catch {};
                self.appendRunFailureTimelineLocked(thread_id, run_id, effective_rt, spawn_err, iso_now);
                const fail_seq = self.store.emitEvent("RunFinished", effective_rt, thread_id, run_id, @as(i64, @intCast(epoch)), null) catch 0;
                self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                self.broadcastDelta(fail_seq, .{ .runs = true, .threads = true, .timeline = true }, thread_id, .run_upsert, failed_bytes);
                if (a.dupe(u8, failed_bytes)) |owned_failed| {
                    a.free(run_json);
                    return owned_failed;
                } else |_| {}
            }
        }
        return run_json;
    }

    fn appendRunFailureTimelineLocked(
        self: *Daemon,
        thread_id: []const u8,
        run_id: []const u8,
        runtime: []const u8,
        detail: []const u8,
        finished_at: []const u8,
    ) void {
        if (thread_id.len == 0 or run_id.len == 0) return;
        const a = self.allocator;
        const seq = self.store.nextTimelineSeq(thread_id);
        var eid_buf: [64]u8 = undefined;
        const eid = std.fmt.bufPrint(&eid_buf, "{s}-result-{d}", .{ run_id, seq }) catch "res";
        const eff_rt = if (runtime.len > 0) runtime else "codex";
        const msg = if (detail.len > 0) detail else "Run failed";
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        const built = (struct {
            fn build(
                alloc: Allocator,
                b: *shared.json_raw.RawBuilder,
                entry_id: []const u8,
                tid: []const u8,
                rid: []const u8,
                rt_name: []const u8,
                entry_seq: i64,
                text: []const u8,
                fin_at: []const u8,
            ) !void {
                var f = true;
                try b.beginObject(alloc);
                try b.fieldString(alloc, &f, "ID", entry_id);
                try b.fieldString(alloc, &f, "ThreadID", tid);
                try b.fieldString(alloc, &f, "RunID", rid);
                try b.fieldString(alloc, &f, "Runtime", rt_name);
                try b.fieldInt(alloc, &f, "Seq", entry_seq);
                try b.fieldString(alloc, &f, "Kind", "result");
                try b.fieldString(alloc, &f, "Title", "failed");
                try b.fieldString(alloc, &f, "Text", text);
                try b.fieldString(alloc, &f, "Status", "failed");
                try b.fieldString(alloc, &f, "StartedAt", fin_at);
                try b.fieldString(alloc, &f, "FinishedAt", fin_at);
                try b.endObject(alloc);
            }
        }).build(a, &rb, eid, thread_id, run_id, eff_rt, seq, msg, finished_at);
        if (built) |_| {
            self.store.upsertTimelineEntry(eid, thread_id, run_id, seq, rb.bytes()) catch {};
        } else |_| {}
    }

    fn failQueuedRunLocked(
        self: *Daemon,
        thread_id: []const u8,
        run_id: []const u8,
        parsed: ?*std.json.Parsed(std.json.Value),
        detail: []const u8,
    ) !void {
        var ts_buf: [32]u8 = undefined;
        const finished_at = executor.formatIsoNowBuf(&ts_buf);
        const runtime = if (parsed) |p| blk: {
            if (std.mem.eql(u8, jsonGetStr(p.value.object, "Kind"), "check")) break :blk "host";
            break :blk jsonGetStr(p.value.object, "Runtime");
        } else "";
        const eff_rt = if (runtime.len > 0) runtime else "codex";
        const msg = if (detail.len > 0) detail else "Failed to start queued run";
        var fb_buf: [512]u8 = undefined;
        const raw: []const u8 = blk: {
            if (parsed) |p| {
                const ar = p.arena.allocator();
                if (p.value.object.put(ar, "State", .{ .string = "failed" })) |_| {
                    p.value.object.put(ar, "Detail", .{ .string = msg }) catch {};
                    p.value.object.put(ar, "FinishedAt", .{ .string = finished_at }) catch {};
                    if (std.json.Stringify.valueAlloc(ar, p.value, .{})) |s| break :blk s else |_| {}
                } else |_| {}
            }
            break :blk std.fmt.bufPrint(
                &fb_buf,
                "{{\"ID\":{f},\"ThreadID\":{f},\"Kind\":\"agent\",\"State\":\"failed\",\"Detail\":{f},\"FinishedAt\":\"{s}\"}}",
                .{ std.json.fmt(run_id, .{}), std.json.fmt(thread_id, .{}), std.json.fmt(msg, .{}), finished_at },
            ) catch "{\"State\":\"failed\",\"Detail\":\"Failed to start queued run\"}";
        };
        try self.store.updateRunJson(run_id, "failed", raw);
        self.appendRunFailureTimelineLocked(thread_id, run_id, eff_rt, msg, finished_at);
        const ev_seq = self.store.emitEvent("RunFinished", eff_rt, thread_id, run_id, 0, null) catch 0;
        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        self.broadcastDelta(ev_seq, .{ .runs = true, .threads = true, .timeline = true }, thread_id, .run_upsert, raw);
        task_life.onRunEndedLocked(self, run_id);
    }

    pub fn drainThreadQueueLocked(self: *Daemon, thread_id: []const u8) void {
        if (self.stopping.load(.acquire) or self.draining.load(.acquire)) return;
        _ = self.advanceThreadQueueLocked(thread_id) catch |err| {
            std.log.warn("Could not drain thread {s}: {s}", .{ thread_id, @errorName(err) });
        };
    }

    /// Check the writer and advance older work under the same lock as run.send.
    /// Only an empty, unblocked queue permits a new immediate run.
    pub fn advanceThreadQueueLocked(self: *Daemon, thread_id: []const u8) !enum { idle, busy } {
        const a = self.allocator;
        while (true) {
            if (self.stopping.load(.acquire) or self.draining.load(.acquire)) return error.DaemonRestarting;
            if (self.thread_leases.contains(thread_id)) return .busy;
            if (try self.store.getActiveRunJsonForThreadAlloc(thread_id)) |active_raw| {
                a.free(active_raw);
                return .busy;
            }
            const q = try self.store.nextQueuedRunAlloc(thread_id) orelse return .idle;
            defer q.deinit(a);
            const q_id = q.id;
            var parsed = std.json.parseFromSlice(std.json.Value, a, q.data, .{}) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.failQueuedRunLocked(thread_id, q_id, null, "InvalidQueuedRun");
                continue;
            };
            defer parsed.deinit();
            if (parsed.value != .object or !std.mem.eql(u8, jsonGetStr(parsed.value.object, "ID"), q_id) or
                !std.mem.eql(u8, jsonGetStr(parsed.value.object, "ThreadID"), thread_id))
            {
                try self.failQueuedRunLocked(thread_id, q_id, null, "InvalidQueuedRun");
                continue;
            }
            const obj = parsed.value.object;
            const q_input = jsonGetStr(obj, "Input");
            const q_created = jsonGetStr(obj, "CreatedAt");
            if (std.mem.eql(u8, jsonGetStr(obj, "Kind"), "check")) {
                if (!self.pty.bindings.current(thread_id, jsonGetStr(obj, "WorkspaceToken"))) {
                    try self.failQueuedRunLocked(thread_id, q_id, &parsed, "StaleWorkspaceBinding");
                    continue;
                }
                task_life.startQueuedCheckLocked(self, thread_id, q_id, q_input, q_created) catch |err| {
                    const detail = try std.fmt.allocPrint(parsed.arena.allocator(), "Could not start the verification command: {s}", .{@errorName(err)});
                    try self.failQueuedRunLocked(thread_id, q_id, &parsed, detail);
                    continue;
                };
                return .busy;
            }
            const bot_id = jsonGetStr(obj, "BotID");
            if (bot_id.len > 0 and !try bot_dispatch.validLocked(self, bot_id, thread_id, q_id)) {
                try bot_dispatch.failLocked(self, thread_id, q_id, &parsed, "BotDispatchConflict");
                continue;
            }
            const q_atts = try parseAttachmentsFromJsonValueAlloc(a, obj.get("Attachments"));
            defer freeOwnedAttachments(a, q_atts);
            const started_json = self.startRunImmediateLocked(thread_id, q_id, q_input, q_atts, q_created, obj, queuedAskReply(parsed.arena.allocator(), obj)) catch |err| {
                if (bot_id.len > 0) {
                    try bot_dispatch.failLocked(self, thread_id, q_id, &parsed, @errorName(err));
                } else {
                    try self.failQueuedRunLocked(thread_id, q_id, &parsed, @errorName(err));
                }
                continue;
            };
            a.free(started_json);
            // A thread spawn failure drops its lease synchronously. Finish the
            // receipt/task and advance without waiting for a worker that never ran.
            if (!self.thread_leases.contains(thread_id)) {
                if (bot_id.len > 0) {
                    try bot_dispatch.failLocked(self, thread_id, q_id, &parsed, "WorkerSpawnFailed");
                } else {
                    task_life.onRunEndedLocked(self, q_id);
                }
                continue;
            }
            task_life.onRunStartedLocked(self, q_id);
            return .busy;
        }
    }

    /// Update a thread's bound `ProviderID` & `LastActiveAt` while `actor_mu` is held.
    /// Records the session under `RuntimeSessions[run_runtime]` and only updates the
    /// thread's active `ProviderID` if the user has not switched the thread to another agent.
    pub fn updateThreadProviderIdLocked(self: *Daemon, thread_id: []const u8, run_runtime: []const u8, provider_id: []const u8, last_active: []const u8) void {
        self.updateThreadSessionProgressLocked(thread_id, run_runtime, provider_id, last_active, 0, 0, 0, true);
    }

    /// Update a thread's bound session ID, synced timeline watermark (`RuntimeSessionSeqs`),
    /// last reported context occupancy (`RuntimeSessionTokens`), and `ContextWindow` while
    /// `actor_mu` is held. Pass `advance_handoff = false` for pure control commands so a
    /// pending cross-agent handoff is preserved for the next real user message.
    pub fn updateThreadSessionProgressLocked(
        self: *Daemon,
        thread_id: []const u8,
        run_runtime: []const u8,
        provider_id: []const u8,
        last_active: []const u8,
        synced_seq: i64,
        context_tokens: i64,
        context_window: i64,
        advance_handoff: bool,
    ) void {
        const a = self.allocator;
        const raw = (self.store.getThreadJsonAlloc(thread_id) catch return) orelse return;
        defer a.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const arena = parsed.arena.allocator();
        const pid_dup = arena.dupe(u8, provider_id) catch return;
        const cur_rt = jsonGetStr(parsed.value.object, "Runtime");
        const target_rt = if (run_runtime.len > 0) run_runtime else cur_rt;
        const matches_active = target_rt.len == 0 or cur_rt.len == 0 or std.ascii.eqlIgnoreCase(cur_rt, target_rt);
        if (matches_active) {
            if (provider_id.len > 0) {
                parsed.value.object.put(arena, "ProviderID", .{ .string = pid_dup }) catch return;
                // A new native session replaces an evicted one (Go clears these after the run).
                _ = parsed.value.object.orderedRemove("NativeEvicted");
                _ = parsed.value.object.orderedRemove("HandoffSummary");
            }
            if (advance_handoff) {
                _ = parsed.value.object.orderedRemove("PendingHandoffFrom");
            }
            if (context_window > 0) {
                parsed.value.object.put(arena, "ContextWindow", .{ .integer = context_window }) catch {};
                if (synced_seq > 0) {
                    parsed.value.object.put(arena, "ContextWindowSeq", .{ .integer = synced_seq }) catch {};
                }
            }
        }
        if (target_rt.len > 0) {
            const rt_dup = arena.dupe(u8, target_rt) catch return;
            if (provider_id.len > 0) {
                var rs: std.json.ObjectMap = if (parsed.value.object.get("RuntimeSessions")) |v| (if (v == .object) v.object else .empty) else .empty;
                rs.put(arena, rt_dup, .{ .string = pid_dup }) catch {};
                parsed.value.object.put(arena, "RuntimeSessions", .{ .object = rs }) catch {};
            }
            if (advance_handoff and synced_seq > 0) {
                var seqs: std.json.ObjectMap = if (parsed.value.object.get("RuntimeSessionSeqs")) |v| (if (v == .object) v.object else .empty) else .empty;
                seqs.put(arena, rt_dup, .{ .integer = synced_seq }) catch {};
                parsed.value.object.put(arena, "RuntimeSessionSeqs", .{ .object = seqs }) catch {};
            }
            if (context_tokens > 0) {
                var toks: std.json.ObjectMap = if (parsed.value.object.get("RuntimeSessionTokens")) |v| (if (v == .object) v.object else .empty) else .empty;
                toks.put(arena, rt_dup, .{ .integer = context_tokens }) catch {};
                parsed.value.object.put(arena, "RuntimeSessionTokens", .{ .object = toks }) catch {};
            }
        }
        if (last_active.len > 0) {
            parsed.value.object.put(arena, "LastActiveAt", .{ .string = arena.dupe(u8, last_active) catch return }) catch return;
        }
        const updated = std.json.Stringify.valueAlloc(a, parsed.value, .{}) catch return;
        defer a.free(updated);
        self.store.updateThreadJson(thread_id, updated) catch {};
    }

    const jsonGetStr = @import("shared").fields.string;

    fn permissionRank(mode: []const u8) u8 {
        if (std.mem.eql(u8, mode, "full-access")) return 3;
        if (std.mem.eql(u8, mode, "auto")) return 2;
        if (std.mem.eql(u8, mode, "auto-accept-edits")) return 1;
        return 0;
    }

    fn normalizePermissionForRuntime(runtime: []const u8, mode: []const u8) []const u8 {
        const supervised = "approval-required";
        if (mode.len == 0) return supervised;
        // Codex and Pi treat auto as full access and have no edit-only
        // approval branch. Dim's workspace-write preset is not edit-only.
        const binary = std.mem.eql(u8, runtime, "codex") or std.mem.eql(u8, runtime, "pi");
        if (binary and std.mem.eql(u8, mode, "auto")) return supervised;
        if ((binary or std.mem.eql(u8, runtime, "dim")) and std.mem.eql(u8, mode, "auto-accept-edits")) return supervised;
        return mode;
    }

    /// Reads the target runtime's configured default permission mode from settings.
    /// Unset/empty config matches `thread.create` and Settings UI ("full-access").
    fn configuredPermissionMode(a: Allocator, settings_json: []const u8, runtime: []const u8) []const u8 {
        if (settings_json.len < 2) return "full-access";
        var parsed = std.json.parseFromSlice(std.json.Value, a, settings_json, .{}) catch return "approval-required";
        defer parsed.deinit();
        const cfg = rt_preview.configFromSettings(parsed.value, runtime);
        const mode = rt_preview.parseMode(cfg.mode) orelse return "approval-required";
        return if (mode.len == 0) "full-access" else mode;
    }

    /// Resolves `PermissionMode` on `thread.config` / `thread.mode`:
    /// - Same runtime with omitted `PermissionMode` keeps the thread's mode unchanged.
    /// - Explicit `PermissionMode` is validated and normalized for the target runtime.
    /// - Switching runtimes without an explicit `PermissionMode` keeps the session's
    ///   mode synchronized within the target runtime's configured settings ceiling
    ///   (least privilege, never escalating) and capability set.
    fn permissionChange(
        a: Allocator,
        settings_json: []const u8,
        runtime: []const u8,
        switching: bool,
        current: []const u8,
        requested: ?[]const u8,
    ) !?[]const u8 {
        if (!switching and requested == null) return null;
        const supervised = "approval-required";
        if (requested) |raw| {
            const mode = rt_preview.parseMode(raw) orelse return error.InvalidPermissionMode;
            if (mode.len == 0) return supervised;
            if (!switching) return mode;
            return normalizePermissionForRuntime(runtime, mode);
        }
        const target_default = configuredPermissionMode(a, settings_json, runtime);
        const cur_trimmed = std.mem.trim(u8, current, " \t\r\n");
        const base = if (cur_trimmed.len == 0)
            target_default
        else blk: {
            const cur_mode = rt_preview.parseMode(cur_trimmed) orelse return supervised;
            if (cur_mode.len == 0) break :blk target_default;
            break :blk if (permissionRank(cur_mode) <= permissionRank(target_default)) cur_mode else target_default;
        };
        return normalizePermissionForRuntime(runtime, base);
    }

    const normalizeEffortLevel = config_store.runtimes.normalizeEffortLevel;
    const normalizeServiceTier = config_store.runtimes.normalizeServiceTier;
    const normalizeWorkspaceMode = config_store.runtimes.normalizeWorkspaceMode;

    /// CAS-guarded title persistence matching Go `store.Command.SetThreadTitle` (`commands.go:443-463`).
    fn setThreadTitleCasLocked(self: *Daemon, thread_id: []const u8, raw_title: []const u8, expected_title: []const u8) ![]u8 {
        const a = self.allocator;
        const clean = std.mem.trim(u8, raw_title, " \t\r\n");
        if (clean.len == 0 or clean.len > 240) return error.InvalidParams;

        const raw = (try self.store.getThreadJsonAlloc(thread_id)) orelse return error.NotFound;
        errdefer a.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidState;

        const cur_title = jsonGetStr(parsed.value.object, "Title");
        if (expected_title.len > 0 and !std.mem.eql(u8, cur_title, expected_title)) {
            return raw;
        }
        if (std.mem.eql(u8, cur_title, clean)) {
            return raw;
        }
        a.free(raw);

        const arena = parsed.arena.allocator();
        try parsed.value.object.put(arena, "Title", .{ .string = try arena.dupe(u8, clean) });
        const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
        errdefer a.free(updated);
        try self.store.updateThreadJson(thread_id, updated);
        const seq = try self.store.emitEvent("ThreadConfigChanged", "host", thread_id, "", 0, null);
        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        self.broadcastDelta(seq, .{ .threads = true }, thread_id, .thread_upsert, updated);
        return updated;
    }

    /// Lock-free AI title generation matching Go `App.generateThreadTitle` (`backend/internal/app/title.go:263-349`).
    fn handleGenerateTitle(self: *Daemon, params_json: []const u8) !RpcResult {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const P = struct {
            ThreadID: []const u8 = "",
            Prompt: []const u8 = "",
            ExpectedTitle: []const u8 = "",
            Force: bool = false,
        };
        const p = try shared.protocol.parse(P, a, params_json);
        defer p.deinit();
        const tid = std.mem.trim(u8, p.value.ThreadID, " \t\r\n");
        if (tid.len == 0) return error.InvalidParams;

        // Phase 1: Snapshot thread/settings/probe/timeline under actor_mu, then UNLOCK before spawning external CLI!
        var orig_thread_json: []u8 = &.{};
        var worktree_copy: []u8 = &.{};
        var probe_copy: []u8 = &.{};
        var prompt_source: []u8 = &.{};
        var target: title_gen.TitleTarget = .{ .runtime = &.{}, .model = &.{} };
        defer {
            if (worktree_copy.len > 0) a.free(worktree_copy);
            if (probe_copy.len > 0) a.free(probe_copy);
            if (prompt_source.len > 0) a.free(prompt_source);
            target.deinit(a);
        }

        {
            self.actor_mu.lockUncancelable(io);
            defer self.actor_mu.unlock(io);

            orig_thread_json = (try self.store.getThreadJsonAlloc(tid)) orelse return error.NotFound;
            errdefer a.free(orig_thread_json);

            const tg_cfg = title_gen.parseTitleGeneratorConfig(a, self.settings_json);
            defer tg_cfg.deinit(a);
            if (!p.value.Force and !tg_cfg.isEnabled()) {
                return .{ .codec = .json, .body = orig_thread_json };
            }

            var t_parsed = try std.json.parseFromSlice(std.json.Value, a, orig_thread_json, .{});
            defer t_parsed.deinit();
            if (t_parsed.value != .object) return error.InvalidState;
            const t_obj = t_parsed.value.object;
            const t_rt = jsonGetStr(t_obj, "Runtime");
            const t_model = jsonGetStr(t_obj, "Model");
            const t_title = jsonGetStr(t_obj, "Title");
            const t_wt = jsonGetStr(t_obj, "Worktree");

            const trimmed_prompt = std.mem.trim(u8, p.value.Prompt, " \t\r\n");
            if (trimmed_prompt.len > 0) {
                prompt_source = try a.dupe(u8, trimmed_prompt);
            } else {
                const from_tl = try self.store.queryFirstUserInputsAlloc(tid, 2);
                if (from_tl.len > 0) {
                    prompt_source = from_tl;
                } else {
                    a.free(from_tl);
                    const tt = std.mem.trim(u8, t_title, " \t\r\n");
                    if (tt.len > 0) prompt_source = try a.dupe(u8, tt);
                }
            }
            if (prompt_source.len == 0) {
                return .{ .codec = .json, .body = orig_thread_json };
            }

            target = try title_gen.resolveTitleTargetAlloc(a, self.settings_json, self.probe_json, t_rt, t_model);
            if (target.runtime.len == 0) {
                return .{ .codec = .json, .body = orig_thread_json };
            }
            if (t_wt.len > 0) worktree_copy = try a.dupe(u8, t_wt);
            probe_copy = try a.dupe(u8, self.probe_json);
        }

        // Phase 2: Lock-free read-only `Role: "title"` inference
        const built_prompt = try title_gen.buildTitlePromptAlloc(a, prompt_source);
        defer a.free(built_prompt);

        const raw_output = if (self.title_gen_hook) |hook|
            hook(self.title_gen_hook_ctx, a, target.runtime, target.model, built_prompt) catch {
                return .{ .codec = .json, .body = orig_thread_json };
            }
        else if (!std.mem.eql(u8, self.data_dir, ":memory:"))
            title_gen.runEphemeralTitleTurnAlloc(a, probe_copy, target.runtime, target.model, worktree_copy, built_prompt, self.data_dir) catch {
                return .{ .codec = .json, .body = orig_thread_json };
            }
        else
            return .{ .codec = .json, .body = orig_thread_json };
        defer a.free(raw_output);

        const generated = try title_gen.sanitizeGeneratedTitleAlloc(a, raw_output);
        defer a.free(generated);
        if (generated.len == 0) {
            return .{ .codec = .json, .body = orig_thread_json };
        }

        // Phase 3: Re-lock actor_mu and apply CAS-guarded SetThreadTitle
        a.free(orig_thread_json);
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        const updated = try self.setThreadTitleCasLocked(tid, generated, p.value.ExpectedTitle);
        return .{ .codec = .json, .body = updated };
    }

    fn probeRuntimes(self: *Daemon, only: []const u8, cached_only: bool, force: bool) ![]u8 {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        if (only.len > 0 and discover.findSpec(only) == null) return error.InvalidParams;

        // CachedOnly reads return immediately from RAM without queuing behind a slow live probe.
        if (cached_only) {
            self.actor_mu.lockUncancelable(io);
            defer self.actor_mu.unlock(io);
            const fresh = if (self.last_full_probe_ms) |last| std.Io.Clock.awake.now(io).toMilliseconds() - last < 90_000 else false;
            // A targeted cache read precedes the GUI's explicit live refresh.
            // Even a missing entry must not start a second network probe.
            if (fresh or only.len > 0) {
                return a.dupe(u8, self.probe_json);
            }
        }

        // Take the snapshot after queuing behind other probes so two per-agent
        // refreshes always merge against the most recently published catalog.
        self.probe_mu.lockUncancelable(io);
        defer self.probe_mu.unlock(io);
        // An earlier probe may have held the queue until shutdown was requested.
        if (self.stopping.load(.acquire)) return error.Canceled;
        if (force) version_check.invalidateVersionCache(only);
        while (true) {
            var prev: []u8 = undefined;
            var settings: []u8 = undefined;
            var gen: u64 = 0;
            const full = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                const fresh = if (self.last_full_probe_ms) |last| std.Io.Clock.awake.now(io).toMilliseconds() - last < 90_000 else false;
                if (cached_only and fresh) {
                    return a.dupe(u8, self.probe_json);
                }
                if (self.stopping.load(.acquire)) return error.Canceled;
                prev = try a.dupe(u8, self.probe_json);
                errdefer a.free(prev);
                settings = try a.dupe(u8, self.settings_json);
                gen = self.probe_generation;
                // Keep per-runtime probes targeted so post-install and post-login
                // refreshes do not re-probe all 6 runtimes when the full cache aged out.
                break :blk only.len == 0;
            };
            defer a.free(prev);
            defer a.free(settings);
            const probe_timeout_ms: i64 = if (force) 20_000 else 8_000;
            const result = try discover.probeAllCancelable(a, self.data_dir, prev, settings, if (full) "" else only, probe_timeout_ms, &self.stopping);
            errdefer a.free(result);

            self.actor_mu.lockUncancelable(io);
            defer self.actor_mu.unlock(io);
            if (self.stopping.load(.acquire)) return error.Canceled;
            if (!std.mem.eql(u8, self.settings_json, settings) or self.probe_generation != gen) {
                a.free(result);
                continue;
            }
            const reply = try a.dupe(u8, result);
            if (full) self.last_full_probe_ms = std.Io.Clock.awake.now(io).toMilliseconds();
            a.free(self.probe_json);
            self.probe_json = result;
            saveProbeMapJson(a, self.data_dir, self.probe_json);
            return reply;
        }
    }

    /// Wait for the next maintenance interval without waking idle workers to
    /// poll a flag. Each owner signals its own event before joining the thread.
    pub fn waitBackgroundInterval(self: *const Daemon, stop_event: *std.Io.Event, ms: i64) bool {
        if (self.stopping.load(.acquire)) return false;
        const io = std.Io.Threaded.global_single_threaded.io();
        stop_event.waitTimeout(io, .{
            .duration = .{ .raw = .fromMilliseconds(@max(0, ms)), .clock = .awake },
        }) catch |err| {
            return err == error.Timeout and !stop_event.isSet() and !self.stopping.load(.acquire);
        };
        return false;
    }

    /// Silently refreshes runtime & custom-provider quotas in daemon RAM without
    /// holding `actor_mu` across network/CLI I/O, then broadcasts `QuotaUpdated`
    /// so connected GUI windows sync cached quotas without auto-fetching on click.
    pub fn refreshBackgroundQuotas(self: *Daemon) void {
        if (self.stopping.load(.acquire) or std.mem.eql(u8, self.data_dir, ":memory:")) return;
        const a = self.allocator;
        if (self.probeRuntimes("", false, false)) |probe_res| {
            a.free(probe_res);
        } else |_| {}
        if (self.stopping.load(.acquire)) return;
        if (self.snapshotSettingsJsonAlloc()) |settings_snap| {
            defer a.free(settings_snap);
            if (providers_mod.fetchProviderQuotasJsonAllocMode(a, self.data_dir, settings_snap, true, false, &self.stopping)) |q_res| {
                a.free(q_res);
            } else |_| {}
        } else |_| {}
        if (self.stopping.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        if (self.stopping.load(.acquire)) return;
        _ = self.store.emitEvent("QuotaUpdated", "quota", "", "", 0, null) catch 0;
        self.event_cv.broadcast(io);
    }

    fn normalizeOsPathAlloc(a: Allocator, raw: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidParams;
        const out = try a.dupe(u8, trimmed);
        if (builtin.os.tag == .windows) {
            for (out) |*ch| if (ch.* == '/') {
                ch.* = '\\';
            };
        }
        var end = out.len;
        while (end > 1 and (out[end - 1] == '\\' or out[end - 1] == '/')) {
            if (builtin.os.tag == .windows and end == 3 and out[1] == ':') break;
            end -= 1;
        }
        if (end < out.len) {
            const shrunk = try a.dupe(u8, out[0..end]);
            a.free(out);
            return shrunk;
        }
        return out;
    }

    fn buildWorkspacePromptPrefixAlloc(self: *Daemon, a: std.mem.Allocator, project_id: []const u8, user_prompt: []const u8) !?[]u8 {
        const raw = (try self.store.getProjectJsonAlloc(project_id)) orelse return null;
        defer a.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;
        if (!std.mem.eql(u8, jsonGetStr(obj, "Kind"), "workspace")) return null;
        const folders_val = obj.get("Folders") orelse return null;
        if (folders_val != .array or folders_val.array.items.len == 0) return null;
        const ws_name = jsonGetStr(obj, "Name");
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(a);
        try buf.appendSlice(a, "[Workspace: ");
        try buf.appendSlice(a, if (ws_name.len > 0) ws_name else project_id);
        try buf.appendSlice(a, "]\nThis workspace links multiple project folders under your current working directory:\n");
        for (folders_val.array.items) |item| {
            if (item != .object) continue;
            const alias = jsonGetStr(item.object, "Alias");
            const path = jsonGetStr(item.object, "Path");
            if (alias.len == 0 or path.len == 0) continue;
            try buf.appendSlice(a, "- ./");
            try buf.appendSlice(a, alias);
            try buf.appendSlice(a, " -> ");
            try buf.appendSlice(a, path);
            try buf.append(a, '\n');
        }
        try buf.appendSlice(a, "\nUser request:\n");
        try buf.appendSlice(a, user_prompt);
        return try buf.toOwnedSlice(a);
    }

    fn importProjectLocked(self: *Daemon, path_raw: []const u8, name_in: []const u8, verify_exists: bool) ![]u8 {
        const a = self.allocator;
        const path_in = try normalizeOsPathAlloc(a, path_raw);
        defer a.free(path_in);
        const io = std.Io.Threaded.global_single_threaded.io();
        if (verify_exists and std.fs.path.isAbsolute(path_in)) {
            var check_dir = std.Io.Dir.openDirAbsolute(io, path_in, .{}) catch return error.DirectoryNotFound;
            check_dir.close(io);
        }
        const branch = workspace.gitBranch(a, path_in) catch try a.dupe(u8, "");
        defer a.free(branch);
        const head = workspace.gitHead(a, path_in) catch try a.dupe(u8, "");
        defer a.free(head);
        const root = workspace.gitRoot(a, path_in) catch try a.dupe(u8, "");
        defer a.free(root);

        if (try self.store.findProjectByPathAlloc(path_in)) |existing_raw| {
            defer a.free(existing_raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, existing_raw, .{});
            defer parsed.deinit();
            if (parsed.value == .object) {
                const arena = parsed.arena.allocator();
                const pid = jsonGetStr(parsed.value.object, "ID");
                try parsed.value.object.put(arena, "GitRoot", .{ .string = try arena.dupe(u8, root) });
                try parsed.value.object.put(arena, "Branch", .{ .string = try arena.dupe(u8, branch) });
                try parsed.value.object.put(arena, "BaseCommit", .{ .string = try arena.dupe(u8, head) });
                const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
                try self.store.upsertProject(pid, path_in, updated);
                _ = try self.store.emitEvent("ProjectImported", "core", "", "", 0, null);
                self.event_cv.broadcast(io);
                return updated;
            }
        }

        const id_dig = workspace.sha256Hex(path_in);
        const id = id_dig[0..16];
        const name = if (name_in.len > 0) name_in else std.fs.path.basename(path_in);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "ID", id);
        try rb.fieldString(a, &f, "Name", name);
        try rb.fieldString(a, &f, "Path", path_in);
        try rb.fieldString(a, &f, "GitRoot", root);
        try rb.fieldString(a, &f, "Branch", branch);
        try rb.fieldString(a, &f, "BaseCommit", head);
        try rb.endObject(a);
        const proj_json = try rb.buf.toOwnedSlice(a);
        try self.store.upsertProject(id, path_in, proj_json);
        _ = try self.store.emitEvent("ProjectImported", "core", "", "", 0, null);
        self.event_cv.broadcast(io);
        return proj_json;
    }

    /// Broadcast a coalesced `PUSH_DELTA` frame directly to all persistent v2 subscribers!
    pub fn broadcastDelta(self: *Daemon, cutoff_seq: i64, mask: shared.frame.DomainMask, thread_id: []const u8, patch_kind: shared.frame.PatchKind, raw_patch: []const u8) void {
        if (self.subscribers.items.len == 0) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        var enc: shared.frame.PushDeltaEncoder = .{};
        defer enc.deinit(self.allocator);
        enc.begin(self.allocator, cutoff_seq, mask, thread_id) catch return;
        enc.addPatch(self.allocator, patch_kind, raw_patch) catch return;
        const payload = enc.finish();

        for (self.subscribers.items) |sub| {
            if (sub.thread_id.len > 0 and thread_id.len > 0 and !std.mem.eql(u8, sub.thread_id, thread_id)) continue;
            sub.write_mu.lockUncancelable(io);
            defer sub.write_mu.unlock(io);
            sub.conn.writeV2Frame(self.allocator, .{
                .kind = .push_delta,
                .codec = .raw_segments,
                .stream_id = 0,
                .body_len = @intCast(payload.len),
            }, payload) catch {};
        }
    }

    fn shouldPersistCommandReceipt(method: []const u8) bool {
        // Bot responses include scoped history. Rebuild them on replay; the durable
        // client message key handles idempotency without retaining a second copy.
        if (std.mem.startsWith(u8, method, "bot.")) return false;
        const no_receipt = [_][]const u8{
            "ping",
            "snapshot",
            "events",
            "history",
            "settings.get",
            "project.settings.get",
            "storage.stats",
            "usage.stats",
            "board.list",
            "dag.studio.get",
            "dag.run.list",
            "updater.status",
            "browser.status",
            "browser.state",
            "browser.visible",
            "browser.bookmarks",
            "browser.history",
            "browser.downloads",
            "runtime.auth.status",
            "runtime.install.status",
            "computer.install.status",
            "providers.presets",
            "providers.oauth.status",
            "providers.fetch_models",
            "providers.detect_magpie",
            "extensions.skill.read",
            "extensions.pi_market.search",
            "tool.session_messages",
            "shutdown",
            "daemon.prepare_restart",
        };
        for (no_receipt) |m| if (std.mem.eql(u8, method, m)) return false;
        return true;
    }

    /// Work that keeps the daemon busy: runs, DAG runs, terminals, auth jobs, cua installs.
    fn activeJobCount(self: *Daemon) i64 {
        var n: i64 = self.active_runs.load(.acquire) + self.active_dag_runs.load(.acquire);
        n += self.active_bot_jobs.load(.acquire);
        n += @intCast(self.pty.activeCount());
        n += @intCast(self.auth_mgr.runningJobCount());
        n += @intCast(self.install_mgr.runningJobCount());
        if (cua.installRunning()) n += 1;
        return n;
    }

    /// True when no agent runs, DAG runs, auth jobs, runtime installs, or CUA installs are running.
    /// Open interactive terminals do not block idle background storage compaction.
    pub fn isMaintenanceIdle(self: *Daemon) bool {
        if (self.stopping.load(.acquire) or self.draining.load(.acquire)) return false;
        if (self.active_runs.load(.acquire) != 0) return false;
        if (self.active_dag_runs.load(.acquire) != 0) return false;
        if (self.active_bot_jobs.load(.acquire) != 0) return false;
        if (self.auth_mgr.runningJobCount() != 0) return false;
        if (self.install_mgr.runningJobCount() != 0) return false;
        if (cua.installRunning()) return false;
        return true;
    }

    /// RPCs that start long-lived work. A draining daemon refuses them.
    fn admitsWork(method: []const u8) bool {
        const work = [_][]const u8{
            "run.send",              "run.steer",           "run.promote",
            "run.check",             "tool.subagent_start", "tool.subagent_followup",
            "tool.ask_user",         "dag.run.start",       "dag.run.resolve",
            "dag.run.resume",        "cli.spawn",           "cli.reopen",
            "cli.relaunch",          "cli.pty.attach",      "terminal.attach",
            "runtime.install",       "runtime.auth.login",  "runtime.auth.logout",
            "providers.oauth.start", "updater.download",    "computer.install",
            "computer.update",       "bot.send",            "bot.dispatch",
            "bot.models.test",       "bot.routine",
        };
        for (work) |m| if (std.mem.eql(u8, method, m)) return true;
        return false;
    }

    pub fn snapshotSettingsJsonAlloc(self: *Daemon) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        return self.allocator.dupe(u8, self.settings_json);
    }

    pub fn resolveRuntimeExeForAuthAlloc(self: *Daemon, runtime_id: []const u8) ![]u8 {
        const settings = try self.snapshotSettingsJsonAlloc();
        defer self.allocator.free(settings);
        return self.resolveRuntimeExeWithSettingsAlloc(runtime_id, settings);
    }

    fn resolveRuntimeExeWithSettingsAlloc(self: *Daemon, runtime_id: []const u8, settings_snap: []const u8) ![]u8 {
        const a = self.allocator;
        // 1. Respect configured executable override in settings.runtimes.<id>.executable
        if (std.json.parseFromSlice(std.json.Value, a, settings_snap, .{})) |sp| {
            defer sp.deinit();
            if (sp.value == .object) {
                const s = sp.value.object.get("settings") orelse sp.value;
                if (s == .object) {
                    if (s.object.get("runtimes")) |rts| if (rts == .object) {
                        if (rts.object.get(runtime_id)) |rt| if (rt == .object) {
                            if (rt.object.get("executable")) |ev| if (ev == .string) {
                                const trimmed = std.mem.trim(u8, ev.string, " \t\r\n");
                                if (trimmed.len > 0) return a.dupe(u8, trimmed);
                            };
                        };
                    };
                }
            }
        } else |_| {}

        // 2. Reuse verified CLI Path from cached probe map
        const probe_snap = blk: {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.actor_mu.lockUncancelable(io);
            defer self.actor_mu.unlock(io);
            break :blk try a.dupe(u8, self.probe_json);
        };
        defer a.free(probe_snap);
        if (std.json.parseFromSlice(std.json.Value, a, probe_snap, .{})) |pp| {
            defer pp.deinit();
            if (pp.value == .object) {
                if (pp.value.object.get(runtime_id)) |rt| if (rt == .object) {
                    if (rt.object.get("Path")) |pv| if (pv == .string) {
                        const trimmed = std.mem.trim(u8, pv.string, " \t\r\n");
                        if (trimmed.len > 0) return a.dupe(u8, trimmed);
                    };
                };
            }
        } else |_| {}

        // 3. Fresh PATH / known-folder lookup
        const spec = discover.findSpec(runtime_id) orelse return error.InvalidParams;
        if (try discover.findRuntimeExecutableAlloc(a, self.data_dir, spec)) |found| return found;
        return error.RuntimeNotFound;
    }

    fn markerResponse(a: Allocator, thread_id: []const u8, markers: []u8) !RpcResult {
        defer a.free(markers);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "ThreadID", thread_id);
        try rb.fieldRaw(a, &f, "Markers", markers);
        try rb.endObject(a);
        return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
    }

    fn nativeParent(self: *Daemon, a: Allocator, io: std.Io, run_id: []const u8) !Store.NativeParent {
        // First turns may not have persisted a ProviderID yet. Never hold
        // the control lock across a SQLite query or any transcript I/O.
        var live: Store.NativeParent = .{};
        {
            self.pid_mu.lockUncancelable(io);
            defer self.pid_mu.unlock(io);
            if (self.active_controls.getPtr(run_id)) |ctrl| {
                live.runtime = @tagName(ctrl.target);
                if (ctrl.codex_thread_id.len > 0) {
                    live.provider_id = try a.dupe(u8, ctrl.codex_thread_id);
                    if (ctrl.target != .claude) return live;
                }
            }
        }
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        return self.store.nativeParent(a, run_id, live);
    }

    fn historyPage(store: *Store, h: shared.protocol.HistoryParams) !RpcResult {
        const a = store.allocator;
        const limit = if (h.Limit > 0) h.Limit else 240;
        const compact = h.Compact and h.Before > 0;
        // A navigator jump may be much further back than the adjacent page.
        const eff_limit: i64 = if (h.MinSeq > 0 and h.Before > h.MinSeq)
            @min(@as(i64, 1000), @max(limit, h.Before - h.MinSeq +| 32))
        else
            limit;
        const forward = compact and h.AfterSeq != null;
        const page = if (forward)
            try store.forwardHistory(h.ThreadID, h.AfterSeq.?, h.Before, limit, h.Summaries orelse false)
        else if (compact)
            try store.compactHistory(h.ThreadID, h.Before, h.MinSeq, limit, h.Summaries orelse false)
        else
            try store.queryThreadTimelinePageAlloc(h.ThreadID, 0, h.Before, eff_limit);
        defer a.free(page.entries_json);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldRaw(a, &f, "Entries", page.entries_json);
        try rb.fieldBool(a, &f, "HasOlder", page.has_older);
        if (forward) try rb.fieldBool(a, &f, "HasNewer", page.has_newer);
        if (compact and page.before > 0 and page.before != h.Before) try rb.fieldInt(a, &f, "Before", page.before);
        try rb.endObject(a);
        return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
    }

    /// Core Actor RPC dispatcher.
    /// High-frequency PTY I/O, independent mutex-guarded subsystems, and slow subprocess/HTTP
    /// queries execute outside `actor_mu` so keystrokes and frames never stall behind probes;
    /// SQLite/state mutations remain serialized under `actor_mu` -> zero data races.
    pub fn dispatchRpc(self: *Daemon, method: []const u8, command_id: []const u8, params_json: []const u8, is_v2: bool) !RpcResult {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        // A detail of an earlier request on this thread must not reach this reply.
        err_detail.clear();
        if (self.draining.load(.acquire) and admitsWork(method)) return error.DaemonRestarting;
        // Never hold actor_mu across a network request or a pairing exchange.
        if (std.mem.startsWith(u8, method, "tailnet.")) {
            if (self.stopping.load(.acquire)) return error.DaemonStopping;
            if (self.tailnet_mgr) |m| return .{ .body = try m.dispatch(method, command_id, params_json) };
            if (std.mem.eql(u8, method, "tailnet.status")) return .{ .body = try std.json.Stringify.valueAlloc(a, shared.protocol.Tailnet.Status{ .last_error = self.tailnet_error }, .{}) };
            return error.TailnetUnavailable;
        }

        // ── 1. Zero-contention PTY & health hot path (no actor_mu, no SQLite F_FULLFSYNC) ──
        // A complete history can span hundreds of MiB of JSON. Use this
        // connection's RPC thread and a private WAL snapshot. Never hold the
        // actor lock while reading or compressing a disk-backed conversation.
        if (std.mem.eql(u8, method, "history") and params_json.len != 0 and
            !std.mem.eql(u8, params_json, "null"))
        {
            const params = try shared.protocol.parse(shared.protocol.HistoryParams, a, params_json);
            defer params.deinit();
            const h = params.value;
            if (h.NativeParentRunID orelse h.CodexParentRunID) |run_id| {
                if (run_id.len == 0 or h.ThreadID.len == 0 or h.Compact or (h.Whole orelse false)) return error.InvalidParams;
                var scratch = std.heap.ArenaAllocator.init(a);
                defer scratch.deinit();
                const temp = scratch.allocator();
                const parent = try self.nativeParent(temp, io, run_id);
                const settings = if (std.mem.eql(u8, parent.runtime, "claude")) try self.snapshotSettingsJsonAlloc() else null;
                defer if (settings) |snap| self.allocator.free(snap);
                const page = try @import("../runtime/native_history.zig").read(temp, .{
                    .io = io,
                    .data_dir = self.data_dir,
                    .settings_json = settings orelse "",
                }, parent, h);
                return .{ .codec = .json, .body = try std.json.Stringify.valueAlloc(a, page, .{ .emit_null_optional_fields = false }) };
            }
            if (is_v2 and (h.Whole orelse false)) {
                if (h.Before <= 0 or h.ThreadID.len == 0) return error.InvalidParams;
                if (std.mem.eql(u8, self.data_dir, ":memory:")) {
                    self.actor_mu.lockUncancelable(io);
                    defer self.actor_mu.unlock(io);
                    return .{ .codec = .raw_bytes, .body = try self.store.exportHistory(h.ThreadID, h.Before, h.Summaries orelse false) };
                }
                return .{ .codec = .raw_bytes, .body = try Store.readHistory(a, self.data_dir, h.ThreadID, h.Before, h.Summaries orelse false) };
            }
            if (is_v2 and h.Compact and h.Before > 0 and !std.mem.eql(u8, self.data_dir, ":memory:")) {
                // Keep the connection for SQLite's page cache. Never pin a WAL
                // snapshot across RPCs, idle time or pipe writes.
                self.history_mu.lockUncancelable(io);
                defer self.history_mu.unlock(io);
                if (self.history_reader == null) {
                    self.history_reader = try Store.openReader(a, self.data_dir);
                    self.history_reader.?.shared_archive_cache = &self.store.archive_cache;
                }
                const reader = &self.history_reader.?;
                try c_sqlite.exec(reader.db, "BEGIN");
                defer c_sqlite.exec(reader.db, "ROLLBACK") catch {
                    reader.close();
                    self.history_reader = null;
                };
                return historyPage(reader, h);
            }
        }
        if (is_v2 and std.mem.eql(u8, method, "thread.markers") and !std.mem.eql(u8, self.data_dir, ":memory:")) {
            const params = shared.protocol.parse(struct { ThreadID: []const u8 = "" }, a, params_json) catch
                return markerResponse(a, "", try a.dupe(u8, "[]"));
            defer params.deinit();
            const id = params.value.ThreadID;
            self.marker_mu.lockUncancelable(io);
            defer self.marker_mu.unlock(io);
            var reader = try Store.openReader(a, self.data_dir);
            defer reader.close();
            return markerResponse(a, id, try reader.readNavMarkers(&self.store, &self.actor_mu, id));
        }
        if (std.mem.eql(u8, method, "cli.pty.input")) {
            const P = struct { block_id: []const u8 = "", input: []const u8 = "", pane: u32 = 0 };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const sess = try self.pty.retainPaneChecked(.cli, p.value.block_id, p.value.pane);
            defer sess.release();
            if (p.value.input.len > 0) {
                const dec = std.base64.standard.Decoder;
                const sz = try dec.calcSizeForSlice(p.value.input);
                const raw = try a.alloc(u8, sz);
                defer a.free(raw);
                try dec.decode(raw, p.value.input);
                try sess.write(raw);
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        // "cli.send": text, paste or named keys to the
        // active pane of a CLI block. Another kind sends nothing, as in Go.
        if (std.mem.eql(u8, method, "cli.send")) {
            const P = struct { block_id: []const u8 = "", kind: []const u8 = "", value: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const sess = try self.pty.retainPaneChecked(.cli, std.mem.trim(u8, p.value.block_id, " \t\r\n"), 0);
            defer sess.release();
            if (try pty_mod.sendInputAlloc(a, p.value.kind, p.value.value, sess.bracketedPaste())) |raw| {
                defer a.free(raw);
                if (raw.len > 0) try sess.write(raw);
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "terminal.input")) {
            const P = struct { ThreadID: []const u8 = "", WorkspaceToken: []const u8 = "", input: []const u8 = "", pane: u32 = 0 };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            var route_buf: [64]u8 = undefined;
            const term_id = try self.pty.bindings.resolve(p.value.ThreadID, p.value.WorkspaceToken, &route_buf);
            const sess = try self.pty.retainPaneChecked(.thread, term_id, p.value.pane);
            defer sess.release();
            if (p.value.input.len > 0) {
                const dec = std.base64.standard.Decoder;
                const sz = try dec.calcSizeForSlice(p.value.input);
                const raw = try a.alloc(u8, sz);
                defer a.free(raw);
                try dec.decode(raw, p.value.input);
                try sess.write(raw);
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "cli.pty.resize")) {
            const P = struct {
                block_id: []const u8 = "",
                size: struct { Cols: u16 = 80, Rows: u16 = 24 } = .{},
                pane: u32 = 0,
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            // Go bounds: columns 1..500, rows 1..200 (contract amendment 1).
            if (!resizeInBounds(p.value.size.Cols, p.value.size.Rows)) return error.InvalidParams;
            // An unknown terminal keeps the old reply (true). An unknown pane fails.
            if (self.pty.retainPaneChecked(.cli, p.value.block_id, p.value.pane)) |sess| {
                defer sess.release();
                try sess.resize(p.value.size.Cols, p.value.size.Rows);
            } else |err| switch (err) {
                error.NotFound => {},
                error.PaneNotFound => return error.PaneNotFound,
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "terminal.resize")) {
            const P = struct {
                ThreadID: []const u8 = "",
                WorkspaceToken: []const u8 = "",
                size: struct { Cols: u16 = 80, Rows: u16 = 24 } = .{},
                pane: u32 = 0,
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            var route_buf: [64]u8 = undefined;
            const term_id = try self.pty.bindings.resolve(p.value.ThreadID, p.value.WorkspaceToken, &route_buf);
            // Go bounds: columns 1..500, rows 1..200 (contract amendment 1).
            if (!resizeInBounds(p.value.size.Cols, p.value.size.Rows)) return error.InvalidParams;
            // An unknown terminal keeps the old reply (true). An unknown pane fails.
            if (self.pty.retainPaneChecked(.thread, term_id, p.value.pane)) |sess| {
                defer sess.release();
                try sess.resize(p.value.size.Cols, p.value.size.Rows);
            } else |err| switch (err) {
                error.NotFound => {},
                error.PaneNotFound => return error.PaneNotFound,
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (paneMethod(method)) |pm| {
            // Split panes (docs/terminal-panes.md). Every reply is the layout state.
            const P = struct {
                ThreadID: []const u8 = "",
                WorkspaceToken: []const u8 = "",
                block_id: []const u8 = "",
                pane: u32 = 0,
                split: u32 = 0,
                vertical: bool = false,
                Vertical: bool = false,
                ratio: ?f64 = null,
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            var route_buf: [64]u8 = undefined;
            const key = switch (pm.kind) {
                .cli => p.value.block_id,
                .thread => try self.pty.bindings.resolve(p.value.ThreadID, p.value.WorkspaceToken, &route_buf),
            };
            const body = switch (pm.op) {
                .layout => try self.pty.paneLayoutJsonAlloc(a, pm.kind, key),
                .split => try self.pty.splitPane(a, pm.kind, key, p.value.ThreadID, p.value.pane, p.value.vertical or p.value.Vertical),
                .close_pane => try self.pty.closePane(a, pm.kind, key, p.value.pane),
                .focus => try self.pty.focusPane(a, pm.kind, key, p.value.pane),
                .ratio => try self.pty.setPaneRatio(a, pm.kind, key, p.value.split, p.value.ratio orelse return error.InvalidParams),
            };
            return .{ .codec = .json, .body = body };
        }
        if (std.mem.eql(u8, method, "cli.status")) {
            return .{ .codec = .json, .body = try self.pty.statusJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "cli.config.get")) {
            return .{ .codec = .json, .body = try self.pty.configJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "cli.focus")) {
            const P = struct { block_id: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            _ = self.pty.focusCliTab(p.value.block_id);
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "cli.capture")) {
            const P = struct { block_id: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const text = try self.pty.captureCliTabAlloc(a, p.value.block_id);
            defer a.free(text);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "block_id", p.value.block_id);
            try rb.fieldString(a, &f, "text", text);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }
        if (std.mem.eql(u8, method, "cli.pty.attach")) {
            const P = struct {
                block_id: []const u8 = "",
                size: struct { Cols: u16 = 0, Rows: u16 = 0 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            if (!try self.pty.attachCliPty(p.value.block_id, p.value.size.Cols, p.value.size.Rows)) return error.NotFound;
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"Protocol\":1}") };
        }
        if (std.mem.eql(u8, method, "ping")) {
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            const pid_val: i64 = @intCast(thread_lock.currentPid());
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "Version", self.version);
            try rb.fieldString(a, &f, "Backend", "kephal");
            try rb.fieldString(a, &f, "BuildID", self.build_id);
            try rb.fieldString(a, &f, "ExePath", self.self_exe);
            try rb.fieldString(a, &f, "DataDir", self.data_dir);
            try rb.fieldInt(a, &f, "PID", pid_val);
            try rb.fieldInt(a, &f, "APILevel", shared.protocol.daemon_api_level);
            const act_runs = self.active_runs.load(.acquire);
            const act_dags = self.active_dag_runs.load(.acquire);
            try rb.fieldInt(a, &f, "ActiveJobs", self.activeJobCount());
            try rb.fieldInt(a, &f, "ActiveRuns", act_runs);
            try rb.fieldInt(a, &f, "ActiveDAGRuns", act_dags);
            try rb.fieldInt(a, &f, "ActiveTerminals", @as(i64, @intCast(self.pty.activeCount())));
            try rb.fieldInt(a, &f, "Clients", self.activeClientCount());
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }
        if (std.mem.eql(u8, method, "relay.status") or std.mem.eql(u8, method, "relay.client.ping")) {
            return .{ .codec = .json, .body = try self.relay_mgr.statusJsonAlloc(a) };
        }
        // The remote-host tunnel has its own locks; connect (20 s) and rpc (35 s) must not hold the actor.
        if (std.mem.eql(u8, method, "relay.client.connect")) return .{ .codec = .json, .body = try self.relay_mgr.clientConnectAlloc(a, params_json) };
        if (std.mem.eql(u8, method, "relay.client.rpc")) return .{ .codec = .json, .body = try self.relay_mgr.clientRpcAlloc(a, params_json) };
        if (std.mem.eql(u8, method, "runtime.install.status")) {
            return .{ .codec = .json, .body = try self.install_mgr.statusJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "runtime.install") or std.mem.eql(u8, method, "runtime.install.cancel")) {
            const p = try shared.protocol.parse(installer.Params, a, params_json);
            defer p.deinit();
            if (std.mem.eql(u8, method, "runtime.install.cancel")) {
                try self.install_mgr.cancel(p.value.Runtime);
            } else {
                try self.install_mgr.start(self, p.value);
            }
            return .{ .codec = .json, .body = try self.install_mgr.statusJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "runtime.auth.status")) {
            const p = try shared.protocol.parse(shared.protocol.RuntimeAuthStatusParams, a, if (params_json.len == 0 or std.mem.eql(u8, params_json, "null")) "{}" else params_json);
            defer p.deinit();
            return .{ .codec = .json, .body = try self.auth_mgr.statusForClient(a, p.value.IncludeFinished) };
        }
        if (std.mem.eql(u8, method, "runtime.auth.login") or std.mem.eql(u8, method, "runtime.auth.logout")) {
            const P = struct {
                Runtime: []const u8 = "",
                runtime: []const u8 = "",
                Provider: []const u8 = "",
                provider: []const u8 = "",
                CredentialID: []const u8 = "",
                NoBrowser: bool = false,
                no_browser: bool = false,
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const rt = std.mem.trim(u8, if (p.value.Runtime.len > 0) p.value.Runtime else p.value.runtime, " \t\r\n");
            if (rt.len == 0) return error.InvalidParams;
            const prov = std.mem.trim(u8, if (p.value.Provider.len > 0) p.value.Provider else p.value.provider, " \t\r\n");
            const is_logout = std.mem.eql(u8, method, "runtime.auth.logout");
            // Resolve the executable and its account directory from the same snapshot.
            const settings = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings);
            const exe = try self.resolveRuntimeExeWithSettingsAlloc(rt, settings);
            defer a.free(exe);
            try self.auth_mgr.startAction(rt, prov, p.value.CredentialID, exe, is_logout, p.value.NoBrowser or p.value.no_browser, settings);
            return .{ .codec = .json, .body = try self.auth_mgr.statusJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "runtime.auth.input")) {
            const P = struct {
                Runtime: []const u8 = "",
                runtime: []const u8 = "",
                Input: []const u8 = "",
                input: []const u8 = "",
                Text: []const u8 = "",
                text: []const u8 = "",
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const rt = std.mem.trim(u8, if (p.value.Runtime.len > 0) p.value.Runtime else p.value.runtime, " \t\r\n");
            const text = if (p.value.Input.len > 0) p.value.Input else if (p.value.input.len > 0) p.value.input else if (p.value.Text.len > 0) p.value.Text else p.value.text;
            if (rt.len == 0) return error.InvalidParams;
            try self.auth_mgr.sendInput(rt, text);
            return .{ .codec = .json, .body = try self.auth_mgr.statusJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "runtime.auth.cancel")) {
            const P = struct { Runtime: []const u8 = "", runtime: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const rt = std.mem.trim(u8, if (p.value.Runtime.len > 0) p.value.Runtime else p.value.runtime, " \t\r\n");
            if (rt.len == 0) return error.InvalidParams;
            _ = self.auth_mgr.cancel(rt);
            return .{ .codec = .json, .body = try self.auth_mgr.statusJsonAlloc(a) };
        }

        // ── 2. Slow subprocess / network / filesystem RPCs (short lock only to snapshot config/paths) ──
        if (std.mem.eql(u8, method, "updater.status") or
            std.mem.eql(u8, method, "updater.check") or
            std.mem.eql(u8, method, "updater.download") or
            std.mem.eql(u8, method, "updater.cancel") or
            std.mem.eql(u8, method, "updater.apply") or
            std.mem.eql(u8, method, "updater.open") or
            std.mem.eql(u8, method, "updater.open_downloaded"))
        {
            const settings_snap = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings_snap);
            return .{ .codec = .json, .body = try updater_mod.rpcAlloc(a, method, params_json, .{ .version = self.version, .data_dir = self.data_dir, .self_exe = self.self_exe, .include_prerelease = updater_mod.includePrereleaseFromSettings(a, settings_snap) }) };
        }
        // `thread.generate_title` invokes an external LLM CLI (up to 30s), so it manages
        // its own short lock phases around SQLite reads/writes instead of blocking actor_mu.
        if (std.mem.eql(u8, method, "thread.generate_title")) {
            return self.handleGenerateTitle(params_json);
        }
        // `probe` spawns `<cli> --version` for every runtime, so it also runs outside actor_mu.
        if (std.mem.eql(u8, method, "probe")) {
            const P = struct { Runtime: []const u8 = "", Force: bool = false, CachedOnly: bool = false };
            const params = try shared.protocol.parse(P, a, if (params_json.len == 0 or std.mem.eql(u8, params_json, "null")) "{}" else params_json);
            defer params.deinit();
            const only = std.mem.trim(u8, params.value.Runtime, " \t\r\n");
            // Go probeRuntimes: a forced probe syncs the local Magpie gateway first.
            if (params.value.Force) _ = @import("rpc/providers.zig").syncOnForcedProbe(self, only);
            return .{ .codec = .json, .body = try self.probeRuntimes(only, params.value.CachedOnly and !params.value.Force, params.value.Force) };
        }
        if (std.mem.eql(u8, method, "tool.list_agents")) {
            const catalog = try self.probeRuntimes("", true, false);
            defer a.free(catalog);
            return .{ .codec = .json, .body = try discover.availableAgentsJsonAlloc(a, catalog) };
        }
        if (std.mem.eql(u8, method, "computer.install.status") or std.mem.eql(u8, method, "computer.install") or
            std.mem.eql(u8, method, "computer.update") or std.mem.eql(u8, method, "computer.install.cancel"))
        {
            const Params = struct { target_version: []const u8 = "", progress_only: bool = false };
            const raw = std.mem.trim(u8, params_json, " \t\r\n");
            const params = try shared.protocol.parse(Params, a, if (raw.len == 0 or std.mem.eql(u8, raw, "null")) "{}" else raw);
            defer params.deinit();
            const poll = std.mem.eql(u8, method, "computer.install.status");
            const cancel = std.mem.eql(u8, method, "computer.install.cancel");
            if (cancel) cua.cancelInstall();
            // Log refreshes never spawn a driver, probe permissions, or wait for
            // a network check. Older clients still receive the full state.
            if ((poll or cancel) and params.value.progress_only)
                return .{ .codec = .json, .body = try cua.progressJsonAlloc(a) };
            const settings_snap = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings_snap);
            const ex = try cua.extractConfigAlloc(a, settings_snap);
            defer ex.deinit(a);
            if (!poll and !cancel) {
                const action = if (std.mem.eql(u8, method, "computer.update")) "update" else "install";
                // Publish the running job under the same lock as the idle
                // check in prepare_restart. All driver I/O stays on the worker.
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                if (self.draining.load(.acquire) or self.stopping.load(.acquire)) return error.DaemonRestarting;
                try cua.startInstallOrUpdate(action, params.value.target_version, ex.cfg.driver_path);
            }
            return .{ .codec = .json, .body = if (params.value.progress_only) try cua.progressJsonAlloc(a) else try cua.stateJsonAlloc(a, ex.cfg) };
        }
        if (std.mem.eql(u8, method, "computer.status")) {
            const settings_snap = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings_snap);
            const ex = try cua.extractConfigAlloc(a, settings_snap);
            defer ex.deinit(a);
            return .{ .codec = .json, .body = try cua.probeStateJsonAlloc(a, ex.cfg, null, &self.stopping) };
        }
        if (std.mem.eql(u8, method, "computer.check_update")) {
            const settings_snap = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings_snap);
            const ex = try cua.extractConfigAlloc(a, settings_snap);
            defer ex.deinit(a);
            var force = false;
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') {
                if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("force")) |fv| if (fv == .bool) {
                            force = fv.bool;
                        };
                    }
                } else |_| {}
            } else {
                force = true;
            }
            return .{ .codec = .json, .body = try cua.probeStateJsonAlloc(a, ex.cfg, force, &self.stopping) };
        }
        if (std.mem.eql(u8, method, "computer.grant_permissions")) {
            const settings_snap = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings_snap);
            const ex = try cua.extractConfigAlloc(a, settings_snap);
            defer ex.deinit(a);
            cua.openPermissionsSettings(a, ex.cfg);
            return .{ .codec = .json, .body = try cua.stateJsonAlloc(a, ex.cfg) };
        }
        if (std.mem.eql(u8, method, "computer.list_tools")) {
            const settings_snap = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings_snap);
            const ex = try cua.extractConfigAlloc(a, settings_snap);
            defer ex.deinit(a);
            var filter_names: std.ArrayList([]const u8) = .empty;
            defer filter_names.deinit(a);
            var full = false;
            var parsed_opt: ?std.json.Parsed(std.json.Value) = null;
            defer if (parsed_opt) |*p| p.deinit();
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') {
                parsed_opt = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch null;
                if (parsed_opt) |p| if (p.value == .object) {
                    if (p.value.object.get("names")) |nv| if (nv == .array) {
                        for (nv.array.items) |it| if (it == .string) try filter_names.append(a, it.string);
                    };
                    if (p.value.object.get("full")) |fv| if (fv == .bool) {
                        full = fv.bool;
                    };
                };
            }
            return .{ .codec = .json, .body = try cua.listToolsResponseJsonAlloc(a, filter_names.items, full, ex.cfg.enabled) };
        }
        if (std.mem.eql(u8, method, "providers.quotas")) {
            const settings_snap = try self.snapshotSettingsJsonAlloc();
            defer a.free(settings_snap);
            var force = false;
            var cached_only = false;
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') {
                if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("force")) |fv| if (fv == .bool) {
                            force = fv.bool;
                        };
                        if (parsed.value.object.get("cached_only")) |cv| if (cv == .bool) {
                            cached_only = cv.bool;
                        };
                    }
                } else |_| {}
            }
            return .{ .codec = .json, .body = try providers_mod.fetchProviderQuotasJsonAllocMode(a, self.data_dir, settings_snap, force, cached_only, &self.stopping) };
        }
        if (std.mem.eql(u8, method, "sandbox.config.get")) {
            var draft_cfg: ?[]u8 = null;
            defer if (draft_cfg) |d| a.free(d);
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            if (trimmed.len > 0 and !std.mem.eql(u8, trimmed, "null")) {
                if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("draft")) |dv| {
                            if (dv == .object) {
                                draft_cfg = try std.json.Stringify.valueAlloc(a, dv, .{});
                            }
                        }
                    }
                } else |_| {}
            }
            const cfg_json = if (draft_cfg) |d| try a.dupe(u8, d) else blk: {
                const settings_snap = try self.snapshotSettingsJsonAlloc();
                defer a.free(settings_snap);
                break :blk try sandbox.extractSandboxConfigJsonAlloc(a, settings_snap);
            };
            defer a.free(cfg_json);
            return .{ .codec = .json, .body = try sandbox.capabilitiesJsonAlloc(a, cfg_json, true) };
        }
        if (std.mem.eql(u8, method, "sandbox.test")) {
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            const cfg_json = if (trimmed.len > 0 and trimmed[0] == '{')
                try a.dupe(u8, trimmed)
            else blk: {
                const settings_snap = try self.snapshotSettingsJsonAlloc();
                defer a.free(settings_snap);
                break :blk try sandbox.extractSandboxConfigJsonAlloc(a, settings_snap);
            };
            defer a.free(cfg_json);
            return .{ .codec = .json, .body = try sandbox.runTestForConfigJsonAlloc(a, cfg_json, self.data_dir) };
        }
        if (std.mem.eql(u8, method, "extensions.get")) {
            const ext_snap: ?[]u8 = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk if (self.extensions_settings_json) |s| try a.dupe(u8, s) else null;
            };
            defer if (ext_snap) |s| a.free(s);
            return .{ .codec = .json, .body = try ext.getStateJsonAlloc(a, self.data_dir, ext_snap, null, params_json) };
        }
        const views = @import("agentic_files.zig");
        var view_arena = std.heap.ArenaAllocator.init(a);
        defer view_arena.deinit();
        var view_guard: ?@import("../agenticfs/mod.zig").Project = null;
        defer if (view_guard) |p| p.close();
        if (views.relevant(method)) {
            if (try views.route(self, view_arena.allocator(), method, command_id, params_json, &view_guard)) |body|
                return .{ .codec = .json, .body = body };
        }
        if (std.mem.eql(u8, method, "changes")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len == 0 or std.mem.eql(u8, params_json, "null")) "{}" else params_json);
            defer p.deinit();
            const dir = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.changesJsonAlloc(a, dir orelse p.value.Path) };
        }
        if (std.mem.eql(u8, method, "files")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const resolved = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            const root_dir = resolved orelse
                (if (p.value.Path.len > 0 and std.fs.path.isAbsolute(p.value.Path)) try a.dupe(u8, p.value.Path) else null);
            defer if (root_dir) |d| a.free(d);
            const rel = if (root_dir != null and !std.fs.path.isAbsolute(p.value.Path)) p.value.Path else "";
            return .{ .codec = .json, .body = try workspace.listFilesJsonAlloc(a, root_dir orelse "", rel) };
        }
        if (std.mem.eql(u8, method, "file")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const root_dir = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            } orelse return error.WorkspaceNotFound;
            defer a.free(root_dir);
            const fv = try workspace.readFileForView(a, root_dir, p.value.Path);
            defer fv.deinit(a);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "Path", p.value.Path);
            try rb.fieldString(a, &f, "Text", fv.text);
            try rb.fieldString(a, &f, "Digest", if (fv.has_digest) &fv.digest else "");
            try rb.fieldBool(a, &f, "Binary", fv.binary);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }
        if (std.mem.eql(u8, method, "diff")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "", File: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const resolved = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            const dir = resolved orelse
                (if (p.value.File.len > 0 and p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            const rel = if (p.value.File.len > 0) p.value.File else p.value.Path;
            return .{ .codec = .json, .body = try workspace.fileDiffJsonAlloc(a, dir orelse "", rel) };
        }
        if (std.mem.eql(u8, method, "git.log")) {
            const P = struct {
                ProjectID: []const u8 = "",
                ThreadID: []const u8 = "",
                Dir: []const u8 = "",
                Path: []const u8 = "",
                Branch: []const u8 = "",
                Query: []const u8 = "",
                FirstParent: bool = false,
                IncludeBranches: bool = false,
                Limit: usize = 0,
                Skip: usize = 0,
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const explicit_dir = if (p.value.Dir.len > 0) p.value.Dir else p.value.Path;
            const dir = if (explicit_dir.len > 0)
                try a.dupe(u8, explicit_dir)
            else blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.gitLogJsonAlloc(a, dir orelse "", .{
                .branch = p.value.Branch,
                .query = p.value.Query,
                .first_parent = p.value.FirstParent,
                .include_branches = p.value.IncludeBranches,
                .limit = p.value.Limit,
                .skip = p.value.Skip,
            }) };
        }
        if (std.mem.eql(u8, method, "git.branches")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Dir: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const explicit_dir = if (p.value.Dir.len > 0) p.value.Dir else p.value.Path;
            const resolved = if (explicit_dir.len > 0)
                try a.dupe(u8, explicit_dir)
            else blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            const dir = resolved orelse (if (p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.gitBranchesJsonAlloc(a, dir orelse "") };
        }
        if (std.mem.eql(u8, method, "git.checkout")) {
            const P = struct {
                ProjectID: []const u8 = "",
                ThreadID: []const u8 = "",
                Path: []const u8 = "",
                Branch: []const u8 = "",
                StartPoint: []const u8 = "",
                Create: bool = false,
                Remote: bool = false,
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const resolved = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            const dir = resolved orelse (if (p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.gitCheckoutJsonAlloc(a, dir orelse "", p.value.Branch, p.value.StartPoint, p.value.Create, p.value.Remote) };
        }
        if (std.mem.eql(u8, method, "git.sync") or std.mem.eql(u8, method, "git.action")) {
            const P = struct {
                ProjectID: []const u8 = "",
                ThreadID: []const u8 = "",
                Dir: []const u8 = "",
                Action: []const u8 = "",
                Target: []const u8 = "",
                NewName: []const u8 = "",
                Name: []const u8 = "",
                Mode: []const u8 = "",
                Message: []const u8 = "",
                Path: []const u8 = "",
                Force: bool = false,
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const resolved = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            const dir = resolved orelse (if (p.value.Dir.len > 0) try a.dupe(u8, p.value.Dir) else null);
            defer if (dir) |d| a.free(d);
            const new_name = if (p.value.NewName.len > 0) p.value.NewName else p.value.Name;
            const message = if (p.value.Message.len > 0) p.value.Message else p.value.Name;
            const rel_path = if (p.value.Path.len > 0) p.value.Path else p.value.Name;
            return .{ .codec = .json, .body = try workspace.gitActionJsonAlloc(a, dir orelse "", .{
                .action = p.value.Action,
                .target = p.value.Target,
                .new_name = new_name,
                .mode = p.value.Mode,
                .message = message,
                .path = rel_path,
                .force = p.value.Force,
            }) };
        }
        if (std.mem.eql(u8, method, "git.commit.detail")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Dir: []const u8 = "", Hash: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = if (p.value.Dir.len > 0)
                try a.dupe(u8, p.value.Dir)
            else blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.gitCommitDetailJsonAlloc(a, dir orelse "", p.value.Hash) };
        }
        if (std.mem.eql(u8, method, "git.commit.diff")) {
            const P = struct {
                ProjectID: []const u8 = "",
                ThreadID: []const u8 = "",
                Dir: []const u8 = "",
                Hash: []const u8 = "",
                Path: []const u8 = "",
                OldPath: []const u8 = "",
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = if (p.value.Dir.len > 0)
                try a.dupe(u8, p.value.Dir)
            else blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                break :blk try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
            };
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.gitCommitDiffJsonAlloc(a, dir orelse "", p.value.Hash, p.value.Path, p.value.OldPath) };
        }
        // Blocking agent tools wait for a person or a child run. They lock actor_mu
        // only for short store accesses, so they run before the lock below.
        if (self.blocking_router) |router| {
            if (try router(self.extra_router_ctx.?, method, command_id, params_json)) |body| {
                return .{ .codec = .json, .body = body };
            }
        }

        // Maintenance drops actor_mu for its slow phases. Serialize even the
        // receipt lookup so two retries cannot both start the same pass.
        const maintaining = std.mem.eql(u8, method, "storage.maintain");
        if (maintaining) self.storage_mu.lockUncancelable(io);
        defer if (maintaining) self.storage_mu.unlock(io);
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);

        // Idempotent command receipt short-circuit (mutations only; never fsync read-only polls!)
        const use_receipt = command_id.len > 0 and shouldPersistCommandReceipt(method);
        if (use_receipt) {
            const fp = workspace.sha256Hex(params_json);
            if (try self.store.lookupCommandReceipt(command_id, &fp)) |saved| {
                return .{ .codec = .json, .body = saved };
            }
        }

        // Internal sends already run under the actor with a selected thread.
        // External clients must name the binding they saw before sending.
        if (std.mem.eql(u8, method, "run.send")) {
            const request = try shared.protocol.parse(struct { ThreadID: []const u8 = "", WorkspaceToken: []const u8 = "" }, a, params_json);
            defer request.deinit();
            if (!self.pty.bindings.current(request.value.ThreadID, request.value.WorkspaceToken)) return error.StaleWorkspaceBinding;
        }
        const result = try self.handleCoreLocked(method, command_id, params_json, is_v2);

        if (use_receipt and result.codec == .json) {
            const fp = workspace.sha256Hex(params_json);
            self.store.saveCommandReceipt(command_id, &fp, result.body) catch {};
        }
        return result;
    }

    pub fn handleCoreLocked(self: *Daemon, method: []const u8, command_id: []const u8, params_json: []const u8, is_v2: bool) !RpcResult {
        const a = self.allocator;
        // Checked again under actor_mu: prepare_restart may have run while this call
        // waited for the lock, or while a blocking tool handler waited before it
        // starts its child run here.
        if (self.draining.load(.acquire) and admitsWork(method)) return error.DaemonRestarting;

        if (std.mem.eql(u8, method, "snapshot")) {
            var thread_id: []const u8 = "";
            var after_seq: i64 = 0;
            var cursor: i64 = 0;
            var known_revs: ?[6]u64 = null;
            var parsed_opt: ?std.json.Parsed(shared.protocol.ThreadParams) = null;
            defer if (parsed_opt) |p| p.deinit();
            if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) {
                parsed_opt = shared.protocol.parse(shared.protocol.ThreadParams, a, params_json) catch null;
                if (parsed_opt) |p| {
                    thread_id = p.value.ThreadID;
                    after_seq = p.value.AfterSeq;
                    if (p.value.TimelineCursors) |cursors| cursor = cursors.map.get(thread_id) orelse 0;
                    known_revs = p.value.KnownRevs;
                }
            }
            if (is_v2 and known_revs != null) {
                const summaries = parsed_opt.?.value.Summaries orelse false;
                const segs = try self.store.snapshotSegments(thread_id, after_seq, cursor, known_revs.?, summaries);
                return .{ .codec = .raw_segments, .body = segs };
            }
            const json_snap = try self.store.buildSnapshotV1JsonAlloc(thread_id, after_seq, cursor);
            return .{ .codec = .json, .body = json_snap };
        }

        if (std.mem.eql(u8, method, "events")) {
            var after: i64 = 0;
            var wait_ms: i64 = 0;
            if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) {
                if (shared.protocol.parse(shared.protocol.EventsParams, a, params_json)) |p| {
                    defer p.deinit();
                    after = p.value.After;
                    wait_ms = @max(0, @min(p.value.WaitMillis, 4000));
                    if (std.mem.eql(u8, p.value.ClientKind, "gui")) {
                        const clock = std.Io.Threaded.global_single_threaded.io();
                        self.last_gui_poll_ms.store(@intCast(std.Io.Clock.awake.now(clock).toMilliseconds()), .monotonic);
                    }
                } else |_| {}
            }
            const io = std.Io.Threaded.global_single_threaded.io();
            const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + wait_ms;
            while (true) {
                const evs = try self.store.queryEventsRawJsonAlloc(after);
                if (!std.mem.eql(u8, evs, "[]") or wait_ms <= 0 or self.stopping.load(.acquire)) {
                    return .{ .codec = .json, .body = evs };
                }
                const now = std.Io.Clock.awake.now(io).toMilliseconds();
                if (now >= deadline) return .{ .codec = .json, .body = evs };
                a.free(evs);
                // Event writers and shutdown broadcast under actor_mu. An
                // idle client needs no intermediate SQLite reads or wakeups.
                self.event_cv.waitTimeout(io, &self.actor_mu, .{
                    .duration = .{ .raw = .fromMilliseconds(deadline - now), .clock = .awake },
                }) catch {};
            }
        }

        if (std.mem.eql(u8, method, "thread.markers")) {
            const P = struct { ThreadID: []const u8 = "" };
            var thread_id: []const u8 = "";
            var parsed_opt: ?std.json.Parsed(P) = null;
            defer if (parsed_opt) |p| p.deinit();
            if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) {
                parsed_opt = shared.protocol.parse(P, a, params_json) catch null;
                if (parsed_opt) |p| thread_id = p.value.ThreadID;
            }
            return markerResponse(a, thread_id, try self.store.queryThreadNavMarkersAlloc(thread_id));
        }

        if (std.mem.eql(u8, method, "history")) {
            if (params_json.len == 0 or std.mem.eql(u8, params_json, "null")) return historyPage(&self.store, .{});
            const params = try shared.protocol.parse(shared.protocol.HistoryParams, a, params_json);
            defer params.deinit();
            return historyPage(&self.store, params.value);
        }

        if (std.mem.eql(u8, method, "project.open") or std.mem.eql(u8, method, "project.import") or std.mem.eql(u8, method, "project.add")) {
            const P = struct { Path: []const u8 = "", Name: []const u8 = "", InitGit: bool = false };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.InitGit and p.value.Path.len > 0) {
                if (workspace.runCommand(a, p.value.Path, &.{ "git", "init" })) |out| out.deinit(a) else |_| {}
            }
            return .{ .codec = .json, .body = try self.importProjectLocked(p.value.Path, p.value.Name, std.mem.eql(u8, method, "project.import")) };
        }

        if (std.mem.eql(u8, method, "project.create")) {
            const P = struct { ParentDir: []const u8 = "", Name: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ParentDir.len == 0 or p.value.Name.len == 0) return error.InvalidParams;
            const norm_parent = try normalizeOsPathAlloc(a, p.value.ParentDir);
            defer a.free(norm_parent);
            const full = try std.fs.path.join(a, &.{ norm_parent, p.value.Name });
            defer a.free(full);
            const io = std.Io.Threaded.global_single_threaded.io();
            try std.Io.Dir.cwd().createDirPath(io, full);
            if (workspace.runCommand(a, full, &.{ "git", "init" })) |out| out.deinit(a) else |_| {}
            return .{ .codec = .json, .body = try self.importProjectLocked(full, p.value.Name, false) };
        }

        if (std.mem.eql(u8, method, "project.clone")) {
            const P = struct { URL: []const u8 = "", ParentDir: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.URL.len == 0 or p.value.ParentDir.len == 0) return error.InvalidParams;
            const norm_parent = try normalizeOsPathAlloc(a, p.value.ParentDir);
            defer a.free(norm_parent);
            const raw_url = std.mem.trim(u8, p.value.URL, " \t\r\n");
            const clone_url = if (std.mem.indexOf(u8, raw_url, "://") == null and std.mem.indexOf(u8, raw_url, "@") == null and std.mem.indexOfScalar(u8, raw_url, '/') != null)
                try std.fmt.allocPrint(a, "https://github.com/{s}.git", .{std.mem.trimEnd(u8, raw_url, ".git")})
            else
                try a.dupe(u8, raw_url);
            defer a.free(clone_url);
            const base = std.mem.trimEnd(u8, std.fs.path.basename(std.mem.trimEnd(u8, clone_url, "/")), ".git");
            const dest = try std.fs.path.join(a, &.{ norm_parent, if (base.len > 0) base else "repo" });
            defer a.free(dest);
            const out = try workspace.runCommand(a, norm_parent, &.{ "git", "clone", clone_url, dest });
            defer out.deinit(a);
            if (out.exit_code != 0) return error.GitCloneFailed;
            return .{ .codec = .json, .body = try self.importProjectLocked(dest, base, false) };
        }

        if (std.mem.eql(u8, method, "project.update")) {
            const P = struct {
                ProjectID: []const u8 = "",
                Name: ?[]const u8 = null,
                Pinned: ?bool = null,
                Archived: ?bool = null,
                DefaultRuntime: ?[]const u8 = null,
                DefaultModel: ?[]const u8 = null,
                DefaultEffort: ?[]const u8 = null,
                DefaultServiceTier: ?[]const u8 = null,
                ResetModelDefaults: bool = false,
                Icon: ?shared.protocol.ProjectIcon = null,
                ResetIcon: bool = false,
                WorkspaceMode: ?[]const u8 = null,
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const raw = (try self.store.getProjectJsonAlloc(p.value.ProjectID)) orelse return error.NotFound;
            defer a.free(raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const arena = parsed.arena.allocator();
            if (p.value.Name) |v| try parsed.value.object.put(arena, "Name", .{ .string = try arena.dupe(u8, v) });
            if (p.value.Pinned) |v| try parsed.value.object.put(arena, "Pinned", .{ .bool = v });
            if (p.value.Archived) |v| try parsed.value.object.put(arena, "Archived", .{ .bool = v });
            if (p.value.ResetIcon) {
                _ = parsed.value.object.swapRemove("Icon");
            } else if (p.value.Icon) |icon| {
                var fields = std.json.ObjectMap.empty;
                inline for (@typeInfo(shared.protocol.ProjectIcon).@"struct".field_names) |field| {
                    try fields.put(arena, field, .{ .string = @field(icon, field) });
                }
                try parsed.value.object.put(arena, "Icon", .{ .object = fields });
            }
            if (p.value.ResetModelDefaults) {
                try parsed.value.object.put(arena, "DefaultRuntime", .{ .string = "" });
                try parsed.value.object.put(arena, "DefaultModel", .{ .string = "" });
                try parsed.value.object.put(arena, "DefaultEffort", .{ .string = "" });
                try parsed.value.object.put(arena, "DefaultServiceTier", .{ .string = "" });
            } else {
                if (p.value.DefaultRuntime) |v| try parsed.value.object.put(arena, "DefaultRuntime", .{ .string = try arena.dupe(u8, v) });
                if (p.value.DefaultModel) |v| try parsed.value.object.put(arena, "DefaultModel", .{ .string = try arena.dupe(u8, v) });
                if (p.value.DefaultEffort) |v| try parsed.value.object.put(arena, "DefaultEffort", .{ .string = try arena.dupe(u8, v) });
                if (p.value.DefaultServiceTier) |v| try parsed.value.object.put(arena, "DefaultServiceTier", .{ .string = try arena.dupe(u8, v) });
            }
            if (p.value.WorkspaceMode) |v| try parsed.value.object.put(arena, "WorkspaceMode", .{ .string = try arena.dupe(u8, shared.protocol.projectWorkspaceMode(v)) });
            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            try self.store.updateProjectJson(p.value.ProjectID, updated);
            _ = try self.store.emitEvent("ProjectUpdated", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "workspace.create")) {
            const P = struct {
                Name: []const u8 = "",
                Folders: []const workspace_dirs.WorkspaceFolder = &.{},
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const ws_name = std.mem.trim(u8, p.value.Name, " \t\r\n");
            if (ws_name.len == 0 or p.value.Folders.len == 0) return error.InvalidParams;
            var norm_folders = try a.alloc(workspace_dirs.WorkspaceFolder, p.value.Folders.len);
            var n_built: usize = 0;
            defer {
                for (norm_folders[0..n_built]) |nf| a.free(nf.Path);
                a.free(norm_folders);
            }
            for (p.value.Folders) |f| {
                const np = try normalizeOsPathAlloc(a, f.Path);
                norm_folders[n_built] = .{ .Alias = f.Alias, .Path = np };
                n_built += 1;
            }
            const io = std.Io.Threaded.global_single_threaded.io();
            const now_ns: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).nanoseconds));
            var seed_buf: [64]u8 = undefined;
            const seed = std.fmt.bufPrint(&seed_buf, "ws-{d}-{d}", .{ now_ns, norm_folders.len }) catch "ws-0";
            const dig = workspace.sha256Hex(seed);
            var id_buf: [20]u8 = undefined;
            const ws_id = try std.fmt.bufPrint(&id_buf, "ws-{s}", .{dig[0..12]});

            const synced = try workspace_dirs.syncWorkspaceDir(a, self.data_dir, ws_id, norm_folders);
            defer synced.deinit(a);

            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f0 = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f0, "ID", ws_id);
            try rb.fieldString(a, &f0, "Kind", "workspace");
            try rb.fieldString(a, &f0, "Name", ws_name);
            try rb.fieldString(a, &f0, "Path", synced.root);
            try rb.fieldString(a, &f0, "WorkspaceMode", "local");
            try rb.fieldKey(a, &f0, "Folders");
            try rb.beginArray(a);
            var af = true;
            for (synced.folders) |fl| {
                if (!af) try rb.appendByte(a, ',') else af = false;
                var ff = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &ff, "Alias", fl.Alias);
                try rb.fieldString(a, &ff, "Path", fl.Path);
                try rb.endObject(a);
            }
            try rb.endArray(a);
            try rb.endObject(a);
            const body = try a.dupe(u8, rb.bytes());
            rb.deinit(a);
            try self.store.upsertProject(ws_id, synced.root, body);
            _ = try self.store.emitEvent("ProjectImported", "core", "", "", 0, null);
            self.event_cv.broadcast(io);
            return .{ .codec = .json, .body = body };
        }

        if (std.mem.eql(u8, method, "workspace.update")) {
            const P = struct {
                ProjectID: []const u8 = "",
                Name: ?[]const u8 = null,
                Folders: ?[]const workspace_dirs.WorkspaceFolder = null,
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ProjectID.len == 0) return error.InvalidParams;
            const raw = (try self.store.getProjectJsonAlloc(p.value.ProjectID)) orelse return error.NotFound;
            defer a.free(raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const arena = parsed.arena.allocator();
            if (p.value.Name) |v| {
                const trimmed = std.mem.trim(u8, v, " \t\r\n");
                if (trimmed.len > 0) try parsed.value.object.put(arena, "Name", .{ .string = try arena.dupe(u8, trimmed) });
            }
            if (p.value.Folders) |folders| {
                if (folders.len == 0) return error.InvalidParams;
                var norm_folders = try a.alloc(workspace_dirs.WorkspaceFolder, folders.len);
                var n_built: usize = 0;
                defer {
                    for (norm_folders[0..n_built]) |nf| a.free(nf.Path);
                    a.free(norm_folders);
                }
                for (folders) |f| {
                    const np = try normalizeOsPathAlloc(a, f.Path);
                    norm_folders[n_built] = .{ .Alias = f.Alias, .Path = np };
                    n_built += 1;
                }
                const synced = try workspace_dirs.syncWorkspaceDir(a, self.data_dir, p.value.ProjectID, norm_folders);
                defer synced.deinit(a);
                try parsed.value.object.put(arena, "Path", .{ .string = try arena.dupe(u8, synced.root) });
                var arr = std.json.Array.init(arena);
                for (synced.folders) |fl| {
                    var obj: std.json.ObjectMap = .empty;
                    try obj.put(arena, "Alias", .{ .string = try arena.dupe(u8, fl.Alias) });
                    try obj.put(arena, "Path", .{ .string = try arena.dupe(u8, fl.Path) });
                    try arr.append(.{ .object = obj });
                }
                try parsed.value.object.put(arena, "Folders", .{ .array = arr });
            }
            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            try self.store.updateProjectJson(p.value.ProjectID, updated);
            _ = try self.store.emitEvent("ProjectUpdated", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "project.remove")) {
            const P = struct { ProjectID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            var ws_cleanup_path: ?[]u8 = null;
            defer if (ws_cleanup_path) |wp| a.free(wp);
            if (try self.store.getProjectJsonAlloc(p.value.ProjectID)) |raw| {
                defer a.free(raw);
                if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object and std.mem.eql(u8, jsonGetStr(parsed.value.object, "Kind"), "workspace")) {
                        const wp = jsonGetStr(parsed.value.object, "Path");
                        if (wp.len > 0) ws_cleanup_path = try a.dupe(u8, wp);
                    }
                } else |_| {}
            }
            try self.store.deleteProject(p.value.ProjectID);
            if (ws_cleanup_path) |wp| workspace_dirs.removeWorkspaceDir(a, wp);
            _ = try self.store.emitEvent("ProjectRemoved", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }

        if (std.mem.eql(u8, method, "thread.create")) {
            // Matches Go `App.create` (`backend/internal/app/mutations.go:804-906`) +
            // `store.Command.CreateThread` (`backend/internal/store/commands.go:345-367`) 1:1.
            var p_parsed = try std.json.parseFromSlice(std.json.Value, a, if (params_json.len > 0) params_json else "{}", .{});
            defer p_parsed.deinit();
            if (p_parsed.value != .object) return error.InvalidParams;
            const p_obj = p_parsed.value.object;

            const proj_id = std.mem.trim(u8, jsonGetStr(p_obj, "ProjectID"), " \t\r\n");
            const raw_title = std.mem.trim(u8, jsonGetStr(p_obj, "Title"), " \t\r\n");
            const raw_rt = std.mem.trim(u8, jsonGetStr(p_obj, "Runtime"), " \t\r\n");
            const raw_model = std.mem.trim(u8, jsonGetStr(p_obj, "Model"), " \t\r\n");
            const raw_prov = std.mem.trim(u8, jsonGetStr(p_obj, "ProviderID"), " \t\r\n");
            const raw_perm = jsonGetStr(p_obj, "PermissionMode");
            const raw_effort = jsonGetStr(p_obj, "Effort");
            const raw_tier = jsonGetStr(p_obj, "ServiceTier");
            const raw_ws = jsonGetStr(p_obj, "WorkspaceMode");
            const raw_role = std.mem.trim(u8, jsonGetStr(p_obj, "Role"), " \t\r\n");
            const raw_parent = std.mem.trim(u8, jsonGetStr(p_obj, "ParentThreadID"), " \t\r\n");

            if (proj_id.len == 0) return error.InvalidParams;
            if (raw_title.len > 240 or raw_model.len > 128 or raw_prov.len > 200 or raw_role.len > 64 or raw_parent.len > 128) return error.InvalidParams;
            // Go rejects non-empty ProviderID on thread.create (must resume existing session instead)
            if (raw_prov.len > 0) return error.InvalidParams;

            const norm_perm_in = rt_preview.parseMode(raw_perm) orelse return error.InvalidParams;
            const norm_eff_in = normalizeEffortLevel(raw_effort) orelse return error.InvalidParams;
            const norm_tier_in = normalizeServiceTier(raw_tier) orelse return error.InvalidParams;
            const norm_ws_in = normalizeWorkspaceMode(raw_ws) orelse return error.InvalidParams;

            const praw = (try self.store.getProjectJsonAlloc(proj_id)) orelse return error.NotFound;
            defer a.free(praw);
            var pp = try std.json.parseFromSlice(std.json.Value, a, praw, .{});
            defer pp.deinit();
            if (pp.value != .object) return error.InvalidState;
            const proj_obj = pp.value.object;

            const proj_name = jsonGetStr(proj_obj, "Name");
            const proj_commit = jsonGetStr(proj_obj, "BaseCommit");
            const cfg = try config_store.runtimes.resolve(pp.arena.allocator(), self.settings_json, pp.value, raw_rt);
            const rt = cfg.runtime;
            const final_title = if (raw_title.len > 0) raw_title else if (proj_name.len > 0) proj_name else "New thread";
            const final_model = if (raw_model.len > 0) raw_model else cfg.model;
            const final_perm: []const u8 = if (norm_perm_in.len > 0) norm_perm_in else blk: {
                const cfg_m = rt_preview.parseMode(cfg.mode) orelse "";
                break :blk if (cfg_m.len > 0) cfg_m else "full-access";
            };
            const requested_effort = if (norm_eff_in.len > 0) norm_eff_in else effort_levels.inherited(cfg.model, final_model, cfg.effort);
            const final_effort = try effort_levels.resolve(a, self.probe_json, rt, final_model, requested_effort);
            const final_tier = if (norm_tier_in.len > 0 and title_gen.runtimeSupportsSpeed(rt)) norm_tier_in else cfg.service_tier;

            // Build normalized ModelEfforts map (matching mutations.go:866-884)
            var model_efforts_obj: std.json.ObjectMap = .empty;
            var me_arena = std.heap.ArenaAllocator.init(a);
            defer me_arena.deinit();
            const ma = me_arena.allocator();
            if (p_obj.get("ModelEfforts")) |me_v| {
                if (me_v == .object) {
                    var mit = me_v.object.iterator();
                    while (mit.next()) |kv| {
                        if (kv.value_ptr.* != .string) continue;
                        const norm_v = normalizeEffortLevel(kv.value_ptr.string) orelse continue;
                        if (std.mem.indexOfScalar(u8, kv.key_ptr.*, '/')) |slash| {
                            const rpart = std.mem.trim(u8, kv.key_ptr.*[0..slash], " \t");
                            const mpart = std.mem.trim(u8, kv.key_ptr.*[slash + 1 ..], " \t");
                            if (rpart.len > 0 and mpart.len > 0) {
                                const key_buf = try ma.alloc(u8, rpart.len + 1 + mpart.len);
                                for (rpart, 0..) |c, i| key_buf[i] = std.ascii.toLower(c);
                                key_buf[rpart.len] = '/';
                                for (mpart, 0..) |c, i| key_buf[rpart.len + 1 + i] = std.ascii.toLower(c);
                                try model_efforts_obj.put(ma, key_buf, .{ .string = effort_levels.forRuntime(rpart, norm_v) });
                            }
                        }
                    }
                }
            }
            if (final_model.len > 0) {
                const key_buf = try ma.alloc(u8, rt.len + 1 + final_model.len);
                for (rt, 0..) |c, i| key_buf[i] = std.ascii.toLower(c);
                key_buf[rt.len] = '/';
                for (final_model, 0..) |c, i| key_buf[rt.len + 1 + i] = std.ascii.toLower(c);
                try model_efforts_obj.put(ma, key_buf, .{ .string = final_effort });
            }

            var orch_json: ?[]u8 = null;
            defer if (orch_json) |oj| a.free(oj);
            if (std.mem.eql(u8, rt, "agy")) {
                if (p_obj.get("Orchestrator")) |ov| {
                    if (ov == .object) {
                        orch_json = try std.json.Stringify.valueAlloc(a, ov, .{});
                    }
                }
                if (orch_json == null) {
                    if (cfg.orchestrator) |ov| orch_json = try std.json.Stringify.valueAlloc(a, ov, .{});
                }
            }

            const eff_ws_mode = if (norm_ws_in.len > 0) norm_ws_in else cfg.workspace_mode;

            // Deterministic thread ID from command_id (`sha256("worktree/" + commandID)[:24]`), matching mutations.go:896
            var tid_buf: [24]u8 = undefined;
            if (command_id.len > 0) {
                const seed = try std.fmt.allocPrint(a, "worktree/{s}", .{command_id});
                defer a.free(seed);
                const dig = workspace.sha256Hex(seed);
                @memcpy(&tid_buf, dig[0..24]);
            } else {
                var rnd: [12]u8 = undefined;
                std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x44);
                tid_buf = std.fmt.bytesToHex(rnd, .lower);
            }
            const tid = tid_buf[0..24];

            const parent_token = jsonGetStr(p_obj, "ParentWorkspaceToken");
            const allocation = try agentic.prepareLocked(self, a, pp.arena.allocator(), proj_obj, tid, raw_parent, eff_ws_mode, proj_commit, if (parent_token.len > 0) parent_token else null);
            const ws = allocation.ws;
            defer ws.deinit(a);

            const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
            defer a.free(iso_now);

            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "ID", tid);
            try rb.fieldString(a, &f, "ProjectID", proj_id);
            if (raw_parent.len > 0) try rb.fieldString(a, &f, "ParentThreadID", raw_parent);
            if (raw_role.len > 0) try rb.fieldString(a, &f, "Role", raw_role);
            try rb.fieldString(a, &f, "Title", final_title);
            try rb.fieldString(a, &f, "Runtime", rt);
            if (final_model.len > 0) try rb.fieldString(a, &f, "Model", final_model);
            try rb.fieldString(a, &f, "Worktree", ws.worktree);
            if (ws.branch.len > 0) try rb.fieldString(a, &f, "Branch", ws.branch);
            if (ws.base_commit.len > 0) try rb.fieldString(a, &f, "BaseCommit", ws.base_commit);
            try rb.fieldString(a, &f, "PermissionMode", final_perm);
            if (final_effort.len > 0) try rb.fieldString(a, &f, "Effort", final_effort);
            if (model_efforts_obj.count() > 0) {
                const me_json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = model_efforts_obj }, .{});
                defer a.free(me_json);
                try rb.fieldRaw(a, &f, "ModelEfforts", me_json);
            }
            if (final_tier.len > 0) try rb.fieldString(a, &f, "ServiceTier", final_tier);
            if (orch_json) |oj| try rb.fieldRaw(a, &f, "Orchestrator", oj);
            if (ws.workspace_mode.len > 0) try rb.fieldString(a, &f, "WorkspaceMode", ws.workspace_mode);
            try allocation.fields(&rb, a, &f);
            try rb.fieldString(a, &f, "StorageTier", "warm");
            try rb.fieldString(a, &f, "LastActiveAt", iso_now);
            try rb.endObject(a);
            const t_json = try rb.buf.toOwnedSlice(a);
            errdefer a.free(t_json);

            const seq = try self.store.emitEvent("ThreadCreated", "host", tid, "", 0, null);
            try self.store.upsertThread(tid, proj_id, ws.worktree, seq, "warm", iso_now, t_json, t_json);
            try allocation.publishLocked(self, tid);
            // A transaction owner (Bot dispatch) publishes after COMMIT.
            if (@import("../c_libs.zig").sqlite.sqlite3_get_autocommit(self.store.db) != 0) {
                self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                self.broadcastDelta(seq, .{ .threads = true }, tid, .thread_upsert, t_json);
            }
            return .{ .codec = .json, .body = t_json };
        }

        if (std.mem.eql(u8, method, "thread.delete")) {
            const P = struct { ThreadID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ThreadID.len == 0) return error.InvalidParams;
            // A live writer lease also counts: the run of another client's turn may not be in SQLite yet.
            if (self.thread_leases.contains(p.value.ThreadID)) return error.ThreadRunning;
            try self.store.deleteThread(p.value.ThreadID);
            @import("../cua/driver_mcp.zig").closeSession(p.value.ThreadID);
            self.pty.closeThreadTerminals(p.value.ThreadID);
            deleteThreadLockFile(a, self.data_dir, p.value.ThreadID);
            const seq = try self.store.emitEvent("ThreadDeleted", "host", p.value.ThreadID, "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(seq, .{ .threads = true }, p.value.ThreadID, .event_meta, p.value.ThreadID);
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }

        if (std.mem.eql(u8, method, "thread.rename")) {
            const P = struct { ThreadID: []const u8 = "", Title: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ThreadID.len == 0) return error.InvalidParams;
            const updated = try self.setThreadTitleCasLocked(p.value.ThreadID, p.value.Title, "");
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "thread.config") or std.mem.eql(u8, method, "thread.mode")) {
            const P = struct {
                ThreadID: []const u8 = "",
                Runtime: ?[]const u8 = null,
                Model: ?[]const u8 = null,
                Effort: ?[]const u8 = null,
                PermissionMode: ?[]const u8 = null,
                ServiceTier: ?[]const u8 = null,
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const raw = (try self.store.getThreadJsonAlloc(p.value.ThreadID)) orelse return error.NotFound;
            defer a.free(raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const arena = parsed.arena.allocator();
            const prev_model = jsonGetStr(parsed.value.object, "Model");
            const prev_effort = jsonGetStr(parsed.value.object, "Effort");
            const prev_rt = jsonGetStr(parsed.value.object, "Runtime");
            const prev_perm = jsonGetStr(parsed.value.object, "PermissionMode");
            const requested_rt = std.mem.trim(u8, p.value.Runtime orelse "", " \t\r\n");
            const next_rt = if (requested_rt.len == 0) prev_rt else requested_rt;
            const switching = !std.mem.eql(u8, prev_rt, next_rt);
            if (switching and discover.findSpec(next_rt) == null) return error.InvalidRuntimeId;
            const permission = try permissionChange(a, self.settings_json, next_rt, switching, prev_perm, p.value.PermissionMode);
            if (switching) {
                const prev_pid = jsonGetStr(parsed.value.object, "ProviderID");
                var rs: std.json.ObjectMap = if (parsed.value.object.get("RuntimeSessions")) |v| (if (v == .object) v.object else .empty) else .empty;
                if (prev_pid.len > 0 and prev_rt.len > 0) {
                    const prev_rt_dup = try arena.dupe(u8, prev_rt);
                    try rs.put(arena, prev_rt_dup, .{ .string = try arena.dupe(u8, prev_pid) });
                    try parsed.value.object.put(arena, "RuntimeSessions", .{ .object = rs });
                    // Seed departure watermark if not yet recorded (handles pre-existing sessions).
                    var seqs: std.json.ObjectMap = if (parsed.value.object.get("RuntimeSessionSeqs")) |v| (if (v == .object) v.object else .empty) else .empty;
                    if (seqs.get(prev_rt) == null) {
                        const max_seq = self.store.nextTimelineSeq(p.value.ThreadID) - 1;
                        if (max_seq > 0) {
                            try seqs.put(arena, prev_rt_dup, .{ .integer = max_seq });
                            try parsed.value.object.put(arena, "RuntimeSessionSeqs", .{ .object = seqs });
                        }
                    }
                }
                if (prev_rt.len > 0) {
                    try parsed.value.object.put(arena, "PendingHandoffFrom", .{ .string = try arena.dupe(u8, prev_rt) });
                }
                const restored = jsonGetStr(rs, next_rt);
                try parsed.value.object.put(arena, "ProviderID", .{ .string = try arena.dupe(u8, restored) });
                try parsed.value.object.put(arena, "Runtime", .{ .string = try arena.dupe(u8, next_rt) });
            }
            if (p.value.Model) |v| try parsed.value.object.put(arena, "Model", .{ .string = try arena.dupe(u8, v) });
            const model = jsonGetStr(parsed.value.object, "Model");
            const rt = jsonGetStr(parsed.value.object, "Runtime");
            if (p.value.Effort != null or (effort_levels.isPersistent(prev_effort) and (p.value.Model != null or p.value.Runtime != null))) {
                const level = p.value.Effort orelse effort_levels.inherited(prev_model, model, prev_effort);
                const resolved = try effort_levels.resolve(a, self.probe_json, rt, model, level);
                try parsed.value.object.put(arena, "Effort", .{ .string = try arena.dupe(u8, resolved) });
                if (model.len > 0 and rt.len > 0) {
                    var saved: std.json.ObjectMap = if (parsed.value.object.get("ModelEfforts")) |v| (if (v == .object) v.object else .empty) else .empty;
                    const key = try std.fmt.allocPrint(arena, "{s}/{s}", .{ rt, model });
                    try saved.put(arena, std.ascii.lowerString(key, key), .{ .string = resolved });
                    try parsed.value.object.put(arena, "ModelEfforts", .{ .object = saved });
                }
            }
            if (permission) |v| try parsed.value.object.put(arena, "PermissionMode", .{ .string = v });
            if (p.value.ServiceTier) |v| try parsed.value.object.put(arena, "ServiceTier", .{ .string = try arena.dupe(u8, v) });
            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            try self.store.updateThreadJson(p.value.ThreadID, updated);
            const seq = try self.store.emitEvent("ThreadConfigChanged", "host", p.value.ThreadID, "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(seq, .{ .threads = true }, p.value.ThreadID, .thread_upsert, updated);
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "thread.archive") or std.mem.eql(u8, method, "thread.unarchive")) {
            const P = struct { ThreadID: []const u8 = "", Mode: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const is_arch = std.mem.eql(u8, method, "thread.archive");
            const raw = (try self.store.getThreadJsonAlloc(p.value.ThreadID)) orelse return error.NotFound;
            defer a.free(raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const arena = parsed.arena.allocator();
            try parsed.value.object.put(arena, "Archived", .{ .bool = is_arch });
            try parsed.value.object.put(arena, "StorageTier", .{ .string = if (is_arch) "archived" else "hot" });
            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            try self.store.updateThreadJson(p.value.ThreadID, updated);
            _ = try self.store.emitEvent("ThreadUpdated", "core", p.value.ThreadID, "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            if (is_arch) {
                defer a.free(updated);
                return .{ .codec = .json, .body = try std.fmt.allocPrint(a, "{{\"thread\":{s}}}", .{updated}) };
            }
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "draft.save")) {
            const P = struct { ThreadID: []const u8 = "", Text: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const raw = (try self.store.getThreadJsonAlloc(p.value.ThreadID)) orelse return error.NotFound;
            defer a.free(raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const arena = parsed.arena.allocator();
            try parsed.value.object.put(arena, "Draft", .{ .string = try arena.dupe(u8, p.value.Text) });
            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            try self.store.updateThreadJson(p.value.ThreadID, updated);
            // The event wakes "events" waiters so other clients refresh the thread draft.
            _ = try self.store.emitEvent("DraftSaved", "host", p.value.ThreadID, "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "run.steer")) {
            const P = struct {
                WorkspaceToken: []const u8 = "",
                RunID: []const u8 = "",
                ThreadID: []const u8 = "",
                Text: []const u8 = "",
                AskReply: ?shared.protocol.QuestionReply = null,
                Attachments: ?[]const shared.protocol.Attachment = null,
                Skills: ?[]const shared.protocol.SkillInvocation = null,
                Delegations: ?[]const shared.protocol.AgentMention = null,
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const norm_atts = try self.normalizeAttachmentsAlloc(p.value.Attachments orelse &.{});
            defer freeOwnedAttachments(a, norm_atts);
            const trimmed_text = std.mem.trim(u8, p.value.Text, " \t\r\n");
            if (trimmed_text.len == 0 and norm_atts.len == 0) return error.InvalidParams;

            // Resolve active thread & run ID — NEVER spawn a second concurrent writer on run.steer!
            var target_thread: []const u8 = p.value.ThreadID;
            var target_run_buf: ?[]u8 = null;
            defer if (target_run_buf) |b| a.free(b);
            var target_run_id: []const u8 = p.value.RunID;

            if (target_thread.len == 0 and target_run_id.len > 0) {
                if (try self.store.getRunJsonAlloc(target_run_id)) |rraw| {
                    target_run_buf = rraw;
                    if (std.json.parseFromSlice(std.json.Value, a, rraw, .{})) |rp| {
                        defer rp.deinit();
                        if (rp.value == .object) {
                            const tid = jsonGetStr(rp.value.object, "ThreadID");
                            if (tid.len > 0) target_thread = try a.dupe(u8, tid);
                        }
                    } else |_| {}
                }
            }
            defer if (target_thread.len > 0 and target_thread.ptr != p.value.ThreadID.ptr) a.free(target_thread);
            if (target_thread.len == 0) return error.Conflict;

            const lease = self.thread_leases.get(target_thread) orelse return error.Conflict;
            if (!std.mem.eql(u8, lease.binding(), p.value.WorkspaceToken)) return error.StaleWorkspaceBinding;
            if (lease.cancelling) return error.Conflict;
            if (target_run_id.len > 0 and !std.mem.eql(u8, target_run_id, lease.run_id)) return error.Conflict;
            target_run_id = lease.run_id;

            const skills = if (p.value.Skills) |items| items.len > 0 else false;
            const delegations = if (p.value.Delegations) |items| items.len > 0 else false;
            const sent = try self.deliverSteerLocked(target_thread, lease, null, p.value.Text, norm_atts, skills or delegations);
            defer a.free(sent.id);
            const user_seq = sent.seq;
            const steer_eid = sent.id;

            const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
            defer a.free(iso_now);
            if (try self.store.getThreadJsonAlloc(target_thread)) |t_raw| {
                defer a.free(t_raw);
                if (std.json.parseFromSlice(std.json.Value, a, t_raw, .{})) |t_parsed| {
                    defer t_parsed.deinit();
                    if (t_parsed.value == .object) {
                        var obj = t_parsed.value.object;
                        const t_arena = t_parsed.arena.allocator();
                        obj.put(t_arena, "LastActiveAt", .{ .string = t_arena.dupe(u8, iso_now) catch "" }) catch {};
                        if (std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obj }, .{})) |updated_t| {
                            defer a.free(updated_t);
                            self.store.updateThreadJson(target_thread, updated_t) catch {};
                        } else |_| {}
                    }
                } else |_| {}
            }
            var urb: shared.json_raw.RawBuilder = .{};
            defer urb.deinit(a);
            var uf = true;
            try urb.beginObject(a);
            try urb.fieldString(a, &uf, "ID", steer_eid);
            try urb.fieldString(a, &uf, "ThreadID", target_thread);
            try urb.fieldString(a, &uf, "RunID", target_run_id);
            if (lease.runtime.len > 0) try urb.fieldString(a, &uf, "Runtime", lease.runtime);
            try urb.fieldInt(a, &uf, "Seq", user_seq);
            try urb.fieldString(a, &uf, "Kind", "steer");
            try urb.fieldString(a, &uf, "Text", p.value.Text);
            try appendAskReply(a, &urb, &uf, p.value.AskReply);
            try appendAttachmentsField(a, &urb, &uf, norm_atts);
            try urb.fieldString(a, &uf, "Status", "acknowledged");
            try urb.fieldString(a, &uf, "StartedAt", iso_now);
            try urb.endObject(a);
            try self.store.upsertTimelineEntry(steer_eid, target_thread, target_run_id, user_seq, urb.bytes());
            const ev_seq = try self.store.emitEvent("EntryUpdated", "steer", target_thread, target_run_id, @as(i64, @intCast(lease.epoch)), user_seq);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(ev_seq, .{ .threads = true, .timeline = true }, target_thread, .entry_upsert, urb.bytes());

            const run_raw = (try self.store.getRunJsonAlloc(target_run_id)) orelse try a.dupe(u8, "{}");
            return .{ .codec = .json, .body = run_raw };
        }

        if (std.mem.eql(u8, method, "run.send")) {
            const P = struct {
                RunID: []const u8 = "",
                ThreadID: []const u8 = "",
                Text: []const u8 = "",
                AskReply: ?shared.protocol.QuestionReply = null,
                Attachments: ?[]const shared.protocol.Attachment = null,
                Skills: ?[]const shared.protocol.SkillInvocation = null,
                Delegations: ?[]const shared.protocol.AgentMention = null,
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const norm_atts = try self.normalizeAttachmentsAlloc(p.value.Attachments orelse &.{});
            defer freeOwnedAttachments(a, norm_atts);
            const has_skills = if (p.value.Skills) |sk| sk.len > 0 else false;
            const has_delegations = if (p.value.Delegations) |dl| dl.len > 0 else false;
            if (p.value.ThreadID.len == 0 or (std.mem.trim(u8, p.value.Text, " \t\r\n").len == 0 and norm_atts.len == 0 and !has_skills and !has_delegations)) {
                return error.InvalidParams;
            }

            const t_raw = (try self.store.getThreadJsonAlloc(p.value.ThreadID)) orelse return error.NotFound;
            defer a.free(t_raw);
            var t_parsed = try std.json.parseFromSlice(std.json.Value, a, t_raw, .{});
            defer t_parsed.deinit();
            if (t_parsed.value != .object) return error.InvalidState;
            const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
            defer a.free(iso_now);

            // Clear Draft & bump LastActiveAt (preserve Title set at thread.create / thread.generate_title, matching Go!)
            const t_arena = t_parsed.arena.allocator();
            try t_parsed.value.object.put(t_arena, "Draft", .{ .string = "" });
            try t_parsed.value.object.put(t_arena, "LastActiveAt", .{ .string = try t_arena.dupe(u8, iso_now) });
            const updated_thread = try std.json.Stringify.valueAlloc(a, t_parsed.value, .{});
            defer a.free(updated_thread);
            try self.store.updateThreadJson(p.value.ThreadID, updated_thread);

            var rnd: [12]u8 = undefined;
            std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x55);
            const run_id = std.fmt.bytesToHex(rnd, .lower);

            if (try self.advanceThreadQueueLocked(p.value.ThreadID) == .busy) {
                const q = try self.queueRunLocked(p.value.ThreadID, t_parsed.value.object, &run_id, p.value.Text, norm_atts, iso_now, .{ .ask_reply = p.value.AskReply });
                self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                self.broadcastDelta(q.seq, .{ .runs = true, .threads = true }, p.value.ThreadID, .run_upsert, q.raw);
                return .{ .codec = .json, .body = q.raw };
            }

            const run_json = try self.startRunImmediateLocked(p.value.ThreadID, &run_id, p.value.Text, norm_atts, iso_now, null, p.value.AskReply);
            return .{ .codec = .json, .body = run_json };
        }

        if (std.mem.eql(u8, method, "run.cancel")) {
            const P = struct { RunID: []const u8 = "", TaskID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.RunID.len == 0) return .{ .codec = .json, .body = try a.dupe(u8, "{}") };

            if (try self.store.getRunJsonAlloc(p.value.RunID)) |rraw| {
                defer a.free(rraw);
                var parsed = try std.json.parseFromSlice(std.json.Value, a, rraw, .{});
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const arena = parsed.arena.allocator();
                    const tid = jsonGetStr(parsed.value.object, "ThreadID");
                    const cur_state = jsonGetStr(parsed.value.object, "State");

                    // Already terminal -> idempotent return
                    if (std.mem.eql(u8, cur_state, "completed") or std.mem.eql(u8, cur_state, "failed") or std.mem.eql(u8, cur_state, "cancelled") or std.mem.eql(u8, cur_state, "interrupted")) {
                        return .{ .codec = .json, .body = try a.dupe(u8, rraw) };
                    }

                    // Queued run -> cancel immediately without touching active writer!
                    if (std.mem.eql(u8, cur_state, "queued")) {
                        if (self.isPromotingLocked(tid, p.value.RunID)) return error.Conflict;
                        try parsed.value.object.put(arena, "State", .{ .string = "cancelled" });
                        const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
                        try self.store.updateRunJson(p.value.RunID, "cancelled", updated);
                        const ev_seq = try self.store.emitEvent("RunFinished", "core", tid, p.value.RunID, 0, null);
                        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                        self.broadcastDelta(ev_seq, .{ .runs = true }, tid, .run_upsert, updated);
                        task_life.onRunEndedLocked(self, p.value.RunID);
                        return .{ .codec = .json, .body = updated };
                    }

                    // Active run: check whether a live worker owns this thread lease.
                    if (self.thread_leases.getPtr(tid)) |lease| {
                        if (lease.has_live_worker and std.mem.eql(u8, lease.run_id, p.value.RunID)) {
                            // Repeated clicks must not signal the same child more than once.
                            if (lease.cancelling and std.mem.eql(u8, cur_state, "cancelling")) {
                                return .{ .codec = .json, .body = try a.dupe(u8, rraw) };
                            }
                            // Mark `cancelling` and KEEP the thread lease held until the child process exits & reaps!
                            lease.cancelling = true;
                            self.cancelActiveRun(p.value.RunID);
                            try parsed.value.object.put(arena, "State", .{ .string = "cancelling" });
                            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
                            try self.store.updateRunJson(p.value.RunID, "cancelling", updated);
                            const ev_seq = try self.store.emitEvent("RunCancelling", "core", tid, p.value.RunID, @as(i64, @intCast(lease.epoch)), null);
                            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                            self.broadcastDelta(ev_seq, .{ .runs = true }, tid, .run_upsert, updated);
                            return .{ .codec = .json, .body = updated };
                        }
                    }

                    // Non-live (:memory: test or orphaned run): finalize `cancelled`, release lease, and drain queue!
                    self.cancelActiveRun(p.value.RunID);
                    defer self.forgetCancellation(p.value.RunID);
                    try parsed.value.object.put(arena, "State", .{ .string = "cancelled" });
                    const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
                    try self.store.updateRunJson(p.value.RunID, "cancelled", updated);
                    if (self.thread_leases.get(tid)) |l| {
                        if (std.mem.eql(u8, l.run_id, p.value.RunID)) {
                            _ = self.releaseThreadLeaseLocked(tid, p.value.RunID, l.epoch);
                        }
                    }
                    const ev_seq = try self.store.emitEvent("RunFinished", "core", tid, p.value.RunID, 1, null);
                    self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                    self.broadcastDelta(ev_seq, .{ .runs = true }, tid, .run_upsert, updated);
                    task_life.onRunEndedLocked(self, p.value.RunID);
                    self.drainThreadQueueLocked(tid);
                    return .{ .codec = .json, .body = updated };
                }
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "{}") };
        }

        if (std.mem.eql(u8, method, "run.edit")) {
            const P = struct {
                RunID: []const u8 = "",
                Text: []const u8 = "",
                Attachments: ?[]const shared.protocol.Attachment = null,
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.RunID.len == 0) return error.InvalidParams;
            const rraw = (try self.store.getRunJsonAlloc(p.value.RunID)) orelse return error.NotFound;
            defer a.free(rraw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, rraw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const cur_state = jsonGetStr(parsed.value.object, "State");
            if (!std.mem.eql(u8, cur_state, "queued")) return error.Conflict;
            if (parsed.value.object.contains("BotID")) return error.Conflict;
            const tid = jsonGetStr(parsed.value.object, "ThreadID");
            if (self.isPromotingLocked(tid, p.value.RunID)) return error.Conflict;
            const arena = parsed.arena.allocator();

            const has_skills = if (parsed.value.object.get("Skills")) |v| (v == .array and v.array.items.len > 0) else false;
            const has_delegations = if (parsed.value.object.get("Delegations")) |v| (v == .array and v.array.items.len > 0) else false;
            var has_atts = if (parsed.value.object.get("Attachments")) |av| (av == .array and av.array.items.len > 0) else false;

            if (p.value.Attachments) |raw_atts| {
                const norm_atts = try self.normalizeAttachmentsAlloc(raw_atts);
                defer freeOwnedAttachments(a, norm_atts);
                has_atts = norm_atts.len > 0;
                if (norm_atts.len == 0) {
                    _ = parsed.value.object.swapRemove("Attachments");
                } else {
                    var arr = std.json.Array.init(arena);
                    for (norm_atts) |att| {
                        var obj: std.json.ObjectMap = .empty;
                        if (att.id.len > 0) try obj.put(arena, "id", .{ .string = try arena.dupe(u8, att.id) });
                        try obj.put(arena, "name", .{ .string = try arena.dupe(u8, att.name) });
                        try obj.put(arena, "path", .{ .string = try arena.dupe(u8, att.path) });
                        if (att.mime_type.len > 0) try obj.put(arena, "mimeType", .{ .string = try arena.dupe(u8, att.mime_type) });
                        if (att.size_bytes > 0) try obj.put(arena, "sizeBytes", .{ .integer = att.size_bytes });
                        try arr.append(.{ .object = obj });
                    }
                    try parsed.value.object.put(arena, "Attachments", .{ .array = arr });
                }
            }

            if (std.mem.trim(u8, p.value.Text, " \t\r\n").len == 0 and !has_atts and !has_skills and !has_delegations) {
                return error.InvalidParams;
            }
            try parsed.value.object.put(arena, "Input", .{ .string = try arena.dupe(u8, p.value.Text) });
            // An edited queue item is now a manually composed message.
            _ = parsed.value.object.orderedRemove("AskReply");
            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            try self.store.updateRunJson(p.value.RunID, "queued", updated);
            const ev_seq = try self.store.emitEvent("RunUpdated", "core", tid, p.value.RunID, 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(ev_seq, .{ .runs = true }, tid, .run_upsert, updated);
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "run.promote")) {
            const P = struct { RunID: []const u8 = "", Mode: []const u8 = "", ActiveRunID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.RunID.len == 0) return error.InvalidParams;
            const rraw = (try self.store.getRunJsonAlloc(p.value.RunID)) orelse return error.NotFound;
            defer a.free(rraw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, rraw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const cur_state = jsonGetStr(parsed.value.object, "State");
            if (!std.mem.eql(u8, cur_state, "queued")) return error.Conflict;
            const tid = jsonGetStr(parsed.value.object, "ThreadID");
            if (self.isPromotingLocked(tid, p.value.RunID)) return error.Conflict;
            const q_text = jsonGetStr(parsed.value.object, "Input");
            const mode: []const u8 = if (p.value.Mode.len > 0) p.value.Mode else blk: {
                if (parsed.value.object.contains("BotID")) break :blk "front";
                if (self.thread_leases.get(tid)) |lease| {
                    if (!lease.cancelling and self.canSteerRun(lease.run_id)) break :blk "steer";
                }
                break :blk "front";
            };

            if (std.mem.eql(u8, mode, "steer")) {
                if (parsed.value.object.contains("BotID")) return error.Conflict;
                const lease = self.thread_leases.get(tid) orelse return error.Conflict;
                if (lease.cancelling) return error.Conflict;
                if (p.value.ActiveRunID.len > 0 and !std.mem.eql(u8, p.value.ActiveRunID, lease.run_id)) return error.Conflict;
                const q_atts = try parseAttachmentsFromJsonValueAlloc(a, parsed.value.object.get("Attachments"));
                defer freeOwnedAttachments(a, q_atts);
                const skills = if (parsed.value.object.get("Skills")) |v| v == .array and v.array.items.len > 0 else false;
                const delegations = if (parsed.value.object.get("Delegations")) |v| v == .array and v.array.items.len > 0 else false;
                const sent = try self.deliverSteerLocked(tid, lease, p.value.RunID, q_text, q_atts, skills or delegations);
                defer a.free(sent.id);
                const user_seq = sent.seq;
                const steer_eid = sent.id;

                const arena = parsed.arena.allocator();
                try parsed.value.object.put(arena, "State", .{ .string = "cancelled" });
                const updated_q = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
                defer a.free(updated_q);
                try self.store.updateRunJson(p.value.RunID, "cancelled", updated_q);

                const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
                defer a.free(iso_now);
                var urb: shared.json_raw.RawBuilder = .{};
                defer urb.deinit(a);
                var uf = true;
                try urb.beginObject(a);
                try urb.fieldString(a, &uf, "ID", steer_eid);
                try urb.fieldString(a, &uf, "ThreadID", tid);
                try urb.fieldString(a, &uf, "RunID", lease.run_id);
                if (lease.runtime.len > 0) try urb.fieldString(a, &uf, "Runtime", lease.runtime);
                try urb.fieldInt(a, &uf, "Seq", user_seq);
                try urb.fieldString(a, &uf, "Kind", "steer");
                try urb.fieldString(a, &uf, "Text", q_text);
                try appendAskReply(a, &urb, &uf, queuedAskReply(arena, parsed.value.object));
                try appendAttachmentsField(a, &urb, &uf, q_atts);
                try urb.fieldString(a, &uf, "Status", "acknowledged");
                try urb.fieldString(a, &uf, "StartedAt", iso_now);
                try urb.endObject(a);
                try self.store.upsertTimelineEntry(steer_eid, tid, lease.run_id, user_seq, urb.bytes());
                const ev_seq1 = try self.store.emitEvent("RunUpdated", "steer", tid, p.value.RunID, @as(i64, @intCast(lease.epoch)), null);
                const ev_seq2 = try self.store.emitEvent("EntryUpdated", "steer", tid, lease.run_id, @as(i64, @intCast(lease.epoch)), user_seq);
                self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                self.broadcastDelta(ev_seq1, .{ .runs = true }, tid, .run_upsert, updated_q);
                self.broadcastDelta(ev_seq2, .{ .timeline = true }, tid, .entry_upsert, urb.bytes());
                return .{ .codec = .json, .body = try std.fmt.allocPrint(a, "{{\"Mode\":\"steer\",\"RunID\":\"{s}\",\"SteerID\":\"{s}\"}}", .{ p.value.RunID, steer_eid }) };
            }

            if (std.mem.eql(u8, mode, "front") or std.mem.eql(u8, mode, "interrupt_and_run")) {
                const min_ord = self.store.minQueuedOrdinal(tid);
                try self.store.updateRunOrdinal(p.value.RunID, min_ord - 1);
                var interrupted_owned: ?[]u8 = null;
                defer if (interrupted_owned) |b| a.free(b);
                if (std.mem.eql(u8, mode, "interrupt_and_run")) {
                    if (self.thread_leases.getPtr(tid)) |lease| {
                        interrupted_owned = try a.dupe(u8, lease.run_id);
                        if (lease.has_live_worker) {
                            lease.cancelling = true;
                            self.cancelActiveRun(lease.run_id);
                            if (try self.store.getRunJsonAlloc(lease.run_id)) |araw| {
                                defer a.free(araw);
                                if (std.json.parseFromSlice(std.json.Value, a, araw, .{})) |ap_in| {
                                    var ap = ap_in;
                                    defer ap.deinit();
                                    if (ap.value == .object) {
                                        try ap.value.object.put(ap.arena.allocator(), "State", .{ .string = "cancelling" });
                                        const upd_a = try std.json.Stringify.valueAlloc(a, ap.value, .{});
                                        defer a.free(upd_a);
                                        try self.store.updateRunJson(lease.run_id, "cancelling", upd_a);
                                    }
                                } else |_| {}
                            }
                        } else {
                            // Non-live lease (:memory: test): finalize cancelled and immediately start promoted run.
                            const old_id = interrupted_owned.?;
                            const old_epoch = lease.epoch;
                            self.cancelActiveRun(old_id);
                            defer self.forgetCancellation(old_id);
                            if (try self.store.getRunJsonAlloc(old_id)) |araw| {
                                defer a.free(araw);
                                if (std.json.parseFromSlice(std.json.Value, a, araw, .{})) |ap_in| {
                                    var ap = ap_in;
                                    defer ap.deinit();
                                    if (ap.value == .object) {
                                        try ap.value.object.put(ap.arena.allocator(), "State", .{ .string = "cancelled" });
                                        const upd_a = try std.json.Stringify.valueAlloc(a, ap.value, .{});
                                        defer a.free(upd_a);
                                        try self.store.updateRunJson(old_id, "cancelled", upd_a);
                                    }
                                } else |_| {}
                            }
                            _ = self.releaseThreadLeaseLocked(tid, old_id, old_epoch);
                            self.drainThreadQueueLocked(tid);
                        }
                    }
                }
                const interrupted_id = interrupted_owned orelse "";
                const ev_seq = try self.store.emitEvent("RunPromoted", "core", tid, p.value.RunID, 0, null);
                self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                self.broadcastDelta(ev_seq, .{ .runs = true }, tid, .run_upsert, rraw);
                return .{ .codec = .json, .body = try std.fmt.allocPrint(a, "{{\"Mode\":\"{s}\",\"RunID\":\"{s}\",\"InterruptedRunID\":\"{s}\"}}", .{ mode, p.value.RunID, interrupted_id }) };
            }
            return error.InvalidParams;
        }

        if (std.mem.eql(u8, method, "run.reorder")) {
            const P = struct {
                ThreadID: []const u8 = "",
                RunIDs: []const []const u8 = &.{},
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ThreadID.len == 0 or p.value.RunIDs.len == 0) return error.InvalidParams;
            const count = try self.store.reorderQueuedRuns(a, p.value.ThreadID, p.value.RunIDs);
            const ev_seq = try self.store.emitEvent("RunReordered", "core", p.value.ThreadID, p.value.RunIDs[0], 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            const meta = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Count\":{d}}}", .{ p.value.ThreadID, count });
            defer a.free(meta);
            self.broadcastDelta(ev_seq, .{ .runs = true }, p.value.ThreadID, .event_meta, meta);
            return .{ .codec = .json, .body = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Count\":{d}}}", .{ p.value.ThreadID, count }) };
        }

        if (std.mem.eql(u8, method, "run.reconcile")) {
            const P = struct { RunID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.RunID.len == 0) return .{ .codec = .json, .body = try a.dupe(u8, "{}") };
            const rraw = (try self.store.getRunJsonAlloc(p.value.RunID)) orelse return error.NotFound;
            defer a.free(rraw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, rraw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const tid = jsonGetStr(parsed.value.object, "ThreadID");
            if (self.thread_leases.get(tid)) |lease| {
                if (lease.has_live_worker and std.mem.eql(u8, lease.run_id, p.value.RunID)) return error.Conflict;
                _ = self.releaseThreadLeaseLocked(tid, p.value.RunID, lease.epoch);
            }
            try parsed.value.object.put(parsed.arena.allocator(), "State", .{ .string = "interrupted" });
            const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            try self.store.updateRunJson(p.value.RunID, "interrupted", updated);
            const ev_seq = try self.store.emitEvent("RunFinished", "core", tid, p.value.RunID, 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(ev_seq, .{ .runs = true }, tid, .run_upsert, updated);
            self.drainThreadQueueLocked(tid);
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "settings.get")) {
            return .{ .codec = .json, .body = try self.settingsStateWithAuthJsonAlloc() };
        }

        if (std.mem.eql(u8, method, "settings.save")) {
            a.free(try config_store.edits.save(self, method, params_json));
            return .{ .codec = .json, .body = try self.settingsStateWithAuthJsonAlloc() };
        }
        if (config_store.edits.isMutation(method)) {
            return .{ .codec = .json, .body = try config_store.edits.save(self, method, params_json) };
        }
        if (std.mem.eql(u8, method, "project.settings.get") or std.mem.eql(u8, method, "project.settings.save") or std.mem.eql(u8, method, "project.settings.reset")) {
            return .{ .codec = .json, .body = try config_store.edits.project(self, method, params_json) };
        }
        if (std.mem.eql(u8, method, "sandbox.config.save")) {
            const clean_cfg = try sandbox.validateConfigForSaveAlloc(a, params_json, true);
            defer a.free(clean_cfg);
            try config_store.edits.replaceSection(self, "sandbox", clean_cfg);
            return .{ .codec = .json, .body = try sandbox.capabilitiesJsonAlloc(a, clean_cfg, true) };
        }
        if (std.mem.eql(u8, method, "extensions.save")) {
            const res = try ext.saveSettingsForProjectsAlloc(a, self.data_dir, null, params_json, try self.store.cachedProjects());
            if (self.extensions_settings_json) |old| a.free(old);
            self.extensions_settings_json = res.settings_json;
            return .{ .codec = .json, .body = res.state_json };
        }
        if (std.mem.eql(u8, method, "extensions.skill.create")) {
            const res = try ext.createSkillAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json);
            if (self.extensions_settings_json) |old| a.free(old);
            self.extensions_settings_json = res.settings_json;
            return .{ .codec = .json, .body = res.state_json };
        }
        if (std.mem.eql(u8, method, "extensions.skill.read")) {
            return .{ .codec = .json, .body = try ext.readSkillContentJsonAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json) };
        }
        if (std.mem.eql(u8, method, "extensions.skill.save_content")) {
            return .{ .codec = .json, .body = try ext.saveSkillContentJsonAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json) };
        }
        if (std.mem.eql(u8, method, "extensions.skill.delete")) {
            const res = try ext.deleteSkillAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json);
            if (self.extensions_settings_json) |old| a.free(old);
            self.extensions_settings_json = res.settings_json;
            return .{ .codec = .json, .body = res.state_json };
        }
        if (std.mem.eql(u8, method, "extensions.skill.import")) {
            const res = try ext.importSkillAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json);
            if (self.extensions_settings_json) |old| a.free(old);
            self.extensions_settings_json = res.settings_json;
            return .{ .codec = .json, .body = res.state_json };
        }
        if (std.mem.eql(u8, method, "extensions.mcp.import_json")) {
            const res = try ext.importMcpJsonAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json);
            if (self.extensions_settings_json) |old| a.free(old);
            self.extensions_settings_json = res.settings_json;
            return .{ .codec = .json, .body = res.state_json };
        }
        if (std.mem.eql(u8, method, "extensions.plugin.import")) {
            const res = try ext.importPluginAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json);
            if (self.extensions_settings_json) |old| a.free(old);
            self.extensions_settings_json = res.settings_json;
            return .{ .codec = .json, .body = res.state_json };
        }
        if (std.mem.eql(u8, method, "extensions.plugin.reload")) {
            return .{ .codec = .json, .body = try ext.getStateJsonAlloc(a, self.data_dir, self.extensions_settings_json, null, "{\"include_host\":true}") };
        }

        // Computer Automation (cua-driver mutations; read/probe/check_update run unlocked above)
        if (std.mem.eql(u8, method, "computer.set_enabled") or std.mem.eql(u8, method, "computer.set_config")) {
            const ex = try cua.extractConfigAlloc(a, self.settings_json);
            defer ex.deinit(a);
            var next_cfg = ex.cfg;
            var new_driver_path: ?[]u8 = null;
            defer if (new_driver_path) |dp| a.free(dp);

            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') {
                if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        const o = parsed.value.object;
                        if (o.get("enabled")) |v| if (v == .bool) {
                            next_cfg.enabled = v.bool;
                        };
                        if (o.get("disable_auto_check")) |v| if (v == .bool) {
                            next_cfg.disable_auto_check = v.bool;
                        };
                        if (o.get("driver_path")) |v| if (v == .string) {
                            new_driver_path = try a.dupe(u8, std.mem.trim(u8, v.string, " \t\r\n"));
                            next_cfg.driver_path = new_driver_path.?;
                        };
                    }
                } else |_| {}
            }
            const clean_cfg_json = try cua.configToJsonAlloc(a, next_cfg);
            defer a.free(clean_cfg_json);
            try config_store.edits.replaceSection(self, "computer_use", clean_cfg_json);
            if (!next_cfg.enabled or !std.mem.eql(u8, ex.cfg.driver_path, next_cfg.driver_path)) {
                @import("../cua/driver_mcp.zig").closeAll();
            }
            if (next_cfg.enabled and !ex.cfg.enabled) {
                @import("../runtime/warm_pool.zig").resetComputerUseHints();
            }
            return .{ .codec = .json, .body = try cua.stateJsonAlloc(a, next_cfg) };
        }

        // E2EE Remote Access (Kephal Relay mutations; relay.status/ping run unlocked above)
        if (std.mem.eql(u8, method, "relay.config")) {
            const res = try self.relay_mgr.updateConfigPersistAlloc(a, params_json, self, persistRelay);
            defer a.free(res.clean_config_json);
            return .{ .codec = .json, .body = res.status_json };
        }
        if (std.mem.eql(u8, method, "relay.pair.start")) {
            return .{ .codec = .json, .body = try self.relay_mgr.startPairingAlloc(a, params_json) };
        }
        if (std.mem.eql(u8, method, "relay.pair.cancel")) {
            return .{ .codec = .json, .body = try self.relay_mgr.cancelPairingAlloc(a) };
        }
        if (std.mem.eql(u8, method, "relay.invite.create")) {
            return .{ .codec = .json, .body = try self.relay_mgr.createDirectInviteAlloc(a, params_json) };
        }
        if (std.mem.eql(u8, method, "relay.peer.revoke")) {
            return .{ .codec = .json, .body = try self.relay_mgr.revokePeerAlloc(a, params_json) };
        }
        if (std.mem.eql(u8, method, "relay.client.pair")) {
            return .{ .codec = .json, .body = try self.relay_mgr.clientPairAlloc(a, params_json) };
        }
        if (std.mem.eql(u8, method, "relay.client.disconnect")) {
            return .{ .codec = .json, .body = try self.relay_mgr.clientDisconnectAlloc(a) };
        }
        if (std.mem.eql(u8, method, "relay.client.remove")) {
            return .{ .codec = .json, .body = try self.relay_mgr.clientRemoveHostAlloc(a, params_json) };
        }

        if (std.mem.eql(u8, method, "file.save")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "", Text: []const u8 = "", Digest: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const root_dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse return error.WorkspaceNotFound;
            defer a.free(root_dir);
            try self.pty.requireDirectory(root_dir);
            const new_dig = try workspace.saveFileChecked(a, root_dir, p.value.Path, p.value.Digest, p.value.Text);
            _ = self.store.emitEvent("FileSaved", "core", p.value.ThreadID, "", 0, null) catch {};
            task_life.staleForThreadLocked(self, p.value.ThreadID);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "Path", p.value.Path);
            try rb.fieldString(a, &f, "Text", p.value.Text);
            try rb.fieldString(a, &f, "Digest", &new_dig);
            try rb.fieldBool(a, &f, "Binary", false);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }

        if (std.mem.eql(u8, method, "file.delete")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const root_dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse return error.WorkspaceNotFound;
            defer a.free(root_dir);
            try self.pty.requireDirectory(root_dir);
            try workspace.deletePathJailed(a, root_dir, p.value.Path);
            _ = self.store.emitEvent("FileDeleted", "core", p.value.ThreadID, "", 0, null) catch {};
            task_life.staleForThreadLocked(self, p.value.ThreadID);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "Path", p.value.Path);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }

        // Runs under actor_mu, so no work can start between the idle check and the stop.
        if (std.mem.eql(u8, method, "daemon.prepare_restart")) {
            if (self.activeJobCount() != 0) return error.DaemonBusy;
            self.draining.store(true, .release);
            self.stopping.store(true, .release);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }

        if (std.mem.eql(u8, method, "shutdown")) {
            if (params_json.len != 0 and !std.mem.eql(u8, params_json, "null")) {
                const opts = try shared.protocol.parse(struct { if_idle: bool = false }, a, params_json);
                defer opts.deinit();
                if (opts.value.if_idle) {
                    var temp = std.heap.ArenaAllocator.init(a);
                    defer temp.deinit();
                    if (self.activeJobCount() != 0 or self.activeClientCount() > 1 or
                        try @import("../bot/routines.zig").earliest(temp.allocator(), &self.store) != 0)
                        return .{ .codec = .json, .body = try a.dupe(u8, "false") };
                }
            }
            self.stopping.store(true, .release);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }

        // ── CLI Terminal (`cli.*` / `terminal.*` lifecycle mutations; hot I/O runs lock-free above) ──
        if (std.mem.eql(u8, method, "cli.config.save")) {
            const cfg_json = try self.pty.previewConfigJsonAlloc(a, params_json);
            defer a.free(cfg_json);
            try config_store.edits.replaceSection(self, "cli_terminal", cfg_json);
            const caps = try self.pty.saveConfigJsonAlloc(a, cfg_json);
            return .{ .codec = .json, .body = caps };
        }
        if (std.mem.eql(u8, method, "cli.spawn")) {
            const P = struct {
                project_id: []const u8 = "",
                agent_kind: []const u8 = "shell",
                initial_prompt: ?[]const u8 = null,
                parent_id: []const u8 = "",
                cols: u16 = 0,
                rows: u16 = 0,
                size: struct { Cols: u16 = 0, Rows: u16 = 0 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const cwd = try self.store.resolveWorkspaceDirAlloc(p.value.project_id, "");
            defer if (cwd) |d| a.free(d);
            const init_cols = if (p.value.cols > 0) p.value.cols else p.value.size.Cols;
            const init_rows = if (p.value.rows > 0) p.value.rows else p.value.size.Rows;
            const bid = try self.pty.spawnCliTabSized(
                p.value.project_id,
                cwd orelse "",
                p.value.agent_kind,
                p.value.initial_prompt orelse "",
                p.value.parent_id,
                init_cols,
                init_rows,
            );
            defer a.free(bid);
            const io = std.Io.Threaded.global_single_threaded.io();
            _ = self.store.emitEvent("cli.updated", "cli", bid, "", 0, null) catch {};
            self.event_cv.broadcast(io);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "block_id", bid);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }
        if (std.mem.eql(u8, method, "cli.close")) {
            const P = struct { block_id: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            _ = self.pty.closeCliTab(p.value.block_id);
            const io = std.Io.Threaded.global_single_threaded.io();
            _ = self.store.emitEvent("cli.closed", "cli", p.value.block_id, "", 0, null) catch {};
            self.event_cv.broadcast(io);
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "cli.reopen") or std.mem.eql(u8, method, "cli.relaunch")) {
            const P = struct {
                block_id: []const u8 = "",
                cols: u16 = 0,
                rows: u16 = 0,
                size: struct { Cols: u16 = 0, Rows: u16 = 0 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const init_cols = if (p.value.cols > 0) p.value.cols else p.value.size.Cols;
            const init_rows = if (p.value.rows > 0) p.value.rows else p.value.size.Rows;
            if (!try self.pty.reopenCliTab(p.value.block_id, init_cols, init_rows)) return error.NotFound;
            const io = std.Io.Threaded.global_single_threaded.io();
            _ = self.store.emitEvent("cli.updated", "cli", p.value.block_id, "", 0, null) catch {};
            self.event_cv.broadcast(io);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "block_id", p.value.block_id);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }
        if (std.mem.eql(u8, method, "terminal.attach")) {
            const P = struct {
                ThreadID: []const u8 = "",
                WorkspaceToken: []const u8 = "",
                ProjectID: []const u8 = "",
                Reopen: bool = true,
                size: struct { Cols: u16 = 0, Rows: u16 = 0 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            var route_buf: [64]u8 = undefined;
            const term_id = try self.pty.bindings.resolve(p.value.ThreadID, p.value.WorkspaceToken, &route_buf);
            const thread_key = if (p.value.ThreadID.len > 0) p.value.ThreadID else "__global__";
            const cwd = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, thread_key)) orelse
                (if (p.value.ProjectID.len == 0 and !std.mem.eql(u8, thread_key, "__global__"))
                    try self.store.resolveWorkspaceDirAlloc(thread_key, "")
                else
                    null);
            defer if (cwd) |d| a.free(d);
            if (p.value.WorkspaceToken.len != 0 and (cwd == null or cwd.?.len == 0)) return error.WorkspaceNeedsActivation;
            try self.pty.attachThreadTerminal(term_id, thread_key, cwd orelse "", p.value.size.Cols, p.value.size.Rows, p.value.Reopen);
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"Protocol\":1}") };
        }
        if (std.mem.eql(u8, method, "terminal.stop")) {
            const P = struct { ThreadID: []const u8 = "", WorkspaceToken: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            var route_buf: [64]u8 = undefined;
            const term_id = try self.pty.bindings.resolve(p.value.ThreadID, p.value.WorkspaceToken, &route_buf);
            _ = self.pty.closeSession(term_id);
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }

        // Delegate to Phase 3-5 domain routers (runtime, providers, mcp, subagent, dag, relay, cua, github, judge, sandbox, ext, browser, updater)
        if (self.extra_router) |router| {
            if (try router(self.extra_router_ctx.?, method, command_id, params_json)) |body| {
                return .{ .codec = .json, .body = body };
            }
        }

        return error.MethodNotFound;
    }

    /// Run once after attaching the router and reconciling interrupted tasks, before accepting sends.
    fn recoverRunQueues(self: *Daemon) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);
        // Finish the SELECT before starting workers that update the same table.
        const rows = try self.store.queryRawJsonArray("SELECT DISTINCT json_quote(thread_id) FROM runs WHERE state='queued'", &.{});
        defer self.allocator.free(rows);
        const ids = try std.json.parseFromSlice([]const []const u8, self.allocator, rows, .{});
        defer ids.deinit();
        for (ids.value) |id| self.drainThreadQueueLocked(id);
    }

    fn closeTailnet(self: *Daemon) void {
        if (self.tailnet_mgr) |m| m.deinit();
        self.tailnet_mgr = null;
    }

    /// Start accepting both legacy v1 AND persistent multiplexed v2 connections.
    pub fn serve(self: *Daemon, listener: *shared.transport.Listener) !void {
        task_life.reconcileOnStartup(self);
        try self.recoverRunQueues();
        if (self.tailnet_mgr) |m| m.startConfigured();
        // Stop network callbacks while the runtime router still exists.
        defer self.closeTailnet();
        while (!self.stopping.load(.acquire)) {
            var conn = listener.accept() catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            // The shutdown handler dials us to unblock accept. Don't create
            // another detached client while the daemon is being torn down.
            if (self.stopping.load(.acquire)) {
                conn.close(self.allocator);
                break;
            }
            const ctx = self.allocator.create(ConnCtx) catch {
                conn.close(self.allocator);
                continue;
            };
            // Register before spawning so shutdown also accounts for a thread
            // that has not started running yet.
            ctx.* = .{ .daemon = self, .conn = conn, .peer_pid = conn.peerPid() };
            self.registerClient(ctx);
            const t = std.Thread.spawn(shared.worker_thread, handleConnection, .{ctx}) catch {
                self.closeClient(ctx);
                continue;
            };
            t.detach();
        }

        // A dial that succeeds after accept stops would sit unanswered in
        // the Unix socket backlog for the entire shutdown. Windows uses the
        // pending named pipe itself for single-instance ownership.
        if (shared.transport_unix.is_supported) listener.inner.stopAccepting();

        // Workers share the router and client table. Let the shutdown reply
        // drain, then interrupt idle reads before either can be deinitialized.
        // Repeat for Windows, where CancelIoEx only affects pending requests.
        const io = std.Io.Threaded.global_single_threaded.io();
        self.clients_mu.lockUncancelable(io);
        defer self.clients_mu.unlock(io);
        while (self.connections.first != null) {
            self.connections_empty.waitTimeout(io, &self.clients_mu, .{
                .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
            }) catch {};
            var it = self.connections.first;
            while (it) |node| : (it = node.next) {
                const client: *ConnCtx = @fieldParentPtr("node", node);
                client.conn.shutdown();
            }
        }
    }

    const ConnCtx = struct {
        daemon: *Daemon,
        conn: shared.transport.Conn,
        peer_pid: ?u32,
        node: std.DoublyLinkedList.Node = .{},
        write_mu: std.Io.Mutex = .init,
    };

    /// The per-thread turn lock file that `thread_lock` leaves in `<data_dir>/locks` after a run.
    fn deleteThreadLockFile(a: Allocator, data_dir: []const u8, thread_id: []const u8) void {
        if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
        var name_buf: [64]u8 = undefined;
        const name = thread_lock.hashKeyHex("thread", thread_id, &name_buf);
        const path = std.fs.path.join(a, &.{ data_dir, "locks", name }) catch return;
        defer a.free(path);
        std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {};
    }

    /// Go terminal size bounds for resize: columns 1..500, rows 1..200.
    fn resizeInBounds(cols: u16, rows: u16) bool {
        return cols >= 1 and cols <= 500 and rows >= 1 and rows <= 200;
    }

    const PaneOp = enum { layout, split, close_pane, focus, ratio };
    const PaneMethod = struct { kind: PtyManager.TerminalKind, op: PaneOp };

    /// Pane RPC methods: `terminal.<name>` (ThreadID) and `cli.pty.<name>` (block_id).
    /// Each name is a literal so the parity scripts list it.
    fn paneMethod(method: []const u8) ?PaneMethod {
        if (std.mem.eql(u8, method, "terminal.layout")) return .{ .kind = .thread, .op = .layout };
        if (std.mem.eql(u8, method, "terminal.split")) return .{ .kind = .thread, .op = .split };
        if (std.mem.eql(u8, method, "terminal.closePane")) return .{ .kind = .thread, .op = .close_pane };
        if (std.mem.eql(u8, method, "terminal.focus")) return .{ .kind = .thread, .op = .focus };
        if (std.mem.eql(u8, method, "terminal.ratio")) return .{ .kind = .thread, .op = .ratio };
        if (std.mem.eql(u8, method, "cli.pty.layout")) return .{ .kind = .cli, .op = .layout };
        if (std.mem.eql(u8, method, "cli.pty.split")) return .{ .kind = .cli, .op = .split };
        if (std.mem.eql(u8, method, "cli.pty.closePane")) return .{ .kind = .cli, .op = .close_pane };
        if (std.mem.eql(u8, method, "cli.pty.focus")) return .{ .kind = .cli, .op = .focus };
        if (std.mem.eql(u8, method, "cli.pty.ratio")) return .{ .kind = .cli, .op = .ratio };
        return null;
    }

    fn rpcErrorCode(err: anyerror) []const u8 {
        return switch (err) {
            error.Conflict, error.ThreadRunning => "conflict",
            error.InvalidParams => "invalid_params",
            error.NotFound, error.PaneNotFound => "not_found",
            else => "operation_failed",
        };
    }

    fn handleConnection(ctx: *ConnCtx) void {
        const d = ctx.daemon;
        const a = d.allocator;
        defer d.closeClient(ctx);

        const sniff = ctx.conn.sniffPrefix() catch return;
        switch (sniff.version) {
            .v1 => {
                const raw = ctx.conn.readV1BodyWithPrefix(a, &sniff.first4) catch return;
                const req = shared.protocol.parse(shared.protocol.V1Request, a, raw) catch return;
                defer req.deinit();

                if (std.mem.eql(u8, req.value.method, "cli.pty.stream") or std.mem.eql(u8, req.value.method, "terminal.stream")) {
                    d.serveTerminalStream(ctx, req.value.request_id, req.value.method, req.value.params.bytes);
                    return;
                }

                const reply_json = if (d.dispatchRpc(req.value.method, req.value.command_id, req.value.params.bytes, false)) |res| blk: {
                    defer res.deinit(a);
                    break :blk std.json.Stringify.valueAlloc(a, shared.protocol.V1Response{
                        .version = 1,
                        .request_id = req.value.request_id,
                        .result = .{ .bytes = res.body },
                    }, .{}) catch return;
                } else |err| blk: {
                    break :blk std.json.Stringify.valueAlloc(a, shared.protocol.V1Response{
                        .version = 1,
                        .request_id = req.value.request_id,
                        .@"error" = .{ .code = rpcErrorCode(err), .message = @errorName(err), .detail = err_detail.take() },
                    }, .{}) catch return;
                };
                defer a.free(reply_json);
                ctx.conn.writeV1Frame(a, reply_json) catch {};
                if (d.stopping.load(.acquire)) wakeAcceptLoop(a, d.data_dir);
            },
            .v2 => {
                const io = std.Io.Threaded.global_single_threaded.io();
                var first_prefix: ?[4]u8 = sniff.first4;
                while (!d.stopping.load(.acquire)) {
                    const msg = ctx.conn.readV2FrameWithPrefix(a, first_prefix) catch break;
                    first_prefix = null;
                    switch (msg.header.kind) {
                        .ping => {
                            ctx.write_mu.lockUncancelable(io);
                            ctx.conn.writeV2Frame(a, .{ .kind = .pong, .codec = .raw_bytes, .stream_id = msg.header.stream_id, .body_len = 0 }, "") catch {};
                            ctx.write_mu.unlock(io);
                        },
                        .req => {
                            const req = shared.frame.V2Request.decode(msg.body) catch break;
                            if (d.dispatchRpc(req.method, req.command_id, req.params, true)) |res| {
                                defer res.deinit(a);
                                ctx.write_mu.lockUncancelable(io);
                                ctx.conn.writeV2Frame(a, .{
                                    .kind = .res_ok,
                                    .codec = res.codec,
                                    .stream_id = msg.header.stream_id,
                                    .body_len = @intCast(res.body.len),
                                }, res.body) catch {};
                                ctx.write_mu.unlock(io);
                                if (d.stopping.load(.acquire)) wakeAcceptLoop(a, d.data_dir);
                            } else |err| {
                                const err_body = (shared.frame.V2Error{ .code = rpcErrorCode(err), .message = @errorName(err), .detail = err_detail.take() }).encodeAlloc(a) catch continue;
                                defer a.free(err_body);
                                ctx.write_mu.lockUncancelable(io);
                                ctx.conn.writeV2Frame(a, .{
                                    .kind = .res_err,
                                    .codec = .raw_bytes,
                                    .stream_id = msg.header.stream_id,
                                    .body_len = @intCast(err_body.len),
                                }, err_body) catch {};
                                ctx.write_mu.unlock(io);
                            }
                        },
                        else => {},
                    }
                }
            },
        }
    }
    fn serveTerminalStream(self: *Daemon, ctx: *ConnCtx, request_id: []const u8, method: []const u8, params_json: []const u8) void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const is_cli = std.mem.eql(u8, method, "cli.pty.stream");
        const P = struct { block_id: []const u8 = "", ThreadID: []const u8 = "", WorkspaceToken: []const u8 = "", after: i64 = 0, pane: u32 = 0 };
        const parsed = shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}") catch {
            const err_json = std.json.Stringify.valueAlloc(a, shared.protocol.V1Response{
                .version = 1,
                .request_id = request_id,
                .@"error" = .{ .code = "invalid_params", .message = "InvalidParams" },
            }, .{}) catch return;
            defer a.free(err_json);
            ctx.conn.writeV1Frame(a, err_json) catch {};
            return;
        };
        defer parsed.deinit();

        var route_buf: [64]u8 = undefined;
        const term_id = if (is_cli) "" else self.pty.bindings.resolve(parsed.value.ThreadID, parsed.value.WorkspaceToken, &route_buf) catch {
            const raw = std.json.Stringify.valueAlloc(a, shared.protocol.V1Response{
                .version = 1,
                .request_id = request_id,
                .@"error" = .{ .code = "stale_workspace_binding", .message = "StaleWorkspaceBinding" },
            }, .{}) catch return;
            defer a.free(raw);
            ctx.conn.writeV1Frame(a, raw) catch {};
            return;
        };
        // One stream per pane. pane 0 means the first pane that exists (docs/terminal-panes.md).
        const sess = (if (is_cli)
            self.pty.retainPane(.cli, parsed.value.block_id, parsed.value.pane, .stream)
        else
            self.pty.retainPane(.thread, term_id, parsed.value.pane, .stream)) orelse {
            const err_json = std.json.Stringify.valueAlloc(a, shared.protocol.V1Response{
                .version = 1,
                .request_id = request_id,
                .@"error" = .{ .code = "not_found", .message = "NotFound" },
            }, .{}) catch return;
            defer a.free(err_json);
            ctx.conn.writeV1Frame(a, err_json) catch {};
            return;
        };
        defer sess.release();

        var cursor: u64 = 0;
        var seq: i64 = @max(@as(i64, 0), parsed.value.after);
        var sent_initial = false;
        var in_replay = false;
        var last_exited = false;
        var last_meta_rev: u64 = 0;
        var last_ended = false;
        var last_layout_rev: u64 = 0;

        while (!self.stopping.load(.acquire) and !ctx.conn.isPeerClosed()) {
            const wait_ms: u64 = if (in_replay) 0 else if (last_exited) 100 else 150;
            // The wait also ends on a layout change, so the heartbeat update is prompt.
            const delta = sess.readDeltaPaneAlloc(a, cursor, wait_ms, last_layout_rev) catch break;
            defer a.free(delta.bytes);
            if (!is_cli and !self.pty.bindings.current(parsed.value.ThreadID, parsed.value.WorkspaceToken)) break;
            const meta = sess.probeAndSnapshotMetaAlloc(a, !sent_initial) catch break;
            defer meta.deinit(a);

            const layout_rev = sess.pane_layout_rev.load(.acquire);
            const active = sess.pane_active.load(.acquire);
            // A pane that exited, closed, or left the layout ends its stream with ended=true.
            const ended = delta.exited or sess.pane_removed.load(.acquire) or sess.closed.load(.acquire);

            if (!sent_initial or delta.bytes.len > 0 or delta.exited != last_exited or meta.meta_rev != last_meta_rev or
                ended != last_ended or layout_rev != last_layout_rev)
            {
                seq += 1;
                const is_replay = delta.reset or in_replay;
                in_replay = delta.has_more;
                const enc = std.base64.standard.Encoder;
                const b64_buf = a.alloc(u8, enc.calcSize(delta.bytes.len)) catch break;
                defer a.free(b64_buf);
                const b64 = enc.encode(b64_buf, delta.bytes);

                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(a);
                var f = true;
                rb.beginObject(a) catch break;
                rb.fieldString(a, &f, "raw", b64) catch break;
                rb.fieldInt(a, &f, "seq", seq) catch break;
                rb.fieldBool(a, &f, "reset", delta.reset) catch break;
                if (is_replay) rb.fieldBool(a, &f, "replay", true) catch break;
                if (delta.cols > 0) rb.fieldInt(a, &f, "cols", delta.cols) catch break;
                if (delta.rows > 0) rb.fieldInt(a, &f, "rows", delta.rows) catch break;
                rb.fieldBool(a, &f, "ended", ended) catch break;
                rb.fieldInt(a, &f, "pane", sess.pane_id) catch break;
                rb.fieldInt(a, &f, "active", active) catch break;
                rb.fieldInt(a, &f, "layout_rev", layout_rev) catch break;
                rb.fieldString(a, &f, "cwd", meta.cwd) catch break;
                rb.fieldString(a, &f, "title", meta.title) catch break;
                rb.fieldString(a, &f, "location", meta.location) catch break;
                rb.fieldString(a, &f, "remote_target", meta.remote_target) catch break;
                rb.fieldString(a, &f, "agent", meta.agent) catch break;
                rb.endObject(a) catch break;

                const reply_json = std.json.Stringify.valueAlloc(a, shared.protocol.V1Response{
                    .version = 1,
                    .request_id = request_id,
                    .result = .{ .bytes = rb.buf.items },
                }, .{}) catch break;
                defer a.free(reply_json);

                ctx.conn.writeV1Frame(a, reply_json) catch break;
                cursor = delta.next_cursor;
                last_exited = delta.exited;
                last_meta_rev = meta.meta_rev;
                last_ended = ended;
                last_layout_rev = layout_rev;
                sent_initial = true;
            } else if (last_exited) {
                io.sleep(.fromMilliseconds(100), .awake) catch break;
            }
            // A pane stream ends after its ended=true update and the full replay
            // (the pane exited, closed, or left the layout, contract amendment 1).
            if (last_ended and !in_replay) break;
        }
    }

    fn wakeAcceptLoop(a: Allocator, data_dir: []const u8) void {
        if (std.mem.eql(u8, data_dir, ":memory:")) return;
        var dummy = shared.transport.Conn.dial(a, data_dir) catch return;
        dummy.close(a);
    }
};

test {
    _ = TailnetManager;
}

test "Codex persistent effort survives thread creation, resets on model change and respects the catalog" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:123:456", "/tmp/kephal-zig");
    defer d.deinit();
    const probe = try a.dupe(u8,
        \\{"codex":{"Models":[{"id":"gpt-6.3-astra","efforts":["medium","persistent"]},{"id":"gpt-6.2-sol","efforts":["high","ultra"]}]}}
    );
    a.free(d.probe_json);
    d.probe_json = probe;
    const project = try d.dispatchRpc("project.open", "astra-project", "{\"Path\":\"/tmp/demo\",\"Name\":\"Demo\"}", false);
    defer project.deinit(a);
    const pr = try shared.protocol.parse(shared.protocol.Project, a, project.body);
    defer pr.deinit();
    const params = try std.json.Stringify.valueAlloc(a, .{ .ProjectID = pr.value.ID, .Runtime = "codex", .Model = "gpt-6.3-astra", .Effort = " Persistent " }, .{});
    defer a.free(params);
    const created = try d.dispatchRpc("thread.create", "astra-thread", params, false);
    defer created.deinit(a);
    const th = try shared.protocol.parse(shared.protocol.Thread, a, created.body);
    defer th.deinit();
    try std.testing.expectEqualStrings("persistent", th.value.Effort);
    try std.testing.expectEqualStrings("persistent", th.value.ModelEfforts.?.map.get("codex/gpt-6.3-astra").?);
    const Case = struct { model: ?[]const u8 = null, effort: ?[]const u8 = null, want: []const u8 = "" };
    for ([_]Case{
        .{ .model = "gpt-6.2-sol" },
        .{ .effort = "persistent" },
        .{ .model = "gpt-6.3-astra", .effort = "persistent", .want = "persistent" },
        .{ .effort = "high", .want = "high" },
        .{ .effort = "" },
    }) |case| {
        const req = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = th.value.ID, .Model = case.model, .Effort = case.effort }, .{});
        defer a.free(req);
        const res = try d.dispatchRpc("thread.config", "", req, false);
        defer res.deinit(a);
        const changed = try shared.protocol.parse(shared.protocol.Thread, a, res.body);
        defer changed.deinit();
        try std.testing.expectEqualStrings(case.want, changed.value.Effort);
        const key = try std.fmt.allocPrint(a, "codex/{s}", .{changed.value.Model});
        defer a.free(key);
        try std.testing.expectEqualStrings(case.want, changed.value.ModelEfforts.?.map.get(key).?);
    }
}

test "Daemon Core Actor handles v1 ping + project.open + thread.create + v2 SegmentCache skip" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:123:456", "/tmp/kephal-zig");
    defer d.deinit();

    const ping_res = try d.dispatchRpc("ping", "", "null", false);
    defer ping_res.deinit(a);
    const ci = try shared.protocol.parse(shared.protocol.ConnectInfo, a, ping_res.body);
    defer ci.deinit();
    try std.testing.expectEqualStrings("kephal", ci.value.Backend);

    // settings.get includes fresh codex_auth alongside settings & data_dir
    const set_res = try d.dispatchRpc("settings.get", "", "null", false);
    defer set_res.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, set_res.body, "\"codex_auth\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, set_res.body, "\"proxy_status\":{") != null);

    // settings.save installs settings.proxy for agents, the browser engine and settings.get
    {
        const px_save = try d.dispatchRpc("settings.save", "", "{\"proxy\":{\"mode\":\"manual\",\"url\":\"127.0.0.1:7890\",\"no_proxy\":\"corp.example\"}}", false);
        defer px_save.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, px_save.body, "\"source\":\"manual\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, px_save.body, "\"https\":\"http://127.0.0.1:7890\"") != null);

        var child_env = try discover.childEnvAlloc(a);
        defer child_env.deinit();
        try std.testing.expectEqualStrings("http://127.0.0.1:7890", child_env.get("HTTPS_PROXY").?);
        try std.testing.expect(std.mem.indexOf(u8, child_env.get("NO_PROXY").?, "corp.example") != null);

        const sw = try app_proxy.engineSwitchesAlloc(a);
        defer app_proxy.freeSwitches(a, sw);
        try std.testing.expectEqualStrings("--proxy-server=http://127.0.0.1:7890", sw[0]);

        const px_bad = try d.dispatchRpc("settings.save", "", "{\"proxy\":{\"mode\":\"manual\",\"url\":\"socks4://127.0.0.1:1080\"}}", false);
        defer px_bad.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, px_bad.body, "SOCKS") != null);
        try std.testing.expect(std.mem.indexOf(u8, px_bad.body, "\"browser_restart_required\":true") != null);

        app_proxy.noteEngineStopped();
        const px_reset = try d.dispatchRpc("settings.save", "", "{}", false);
        defer px_reset.deinit(a);
    }

    // sandbox.config.get / save / test persist into settings_json and return real OS backends
    const sb_get = try d.dispatchRpc("sandbox.config.get", "", "{}", false);
    defer sb_get.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, sb_get.body, "\"id\":\"none\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sb_get.body, "No sandbox: processes run on the host") != null);

    const sb_save = try d.dispatchRpc("sandbox.config.save", "", "{\"backend\":\"none\",\"network\":false,\"ssh_agent\":true,\"gpu\":true,\"extra_binds\":[{\"path\":\"/tmp/cache\",\"access\":\"ro\"}]}", false);
    defer sb_save.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, sb_save.body, "\"network\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, sb_save.body, "\"ssh_agent\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, sb_save.body, "/tmp/cache") != null);

    const set_after = try d.dispatchRpc("settings.get", "", "null", false);
    defer set_after.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, set_after.body, "\"sandbox\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, set_after.body, "\"ssh_agent\":true") != null);

    const sb_test = try d.dispatchRpc("sandbox.test", "", "{\"backend\":\"none\"}", false);
    defer sb_test.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, sb_test.body, "\"ok\":true") != null);

    // extensions.get / save return summaries & persist in-memory overrides
    const ext_get = try d.dispatchRpc("extensions.get", "", "{\"include_host\":true}", false);
    defer ext_get.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, ext_get.body, "\"summaries\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_get.body, "\"clean_startup\":true") != null);

    const ext_save = try d.dispatchRpc("extensions.save", "", "{\"settings\":{\"version\":1,\"clean_startup\":false,\"host_live\":false}}", false);
    defer ext_save.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, ext_save.body, "\"clean_startup\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_save.body, "\"host_live\":false") != null);

    const ext_after = try d.dispatchRpc("extensions.get", "", "{\"include_host\":false}", false);
    defer ext_after.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, ext_after.body, "\"clean_startup\":false") != null);

    // computer.status / set_enabled / set_config persist into settings_json
    const comp_en = try d.dispatchRpc("computer.set_enabled", "", "{\"enabled\":true}", false);
    defer comp_en.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, comp_en.body, "\"enabled\":true") != null);

    const comp_cfg = try d.dispatchRpc("computer.set_config", "", "{\"disable_auto_check\":true}", false);
    defer comp_cfg.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, comp_cfg.body, "\"disable_auto_check\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp_cfg.body, "\"enabled\":true") != null);

    // relay.config / status / pair.start / pair.cancel / invite.create / peer.revoke / client.pair
    const rel_cfg = try d.dispatchRpc("relay.config", "", "{\"enabled\":true,\"relay_url\":\"https://relay.example.test/\",\"host_name\":\"TestPC\"}", false);
    defer rel_cfg.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, rel_cfg.body, "\"relay_url\":\"https://relay.example.test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_cfg.body, "\"host_name\":\"TestPC\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_cfg.body, "\"host_fingerprint\":\"") != null);

    const rel_pair = try d.dispatchRpc("relay.pair.start", "", "{\"ttl_seconds\":300}", false);
    defer rel_pair.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, rel_pair.body, "\"active\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_pair.body, "kephal-relay://pair?") != null);

    const rel_cancel = try d.dispatchRpc("relay.pair.cancel", "", "{}", false);
    defer rel_cancel.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, rel_cancel.body, "\"active\":false") != null);

    const rel_inv = try d.dispatchRpc("relay.invite.create", "", "{\"label\":\"Phone\"}", false);
    defer rel_inv.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, rel_inv.body, "kephal-relay://cred?") != null);
    try std.testing.expect(std.mem.indexOf(u8, rel_inv.body, "\"label\":\"Phone\"") != null);

    const proj_res = try d.dispatchRpc("project.open", "cmd-proj-1", "{\"Path\":\"/tmp/demo\",\"Name\":\"Demo\"}", false);
    defer proj_res.deinit(a);
    // Idempotent retry returns exact cached receipt!
    const proj_retry = try d.dispatchRpc("project.open", "cmd-proj-1", "{\"Path\":\"/tmp/demo\",\"Name\":\"Demo\"}", false);
    defer proj_retry.deinit(a);
    try std.testing.expectEqualStrings(proj_res.body, proj_retry.body);

    // v2 snapshot with known_revs matching cache skips all static domains!
    const revs = d.store.cache.revs();
    const pjson = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"\",\"KnownRevs\":[{d},{d},{d},{d},{d},{d}]}}", .{ revs[0], revs[1], revs[2], revs[3], revs[4], revs[5] });
    defer a.free(pjson);
    const v2_snap = try d.dispatchRpc("snapshot", "", pjson, true);
    defer v2_snap.deinit(a);
    try std.testing.expectEqual(shared.frame.Codec.raw_segments, v2_snap.codec);
    const view = try shared.frame.RawSegmentsView.parse(v2_snap.body);
    try std.testing.expectEqual(@as(u16, 0), view.count);

    // Verify Go-parity thread.create: deterministic ID from command_id, immediate persistence, ProviderID rejected!
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, proj_res.body);
    defer parsed_p.deinit();

    // ProviderID on create must fail (matching Go mutations.go:820-824)
    const bad_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"ProviderID\":\"existing-sid\"}}", .{parsed_p.value.ID});
    defer a.free(bad_p);
    try std.testing.expectError(error.InvalidParams, d.dispatchRpc("thread.create", "", bad_p, false));

    const tc_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Initial Draft\",\"Runtime\":\"codex\",\"Model\":\"gpt-6.2-sol\",\"Effort\":\"high\"}}", .{parsed_p.value.ID});
    defer a.free(tc_p);
    const t1 = try d.dispatchRpc("thread.create", "cmd-thr-1", tc_p, false);
    defer t1.deinit(a);
    const pt1 = try shared.protocol.parse(shared.protocol.Thread, a, t1.body);
    defer pt1.deinit();
    const expected_id_full = workspace.sha256Hex("worktree/cmd-thr-1");
    try std.testing.expectEqualStrings(expected_id_full[0..24], pt1.value.ID);
    try std.testing.expectEqualStrings("Initial Draft", pt1.value.Title);
    try std.testing.expectEqualStrings("warm", pt1.value.StorageTier);
    try std.testing.expectEqualStrings("default", pt1.value.ServiceTier);

    // Snapshot immediately contains the created thread (matching Go Store.Snapshot)
    {
        const s1 = try d.dispatchRpc("snapshot", "", "{}", false);
        defer s1.deinit(a);
        const ps1 = try shared.protocol.parse(shared.protocol.Snapshot, a, s1.body);
        defer ps1.deinit();
        try std.testing.expectEqual(@as(usize, 1), if (ps1.value.Threads) |t| t.len else 0);
        try std.testing.expectEqualStrings("Initial Draft", ps1.value.Threads.?[0].Title);
    }

    // run.send preserves Title (does not clobber with raw byte truncation)
    const send_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"帮我排查一下登录回调超时问题\"}}", .{pt1.value.ID});
    defer a.free(send_p);
    const run_r = try d.dispatchRpc("run.send", "", send_p, false);
    defer run_r.deinit(a);
    const prun = try shared.protocol.parse(shared.protocol.Run, a, run_r.body);
    defer prun.deinit();
    try std.testing.expectEqualStrings("running", prun.value.State);

    // Verify Go-parity thread.generate_title: hook called, sanitized, CAS-guarded, disabled/Force respected!
    const HookState = struct {
        calls: usize = 0,
        last_rt: [32]u8 = undefined,
        last_rt_len: usize = 0,
        next_reply: []const u8 = "**Title: 「排查登录回调超时。」**",

        fn call(ctx: ?*anyopaque, alloc: Allocator, rt: []const u8, _: []const u8, _: []const u8) ![]u8 {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.calls += 1;
            st.last_rt_len = @min(rt.len, st.last_rt.len);
            @memcpy(st.last_rt[0..st.last_rt_len], rt[0..st.last_rt_len]);
            return alloc.dupe(u8, st.next_reply);
        }
    };
    var hook_st: HookState = .{};
    d.title_gen_hook = HookState.call;
    d.title_gen_hook_ctx = &hook_st;

    // 1. Auto generate_title with matching ExpectedTitle updates and sanitizes title!
    const gt1_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"ExpectedTitle\":\"Initial Draft\"}}", .{pt1.value.ID});
    defer a.free(gt1_p);
    const gt1_r = try d.dispatchRpc("thread.generate_title", "", gt1_p, false);
    defer gt1_r.deinit(a);
    const pgt1 = try shared.protocol.parse(shared.protocol.Thread, a, gt1_r.body);
    defer pgt1.deinit();
    try std.testing.expectEqual(@as(usize, 1), hook_st.calls);
    try std.testing.expectEqualStrings("codex", hook_st.last_rt[0..hook_st.last_rt_len]);
    try std.testing.expectEqualStrings("排查登录回调超时", pgt1.value.Title);

    // 2. CAS guard: stale ExpectedTitle does NOT overwrite current title!
    hook_st.next_reply = "不应该覆盖的新标题";
    const gt2_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Prompt\":\"ignored\",\"ExpectedTitle\":\"Stale Title\"}}", .{pt1.value.ID});
    defer a.free(gt2_p);
    const gt2_r = try d.dispatchRpc("thread.generate_title", "", gt2_p, false);
    defer gt2_r.deinit(a);
    const pgt2 = try shared.protocol.parse(shared.protocol.Thread, a, gt2_r.body);
    defer pgt2.deinit();
    try std.testing.expectEqualStrings("排查登录回调超时", pgt2.value.Title);

    // 3. Disabled in settings: non-forced skips hook, Force:true still generates!
    a.free(d.settings_json);
    d.settings_json = try a.dupe(u8, "{\"settings\":{\"title_generator\":{\"disabled\":true}}}");
    const calls_before = hook_st.calls;
    const gt3_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Prompt\":\"skipped\"}}", .{pt1.value.ID});
    defer a.free(gt3_p);
    const gt3_r = try d.dispatchRpc("thread.generate_title", "", gt3_p, false);
    defer gt3_r.deinit(a);
    try std.testing.expectEqual(calls_before, hook_st.calls);

    hook_st.next_reply = "手动强制重新生成标题";
    const gt4_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Force\":true}}", .{pt1.value.ID});
    defer a.free(gt4_p);
    const gt4_r = try d.dispatchRpc("thread.generate_title", "", gt4_p, false);
    defer gt4_r.deinit(a);
    const pgt4 = try shared.protocol.parse(shared.protocol.Thread, a, gt4_r.body);
    defer pgt4.deinit();
    try std.testing.expectEqual(calls_before + 1, hook_st.calls);
    try std.testing.expectEqualStrings("手动强制重新生成标题", pgt4.value.Title);

    const can_p = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\"}}", .{prun.value.ID});
    defer a.free(can_p);
    const can_r = try d.dispatchRpc("run.cancel", "", can_p, false);
    defer can_r.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, can_r.body, "\"cancelled\"") != null);

    const del_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{pt1.value.ID});
    defer a.free(del_p);
    const del_r = try d.dispatchRpc("thread.delete", "", del_p, false);
    defer del_r.deinit(a);
    try std.testing.expectEqualStrings("true", del_r.body);
}

test "Issue #13: single-writer per thread strictly queues follow-ups, serializes cancel->next, fences stale epochs, and supports edit/promote/steer" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    const p_res = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/issue13\",\"Name\":\"Issue13\"}", false);
    defer p_res.deinit(a);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, p_res.body);
    defer pp.deinit();

    const tc_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Concurrency\",\"Runtime\":\"codex\"}}", .{pp.value.ID});
    defer a.free(tc_p);
    const t_res = try d.dispatchRpc("thread.create", "", tc_p, false);
    defer t_res.deinit(a);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_res.body);
    defer pt.deinit();

    // Deterministic multithreaded mock live runner verifying:
    // - max_concurrent_on_thread == 1 (NEVER two concurrent writers!)
    // - strictly increasing epochs (1 < 2 < 3)
    // - run.cancel transitions active run to `cancelling` and NEVER starts queued run until old worker exits!
    const Harness = struct {
        mu: std.Io.Mutex = .init,
        in_flight: usize = 0,
        max_concurrent: usize = 0,
        completed_count: usize = 0,
        allow_finish_1: std.atomic.Value(bool) = .init(false),
        turn1_started: std.atomic.Value(bool) = .init(false),
        turn1_exited: std.atomic.Value(bool) = .init(false),
        turn2_saw_turn1_exited: std.atomic.Value(bool) = .init(false),
        epochs: [8]u64 = @splat(0),
        prompts: [8][64]u8 = undefined,
        prompt_lens: [8]usize = @splat(0),
        run_order: usize = 0,

        fn run(ctx: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const io = std.Io.Threaded.global_single_threaded.io();
            defer {
                spec.deinit(daemon.allocator);
                daemon.allocator.destroy(spec);
                _ = daemon.active_runs.fetchSub(1, .acq_rel);
            }

            // Record concurrency & order
            var idx: usize = 0;
            {
                self.mu.lockUncancelable(io);
                defer self.mu.unlock(io);
                self.in_flight += 1;
                if (self.in_flight > self.max_concurrent) self.max_concurrent = self.in_flight;
                idx = self.run_order;
                self.run_order += 1;
                if (idx < 8) {
                    self.epochs[idx] = spec.epoch;
                    const n = @min(spec.prompt.len, 64);
                    @memcpy(self.prompts[idx][0..n], spec.prompt[0..n]);
                    self.prompt_lens[idx] = n;
                }
            }

            if (idx == 0) {
                self.turn1_started.store(true, .release);
                while (!self.allow_finish_1.load(.acquire) and !daemon.isRunCancelled(spec.run_id)) {
                    std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
                }
            } else if (idx == 1) {
                self.turn2_saw_turn1_exited.store(self.turn1_exited.load(.acquire), .release);
            }

            // Finalize DB state while holding writer epoch
            const final_state = if (daemon.isRunCancelled(spec.run_id)) "cancelled" else "completed";
            {
                daemon.actor_mu.lockUncancelable(io);
                defer daemon.actor_mu.unlock(io);
                if (daemon.isCurrentWriterLocked(spec.thread_id, spec.run_id, spec.epoch)) {
                    const body = std.fmt.allocPrint(daemon.allocator, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"State\":\"{s}\",\"Epoch\":{d}}}", .{ spec.run_id, spec.thread_id, final_state, spec.epoch }) catch "";
                    if (body.len > 0) {
                        defer daemon.allocator.free(body);
                        daemon.store.updateRunJson(spec.run_id, final_state, body) catch {};
                    }
                }
            }

            {
                self.mu.lockUncancelable(io);
                defer self.mu.unlock(io);
                self.in_flight -= 1;
                self.completed_count += 1;
                if (idx == 0) self.turn1_exited.store(true, .release);
            }
            daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
        }
    };

    var h: Harness = .{};
    d.turn_runner_hook = Harness.run;
    d.turn_runner_hook_ctx = &h;

    const io = std.Io.Threaded.global_single_threaded.io();

    // 1. Send message #1 -> starts immediately (`running`, epoch 1)
    const p1 = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"first turn\"}}", .{pt.value.ID});
    defer a.free(p1);
    const r1 = try d.dispatchRpc("run.send", "", p1, false);
    defer r1.deinit(a);
    const pr1 = try shared.protocol.parse(shared.protocol.Run, a, r1.body);
    defer pr1.deinit();
    try std.testing.expectEqualStrings("running", pr1.value.State);
    try std.testing.expectEqual(@as(i64, 1), pr1.value.Epoch);

    // Wait until turn #1 worker is actively running
    var spin: usize = 0;
    while (!h.turn1_started.load(.acquire) and spin < 200) : (spin += 1) {
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(h.turn1_started.load(.acquire));

    // 2. While turn #1 is STILL RUNNING, send message #2 & #3 -> BOTH MUST BE `queued` (NEVER concurrent `running`!)
    const p2 = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"second turn\"}}", .{pt.value.ID});
    defer a.free(p2);
    const r2 = try d.dispatchRpc("run.send", "", p2, false);
    defer r2.deinit(a);
    const pr2 = try shared.protocol.parse(shared.protocol.Run, a, r2.body);
    defer pr2.deinit();
    try std.testing.expectEqualStrings("queued", pr2.value.State);

    const p3 = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"third urgent\"}}", .{pt.value.ID});
    defer a.free(p3);
    const r3 = try d.dispatchRpc("run.send", "", p3, false);
    defer r3.deinit(a);
    const pr3 = try shared.protocol.parse(shared.protocol.Run, a, r3.body);
    defer pr3.deinit();
    try std.testing.expectEqualStrings("queued", pr3.value.State);

    // 3. `run.steer` without live Codex stdin MUST return error.Conflict — NEVER spawn a concurrent writer!
    const steer_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"RunID\":\"{s}\",\"Text\":\"steer now\"}}", .{ pt.value.ID, pr1.value.ID });
    defer a.free(steer_p);
    try std.testing.expectError(error.Conflict, d.dispatchRpc("run.steer", "", steer_p, false));

    // 4. `run.edit` edits queued run #3 cleanly, and rejects active run #1 with Conflict
    const edit_p = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\",\"Text\":\"third edited\"}}", .{pr3.value.ID});
    defer a.free(edit_p);
    const edit_r = try d.dispatchRpc("run.edit", "", edit_p, false);
    defer edit_r.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, edit_r.body, "third edited") != null);

    const bad_edit = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\",\"Text\":\"nope\"}}", .{pr1.value.ID});
    defer a.free(bad_edit);
    try std.testing.expectError(error.Conflict, d.dispatchRpc("run.edit", "", bad_edit, false));

    // 5. `run.promote` (Mode=front) moves #3 ahead of #2, then `run.cancel` cancels #1 (`cancelling` -> worker exits -> #3 runs -> #2 runs)
    const prom_p = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\",\"Mode\":\"front\"}}", .{pr3.value.ID});
    defer a.free(prom_p);
    const prom_r = try d.dispatchRpc("run.promote", "", prom_p, false);
    defer prom_r.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, prom_r.body, "\"Mode\":\"front\"") != null);

    // Cancel #1 -> must return `cancelling` while keeping lease until worker exits!
    const can_p = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\"}}", .{pr1.value.ID});
    defer a.free(can_p);
    const can_r = try d.dispatchRpc("run.cancel", "", can_p, false);
    defer can_r.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, can_r.body, "\"cancelling\"") != null);

    // Wait for all 3 turns (#1 cancelled, #3 promoted first, #2 last) to drain cleanly
    spin = 0;
    while (spin < 400) : (spin += 1) {
        h.mu.lockUncancelable(io);
        const done = h.completed_count >= 3 and d.active_runs.load(.acquire) == 0;
        h.mu.unlock(io);
        if (done) break;
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }

    // Releasing a cancelled writer must also release its in-memory interrupt marker.
    try std.testing.expect(!d.isRunCancelled(pr1.value.ID));
    // Verify ALL concurrency & ordering invariants!
    try std.testing.expectEqual(@as(usize, 3), h.completed_count);
    try std.testing.expectEqual(@as(usize, 1), h.max_concurrent); // STRICTLY SINGLE WRITER!
    try std.testing.expect(h.turn2_saw_turn1_exited.load(.acquire)); // Turn 2 NEVER started before Turn 1 exited!
    try std.testing.expectEqual(@as(u64, 1), h.epochs[0]);
    try std.testing.expectEqual(@as(u64, 2), h.epochs[1]);
    try std.testing.expectEqual(@as(u64, 3), h.epochs[2]);
    try std.testing.expectEqualStrings("first turn", h.prompts[0][0..h.prompt_lens[0]]);
    try std.testing.expectEqualStrings("third edited", h.prompts[1][0..h.prompt_lens[1]]); // Promoted + edited!
    try std.testing.expectEqualStrings("second turn", h.prompts[2][0..h.prompt_lens[2]]);

    // Stale writer fencing: epoch 1, 2, 3 are all expired once all runs completed!
    try std.testing.expect(!d.isCurrentWriter(pt.value.ID, pr1.value.ID, 1));
    try std.testing.expect(!d.isCurrentWriter(pt.value.ID, pr3.value.ID, 2));
    try std.testing.expect(!d.isCurrentWriter(pt.value.ID, pr2.value.ID, 3));
}

test "Issue #13: live Codex turn/steer delivers JSON-RPC over existing single stdin without spawning a second turn" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    const p_res = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/steer13\",\"Name\":\"Steer13\"}", false);
    defer p_res.deinit(a);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, p_res.body);
    defer pp.deinit();

    const tc_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Steer\",\"Runtime\":\"codex\"}}", .{pp.value.ID});
    defer a.free(tc_p);
    const t_res = try d.dispatchRpc("thread.create", "", tc_p, false);
    defer t_res.deinit(a);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_res.body);
    defer pt.deinit();

    const s_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"long turn\"}}", .{pt.value.ID});
    defer a.free(s_p);
    const r1 = try d.dispatchRpc("run.send", "", s_p, false);
    defer r1.deinit(a);
    const pr1 = try shared.protocol.parse(shared.protocol.Run, a, r1.body);
    defer pr1.deinit();

    // Capture live stdin writes in a temp file representing the single codex app-server stdin pipe.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake_stdin = try tmp.dir.createFile(std.testing.io, "codex_stdin.jsonl", .{ .read = true });
    defer fake_stdin.close(std.testing.io);

    d.registerCodexControl(pr1.value.ID, pt.value.ID, 1, std.testing.io, &fake_stdin, "codex-thr-99");
    defer d.unregisterCodexControl(pr1.value.ID);
    d.updateCodexTurnId(pr1.value.ID, "turn-abc");

    const steer_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"RunID\":\"{s}\",\"Text\":\"adjust approach\"}}", .{ pt.value.ID, pr1.value.ID });
    defer a.free(steer_p);
    const steer_r = try d.dispatchRpc("run.steer", "", steer_p, false);
    defer steer_r.deinit(a);
    const psteer = try shared.protocol.parse(shared.protocol.Run, a, steer_r.body);
    defer psteer.deinit();
    // Steer stays on the EXACT SAME run ID (no second turn created!)
    try std.testing.expectEqualStrings(pr1.value.ID, psteer.value.ID);

    // Verify native `turn/steer` JSON-RPC frame was written directly to the single writer's stdin!
    const written = try tmp.dir.readFileAlloc(std.testing.io, "codex_stdin.jsonl", a, .limited(16384));
    defer a.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"method\":\"turn/steer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"threadId\":\"codex-thr-99\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"expectedTurnId\":\"turn-abc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "adjust approach") != null);
}

test "question replies survive immediate send, steering and queue drain without changing model input" {
    const t = std.testing;
    const a = t.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0", "release:1:1", "/tmp/kephal");
    defer d.deinit();
    const thread =
        \\{"ID":"t","ProjectID":"p","Runtime":"codex"}
    ;
    try d.store.upsertProject("p", "/tmp/ask", "{\"ID\":\"p\",\"Path\":\"/tmp/ask\"}");
    try d.store.upsertThread("t", "p", "/tmp/ask", 1, "hot", "", thread, thread);
    const msg =
        \\{"ThreadID":"t","Text":"Deploy?: Yes","AskReply":{"QuestionID":"ask-1","QuestionSeq":1,"Choices":["Yes"]}}
    ;
    const initial = try d.dispatchRpc("run.send", "", msg, false);
    defer initial.deinit(a);
    const run = try shared.protocol.parse(shared.protocol.Run, a, initial.body);
    defer run.deinit();
    try t.expectEqualStrings("Deploy?: Yes", run.value.Input);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pipe = try tmp.dir.createFile(t.io, "input", .{ .read = true });
    defer pipe.close(t.io);
    d.registerCodexControl(run.value.ID, "t", 1, t.io, &pipe, "codex-test");
    defer d.unregisterCodexControl(run.value.ID);
    d.updateCodexTurnId(run.value.ID, "turn");
    const steered = try d.dispatchRpc("run.steer", "", msg, false);
    defer steered.deinit(a);
    const written = try tmp.dir.readFileAlloc(t.io, "input", a, .limited(16384));
    defer a.free(written);
    try t.expect(std.mem.indexOf(u8, written, "Deploy?: Yes") != null);
    try t.expect(std.mem.indexOf(u8, written, "AskReply") == null);
    const queued = try d.dispatchRpc("run.send", "", msg, false);
    defer queued.deinit(a);
    const cancel = try std.json.Stringify.valueAlloc(a, .{ .RunID = run.value.ID }, .{});
    defer a.free(cancel);
    const cancelled = try d.dispatchRpc("run.cancel", "", cancel, false);
    defer cancelled.deinit(a);
    try t.expect(!d.isRunCancelled(run.value.ID));
    const page = try d.store.queryThreadTimelinePageAlloc("t", 0, 0, 20);
    defer a.free(page.entries_json);
    const entries = try shared.protocol.parse([]const shared.protocol.Entry, a, page.entries_json);
    defer entries.deinit();
    try t.expectEqual(3, entries.value.len);
    for (entries.value) |e| {
        const reply = e.AskReply orelse return error.MissingAskReply;
        try t.expectEqualStrings("ask-1", reply.QuestionID);
        try t.expectEqualStrings("Yes", reply.Choices[0]);
    }
    const markers = try d.store.queryThreadNavMarkersAlloc("t");
    defer a.free(markers);
    try t.expectEqualStrings("[]", markers);
}

test "disk history uses fresh short read transactions and summary requests leave stored tools intact" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "test", "release:1:1", "/tmp/kephal-test");
    defer d.deinit();
    try d.store.upsertProject("p", "/repo", "{\"ID\":\"p\"}");
    try d.store.upsertThread("t", "p", "/repo", 1, "hot", "", "{\"ID\":\"t\",\"ProjectID\":\"p\"}", "{}");
    try d.store.upsertTimelineEntry("prompt", "t", "r", 3,
        \\{"ID":"prompt","Kind":"input","Seq":3,"Text":"find it"}
    );
    const bytes: [32000]u8 = @splat('a');
    const full = try std.json.Stringify.valueAlloc(a, .{
        .ID = "output",
        .Kind = "tool",
        .Seq = 90,
        .Title = "Shell · ls",
        .Text = @as([]const u8, &bytes),
        .Status = "completed",
    }, .{});
    defer a.free(full);
    try d.store.upsertTimelineEntry("output", "t", "r", 90, full);

    const snapshot = try d.dispatchRpc("snapshot", "",
        \\{"ThreadID":"t","Summaries":true,"KnownRevs":[0,0,0,0,0,0]}
    , true);
    defer snapshot.deinit(a);
    try t.expect(snapshot.codec == .raw_segments);
    try t.expect(snapshot.body.len < bytes.len and std.mem.indexOf(u8, snapshot.body, "\"DetailDeferred\":true") != null);

    const before =
        \\{"ThreadID":"t","Compact":true,"Summaries":true,"Before":91,"Limit":1}
    ;
    const summary = try d.dispatchRpc("history", "", before, true);
    defer summary.deinit(a);
    const parsed = try shared.protocol.parse(shared.protocol.History, a, summary.body);
    defer parsed.deinit();
    try t.expect(parsed.value.HasOlder and parsed.value.Entries.?.len == 1);
    try t.expect(parsed.value.Entries.?[0].DetailDeferred == true and parsed.value.Entries.?[0].Text.len == 0);
    const whole = try d.dispatchRpc("history", "",
        \\{"ThreadID":"t","Whole":true,"Summaries":true,"Before":91}
    , true);
    defer whole.deinit(a);
    try t.expect(whole.codec == .raw_bytes);
    var entries = try @import("../store/archive.zig").decodeRangeAlloc(a, whole.body, 0, 91);
    defer {
        for (entries.items) |entry| a.free(entry);
        entries.deinit(a);
    }
    try t.expectEqual(2, entries.items.len);
    try t.expect(std.mem.indexOf(u8, entries.items[0], "find it") != null);
    const tool = try shared.protocol.parse(shared.protocol.Entry, a, entries.items[1]);
    defer tool.deinit();
    try t.expect(tool.value.DetailDeferred == true and tool.value.Text.len == 0);
    try t.expectEqual(90, tool.value.Seq);
    const db = d.history_reader.?.db;
    try t.expect(c_sqlite.sqlite3_get_autocommit(db) != 0);
    const detail =
        \\{"ThreadID":"t","AfterSeq":89,"Before":91,"Limit":1,"Compact":true}
    ;
    const response = try d.dispatchRpc("history", "", detail, true);
    defer response.deinit(a);
    const result = try shared.protocol.parse(shared.protocol.History, a, response.body);
    defer result.deinit();
    try t.expect(result.value.HasNewer == false);
    try t.expectEqualStrings(&bytes, result.value.Entries.?[0].Text);
    try t.expect(result.value.Entries.?[0].DetailDeferred == null);
    try d.store.upsertTimelineEntry("output", "t", "r", 90,
        \\{"ID":"output","Kind":"tool","Seq":90,"Text":"updated"}
    );
    const newer = try d.dispatchRpc("history", "", detail, true);
    defer newer.deinit(a);
    try t.expect(std.mem.indexOf(u8, newer.body, "updated") != null);
    try t.expect(d.history_reader.?.db == db and c_sqlite.sqlite3_get_autocommit(db) != 0);
    try t.expectError(error.InvalidHistoryRange, d.dispatchRpc("history", "",
        \\{"ThreadID":"t","AfterSeq":90,"Before":90,"Compact":true}
    , true));
    try t.expect(c_sqlite.sqlite3_get_autocommit(db) != 0);
    const markers = try d.dispatchRpc("thread.markers", "", "{\"ThreadID\":\"t\"}", true);
    defer markers.deinit(a);
    try t.expect(std.mem.indexOf(u8, markers.body, "find it") != null);
    const updated = try d.dispatchRpc("thread.markers", "", "{\"ThreadID\":\"t\"}", true);
    defer updated.deinit(a);
    try t.expectEqualStrings(markers.body, updated.body);
}

test "Issue #13: startup orphan reconciliation clears crashed running runs so threads never deadlock" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);

    // Simulate a crashed daemon that left a `running` run in SQLite.
    {
        var st = try Store.open(a, dir);
        defer st.close();
        try st.upsertProject("p1", "/tmp/orphan", "{\"ID\":\"p1\",\"Path\":\"/tmp/orphan\",\"Name\":\"O\"}");
        try st.upsertThread("t1", "p1", "/tmp/orphan", 1, "hot", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"codex\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"codex\"}");
        try st.upsertRun("r-orphan", "t1", "running", 1, "{\"ID\":\"r-orphan\",\"ThreadID\":\"t1\",\"State\":\"running\"}", "{\"ID\":\"r-orphan\",\"ThreadID\":\"t1\",\"State\":\"running\"}");
    }

    // Reopening Daemon reconciles `r-orphan` -> `interrupted` automatically!
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const raw = (try d.store.getRunJsonAlloc("r-orphan")) orelse return error.NotFound;
    defer a.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"interrupted\"") != null);
    try std.testing.expect((try d.store.getActiveRunJsonForThreadAlloc("t1")) == null);
}

test "Issue #80: restart interrupts the previous writer and resumes each thread's queue in persisted order" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    {
        var st = try Store.open(a, dir);
        defer st.close();
        try st.upsertProject("p", dir, "{\"ID\":\"p\"}");
        for ([_][]const u8{ "one", "two" }, 1..) |tid, i| {
            const raw = try std.json.Stringify.valueAlloc(a, .{ .ID = tid, .ProjectID = "p", .Worktree = dir, .Runtime = "claude" }, .{});
            defer a.free(raw);
            try st.upsertThread(tid, "p", dir, @intCast(i), "hot", "", raw, raw);
        }
        const old = "{\"ID\":\"old\",\"ThreadID\":\"one\",\"State\":\"running\"}";
        try st.upsertRun("old", "one", "running", 1, old, old);
        // A user can change priority before a restart. Equal ordinals retain insertion order.
        for ([_][]const u8{ "c", "a", "b", "d" }, [_]i64{ 4, 2, 2, 5 }) |id, ordinal| {
            const tid = if (std.mem.eql(u8, id, "d")) "two" else "one";
            const raw = try std.json.Stringify.valueAlloc(a, .{ .ID = id, .ThreadID = tid, .State = "queued", .Input = id, .Kind = "agent" }, .{});
            defer a.free(raw);
            try st.upsertRun(id, tid, "queued", ordinal, raw, raw);
        }
    }
    const d = try Daemon.init(a, dir, "test", "test", "");
    defer d.deinit();
    d.turn_runner_hook = struct {
        fn finish(_: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
            defer {
                spec.deinit(daemon.allocator);
                daemon.allocator.destroy(spec);
                _ = daemon.active_runs.fetchSub(1, .acq_rel);
            }
            const io = std.Io.Threaded.global_single_threaded.io();
            {
                daemon.actor_mu.lockUncancelable(io);
                defer daemon.actor_mu.unlock(io);
                const json = std.json.Stringify.valueAlloc(daemon.allocator, .{ .ID = spec.run_id, .ThreadID = spec.thread_id, .State = "completed" }, .{}) catch unreachable;
                defer daemon.allocator.free(json);
                daemon.store.updateRunJson(spec.run_id, "completed", json) catch unreachable;
            }
            daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
        }
    }.finish;
    try d.recoverRunQueues();
    for (0..500) |_| {
        if (d.active_runs.load(.acquire) == 0) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expectEqual(0, d.active_runs.load(.acquire));
    try t.expectEqual(0, d.thread_leases.count());
    const old = (try d.store.getRunJsonAlloc("old")).?;
    defer a.free(old);
    try t.expect(std.mem.indexOf(u8, old, "\"interrupted\"") != null);
    for ([_][]const u8{ "one", "two" }, [_][]const u8{ "abc", "d" }) |tid, order| {
        const page = try d.store.queryThreadTimelinePageAlloc(tid, 0, 0, 10);
        defer a.free(page.entries_json);
        const entries = try shared.protocol.parse([]const shared.protocol.Entry, a, page.entries_json);
        defer entries.deinit();
        try t.expectEqual(order.len, entries.value.len);
        for (entries.value, 0..) |entry, i| try t.expectEqualStrings(order[i..][0..1], entry.RunID);
    }
}

test "Issue #80: run.send drains an idle backlog, records bad heads and respects needs_reconcile" {
    const t = std.testing;
    const a = t.allocator;
    const d = try Daemon.init(a, ":memory:", "test", "test", "");
    defer d.deinit();
    try d.store.upsertProject("p", "/p", "{\"ID\":\"p\",\"Path\":\"/p\"}");
    const thread = "{\"ID\":\"t\",\"ProjectID\":\"p\",\"Runtime\":\"pi\"}";
    try d.store.upsertThread("t", "p", "/p", 1, "hot", "", thread, thread);
    const bad = "{\"ID\":\"wrong\",\"ThreadID\":\"t\",\"State\":\"queued\"}";
    try d.store.upsertRun("broken", "t", "queued", 1, bad, bad);
    const check = "{\"ID\":\"check\",\"ThreadID\":\"t\",\"State\":\"queued\",\"Kind\":\"check\",\"Input\":\"test\"}";
    try d.store.upsertRun("check", "t", "queued", 2, check, check);
    const waiting = "{\"ID\":\"older\",\"ThreadID\":\"t\",\"State\":\"queued\",\"Input\":\"older\"}";
    try d.store.upsertRun("older", "t", "queued", 3, waiting, waiting);
    const send = try d.dispatchRpc("run.send", "", "{\"ThreadID\":\"t\",\"Text\":\"newer\"}", false);
    defer send.deinit(a);
    const newer = try shared.protocol.parse(shared.protocol.Run, a, send.body);
    defer newer.deinit();
    try t.expectEqualStrings("queued", newer.value.State);
    try t.expectEqualStrings("older", d.thread_leases.get("t").?.run_id);
    try t.expect((try d.store.getRunJsonAlloc("wrong")) == null);
    const page = try d.store.queryThreadTimelinePageAlloc("t", 0, 0, 10);
    defer a.free(page.entries_json);
    const entries = try shared.protocol.parse([]const shared.protocol.Entry, a, page.entries_json);
    defer entries.deinit();
    try t.expectEqual(3, entries.value.len);
    try t.expectEqualStrings("InvalidQueuedRun", entries.value[0].Text);
    try t.expect(std.mem.endsWith(u8, entries.value[1].Text, "WorkspaceNotFound"));
    try t.expectEqualStrings("older", entries.value[2].Text);

    const blocked = "{\"ID\":\"older\",\"ThreadID\":\"t\",\"State\":\"needs_reconcile\"}";
    try d.store.updateRunJson("older", "needs_reconcile", blocked);
    try t.expect(d.releaseThreadLeaseLocked("t", "older", d.thread_leases.get("t").?.epoch));
    try d.recoverRunQueues();
    try t.expect(!d.thread_leases.contains("t"));
    const reconcile = try d.dispatchRpc("run.reconcile", "", "{\"RunID\":\"older\"}", false);
    defer reconcile.deinit(a);
    try t.expectEqualStrings(newer.value.ID, d.thread_leases.get("t").?.run_id);
}

test "cli.config.save persists settings.cli_terminal and a restarted daemon applies it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);
    {
        const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        defer d.deinit();
        const custom = try d.dispatchRpc("cli.config.save", "", "{\"custom_shell_path\":\"shell-path\",\"custom_shell_args\":\"old-arg\"}", false);
        defer custom.deinit(a);
        const saved = try d.dispatchRpc("cli.config.save", "cli-save", "{\"host\":\"builtin\",\"shell\":\"auto\",\"program_resume\":false,\"custom_shell_args\":\"\"}", false);
        defer saved.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, saved.body, "\"program_resume\":false") != null);
        const state = try d.dispatchRpc("settings.get", "", "null", false);
        defer state.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, state.body, "\"cli_terminal\":{") != null);
        try std.testing.expect(std.mem.indexOf(u8, state.body, "\"program_resume\":false") != null);
    }
    const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const caps = try d.dispatchRpc("cli.config.get", "", "null", false);
    defer caps.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, caps.body, "\"program_resume\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, caps.body, "\"custom_shell_path\":\"shell-path\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, caps.body, "old-arg") == null);
}

test "PTY input/resize and health RPCs bypass actor_mu and skip SQLite command receipt fsync" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    // Hold `actor_mu` on a background thread for 150ms to simulate a heavy SQLite transaction.
    const LockHolder = struct {
        daemon: *Daemon,
        locked: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const thread_io = std.Io.Threaded.global_single_threaded.io();
            self.daemon.actor_mu.lockUncancelable(thread_io);
            defer self.daemon.actor_mu.unlock(thread_io);
            self.locked.store(true, .release);
            while (!self.release.load(.acquire)) {
                std.Io.sleep(thread_io, .fromMilliseconds(2), .awake) catch {};
            }
        }
    };
    var holder: LockHolder = .{ .daemon = d };
    var joined = false;
    const t = try std.Thread.spawn(.{}, LockHolder.run, .{&holder});
    defer if (!joined) {
        holder.release.store(true, .release);
        t.join();
    };
    while (!holder.locked.load(.acquire)) {
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }

    // While actor_mu is HELD, lock-free hot-path RPCs must complete without deadlocking!
    const ping_r = try d.dispatchRpc("ping", "cmd-ping-no-receipt", "null", false);
    defer ping_r.deinit(a);
    const cli_r = try d.dispatchRpc("cli.status", "cmd-cli-no-receipt", "{}", false);
    defer cli_r.deinit(a);
    const resize_r = try d.dispatchRpc("cli.pty.resize", "cmd-resize-no-receipt", "{\"block_id\":\"missing\",\"size\":{\"Cols\":120,\"Rows\":40}}", false);
    defer resize_r.deinit(a);
    const relay_r = try d.dispatchRpc("relay.status", "cmd-relay-no-receipt", "{}", false);
    defer relay_r.deinit(a);
    try std.testing.expectError(error.NotFound, d.dispatchRpc("cli.pty.input", "cmd-input-no-receipt", "{\"block_id\":\"missing\",\"input\":\"YQ==\"}", false));

    // Release actor_mu and confirm read-only RPCs with command_id do NOT persist receipts in SQLite.
    holder.release.store(true, .release);
    t.join();
    joined = true;
    const snap_r = try d.dispatchRpc("snapshot", "cmd-snap-no-receipt", "{}", false);
    defer snap_r.deinit(a);
    const set_r = try d.dispatchRpc("settings.get", "cmd-set-no-receipt", "null", false);
    defer set_r.deinit(a);

    const fp_empty = workspace.sha256Hex("{}");
    const fp_null = workspace.sha256Hex("null");
    try std.testing.expect((try d.store.lookupCommandReceipt("cmd-ping-no-receipt", &fp_null)) == null);
    try std.testing.expect((try d.store.lookupCommandReceipt("cmd-snap-no-receipt", &fp_empty)) == null);
    try std.testing.expect((try d.store.lookupCommandReceipt("cmd-set-no-receipt", &fp_null)) == null);
}

/// Helpers for the split-pane tests: dispatchRpc calls and one pane stream over a socket pair.
const PaneRpcTest = struct {
    extern "c" fn socketpair(domain: c_int, sock_type: c_int, protocol: c_int, sv: *[2]std.c.fd_t) c_int;

    fn body(d: *Daemon, method: []const u8, params: []const u8) ![]u8 {
        const res = try d.dispatchRpc(method, "", params, false);
        defer res.deinit(d.allocator);
        return d.allocator.dupe(u8, res.body);
    }

    fn state(d: *Daemon, method: []const u8, params: []const u8) !std.json.Parsed(std.json.Value) {
        const b = try body(d, method, params);
        defer d.allocator.free(b);
        return std.json.parseFromSlice(std.json.Value, d.allocator, b, .{ .allocate = .alloc_always });
    }

    fn int(v: std.json.Value, key: []const u8) i64 {
        const x = v.object.get(key) orelse return -1;
        return if (x == .integer) x.integer else -1;
    }

    /// The "panes" entry with the ID, or null.
    fn paneEntry(v: std.json.Value, id: i64) ?std.json.Value {
        for (v.object.get("panes").?.array.items) |p| if (int(p, "id") == id) return p;
        return null;
    }

    fn paneIds(v: std.json.Value, out: []i64) []i64 {
        var n: usize = 0;
        for (v.object.get("panes").?.array.items) |p| {
            out[n] = int(p, "id");
            n += 1;
        }
        return out[0..n];
    }

    /// Sends text to a pane through terminal.input.
    fn input(d: *Daemon, tid: []const u8, pane: u32, text: []const u8) !void {
        const a = d.allocator;
        const enc = std.base64.standard.Encoder;
        const b64 = try a.alloc(u8, enc.calcSize(text.len));
        defer a.free(b64);
        _ = enc.encode(b64, text);
        const params = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"pane\":{d},\"input\":\"{s}\"}}", .{ tid, pane, b64 });
        defer a.free(params);
        a.free(try body(d, "terminal.input", params));
    }

    const Want = struct {
        text: ?[]const u8 = null,
        active: ?i64 = null,
        min_rev: ?i64 = null,
        ended: bool = false,
        done: bool = false,
    };

    /// One terminal.stream connection served by Daemon.serveTerminalStream.
    const Stream = struct {
        d: *Daemon,
        ctx: Daemon.ConnCtx,
        client: shared.transport.Conn,
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        params: []u8,
        text: std.ArrayList(u8) = .empty,
        frames: usize = 0,
        pane: i64 = -1,
        active: i64 = -1,
        rev: i64 = -1,
        ended: bool = false,

        fn serve(s: *Stream) void {
            s.d.serveTerminalStream(&s.ctx, "req-stream", "terminal.stream", s.params);
            s.done.store(true, .release);
        }

        fn open(d: *Daemon, params: []const u8) !*Stream {
            const a = d.allocator;
            var fds: [2]std.c.fd_t = undefined;
            if (socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
            const s = try a.create(Stream);
            s.* = .{
                .d = d,
                .ctx = .{ .daemon = d, .conn = .{ .inner = fds[0], .is_server = true }, .peer_pid = null },
                .client = .{ .inner = fds[1] },
                .params = try a.dupe(u8, params),
            };
            s.thread = try std.Thread.spawn(.{}, serve, .{s});
            return s;
        }

        /// Closes the client side. The server loop sees the closed peer and returns.
        fn close(s: *Stream) void {
            const a = s.d.allocator;
            s.client.close(a);
            s.thread.join();
            s.ctx.conn.close(a);
            a.free(s.params);
            s.text.deinit(a);
            a.destroy(s);
        }

        /// Reads one update if one arrives within timeout_ms.
        fn pump(s: *Stream, timeout_ms: i32) !void {
            const a = s.d.allocator;
            var pfd = [1]std.c.pollfd{.{ .fd = s.client.inner, .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&pfd, 1, timeout_ms) <= 0) return;
            if (pfd[0].revents & std.c.POLL.IN == 0) return;
            const raw = s.client.readV1Frame(a) catch return;
            const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{ .allocate = .alloc_always });
            defer parsed.deinit();
            const res = parsed.value.object.get("result") orelse return error.StreamError;
            s.frames += 1;
            s.pane = int(res, "pane");
            s.active = int(res, "active");
            s.rev = int(res, "layout_rev");
            if (res.object.get("ended")) |e| s.ended = e == .bool and e.bool;
            if (res.object.get("raw")) |r| if (r == .string and r.string.len > 0) {
                const dec = std.base64.standard.Decoder;
                const n = try dec.calcSizeForSlice(r.string);
                const buf = try a.alloc(u8, n);
                defer a.free(buf);
                try dec.decode(buf, r.string);
                try s.text.appendSlice(a, buf);
            };
        }

        fn matches(s: *Stream, w: Want) bool {
            if (w.text) |t| if (std.mem.indexOf(u8, s.text.items, t) == null) return false;
            if (w.active) |v| if (s.active != v) return false;
            if (w.min_rev) |v| if (s.rev < v) return false;
            if (w.ended and !s.ended) return false;
            if (w.done and !s.done.load(.acquire)) return false;
            return s.frames > 0;
        }

        fn waitUntil(s: *Stream, w: Want) !void {
            var i: usize = 0;
            while (i < 200) : (i += 1) {
                if (s.matches(w)) return;
                try s.pump(50);
            }
            std.debug.print("pane stream timeout: pane={d} active={d} rev={d} ended={} done={} text={s}\n", .{ s.pane, s.active, s.rev, s.ended, s.done.load(.acquire), s.text.items });
            return error.Timeout;
        }
    };
};

test "terminal split panes through dispatchRpc and the pane stream" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const H = PaneRpcTest;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    // A plain /bin/sh keeps the shell output predictable.
    a.free(try d.pty.saveConfigJsonAlloc(a, "{\"shell\":\"custom\",\"custom_shell_path\":\"/bin/sh\"}"));

    const key = "{\"ThreadID\":\"pane-rpc\"";
    a.free(try H.body(d, "terminal.attach", key ++ ",\"size\":{\"Cols\":80,\"Rows\":24}}"));

    // Attach starts one pane, ID 1, active.
    const l0 = try H.state(d, "terminal.layout", key ++ "}");
    defer l0.deinit();
    try std.testing.expectEqual(@as(i64, 1), H.int(l0.value.object.get("layout").?, "pane"));
    try std.testing.expectEqual(@as(i64, 1), H.int(l0.value, "active"));
    const rev0 = H.int(l0.value, "layout_rev");

    // Split right: {split 1, ratio 0.5, a: old, b: new}; the new pane is active.
    {
        const b = try H.body(d, "terminal.split", key ++ ",\"pane\":0,\"vertical\":false}");
        defer a.free(b);
        try std.testing.expect(std.mem.indexOf(u8, b, "\"layout\":{\"split\":1,\"ratio\":0.5,\"a\":{\"pane\":1},\"b\":{\"pane\":2}}") != null);
        try std.testing.expect(std.mem.indexOf(u8, b, "\"active\":2") != null);
    }

    const s1 = try H.Stream.open(d, key ++ ",\"pane\":0}");
    defer s1.close();
    const s2 = try H.Stream.open(d, key ++ ",\"pane\":2}");
    defer s2.close();
    try s1.waitUntil(.{});
    try s2.waitUntil(.{});
    // Pane 0 selects the first pane in tree order.
    try std.testing.expectEqual(@as(i64, 1), s1.pane);
    try std.testing.expectEqual(@as(i64, 2), s2.pane);
    try std.testing.expectEqual(@as(i64, 2), s2.active);
    try std.testing.expect(s2.rev > rev0);

    // Input with a pane goes to that pane only. Pane 0 goes to the active pane.
    try H.input(d, "pane-rpc", 2, "echo \"P2=[$KEPHAL_PANE_ID]\"\n");
    try s2.waitUntil(.{ .text = "P2=[thread:pane-rpc:2]" });
    try H.input(d, "pane-rpc", 0, "echo \"P0=[$KEPHAL_PANE_ID]\"\n");
    try s2.waitUntil(.{ .text = "P0=[thread:pane-rpc:2]" });
    try H.input(d, "pane-rpc", 1, "echo \"P1=[$KEPHAL_PANE_ID]\"\n");
    try s1.waitUntil(.{ .text = "P1=[thread:pane-rpc:1]" });
    try std.testing.expect(std.mem.indexOf(u8, s1.text.items, "P2=[thread") == null);

    // Focus raises layout_rev and sends a heartbeat to every pane stream.
    const f = try H.state(d, "terminal.focus", key ++ ",\"pane\":1}");
    defer f.deinit();
    try std.testing.expectEqual(@as(i64, 1), H.int(f.value, "active"));
    const frev = H.int(f.value, "layout_rev");
    try s2.waitUntil(.{ .active = 1, .min_rev = frev });
    try s1.waitUntil(.{ .active = 1, .min_rev = frev });

    // Unknown panes or splits fail with PaneNotFound. Bad values fail with InvalidParams.
    try std.testing.expectError(error.PaneNotFound, d.dispatchRpc("terminal.focus", "", key ++ ",\"pane\":99}", false));
    try std.testing.expectError(error.PaneNotFound, d.dispatchRpc("terminal.split", "", key ++ ",\"pane\":99}", false));
    try std.testing.expectError(error.PaneNotFound, d.dispatchRpc("terminal.closePane", "", key ++ ",\"pane\":99}", false));
    try std.testing.expectError(error.PaneNotFound, d.dispatchRpc("terminal.input", "", key ++ ",\"pane\":99,\"input\":\"YQ==\"}", false));
    try std.testing.expectError(error.PaneNotFound, d.dispatchRpc("terminal.resize", "", key ++ ",\"pane\":99,\"size\":{\"Cols\":80,\"Rows\":24}}", false));
    try std.testing.expectError(error.InvalidParams, d.dispatchRpc("terminal.resize", "", key ++ ",\"pane\":1,\"size\":{\"Cols\":501,\"Rows\":24}}", false));
    try std.testing.expectError(error.PaneNotFound, d.dispatchRpc("terminal.ratio", "", key ++ ",\"split\":9,\"ratio\":0.5}", false));
    try std.testing.expectError(error.InvalidParams, d.dispatchRpc("terminal.ratio", "", key ++ ",\"split\":1,\"ratio\":1e999}", false));
    try std.testing.expectError(error.NotFound, d.dispatchRpc("terminal.layout", "", "{\"ThreadID\":\"no-such-terminal\"}", false));

    // Ratio clamps to 0.15..0.85.
    {
        const b = try H.body(d, "terminal.ratio", key ++ ",\"split\":1,\"ratio\":2}");
        defer a.free(b);
        try std.testing.expect(std.mem.indexOf(u8, b, "\"ratio\":0.85") != null);
        const b2 = try H.body(d, "terminal.ratio", key ++ ",\"split\":1,\"ratio\":0.01}");
        defer a.free(b2);
        try std.testing.expect(std.mem.indexOf(u8, b2, "\"ratio\":0.15") != null);
    }

    // A terminal has at most 8 panes.
    var i: usize = 0;
    while (i < 6) : (i += 1) a.free(try H.body(d, "terminal.split", key ++ ",\"pane\":1,\"vertical\":true}"));
    try std.testing.expectError(error.PaneLimit, d.dispatchRpc("terminal.split", "", key ++ ",\"pane\":1}", false));

    // closePane removes the leaf. The closed pane's stream sends ended=true and ends.
    {
        const c = try H.state(d, "terminal.closePane", key ++ ",\"pane\":2}");
        defer c.deinit();
        try std.testing.expect(H.paneEntry(c.value, 2) == null);
    }
    try s2.waitUntil(.{ .ended = true, .done = true });
    var pane_id: u32 = 3;
    while (pane_id <= 8) : (pane_id += 1) {
        const p = try std.fmt.allocPrint(a, "{s},\"pane\":{d}}}", .{ key, pane_id });
        defer a.free(p);
        a.free(try H.body(d, "terminal.closePane", p));
    }
    try std.testing.expectError(error.LastPane, d.dispatchRpc("terminal.closePane", "", key ++ ",\"pane\":1}", false));

    // An exited pane stays in the layout with ended=true and its exit_code
    // (contract amendment 1). IDs are not reused: the next split is pane 9.
    {
        const sp = try H.state(d, "terminal.split", key ++ ",\"pane\":1}");
        defer sp.deinit();
        try std.testing.expectEqual(@as(i64, 9), H.int(sp.value, "active"));
    }
    const s9 = try H.Stream.open(d, key ++ ",\"pane\":9}");
    defer s9.close();
    try H.input(d, "pane-rpc", 9, "exit 3\n");
    try s9.waitUntil(.{ .ended = true, .done = true });
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const l = try H.state(d, "terminal.layout", key ++ "}");
        defer l.deinit();
        const e = H.paneEntry(l.value, 9) orelse return error.PaneMissing;
        const ended = if (e.object.get("ended")) |v| v == .bool and v.bool else false;
        if (ended) {
            try std.testing.expectEqual(@as(i64, 3), H.int(e, "exit_code"));
            // The active pane exited and pane 1 still runs, so pane 1 becomes active.
            try std.testing.expectEqual(@as(i64, 1), H.int(l.value, "active"));
            var ids_buf: [8]i64 = undefined;
            try std.testing.expectEqualSlices(i64, &.{ 1, 9 }, H.paneIds(l.value, &ids_buf));
            break;
        }
        if (tries > 200) return error.Timeout;
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    // Pane 1 still runs.
    try H.input(d, "pane-rpc", 0, "echo \"ALIVE=[$((40+2))]\"\n");
    try s1.waitUntil(.{ .text = "ALIVE=[42]" });

    // The last running pane exits: the terminal ends and its stream ends.
    try H.input(d, "pane-rpc", 1, "exit\n");
    try s1.waitUntil(.{ .ended = true, .done = true });
    tries = 0;
    while (true) : (tries += 1) {
        if (d.dispatchRpc("terminal.layout", "", key ++ "}", false)) |res| {
            res.deinit(a);
        } else |err| {
            try std.testing.expectEqual(error.NotFound, err);
            break;
        }
        if (tries > 200) return error.Timeout;
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
}

test "Image-only run.send persists attachments on run/timeline and global run ordinals stay visible in snapshot" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", ":memory:");
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/img-test\",\"Name\":\"Img\"}", false);
    defer p.deinit(a);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer pp.deinit();

    // Create an older thread and seed 270 completed runs with high global ordinals (simulating shared ~/.kephal DB)
    const old_tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"OldChat\",\"Runtime\":\"codex\"}}", .{pp.value.ID});
    defer a.free(old_tc);
    const old_t = try d.dispatchRpc("thread.create", "", old_tc, false);
    defer old_t.deinit(a);
    const old_pt = try shared.protocol.parse(shared.protocol.Thread, a, old_t.body);
    defer old_pt.deinit();

    var i: i64 = 1;
    while (i <= 270) : (i += 1) {
        const rid = try std.fmt.allocPrint(a, "old-run-{d}", .{i});
        defer a.free(rid);
        const rj = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"ThreadID\":\"{s}\",\"State\":\"completed\"}}", .{ rid, old_pt.value.ID });
        defer a.free(rj);
        try d.store.upsertRun(rid, old_pt.value.ID, "completed", 10000 + i, rj, rj);
    }

    const tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"ImgChat\",\"Runtime\":\"codex\"}}", .{pp.value.ID});
    defer a.free(tc);
    const t = try d.dispatchRpc("thread.create", "", tc, false);
    defer t.deinit(a);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer pt.deinit();

    // Pure image message (empty Text, single PNG attachment) MUST succeed (never InvalidParams!)
    const send_p = try std.fmt.allocPrint(a,
        \\{{"ThreadID":"{s}","Text":"","Attachments":[{{"name":"shot.png","path":"/tmp/shot.png","sizeBytes":1234}}]}}
    , .{pt.value.ID});
    defer a.free(send_p);
    const sr = try d.dispatchRpc("run.send", "", send_p, false);
    defer sr.deinit(a);
    const pr = try shared.protocol.parse(shared.protocol.Run, a, sr.body);
    defer pr.deinit();
    try std.testing.expectEqualStrings("running", pr.value.State);
    try std.testing.expect(pr.value.Attachments != null and pr.value.Attachments.?.len == 1);
    try std.testing.expectEqualStrings("image/png", pr.value.Attachments.?[0].mimeType);

    // Snapshot MUST include this brand-new active run even though 270 older runs have ordinals > 10000!
    const snap_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{pt.value.ID});
    defer a.free(snap_p);
    const snap = try d.dispatchRpc("snapshot", "", snap_p, false);
    defer snap.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, snap.body, pr.value.ID) != null);
    try std.testing.expect(std.mem.indexOf(u8, snap.body, "\"mimeType\":\"image/png\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap.body, "\"path\":\"/tmp/shot.png\"") != null);
}

const c_sqlite = @import("../c_libs.zig").sqlite;

/// Rows that name the thread in any table with a `*thread_id` column, rows that name one of its runs
/// (captured in `temp.owned_runs` before the delete) in any table with a `*run_id` column, and its
/// `threads` row. The `ThreadDeleted` event is the tombstone that clients replay, so it is not counted.
fn issue16OwnedRows(a: Allocator, db: *c_sqlite.Db, thread_id: []const u8) !i64 {
    var pairs: std.ArrayList([2][]u8) = .empty;
    defer {
        for (pairs.items) |pair| for (pair) |s| a.free(s);
        pairs.deinit(a);
    }
    {
        const sql = "SELECT m.name, p.name FROM sqlite_master m JOIN pragma_table_info(m.name) p " ++
            "WHERE m.type='table' AND (p.name LIKE '%thread_id' OR p.name LIKE '%run_id')";
        var stmt: ?*c_sqlite.Stmt = null;
        if (c_sqlite.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != c_sqlite.OK) return error.SqlitePrepareFailed;
        defer _ = c_sqlite.sqlite3_finalize(stmt.?);
        while (c_sqlite.sqlite3_step(stmt.?) == c_sqlite.ROW) {
            const table = try a.dupe(u8, c_sqlite.columnSlice(stmt.?, 0));
            errdefer a.free(table);
            try pairs.append(a, .{ table, try a.dupe(u8, c_sqlite.columnSlice(stmt.?, 1)) });
        }
    }
    try std.testing.expect(pairs.items.len >= 18);
    var total = try issue16Scalar(db, "SELECT COUNT(*) FROM threads WHERE id=?1", thread_id);
    for (pairs.items) |pair| {
        const by_thread = std.mem.endsWith(u8, pair[1], "thread_id");
        const sql = try std.fmt.allocPrint(a, "SELECT COUNT(*) FROM \"{s}\" WHERE \"{s}\" {s}{s}", .{
            pair[0],
            pair[1],
            if (by_thread) "=?1" else "IN (SELECT run_id FROM temp.owned_runs WHERE thread_id=?1)",
            if (std.mem.eql(u8, pair[0], "events")) " AND kind<>'ThreadDeleted'" else "",
        });
        defer a.free(sql);
        total += try issue16Scalar(db, sql, thread_id);
    }
    return total;
}

fn issue16Scalar(db: *c_sqlite.Db, sql: []const u8, bind: []const u8) !i64 {
    var stmt: ?*c_sqlite.Stmt = null;
    if (c_sqlite.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != c_sqlite.OK) return error.SqlitePrepareFailed;
    defer _ = c_sqlite.sqlite3_finalize(stmt.?);
    try c_sqlite.bindText(stmt.?, 1, bind);
    if (c_sqlite.sqlite3_step(stmt.?) != c_sqlite.ROW) return error.SqliteStepFailed;
    return c_sqlite.sqlite3_column_int64(stmt.?, 0);
}

test "Issue #16: thread.delete removes every row of a stopped thread and refuses a thread with an active run" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", ":memory:");
    defer d.deinit();
    const db = d.store.db;

    const pr = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/issue16\",\"Name\":\"Issue16\"}", false);
    defer pr.deinit(a);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, pr.body);
    defer pp.deinit();

    // gone: deleted. kept: has an active run, is refused, and must stay complete.
    // worker: the subagent child of a task of gone; it stays as a thread of its own.
    var ids: [3][]u8 = undefined;
    for (&ids, [_][]const u8{ "Gone", "Kept", "Worker" }) |*id, title| {
        const tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"{s}\",\"Runtime\":\"codex\"}}", .{ pp.value.ID, title });
        defer a.free(tc);
        const t = try d.dispatchRpc("thread.create", "", tc, false);
        defer t.deinit(a);
        const pt = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
        defer pt.deinit();
        id.* = try a.dupe(u8, pt.value.ID);
    }
    defer for (ids) |id| a.free(id);
    const gone, const kept, const worker = ids;

    // The first send starts a run; the second send to gone waits as a queued message. Both carry an attachment.
    for ([_][]const u8{ gone, gone, kept }, 0..) |tid, i| {
        const sp = try std.fmt.allocPrint(a,
            \\{{"ThreadID":"{s}","Text":"message {d}","Attachments":[{{"name":"shot.png","path":"/tmp/shot.png","sizeBytes":1234}}]}}
        , .{ tid, i });
        defer a.free(sp);
        const sr = try d.dispatchRpc("run.send", "", sp, false);
        sr.deinit(a);
    }
    try std.testing.expectEqual(@as(i64, 1), try issue16Scalar(db, "SELECT COUNT(*) FROM runs WHERE thread_id=?1 AND state='queued'", gone));

    // Rows in every other thread-keyed table, as a database upgraded from the Go app holds them.
    for ([_][]const u8{ gone, kept }, [_][]const u8{ worker, kept }) |tid, task_worker| {
        const seed_run = try std.fmt.allocPrint(a, "seed-{s}", .{tid});
        defer a.free(seed_run);
        try d.store.upsertRun(seed_run, tid, "completed", 1, "{}", "{}");
        try d.store.upsertTimelineEntry(seed_run, tid, seed_run, 1, "{\"Kind\":\"user\",\"Text\":\"seed\"}");
        const sql = try std.fmt.allocPrintSentinel(a,
            \\INSERT INTO tasks(id,source_thread_id,target_thread_id,worker_thread_id,ordinal,data) VALUES('task-{[t]s}','{[t]s}','{[t]s}','{[w]s}',1,'{{}}');
            \\INSERT INTO messages(id,task_id,sender_thread_id,target_thread_id,kind) VALUES('msg-{[t]s}','task-{[t]s}','{[t]s}','{[t]s}','request');
            \\INSERT INTO mailbox_notes(id,task_id,sender_thread_id,target_thread_id) VALUES('note-{[t]s}','task-{[t]s}','{[t]s}','{[t]s}');
            \\INSERT INTO reviews(id,task_id,run_id,attempt,data) VALUES('rev-{[t]s}','task-{[t]s}','seed-{[t]s}',1,'{{}}');
            \\INSERT INTO artifacts(id,run_id,data) VALUES('art-{[t]s}','seed-{[t]s}','{{}}');
            \\INSERT INTO published_artifacts(thread_id,name,revision,artifact_id,data) VALUES('{[t]s}','out',1,'art-{[t]s}','{{}}');
            \\INSERT INTO approvals(id,run_id,state,data) VALUES('appr-{[t]s}','seed-{[t]s}','resolved','{{}}');
            \\INSERT INTO outbox(run_id,state,ordinal) VALUES('seed-{[t]s}','done',1);
            \\INSERT INTO leases(thread_id,run_id) VALUES('{[t]s}','seed-{[t]s}');
            \\INSERT INTO run_usage(run_id,thread_id) VALUES('seed-{[t]s}','{[t]s}');
            \\INSERT INTO timeline_chunks(thread_id,run_id,min_seq,max_seq,entry_count,raw_bytes,payload) VALUES('{[t]s}','seed-{[t]s}',1,1,1,1,x'00');
            \\INSERT INTO blobs(digest,kind,created_at) VALUES('blob-{[t]s}','image','now');
            \\INSERT INTO thread_blobs(thread_id,digest) VALUES('{[t]s}','blob-{[t]s}');
            \\INSERT OR IGNORE INTO dag_runs(id,workflow_id,workflow_name,snapshot_json,state,created_at,updated_at) VALUES('dag-16','wf','WF','{{}}','done',0,0);
            \\INSERT INTO dag_node_states(dag_run_id,node_id,state,last_run_id,updated_at) VALUES('dag-16','node-{[t]s}','done','seed-{[t]s}',0);
            \\INSERT INTO dag_node_attempts(dag_run_id,node_id,attempt,thread_id,run_id,state,started_at) VALUES('dag-16','node-{[t]s}',1,'{[t]s}','seed-{[t]s}','done',0);
        , .{ .t = tid, .w = task_worker }, 0);
        defer a.free(sql);
        try c_sqlite.exec(db, sql);
    }
    try c_sqlite.exec(db, "CREATE TEMP TABLE owned_runs AS SELECT thread_id, id AS run_id FROM runs");
    const gone_before = try issue16OwnedRows(a, db, gone);
    const kept_before = try issue16OwnedRows(a, db, kept);
    try std.testing.expect(gone_before >= 25);

    const del_gone = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{gone});
    defer a.free(del_gone);
    const del_kept = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\"}}", .{kept});
    defer a.free(del_kept);

    // A live writer lease refuses the delete; the GUI shows the "conflict" error.
    try std.testing.expectError(error.ThreadRunning, d.dispatchRpc("thread.delete", "", del_kept, false));
    try std.testing.expectError(error.ThreadRunning, d.dispatchRpc("thread.delete", "", del_gone, false));
    try std.testing.expectEqualStrings("conflict", Daemon.rpcErrorCode(error.ThreadRunning));

    // Without the lease, the running row in SQLite still refuses it (another client's run).
    const lease = d.thread_leases.get(gone).?;
    const active_run = try a.dupe(u8, lease.run_id);
    defer a.free(active_run);
    try std.testing.expect(d.releaseThreadLeaseLocked(gone, active_run, lease.epoch));
    try std.testing.expectError(error.ThreadRunning, d.dispatchRpc("thread.delete", "", del_gone, false));
    try std.testing.expectEqual(gone_before, try issue16OwnedRows(a, db, gone));
    try std.testing.expectEqual(kept_before, try issue16OwnedRows(a, db, kept));

    // The run ends. The queued message still waits, and the delete removes all of it.
    try d.store.updateRunJson(active_run, "completed", "{}");
    const ok = try d.dispatchRpc("thread.delete", "", del_gone, false);
    defer ok.deinit(a);
    try std.testing.expectEqualStrings("true", ok.body);

    try std.testing.expectEqual(@as(i64, 0), try issue16OwnedRows(a, db, gone));
    try std.testing.expectEqual(@as(i64, 1), try issue16Scalar(db, "SELECT COUNT(*) FROM events WHERE thread_id=?1 AND kind='ThreadDeleted'", gone));
    try std.testing.expectEqual(kept_before, try issue16OwnedRows(a, db, kept));
    // DAG history and shared blobs stay; only their link to the deleted thread goes.
    try std.testing.expectEqual(@as(i64, 2), try issue16Scalar(db, "SELECT COUNT(*) FROM dag_node_attempts WHERE dag_run_id=?1", "dag-16"));
    const gone_blob = try std.fmt.allocPrint(a, "blob-{s}", .{gone});
    defer a.free(gone_blob);
    try std.testing.expectEqual(@as(i64, 1), try issue16Scalar(db, "SELECT COUNT(*) FROM blobs WHERE digest=?1", gone_blob));

    const snap = try d.dispatchRpc("snapshot", "", "{}", false);
    defer snap.deinit(a);
    const ps = try shared.protocol.parse(shared.protocol.Snapshot, a, snap.body);
    defer ps.deinit();
    var listed_kept = false;
    var listed_worker = false;
    for (ps.value.Threads orelse &.{}) |t| {
        try std.testing.expect(!std.mem.eql(u8, t.ID, gone));
        listed_kept = listed_kept or std.mem.eql(u8, t.ID, kept);
        listed_worker = listed_worker or std.mem.eql(u8, t.ID, worker);
    }
    try std.testing.expect(listed_kept and listed_worker);
    try std.testing.expectError(error.NotFound, d.dispatchRpc("thread.delete", "", del_gone, false));
}

test "AGY, Pi and Claude live steering, queued image promotion and run.edit attachments" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", ":memory:");
    defer d.deinit();

    const p_res = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/steer-all\",\"Name\":\"SteerAll\"}", false);
    defer p_res.deinit(a);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, p_res.body);
    defer pp.deinit();

    const t_p = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"AGYSteer\",\"Runtime\":\"agy\"}}", .{pp.value.ID});
    defer a.free(t_p);
    const t_res = try d.dispatchRpc("thread.create", "", t_p, false);
    defer t_res.deinit(a);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_res.body);
    defer pt.deinit();

    const r1_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"first agy turn\"}}", .{pt.value.ID});
    defer a.free(r1_p);
    const r1 = try d.dispatchRpc("run.send", "", r1_p, false);
    defer r1.deinit(a);
    const pr1 = try shared.protocol.parse(shared.protocol.Run, a, r1.body);
    defer pr1.deinit();

    // Enqueue a follow-up while first turn is running
    const r2_p = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Text\":\"queued draft\"}}", .{pt.value.ID});
    defer a.free(r2_p);
    const r2 = try d.dispatchRpc("run.send", "", r2_p, false);
    defer r2.deinit(a);
    const pr2 = try shared.protocol.parse(shared.protocol.Run, a, r2.body);
    defer pr2.deinit();
    try std.testing.expectEqualStrings("queued", pr2.value.State);

    // 1. run.edit can add image attachments (even with empty text!) and update attachments
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = "\x89PNG\r\n\x1a\nfake" });
    const img_path = try tmp.dir.realPathFileAlloc(io, "a.png", a);
    defer a.free(img_path);

    const edit_img_p = try std.fmt.allocPrint(
        a,
        "{{\"RunID\":\"{s}\",\"Text\":\"\",\"Attachments\":[{{\"name\":\"a.png\",\"path\":{f},\"sizeBytes\":12}}]}}",
        .{ pr2.value.ID, std.json.fmt(img_path, .{}) },
    );
    defer a.free(edit_img_p);
    const edit_img_r = try d.dispatchRpc("run.edit", "", edit_img_p, false);
    defer edit_img_r.deinit(a);
    const pe1 = try shared.protocol.parse(shared.protocol.Run, a, edit_img_r.body);
    defer pe1.deinit();
    try std.testing.expectEqualStrings("", pe1.value.Input);
    try std.testing.expect(pe1.value.Attachments != null and pe1.value.Attachments.?.len == 1);
    try std.testing.expectEqualStrings("image/png", pe1.value.Attachments.?[0].mimeType);

    // 2. Register live AGY control and promote queued run with EMPTY Mode -> auto-selects "steer"!
    var agy_stdin = try tmp.dir.createFile(io, "agy_stdin.jsonl", .{ .read = true, .truncate = true });
    defer agy_stdin.close(io);
    var in_flight: std.atomic.Value(i32) = .init(1);
    var steer_split: std.atomic.Value(bool) = .init(false);
    d.registerAgyControl(pr1.value.ID, pt.value.ID, 1, io, &agy_stdin, "agy-sid-77", &in_flight, &steer_split);
    defer d.unregisterCodexControl(pr1.value.ID);

    const prom_p = try std.fmt.allocPrint(a, "{{\"RunID\":\"{s}\"}}", .{pr2.value.ID});
    defer a.free(prom_p);
    const prom_r = try d.dispatchRpc("run.promote", "", prom_p, false);
    defer prom_r.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, prom_r.body, "\"Mode\":\"steer\"") != null);
    try std.testing.expectEqual(@as(i32, 2), in_flight.load(.acquire));
    try std.testing.expect(steer_split.load(.acquire));

    const agy_written = try tmp.dir.readFileAlloc(io, "agy_stdin.jsonl", a, .limited(64 * 1024));
    defer a.free(agy_written);
    try std.testing.expect(std.mem.indexOf(u8, agy_written, "\"method\":\"session/prompt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agy_written, "\"sessionId\":\"agy-sid-77\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agy_written, "a.png") != null);

    // 3. Switch live control to Pi and send direct run.steer with image -> encodes base64 images array!
    var pi_stdin = try tmp.dir.createFile(io, "pi_stdin.jsonl", .{ .read = true, .truncate = true });
    defer pi_stdin.close(io);
    steer_split.store(false, .release);
    d.registerPiControl(pr1.value.ID, pt.value.ID, 1, io, &pi_stdin, &steer_split);

    const pi_steer_p = try std.fmt.allocPrint(
        a,
        "{{\"ThreadID\":\"{s}\",\"RunID\":\"{s}\",\"Text\":\"look at this\",\"Attachments\":[{{\"name\":\"a.png\",\"path\":{f},\"mimeType\":\"image/png\",\"sizeBytes\":12}}]}}",
        .{ pt.value.ID, pr1.value.ID, std.json.fmt(img_path, .{}) },
    );
    defer a.free(pi_steer_p);
    const pi_steer_r = try d.dispatchRpc("run.steer", "", pi_steer_p, false);
    defer pi_steer_r.deinit(a);
    try std.testing.expect(steer_split.load(.acquire));

    const pi_written = try tmp.dir.readFileAlloc(io, "pi_stdin.jsonl", a, .limited(64 * 1024));
    defer a.free(pi_written);
    try std.testing.expect(std.mem.indexOf(u8, pi_written, "\"type\":\"steer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pi_written, "\"message\":\"look at this\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pi_written, "\"images\":[{\"type\":\"image\"") != null);

    // 4. Switch live control to Claude Code and send direct run.steer with image ->
    // emits control_request(interrupt) + stream-json user message with base64 image block,
    // tracks in-flight count, and atomically unregisters on the final result.
    var claude_stdin = try tmp.dir.createFile(io, "claude_stdin.jsonl", .{ .read = true, .truncate = true });
    defer claude_stdin.close(io);
    var claude_in_flight: std.atomic.Value(i32) = .init(1);
    steer_split.store(false, .release);
    d.registerClaudeControl(pr1.value.ID, pt.value.ID, 1, io, &claude_stdin, &claude_in_flight, &steer_split);
    try std.testing.expect(d.canSteerRun(pr1.value.ID));

    const claude_steer_p = try std.fmt.allocPrint(
        a,
        "{{\"ThreadID\":\"{s}\",\"RunID\":\"{s}\",\"Text\":\"pivot to zig\",\"Attachments\":[{{\"name\":\"a.png\",\"path\":{f},\"mimeType\":\"image/png\",\"sizeBytes\":12}}]}}",
        .{ pt.value.ID, pr1.value.ID, std.json.fmt(img_path, .{}) },
    );
    defer a.free(claude_steer_p);
    const claude_steer_r = try d.dispatchRpc("run.steer", "", claude_steer_p, false);
    defer claude_steer_r.deinit(a);
    try std.testing.expect(steer_split.load(.acquire));
    try std.testing.expectEqual(@as(i32, 2), claude_in_flight.load(.acquire));

    const claude_written = try tmp.dir.readFileAlloc(io, "claude_stdin.jsonl", a, .limited(64 * 1024));
    defer a.free(claude_written);
    try std.testing.expect(std.mem.indexOf(u8, claude_written, "\"type\":\"control_request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude_written, "\"subtype\":\"interrupt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude_written, "\"type\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude_written, "\"type\":\"image\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude_written, "pivot to zig") != null);

    // #78: a pasted PNG survives queueing and promotion on the same writer.
    const queued_p = try std.json.Stringify.valueAlloc(a, .{
        .ThreadID = pt.value.ID,
        .Text = "queued screenshot",
        .Attachments = &.{.{ .name = "a.png", .path = img_path, .mimeType = "image/png", .sizeBytes = 12 }},
    }, .{});
    defer a.free(queued_p);
    const queued = try d.dispatchRpc("run.send", "", queued_p, false);
    defer queued.deinit(a);
    const qr = try shared.protocol.parse(shared.protocol.Run, a, queued.body);
    defer qr.deinit();
    try std.testing.expectEqualStrings("queued", qr.value.State);
    const promote = try std.json.Stringify.valueAlloc(a, .{ .RunID = qr.value.ID, .Mode = "steer", .ActiveRunID = pr1.value.ID }, .{});
    defer a.free(promote);
    const promoted = try d.dispatchRpc("run.promote", "", promote, false);
    defer promoted.deinit(a);
    try std.testing.expectError(error.Conflict, d.dispatchRpc("run.promote", "", promote, false));
    const both = try tmp.dir.readFileAlloc(io, "claude_stdin.jsonl", a, .limited(64 * 1024));
    defer a.free(both);
    const second = both[claude_written.len..];
    try std.testing.expectEqual(1, std.mem.count(u8, second, "\"type\":\"user\""));
    try std.testing.expect(std.mem.indexOf(u8, second, "queued screenshot") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"media_type\":\"image/png\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "iVBORw0KGgpmYWtl") != null);
    try std.testing.expectEqual(@as(i32, 3), claude_in_flight.load(.acquire));

    // First result belongs to the interrupted initial turn -> stays alive (returns true).
    try std.testing.expect(d.consumeClaudeResult(pr1.value.ID));
    try std.testing.expect(d.canSteerRun(pr1.value.ID));
    try std.testing.expect(d.consumeClaudeResult(pr1.value.ID));
    // Only the result for the last steer unregisters the control.
    try std.testing.expect(!d.consumeClaudeResult(pr1.value.ID));
    try std.testing.expect(!d.canSteerRun(pr1.value.ID));
}

test "prepare_restart refuses a busy daemon, then drains and stops in one step" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    // A running auth login counts as work: ping reports it and restart refuses.
    try d.auth_mgr.jobs.ensureTotalCapacity(a, 1);
    const job = try a.create(@TypeOf(d.auth_mgr.jobs.get("").?.*));
    job.* = .{ .mgr = &d.auth_mgr, .runtime = try a.dupe(u8, "codex"), .action = try a.dupe(u8, "login"), .state = try a.dupe(u8, "running") };
    d.auth_mgr.jobs.putAssumeCapacity(job.runtime, job);
    const ping = try d.dispatchRpc("ping", "", "", false);
    defer ping.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, ping.body, "\"ActiveJobs\":1") != null);
    try std.testing.expectError(error.DaemonBusy, d.dispatchRpc("daemon.prepare_restart", "", "", false));
    try std.testing.expect(!d.stopping.load(.acquire));

    a.free(job.state);
    job.state = try a.dupe(u8, "succeeded");
    _ = d.active_runs.fetchAdd(1, .acq_rel);
    try std.testing.expectError(error.DaemonBusy, d.dispatchRpc("daemon.prepare_restart", "", "", false));
    _ = d.active_runs.fetchSub(1, .acq_rel);

    const ok = try d.dispatchRpc("daemon.prepare_restart", "", "", false);
    defer ok.deinit(a);
    try std.testing.expect(d.draining.load(.acquire));
    try std.testing.expect(d.stopping.load(.acquire));
    // A draining daemon refuses new work and still answers reads.
    try std.testing.expectError(error.DaemonRestarting, d.dispatchRpc("run.send", "", "{}", false));
    try std.testing.expectError(error.DaemonRestarting, d.dispatchRpc("runtime.auth.login", "", "{}", false));
    const ping2 = try d.dispatchRpc("ping", "", "", false);
    defer ping2.deinit(a);
}

test "blocking router runs before actor_mu and falls through on null" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const Probe = struct {
        fn route(ctx: *anyopaque, method: []const u8, _: []const u8, _: []const u8) anyerror!?[]u8 {
            const dd: *Daemon = @ptrCast(@alignCast(ctx));
            if (!std.mem.eql(u8, method, "test.wait")) return null;
            // actor_mu is free here, so a blocking handler can take it for short store work.
            if (!dd.actor_mu.tryLock()) return error.ActorMuHeld;
            dd.actor_mu.unlock(std.Io.Threaded.global_single_threaded.io());
            return try dd.allocator.dupe(u8, "{\"waited\":true}");
        }
        fn none(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror!?[]u8 {
            return null;
        }
    };
    d.setExtraRouter(d, Probe.none);
    d.setBlockingRouter(Probe.route);

    const res = try d.dispatchRpc("test.wait", "", "{}", false);
    defer res.deinit(a);
    try std.testing.expectEqualStrings("{\"waited\":true}", res.body);

    // A null from the blocking router keeps the normal locked path.
    const ping = try d.dispatchRpc("ping", "", "null", false);
    defer ping.deinit(a);
    try std.testing.expect(ping.body.len > 0);
}

test "Pi OAuth signs out the stored alias in the configured profile, publishes the account, and detects a no-op" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "pi profile", .default_dir);
    const dir = try tmp.dir.realPathFileAlloc(t.io, "pi profile", t.allocator);
    defer t.allocator.free(dir);
    const kept =
        \\{"google-ai-ultra":{"type":"oauth","access":"google"},"xai":{"type":"api_key","key":"keep"}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pi profile/auth.json", .data =
        \\{"google-ai-ultra":{"type":"oauth","access":"google"},"xai":{"type":"api_key","key":"keep"},"xai-auth":{"type":"oauth","access":"legacy"}}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pi", .flags = .{ .permissions = .executable_file }, .data =
        \\#!/bin/sh
        \\case "$*" in
        \\  "auth logout xai-auth") printf '%s' '
    ++ kept ++
        \\' > "$PI_CODING_AGENT_DIR/auth.json" ;;
        \\  "auth logout google-ai-ultra") exit 0 ;;
        \\  *) exit 9 ;;
        \\esac
    });
    const exe = try tmp.dir.realPathFileAlloc(t.io, "pi", t.allocator);
    defer t.allocator.free(exe);
    const d = try Daemon.init(t.allocator, ":memory:", "test", "test", "test");
    defer d.deinit();
    const settings = try std.json.Stringify.valueAlloc(t.allocator, .{ .runtimes = .{ .pi = .{
        .executable = exe,
        .env = &.{.{ .key = "PI_CODING_AGENT_DIR", .value = dir }},
    } } }, .{});
    t.allocator.free(d.settings_json);
    d.settings_json = settings;
    const seed = try t.allocator.dupe(u8,
        \\{"pi":{"Available":true,"Version":"1.9.1","Models":[{"id":"model"}],"Account":{"logged_in":true,"oauth_providers":[{"id":"xai","connected":true}]}},"opencode":{"Version":"2.2.5"}}
    );
    t.allocator.free(d.probe_json);
    d.probe_json = seed;
    for ([_][]const u8{ "xai", "google-ai-ultra" }, 1..) |provider, generation| {
        const params = try std.json.Stringify.valueAlloc(t.allocator, .{ .Runtime = "pi", .Provider = provider }, .{});
        defer t.allocator.free(params);
        const start = try d.dispatchRpc("runtime.auth.logout", "", params, false);
        defer start.deinit(t.allocator);
        for (0..500) |_| {
            d.actor_mu.lockUncancelable(t.io);
            const ready = d.probe_generation >= generation;
            d.actor_mu.unlock(t.io);
            if (ready) break;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        } else return error.AuthTimeout;

        const status = try d.dispatchRpc("runtime.auth.status", "", "{}", false);
        defer status.deinit(t.allocator);
        if (generation == 1) {
            try t.expectEqualStrings("{\"jobs\":{}}", status.body);
        } else {
            try t.expect(std.mem.indexOf(u8, status.body, "\"state\":\"failed\"") != null);
        }
        const res = try d.dispatchRpc("probe", "", "{\"Runtime\":\"pi\",\"CachedOnly\":true}", false);
        defer res.deinit(t.allocator);
        try t.expect(std.mem.indexOf(u8, res.body, "\"id\":\"xai\",\"name\":\"xAI\",\"connected\":false") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"id\":\"google-ai-ultra\",\"name\":\"Google AI Ultra\",\"connected\":true") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"Models\":[{\"id\":\"model\"}]") != null);
        try t.expect(std.mem.indexOf(u8, res.body, "\"opencode\":{\"Version\":\"2.2.5\"}") != null);
        const raw = try tmp.dir.readFileAlloc(t.io, "pi profile/auth.json", t.allocator, .limited(1024));
        defer t.allocator.free(raw);
        try t.expectEqualStrings(kept, raw);
    }
}

test "targeted CachedOnly miss returns the in-memory catalog without entering the live probe queue" {
    const t = std.testing;
    const d = try Daemon.init(t.allocator, ":memory:", "0.2.0", "release:1:1", "/tmp/kephal");
    defer d.deinit();
    t.allocator.free(d.probe_json);
    d.probe_json = try t.allocator.dupe(u8, "{\"pi\":{}}");
    // The live path would fail immediately after acquiring the queue mutex.
    d.stopping.store(true, .release);
    defer d.stopping.store(false, .release);
    const res = try d.probeRuntimes("codex", true, false);
    defer t.allocator.free(res);
    try t.expectEqualStrings(d.probe_json, res);
    try t.expectError(error.InvalidParams, d.probeRuntimes("unrecognized", true, false));
}

test "onRuntimeInstallFinished updates probe_json immediately without clearing full probe freshness" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0", "release:1:1", "/tmp/kephal");
    defer d.deinit();

    const seed =
        \\{"codex":{"ID":"codex","Available":true,"Version":"0.177.4"},"opencode":{"ID":"opencode","Available":false,"Version":"","Path":""}}
    ;
    a.free(d.probe_json);
    d.probe_json = try a.dupe(u8, seed);
    d.last_full_probe_ms = 123_456;

    d.onRuntimeInstallFinished("opencode", "C:\\npm\\opencode2.cmd", "opencode v2.5.1");
    try std.testing.expectEqual(@as(?i64, 123_456), d.last_full_probe_ms);
    try std.testing.expectEqual(@as(u64, 1), d.probe_generation);

    // CachedOnly probe for the installed runtime returns the updated catalog immediately from RAM.
    const res = try d.dispatchRpc("probe", "", "{\"Runtime\":\"opencode\",\"CachedOnly\":true}", false);
    defer res.deinit(a);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, res.body, .{});
    defer parsed.deinit();
    const oc = parsed.value.object.get("opencode").?.object;
    try std.testing.expect(oc.get("Available").?.bool);
    try std.testing.expectEqualStrings("opencode v2.5.1", oc.get("Version").?.string);
    try std.testing.expectEqualStrings("C:\\npm\\opencode2.cmd", oc.get("Path").?.string);
    try std.testing.expect(parsed.value.object.get("codex").?.object.get("Available").?.bool);
}

test "run.reorder atomically updates arbitrary queued priority order and preserves unlisted queued runs" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0", "release:1:1", "/tmp/kephal");
    defer d.deinit();

    try d.store.upsertProject("p1", "/tmp/reorder", "{\"ID\":\"p1\",\"Path\":\"/tmp/reorder\",\"Name\":\"P\"}");
    try d.store.upsertThread("t1", "p1", "/tmp/reorder", 1, "hot", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"pi\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"pi\"}");
    try d.store.upsertRun("r-live", "t1", "running", 10, "{\"ID\":\"r-live\",\"ThreadID\":\"t1\",\"State\":\"running\",\"Input\":\"active\"}", "{\"ID\":\"r-live\",\"ThreadID\":\"t1\",\"State\":\"running\",\"Input\":\"active\"}");
    try d.store.upsertRun("r-q1", "t1", "queued", 11, "{\"ID\":\"r-q1\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"first\"}", "{\"ID\":\"r-q1\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"first\"}");
    try d.store.upsertRun("r-q2", "t1", "queued", 12, "{\"ID\":\"r-q2\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"second\"}", "{\"ID\":\"r-q2\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"second\"}");
    try d.store.upsertRun("r-q3", "t1", "queued", 13, "{\"ID\":\"r-q3\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"third\"}", "{\"ID\":\"r-q3\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"third\"}");
    try d.store.upsertRun("r-q4", "t1", "queued", 14, "{\"ID\":\"r-q4\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"fourth\"}", "{\"ID\":\"r-q4\",\"ThreadID\":\"t1\",\"State\":\"queued\",\"Input\":\"fourth\"}");

    // Reorder [r-q3, r-q1, r-q2] (leaving r-q4 unlisted to verify concurrent enqueue preservation at tail).
    const res = try d.dispatchRpc("run.reorder", "", "{\"ThreadID\":\"t1\",\"RunIDs\":[\"r-q3\",\"r-q1\",\"r-q2\"]}", false);
    defer res.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"Count\":4") != null);

    // Next queued run must now be r-q3!
    const next = (try d.store.nextQueuedRunAlloc("t1")).?;
    defer next.deinit(a);
    try std.testing.expectEqualStrings("r-q3", next.id);

    // Full snapshot Returns runs in ordinal DESC, so reversing queued runs yields [r-q3, r-q1, r-q2, r-q4].
    const snap_res = try d.dispatchRpc("snapshot", "", "{\"ThreadID\":\"t1\"}", false);
    defer snap_res.deinit(a);
    const snap = try std.json.parseFromSlice(std.json.Value, a, snap_res.body, .{});
    defer snap.deinit();
    const runs = snap.value.object.get("Runs").?.array.items;
    var fifo: std.ArrayList([]const u8) = .empty;
    defer fifo.deinit(a);
    var idx = runs.len;
    while (idx > 0) {
        idx -= 1;
        const obj = runs[idx].object;
        if (std.mem.eql(u8, obj.get("State").?.string, "queued")) {
            try fifo.append(a, obj.get("ID").?.string);
        }
    }
    try std.testing.expectEqual(@as(usize, 4), fifo.items.len);
    try std.testing.expectEqualStrings("r-q3", fifo.items[0]);
    try std.testing.expectEqualStrings("r-q1", fifo.items[1]);
    try std.testing.expectEqualStrings("r-q2", fifo.items[2]);
    try std.testing.expectEqualStrings("r-q4", fifo.items[3]);
}

test "thread.config and thread.mode scope permission mode to the target runtime" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0", "release:1:1", "/tmp/kephal");
    defer d.deinit();
    try d.store.upsertProject("p1", "/tmp/permission-switch", "{\"ID\":\"p1\",\"Path\":\"/tmp/permission-switch\"}");
    const original =
        \\{"ID":"t1","ProjectID":"p1","Runtime":"codex","Model":"m","PermissionMode":"full-access","ProviderID":"session-1"}
    ;
    try d.store.upsertThread("t1", "p1", "/tmp/permission-switch", 1, "hot", "", original, original);

    // Do not change the provider binding or grant on rejected requests.
    try std.testing.expectError(error.InvalidPermissionMode, d.dispatchRpc("thread.mode", "", "{\"ThreadID\":\"t1\",\"Runtime\":\"claude\",\"PermissionMode\":\"unsafe-typo\"}", false));
    try std.testing.expectError(error.InvalidRuntimeId, d.dispatchRpc("thread.config", "", "{\"ThreadID\":\"t1\",\"Runtime\":\"unknown\"}", false));
    const saved = (try d.store.getThreadJsonAlloc("t1")).?;
    defer a.free(saved);
    try std.testing.expectEqualStrings(original, saved);

    const Case = struct {
        runtime: []const u8,
        mode: ?[]const u8 = null,
        want: []const u8 = "approval-required",
    };
    for ([_]Case{
        .{ .runtime = "codex", .want = "full-access" }, // model-only
        .{ .runtime = "claude", .want = "full-access" }, // preserves full-access across switch
        .{ .runtime = "agy", .want = "full-access" },
        .{ .runtime = "pi", .want = "full-access" },
        .{ .runtime = "dim", .want = "full-access" },
        .{ .runtime = "opencode", .want = "full-access" },
        .{ .runtime = "codex", .want = "full-access" }, // restores session-1 and keeps full-access
        .{ .runtime = "claude", .mode = "acceptEdits", .want = "auto-accept-edits" },
        .{ .runtime = "agy", .want = "auto-accept-edits" }, // supported by target runtime
        .{ .runtime = "codex" }, // auto-accept-edits unsupported on codex -> approval-required
        .{ .runtime = "claude" }, // supervised session never silently escalates
        .{ .runtime = "claude", .mode = " AUTO-REVIEW ", .want = "auto" },
        .{ .runtime = "dim", .want = "auto" }, // dim supports auto
        .{ .runtime = "pi" }, // pi does not support auto -> approval-required
        .{ .runtime = "codex", .mode = "auto" },
        .{ .runtime = "agy", .mode = "auto_edit", .want = "auto-accept-edits" },
        .{ .runtime = "pi", .mode = "auto-accept-edits" },
        .{ .runtime = "opencode", .mode = "auto", .want = "auto" },
        .{ .runtime = "dim", .mode = "accept-edits" },
        .{ .runtime = "claude", .mode = "bypassPermissions", .want = "full-access" },
        .{ .runtime = "codex", .mode = "plan" },
        .{ .runtime = "opencode", .mode = "yolo", .want = "full-access" },
        .{ .runtime = "pi", .mode = "" },
    }, 0..) |case, i| {
        const params = try std.json.Stringify.valueAlloc(a, .{
            .ThreadID = "t1",
            .Runtime = case.runtime,
            .Model = "new-model",
            .PermissionMode = case.mode,
        }, .{ .emit_null_optional_fields = false });
        defer a.free(params);
        const res = try d.dispatchRpc(if (i % 2 == 0) "thread.config" else "thread.mode", "", params, false);
        defer res.deinit(a);
        const t = try shared.protocol.parse(shared.protocol.Thread, a, res.body);
        defer t.deinit();
        try std.testing.expectEqualStrings(case.runtime, t.value.Runtime);
        try std.testing.expectEqualStrings(case.want, t.value.PermissionMode);
        if (std.mem.eql(u8, case.runtime, "codex")) try std.testing.expectEqualStrings("session-1", t.value.ProviderID);
    }

    // Per-runtime default permission in settings acts as a ceiling on omitted switches
    // while explicit PermissionMode choices remain honored.
    a.free(d.settings_json);
    d.settings_json = try a.dupe(u8,
        \\{"settings":{"runtimes":{"codex":{"mode":"full-access"},"opencode":{"mode":"full-access"},"agy":{"mode":"auto"},"claude":{"mode":"approval-required"}}}}
    );
    const seed =
        \\{"ID":"t2","ProjectID":"p1","Runtime":"codex","Model":"m","PermissionMode":"full-access"}
    ;
    try d.store.upsertThread("t2", "p1", "/tmp/permission-switch", 2, "hot", "", seed, seed);
    for ([_]Case{
        .{ .runtime = "opencode", .want = "full-access" },
        .{ .runtime = "agy", .want = "auto" },
        .{ .runtime = "claude", .want = "approval-required" },
        .{ .runtime = "codex", .want = "approval-required" },
        .{ .runtime = "codex", .mode = "full-access", .want = "full-access" },
        .{ .runtime = "claude", .want = "approval-required" },
        .{ .runtime = "claude", .mode = "full-access", .want = "full-access" },
    }) |case| {
        const params = try std.json.Stringify.valueAlloc(a, .{
            .ThreadID = "t2",
            .Runtime = case.runtime,
            .PermissionMode = case.mode,
        }, .{ .emit_null_optional_fields = false });
        defer a.free(params);
        const res = try d.dispatchRpc("thread.config", "", params, false);
        defer res.deinit(a);
        const t = try shared.protocol.parse(shared.protocol.Thread, a, res.body);
        defer t.deinit();
        try std.testing.expectEqualStrings(case.want, t.value.PermissionMode);
    }
}

test "switching session agent only applies to future turns and preserves historical run/entry runtimes" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0", "release:1:1", "/tmp/kephal");
    defer d.deinit();

    try d.store.upsertProject("p1", "/tmp/agent-switch", "{\"ID\":\"p1\",\"Path\":\"/tmp/agent-switch\",\"Name\":\"P\"}");
    try d.store.upsertThread("t1", "p1", "/tmp/agent-switch", 1, "hot", "", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"codex\",\"Model\":\"gpt-5.4\"}", "{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Runtime\":\"codex\",\"Model\":\"gpt-5.4\"}");

    // Turn 1 executed with codex.
    const r1 = try d.dispatchRpc("run.send", "", "{\"ThreadID\":\"t1\",\"Text\":\"turn one\"}", false);
    defer r1.deinit(a);
    const pr1 = try shared.protocol.parse(shared.protocol.Run, a, r1.body);
    defer pr1.deinit();
    try std.testing.expectEqualStrings("codex", pr1.value.Runtime);
    try std.testing.expectEqualStrings("gpt-5.4", pr1.value.Model);

    // Switch current session to claude while Turn 1 is still active, then finalize Turn 1's codex session binding.
    const sw1 = try d.dispatchRpc("thread.config", "", "{\"ThreadID\":\"t1\",\"Runtime\":\"claude\",\"Model\":\"claude-sonnet-4-6\"}", false);
    defer sw1.deinit(a);
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        d.updateThreadProviderIdLocked("t1", "codex", "codex-sid-1", "2026-12-16T08:00:00Z");
        _ = d.releaseThreadLeaseLocked("t1", pr1.value.ID, 1);
        try d.store.updateRunJson(pr1.value.ID, "completed", r1.body);
    }

    // Active thread must stay on claude with empty claude ProviderID while codex session is stored under RuntimeSessions.codex.
    const t_after = (try d.store.getThreadJsonAlloc("t1")).?;
    defer a.free(t_after);
    const pt = try shared.protocol.parse(shared.protocol.Thread, a, t_after);
    defer pt.deinit();
    try std.testing.expectEqualStrings("claude", pt.value.Runtime);
    try std.testing.expectEqualStrings("", pt.value.ProviderID);
    try std.testing.expectEqualStrings("codex-sid-1", pt.value.RuntimeSessions.?.map.get("codex").?);

    // Turn 2 executes with claude.
    const r2 = try d.dispatchRpc("run.send", "", "{\"ThreadID\":\"t1\",\"Text\":\"turn two\"}", false);
    defer r2.deinit(a);
    const pr2 = try shared.protocol.parse(shared.protocol.Run, a, r2.body);
    defer pr2.deinit();
    try std.testing.expectEqualStrings("claude", pr2.value.Runtime);
    try std.testing.expectEqualStrings("claude-sonnet-4-6", pr2.value.Model);

    // Switch again to opencode without sending; historical Turn 1 (codex) & Turn 2 (claude) stay intact.
    const sw2 = try d.dispatchRpc("thread.config", "", "{\"ThreadID\":\"t1\",\"Runtime\":\"opencode\",\"Model\":\"opencode/big-pickle\"}", false);
    defer sw2.deinit(a);

    const page = try d.store.queryThreadTimelinePageAlloc("t1", 0, 0, 20);
    defer a.free(page.entries_json);
    const entries = try shared.protocol.parse([]const shared.protocol.Entry, a, page.entries_json);
    defer entries.deinit();
    try std.testing.expectEqual(@as(usize, 2), entries.value.len);
    try std.testing.expectEqualStrings("codex", entries.value[0].Runtime);
    try std.testing.expectEqualStrings("claude", entries.value[1].Runtime);

    // Switching back to codex restores codex-sid-1 even after passing through an unsent opencode state.
    const sw3 = try d.dispatchRpc("thread.config", "", "{\"ThreadID\":\"t1\",\"Runtime\":\"codex\",\"Model\":\"gpt-5.4\"}", false);
    defer sw3.deinit(a);
    const pt_back = try shared.protocol.parse(shared.protocol.Thread, a, sw3.body);
    defer pt_back.deinit();
    try std.testing.expectEqualStrings("codex-sid-1", pt_back.value.ProviderID);
}

test "Issue #61: failing queued non-Bot runs transition to failed with result entries and keep draining" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const d = try Daemon.init(a, ":memory:", "0.2.0", "release:1:1", "/tmp/kephal");
    defer d.deinit();

    // Seed two queued non-Bot runs on a thread whose stored JSON is not an object so
    // `startRunImmediateLocked` fails with `error.InvalidState`.
    try d.store.upsertProject("p-bad", "/tmp/bad", "{\"ID\":\"p-bad\",\"Path\":\"/tmp/bad\",\"Name\":\"Bad\"}");
    try d.store.upsertThread("t-bad", "p-bad", "/tmp/bad", 1, "hot", "", "[]", "[]");
    try d.store.upsertRun(
        "q-fail-1",
        "t-bad",
        "queued",
        1,
        "{\"ID\":\"q-fail-1\",\"ThreadID\":\"t-bad\",\"Kind\":\"agent\",\"Runtime\":\"codex\",\"Input\":\"first\",\"State\":\"queued\"}",
        "{\"ID\":\"q-fail-1\",\"ThreadID\":\"t-bad\",\"Kind\":\"agent\",\"Runtime\":\"codex\",\"Input\":\"first\",\"State\":\"queued\"}",
    );
    try d.store.upsertRun(
        "q-fail-2",
        "t-bad",
        "queued",
        2,
        "{\"ID\":\"q-fail-2\",\"ThreadID\":\"t-bad\",\"Kind\":\"agent\",\"Runtime\":\"claude\",\"Input\":\"second\",\"State\":\"queued\"}",
        "{\"ID\":\"q-fail-2\",\"ThreadID\":\"t-bad\",\"Kind\":\"agent\",\"Runtime\":\"claude\",\"Input\":\"second\",\"State\":\"queued\"}",
    );

    const before_ev = try d.store.maxEventSeq();
    d.actor_mu.lockUncancelable(io);
    d.drainThreadQueueLocked("t-bad");
    d.actor_mu.unlock(io);

    // Neither queued run may stay stranded in `queued`: both must fail with visible result entries + RunFinished events.
    try std.testing.expect((try d.store.nextQueuedRunAlloc("t-bad")) == null);
    for ([_][]const u8{ "q-fail-1", "q-fail-2" }) |rid| {
        const r_raw = (try d.store.getRunJsonAlloc(rid)).?;
        defer a.free(r_raw);
        try std.testing.expect(std.mem.indexOf(u8, r_raw, "\"State\":\"failed\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_raw, "\"Detail\":\"InvalidState\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_raw, "\"FinishedAt\":\"") != null);
    }

    const page = try d.store.queryThreadTimelinePageAlloc("t-bad", 0, 0, 20);
    defer a.free(page.entries_json);
    const entries = try shared.protocol.parse([]const shared.protocol.Entry, a, page.entries_json);
    defer entries.deinit();
    try std.testing.expectEqual(@as(usize, 2), entries.value.len);
    for (entries.value) |entry| {
        try std.testing.expectEqualStrings("result", entry.Kind);
        try std.testing.expectEqualStrings("failed", entry.Status);
        try std.testing.expectEqualStrings("InvalidState", entry.Text);
    }

    const evs_raw = try d.store.queryEventsRawJsonAlloc(before_ev);
    defer a.free(evs_raw);
    try std.testing.expect(std.mem.indexOf(u8, evs_raw, "\"kind\":\"RunFinished\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, evs_raw, "\"run_id\":\"q-fail-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, evs_raw, "\"run_id\":\"q-fail-2\"") != null);
}

test "Issue #61: runLiveTurnThread always releases lock and lease and drains queued runs on failure" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);

    const d = try Daemon.init(a, dir, "0.2.0", "release:1:1", "");
    defer d.deinit();

    const State = struct {
        drained_r2: std.atomic.Value(bool) = .init(false),
        fn onTurn(ctx: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            const alloc = daemon.allocator;
            defer {
                spec.deinit(alloc);
                alloc.destroy(spec);
                _ = daemon.active_runs.fetchSub(1, .acq_rel);
            }
            if (std.mem.eql(u8, spec.run_id, "r-queued-2")) {
                st.drained_r2.store(true, .release);
            }
            const t_io = std.Io.Threaded.global_single_threaded.io();
            daemon.actor_mu.lockUncancelable(t_io);
            daemon.store.updateRunJson(spec.run_id, "completed", "{\"ID\":\"r-queued-2\",\"ThreadID\":\"t-drain\",\"State\":\"completed\"}") catch {};
            daemon.actor_mu.unlock(t_io);
            daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
        }
    };
    var hook_state: State = .{};
    d.turn_runner_hook = State.onTurn;
    d.turn_runner_hook_ctx = &hook_state;

    const proj_json = try std.fmt.allocPrint(a, "{{\"ID\":\"p1\",\"Path\":{f},\"Name\":\"P\"}}", .{std.json.fmt(dir, .{})});
    defer a.free(proj_json);
    const thr_json = try std.fmt.allocPrint(a, "{{\"ID\":\"t-drain\",\"ProjectID\":\"p1\",\"Worktree\":{f},\"Runtime\":\"unsupported-test-rt\"}}", .{std.json.fmt(dir, .{})});
    defer a.free(thr_json);
    try d.store.upsertProject("p1", dir, proj_json);
    try d.store.upsertThread("t-drain", "p1", dir, 1, "hot", "", thr_json, thr_json);

    try d.store.upsertRun("r-live-1", "t-drain", "running", 1, "{\"ID\":\"r-live-1\",\"ThreadID\":\"t-drain\",\"State\":\"running\",\"Runtime\":\"unsupported-test-rt\",\"Epoch\":1}", "{\"ID\":\"r-live-1\",\"ThreadID\":\"t-drain\",\"State\":\"running\",\"Runtime\":\"unsupported-test-rt\",\"Epoch\":1}");
    try d.store.upsertRun("r-queued-2", "t-drain", "queued", 2, "{\"ID\":\"r-queued-2\",\"ThreadID\":\"t-drain\",\"Kind\":\"agent\",\"State\":\"queued\",\"Runtime\":\"unsupported-test-rt\",\"Input\":\"second\"}", "{\"ID\":\"r-queued-2\",\"ThreadID\":\"t-drain\",\"Kind\":\"agent\",\"State\":\"queued\",\"Runtime\":\"unsupported-test-rt\",\"Input\":\"second\"}");

    {
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        d.writer_epoch_seq = 1;
        try d.thread_leases.put(a, try a.dupe(u8, "t-drain"), .{
            .run_id = try a.dupe(u8, "r-live-1"),
            .writer_id = try a.dupe(u8, "writer-1"),
            .runtime = try a.dupe(u8, "unsupported-test-rt"),
            .epoch = 1,
            .has_live_worker = true,
        });
    }

    const spec = try a.create(executor.LiveTurnSpec);
    spec.* = .{
        .thread_id = try a.dupe(u8, "t-drain"),
        .run_id = try a.dupe(u8, "r-live-1"),
        .writer_id = try a.dupe(u8, "writer-1"),
        .epoch = 1,
        .runtime = try a.dupe(u8, "unsupported-test-rt"),
        .model = try a.dupe(u8, ""),
        .effort = try a.dupe(u8, ""),
        .permission_mode = try a.dupe(u8, ""),
        .service_tier = try a.dupe(u8, ""),
        .role = try a.dupe(u8, ""),
        .provider_id = try a.dupe(u8, ""),
        .cwd = try a.dupe(u8, dir),
        .prompt = try a.dupe(u8, "first"),
        .created_at = try a.dupe(u8, "2026-12-20T00:00:00Z"),
        .started_at = try a.dupe(u8, "2026-12-20T00:00:00Z"),
    };
    _ = d.active_runs.fetchAdd(1, .acq_rel);

    // Execute turn 1 synchronously: fails on unsupported runtime, must release lock+lease & drain r-queued-2!
    executor.runLiveTurnThread(d, spec);

    // Wait for detached worker for r-queued-2 to complete before tearing down Daemon.
    for (0..200) |_| {
        if (hook_state.drained_r2.load(.acquire) and d.active_runs.load(.acquire) == 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(hook_state.drained_r2.load(.acquire));
    try std.testing.expectEqual(@as(i64, 0), d.active_runs.load(.acquire));

    const r1_raw = (try d.store.getRunJsonAlloc("r-live-1")).?;
    defer a.free(r1_raw);
    try std.testing.expect(std.mem.indexOf(u8, r1_raw, "\"State\":\"failed\"") != null);
    const r2_raw = (try d.store.getRunJsonAlloc("r-queued-2")).?;
    defer a.free(r2_raw);
    try std.testing.expect(std.mem.indexOf(u8, r2_raw, "\"State\":\"completed\"") != null);
}

test "sendGracefulTurnInterrupt signals Codex, AGY, Claude, and Pi without setting cancelled_runs" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    // 1. Codex -> turn/interrupt
    {
        var f = try tmp.dir.createFile(io, "codex_int.jsonl", .{ .read = true, .truncate = true });
        defer f.close(io);
        d.registerCodexControl("r-codex", "t1", 1, io, &f, "ct-1");
        defer d.unregisterCodexControl("r-codex");
        d.updateCodexTurnId("r-codex", "turn-9");
        try std.testing.expect(d.sendGracefulTurnInterrupt("r-codex"));
        try std.testing.expect(!d.isRunCancelled("r-codex"));
        const raw = try tmp.dir.readFileAlloc(io, "codex_int.jsonl", a, .limited(4096));
        defer a.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"method\":\"turn/interrupt\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"turnId\":\"turn-9\"") != null);
    }

    // 2. AGY -> session/cancel
    {
        var f = try tmp.dir.createFile(io, "agy_int.jsonl", .{ .read = true, .truncate = true });
        defer f.close(io);
        var in_flight: std.atomic.Value(i32) = .init(1);
        var split: std.atomic.Value(bool) = .init(false);
        d.registerAgyControl("r-agy", "t2", 1, io, &f, "agy-sid-1", &in_flight, &split);
        defer d.unregisterCodexControl("r-agy");
        try std.testing.expect(!d.isRunSteerInFlight("r-agy"));
        in_flight.store(2, .release);
        try std.testing.expect(d.isRunSteerInFlight("r-agy"));
        in_flight.store(1, .release);
        try std.testing.expect(d.sendGracefulTurnInterrupt("r-agy"));
        try std.testing.expect(!d.isRunCancelled("r-agy"));
        const raw = try tmp.dir.readFileAlloc(io, "agy_int.jsonl", a, .limited(4096));
        defer a.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"method\":\"session/cancel\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"sessionId\":\"agy-sid-1\"") != null);
    }

    // 3. Claude -> control_request interrupt
    {
        var f = try tmp.dir.createFile(io, "claude_int.jsonl", .{ .read = true, .truncate = true });
        defer f.close(io);
        var in_flight: std.atomic.Value(i32) = .init(1);
        var split: std.atomic.Value(bool) = .init(false);
        d.registerClaudeControl("r-claude", "t3", 1, io, &f, &in_flight, &split);
        defer d.unregisterCodexControl("r-claude");
        try std.testing.expect(d.sendGracefulTurnInterrupt("r-claude"));
        try std.testing.expect(!d.isRunCancelled("r-claude"));
        const raw = try tmp.dir.readFileAlloc(io, "claude_int.jsonl", a, .limited(4096));
        defer a.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"subtype\":\"interrupt\"") != null);
    }

    // 4. Pi -> abort
    {
        var f = try tmp.dir.createFile(io, "pi_int.jsonl", .{ .read = true, .truncate = true });
        defer f.close(io);
        var split: std.atomic.Value(bool) = .init(false);
        d.registerPiControl("r-pi", "t4", 1, io, &f, &split);
        defer d.unregisterCodexControl("r-pi");
        try std.testing.expect(d.sendGracefulTurnInterrupt("r-pi"));
        try std.testing.expect(!d.isRunCancelled("r-pi"));
        const raw = try tmp.dir.readFileAlloc(io, "pi_int.jsonl", a, .limited(4096));
        defer a.free(raw);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"type\":\"abort\"") != null);
    }
}

test "hasWatchdogExternalBlocker detects pending approvals (excluding self card) and active child tasks" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    const proj = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/wd-blocker\",\"Name\":\"WdBlocker\"}", false);
    defer proj.deinit(a);
    const pp = try shared.protocol.parse(shared.protocol.Project, a, proj.body);
    defer pp.deinit();

    const tc_parent = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Parent\",\"Runtime\":\"agy\"}}", .{pp.value.ID});
    defer a.free(tc_parent);
    const tp = try d.dispatchRpc("thread.create", "", tc_parent, false);
    defer tp.deinit(a);
    const parent = try shared.protocol.parse(shared.protocol.Thread, a, tp.body);
    defer parent.deinit();

    const tc_worker = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Worker\",\"Runtime\":\"codex\"}}", .{pp.value.ID});
    defer a.free(tc_worker);
    const tw = try d.dispatchRpc("thread.create", "", tc_worker, false);
    defer tw.deinit(a);
    const worker = try shared.protocol.parse(shared.protocol.Thread, a, tw.body);
    defer worker.deinit();

    const run_json = try std.fmt.allocPrint(a, "{{\"ID\":\"r-parent\",\"ThreadID\":\"{s}\",\"State\":\"running\"}}", .{parent.value.ID});
    defer a.free(run_json);
    try d.store.upsertRun("r-parent", parent.value.ID, "running", 1, run_json, run_json);

    try std.testing.expect(!d.hasWatchdogExternalBlocker(parent.value.ID, "r-parent", ""));

    // Watchdog's own pending card is excluded when passing its ID, while other cards block.
    const wd_card = try std.fmt.allocPrint(a, "{{\"ID\":\"wd-card-1\",\"ThreadID\":\"{s}\",\"RunID\":\"r-parent\",\"State\":\"pending\"}}", .{parent.value.ID});
    defer a.free(wd_card);
    try d.store.upsertApproval("wd-card-1", "r-parent", "pending", wd_card);
    try std.testing.expect(d.hasWatchdogExternalBlocker(parent.value.ID, "r-parent", ""));
    try std.testing.expect(!d.hasWatchdogExternalBlocker(parent.value.ID, "r-parent", "wd-card-1"));

    const ask_card = try std.fmt.allocPrint(a, "{{\"ID\":\"ask-card-2\",\"ThreadID\":\"{s}\",\"RunID\":\"r-parent\",\"State\":\"pending\"}}", .{parent.value.ID});
    defer a.free(ask_card);
    try d.store.upsertApproval("ask-card-2", "r-parent", "pending", ask_card);
    try std.testing.expect(d.hasWatchdogExternalBlocker(parent.value.ID, "r-parent", "wd-card-1"));
    try d.store.upsertApproval("ask-card-2", "r-parent", "resolved", ask_card);
    try std.testing.expect(!d.hasWatchdogExternalBlocker(parent.value.ID, "r-parent", "wd-card-1"));

    // Active delegated child task blocks watchdog until it finishes.
    try d.store.insertTask("task-sub-1", parent.value.ID, worker.value.ID, worker.value.ID, "{\"ID\":\"task-sub-1\",\"State\":\"implementing\"}");
    try std.testing.expect(d.hasWatchdogExternalBlocker(parent.value.ID, "r-parent", "wd-card-1"));
    try d.store.updateTaskJson("task-sub-1", "{\"ID\":\"task-sub-1\",\"State\":\"completed\"}");
    try std.testing.expect(!d.hasWatchdogExternalBlocker(parent.value.ID, "r-parent", "wd-card-1"));
}

test "native Codex child history verifies the run, skips inherited context and returns visible messages and matching tools" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "test", "release:1:1", "/tmp/kephal-test");
    defer d.deinit();
    try d.store.upsertProject("p", "/repo", "{\"ID\":\"p\"}");
    try d.store.upsertThread("t", "p", "/repo", 1, "hot", "", "{\"ID\":\"t\",\"ProjectID\":\"p\"}", "{}");
    try d.store.upsertRun("run", "t", "completed", 1,
        \\{"ID":"run","Runtime":"codex","ProviderID":"parent"}
    , "{}");
    const path = "runtime-profiles/codex/home/sessions/2026/12/23";
    try tmp.dir.createDirPath(t.io, path);
    const data =
        \\{"type":"session_meta","payload":{"id":"01a2a610-1234-7000-8000-000000000001","parent_thread_id":"parent","forked_from_id":"parent","subagent_history_start_ordinal":2,"source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent","agent_path":"/root/ui"}}}}}
        \\{"type":"session_meta","payload":{"id":"parent"}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"text","text":"inherited"}]}}
        \\{"type":"response_item","payload":{"type":"agent_message","recipient":"/root/ui","content":[{"type":"text","text":"Check UI"},{"type":"encrypted_content","text":"opaque"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"text","text":"hidden"}]}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"ls","call_id":"a"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"read","arguments":"{}","call_id":"b"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"b","output":"second"}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"a","output":"first"}}
        \\{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Done"}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"Done"}]}}
        \\{"type":"response_item","payload":
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = path ++ "/rollout-2026-12-23T19-00-00-01a2a610-1234-7000-8000-000000000001.jsonl", .data = data });
    var query = shared.protocol.HistoryParams{ .ThreadID = "01a2a610-1234-7000-8000-000000000001", .CodexParentRunID = "run" };
    const Check = struct {
        fn page(daemon: *Daemon, params: shared.protocol.HistoryParams) !std.json.Parsed(shared.protocol.History) {
            const json = try std.json.Stringify.valueAlloc(t.allocator, params, .{});
            defer t.allocator.free(json);
            const res = try daemon.dispatchRpc("history", "", json, true);
            defer res.deinit(t.allocator);
            return shared.protocol.parse(shared.protocol.History, t.allocator, res.body);
        }
    };
    const page = try Check.page(d, query);
    defer page.deinit();
    const rows = page.value.Entries.?;
    try t.expectEqual(4, rows.len);
    try t.expectEqualStrings("Check UI", rows[0].Text);
    try t.expectEqualStrings("first", rows[1].OutputHead);
    try t.expectEqualStrings("second", rows[2].OutputHead);
    try t.expectEqualStrings("Done", rows[3].Text);
    try t.expectEqual(.final_answer, rows[3].Phase.?);
    try t.expectEqual(data.len, page.value.CodexBytes.?);
    query.CodexKnownBytes = data.len;
    const unchanged = try Check.page(d, query);
    defer unchanged.deinit();
    try t.expect(unchanged.value.Entries == null and unchanged.value.CodexBytes == data.len);
    // A previous refresh token must not mask a request for an older range.
    query.Before = rows[3].Seq;
    query.Limit = 2;
    const older = try Check.page(d, query);
    defer older.deinit();
    try t.expect(older.value.HasOlder);
    try t.expectEqualDeep(rows[1..3], older.value.Entries.?);
    query.Before = older.value.Entries.?[0].Seq;
    const first = try Check.page(d, query);
    defer first.deinit();
    try t.expect(!first.value.HasOlder);
    try t.expectEqualDeep(rows[0..1], first.value.Entries.?);
    query.Before = 0;
    try d.store.upsertRun("other", "t", "completed", 2,
        \\{"ID":"other","Runtime":"codex","ProviderID":"not-parent"}
    , "{}");
    query.CodexParentRunID = "other";
    const other = try Check.page(d, query);
    defer other.deinit();
    try t.expect(other.value.Entries == null and other.value.CodexBytes == null);

    // Runs without their own session must not borrow the current provider
    // after switching runtimes, even if its ID happens to match the file.
    try d.store.upsertRun("old", "t", "completed", 4,
        \\{"ID":"old","ThreadID":"t","Runtime":"codex"}
    , "{}");
    try d.store.upsertThread("t", "p", "/repo", 1, "hot", "",
        \\{"ID":"t","Runtime":"claude","ProviderID":"parent"}
    , "{}");
    query.NativeParentRunID = "old";
    const switched = try Check.page(d, query);
    defer switched.deinit();
    try t.expect(switched.value.Entries == null and switched.value.NativeBytes == null);
    try d.store.upsertThread("t", "p", "/repo", 1, "hot", "",
        \\{"ID":"t","Runtime":"claude","ProviderID":"different","RuntimeSessions":{"codex":"parent"}}
    , "{}");
    query.NativeKnownBytes = 0;
    const resumed = try Check.page(d, query);
    defer resumed.deinit();
    try t.expectEqualDeep(rows[2..4], resumed.value.Entries.?);
    try t.expectEqual(data.len, resumed.value.NativeBytes.?);

    // NativeParentRunID also routes AGY subagent transcripts by parent session ownership.
    const agy_child = "155f0218-9066-4eda-93b6-2f79d5518ee6";
    try d.store.upsertRun("agy-run", "t", "completed", 3,
        \\{"ID":"agy-run","Runtime":"agy","ProviderID":"3f3095ca-54e1-4064-af15-ac39a0d57597"}
    , "{}");
    const agy_logs = "runtime-profiles/agy/state/brain/" ++ agy_child ++ "/.system_generated/logs";
    try tmp.dir.createDirPath(t.io, agy_logs);
    const agy_data =
        \\{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-29T14:37:23Z","content":"<SYSTEM_MESSAGE>\n[Message] sender=3f3095ca-54e1-4064-af15-ac39a0d57597 content=Inspect UI\n</SYSTEM_MESSAGE>"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-29T14:37:25Z","content":"UI looks clean."}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = agy_logs ++ "/transcript.jsonl", .data = agy_data });
    var agy_q = shared.protocol.HistoryParams{ .ThreadID = agy_child, .NativeParentRunID = "agy-run" };
    const agy_page = try Check.page(d, agy_q);
    defer agy_page.deinit();
    const agy_rows = agy_page.value.Entries orelse return error.MissingAgyDispatchHistory;
    try t.expectEqual(@as(usize, 2), agy_rows.len);
    try t.expectEqualStrings("Inspect UI", agy_rows[0].Text);
    try t.expectEqualStrings("UI looks clean.", agy_rows[1].Text);
    try t.expectEqual(@as(u64, agy_data.len), agy_page.value.NativeBytes.?);
    agy_q.NativeKnownBytes = agy_data.len;
    const agy_same = try Check.page(d, agy_q);
    defer agy_same.deinit();
    try t.expect(agy_same.value.Entries == null and agy_same.value.NativeBytes == agy_data.len);
}

test "interactive auth uses the selected Claude and DimAgent profiles" {
    const t = std.testing;
    const a = t.allocator;
    const d = try Daemon.init(a, ":memory:", "test", "test", "test");
    defer d.deinit();
    // The auth PTY changes to the user's home before launching the mock.
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(t.io, @import("test_options").mock_codex_probe, a);
    defer a.free(exe);
    const settings = try std.json.Stringify.valueAlloc(a, .{ .runtimes = .{
        .claude = .{ .executable = exe, .env = &.{.{ .key = "CLAUDE_CONFIG_DIR", .value = "selected claude profile" }} },
        .dim = .{ .executable = exe, .env = &.{.{ .key = "DIMCODE_HOME", .value = "selected dim profile" }} },
    } }, .{});
    a.free(d.settings_json);
    d.settings_json = settings;
    for ([_][]const u8{ "claude", "dim" }) |id| {
        const params = try std.json.Stringify.valueAlloc(a, .{ .Runtime = id }, .{});
        defer a.free(params);
        const start = try d.dispatchRpc("runtime.auth.logout", "", params, false);
        defer start.deinit(a);
    }
    for (0..500) |_| {
        if (d.auth_mgr.runningJobCount() == 0) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.AuthTimeout;
    const result = try d.auth_mgr.statusForClient(a, true);
    defer a.free(result);
    try t.expectEqual(2, std.mem.count(u8, result, "\"state\":\"succeeded\""));
}

test "OpenCode steer does not authorize resending after a timeout or a lease change" {
    const t = std.testing;
    const original = ThreadLease{ .run_id = &.{}, .writer_id = &.{}, .epoch = 1, .promoting_id = "queued" };
    var current = original;
    try t.expectError(error.SteerDeliveryUnknown, Daemon.finishOpenCodeSteer(&current, original, error.Timeout));
    try t.expectEqualStrings("", current.promoting_id);
    try t.expectError(error.Conflict, Daemon.finishOpenCodeSteer(&current, original, false));
    try Daemon.finishOpenCodeSteer(&current, original, true);
    try t.expectError(error.SteerDeliveryUnknown, Daemon.finishOpenCodeSteer(null, original, true));
    current.epoch += 1;
    current.promoting_id = "different";
    try t.expectError(error.SteerDeliveryUnknown, Daemon.finishOpenCodeSteer(&current, original, true));
    try t.expectEqualStrings("different", current.promoting_id);
}
