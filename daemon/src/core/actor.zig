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
const title_gen = @import("../runtime/title.zig");
const Allocator = std.mem.Allocator;

pub const TitleGenHookFn = *const fn (ctx: ?*anyopaque, a: Allocator, runtime: []const u8, model: []const u8, prompt: []const u8) anyerror![]u8;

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
    probe_json: []u8,
    subscribers: std.ArrayList(Subscriber) = .empty,
    extra_router: ?ExtraRpcFn = null,
    extra_router_ctx: ?*anyopaque = null,
    listener: ?shared.transport.Listener = null,
    pid_mu: std.Io.Mutex = .init,
    active_pids: std.StringHashMapUnmanaged(std.process.Child.Id) = .empty,
    cancelled_runs: std.StringHashMapUnmanaged(void) = .empty,
    /// Optional test hook overriding the ephemeral CLI invocation in `thread.generate_title`.
    title_gen_hook: ?TitleGenHookFn = null,
    title_gen_hook_ctx: ?*anyopaque = null,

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
        const def_settings = loadSettingsStateJsonAlloc(a, data_dir) catch try std.fmt.allocPrint(a, "{{\"settings\":{{}},\"data_dir\":\"{s}\"}}", .{data_dir});
        errdefer a.free(def_settings);
        const def_probe = loadProbeMapJsonAlloc(a, data_dir) catch try a.dupe(
            u8,
            "{\"agy\":{\"ID\":\"agy\",\"Name\":\"AGY\"},\"claude\":{\"ID\":\"claude\",\"Name\":\"Claude Code\"},\"codex\":{\"ID\":\"codex\",\"Name\":\"Codex\"},\"dim\":{\"ID\":\"dim\",\"Name\":\"DimCode\"},\"pi\":{\"ID\":\"pi\",\"Name\":\"Pi\"}}",
        );
        errdefer a.free(def_probe);

        self.* = .{
            .allocator = a,
            .data_dir = dir_copy,
            .version = version,
            .build_id = bid_copy,
            .self_exe = exe_copy,
            .store = st,
            .pty = .{ .allocator = a },
            .settings_json = def_settings,
            .probe_json = def_probe,
        };
        return self;
    }

    fn loadSettingsStateJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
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

    pub fn deinit(self: *Daemon) void {
        self.stopping.store(true, .release);
        self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        if (self.listener) |*ln| ln.close();
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.pid_mu.lockUncancelable(io);
            var pit = self.active_pids.iterator();
            while (pit.next()) |kv| {
                if (builtin.os.tag != .windows) _ = std.c.kill(kv.value_ptr.*, std.c.SIG.TERM);
                self.allocator.free(kv.key_ptr.*);
            }
            self.active_pids.deinit(self.allocator);
            var cit = self.cancelled_runs.keyIterator();
            while (cit.next()) |k| self.allocator.free(k.*);
            self.cancelled_runs.deinit(self.allocator);
            self.pid_mu.unlock(io);
        }
        self.subscribers.deinit(self.allocator);
        self.client_pids.deinit(self.allocator);
        self.pty.deinit();
        self.store.close();
        self.allocator.free(self.probe_json);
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

    fn cancelActiveRun(self: *Daemon, run_id: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.pid_mu.lockUncancelable(io);
        defer self.pid_mu.unlock(io);
        if (!self.cancelled_runs.contains(run_id)) {
            if (self.allocator.dupe(u8, run_id)) |k| {
                self.cancelled_runs.put(self.allocator, k, {}) catch self.allocator.free(k);
            } else |_| {}
        }
        if (self.active_pids.get(run_id)) |pid| {
            if (builtin.os.tag != .windows) _ = std.c.kill(pid, std.c.SIG.TERM);
        }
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

    fn importProjectLocked(self: *Daemon, path_in: []const u8, name_in: []const u8) ![]u8 {
        const a = self.allocator;
        if (path_in.len == 0) return error.InvalidParams;
        const io = std.Io.Threaded.global_single_threaded.io();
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

        const io = std.Io.Threaded.global_single_threaded.io();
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

        if (std.mem.eql(u8, method, "probe")) {
            return .{ .codec = .json, .body = try a.dupe(u8, self.probe_json) };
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
            return .{ .codec = .json, .body = try self.importProjectLocked(p.value.Path, p.value.Name) };
        }

        if (std.mem.eql(u8, method, "project.create")) {
            const P = struct { ParentDir: []const u8 = "", Name: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ParentDir.len == 0 or p.value.Name.len == 0) return error.InvalidParams;
            const full = try std.fs.path.join(a, &.{ p.value.ParentDir, p.value.Name });
            defer a.free(full);
            const io = std.Io.Threaded.global_single_threaded.io();
            try std.Io.Dir.cwd().createDirPath(io, full);
            if (workspace.runCommand(a, full, &.{ "git", "init" })) |out| out.deinit(a) else |_| {}
            return .{ .codec = .json, .body = try self.importProjectLocked(full, p.value.Name) };
        }

        if (std.mem.eql(u8, method, "project.clone")) {
            const P = struct { URL: []const u8 = "", ParentDir: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.URL.len == 0 or p.value.ParentDir.len == 0) return error.InvalidParams;
            const base = std.mem.trimEnd(u8, std.fs.path.basename(std.mem.trimEnd(u8, p.value.URL, "/")), ".git");
            const dest = try std.fs.path.join(a, &.{ p.value.ParentDir, if (base.len > 0) base else "repo" });
            defer a.free(dest);
            const out = try workspace.runCommand(a, p.value.ParentDir, &.{ "git", "clone", p.value.URL, dest });
            defer out.deinit(a);
            if (out.exit_code != 0) return error.GitCloneFailed;
            return .{ .codec = .json, .body = try self.importProjectLocked(dest, base) };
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

        if (std.mem.eql(u8, method, "run.send") or std.mem.eql(u8, method, "run.steer")) {
            const P = struct { RunID: []const u8 = "", ThreadID: []const u8 = "", Text: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.ThreadID.len == 0 or std.mem.trim(u8, p.value.Text, " \t\r\n").len == 0) return error.InvalidParams;

            const t_raw = (try self.store.getThreadJsonAlloc(p.value.ThreadID)) orelse return error.NotFound;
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
                try self.store.resolveWorkspaceDirAlloc(proj_id, p.value.ThreadID);
            defer if (cwd_opt) |d| a.free(d);

            var rnd: [12]u8 = undefined;
            std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x55);
            const run_id = std.fmt.bytesToHex(rnd, .lower);
            const now_ms = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
            const iso_now = executor.formatIsoNowAlloc(a) catch try a.dupe(u8, "");
            defer a.free(iso_now);

            // Clear Draft & bump LastActiveAt (preserve Title set at thread.create / thread.generate_title, matching Go!)
            const t_arena = t_parsed.arena.allocator();
            try t_parsed.value.object.put(t_arena, "Draft", .{ .string = "" });
            try t_parsed.value.object.put(t_arena, "LastActiveAt", .{ .string = try t_arena.dupe(u8, iso_now) });
            const updated_thread = try std.json.Stringify.valueAlloc(a, t_parsed.value, .{});
            defer a.free(updated_thread);
            try self.store.updateThreadJson(p.value.ThreadID, updated_thread);

            // Persist Run record
            var rrb: shared.json_raw.RawBuilder = .{};
            errdefer rrb.deinit(a);
            var rf = true;
            try rrb.beginObject(a);
            try rrb.fieldString(a, &rf, "ID", &run_id);
            try rrb.fieldString(a, &rf, "ThreadID", p.value.ThreadID);
            try rrb.fieldString(a, &rf, "Kind", "agent");
            try rrb.fieldString(a, &rf, "Input", p.value.Text);
            try rrb.fieldString(a, &rf, "ProviderID", prov_id);
            try rrb.fieldString(a, &rf, "State", "running");
            try rrb.fieldInt(a, &rf, "Epoch", @as(i64, 1));
            try rrb.fieldString(a, &rf, "CreatedAt", iso_now);
            try rrb.fieldString(a, &rf, "StartedAt", iso_now);
            try rrb.endObject(a);
            const run_json = try rrb.buf.toOwnedSlice(a);
            try self.store.upsertRun(&run_id, p.value.ThreadID, "running", now_ms, run_json, run_json);

            // Persist immediate User ("input") timeline entry
            const user_seq = self.store.nextTimelineSeq(p.value.ThreadID);
            var eid_buf: [64]u8 = undefined;
            const user_eid = std.fmt.bufPrint(&eid_buf, "{s}-input-{d}", .{ &run_id, user_seq }) catch "input";
            var urb: shared.json_raw.RawBuilder = .{};
            defer urb.deinit(a);
            var uf = true;
            try urb.beginObject(a);
            try urb.fieldString(a, &uf, "ID", user_eid);
            try urb.fieldString(a, &uf, "ThreadID", p.value.ThreadID);
            try urb.fieldString(a, &uf, "RunID", &run_id);
            try urb.fieldInt(a, &uf, "Seq", user_seq);
            try urb.fieldString(a, &uf, "Kind", if (std.mem.eql(u8, method, "run.steer")) "steer" else "input");
            try urb.fieldString(a, &uf, "Text", p.value.Text);
            try urb.fieldString(a, &uf, "Status", "completed");
            try urb.fieldString(a, &uf, "StartedAt", iso_now);
            try urb.endObject(a);
            try self.store.upsertTimelineEntry(user_eid, p.value.ThreadID, &run_id, user_seq, urb.bytes());

            const ev_seq = try self.store.emitEvent("RunStarted", if (rt.len > 0) rt else "codex", p.value.ThreadID, &run_id, 1, user_seq);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            self.broadcastDelta(ev_seq, .{ .runs = true, .threads = true, .timeline = true }, p.value.ThreadID, .run_upsert, run_json);

            // Spawn live background execution thread unless in :memory: unit test mode
            if (!std.mem.eql(u8, self.data_dir, ":memory:")) {
                const spec = try a.create(executor.LiveTurnSpec);
                errdefer a.destroy(spec);
                spec.* = .{
                    .thread_id = try a.dupe(u8, p.value.ThreadID),
                    .run_id = try a.dupe(u8, &run_id),
                    .runtime = try a.dupe(u8, if (rt.len > 0) rt else "codex"),
                    .model = try a.dupe(u8, model),
                    .effort = try a.dupe(u8, effort),
                    .permission_mode = try a.dupe(u8, perm),
                    .service_tier = try a.dupe(u8, tier),
                    .provider_id = try a.dupe(u8, prov_id),
                    .cwd = try a.dupe(u8, cwd_opt orelse ""),
                    .prompt = try a.dupe(u8, p.value.Text),
                    .created_at = try a.dupe(u8, iso_now),
                    .started_at = try a.dupe(u8, iso_now),
                };
                _ = self.active_runs.fetchAdd(1, .acq_rel);
                if (std.Thread.spawn(.{}, executor.runLiveTurnThread, .{ self, spec })) |worker_thr| {
                    worker_thr.detach();
                } else |_| {
                    _ = self.active_runs.fetchSub(1, .acq_rel);
                    spec.deinit(a);
                    a.destroy(spec);
                }
            }
            return .{ .codec = .json, .body = run_json };
        }

        if (std.mem.eql(u8, method, "run.cancel")) {
            const P = struct { RunID: []const u8 = "", TaskID: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            if (p.value.RunID.len == 0) return .{ .codec = .json, .body = try a.dupe(u8, "{}") };
            self.cancelActiveRun(p.value.RunID);
            if (try self.store.getRunJsonAlloc(p.value.RunID)) |rraw| {
                defer a.free(rraw);
                var parsed = try std.json.parseFromSlice(std.json.Value, a, rraw, .{});
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const arena = parsed.arena.allocator();
                    const tid = jsonGetStr(parsed.value.object, "ThreadID");
                    try parsed.value.object.put(arena, "State", .{ .string = "cancelled" });
                    const updated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
                    try self.store.updateRunJson(p.value.RunID, "cancelled", updated);
                    _ = try self.store.emitEvent("RunFinished", "core", tid, p.value.RunID, 1, null);
                    self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
                    return .{ .codec = .json, .body = updated };
                }
            }
            return .{ .codec = .json, .body = try a.dupe(u8, "{}") };
        }

        if (std.mem.eql(u8, method, "run.edit") or std.mem.eql(u8, method, "run.promote") or std.mem.eql(u8, method, "run.reconcile")) {
            return .{ .codec = .json, .body = try a.dupe(u8, "{}") };
        }

        if (std.mem.eql(u8, method, "settings.get")) {
            return .{ .codec = .json, .body = try a.dupe(u8, self.settings_json) };
        }

        if (std.mem.eql(u8, method, "settings.save")) {
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldRaw(a, &f, "settings", if (params_json.len > 0) params_json else "{}");
            try rb.fieldString(a, &f, "data_dir", self.data_dir);
            try rb.endObject(a);
            const next = try rb.buf.toOwnedSlice(a);
            a.free(self.settings_json);
            self.settings_json = next;
            _ = try self.store.emitEvent("SettingsUpdated", "core", "", "", 0, null);
            self.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
            return .{ .codec = .json, .body = try a.dupe(u8, self.settings_json) };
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

        if (std.mem.eql(u8, method, "changes")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse
                (if (p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            return .{ .codec = .json, .body = try workspace.changesJsonAlloc(a, dir orelse "") };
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
                Reopen: bool = true,
                size: struct { Cols: u16 = 80, Rows: u16 = 24 } = .{},
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            if (p.value.ThreadID.len == 0) return error.InvalidParams;
            const cwd = try self.store.resolveWorkspaceDirAlloc("", p.value.ThreadID);
            defer if (cwd) |d| a.free(d);
            try self.pty.attachThreadTerminal(p.value.ThreadID, cwd orelse "", p.value.size.Cols, p.value.size.Rows, p.value.Reopen);
            return .{ .codec = .json, .body = try a.dupe(u8, "{\"Protocol\":1}") };
        }
        if (std.mem.eql(u8, method, "terminal.input")) {
            const P = struct { ThreadID: []const u8 = "", input: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const sess = self.pty.retainThreadSession(p.value.ThreadID) orelse return error.NotFound;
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
            if (self.pty.retainThreadSession(p.value.ThreadID)) |sess| {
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
            _ = self.pty.closeSession(p.value.ThreadID);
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
                        .@"error" = .{ .code = "operation_failed", .message = @errorName(err) },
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
                                const err_body = (shared.frame.V2Error{ .code = "operation_failed", .message = @errorName(err) }).encodeAlloc(a) catch continue;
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

        const sess = (if (is_cli)
            self.pty.retainCliSession(parsed.value.block_id)
        else
            self.pty.retainThreadSession(parsed.value.ThreadID)) orelse {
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
