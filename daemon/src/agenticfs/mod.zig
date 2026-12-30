//! Project-scoped agenticFS. Open one handle per request, outside the Actor
//! lock. Slices belong to the caller's request arena. Opening a project holds
//! its cross-process writer lock through publication and reconciliation.
const std = @import("std");
pub const Db = @import("db.zig");
pub const feature = @import("feature.zig");
pub const fs = @import("path.zig");
pub const git = @import("git.zig");
pub const tree = @import("tree.zig");
pub const files = @import("files.zig");
pub const native = @import("native.zig");
pub const cache = @import("cache.zig");
pub const global_cache = @import("global_cache.zig");
pub const maintenance = @import("maintenance.zig");
pub const lifecycle = @import("lifecycle.zig");
pub const recovery = @import("recovery.zig");
pub const private_files = @import("private_files.zig");
pub const checkout = @import("checkout.zig");
pub const merge = @import("merge.zig");
pub const selection = @import("selection.zig");
pub const verify = @import("verify.zig");
pub const journal = @import("journal.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const eq = fs.eq;
const fmt = std.fmt.allocPrint;

pub fn nowMs() i64 {
    return std.Io.Clock.real.now(fs.io()).toMilliseconds();
}

/// Per-project storage choices never select the workspace backend.
pub const Policy = struct {
    native_clone: bool = true,
    chunk_large_files: bool = false,
    protection: git.Protection = .native,
    revision: u64 = 0,
    max_base_bytes: u64 = 1 << 30,
    idle_cache_bytes: u64 = 2 << 30,
    reserve_bytes: u64 = 256 << 20,
};

pub const Workspace = struct {
    id: Str,
    name: Str,
    base_id: Str,
    parent_id: Str = "",
    format: enum { git_v1, native_v2 } = .git_v1,
    // Immutable original roots. fork_root remains the accepted source for
    // the default target, for compatibility with existing diff consumers.
    initial_root: Str = "",
    main_root: Str = "",
    main_progress: Str = "",
    family_progress: Str = "",
    progress_revision: u64 = 0,
    moves: []const selection.Move = &.{},
    /// Only local, explicitly imported or previously published untracked paths.
    local_files: []const Str = &.{},
    fork_root: Str,
    root: Str,
    index_root: Str,
    revision: u64 = 1,
    created_ms: i64,
    state: enum { snapshot, preparing, active, retained, sealing, suspended, quarantined } = .snapshot,
    lease_epoch: u64 = 0,
    run_inode: u64 = 0,
    cloned_files: usize = 0,
    kept_sources: bool = false,
    git_inode: u64 = 0,
    retained_reason: Str = "",

    pub fn onDisk(w: Workspace) bool {
        return w.state == .active or w.state == .retained;
    }
};

pub const Binding = struct {
    thread_id: Str,
    workspace_id: Str = "",
    previous_id: Str = "",
    native_id: Str = "",
    previous_native_id: Str = "",
    binding_seq: u64 = 0,
    lease_epoch: u64 = 0,

    pub fn matches(x: Binding, y: Binding) bool {
        return eq(x.thread_id, y.thread_id) and eq(x.workspace_id, y.workspace_id) and eq(x.native_id, y.native_id) and
            x.lease_epoch == y.lease_epoch and x.binding_seq == y.binding_seq;
    }
};

pub const Creation = struct {
    workspace: Workspace,
    binding: Binding,
    entered: bool,
};

pub const New = struct {
    thread_id: Str,
    request_id: Str,
    expected: ?Binding = null,
    expected_policy: ?u64 = null,
    name: Str = "",
    /// Null inherits the current workspace. An explicit empty id means local.
    source_id: ?Str = null,
    checkpoint_id: Str = "",
    enter: bool = true,
    include_local_changes: bool = false,
    new_files: []const Str = &.{},
    import_files: []const Str = &.{},
    saved: bool = false,
    expected_control: ?u64 = null,
};

const Receipt = struct {
    digest: Str,
    retry_digest: Str = "",
    result: Str,
};

pub const Project = struct {
    db: Db,
    a: A,
    id: Str,
    source: Str,
    data_dir: Str = "",

    pub fn path(a: A, data_dir: Str, project_id: Str) !Str {
        if (project_id.len == 0 or data_dir.len == 0 or !std.fs.path.isAbsolute(data_dir)) return error.InvalidProjectRoot;
        return std.fs.path.join(a, &.{ data_dir, "agenticfs", "projects", try fs.digest(a, project_id) });
    }

    /// Keeps disabled, never-configured projects on the old path without
    /// initializing a store, running Git, or creating a lock file.
    pub fn configured(a: A, data_dir: Str, project_id: Str) !bool {
        return fs.exists(try fs.join(a, try path(a, data_dir, project_id), "agenticfs.sqlite"));
    }

    pub fn open(a: A, data_dir: Str, project_id: Str, source: Str) !Project {
        const dir = try path(a, try fs.prospective(a, data_dir), project_id);
        const local = try fs.prospective(a, source);
        if (fs.within(local, dir) or fs.within(dir, local) or !fs.eq(dir, try fs.prospective(a, dir)))
            return error.InvalidProjectRoot;
        const db = try Db.open(a, dir);
        errdefer db.close();
        if (try db.get(Str, "meta", "project")) |id| {
            if (!eq(id, project_id)) return error.InvalidProjectRoot;
        } else try db.put("meta", "project", project_id);
        return .{ .a = a, .db = db, .id = project_id, .source = local, .data_dir = data_dir };
    }

    pub fn close(p: Project) void {
        p.db.close();
    }

    pub fn policy(p: Project) !Policy {
        return try p.db.get(Policy, "meta", "policy") orelse .{};
    }

    pub fn configure(p: Project, requested: Policy) !Policy {
        const current = try p.policy();
        if (current.revision != requested.revision) return error.AgenticPolicyChanged;
        if (requested.protection == .files) return error.InvalidAgenticPolicy;
        var next = requested;
        next.revision += 1;
        if (next.protection == .native) try p.db.requireV2();
        try p.db.put("meta", "policy", next);
        return next;
    }

    pub fn get(p: Project, id: Str) !Workspace {
        return try p.db.get(Workspace, "workspace", id) orelse error.WorkspaceNotFound;
    }

    pub fn list(p: Project) ![]Workspace {
        const keys = try p.db.keys("workspace");
        const items = try p.a.alloc(Workspace, keys.len);
        for (items, keys) |*item, key| item.* = try p.get(key);
        std.mem.sort(Workspace, items, {}, struct {
            fn before(_: void, x: Workspace, y: Workspace) bool {
                return if (x.created_ms == y.created_ms) std.mem.lessThan(u8, x.id, y.id) else x.created_ms < y.created_ms;
            }
        }.before);
        return items;
    }

    pub fn baseOf(p: Project, w: Workspace) !git.Base {
        return try p.db.get(git.Base, "base", w.base_id) orelse error.AgenticBaseUnavailable;
    }

    pub fn binding(p: Project, thread: Str) !Binding {
        if (thread.len == 0) return error.MissingThread;
        return try p.db.get(Binding, "binding", thread) orelse .{ .thread_id = thread };
    }

    pub fn checkBinding(p: Project, expected: Binding) !void {
        const current = try p.binding(expected.thread_id);
        if (!current.matches(expected)) return error.StaleWorkspaceBinding;
        if (current.workspace_id.len > 0 and (try p.get(current.workspace_id)).lease_epoch != current.lease_epoch)
            return error.StaleWorkspaceBinding;
    }

    pub fn bind(p: Project, old: Binding, target: Str) !Binding {
        try p.checkBinding(old);
        const epoch = if (target.len == 0) 0 else blk: {
            const w = try p.get(target);
            switch (w.state) {
                .preparing, .quarantined => return error.WorkspaceBusy,
                else => break :blk w.lease_epoch,
            }
        };
        const next = Binding{ .thread_id = old.thread_id, .workspace_id = target, .previous_id = old.workspace_id, .previous_native_id = old.native_id, .lease_epoch = epoch, .binding_seq = old.binding_seq + 1 };
        try p.db.put("binding", old.thread_id, next);
        return next;
    }

    /// Re-authorization invalidates old callbacks even if the path is unchanged.
    pub fn renew(p: Project, w: Workspace) !void {
        for (try p.db.keys("binding")) |thread| {
            var b = try p.binding(thread);
            if (eq(b.workspace_id, w.id)) {
                b.lease_epoch = w.lease_epoch;
                b.binding_seq += 1;
                try p.db.put("binding", thread, b);
            }
        }
    }

    pub fn replay(p: Project, comptime T: type, request_id: Str, digest: Str) !?T {
        if (request_id.len == 0 or request_id.len > 256) return error.InvalidOperationId;
        const r = try p.db.get(Receipt, "receipt", request_id) orelse return null;
        if (!eq(r.digest, digest)) return error.OperationIdReused;
        return try std.json.parseFromSliceLeaky(T, p.a, r.result, .{});
    }

    /// A host CLI may have resolved the *new* token before retrying a
    /// successful switch. The caller must first verify this live binding.
    pub fn retryBound(p: Project, id: Str, retry_digest: Str) !Str {
        const r = try p.db.get(Receipt, "receipt", id) orelse return error.OperationIdReused;
        if (retry_digest.len == 0 or !eq(r.retry_digest, retry_digest)) return error.OperationIdReused;
        return std.json.parseFromSliceLeaky(Str, p.a, r.result, .{});
    }

    pub fn record(p: Project, id: Str, digest: Str, result: anytype) !void {
        return p.recordBound(id, digest, "", result);
    }

    pub fn recordBound(p: Project, id: Str, digest: Str, retry_digest: Str, result: anytype) !void {
        try p.db.put("receipt", id, Receipt{ .digest = digest, .retry_digest = retry_digest, .result = try std.json.Stringify.valueAlloc(p.a, result, .{}) });
    }

    fn ensureBase(p: Project, config: Policy) !git.Base {
        const src = try git.identify(p.a, p.source);
        if (fs.within(src.path, try fs.canonical(p.a, p.db.root))) return error.InvalidProjectRoot;
        const id = try fs.signature(p.a, .{ src, config.protection });
        if (try p.db.has("retiring", id)) return error.BaseCleanupPending;
        if (config.protection == .copy) {
            // A detached dependency keeps its id so all saved roots, workspaces
            // and old receipts remain valid. Reuse that independent store.
            const detached_id = try fs.signature(p.a, .{ src, git.Protection.borrow });
            if (try p.db.get(git.Base, "base", detached_id)) |independent| {
                if (independent.protection == .copy) {
                    try independent.check(p.db);
                    return independent;
                }
            }
        }
        if (try p.db.get(git.Base, "base", id)) |base| {
            base.check(p.db) catch return error.AgenticBaseUnavailable;
            return base;
        }
        const tool = git.selectTool(p.a);
        defer tool.restore();
        const info = if (config.protection == .copy)
            try tree.forCopy(p.a, src, config.max_base_bytes)
        else
            try tree.fromGit(p.a, try git.treeListing(p.a, src.path, src.tree), config.max_base_bytes);
        // Refuse before copying or pinning a Git commit that includes a
        // restricted source. Deleted entries can still be read from HEAD.
        for (info.entries) |entry| try tree.authorize(p.db, entry.path);
        const headroom = if (config.protection == .copy) try cache.ensureSpace(p, info.bytes) else 0;
        var base = try p.db.get(git.Base, "preparing", id) orelse git.Base{
            .id = id,
            .source = src,
            .protection = config.protection,
            .bytes = info.bytes,
            .ref = if (config.protection == .copy) "refs/heads/base" else try fmt(p.a, "refs/kephal/agenticfs/{s}/{s}", .{ try fs.newId(p.a), id }),
        };
        // A durable intent precedes any Git mutation. A crash can leave an
        // extra protected base, never a published reference to a missing one.
        if (!try p.db.has("preparing", id)) {
            const plan = try @import("pack.zig").planCopy(p.db, base, info.objects, headroom, config.native_clone);
            try p.db.put("preparing", id, base);
            try git.prepareListed(p.db, base, plan);
        } else {
            base.check(p.db) catch try git.prepare(p.db, base);
        }
        const actual = try git.identify(p.a, p.source);
        if (!src.sameCheckout(actual) or !eq(src.commit, actual.commit)) return error.TargetCheckoutChanged;
        try p.db.begin();
        errdefer p.db.rollback();
        for (info.entries) |entry| {
            if (entry.mode == .link) try fs.validateLink(entry.path, try entry.read(p.db, base));
        }
        base.root = try tree.save(p.db, info.entries);
        try p.db.put("base", id, base);
        try p.db.remove("preparing", id);
        try p.db.commit();
        return base;
    }

    pub fn create(p: Project, req: New) !Creation {
        const staged = try p.stageCreation(req);
        const revision = staged.control_revision orelse return staged.result;
        errdefer p.db.rollback();
        const gate = try feature.guard(p.a, p.data_dir, revision);
        defer gate.close();
        try p.db.commit();
        return staged.result;
    }

    pub const Staged = struct { result: Creation, control_revision: ?u64 = null };

    /// On a fresh creation, leave the transaction open for the caller to
    /// include its final binding and receipt. Guard the recorded control
    /// generation through commit. A replay has no open transaction.
    pub fn stageCreation(p: Project, req: New) !Staged {
        const sig = try fs.signature(p.a, .{ "create", req });
        if (try p.replay(Creation, req.request_id, sig)) |result| {
            if (!try p.db.has("workspace", result.workspace.id)) return error.WorkspaceReleased;
            return .{ .result = result };
        }
        const config = try p.policy();
        if (req.expected_policy) |rev| if (rev != config.revision) return error.AgenticPolicyChanged;
        const old = try p.binding(req.thread_id);
        if (req.expected) |b| if (!old.matches(b)) return error.StaleWorkspaceBinding;
        const pinned = if (req.checkpoint_id.len == 0) null else (try p.db.get(maintenance.Checkpoint, "checkpoint", req.checkpoint_id) orelse return error.CheckpointNotFound);
        const parent_id = if (pinned) |s| s.workspace_id else req.source_id orelse old.workspace_id;
        if (pinned != null and req.source_id != null and !eq(req.source_id.?, parent_id)) return error.InvalidWorkspaceSource;
        const parent = if (parent_id.len == 0) null else try p.get(parent_id);
        // For a native snapshot fork the host already observed this generation.
        // Only local metadata changes until the mandatory guard at commit.
        // Recheck before any source import or legacy Git operation as well.
        const revision = if (parent != null and parent.?.format == .native_v2 and req.expected_control != null)
            req.expected_control.?
        else blk: {
            const control = try feature.read(p.a, p.data_dir);
            if (!control.enabled) return error.AgenticDisabled;
            if (req.expected_control) |expected| if (expected != control.revision) return error.AgenticPolicyChanged;
            break :blk control.revision;
        };
        if (parent) |w| {
            if (pinned) |s| if (!eq(w.base_id, s.base_id)) return error.InvalidWorkspaceSource;
            if (pinned == null and w.state != .snapshot and w.state != .suspended and !req.saved) return error.WorkspaceNeedsCheckpoint;
        }
        if (parent != null and (req.include_local_changes or req.new_files.len != 0)) return error.InvalidWorkspaceSource;
        if (req.import_files.len > 0 and (parent != null or req.include_local_changes or req.new_files.len > 0)) return error.InvalidWorkspaceSource;
        const scope = if (parent != null) null else if (req.import_files.len > 0) req.import_files else try native.remembered(p);
        if (scope != null and (req.include_local_changes or req.new_files.len != 0)) return error.InvalidWorkspaceSource;
        const base = if (parent) |w| blk: {
            const base = try p.baseOf(w);
            if (base.protection == .borrow) base.check(p.db) catch return error.AgenticBaseUnavailable;
            try p.db.begin();
            break :blk base;
        } else if (scope != null or config.protection == .native) try native.beginImport(p, config, scope) else blk: {
            const prepared = try p.ensureBase(config);
            try p.db.begin();
            break :blk prepared;
        };
        errdefer p.db.rollback();
        try p.db.requireV2();
        var root = if (pinned) |s| s.root else if (parent) |w| w.root else base.root;
        var index_root = if (pinned) |s| s.index_root else if (parent) |w| w.index_root else base.root;
        if (req.include_local_changes) {
            const captured = try files.capture(p.db, base, p.source, .{ .checkout = base.source, .new_files = req.new_files });
            if (!eq(captured.identity.commit, base.source.commit)) return error.TargetCheckoutChanged;
            root = captured.root;
            index_root = captured.index_root;
        } else if (req.new_files.len != 0) {
            root = try files.addSelected(p.db, base, p.source, req.new_files);
        }
        try tree.checkInheritance(p.db, base.root);
        if (!eq(root, base.root)) try tree.checkInheritance(p.db, root);
        if (!eq(index_root, base.root) and !eq(index_root, root)) try tree.checkInheritance(p.db, index_root);
        const count = try p.db.get(u64, "meta", "created") orelse @as(u64, @intCast(try p.db.scalar("SELECT count(*) FROM records WHERE kind='workspace'")));
        try p.db.put("meta", "created", count + 1);
        const name = if (req.name.len != 0) req.name else try fmt(p.a, "Workspace {d}", .{count + 1});
        if (name.len > 255 or std.mem.indexOfAny(u8, name, "\x00\r\n") != null) return error.InvalidWorkspaceName;
        const w: Workspace = .{
            .id = try fs.newId(p.a),
            .name = name,
            .parent_id = parent_id,
            .local_files = req.new_files,
            .base_id = base.id,
            .root = root,
            .fork_root = root,
            .format = if (base.protection == .native) .native_v2 else .git_v1,
            .initial_root = root,
            .main_root = if (parent) |w| w.main_root else root,
            .index_root = index_root,
            .created_ms = nowMs(),
        };
        if ((try p.policy()).revision != config.revision) return error.AgenticPolicyChanged;
        try p.db.put("workspace", w.id, w);
        const result: Creation = .{ .workspace = w, .binding = if (req.enter) try p.bind(old, w.id) else old, .entered = req.enter };
        try p.record(req.request_id, sig, result);
        return .{ .result = result, .control_revision = revision };
    }

    pub fn edit(p: Project, expected: Binding, revision: u64, request_id: Str, changes: []const tree.Change) !Workspace {
        const sig = try fs.signature(p.a, .{ "edit", expected, revision, changes });
        if (try p.replay(Workspace, request_id, sig)) |w| return w;
        try p.checkBinding(expected);
        var w = try p.get(expected.workspace_id);
        if (w.revision != revision) return error.StaleWorkspaceRevision;
        if (w.state != .snapshot and w.state != .suspended) return error.WorkspaceBusy;
        const base = try p.baseOf(w);
        try p.db.begin();
        errdefer p.db.rollback();
        const next = try tree.edit(p.db, base, w.root, changes);
        w.moves = try selection.track(p.db, w, changes);
        try recovery.advanceSeal(p, w, next);
        w.root = next;
        w.revision += 1;
        try p.db.put("workspace", w.id, w);
        try p.record(request_id, sig, w);
        try p.db.commit();
        return w;
    }
};

test {
    _ = @import("tests.zig");
    _ = @import("text_merge.zig");
    _ = recovery;
}

/// A live directory is authoritative. Use the same undo journal as merge,
/// instead of updating a snapshot that the running shell cannot see.
pub fn editCurrent(p: Project, expected: Binding, revision: u64, request_id: Str, changes: []const tree.Change) !Workspace {
    const sig = try fs.signature(p.a, .{ "edit", expected, revision, changes });
    if (try p.replay(Workspace, request_id, sig)) |w| return w;
    try p.checkBinding(expected);
    var w = try p.get(expected.workspace_id);
    if (!w.onDisk()) return p.edit(expected, revision, request_id, changes);
    try journal.checkAvailable(p.db, w.id);
    w = try checkout.checkpoint(p, expected, &.{});
    if (w.revision != revision) return error.StaleWorkspaceRevision;
    const base = try p.baseOf(w);
    const path = try checkout.checkedPath(p, w);
    var state: files.State = undefined;
    var after: Str = undefined;
    {
        try p.db.begin();
        errdefer p.db.rollback();
        state = try files.capture(p.db, base, path, .{ .previous = w.root, .index_root = w.index_root });
        if (!eq(w.root, state.root) or !eq(w.index_root, state.index_root)) return error.ConcurrentWorkspaceChange;
        after = try tree.edit(p.db, base, w.root, changes);
        try p.db.commit();
    }
    const patches = try journal.diff(p.db, w.root, after);
    var log = try journal.begin(p.db, request_id, w.id, w.id, base, state, patches);
    try log.write(p.db, patches.len);
    try p.db.begin();
    errdefer p.db.rollback();
    try log.finish(p.db);
    w.moves = try selection.track(p.db, w, changes);
    w.root = after;
    w.revision += 1;
    try p.db.put("workspace", w.id, w);
    try p.record(request_id, sig, w);
    try p.db.commit();
    return w;
}
