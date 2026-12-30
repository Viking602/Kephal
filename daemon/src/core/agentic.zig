//! Bridge between durable agenticFS bindings and the chat database's UI
//! projection. Acquire the project lock before actor_mu, never the reverse.
const std = @import("std");
const shared = @import("shared");
const afs = @import("../agenticfs/mod.zig");
const Daemon = @import("actor.zig").Daemon;
const terminal = @import("../pty/bindings.zig");
const fs = afs.fs;
const A = std.mem.Allocator;
const Str = []const u8;
const eq = fs.eq;
const Project = afs.Project;
const Binding = afs.Binding;
const Object = std.json.ObjectMap;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn string(obj: Object, key: Str) Str {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn number(obj: Object, key: Str) u64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0;
}

fn object(a: A, raw: Str) !Object {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always });
    if (v != .object) return error.InvalidState;
    return v.object;
}

pub const Context = struct {
    thread: Str,
    project: Str,
    source: Str,
    path: Str,
    mode: Str,
    token: Str,
    runtime: Str,
    role: Str,
    task_id: Str = "",
    permission: Str,
    workspace: Str,
    terminal_id: Str,
    revision: u64 = 0,
    state: Str = "",
    live: bool,
    bot: bool,

    pub fn load(a: A, d: *Daemon, thread: Str) !Context {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        return locked(a, d, thread);
    }

    pub fn locked(a: A, d: *Daemon, thread: Str) !Context {
        if (thread.len == 0) return error.MissingThread;
        const raw = try d.store.getThreadJsonAlloc(thread) orelse return error.NotFound;
        defer d.allocator.free(raw);
        const t = try object(a, raw);
        const project = string(t, "ProjectID");
        const src = try d.store.resolveWorkspaceDirAlloc(project, "") orelse return error.InvalidProjectRoot;
        defer d.allocator.free(src);
        return .{
            .thread = thread,
            .project = project,
            .source = try a.dupe(u8, src),
            .path = string(t, "Worktree"),
            .mode = string(t, "WorkspaceMode"),
            .workspace = string(t, "WorkspaceID"),
            .token = string(t, "WorkspaceToken"),
            .terminal_id = string(t, "TerminalID"),
            .revision = number(t, "WorkspaceRevision"),
            .state = string(t, "WorkspaceState"),
            .runtime = string(t, "Runtime"),
            .role = string(t, "Role"),
            .task_id = string(t, "TaskID"),
            .permission = string(t, "PermissionMode"),
            .live = d.thread_leases.contains(thread),
            .bot = d.isBotRunLocked(thread),
        };
    }

    pub fn requireWriter(self: Context) !void {
        if (self.bot or eq(self.permission, "plan") or eq(self.permission, "read-only") or
            std.mem.indexOf(u8, self.role, "readonly") != null or std.mem.startsWith(u8, self.role, "dag")) return error.Forbidden;
    }

    pub fn open(self: Context, a: A, d: *Daemon) !Project {
        if (self.token.len > 0 and !try Project.configured(a, d.data_dir, self.project)) return error.AgenticStorageUnavailable;
        return Project.open(a, d.data_dir, self.project, self.source);
    }

    pub fn expected(self: Context, p: Project, token: Str) !Binding {
        const b = try p.binding(self.thread);
        if (!eq(self.token, token) or !eq(try bindingToken(p, b), token)) return error.StaleWorkspaceBinding;
        try p.checkBinding(b);
        return b;
    }
};

pub fn bindingToken(p: Project, b: Binding) !Str {
    if (b.binding_seq == 0) return "";
    return fs.signature(p.a, .{ "agenticfs/1", p.id, b.thread_id, b.workspace_id, b.native_id, b.binding_seq, b.lease_epoch });
}

pub const Native = struct {
    id: Str,
    path: Str,
    branch: Str,
    commit: Str,
    inode: u64,
};

pub fn native(p: Project, key: Str) !Native {
    if (key.len == 0) {
        return .{ .id = "", .path = p.source, .branch = "", .commit = "", .inode = try fs.inode(p.source) };
    }
    const info = try p.db.get(Native, "native", key) orelse return error.WorkspaceNotFound;
    if (try fs.inode(info.path) != info.inode) return error.WorkspaceIdentityChanged;
    return info;
}

pub const Projection = shared.protocol.WorkspaceProjection;

pub fn projection(p: Project, b: Binding) !Projection {
    const token = try bindingToken(p, b);
    if (b.workspace_id.len == 0) {
        const info = try native(p, b.native_id);
        return .{
            .WorkspaceID = b.native_id,
            .WorkspaceName = info.branch,
            .WorkspaceMode = if (b.native_id.len != 0) "worktree" else "local",
            .WorkspaceState = "active",
            .WorkspaceToken = token,
            .WorkspaceRevision = 0,
            .WorkspaceRoot = "",
            .WorkspaceInode = info.inode,
            .TerminalID = try p.a.dupe(u8, &terminal.terminalId(b.thread_id, b.native_id, info.path, 0)),
            .Worktree = info.path,
            .Branch = info.branch,
            .BaseCommit = info.commit,
            .BuildCache = "",
            .BindingSeq = b.binding_seq,
            .LeaseEpoch = 0,
        };
    }
    const w = try p.get(b.workspace_id);
    const base = try p.baseOf(w);
    const path = if (w.onDisk()) try afs.checkout.checkedPath(p, w) else "";
    return .{
        .WorkspaceID = w.id,
        .WorkspaceName = w.name,
        .WorkspaceMode = "agenticfs",
        .WorkspaceState = @tagName(w.state),
        .WorkspaceToken = token,
        .WorkspaceRevision = w.revision,
        .WorkspaceRoot = w.root,
        .WorkspaceFormat = @tagName(w.format),
        .WorkspaceInode = w.run_inode,
        .TerminalID = try p.a.dupe(u8, &terminal.terminalId(b.thread_id, w.id, path, b.lease_epoch)),
        .Worktree = path,
        .Branch = "agenticfs",
        .BaseCommit = base.source.commit,
        .BuildCache = if (w.onDisk()) try afs.checkout.cachePath(p, w) else "",
        .BindingSeq = b.binding_seq,
        .LeaseEpoch = b.lease_epoch,
    };
}

pub fn writeProjection(a: A, obj: *Object, info: Projection) !void {
    inline for (@typeInfo(Projection).@"struct".field_names) |field| {
        const item = @field(info, field);
        if (@TypeOf(item) == Str) {
            try obj.put(a, field, .{ .string = item });
        } else {
            try obj.put(a, field, .{ .integer = std.math.cast(i64, item) orelse return error.InvalidWorkspaceBinding });
        }
    }
}

pub fn install(d: *Daemon, p: Project, b: Binding) !Projection {
    const info = try projection(p, b);
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    try applyLocked(d, p, b, info);
    return info;
}

fn applyLocked(d: *Daemon, p: Project, b: Binding, info: Projection) !void {
    if (b.binding_seq == 0) return;
    const thread = b.thread_id;
    const raw = try d.store.getThreadJsonAlloc(thread) orelse return error.NotFound;
    defer d.allocator.free(raw);
    var t = try object(p.a, raw);
    if (!eq(string(t, "ProjectID"), p.id)) return error.ProjectMismatch;
    if (number(t, "BindingSeq") > b.binding_seq) return error.StaleWorkspaceBinding;
    const moved = !eq(string(t, "WorkspaceToken"), info.WorkspaceToken);
    if (moved) {
        // A provider session may have an immutable cwd. Retain the Kephal
        // timeline for handoff, drop only provider-specific resume handles.
        for ([_]Str{ "RuntimeSessions", "RuntimeSessionSeqs", "RuntimeSessionTokens", "ProviderID", "InstanceID" }) |key| _ = t.swapRemove(key);
        try t.put(p.a, "PendingHandoffFrom", .{ .string = string(t, "Runtime") });
    }
    try writeProjection(p.a, &t, info);
    const updated = try std.json.Stringify.valueAlloc(p.a, std.json.Value{ .object = t }, .{});
    if (!eq(raw, updated)) try d.store.updateWorkspaceThread(thread, info.Worktree, updated);
    try d.pty.bindings.publish(d.allocator, thread, info.WorkspaceToken, info.TerminalID);
    if (!eq(raw, updated)) {
        const seq = try d.store.emitEvent("ThreadUpdated", "agenticfs", thread, "", 0, null);
        d.event_cv.broadcast(io());
        d.broadcastDelta(seq, .{ .threads = true }, thread, .thread_upsert, updated);
    }
}

pub fn control(d: *Daemon) afs.feature.State {
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    return d.agenticfs;
}

/// Commit outside actor_mu. Publish only a newer generation so an overtaken
/// request can never undo the current setting in the actor or any GUI.
pub fn setControl(d: *Daemon, a: A, enabled: bool, expected: ?u64, request_id: Str, caller: Str) !afs.feature.State {
    const state = blk: {
        const db = try afs.feature.open(a, d.data_dir);
        defer db.close();
        break :blk try afs.feature.set(db, enabled, expected, request_id, caller);
    };
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    // The fail-closed startup value is not a durable revision. A successful
    // no-op enable may recover it without advancing the default revision.
    if (state.revision > d.agenticfs.revision or d.agenticfs_control_unavailable) {
        d.agenticfs = state;
        d.agenticfs_control_unavailable = false;
        _ = try d.store.emitEvent("SettingsUpdated", "agenticfs", "", "", 0, null);
        d.event_cv.broadcast(io());
    }
    return d.agenticfs;
}

/// Rebuild the chat projection from the durable owner after a restart. No
/// source checkout or compiler runs at startup. Never guess a new path.
pub fn reconcile(d: *Daemon) !void {
    if (!std.fs.path.isAbsolute(d.data_dir)) return;
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Deny tokenless legacy calls even if one project's database has
    // gone missing, is corrupt, or was written by a newer version.
    const guarded = try d.store.queryRawJsonArray(
        "SELECT json_object('id',id) FROM threads WHERE json_valid(CAST(data AS TEXT)) AND " ++
            "(json_extract(CAST(data AS TEXT),'$.WorkspaceMode')='agenticfs' OR length(json_extract(CAST(data AS TEXT),'$.WorkspaceToken'))>0)",
        &.{},
    );
    defer d.allocator.free(guarded);
    const managed = try std.json.parseFromSliceLeaky([]const struct { id: Str }, a, guarded, .{});
    for (managed) |thread| try d.pty.bindings.fence(d.allocator, thread.id, "");
    // A damaged switch must not prevent recovery of existing workspaces.
    d.agenticfs_control_unavailable = false;
    d.agenticfs = afs.feature.read(a, d.data_dir) catch |err| blk: {
        std.log.warn("agenticFS control unavailable ({s}), disabling new allocations", .{@errorName(err)});
        d.agenticfs_control_unavailable = true;
        break :blk .{ .enabled = false };
    };
    if (!try fs.exists(try fs.join(a, d.data_dir, "agenticfs/projects"))) return;
    const raw = try d.store.queryRawJsonArray("SELECT json_object('id',id,'path',path) FROM projects", &.{});
    defer d.allocator.free(raw);
    const projects = try std.json.parseFromSliceLeaky([]const struct { id: Str, path: Str }, a, raw, .{});
    for (projects) |item| {
        var project_arena = std.heap.ArenaAllocator.init(d.allocator);
        defer project_arena.deinit();
        restoreProject(d, project_arena.allocator(), item.id, item.path) catch |err| {
            std.log.warn("agenticFS project {s} remains fenced ({s})", .{ item.id, @errorName(err) });
        };
    }
}

fn restoreProject(d: *Daemon, a: A, id: Str, path: Str) !void {
    if (!try Project.configured(a, d.data_dir, id)) return;
    const p = try Project.open(a, d.data_dir, id, path);
    defer p.close();
    try afs.verify.interruptPending(p);
    for (try p.db.keys("binding")) |thread| {
        const b = try p.binding(thread);
        if (b.binding_seq == 0) continue;
        _ = install(d, p, b) catch |err| {
            if (err != error.NotFound and d.pty.bindings.current(thread, ""))
                try d.pty.bindings.fence(d.allocator, thread, "");
        };
    }
}

pub const Reservation = @import("../pty/pty.zig").PtyManager.Reservation;

/// Reserve the path before checking run leases. A racing terminal observes
/// the reservation under the spawn mutex. A racing worker either already
/// owns a lease under actor_mu, or observes the reservation before taking it.
pub fn reserve(d: *Daemon, p: Project, id: Str, path: Str) !Reservation {
    const hold = try d.pty.reserveDirectory(path);
    errdefer hold.release();
    try ensureIdle(d, p, id, path, "", false);
    return hold;
}

/// Pin the running turn to its own directory. An older process that caused
/// a switch remains associated with its old cwd until its lease is released.
fn activateWorker(d: *Daemon, a: A, thread: Str, run: Str, token: Str) !Projection {
    const ctx = try Context.load(a, d, thread);
    const p = try ctx.open(a, d);
    defer p.close();
    const b = try ctx.expected(p, token);
    try ensureIdle(d, p, b.workspace_id, ctx.path, thread, false);
    const active = if (b.workspace_id.len > 0) (try afs.checkout.activate(p, b)).binding else b;
    const current = try projection(p, active);
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    const lease = d.thread_leases.getPtr(thread) orelse return error.StaleWorkspaceBinding;
    if (!eq(run, lease.run_id) or !eq(token, lease.binding())) return error.StaleWorkspaceBinding;
    try applyLocked(d, p, active, current);
    lease.workspace_binding = current.WorkspaceToken[0..64].*;
    lease.workspace_path = fs.leaseKey(current.Worktree);
    return current;
}

pub fn checkDirectory(d: *Daemon, a: A, thread: Str, run: Str, token: Str) !Projection {
    const ctx = try Context.load(a, d, thread);
    try ctx.requireWriter();
    return activateWorker(d, a, thread, run, token);
}

/// The project lock excludes new managed callers while a disk operation
/// checks active writers. Include detached turns still using the old cwd.
pub fn ensureIdle(d: *Daemon, p: Project, id: Str, path: Str, except: Str, check_terminals: bool) !void {
    if (check_terminals and path.len != 0 and d.pty.usesWorkspace(path)) return error.WorkspaceBusy;
    const key = fs.leaseKey(path);
    const threads = try p.db.keys("binding");
    var related: std.ArrayList(Str) = .empty;
    for (threads) |tid| {
        const bound = try p.binding(tid);
        if (id.len != 0 and eq(id, bound.workspace_id)) try related.append(p.a, tid);
    }
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    var leases = d.thread_leases.iterator();
    while (leases.next()) |entry| {
        const thread = entry.key_ptr.*;
        if (eq(except, thread)) continue;
        if (path.len != 0 and eq(&key, &entry.value_ptr.workspace_path)) return error.WorkspaceBusy;
        for (related.items) |tid| if (eq(thread, tid)) return error.WorkspaceBusy;
    }
}

/// The worker owns the only live turn, so a lazy activation can happen here
/// outside actor_mu and before sandbox resolution, MCP launch or process reuse.
pub fn prepareTurn(d: *Daemon, spec: *@import("../runtime/executor.zig").LiveTurnSpec) !void {
    if (!d.pty.bindings.current(spec.thread_id, spec.workspace_token)) return error.StaleWorkspaceBinding;
    if (spec.workspace_token.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const current = try activateWorker(d, a, spec.thread_id, spec.run_id, spec.workspace_token);
    if (!eq(current.WorkspaceMode, "agenticfs") and !eq(current.Worktree, spec.cwd)) return error.StaleWorkspaceBinding;
    const path = try d.allocator.dupe(u8, current.Worktree);
    d.allocator.free(spec.cwd);
    spec.cwd = path;
    const token = try d.allocator.dupe(u8, current.WorkspaceToken);
    d.allocator.free(spec.workspace_token);
    spec.workspace_token = token;
    spec.build_cache = try d.allocator.dupe(u8, current.BuildCache);
    if (!d.pty.bindings.current(spec.thread_id, token)) return error.StaleWorkspaceBinding;
}

/// The same selector is used by thread.create and delegated workers. Explicit
/// native worktrees always keep their original semantics. Ordinary local
/// threads keep using the main directory even when the global switch is on.
pub const Allocation = struct {
    ws: @import("../workspace/workspace.zig").PreparedWorkspace,
    view: ?Projection = null,

    pub fn fields(self: Allocation, rb: *shared.json_raw.RawBuilder, a: A, first: *bool) !void {
        const info = self.view orelse return;
        inline for ([_]Str{ "WorkspaceID", "WorkspaceName", "WorkspaceState", "WorkspaceToken", "WorkspaceRoot", "WorkspaceFormat", "TerminalID", "BuildCache" }) |key|
            try rb.fieldString(a, first, key, @field(info, key));
        inline for ([_]Str{ "WorkspaceRevision", "WorkspaceInode", "LeaseEpoch", "BindingSeq" }) |key|
            try rb.fieldInt(a, first, key, @field(info, key));
    }

    pub fn publishLocked(self: Allocation, d: *Daemon, thread: Str) !void {
        if (self.view) |info| try d.pty.bindings.publish(d.allocator, thread, info.WorkspaceToken, info.TerminalID);
    }
};

pub const Selection = struct {
    mode: Str,
    head: Str = "",
    expected_parent: ?Str = null,
    inherited: bool = false,

    fn ordinary(self: Selection, d: *Daemon, a: A, project: Object, thread: Str) !Allocation {
        const mode = if (eq(self.mode, "isolated")) "worktree" else self.mode;
        return .{ .ws = try @import("../workspace/workspace.zig").prepareThreadWorkspaceAlloc(a, d.data_dir, string(project, "Path"), string(project, "GitRoot"), string(project, "Branch"), self.head, mode, thread) };
    }

    // Never interpret InvalidProjectRoot as permission to fall back. Check
    // that Git still reports precisely the recorded enclosing checkout.
    fn needsOrdinary(self: Selection, a: A, project: Object) !bool {
        const src = string(project, "Path");
        if (self.head.len == 0) {
            if (!self.inherited) return false;
            // An inaccessible or moved directory is not a plain folder.
            _ = try fs.canonical(a, src);
            return true;
        }
        const git = string(project, "GitRoot");
        if (git.len == 0 or eq(git, src)) return false;
        const root = try fs.canonical(a, git);
        const dir = try fs.canonical(a, src);
        if (eq(root, dir)) return false;
        if (!fs.within(root, dir) or !eq(root, try fs.canonical(a, try @import("../workspace/workspace.zig").gitRoot(a, dir))))
            return error.TargetCheckoutChanged;
        return true;
    }
};

pub fn prepareLocked(d: *Daemon, a: A, arena: A, project: Object, thread: Str, parent_thread: Str, selection: Selection) !Allocation {
    const src = string(project, "Path");
    const mode = selection.mode;
    const expected_parent = selection.expected_parent;
    const gate = d.agenticfs;
    if (!gate.enabled and eq(mode, "agenticfs")) return error.AgenticDisabled;
    const isolated = eq(mode, "isolated") or eq(mode, "agenticfs");
    const in_transaction = @import("../c_libs.zig").sqlite.sqlite3_get_autocommit(d.store.db) == 0;
    if (expected_parent != null and (!gate.enabled or !isolated)) return error.AgenticDisabled;
    if (gate.enabled and isolated and in_transaction) return error.WorkspaceBusy;
    if (!gate.enabled or !isolated) return selection.ordinary(d, a, project, thread);
    const project_id = string(project, "ID");
    // All input slices are parsed copies owned by the caller. No Store
    // statements are alive here, and the worker has not been published.
    const managed: ?Projection = blk: {
        d.actor_mu.unlock(io());
        defer d.actor_mu.lockUncancelable(io());
        const automatic = eq(mode, "isolated") and expected_parent == null;
        const ordinary = automatic and try selection.needsOrdinary(arena, project);
        if (ordinary and !try Project.configured(arena, d.data_dir, project_id)) break :blk null;
        const p = try Project.open(arena, d.data_dir, project_id, src);
        defer p.close();
        const config = try p.policy();
        const parent_binding = if (parent_thread.len == 0) null else try p.binding(parent_thread);
        if (expected_parent) |token| {
            if (parent_binding == null or parent_binding.?.workspace_id.len == 0 or !eq(try bindingToken(p, parent_binding.?), token))
                return error.StaleWorkspaceBinding;
        }
        const source = if (parent_binding) |b| b.workspace_id else "";
        // An existing database can contain a folder allowlist or a policy
        // even when no workspace is active. Never expand either implicitly.
        const can_fallback = automatic and source.len == 0 and config.revision == 0 and
            !try p.db.has("meta", "folder_scope");
        if (ordinary and can_fallback) break :blk null;
        if (source.len > 0) {
            const parent = try p.get(source);
            if (parent.onDisk()) {
                try ensureIdle(d, p, source, try afs.checkout.checkedPath(p, parent), parent_thread, true);
                _ = try afs.checkout.checkpoint(p, try p.binding(parent_thread), &.{});
            }
        }
        const created = p.create(.{
            .thread_id = thread,
            .request_id = try std.fmt.allocPrint(arena, "thread/{s}", .{thread}),
            .source_id = source,
            .saved = true,
            .expected_policy = config.revision,
            .expected_control = gate.revision,
        }) catch |err| switch (err) {
            error.AgenticSubmoduleUnsupported, error.AgenticBaseBudgetExceeded => {
                if (can_fallback and selection.head.len > 0) break :blk null;
                return err;
            },
            else => return err,
        };
        break :blk try projection(p, created.binding);
    };
    const raw = try d.store.getProjectJsonAlloc(project_id) orelse return error.ProjectMismatch;
    defer d.allocator.free(raw);
    const latest = try object(arena, raw);
    // The allocation was committed under the global guard. A subsequent
    // disable preserves it, so finish publishing its chat projection.
    if (!eq(string(latest, "Path"), src)) return error.AgenticPolicyChanged;
    if (expected_parent) |token| {
        if (!d.pty.bindings.current(parent_thread, token)) return error.StaleWorkspaceBinding;
    }
    const info = managed orelse {
        if (d.agenticfs.revision != gate.revision or !d.agenticfs.enabled or
            !eq(string(latest, "GitRoot"), string(project, "GitRoot")) or
            !eq(string(latest, "BaseCommit"), string(project, "BaseCommit"))) return error.AgenticPolicyChanged;
        return selection.ordinary(d, a, latest, thread);
    };
    const branch = try a.dupe(u8, info.Branch);
    errdefer a.free(branch);
    const commit = try a.dupe(u8, info.BaseCommit);
    errdefer a.free(commit);
    const kind = try a.dupe(u8, "agenticfs");
    errdefer a.free(kind);
    return .{ .view = info, .ws = .{ .worktree = try a.dupe(u8, info.Worktree), .branch = branch, .base_commit = commit, .workspace_mode = kind } };
}
