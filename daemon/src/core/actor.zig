//! Single-Thread Core Actor Hub + Persistent Dual-Mode IPC Server (v1 legacy + v2 multiplexed).
//! Eliminates Go's 130+ Mutexes: all Store writes, 6-domain SegmentCache invalidations,
//! PUSH_DELTA subscriber broadcasts, and Hot-Restart Drain transitions execute deterministically.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const Store = @import("../store/db.zig").Store;
const PtyManager = @import("../pty/pty.zig").PtyManager;
const workspace = @import("../workspace/workspace.zig");
const executor = @import("../runtime/executor.zig");
const thread_lock = @import("../runtime/thread_lock.zig");
const title_gen = @import("../runtime/title.zig");
const discover = @import("../runtime/discover.zig");
const version_check = @import("../runtime/version.zig");
const auth_probe = @import("../runtime/auth.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const ext = @import("../ext/ext.zig");
const cua = @import("../cua/cua.zig");
const providers_mod = @import("../providers/providers.zig");
const relay_mod = @import("../relay/relay.zig");
const Allocator = std.mem.Allocator;

pub const TitleGenHookFn = *const fn (ctx: ?*anyopaque, a: Allocator, runtime: []const u8, model: []const u8, prompt: []const u8) anyerror![]u8;
pub const TurnRunnerHookFn = *const fn (ctx: ?*anyopaque, daemon: *Daemon, spec: *executor.LiveTurnSpec) void;

pub const ThreadLease = struct {
    run_id: []u8,
    writer_id: []u8,
    epoch: u64,
    has_live_worker: bool = false,
    cancelling: bool = false,

    pub fn deinit(self: *ThreadLease, a: Allocator) void {
        a.free(self.run_id);
        a.free(self.writer_id);
        self.run_id = &.{};
        self.writer_id = &.{};
    }
};

pub const LiveControl = struct {
    thread_id: []u8,
    epoch: u64,
    io: std.Io,
    stdin_f: *std.Io.File,
    codex_thread_id: []u8 = &.{},
    codex_turn_id: []u8 = &.{},
    next_rpc_id: i64 = 100,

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
    data_dir: []u8,
    version: []const u8,
    build_id: []u8,
    self_exe: []u8,
    store: Store,
    pty: PtyManager,
    relay_mgr: *relay_mod.RelayManager,
    actor_mu: std.Io.Mutex = .init, // serializes Core Actor execution cleanly across I/O reader threads
    event_cv: std.Io.Condition = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    draining: std.atomic.Value(bool) = .init(false),
    active_runs: std.atomic.Value(i64) = .init(0),
    active_dag_runs: std.atomic.Value(i64) = .init(0),
    connected_clients: std.atomic.Value(i64) = .init(0),
    clients_mu: std.Io.Mutex = .init,
    client_pids: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    anon_clients: usize = 0,
    settings_json: []u8,
    extensions_settings_json: ?[]u8 = null,
    probe_json: []u8,
    subscribers: std.ArrayList(Subscriber) = .empty,
    extra_router: ?ExtraRpcFn = null,
    extra_router_ctx: ?*anyopaque = null,
    listener: ?shared.transport.Listener = null,
    pid_mu: std.Io.Mutex = .init,
    /// Serializes live runtime CLI probes (`probe` RPC) so concurrent GUI refreshes share one pass.
    probe_mu: std.Io.Mutex = .init,
    last_full_probe_ms: ?i64 = null,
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
        const def_settings = loadSettingsStateJsonAlloc(a, data_dir) catch blk: {
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldRaw(a, &f, "settings", "{}");
            try rb.fieldString(a, &f, "data_dir", data_dir);
            try rb.endObject(a);
            break :blk try rb.buf.toOwnedSlice(a);
        };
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
            .pty = .{ .allocator = a },
            .relay_mgr = rm,
            .settings_json = def_settings,
            .probe_json = def_probe,
        };
        return self;
    }

    pub fn loadSettingsStateJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
        if (std.mem.eql(u8, dir, ":memory:")) return error.NotOnDisk;
        const io = std.Io.Threaded.global_single_threaded.io();
        const p = try std.fs.path.join(a, &.{ dir, "settings.json" });
        defer a.free(p);
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(2 << 20));
        defer a.free(raw);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldRaw(a, &f, "settings", std.mem.trim(u8, raw, " \t\r\n"));
        try rb.fieldString(a, &f, "data_dir", dir);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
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

    fn saveProbeMapJson(a: Allocator, dir: []const u8, probe_map_json: []const u8) void {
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

    fn saveSettingsJsonToDisk(a: Allocator, dir: []const u8, settings_obj_json: []const u8) void {
        if (dir.len == 0 or std.mem.eql(u8, dir, ":memory:")) return;
        const trimmed = std.mem.trim(u8, settings_obj_json, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{') return;
        const io = std.Io.Threaded.global_single_threaded.io();
        const dst = std.fs.path.join(a, &.{ dir, "settings.json" }) catch return;
        defer a.free(dst);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = trimmed }) catch {};
    }

    const MergedSettings = struct { settings_obj: []u8, wrapper: []u8 };

    fn mergeSettingsFieldAlloc(
        a: Allocator,
        wrapper_json: []const u8,
        data_dir: []const u8,
        field_name: []const u8,
        clean_field_json: []const u8,
    ) !MergedSettings {
        var obj_rb: shared.json_raw.RawBuilder = .{};
        errdefer obj_rb.deinit(a);
        var of = true;
        try obj_rb.beginObject(a);
        if (std.json.parseFromSlice(std.json.Value, a, wrapper_json, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                const root = if (parsed.value.object.get("settings")) |sv|
                    (if (sv == .object) sv.object else parsed.value.object)
                else
                    parsed.value.object;
                var it = root.iterator();
                while (it.next()) |kv| {
                    if (std.mem.eql(u8, kv.key_ptr.*, field_name)) continue;
                    const v_raw = try std.json.Stringify.valueAlloc(a, kv.value_ptr.*, .{});
                    defer a.free(v_raw);
                    try obj_rb.fieldRaw(a, &of, kv.key_ptr.*, v_raw);
                }
            }
        } else |_| {}
        try obj_rb.fieldRaw(a, &of, field_name, clean_field_json);
        try obj_rb.endObject(a);
        const settings_obj = try obj_rb.buf.toOwnedSlice(a);
        errdefer a.free(settings_obj);

        var wrap_rb: shared.json_raw.RawBuilder = .{};
        errdefer wrap_rb.deinit(a);
        var wf = true;
        try wrap_rb.beginObject(a);
        try wrap_rb.fieldRaw(a, &wf, "settings", settings_obj);
        try wrap_rb.fieldString(a, &wf, "data_dir", data_dir);
        try wrap_rb.endObject(a);
        return .{
            .settings_obj = settings_obj,
            .wrapper = try wrap_rb.buf.toOwnedSlice(a),
        };
    }

    fn mergeSandboxIntoSettingsAlloc(
        a: Allocator,
        wrapper_json: []const u8,
        data_dir: []const u8,
        clean_sandbox_json: []const u8,
    ) !MergedSettings {
        return mergeSettingsFieldAlloc(a, wrapper_json, data_dir, "sandbox", clean_sandbox_json);
    }

    fn settingsStateWithAuthJsonAlloc(self: *Daemon) ![]u8 {
        const a = self.allocator;
        const trimmed = std.mem.trim(u8, self.settings_json, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
            return a.dupe(u8, self.settings_json);
        }
        const codex_auth = auth_probe.codexAuthJsonAlloc(a, trimmed) catch return a.dupe(u8, trimmed);
        defer a.free(codex_auth);
        const body = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
        if (body.len == 0) {
            return std.fmt.allocPrint(a, "{{\"codex_auth\":{s}}}", .{codex_auth});
        }
        return std.fmt.allocPrint(a, "{{{s},\"codex_auth\":{s}}}", .{ body, codex_auth });
    }

    pub fn deinit(self: *Daemon) void {
        self.stopping.store(true, .release);
        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        if (self.listener) |*ln| ln.close();
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.pid_mu.lockUncancelable(io);
            var pit = self.active_pids.iterator();
            while (pit.next()) |kv| {
                thread_lock.terminateChild(kv.value_ptr.*, false);
                self.allocator.free(kv.key_ptr.*);
            }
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
        self.relay_mgr.deinit();
        self.pty.deinit();
        self.store.close();
        self.allocator.free(self.probe_json);
        if (self.extensions_settings_json) |ej| self.allocator.free(ej);
        self.allocator.free(self.settings_json);
        self.allocator.free(self.self_exe);
        self.allocator.free(self.build_id);
        self.allocator.free(self.data_dir);
        self.allocator.destroy(self);
    }

    fn registerClient(self: *Daemon, peer_pid: ?u32) void {
        _ = self.connected_clients.fetchAdd(1, .acq_rel);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.clients_mu.lockUncancelable(io);
        defer self.clients_mu.unlock(io);
        if (peer_pid) |pid| {
            const gop = self.client_pids.getOrPut(self.allocator, pid) catch {
                self.anon_clients += 1;
                return;
            };
            if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
        } else {
            self.anon_clients += 1;
        }
    }

    fn unregisterClient(self: *Daemon, peer_pid: ?u32) void {
        _ = self.connected_clients.fetchSub(1, .acq_rel);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.clients_mu.lockUncancelable(io);
        defer self.clients_mu.unlock(io);
        if (peer_pid) |pid| {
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
        const ctid = self.allocator.dupe(u8, codex_thread_id) catch {
            self.allocator.free(k);
            self.allocator.free(tid);
            return;
        };
        self.active_controls.put(self.allocator, k, .{
            .thread_id = tid,
            .epoch = epoch,
            .io = io,
            .stdin_f = stdin_f,
            .codex_thread_id = ctid,
        }) catch {
            self.allocator.free(k);
            self.allocator.free(tid);
            self.allocator.free(ctid);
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

    /// Inject a native Codex `turn/steer` JSON-RPC request over the single live writer's stdin.
    /// Returns true ONLY if the message was written to the active single writer; never spawns a second process.
    pub fn tryDeliverCodexSteer(self: *Daemon, run_id: []const u8, steer_id: []const u8, text: []const u8) bool {
        const g_io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(g_io);
        defer self.pid_mu.unlock(g_io);
        if (self.cancelled_runs.contains(run_id)) return false;
        const ctrl = self.active_controls.getPtr(run_id) orelse return false;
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
        rb.appendRaw(self.allocator, "[{\"type\":\"text\",\"text\":") catch return false;
        rb.appendQuoted(self.allocator, text) catch return false;
        rb.appendRaw(self.allocator, "}]") catch return false;
        rb.endObject(self.allocator) catch return false;
        rb.endObject(self.allocator) catch return false;

        executor.writeJsonLine(ctrl.io, ctrl.stdin_f, rb.bytes()) catch return false;
        return true;
    }

    fn cancelActiveRun(self: *Daemon, run_id: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        if (!self.cancelled_runs.contains(run_id)) {
            if (self.allocator.dupe(u8, run_id)) |k| {
                self.cancelled_runs.put(self.allocator, k, {}) catch self.allocator.free(k);
            } else |_| {}
        }
        // Gracefully signal Codex `turn/interrupt` on the live stdin before terminating OS process.
        if (self.active_controls.getPtr(run_id)) |ctrl| {
            if (ctrl.codex_thread_id.len > 0 and ctrl.codex_turn_id.len > 0) {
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
                    executor.writeJsonLine(ctrl.io, ctrl.stdin_f, rb.bytes()) catch {};
                } else |_| {}
            }
        }
        if (self.active_pids.get(run_id)) |pid| {
            thread_lock.terminateChild(pid, false);
        }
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
        self.drainThreadQueueLocked(thread_id);
    }

    fn runWorkerEntry(daemon: *Daemon, spec: *executor.LiveTurnSpec) void {
        if (daemon.turn_runner_hook) |hook| {
            hook(daemon.turn_runner_hook_ctx, daemon, spec);
        } else {
            executor.runLiveTurnThread(daemon, spec);
        }
    }

    fn startRunImmediateLocked(
        self: *Daemon,
        thread_id: []const u8,
        run_id: []const u8,
        text: []const u8,
        created_at: []const u8,
        existing_ordinal: ?i64,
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
        const rt = jsonGetStr(t_obj, "Runtime");
        const model = jsonGetStr(t_obj, "Model");
        const effort = jsonGetStr(t_obj, "Effort");
        const perm = jsonGetStr(t_obj, "PermissionMode");
        const tier = jsonGetStr(t_obj, "ServiceTier");
        const prov_id = jsonGetStr(t_obj, "ProviderID");
        const cwd_opt = if (worktree_str.len > 0)
            try a.dupe(u8, worktree_str)
        else
            try self.store.resolveWorkspaceDirAlloc(proj_id, thread_id);
        defer if (cwd_opt) |d| a.free(d);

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

        // Reserve per-thread single-writer lease BEFORE persisting/spawning.
        const lease_key = try a.dupe(u8, thread_id);
        errdefer a.free(lease_key);
        var lease: ThreadLease = .{
            .run_id = try a.dupe(u8, run_id),
            .writer_id = try a.dupe(u8, &writer_hex),
            .epoch = epoch,
            .has_live_worker = spawn_worker,
            .cancelling = false,
        };
        errdefer lease.deinit(a);
        try self.thread_leases.put(a, lease_key, lease);
        errdefer _ = self.releaseThreadLeaseLocked(thread_id, run_id, epoch);

        // Persist Run record with State = "running" & Writer Epoch.
        var rrb: shared.json_raw.RawBuilder = .{};
        errdefer rrb.deinit(a);
        var rf = true;
        try rrb.beginObject(a);
        try rrb.fieldString(a, &rf, "ID", run_id);
        try rrb.fieldString(a, &rf, "ThreadID", thread_id);
        try rrb.fieldString(a, &rf, "Kind", "agent");
        try rrb.fieldString(a, &rf, "Input", text);
        try rrb.fieldString(a, &rf, "ProviderID", prov_id);
        try rrb.fieldString(a, &rf, "WriterID", &writer_hex);
        try rrb.fieldString(a, &rf, "State", "running");
        try rrb.fieldInt(a, &rf, "Epoch", @as(i64, @intCast(epoch)));
        try rrb.fieldString(a, &rf, "CreatedAt", created);
        try rrb.fieldString(a, &rf, "StartedAt", iso_now);
        try rrb.endObject(a);
        const run_json = try rrb.buf.toOwnedSlice(a);
        errdefer a.free(run_json);

        if (existing_ordinal != null) {
            try self.store.updateRunJson(run_id, "running", run_json);
        } else {
            const ord = self.store.nextRunOrdinal(thread_id);
            try self.store.upsertRun(run_id, thread_id, "running", ord, run_json, run_json);
        }

        // Persist immediate User ("input") timeline entry.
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
        try urb.fieldInt(a, &uf, "Seq", user_seq);
        try urb.fieldString(a, &uf, "Kind", "input");
        try urb.fieldString(a, &uf, "Text", text);
        try urb.fieldString(a, &uf, "Status", "completed");
        try urb.fieldString(a, &uf, "StartedAt", iso_now);
        try urb.endObject(a);
        try self.store.upsertTimelineEntry(user_eid, thread_id, run_id, user_seq, urb.bytes());

        const ev_seq = try self.store.emitEvent("RunStarted", if (rt.len > 0) rt else "codex", thread_id, run_id, @as(i64, @intCast(epoch)), user_seq);
        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        self.broadcastDelta(ev_seq, .{ .runs = true, .threads = true, .timeline = true }, thread_id, .run_upsert, run_json);

        if (spawn_worker) {
            const spec = try a.create(executor.LiveTurnSpec);
            errdefer a.destroy(spec);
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
                .provider_id = try a.dupe(u8, prov_id),
                .cwd = try a.dupe(u8, cwd_opt orelse ""),
                .prompt = try a.dupe(u8, text),
                .created_at = try a.dupe(u8, created),
                .started_at = try a.dupe(u8, iso_now),
            };
            _ = self.active_runs.fetchAdd(1, .acq_rel);
            if (std.Thread.spawn(.{}, runWorkerEntry, .{ self, spec })) |worker_thr| {
                worker_thr.detach();
            } else |_| {
                _ = self.active_runs.fetchSub(1, .acq_rel);
                spec.deinit(a);
                a.destroy(spec);
                _ = self.releaseThreadLeaseLocked(thread_id, run_id, epoch);
                // Mark failed so the thread is never stuck active on thread spawn failure.
                var frb: shared.json_raw.RawBuilder = .{};
                defer frb.deinit(a);
                var ff = true;
                frb.beginObject(a) catch return run_json;
                frb.fieldString(a, &ff, "ID", run_id) catch {};
                frb.fieldString(a, &ff, "ThreadID", thread_id) catch {};
                frb.fieldString(a, &ff, "Kind", "agent") catch {};
                frb.fieldString(a, &ff, "Input", text) catch {};
                frb.fieldString(a, &ff, "State", "failed") catch {};
                frb.fieldString(a, &ff, "Detail", "Failed to spawn turn worker thread") catch {};
                frb.fieldInt(a, &ff, "Epoch", @as(i64, @intCast(epoch))) catch {};
                frb.endObject(a) catch {};
                self.store.updateRunJson(run_id, "failed", frb.bytes()) catch {};
            }
        }
        return run_json;
    }

    fn drainThreadQueueLocked(self: *Daemon, thread_id: []const u8) void {
        if (self.stopping.load(.acquire)) return;
        if (self.thread_leases.contains(thread_id)) return;
        const a = self.allocator;
        if (self.store.getActiveRunJsonForThreadAlloc(thread_id) catch null) |active_raw| {
            a.free(active_raw);
            return;
        }
        const q_raw = (self.store.getNextQueuedRunJsonForThreadAlloc(thread_id) catch null) orelse return;
        defer a.free(q_raw);
        var parsed = std.json.parseFromSlice(std.json.Value, a, q_raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const q_id = jsonGetStr(obj, "ID");
        const q_input = jsonGetStr(obj, "Input");
        const q_created = jsonGetStr(obj, "CreatedAt");
        if (q_id.len == 0) return;
        const started_json = self.startRunImmediateLocked(thread_id, q_id, q_input, q_created, 1) catch return;
        a.free(started_json);
    }

    /// Update a thread's bound `ProviderID` & `LastActiveAt` while `actor_mu` is held.
    pub fn updateThreadProviderIdLocked(self: *Daemon, thread_id: []const u8, provider_id: []const u8, last_active: []const u8) void {
        const a = self.allocator;
        const raw = (self.store.getThreadJsonAlloc(thread_id) catch return) orelse return;
        defer a.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const arena = parsed.arena.allocator();
        parsed.value.object.put(arena, "ProviderID", .{ .string = arena.dupe(u8, provider_id) catch return }) catch return;
        if (last_active.len > 0) {
            parsed.value.object.put(arena, "LastActiveAt", .{ .string = arena.dupe(u8, last_active) catch return }) catch return;
        }
        const updated = std.json.Stringify.valueAlloc(a, parsed.value, .{}) catch return;
        defer a.free(updated);
        self.store.updateThreadJson(thread_id, updated) catch {};
    }

    fn jsonGetStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
        const v = obj.get(key) orelse return "";
        return if (v == .string) v.string else "";
    }

    fn normalizePermissionMode(mode: []const u8) ?[]const u8 {
        const s = std.mem.trim(u8, mode, " \t\r\n");
        if (s.len == 0) return "";
        if (std.ascii.eqlIgnoreCase(s, "full-access") or std.ascii.eqlIgnoreCase(s, "bypass") or
            std.ascii.eqlIgnoreCase(s, "bypasspermissions") or std.ascii.eqlIgnoreCase(s, "yolo")) return "full-access";
        if (std.ascii.eqlIgnoreCase(s, "auto") or std.ascii.eqlIgnoreCase(s, "auto-review")) return "auto";
        if (std.ascii.eqlIgnoreCase(s, "auto-accept-edits") or std.ascii.eqlIgnoreCase(s, "acceptedits") or
            std.ascii.eqlIgnoreCase(s, "accept-edits") or std.ascii.eqlIgnoreCase(s, "auto_edit")) return "auto-accept-edits";
        if (std.ascii.eqlIgnoreCase(s, "approval-required") or std.ascii.eqlIgnoreCase(s, "default") or
            std.ascii.eqlIgnoreCase(s, "ask") or std.ascii.eqlIgnoreCase(s, "supervised") or std.ascii.eqlIgnoreCase(s, "plan")) return "approval-required";
        return null;
    }

    fn normalizeEffortLevel(effort: []const u8) ?[]const u8 {
        const s = std.mem.trim(u8, effort, " \t\r\n");
        if (s.len == 0) return "";
        inline for (.{ "low", "medium", "high", "xhigh", "max", "ultra" }) |lvl| {
            if (std.ascii.eqlIgnoreCase(s, lvl)) return lvl;
        }
        return null;
    }

    fn normalizeServiceTier(tier: []const u8) ?[]const u8 {
        const s = std.mem.trim(u8, tier, " \t\r\n");
        if (s.len == 0) return "";
        if (std.ascii.eqlIgnoreCase(s, "default") or std.ascii.eqlIgnoreCase(s, "standard")) return "default";
        if (std.ascii.eqlIgnoreCase(s, "fast") or std.ascii.eqlIgnoreCase(s, "priority")) return "fast";
        if (std.ascii.eqlIgnoreCase(s, "ultrafast")) return "ultrafast";
        return null;
    }

    fn normalizeWorkspaceMode(mode: []const u8) ?[]const u8 {
        const s = std.mem.trim(u8, mode, " \t\r\n");
        if (s.len == 0) return "";
        if (std.ascii.eqlIgnoreCase(s, "local")) return "local";
        if (std.ascii.eqlIgnoreCase(s, "worktree")) return "worktree";
        return null;
    }

    fn lookupRuntimeSettingStrAlloc(a: Allocator, settings_state_json: []const u8, rt: []const u8, field: []const u8) ![]u8 {
        if (settings_state_json.len < 2 or rt.len == 0) return a.dupe(u8, "");
        const parsed = std.json.parseFromSlice(std.json.Value, a, settings_state_json, .{}) catch return a.dupe(u8, "");
        defer parsed.deinit();
        if (parsed.value != .object) return a.dupe(u8, "");
        const root_obj = if (parsed.value.object.get("settings")) |sv|
            (if (sv == .object) sv.object else parsed.value.object)
        else
            parsed.value.object;
        const rts = root_obj.get("runtimes") orelse return a.dupe(u8, "");
        if (rts != .object) return a.dupe(u8, "");
        const cfg_v = rts.object.get(rt) orelse return a.dupe(u8, "");
        if (cfg_v != .object) return a.dupe(u8, "");
        const fv = cfg_v.object.get(field) orelse return a.dupe(u8, "");
        return if (fv == .string) a.dupe(u8, std.mem.trim(u8, fv.string, " \t\r\n")) else a.dupe(u8, "");
    }

    fn lookupRuntimeOrchestratorJsonAlloc(a: Allocator, settings_state_json: []const u8, rt: []const u8) !?[]u8 {
        if (settings_state_json.len < 2 or rt.len == 0) return null;
        const parsed = std.json.parseFromSlice(std.json.Value, a, settings_state_json, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const root_obj = if (parsed.value.object.get("settings")) |sv|
            (if (sv == .object) sv.object else parsed.value.object)
        else
            parsed.value.object;
        const rts = root_obj.get("runtimes") orelse return null;
        if (rts != .object) return null;
        const cfg_v = rts.object.get(rt) orelse return null;
        if (cfg_v != .object) return null;
        const ov = cfg_v.object.get("orchestrator") orelse return null;
        if (ov != .object) return null;
        return try std.json.Stringify.valueAlloc(a, ov, .{});
    }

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
            title_gen.runEphemeralTitleTurnAlloc(a, probe_copy, target.runtime, target.model, worktree_copy, built_prompt) catch {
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

        // Take the snapshot after queuing behind other probes so two per-agent
        // refreshes always merge against the most recently published catalog.
        self.probe_mu.lockUncancelable(io);
        defer self.probe_mu.unlock(io);
        if (force) version_check.invalidateVersionCache(only);
        while (true) {
            var prev: []u8 = undefined;
            var settings: []u8 = undefined;
            const full = blk: {
                self.actor_mu.lockUncancelable(io);
                defer self.actor_mu.unlock(io);
                const fresh = if (self.last_full_probe_ms) |last| std.Io.Clock.awake.now(io).toMilliseconds() - last < 90_000 else false;
                if (cached_only and fresh) return a.dupe(u8, self.probe_json);
                prev = try a.dupe(u8, self.probe_json);
                errdefer a.free(prev);
                settings = try a.dupe(u8, self.settings_json);
                break :blk !fresh or only.len == 0;
            };
            defer a.free(prev);
            defer a.free(settings);
            const result = try discover.probeAllJsonAlloc(a, self.data_dir, prev, settings, if (full) "" else only, 8_000);
            errdefer a.free(result);

            self.actor_mu.lockUncancelable(io);
            defer self.actor_mu.unlock(io);
            if (!std.mem.eql(u8, self.settings_json, settings)) {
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

    /// Core Actor RPC dispatcher (serialized under `actor_mu` -> zero data races!).
    pub fn dispatchRpc(self: *Daemon, method: []const u8, command_id: []const u8, params_json: []const u8, is_v2: bool) !RpcResult {
        // `thread.generate_title` invokes an external LLM CLI (up to 30s), so it manages
        // its own short lock phases around SQLite reads/writes instead of blocking actor_mu.
        if (std.mem.eql(u8, method, "thread.generate_title")) {
            return self.handleGenerateTitle(params_json);
        }
        // `probe` spawns `<cli> --version` for every runtime, so it also runs outside actor_mu.
        if (std.mem.eql(u8, method, "probe")) {
            const P = struct { Runtime: []const u8 = "", Force: bool = false, CachedOnly: bool = false };
            const params = try shared.protocol.parse(P, self.allocator, if (params_json.len == 0 or std.mem.eql(u8, params_json, "null")) "{}" else params_json);
            defer params.deinit();
            const only = std.mem.trim(u8, params.value.Runtime, " \t\r\n");
            return .{ .codec = .json, .body = try self.probeRuntimes(only, params.value.CachedOnly and !params.value.Force, params.value.Force) };
        }
        if (std.mem.eql(u8, method, "tool.list_agents")) {
            const catalog = try self.probeRuntimes("", true, false);
            defer self.allocator.free(catalog);
            return .{ .codec = .json, .body = try discover.availableAgentsJsonAlloc(self.allocator, catalog) };
        }

        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.mem.eql(u8, method, "changes")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const a = self.allocator;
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

        self.actor_mu.lockUncancelable(io);
        defer self.actor_mu.unlock(io);

        // Idempotent command receipt short-circuit
        if (command_id.len > 0) {
            const fp = workspace.sha256Hex(params_json);
            if (try self.store.lookupCommandReceipt(command_id, &fp)) |saved| {
                return .{ .codec = .json, .body = saved };
            }
        }

        const result = try self.handleCoreLocked(method, command_id, params_json, is_v2);

        if (command_id.len > 0 and result.codec == .json) {
            const fp = workspace.sha256Hex(params_json);
            self.store.saveCommandReceipt(command_id, &fp, result.body) catch {};
        }
        return result;
    }

    fn handleCoreLocked(self: *Daemon, method: []const u8, command_id: []const u8, params_json: []const u8, is_v2: bool) !RpcResult {
        const a = self.allocator;

        if (std.mem.eql(u8, method, "ping")) {
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            const pid_val: i64 = if (builtin.os.tag == .windows) 0 else @intCast(std.c.getpid());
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
            try rb.fieldInt(a, &f, "ActiveJobs", act_runs + act_dags);
            try rb.fieldInt(a, &f, "ActiveRuns", act_runs);
            try rb.fieldInt(a, &f, "ActiveDAGRuns", act_dags);
            try rb.fieldInt(a, &f, "ActiveTerminals", @as(i64, @intCast(self.pty.activeCount())));
            try rb.fieldInt(a, &f, "Clients", self.activeClientCount());
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }

        if (std.mem.eql(u8, method, "snapshot")) {
            var thread_id: []const u8 = "";
            var after_seq: i64 = 0;
            var known_revs: ?[6]u64 = null;
            var parsed_opt: ?std.json.Parsed(shared.protocol.ThreadParams) = null;
            defer if (parsed_opt) |p| p.deinit();
            if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) {
                parsed_opt = shared.protocol.parse(shared.protocol.ThreadParams, a, params_json) catch null;
                if (parsed_opt) |p| {
                    thread_id = p.value.ThreadID;
                    after_seq = p.value.AfterSeq;
                    known_revs = p.value.KnownRevs;
                }
            }
            if (is_v2 and known_revs != null) {
                const segs = try self.store.buildSnapshotV2SegmentsAlloc(thread_id, after_seq, known_revs.?);
                return .{ .codec = .raw_segments, .body = segs };
            }
            const json_snap = try self.store.buildSnapshotV1JsonAlloc(thread_id, after_seq);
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
                self.event_cv.waitTimeout(io, &self.actor_mu, .{
                    .duration = .{ .raw = .fromMilliseconds(@min(deadline - now, 250)), .clock = .awake },
                }) catch {};
            }
        }

        if (std.mem.eql(u8, method, "history")) {
            var thread_id: []const u8 = "";
            var parsed_opt: ?std.json.Parsed(shared.protocol.HistoryParams) = null;
            defer if (parsed_opt) |p| p.deinit();
            if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) {
                parsed_opt = shared.protocol.parse(shared.protocol.HistoryParams, a, params_json) catch null;
                if (parsed_opt) |p| thread_id = p.value.ThreadID;
            }
            const entries = try self.store.queryThreadTimelineRaw(thread_id, 0, 240);
            defer a.free(entries);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldRaw(a, &f, "Entries", entries);
            try rb.fieldBool(a, &f, "HasOlder", false);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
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
            if (p.value.ResetIcon) _ = parsed.value.object.swapRemove("Icon");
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
            if (p.value.WorkspaceMode) |v| try parsed.value.object.put(arena, "WorkspaceMode", .{ .string = try arena.dupe(u8, v) });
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
            try self.store.deleteProject(p.value.ProjectID);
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

            if (proj_id.len == 0) return error.InvalidParams;
            if (raw_title.len > 240 or raw_model.len > 128 or raw_prov.len > 200) return error.InvalidParams;
            // Go rejects non-empty ProviderID on thread.create (must resume existing session instead)
            if (raw_prov.len > 0) return error.InvalidParams;

            var rt_buf: [32]u8 = undefined;
            const rt: []const u8 = if (raw_rt.len == 0) "codex" else blk: {
                if (raw_rt.len > rt_buf.len) return error.InvalidParams;
                for (raw_rt, 0..) |ch, i| rt_buf[i] = std.ascii.toLower(ch);
                const lower = rt_buf[0..raw_rt.len];
                if (!title_gen.isKnownRuntime(lower)) return error.InvalidParams;
                break :blk lower;
            };

            const norm_perm_in = normalizePermissionMode(raw_perm) orelse return error.InvalidParams;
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
            const proj_path = jsonGetStr(proj_obj, "Path");
            const proj_git_root = jsonGetStr(proj_obj, "GitRoot");
            const proj_branch = jsonGetStr(proj_obj, "Branch");
            const proj_commit = jsonGetStr(proj_obj, "BaseCommit");
            const proj_def_rt = jsonGetStr(proj_obj, "DefaultRuntime");
            const proj_def_model = jsonGetStr(proj_obj, "DefaultModel");
            const proj_def_effort = jsonGetStr(proj_obj, "DefaultEffort");
            const proj_def_tier = jsonGetStr(proj_obj, "DefaultServiceTier");
            const proj_ws_mode = jsonGetStr(proj_obj, "WorkspaceMode");
            const proj_matches_rt = proj_def_rt.len == 0 or std.ascii.eqlIgnoreCase(proj_def_rt, rt);

            const rt_cfg_mode = try lookupRuntimeSettingStrAlloc(a, self.settings_json, rt, "mode");
            defer a.free(rt_cfg_mode);
            const rt_cfg_effort = try lookupRuntimeSettingStrAlloc(a, self.settings_json, rt, "effort");
            defer a.free(rt_cfg_effort);
            const rt_cfg_tier = try lookupRuntimeSettingStrAlloc(a, self.settings_json, rt, "service_tier");
            defer a.free(rt_cfg_tier);

            const final_title = if (raw_title.len > 0) raw_title else if (proj_name.len > 0) proj_name else "New thread";
            const final_model = if (raw_model.len > 0)
                raw_model
            else if (proj_matches_rt and proj_def_model.len > 0)
                proj_def_model
            else
                "";

            const final_perm: []const u8 = if (norm_perm_in.len > 0)
                norm_perm_in
            else blk: {
                const cfg_m = normalizePermissionMode(rt_cfg_mode) orelse "";
                break :blk if (cfg_m.len > 0) cfg_m else "full-access";
            };

            const eff_candidate: []const u8 = if (norm_eff_in.len > 0)
                norm_eff_in
            else if (proj_matches_rt and proj_def_effort.len > 0)
                (normalizeEffortLevel(proj_def_effort) orelse "")
            else
                "";
            const final_effort: []const u8 = if (eff_candidate.len > 0)
                eff_candidate
            else
                (normalizeEffortLevel(rt_cfg_effort) orelse "");

            var final_tier: []const u8 = "";
            if (title_gen.runtimeSupportsSpeed(rt)) {
                const tier_cand: []const u8 = if (norm_tier_in.len > 0)
                    norm_tier_in
                else if (proj_matches_rt and proj_def_tier.len > 0)
                    (normalizeServiceTier(proj_def_tier) orelse "")
                else
                    (normalizeServiceTier(rt_cfg_tier) orelse "");
                final_tier = if (tier_cand.len > 0) tier_cand else "default";
            }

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
                                try model_efforts_obj.put(ma, key_buf, .{ .string = norm_v });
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
                    orch_json = try lookupRuntimeOrchestratorJsonAlloc(a, self.settings_json, "agy");
                }
            }

            const eff_ws_mode: []const u8 = if (norm_ws_in.len > 0)
                norm_ws_in
            else if (normalizeWorkspaceMode(proj_ws_mode)) |pm|
                (if (pm.len > 0) pm else "local")
            else
                "local";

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

            // Prepare workspace (local vs real `git worktree add -b kephal/<tid>`)
            const ws = try workspace.prepareThreadWorkspaceAlloc(
                a,
                self.data_dir,
                proj_path,
                proj_git_root,
                proj_branch,
                proj_commit,
                eff_ws_mode,
                tid,
            );
            defer ws.deinit(a);

            const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
            defer a.free(iso_now);

            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "ID", tid);
            try rb.fieldString(a, &f, "ProjectID", proj_id);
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
            try rb.fieldString(a, &f, "StorageTier", "warm");
            try rb.fieldString(a, &f, "LastActiveAt", iso_now);
            try rb.endObject(a);
            const t_json = try rb.buf.toOwnedSlice(a);

            const seq = try self.store.emitEvent("ThreadCreated", "host", tid, "", 0, null);
            try self.store.upsertThread(tid, proj_id, ws.worktree, seq, "warm", iso_now, t_json, t_json);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(seq, .{ .threads = true }, tid, .thread_upsert, t_json);
            return .{ .codec = .json, .body = t_json };
        }

        if (std.mem.eql(u8, method, "thread.delete")) {
            const P = struct { ThreadID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ThreadID.len == 0) return error.InvalidParams;
            try self.store.deleteThread(p.value.ThreadID);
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
            if (p.value.Runtime) |next_rt| {
                const prev_rt = jsonGetStr(parsed.value.object, "Runtime");
                if (next_rt.len > 0 and !std.mem.eql(u8, prev_rt, next_rt)) {
                    const prev_pid = jsonGetStr(parsed.value.object, "ProviderID");
                    if (prev_pid.len > 0 and prev_rt.len > 0) {
                        var rs: std.json.ObjectMap = if (parsed.value.object.get("RuntimeSessions")) |v| (if (v == .object) v.object else .empty) else .empty;
                        try rs.put(arena, try arena.dupe(u8, prev_rt), .{ .string = try arena.dupe(u8, prev_pid) });
                        const restored = jsonGetStr(rs, next_rt);
                        try parsed.value.object.put(arena, "RuntimeSessions", .{ .object = rs });
                        try parsed.value.object.put(arena, "ProviderID", .{ .string = try arena.dupe(u8, restored) });
                    } else {
                        try parsed.value.object.put(arena, "ProviderID", .{ .string = "" });
                    }
                    try parsed.value.object.put(arena, "Runtime", .{ .string = try arena.dupe(u8, next_rt) });
                }
            }
            if (p.value.Model) |v| try parsed.value.object.put(arena, "Model", .{ .string = try arena.dupe(u8, v) });
            if (p.value.Effort) |v| try parsed.value.object.put(arena, "Effort", .{ .string = try arena.dupe(u8, v) });
            if (p.value.PermissionMode) |v| try parsed.value.object.put(arena, "PermissionMode", .{ .string = try arena.dupe(u8, v) });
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
            return .{ .codec = .json, .body = updated };
        }

        if (std.mem.eql(u8, method, "run.steer")) {
            const P = struct { RunID: []const u8 = "", ThreadID: []const u8 = "", Text: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const trimmed_text = std.mem.trim(u8, p.value.Text, " \t\r\n");
            if (trimmed_text.len == 0) return error.InvalidParams;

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
            if (lease.cancelling) return error.Conflict;
            if (target_run_id.len > 0 and !std.mem.eql(u8, target_run_id, lease.run_id)) return error.Conflict;
            target_run_id = lease.run_id;

            const user_seq = self.store.nextTimelineSeq(target_thread);
            var eid_buf: [64]u8 = undefined;
            const steer_eid = std.fmt.bufPrint(&eid_buf, "{s}-steer-{d}", .{ target_run_id, user_seq }) catch "steer";

            // Deliver over the SINGLE live writer's stdin (`turn/steer`); reject with Conflict if not steerable.
            if (!self.tryDeliverCodexSteer(target_run_id, steer_eid, p.value.Text)) {
                return error.Conflict;
            }

            const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
            defer a.free(iso_now);
            var urb: shared.json_raw.RawBuilder = .{};
            defer urb.deinit(a);
            var uf = true;
            try urb.beginObject(a);
            try urb.fieldString(a, &uf, "ID", steer_eid);
            try urb.fieldString(a, &uf, "ThreadID", target_thread);
            try urb.fieldString(a, &uf, "RunID", target_run_id);
            try urb.fieldInt(a, &uf, "Seq", user_seq);
            try urb.fieldString(a, &uf, "Kind", "steer");
            try urb.fieldString(a, &uf, "Text", p.value.Text);
            try urb.fieldString(a, &uf, "Status", "sent");
            try urb.fieldString(a, &uf, "StartedAt", iso_now);
            try urb.endObject(a);
            try self.store.upsertTimelineEntry(steer_eid, target_thread, target_run_id, user_seq, urb.bytes());
            const ev_seq = try self.store.emitEvent("EntryUpdated", "codex", target_thread, target_run_id, @as(i64, @intCast(lease.epoch)), user_seq);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(ev_seq, .{ .timeline = true }, target_thread, .entry_upsert, urb.bytes());

            const run_raw = (try self.store.getRunJsonAlloc(target_run_id)) orelse try a.dupe(u8, "{}");
            return .{ .codec = .json, .body = run_raw };
        }

        if (std.mem.eql(u8, method, "run.send")) {
            const P = struct { RunID: []const u8 = "", ThreadID: []const u8 = "", Text: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ThreadID.len == 0 or std.mem.trim(u8, p.value.Text, " \t\r\n").len == 0) return error.InvalidParams;

            const t_raw = (try self.store.getThreadJsonAlloc(p.value.ThreadID)) orelse return error.NotFound;
            defer a.free(t_raw);
            var t_parsed = try std.json.parseFromSlice(std.json.Value, a, t_raw, .{});
            defer t_parsed.deinit();
            if (t_parsed.value != .object) return error.InvalidState;
            const prov_id = jsonGetStr(t_parsed.value.object, "ProviderID");
            const rt = jsonGetStr(t_parsed.value.object, "Runtime");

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

            // Strict Single-Writer Gate: if ANY turn is active (`running` / `dispatching` / `cancelling`)
            // on this thread, ENQUEUE this message as `State = "queued"` instead of spawning a 2nd writer!
            const active_in_db = try self.store.getActiveRunJsonForThreadAlloc(p.value.ThreadID);
            const thread_busy = self.thread_leases.contains(p.value.ThreadID) or active_in_db != null;
            if (active_in_db) |buf| a.free(buf);

            if (thread_busy) {
                const ord = self.store.nextRunOrdinal(p.value.ThreadID);
                var rrb: shared.json_raw.RawBuilder = .{};
                errdefer rrb.deinit(a);
                var rf = true;
                try rrb.beginObject(a);
                try rrb.fieldString(a, &rf, "ID", &run_id);
                try rrb.fieldString(a, &rf, "ThreadID", p.value.ThreadID);
                try rrb.fieldString(a, &rf, "Kind", "agent");
                try rrb.fieldString(a, &rf, "Input", p.value.Text);
                try rrb.fieldString(a, &rf, "ProviderID", prov_id);
                try rrb.fieldString(a, &rf, "State", "queued");
                try rrb.fieldInt(a, &rf, "Epoch", @as(i64, 0));
                try rrb.fieldString(a, &rf, "CreatedAt", iso_now);
                try rrb.endObject(a);
                const q_json = try rrb.buf.toOwnedSlice(a);
                errdefer a.free(q_json);
                try self.store.upsertRun(&run_id, p.value.ThreadID, "queued", ord, q_json, q_json);
                const ev_seq = try self.store.emitEvent("RunQueued", if (rt.len > 0) rt else "codex", p.value.ThreadID, &run_id, 0, null);
                self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                self.broadcastDelta(ev_seq, .{ .runs = true, .threads = true }, p.value.ThreadID, .run_upsert, q_json);
                return .{ .codec = .json, .body = q_json };
            }

            const run_json = try self.startRunImmediateLocked(p.value.ThreadID, &run_id, p.value.Text, iso_now, null);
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
                        try parsed.value.object.put(arena, "State", .{ .string = "cancelled" });
                        const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
                        try self.store.updateRunJson(p.value.RunID, "cancelled", updated);
                        const ev_seq = try self.store.emitEvent("RunFinished", "core", tid, p.value.RunID, 0, null);
                        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                        self.broadcastDelta(ev_seq, .{ .runs = true }, tid, .run_upsert, updated);
                        return .{ .codec = .json, .body = updated };
                    }

                    // Active run: check whether a live worker owns this thread lease.
                    const live_lease = if (self.thread_leases.getPtr(tid)) |l|
                        (l.has_live_worker and std.mem.eql(u8, l.run_id, p.value.RunID))
                    else
                        false;

                    if (live_lease) {
                        // Mark `cancelling` and KEEP the thread lease held until the child process exits & reaps!
                        const lease = self.thread_leases.getPtr(tid).?;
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

                    // Non-live (:memory: test or orphaned run): finalize `cancelled`, release lease, and drain queue!
                    self.cancelActiveRun(p.value.RunID);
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
                    self.drainThreadQueueLocked(tid);
                    return .{ .codec = .json, .body = updated };
                }
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "{}") };
        }

        if (std.mem.eql(u8, method, "run.edit")) {
            const P = struct { RunID: []const u8 = "", Text: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.RunID.len == 0 or std.mem.trim(u8, p.value.Text, " \t\r\n").len == 0) return error.InvalidParams;
            const rraw = (try self.store.getRunJsonAlloc(p.value.RunID)) orelse return error.NotFound;
            defer a.free(rraw);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, rraw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidState;
            const cur_state = jsonGetStr(parsed.value.object, "State");
            if (!std.mem.eql(u8, cur_state, "queued")) return error.Conflict;
            const tid = jsonGetStr(parsed.value.object, "ThreadID");
            const arena = parsed.arena.allocator();
            try parsed.value.object.put(arena, "Input", .{ .string = try arena.dupe(u8, p.value.Text) });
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
            const q_text = jsonGetStr(parsed.value.object, "Input");
            const mode = if (p.value.Mode.len > 0) p.value.Mode else "front";

            if (std.mem.eql(u8, mode, "steer")) {
                const lease = self.thread_leases.get(tid) orelse return error.Conflict;
                if (lease.cancelling) return error.Conflict;
                if (p.value.ActiveRunID.len > 0 and !std.mem.eql(u8, p.value.ActiveRunID, lease.run_id)) return error.Conflict;
                const user_seq = self.store.nextTimelineSeq(tid);
                var eid_buf: [64]u8 = undefined;
                const steer_eid = std.fmt.bufPrint(&eid_buf, "{s}-psteer-{d}", .{ lease.run_id, user_seq }) catch "psteer";
                if (!self.tryDeliverCodexSteer(lease.run_id, steer_eid, q_text)) return error.Conflict;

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
                try urb.fieldInt(a, &uf, "Seq", user_seq);
                try urb.fieldString(a, &uf, "Kind", "steer");
                try urb.fieldString(a, &uf, "Text", q_text);
                try urb.fieldString(a, &uf, "Status", "sent");
                try urb.fieldString(a, &uf, "StartedAt", iso_now);
                try urb.endObject(a);
                try self.store.upsertTimelineEntry(steer_eid, tid, lease.run_id, user_seq, urb.bytes());
                const ev_seq = try self.store.emitEvent("EntryUpdated", "codex", tid, lease.run_id, @as(i64, @intCast(lease.epoch)), user_seq);
                self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                self.broadcastDelta(ev_seq, .{ .runs = true, .timeline = true }, tid, .run_upsert, updated_q);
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
            const raw_settings = if (params_json.len > 0) params_json else "{}";
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldRaw(a, &f, "settings", raw_settings);
            try rb.fieldString(a, &f, "data_dir", self.data_dir);
            try rb.endObject(a);
            const next = try rb.buf.toOwnedSlice(a);
            a.free(self.settings_json);
            self.settings_json = next;
            saveSettingsJsonToDisk(a, self.data_dir, raw_settings);
            self.last_full_probe_ms = null;
            _ = try self.store.emitEvent("SettingsUpdated", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try self.settingsStateWithAuthJsonAlloc() };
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
            const cfg_json = if (draft_cfg) |d| try a.dupe(u8, d) else try sandbox.extractSandboxConfigJsonAlloc(a, self.settings_json);
            defer a.free(cfg_json);
            return .{ .codec = .json, .body = try sandbox.capabilitiesJsonAlloc(a, cfg_json, true) };
        }

        if (std.mem.eql(u8, method, "sandbox.config.save")) {
            const clean_cfg = try sandbox.validateConfigForSaveAlloc(a, params_json, true);
            defer a.free(clean_cfg);
            const merged = try mergeSandboxIntoSettingsAlloc(a, self.settings_json, self.data_dir, clean_cfg);
            defer a.free(merged.settings_obj);
            a.free(self.settings_json);
            self.settings_json = merged.wrapper;
            saveSettingsJsonToDisk(a, self.data_dir, merged.settings_obj);
            _ = try self.store.emitEvent("SettingsUpdated", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try sandbox.capabilitiesJsonAlloc(a, clean_cfg, true) };
        }

        if (std.mem.eql(u8, method, "sandbox.test")) {
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            const cfg_json = if (trimmed.len > 0 and trimmed[0] == '{')
                try a.dupe(u8, trimmed)
            else
                try sandbox.extractSandboxConfigJsonAlloc(a, self.settings_json);
            defer a.free(cfg_json);
            return .{ .codec = .json, .body = try sandbox.runTestForConfigJsonAlloc(a, cfg_json, self.data_dir) };
        }

        if (std.mem.eql(u8, method, "extensions.get")) {
            return .{ .codec = .json, .body = try ext.getStateJsonAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json) };
        }
        if (std.mem.eql(u8, method, "extensions.save")) {
            const res = try ext.saveSettingsAlloc(a, self.data_dir, null, params_json);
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
        if (std.mem.eql(u8, method, "extensions.plugin.delete")) {
            const res = try ext.deletePluginAlloc(a, self.data_dir, self.extensions_settings_json, null, params_json);
            if (self.extensions_settings_json) |old| a.free(old);
            self.extensions_settings_json = res.settings_json;
            return .{ .codec = .json, .body = res.state_json };
        }
        if (std.mem.eql(u8, method, "extensions.plugin.reload")) {
            return .{ .codec = .json, .body = try ext.getStateJsonAlloc(a, self.data_dir, self.extensions_settings_json, null, "{\"include_host\":true}") };
        }
        if (std.mem.eql(u8, method, "extensions.plugin.badges")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"badges\":[]}") };
        }
        if (std.mem.eql(u8, method, "extensions.plugin.logs")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"logs\":[]}") };
        }
        if (std.mem.eql(u8, method, "extensions.pi_market.search")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"packages\":[]}") };
        }
        if (std.mem.eql(u8, method, "extensions.probe_mcp")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"ok\":false,\"server_name\":\"\",\"tools_count\":0,\"latency_ms\":0,\"error\":\"MCP live probe not configured\"}") };
        }
        if (std.mem.eql(u8, method, "extensions.test_hook")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"ok\":false,\"exit_code\":-1,\"stdout\":\"\",\"stderr\":\"\",\"error\":\"Hook dry-run not configured\"}") };
        }

        // Computer Automation (cua-driver)
        if (std.mem.eql(u8, method, "computer.status") or std.mem.eql(u8, method, "computer.install.status")) {
            const ex = try cua.extractConfigAlloc(a, self.settings_json);
            defer ex.deinit(a);
            return .{ .codec = .json, .body = try cua.stateJsonAlloc(a, ex.cfg) };
        }
        if (std.mem.eql(u8, method, "computer.check_update")) {
            const ex = try cua.extractConfigAlloc(a, self.settings_json);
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
                // Bare/null params from manual "Check updates" button implies force.
                force = true;
            }
            return .{ .codec = .json, .body = try cua.checkUpdateStateJsonAlloc(a, ex.cfg, force) };
        }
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
            const merged = try mergeSettingsFieldAlloc(a, self.settings_json, self.data_dir, "computer_use", clean_cfg_json);
            defer a.free(merged.settings_obj);
            a.free(self.settings_json);
            self.settings_json = merged.wrapper;
            saveSettingsJsonToDisk(a, self.data_dir, merged.settings_obj);
            _ = try self.store.emitEvent("SettingsUpdated", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try cua.stateJsonAlloc(a, next_cfg) };
        }
        if (std.mem.eql(u8, method, "computer.install") or std.mem.eql(u8, method, "computer.update")) {
            const ex = try cua.extractConfigAlloc(a, self.settings_json);
            defer ex.deinit(a);
            var target_ver: ?[]u8 = null;
            defer if (target_ver) |tv| a.free(tv);
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') {
                if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("target_version")) |v| if (v == .string) {
                            target_ver = try a.dupe(u8, std.mem.trim(u8, v.string, " \t\r\n"));
                        };
                    }
                } else |_| {}
            }
            const action = if (std.mem.eql(u8, method, "computer.update")) "update" else "install";
            cua.startInstallOrUpdate(action, target_ver orelse "");
            return .{ .codec = .json, .body = try cua.stateJsonAlloc(a, ex.cfg) };
        }
        if (std.mem.eql(u8, method, "computer.install.cancel")) {
            const ex = try cua.extractConfigAlloc(a, self.settings_json);
            defer ex.deinit(a);
            cua.cancelInstall();
            return .{ .codec = .json, .body = try cua.stateJsonAlloc(a, ex.cfg) };
        }
        if (std.mem.eql(u8, method, "computer.grant_permissions")) {
            const ex = try cua.extractConfigAlloc(a, self.settings_json);
            defer ex.deinit(a);
            return .{ .codec = .json, .body = try cua.stateJsonAlloc(a, ex.cfg) };
        }
        if (std.mem.eql(u8, method, "computer.list_tools")) {
            var filter_names: std.ArrayList([]const u8) = .empty;
            defer filter_names.deinit(a);
            var parsed_opt: ?std.json.Parsed(std.json.Value) = null;
            defer if (parsed_opt) |*p| p.deinit();
            const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') {
                parsed_opt = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch null;
                if (parsed_opt) |p| if (p.value == .object) {
                    if (p.value.object.get("names")) |nv| if (nv == .array) {
                        for (nv.array.items) |it| if (it == .string) try filter_names.append(a, it.string);
                    };
                };
            }
            const raw_arr = try cua.listToolsJsonAlloc(a, filter_names.items);
            defer a.free(raw_arr);
            return .{ .codec = .json, .body = try std.fmt.allocPrint(a, "{{\"tools\":{s}}}", .{raw_arr}) };
        }

        if (std.mem.eql(u8, method, "providers.quotas")) {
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
            }
            return .{ .codec = .json, .body = try providers_mod.fetchProviderQuotasJsonAlloc(a, self.data_dir, self.settings_json, force) };
        }

        // E2EE Remote Access (Kephal Relay)
        if (std.mem.eql(u8, method, "relay.status")) {
            return .{ .codec = .json, .body = try self.relay_mgr.statusJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "relay.config")) {
            const res = try self.relay_mgr.updateConfigAlloc(a, params_json);
            defer a.free(res.clean_config_json);
            errdefer a.free(res.status_json);
            const merged = try mergeSettingsFieldAlloc(a, self.settings_json, self.data_dir, "relay", res.clean_config_json);
            defer a.free(merged.settings_obj);
            a.free(self.settings_json);
            self.settings_json = merged.wrapper;
            saveSettingsJsonToDisk(a, self.data_dir, merged.settings_obj);
            _ = try self.store.emitEvent("SettingsUpdated", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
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
        if (std.mem.eql(u8, method, "relay.client.connect")) {
            return .{ .codec = .json, .body = try self.relay_mgr.clientConnectAlloc(a, params_json) };
        }
        if (std.mem.eql(u8, method, "relay.client.disconnect")) {
            return .{ .codec = .json, .body = try self.relay_mgr.clientDisconnectAlloc(a) };
        }
        if (std.mem.eql(u8, method, "relay.client.remove")) {
            return .{ .codec = .json, .body = try self.relay_mgr.clientRemoveHostAlloc(a, params_json) };
        }
        if (std.mem.eql(u8, method, "relay.client.ping")) {
            return .{ .codec = .json, .body = try self.relay_mgr.statusJsonAlloc(a) };
        }

        if (std.mem.eql(u8, method, "files")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const root_dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse
                (if (p.value.Path.len > 0 and std.fs.path.isAbsolute(p.value.Path)) try a.dupe(u8, p.value.Path) else null);
            defer if (root_dir) |d| a.free(d);
            const rel = if (root_dir != null and !std.fs.path.isAbsolute(p.value.Path)) p.value.Path else "";
            return .{ .codec = .json, .body = try workspace.listFilesJsonAlloc(a, root_dir orelse "", rel) };
        }

        if (std.mem.eql(u8, method, "file")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const root_dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse return error.WorkspaceNotFound;
            defer a.free(root_dir);
            const fc = try workspace.readFileChecked(a, root_dir, p.value.Path);
            defer fc.deinit(a);
            const binary = std.mem.indexOfScalar(u8, fc.text, 0) != null;
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "Path", p.value.Path);
            try rb.fieldString(a, &f, "Text", if (binary) "" else fc.text);
            try rb.fieldString(a, &f, "Digest", &fc.digest);
            try rb.fieldBool(a, &f, "Binary", binary);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }

        if (std.mem.eql(u8, method, "file.save")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "", Text: []const u8 = "", Digest: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const root_dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse return error.WorkspaceNotFound;
            defer a.free(root_dir);
            const new_dig = try workspace.saveFileChecked(a, root_dir, p.value.Path, p.value.Digest, p.value.Text);
            _ = self.store.emitEvent("FileSaved", "core", p.value.ThreadID, "", 0, null) catch {};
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

        if (std.mem.eql(u8, method, "diff")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "", File: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse
                (if (p.value.File.len > 0 and p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            const rel = if (p.value.File.len > 0) p.value.File else p.value.Path;
            return .{ .codec = .json, .body = try workspace.fileDiffJsonAlloc(a, dir orelse "", rel) };
        }

        if (std.mem.eql(u8, method, "git.log")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "", Limit: usize = 50 };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse
                (if (p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.gitLogJsonAlloc(a, dir orelse "", p.value.Limit) };
        }

        if (std.mem.eql(u8, method, "git.branches")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse
                (if (p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.gitBranchesJsonAlloc(a, dir orelse "") };
        }

        if (std.mem.eql(u8, method, "daemon.prepare_restart")) {
            const has_work = self.active_runs.load(.acquire) != 0 or
                self.active_dag_runs.load(.acquire) != 0 or
                self.pty.activeCount() != 0;
            if (has_work) return error.DaemonBusy;
            self.draining.store(true, .release);
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }

        if (std.mem.eql(u8, method, "shutdown")) {
            self.stopping.store(true, .release);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }

        // ── CLI Terminal (`tern.*` / `tern.pty.*`) & Session Terminal (`terminal.*`) ──
        if (std.mem.eql(u8, method, "tern.status")) {
            return .{ .codec = .json, .body = try self.pty.statusJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "tern.config.get")) {
            return .{ .codec = .json, .body = try self.pty.configJsonAlloc(a) };
        }
        if (std.mem.eql(u8, method, "tern.config.save")) {
            return .{ .codec = .json, .body = try self.pty.saveConfigJsonAlloc(a, params_json) };
        }
        if (std.mem.eql(u8, method, "tern.spawn")) {
            const P = struct {
                project_id: []const u8 = "",
                agent_kind: []const u8 = "shell",
                initial_prompt: ?[]const u8 = null,
                parent_id: []const u8 = "",
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const cwd = try self.store.resolveWorkspaceDirAlloc(p.value.project_id, "");
            defer if (cwd) |d| a.free(d);
            const bid = try self.pty.spawnCliTab(
                p.value.project_id,
                cwd orelse "",
                p.value.agent_kind,
                p.value.initial_prompt orelse "",
                p.value.parent_id,
            );
            defer a.free(bid);
            const io = std.Io.Threaded.global_single_threaded.io();
            _ = self.store.emitEvent("TerminalChanged", "tern", "", "", 0, null) catch {};
            self.event_cv.broadcast(io);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "block_id", bid);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }
        if (std.mem.eql(u8, method, "tern.focus")) {
            const P = struct { block_id: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            _ = self.pty.focusCliTab(p.value.block_id);
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "tern.close")) {
            const P = struct { block_id: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            _ = self.pty.closeCliTab(p.value.block_id);
            const io = std.Io.Threaded.global_single_threaded.io();
            _ = self.store.emitEvent("TerminalChanged", "tern", "", "", 0, null) catch {};
            self.event_cv.broadcast(io);
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "tern.reopen") or std.mem.eql(u8, method, "tern.relaunch")) {
            const P = struct { block_id: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            if (!try self.pty.reopenCliTab(p.value.block_id)) return error.NotFound;
            const io = std.Io.Threaded.global_single_threaded.io();
            _ = self.store.emitEvent("TerminalChanged", "tern", "", "", 0, null) catch {};
            self.event_cv.broadcast(io);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "block_id", p.value.block_id);
            try rb.endObject(a);
            return .{ .codec = .json, .body = try rb.buf.toOwnedSlice(a) };
        }
        if (std.mem.eql(u8, method, "tern.capture")) {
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
        if (std.mem.eql(u8, method, "tern.pty.attach")) {
            const P = struct {
                block_id: []const u8 = "",
                size: struct { Cols: u16 = 80, Rows: u16 = 24 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            if (!try self.pty.attachCliPty(p.value.block_id, p.value.size.Cols, p.value.size.Rows)) return error.NotFound;
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"Protocol\":1}") };
        }
        if (std.mem.eql(u8, method, "tern.pty.input")) {
            const P = struct { block_id: []const u8 = "", input: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const sess = self.pty.retainCliSession(p.value.block_id) orelse return error.NotFound;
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
        if (std.mem.eql(u8, method, "tern.pty.resize")) {
            const P = struct {
                block_id: []const u8 = "",
                size: struct { Cols: u16 = 80, Rows: u16 = 24 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            if (self.pty.retainCliSession(p.value.block_id)) |sess| {
                defer sess.release();
                try sess.resize(p.value.size.Cols, p.value.size.Rows);
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "tern.pty.split") or std.mem.eql(u8, method, "tern.pty.closePane") or std.mem.eql(u8, method, "tern.pty.focus")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"ok\":true}") };
        }

        if (std.mem.eql(u8, method, "terminal.attach")) {
            const P = struct {
                ThreadID: []const u8 = "",
                ProjectID: []const u8 = "",
                Reopen: bool = true,
                size: struct { Cols: u16 = 80, Rows: u16 = 24 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const term_id = if (p.value.ThreadID.len > 0) p.value.ThreadID else "__global__";
            const cwd = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, term_id)) orelse
                (if (p.value.ProjectID.len == 0 and !std.mem.eql(u8, term_id, "__global__"))
                    try self.store.resolveWorkspaceDirAlloc(term_id, "")
                else
                    null);
            defer if (cwd) |d| a.free(d);
            try self.pty.attachThreadTerminal(term_id, cwd orelse "", p.value.size.Cols, p.value.size.Rows, p.value.Reopen);
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"Protocol\":1}") };
        }
        if (std.mem.eql(u8, method, "terminal.input")) {
            const P = struct { ThreadID: []const u8 = "", input: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const term_id = if (p.value.ThreadID.len > 0) p.value.ThreadID else "__global__";
            const sess = self.pty.retainThreadSession(term_id) orelse return error.NotFound;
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
        if (std.mem.eql(u8, method, "terminal.resize")) {
            const P = struct {
                ThreadID: []const u8 = "",
                size: struct { Cols: u16 = 80, Rows: u16 = 24 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const term_id = if (p.value.ThreadID.len > 0) p.value.ThreadID else "__global__";
            if (self.pty.retainThreadSession(term_id)) |sess| {
                defer sess.release();
                try sess.resize(p.value.size.Cols, p.value.size.Rows);
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, method, "terminal.split") or std.mem.eql(u8, method, "terminal.closePane") or std.mem.eql(u8, method, "terminal.focus")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"ok\":true}") };
        }
        if (std.mem.eql(u8, method, "terminal.stop")) {
            const P = struct { ThreadID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const term_id = if (p.value.ThreadID.len > 0) p.value.ThreadID else "__global__";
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

    /// Start accepting both legacy v1 AND persistent multiplexed v2 connections.
    pub fn serve(self: *Daemon) !void {
        self.listener = try shared.transport.Listener.bind(self.allocator, self.data_dir);
        while (!self.stopping.load(.acquire)) {
            const conn = self.listener.?.accept() catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            const ctx = self.allocator.create(ConnCtx) catch {
                var c = conn;
                c.close(self.allocator);
                continue;
            };
            ctx.* = .{ .daemon = self, .conn = conn };
            const t = std.Thread.spawn(.{}, handleConnection, .{ctx}) catch {
                ctx.conn.close(self.allocator);
                self.allocator.destroy(ctx);
                continue;
            };
            t.detach();
        }
    }

    const ConnCtx = struct {
        daemon: *Daemon,
        conn: shared.transport.Conn,
        write_mu: std.Io.Mutex = .init,
    };

    fn rpcErrorCode(err: anyerror) []const u8 {
        return switch (err) {
            error.Conflict => "conflict",
            error.InvalidParams => "invalid_params",
            error.NotFound => "not_found",
            else => "operation_failed",
        };
    }

    fn handleConnection(ctx: *ConnCtx) void {
        const d = ctx.daemon;
        const a = d.allocator;
        const peer_pid = ctx.conn.peerPid();
        d.registerClient(peer_pid);
        defer {
            d.unregisterClient(peer_pid);
            ctx.conn.close(a);
            a.destroy(ctx);
        }

        const sniff = ctx.conn.sniffPrefix() catch return;
        switch (sniff.version) {
            .v1 => {
                const raw = ctx.conn.readV1BodyWithPrefix(a, &sniff.first4) catch return;
                const req = shared.protocol.parse(shared.protocol.V1Request, a, raw) catch return;
                defer req.deinit();

                if (std.mem.eql(u8, req.value.method, "tern.pty.stream") or std.mem.eql(u8, req.value.method, "terminal.stream")) {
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
                        .@"error" = .{ .code = rpcErrorCode(err), .message = @errorName(err) },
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
                                const err_body = (shared.frame.V2Error{ .code = rpcErrorCode(err), .message = @errorName(err) }).encodeAlloc(a) catch continue;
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
        const is_cli = std.mem.eql(u8, method, "tern.pty.stream");
        const P = struct { block_id: []const u8 = "", ThreadID: []const u8 = "", after: i64 = 0 };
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

        const term_id = if (parsed.value.ThreadID.len > 0) parsed.value.ThreadID else "__global__";
        const sess = (if (is_cli)
            self.pty.retainCliSession(parsed.value.block_id)
        else
            self.pty.retainThreadSession(term_id)) orelse {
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
        var last_exited = false;
        var last_meta_rev: u64 = 0;

        while (!self.stopping.load(.acquire) and !ctx.conn.isPeerClosed()) {
            const delta = sess.readDeltaAlloc(a, cursor, if (last_exited) 100 else 150) catch break;
            defer a.free(delta.bytes);
            const meta = sess.probeAndSnapshotMetaAlloc(a, !sent_initial) catch break;
            defer meta.deinit(a);

            if (!sent_initial or delta.bytes.len > 0 or delta.exited != last_exited or meta.meta_rev != last_meta_rev) {
                seq += 1;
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
                rb.fieldBool(a, &f, "ended", delta.exited) catch break;
                rb.fieldInt(a, &f, "active", 0) catch break;
                rb.fieldString(a, &f, "cwd", meta.cwd) catch break;
                rb.fieldString(a, &f, "title", meta.title) catch break;
                rb.fieldString(a, &f, "location", meta.location) catch break;
                rb.fieldString(a, &f, "remote_target", meta.remote_target) catch break;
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
                sent_initial = true;
            } else if (last_exited) {
                io.sleep(.fromMilliseconds(100), .awake) catch break;
            }
            if (sess.closed.load(.acquire)) break;
        }
    }

    fn wakeAcceptLoop(a: Allocator, data_dir: []const u8) void {
        if (std.mem.eql(u8, data_dir, ":memory:")) return;
        var dummy = shared.transport.Conn.dial(a, data_dir) catch return;
        dummy.close(a);
    }
};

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
