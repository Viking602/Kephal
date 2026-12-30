//! One workspace service for MCP, CLI and GUI. Git, tree, cache and validation
//! I/O run outside actor_mu. The actor only projects durable binding changes.
const std = @import("std");
const shared = @import("shared");
const registry = @import("registry.zig");
const host = @import("../agentic.zig");
const afs = @import("../../agenticfs/mod.zig");
const workspace = @import("../../workspace/workspace.zig");
const warm = @import("../../runtime/warm_pool.zig");
const sandbox = @import("../../sandbox/agent.zig");
const Daemon = @import("../actor.zig").Daemon;
const fs = afs.fs;
const eq = fs.eq;
const A = std.mem.Allocator;
const Str = []const u8;
const Project = afs.Project;
const Binding = afs.Binding;
const Ctx = registry.Ctx;
const fmt = std.fmt.allocPrint;

pub const methods = [_]registry.Method{
    .{ .method = "agenticfs.new", .handle = create, .blocking = true },
    .{ .method = "agenticfs.status", .handle = status, .blocking = true },
    .{ .method = "agenticfs.configure", .handle = configure, .blocking = true },
    .{ .method = "agenticfs.switch", .handle = switchTo, .blocking = true },
    .{ .method = "agenticfs.cache", .handle = cacheLocation, .blocking = true },
    .{ .method = "agenticfs.maintain", .handle = maintain, .blocking = true },
    .{ .method = "agenticfs.checkpoint", .handle = checkpoint, .blocking = true },
    .{ .method = "agenticfs.activate", .handle = activate, .blocking = true },
    .{ .method = "agenticfs.files", .handle = fileTool, .blocking = true },
    .{ .method = "agenticfs.suspend", .handle = suspendWorkspace, .blocking = true },
    .{ .method = "agenticfs.export", .handle = exportSource, .blocking = true },
    .{ .method = "agenticfs.preview", .handle = preview, .blocking = true },
    .{ .method = "agenticfs.verify", .handle = verify, .blocking = true },
    .{ .method = "agenticfs.apply", .handle = apply, .blocking = true },
    .{ .method = "agenticfs.recover", .handle = recover, .blocking = true },
};

const Params = struct {
    ThreadID: Str = "",
    ProjectID: Str = "",
    WorkspaceToken: Str = "",
    RequestID: Str = "",
    FromAgent: bool = false,
    enabled: ?bool = null,
    control_revision: ?u64 = null,
    native_clone: ?bool = null,
    chunk_large_files: ?bool = null,
    protection: ?afs.git.Protection = null,
    authorize_ref: bool = false,
    approved_sources: ?[]const Str = null,
    idle_cache_bytes: ?u64 = null,
    profile: ?afs.cache.Profile = null,
    reserve_bytes: ?u64 = null,
    max_base_bytes: ?u64 = null,
    policy_revision: ?u64 = null,
    name: Str = "",
    workspace_id: Str = "previous",
    source_id: ?Str = null,
    mode: enum { auto, agenticfs, local, worktree } = .auto,
    enter: bool = true,
    saved: bool = false,
    include_local_changes: bool = false,
    new_files: []const Str = &.{},
    private_files: []const Str = &.{},
    import_files: []const Str = &.{},
    action: enum { list, search, read, changes, edit, inspect } = .list,
    target: afs.merge.Target = .origin,
    include_parent: bool = false,
    paths: ?[]const Str = null,
    resolutions: []const afs.selection.Resolution = &.{},
    path: Str = "",
    revision: u64 = 0,
    changes: []const afs.tree.Change = &.{},
    exclusive: bool = false,
    keep_sources: bool = false,
    candidate_id: Str = "",
    require_validation: bool = true,
    argv: []const Str = &.{},
    confirm: bool = false,
    journal_id: Str = "",
    checkpoint_id: Str = "",
    collect: bool = false,
    compact: bool = false,
    release: ?afs.lifecycle.Request = null,
    global_cache: ?afs.global_cache.Request = null,
};

const Kind = enum { create, status, configure, switchTo, activate, files, seal, exportSource, preview, verify, apply, recover, maintain, checkpoint, cache };
fn create(c: *const Ctx) ![]u8 {
    return handle(c, .create);
}
fn status(c: *const Ctx) ![]u8 {
    return handle(c, .status);
}
fn configure(c: *const Ctx) ![]u8 {
    return handle(c, .configure);
}
fn switchTo(c: *const Ctx) ![]u8 {
    return handle(c, .switchTo);
}
fn activate(c: *const Ctx) ![]u8 {
    return handle(c, .activate);
}
fn cacheLocation(c: *const Ctx) ![]u8 {
    return handle(c, .cache);
}
fn maintain(c: *const Ctx) ![]u8 {
    return handle(c, .maintain);
}
fn checkpoint(c: *const Ctx) ![]u8 {
    return handle(c, .checkpoint);
}
fn fileTool(c: *const Ctx) ![]u8 {
    return handle(c, .files);
}
fn suspendWorkspace(c: *const Ctx) ![]u8 {
    return handle(c, .seal);
}
fn exportSource(c: *const Ctx) ![]u8 {
    return handle(c, .exportSource);
}
fn preview(c: *const Ctx) ![]u8 {
    return handle(c, .preview);
}
fn verify(c: *const Ctx) ![]u8 {
    return handle(c, .verify);
}
fn apply(c: *const Ctx) ![]u8 {
    return handle(c, .apply);
}
fn recover(c: *const Ctx) ![]u8 {
    return handle(c, .recover);
}

fn json(c: *const Ctx, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(c.a, value, .{});
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn scope(a: A, d: *Daemon, q: Params, kind: Kind) !host.Context {
    if (q.ThreadID.len == 0) {
        if (q.FromAgent or q.ProjectID.len == 0 or (kind != .status and kind != .configure and kind != .maintain)) return error.MissingThread;
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        const src = try d.store.resolveWorkspaceDirAlloc(q.ProjectID, "") orelse return error.NotFound;
        defer d.allocator.free(src);
        return .{ .thread = "", .project = q.ProjectID, .source = try a.dupe(u8, src), .path = "", .mode = "", .token = "", .runtime = "", .role = "", .permission = "", .workspace = "", .terminal_id = "", .live = false, .bot = false };
    }
    const ctx = try host.Context.load(a, d, q.ThreadID);
    if (q.ProjectID.len > 0 and !eq(ctx.project, q.ProjectID)) return error.ProjectMismatch;
    if (q.FromAgent and (q.collect or q.compact or q.exclusive or q.release != null or q.global_cache != null)) return error.Forbidden;
    if (ctx.bot or std.mem.startsWith(u8, ctx.role, "dag")) return error.Forbidden;
    if (ctx.task_id.len != 0 and (kind == .create or kind == .switchTo or kind == .configure or (q.FromAgent and (kind == .apply or kind == .recover)))) return error.TaskWorkspacePinned;
    if (kind != .status and !(kind == .files and q.action != .edit)) try ctx.requireWriter();
    if (q.FromAgent and (kind == .verify or kind == .apply or kind == .recover or q.authorize_ref) and !eq(ctx.permission, "full-access"))
        return error.Forbidden;
    return ctx;
}

// A typo in a scope, target or verification option must never silently
// broaden an operation. Validate the keys for this method before applying
// defaults. Token is the authenticated transport field, not a workspace
// argument and never part of an idempotency signature.
fn request(a: A, kind: Kind, raw: Str) !Params {
    var body = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    if (body != .object) return error.InvalidWorkspaceRequest;
    _ = body.object.swapRemove("Token");
    const fields: []const Str = switch (kind) {
        .status, .activate => &.{},
        .create => &.{ "control_revision", "mode", "name", "enter", "source_id", "checkpoint_id", "saved", "include_local_changes", "import_files", "new_files" },
        .configure => if (body.object.contains("enabled")) &.{ "enabled", "control_revision" } else &.{ "protection", "authorize_ref", "native_clone", "chunk_large_files", "idle_cache_bytes", "reserve_bytes", "max_base_bytes", "approved_sources" },
        .switchTo => &.{"workspace_id"},
        .checkpoint => &.{ "name", "new_files" },
        .files => &.{ "action", "path", "changes", "revision", "candidate_id" },
        .seal => &.{ "exclusive", "keep_sources", "new_files", "private_files" },
        .exportSource => &.{"new_files"},
        .preview => &.{ "target", "include_parent", "paths", "new_files", "require_validation", "candidate_id", "resolutions" },
        .verify => &.{ "candidate_id", "argv" },
        .apply => &.{ "candidate_id", "confirm" },
        .recover => &.{ "journal_id", "confirm" },
        .maintain => &.{ "collect", "compact", "release", "global_cache", "confirm" },
        .cache => &.{"profile"},
    };
    next: for (body.object.keys()) |key| {
        for ([_]Str{ "ThreadID", "ProjectID", "RequestID", "WorkspaceToken", "FromAgent", "policy_revision" }) |name|
            if (eq(name, key)) continue :next;
        for (fields) |name| if (eq(name, key)) continue :next;
        return error.InvalidWorkspaceRequest;
    }
    if (body.object.get("paths")) |paths| if (paths != .array or paths.array.items.len == 0) return error.InvalidMergeScope;
    const q = try std.json.parseFromValueLeaky(Params, a, body, .{});
    if (body.object.contains("enabled") and (q.enabled == null or q.policy_revision != null)) return error.InvalidWorkspaceRequest;
    return q;
}

fn handle(c: *const Ctx, kind: Kind) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(c.a);
    defer arena.deinit();
    const a = arena.allocator();
    const q = try request(a, kind, c.params_json);
    const d = c.daemon;
    const req_id = if (q.RequestID.len > 0) q.RequestID else if (c.command_id.len > 0) c.command_id else try fs.newId(a);
    if (req_id.len > 192) return error.InvalidOperationId;

    // No open project is required for host settings. The MCP bridge and
    // thread-bound CLI still have to prove their current identity and rights.
    const unscoped = q.ThreadID.len == 0 and q.ProjectID.len == 0 and !q.FromAgent;
    if (q.ThreadID.len == 0 and q.WorkspaceToken.len != 0) return error.StaleWorkspaceBinding;
    if (kind == .status and unscoped) {
        return json(c, .{ .protocol = 1, .control = host.control(d), .workspace_token = "", .workspaces = &[_]afs.Workspace{} });
    }
    if (q.enabled) |enabled| {
        const caller = try fs.signature(a, .{ q.ThreadID, q.ProjectID, q.FromAgent, q.WorkspaceToken });
        var owner: ?Project = null;
        defer if (owner) |p| p.close();
        if (!unscoped) {
            const caller_ctx = try scope(a, d, q, kind);
            if (caller_ctx.thread.len != 0) {
                if (!eq(q.WorkspaceToken, caller_ctx.token)) return error.StaleWorkspaceBinding;
                if (caller_ctx.token.len > 0 or try Project.configured(a, d.data_dir, caller_ctx.project)) {
                    owner = try caller_ctx.open(a, d);
                    _ = try caller_ctx.expected(owner.?, q.WorkspaceToken);
                }
            }
        }
        const state = try host.setControl(d, a, enabled, q.control_revision, req_id, caller);
        return json(c, .{ .scope = "global", .control = state, .preserved = true });
    }
    const ctx = try scope(a, d, q, kind);
    if (q.approved_sources != null and (q.FromAgent or kind != .configure)) return error.Forbidden;
    if ((q.keep_sources or q.private_files.len > 0) and (q.FromAgent or kind != .seal or !q.exclusive)) return error.Forbidden;
    if (q.global_cache) |settings| {
        if (kind != .maintain or q.release != null or q.compact or q.confirm != q.collect) return error.InvalidMaintenanceRequest;
        return json(c, try afs.global_cache.maintain(a, d.data_dir, settings, q.collect));
    }
    if (q.release != null and (kind != .maintain or q.collect or q.compact)) return error.InvalidMaintenanceRequest;
    if (kind == .status and !try Project.configured(a, d.data_dir, ctx.project)) {
        if (ctx.token.len != 0) return error.AgenticStorageUnavailable;
        return json(c, .{ .protocol = 1, .control = host.control(d), .policy = afs.Policy{}, .workspaces = &[_]afs.Workspace{}, .workspace_token = "" });
    }
    const p = try ctx.open(a, d);
    var opened = true;
    defer if (opened) p.close();
    const current = try p.policy();
    if (kind == .status) {
        const binding = if (ctx.thread.len > 0) try p.binding(ctx.thread) else null;
        const info = if (binding != null and binding.?.binding_seq > 0) try host.projection(p, binding.?) else null;
        if (info) |data| {
            if (!eq(data.WorkspaceToken, ctx.token) or !d.pty.bindings.current(ctx.thread, ctx.token) or
                data.WorkspaceRevision != ctx.revision or !eq(data.WorkspaceState, ctx.state) or !eq(data.Worktree, ctx.path))
                _ = try host.install(d, p, binding.?);
        } else if (ctx.thread.len > 0 and ctx.token.len == 0) {
            d.pty.bindings.cancelFence(ctx.thread);
        }
        var pending: std.ArrayList(Str) = .empty;
        for (try p.db.keys("journal")) |id| {
            const j = (try p.db.get(afs.journal.Log, "journal", id)).?;
            if (j.pending() and (eq(j.owner, ctx.workspace) or
                (eq(j.target, ctx.workspace) and (ctx.workspace.len != 0 or (binding != null and binding.?.native_id.len == 0)))))
                try pending.append(a, id);
        }
        const last = if (binding != null and binding.?.workspace_id.len > 0)
            try p.db.get(Str, "latest_candidate", binding.?.workspace_id)
        else
            null;
        const preview_info = if (last) |id| blk: {
            const result = try afs.merge.get(p, id);
            // Status is a cheap historical summary. An external disk edit is
            // detected by the full recheck before verification and application.
            const stale = blk_stale: {
                if (result.applied) break :blk_stale false;
                for ([_]afs.merge.View{ result.source, result.target }) |v| {
                    if (v.id.len == 0) continue;
                    const current_w = try p.get(v.id);
                    if (current_w.revision != v.revision or current_w.lease_epoch != v.epoch or
                        (eq(v.id, result.source.id) and current_w.progress_revision != result.progress_revision))
                        break :blk_stale true;
                }
                break :blk_stale false;
            };
            break :blk .{
                .stale = stale,
                .id = id,
                .source_id = result.source.id,
                .target_id = result.target.id,
                .destination = result.destination,
                .include_parent = result.include_parent,
                .partial = result.partial,
                .source_validation = result.source_validation.state,
                .clean = result.clean,
                .candidate_validation = result.candidate_validation.state,
                .validation_blocked = result.validation_blocked,
                .changes = result.changes.len,
                .conflicts = result.conflicts.len,
                .applied = result.applied,
                .revision = result.source.revision,
            };
        } else null;
        return json(c, .{ .protocol = 1, .control = host.control(d), .policy = current, .binding = binding, .latest_preview = preview_info, .checkpoints = try afs.maintenance.checkpoints(p, ctx.workspace), .current = info, .workspace_token = if (info) |i| i.WorkspaceToken else "", .workspaces = try p.list(), .native_workspaces = try p.db.keys("native"), .recovery = pending.items, .base_ids = try p.db.keys("base"), .checkpoint_ids = try p.db.keys("checkpoint"), .candidate_ids = try p.db.keys("candidate"), .pending_cleanup = try p.db.keys("retiring"), .cache = try afs.cache.budget(p, false), .free_bytes = afs.cache.freeBytes(a, p.db.root) catch null });
    }
    const has_receipt = kind == .create or kind == .switchTo or kind == .configure;
    const req_sig = if (has_receipt) try fs.signature(a, .{ kind, q }) else "";
    const retry_digest = if (has_receipt) blk: {
        var stable = q;
        stable.WorkspaceToken = "";
        break :blk try fs.signature(a, .{ kind, stable });
    } else "";
    const rpc_id = try fmt(a, "rpc/{s}", .{req_id});
    // Creation and switching change the very token that authorized them.
    // A lost reply may therefore be recovered with the original token.
    if (has_receipt) {
        const old_reply = p.replay(Str, rpc_id, req_sig) catch |err| blk: {
            if (err != error.OperationIdReused or ctx.thread.len == 0) return err;
            // Only this exact request under a currently authorized token can
            // use the second digest. An unrelated stale token has no rights.
            const known = try p.retryBound(rpc_id, retry_digest);
            _ = try ctx.expected(p, q.WorkspaceToken);
            break :blk known;
        };
        if (old_reply) |receipt| {
            // A committed intent outlives the chat projection. Repair only
            // today's binding, even if this is an old A → B → A replay.
            if (kind != .configure) {
                const live_binding = try p.binding(ctx.thread);
                if (live_binding.binding_seq != 0) _ = try host.install(d, p, live_binding);
            }
            if (kind == .create or kind == .switchTo) {
                const old = try std.json.parseFromSliceLeaky(shared.protocol.WorkspaceSelection, a, receipt, .{ .ignore_unknown_fields = true });
                if (eq(old.backend, "agenticfs") and try p.db.has("released", old.workspace_id)) return error.WorkspaceReleased;
            }
            return c.a.dupe(u8, receipt);
        }
    }
    const b = if (ctx.thread.len > 0) try ctx.expected(p, q.WorkspaceToken) else Binding{ .thread_id = "" };
    if (q.policy_revision) |revision| if (revision != current.revision) return error.AgenticPolicyChanged;
    if (kind == .configure) {
        var policy = current;
        if (q.protection) |mode| {
            if (mode == .borrow and !q.authorize_ref) return error.ProtectionAuthorizationRequired;
            policy.protection = mode;
        }
        if (q.native_clone) |clone| policy.native_clone = clone;
        if (q.chunk_large_files) |value| policy.chunk_large_files = value;
        if (q.idle_cache_bytes) |v| policy.idle_cache_bytes = v;
        if (q.reserve_bytes) |v| policy.reserve_bytes = v;
        if (q.max_base_bytes) |v| policy.max_base_bytes = v;
        try p.db.begin();
        errdefer p.db.rollback();
        if (q.approved_sources) |paths| try afs.tree.setApprovals(p.db, paths);
        const updated = try p.configure(policy);
        const reply = try std.json.Stringify.valueAlloc(a, .{ .policy = updated, .workspaces = (try p.list()).len, .preserved = true }, .{});
        try p.recordBound(rpc_id, req_sig, retry_digest, reply);
        try p.db.commit();
        return c.a.dupe(u8, reply);
    }
    if (kind == .create or kind == .switchTo) {
        const change_binding = kind == .switchTo or q.enter;
        if (change_binding) try d.pty.bindings.fence(d.allocator, ctx.thread, ctx.token);
        var cancel = change_binding;
        defer if (cancel) d.pty.bindings.cancelFence(ctx.thread);
        const result = if (kind == .create) try newWorkspace(d, p, ctx, b, q, req_id, current) else try select(p, b, q.workspace_id);
        // A fresh branch already has an open publication transaction.
        // Publish the root, selection and replay receipt together.
        if (result.creation_revision == null) try p.db.begin();
        errdefer if (opened) p.db.rollback();
        if (change_binding and eq(result.backend, "agenticfs")) try checkOwner(d, p, ctx.thread, result.id);
        const next = if (change_binding) try bind(p, ctx, b, result) else b;
        const info = if (change_binding) try host.projection(p, next) else null;
        const pending = ctx.live and change_binding;
        const reply = try std.json.Stringify.valueAlloc(a, shared.protocol.WorkspaceSelection{
            .workspace_id = result.id,
            .name = result.name,
            .backend = result.backend,
            .source_root = result.root,
            .entered = change_binding and !pending,
            .pending_next_turn = pending,
            .current = info,
            .instruction = if (pending) @as(Str, "Stop using the old cwd. Continue in this conversation on the next turn.") else "",
        }, .{});
        try p.recordBound(rpc_id, req_sig, retry_digest, reply);
        // Commit failure can mean an unknown outcome. Keep the old terminal
        // fenced until status or startup reconciles the durable binding.
        {
            const gate = if (result.creation_revision) |rev| try afs.feature.guard(a, p.data_dir, rev) else null;
            defer if (gate) |g| g.close();
            cancel = false;
            try p.db.commit();
        }
        if (change_binding) {
            _ = try host.install(d, p, next);
            opened = false;
            p.close();
            warm.evictThread(ctx.thread, "");
        }
        return c.a.dupe(u8, reply);
    }
    if (kind == .maintain) {
        if (q.release) |release| return json(c, try afs.lifecycle.release(p, release, q.confirm, req_id));
        if (q.confirm) return error.InvalidMaintenanceRequest;
        return json(c, try afs.maintenance.run(p, q.collect, q.compact));
    }
    if (b.workspace_id.len == 0) return error.AgenticWorkspaceRequired;
    switch (kind) {
        .checkpoint => {
            const saved = try afs.maintenance.pin(p, b, req_id, q.name, q.new_files);
            _ = try host.install(d, p, b);
            return json(c, saved);
        },
        .activate => {
            const lease = try afs.checkout.activate(p, b);
            return json(c, try host.install(d, p, lease.binding));
        },
        .cache => {
            const trust = try fs.signature(a, .{ ctx.permission, ctx.role, ctx.runtime });
            return json(c, try afs.cache.select(p, b, trust, q.profile orelse return error.InvalidCacheProfile, req_id));
        },
        .files => return fileOperation(c, p, b, q, req_id),
        .seal => {
            const w = try p.get(b.workspace_id);
            const path = if (w.onDisk()) try afs.checkout.checkedPath(p, w) else "";
            try d.pty.bindings.fence(d.allocator, ctx.thread, ctx.token);
            var cancel = true;
            defer if (cancel) d.pty.bindings.cancelFence(ctx.thread);
            const hold: ?host.Reservation = if (q.exclusive and !q.FromAgent and !ctx.live and !try anotherBinding(p, b))
                host.reserve(d, p, w.id, path) catch |err| switch (err) {
                    error.WorkspaceBusy => null,
                    else => return err,
                }
            else
                null;
            defer if (hold) |h| h.release();
            const exclusive = hold != null;
            if (exclusive) warm.evictThread(ctx.thread, "");
            cancel = false;
            const outcome = afs.recovery.suspendSelected(p, b, exclusive, .{ .new_files = q.new_files, .private_files = q.private_files, .keep_sources = q.keep_sources }) catch |err| {
                // A partially sealed checkout no longer has a valid PTY lease.
                // Publish its durable state, or leave it fenced until recovery.
                const live = p.binding(ctx.thread) catch return err;
                if (b.matches(live) and err != error.AgenticCommitOutcomeUnknown)
                    d.pty.bindings.cancelFence(ctx.thread)
                else if (err != error.AgenticCommitOutcomeUnknown)
                    _ = host.install(d, p, live) catch return err;
                return err;
            };
            const installed = try host.install(d, p, try p.binding(ctx.thread));
            var global: ?afs.global_cache.Report = null;
            var deferred = false;
            if (exclusive and outcome.workspace.state == .suspended) {
                p.close();
                opened = false;
                global = afs.global_cache.afterSuspend(a, d.data_dir) catch blk: {
                    deferred = true;
                    break :blk null;
                };
            }
            return json(c, .{ .result = outcome, .current = installed, .global_cache = global, .global_deferred = deferred });
        },
        .exportSource => return json(c, try afs.recovery.exportSource(p, b, req_id, q.new_files)),
        .preview => {
            const candidate = try afs.merge.preview(p, b, .{
                .request_id = req_id,
                .new_files = q.new_files,
                .require_validation = q.require_validation,
                .target = q.target,
                .include_parent = q.include_parent,
                .paths = q.paths,
                .candidate_id = q.candidate_id,
                .resolutions = q.resolutions,
            });
            _ = try host.install(d, p, b);
            return json(c, candidate);
        },
        .verify => {
            const job = try afs.verify.prepare(p, b, q.candidate_id, q.argv, req_id);
            defer job.cleanup();
            p.close();
            opened = false;
            const report = afs.verify.run(a, job, Wrapper{ .d = d, .scope = ctx });
            const reopened = try ctx.open(a, d);
            defer reopened.close();
            const candidate = try afs.verify.finish(reopened, job, report);
            return json(c, .{ .candidate = candidate, .report = report });
        },
        .apply => {
            if (!q.confirm) return error.MergeAuthorizationRequired;
            const candidate = try afs.merge.get(p, q.candidate_id);
            const hold = try host.reserve(d, p, candidate.target.id, if (candidate.target.disk) |disk| disk.identity.path else "");
            defer hold.release();
            const applied = try afs.merge.apply(p, b, q.candidate_id, req_id);
            if (candidate.target.id.len > 0) {
                for (try p.db.keys("binding")) |tid| {
                    const target = try p.binding(tid);
                    if (eq(target.workspace_id, candidate.target.id)) _ = try host.install(d, p, target);
                }
            }
            return json(c, applied);
        },
        .recover => {
            if (!q.confirm) return error.MergeAuthorizationRequired;
            const log = try p.db.get(afs.journal.Log, "journal", q.journal_id) orelse return error.JournalNotFound;
            if (!eq(log.owner, b.workspace_id)) return error.Forbidden;
            const hold = try host.reserve(d, p, log.target, log.checkout.path);
            defer hold.release();
            try afs.journal.rollback(p.db, q.journal_id, b.workspace_id);
            return json(c, .{ .rolled_back = true });
        },
        else => unreachable,
    }
}

fn anotherBinding(p: Project, b: Binding) !bool {
    for (try p.db.keys("binding")) |thread| {
        if (!eq(thread, b.thread_id) and eq((try p.binding(thread)).workspace_id, b.workspace_id)) return true;
    }
    return false;
}

const Selected = struct {
    creation_revision: ?u64 = null,
    id: Str,
    name: Str,
    backend: Str,
    root: Str = "",
};

/// Only one thread may own a managed writable view. Orphan bindings after
/// thread deletion do not prevent adoption, but a surviving PTY or detached
/// run still does. Other threads can always fork a saved checkpoint.
fn checkOwner(d: *Daemon, p: Project, thread: Str, id: Str) !void {
    for (try p.db.keys("binding")) |tid| {
        if (eq(tid, thread) or !eq((try p.binding(tid)).workspace_id, id)) continue;
        const live = blk: {
            d.actor_mu.lockUncancelable(io());
            defer d.actor_mu.unlock(io());
            const raw = try d.store.getThreadJsonAlloc(tid) orelse break :blk false;
            d.allocator.free(raw);
            break :blk true;
        };
        if (live) return error.WorkspaceAlreadyBound;
        const w = try p.get(id);
        try host.ensureIdle(d, p, id, if (w.onDisk()) try afs.checkout.checkedPath(p, w) else "", "", true);
        try p.db.remove("binding", tid);
    }
}

fn bind(p: Project, ctx: host.Context, b: Binding, selected: Selected) !Binding {
    var next = try p.bind(b, if (eq(selected.backend, "agenticfs")) selected.id else "");
    if (eq(selected.backend, "worktree")) next.native_id = selected.id;
    if (b.binding_seq == 0 and ctx.path.len > 0 and !eq(try fs.prospective(p.a, ctx.path), p.source)) {
        // Preserve a native worktree that predates agenticFS. Its first
        // switch back must recover the original path, not the local root.
        const src = try afs.git.identify(p.a, p.source);
        const old = try afs.git.identify(p.a, ctx.path);
        if (!eq(src.common_dir, old.common_dir)) return error.ProjectMismatch;
        const id = try fmt(p.a, "native-{s}", .{(try fs.signature(p.a, .{ p.id, old.path, old.inode }))[0..24]});
        const prefix = "refs/heads/";
        const branch = if (std.mem.startsWith(u8, old.branch, prefix)) old.branch[prefix.len..] else old.branch;
        try p.db.put("native", id, host.Native{ .id = id, .path = old.path, .branch = branch, .commit = old.commit, .inode = old.inode });
        next.previous_native_id = id;
    }
    try p.db.put("binding", next.thread_id, next);
    return next;
}

fn select(p: Project, b: Binding, key: Str) !Selected {
    const previous = eq(key, "previous");
    const id = if (previous) b.previous_id else key;
    const native_id = if (previous) b.previous_native_id else if (std.mem.startsWith(u8, id, "native-")) id else "";
    if (id.len == 0 or eq(id, "local") or native_id.len > 0) {
        const n = try host.native(p, native_id);
        return .{ .id = n.id, .name = n.branch, .backend = if (n.id.len == 0) "local" else "worktree" };
    }
    const w = try p.get(id);
    return .{ .id = w.id, .name = w.name, .backend = "agenticfs", .root = w.root };
}

fn newWorkspace(d: *Daemon, p: Project, ctx: host.Context, b: Binding, q: Params, req_id: Str, policy: afs.Policy) !Selected {
    const gate = host.control(d);
    if (q.control_revision) |revision| if (revision != gate.revision) return error.AgenticPolicyChanged;
    if (q.mode == .agenticfs and !gate.enabled) return error.AgenticDisabled;
    if (q.mode == .local) return select(p, b, "local");
    if (q.mode == .worktree or (q.mode == .auto and !gate.enabled)) {
        if (q.include_local_changes or q.new_files.len != 0 or q.import_files.len != 0 or q.source_id != null or q.checkpoint_id.len != 0) return error.AgenticWorkspaceRequired;
        const origin = try afs.git.identify(p.a, ctx.source);
        const id = try fmt(p.a, "native-{s}", .{(try fs.signature(p.a, .{ p.id, b.thread_id, req_id }))[0..24]});
        const result = try workspace.prepareThreadWorkspaceAlloc(p.a, d.data_dir, origin.path, origin.path, origin.branch, origin.commit, "worktree", id);
        if (result.worktree.len == 0 or !eq(result.workspace_mode, "worktree")) return error.GitWorktreeFailed;
        const created = try afs.git.identify(p.a, result.worktree);
        if (!eq(created.common_dir, origin.common_dir) or !eq(created.commit, origin.commit) or !eq(created.branch, try fmt(p.a, "refs/heads/{s}", .{result.branch})))
            return error.WorkspaceIdentityChanged;
        const n = host.Native{ .id = id, .path = result.worktree, .branch = result.branch, .commit = origin.commit, .inode = created.inode };
        try p.db.put("native", n.id, n);
        return .{ .id = id, .name = n.branch, .backend = "worktree" };
    }
    const source = if (q.checkpoint_id.len != 0) blk: {
        if (q.source_id != null or q.new_files.len > 0) return error.InvalidWorkspaceSource;
        const saved = try p.db.get(afs.maintenance.Checkpoint, "checkpoint", q.checkpoint_id) orelse return error.CheckpointNotFound;
        break :blk saved.workspace_id;
    } else q.source_id orelse b.workspace_id;
    if (source.len != 0 and !q.saved and q.checkpoint_id.len == 0) {
        if (!eq(source, b.workspace_id)) return error.WorkspaceNeedsCheckpoint;
        const parent = try p.get(source);
        if (parent.onDisk()) {
            const path = try afs.checkout.checkedPath(p, parent);
            if (d.pty.usesWorkspace(path) or try anotherBinding(p, b)) return error.WorkspaceBusy;
            _ = try afs.checkout.checkpoint(p, b, q.new_files);
        }
    }
    const staged = try p.stageCreation(.{
        .thread_id = ctx.thread,
        .request_id = req_id,
        .expected = b,
        .expected_policy = policy.revision,
        .enter = false,
        .source_id = source,
        .checkpoint_id = q.checkpoint_id,
        .name = q.name,
        .saved = source.len != 0,
        .expected_control = gate.revision,
        .include_local_changes = q.include_local_changes,
        .import_files = q.import_files,
        .new_files = if (source.len == 0) q.new_files else &.{},
    });
    const w = staged.result.workspace;
    return .{ .id = w.id, .name = w.name, .backend = "agenticfs", .root = w.root, .creation_revision = staged.control_revision };
}

fn fileOperation(c: *const Ctx, p: Project, b: Binding, q: Params, req_id: Str) ![]u8 {
    if (q.action == .inspect) return json(c, try afs.selection.inspect(p, b, q.candidate_id, q.path));
    const w = if (q.action == .edit) try afs.editCurrent(p, b, q.revision, req_id, q.changes) else try afs.checkout.checkpoint(p, b, &.{});
    const base = try p.baseOf(w);
    _ = try host.install(c.daemon, p, b);
    switch (q.action) {
        .read => {
            const entry = try afs.tree.lookup(p.db, w.root, q.path) orelse return json(c, .{ .revision = w.revision, .found = false, .digest = "" });
            if (entry.mode == .directory) return json(c, .{ .revision = w.revision, .found = true, .mode = entry.mode, .digest = entry.id });
            const bytes = try entry.read(p.db, base);
            const binary = std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes);
            if (bytes.len > 4 << 20) return error.AgenticObjectTooLarge;
            return json(c, .{ .revision = w.revision, .found = true, .digest = try fs.digest(p.a, bytes), .mode = entry.mode, .binary = binary, .content = if (binary) @as(Str, "") else bytes });
        },
        .edit => return json(c, .{ .revision = w.revision, .root = w.root }),
        .list, .search => {
            var paths: std.ArrayList(Str) = .empty;
            for (try afs.tree.list(p.db, w.root)) |entry| {
                if (q.path.len > 0 and !(if (q.action == .search) std.ascii.findIgnoreCase(entry.path, q.path) != null else afs.tree.under(entry.path, q.path))) continue;
                try paths.append(p.a, entry.path);
            }
            return json(c, .{ .revision = w.revision, .paths = paths.items });
        },
        .inspect => unreachable,
        .changes => return json(c, .{ .revision = w.revision, .changes = try afs.journal.diff(p.db, w.fork_root, w.root) }),
    }
}

pub const Wrapper = struct {
    d: *Daemon,
    scope: host.Context,
    pub fn wrap(w: Wrapper, a: A, argv: []const Str, root: Str, env: *std.process.Environ.Map) ![]const Str {
        const latest = try host.Context.load(a, w.d, w.scope.thread);
        if (!eq(latest.token, w.scope.token) or !eq(latest.permission, w.scope.permission)) return error.StaleWorkspaceBinding;
        try latest.requireWriter();
        var sb = sandbox.prepare(a, w.d, latest.thread, latest.runtime, argv[0], root);
        defer sb.deinit();
        if (sb.err.len > 0 or sb.warning.len > 0) return error.SandboxUnavailable;
        const wrapped = try sandbox.wrapArgv(&sb, argv, env);
        const result = try a.alloc(Str, wrapped.len);
        for (wrapped, result) |s, *dst| dst.* = try a.dupe(u8, s);
        return result;
    }
};

test "agenticFS golden requests cover every method and shared client projection" {
    const t = std.testing;
    const proto = shared.protocol;
    const Golden = struct {
        thread: proto.Thread,
        project: proto.Project,
        status: proto.AgenticFSStatus,
        selection: proto.WorkspaceSelection,
        task: proto.Task,
        requests: []const struct { method: Str, params: Params },
    };
    // Reject accidental typos, including newly added request arguments.
    const parsed = try std.json.parseFromSlice(Golden, t.allocator, @embedFile("agenticfs_golden"), .{});
    defer parsed.deinit();
    const g = parsed.value;
    try t.expectEqual(methods.len, g.requests.len);
    for (methods) |method| {
        var count: usize = 0;
        for (g.requests) |req| {
            if (!eq(req.method, method.method)) continue;
            if (eq(method.method, "agenticfs.configure")) {
                try t.expect(req.params.ThreadID.len == 0 and req.params.ProjectID.len == 0 and !req.params.enabled.?);
                try t.expectEqual(0, req.params.control_revision.?);
            } else try t.expectEqualStrings(g.thread.ID, req.params.ThreadID);
            if (eq(method.method, "agenticfs.new")) try t.expect(req.params.mode == .auto and req.params.enter);
            if (eq(method.method, "agenticfs.preview")) try t.expect(req.params.target == .main and !req.params.include_parent);
            count += 1;
        }
        try t.expectEqual(1, count);
    }
    try t.expect(g.status.control.enabled and g.status.control.revision == 0 and g.status.policy.chunk_large_files);
    try t.expectEqualStrings(g.thread.WorkspaceToken, g.status.workspace_token);
    try t.expectEqualStrings(g.status.workspaces.?[0].id, g.selection.current.?.WorkspaceID);
    try t.expect(g.selection.pending_next_turn and !g.selection.entered);
    try t.expectEqualStrings("", g.status.current.?.Worktree);
    try t.expectEqualStrings(g.task.CandidateID, g.status.latest_preview.?.id);
    try t.expect(g.task.MergeClean and g.status.latest_preview.?.clean);
    try t.expect(g.status.latest_preview.?.validation_blocked);
    try t.expectEqualStrings("failed", g.task.CandidateValidation);
    try t.expectEqualStrings(g.task.CandidateValidation, g.status.latest_preview.?.candidate_validation);
}

test "agenticFS rejects ambiguous workspace and merge scope before defaults" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.InvalidWorkspaceRequest, request(a, .preview, "{\"path\":\"only.zig\"}"));
    try t.expectError(error.InvalidWorkspaceRequest, request(a, .preview, "{\"pahts\":[\"only.zig\"]}"));
    try t.expectError(error.InvalidWorkspaceRequest, request(a, .apply, "{\"paths\":[\"only.zig\"],\"confirm\":true}"));
    try t.expectError(error.InvalidWorkspaceRequest, request(a, .switchTo, "{\"workspaceId\":\"new\"}"));
    try t.expectError(error.InvalidWorkspaceRequest, request(a, .create, "{\"source\":\"a\"}"));
    try t.expectError(error.InvalidMergeScope, request(a, .preview, "{\"paths\":null}"));
    try t.expectError(error.InvalidMergeScope, request(a, .preview, "{\"paths\":[]}"));
    try t.expectError(error.DuplicateField, request(a, .preview, "{\"paths\":[\"only.zig\"],\"paths\":[\"other.zig\"]}"));
    try t.expectError(error.UnknownField, request(a, .preview, "{\"resolutions\":[{\"path\":\"a\",\"take\":\"text\",\"contents\":\"text\"}]}"));
    const scoped = try request(a, .preview, "{\"Token\":\"bridge\",\"WorkspaceToken\":\"binding\",\"paths\":[\"only.zig\"]}");
    try t.expectEqualStrings("only.zig", scoped.paths.?[0]);
    try t.expectEqualStrings("binding", scoped.WorkspaceToken);
    try t.expect((try request(a, .preview, "{}")).paths == null);
}
