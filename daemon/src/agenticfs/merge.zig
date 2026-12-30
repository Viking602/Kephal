//! Merge exactly the fork snapshot, the selected source and the current target.
//! Local projections stay provisional until verification freezes all inputs.
const std = @import("std");
const afs = @import("mod.zig");
const git = afs.git;
const fs = afs.fs;
const tree = afs.tree;
const files = afs.files;
const checkout = afs.checkout;
const journal = @import("journal.zig");
const Project = afs.Project;
const Binding = afs.Binding;
const Workspace = afs.Workspace;
const Str = []const u8;
const eq = fs.eq;
const integrate = @import("integrate.zig");
const local = @import("target.zig");
pub const Target = enum { origin, main };

pub const Outcome = enum { not_run, running, passed, failed, stale };

pub const Validation = struct {
    state: Outcome = .not_run,
    input: Str = "",
    command_hash: Str = "",
    exit_code: ?u8 = null,
    timestamp_ms: i64 = 0,
};

pub const View = struct {
    id: Str,
    revision: u64,
    epoch: u64,
    root: Str,
    index: Str,
    disk: ?files.State = null,
};

pub const Candidate = struct {
    id: Str,
    base_id: Str,
    common_root: Str,
    destination: Target = .origin,
    include_parent: bool = false,
    progress_revision: u64 = 0,
    partial: bool = false,
    source: View,
    target: View,
    merged_root: Str,
    selected_root: Str = "",
    paths: ?[]const Str = null,
    resolved_from: Str = "",
    changes: []const Str,
    patch_digest: Str = "",
    conflicts: []const Str,
    clean: bool,
    require_validation: bool,
    source_validation: Validation = .{},
    candidate_validation: Validation = .{},
    validation_argv: []const Str = &.{},
    validation_context: Str = "",
    verification_id: Str = "",
    // Derived from all validation attempts on these exact inputs. The most
    // recent command can succeed while a different check is still failing.
    validation_blocked: bool = false,
    applied: bool = false,

    pub fn sourceRoot(c: Candidate) Str {
        return if (c.selected_root.len > 0) c.selected_root else c.source.root;
    }

    pub fn scopeKey(c: Candidate, a: std.mem.Allocator) !Str {
        return fs.signature(a, .{ c.base_id, c.source.id, c.target.id, c.sourceRoot(), c.common_root });
    }

    pub fn historyKey(c: Candidate, a: std.mem.Allocator) !Str {
        return fs.signature(a, .{ c.base_id, c.source.id, c.target.id, c.source.root, c.common_root });
    }

    pub fn blocked(c: Candidate, p: Project) !bool {
        // A projected preview cannot establish that an earlier failure no
        // longer applies, even when the selection has been narrowed.
        if (try p.db.has("failed_scope", try c.scopeKey(p.a))) return true;
        if (c.partial or c.candidate_validation.state == .not_run)
            if (try p.db.has("validation_history", try c.historyKey(p.a))) return true;
        return !c.partial and try p.db.has("failed_validation", try c.inputsKey(p.a));
    }

    pub fn inputsKey(c: Candidate, a: std.mem.Allocator) !Str {
        return fs.signature(a, .{ c.base_id, c.common_root, c.source.id, c.sourceRoot(), c.target.id, c.target.root, c.merged_root });
    }

    pub fn ready(c: Candidate) !void {
        if (c.applied) return error.CandidateAlreadyApplied;
        if (!c.clean or c.conflicts.len > 0) return error.MergeConflict;
        if (c.source_validation.state == .stale or c.candidate_validation.state == .stale) return error.ValidationStale;
        if (c.source_validation.state == .running or c.candidate_validation.state == .running) return error.VerificationInProgress;
        if (c.validation_blocked) return error.ValidationFailed;
        for ([_]Validation{ c.source_validation, c.candidate_validation }) |v| switch (v.state) {
            .failed => return error.ValidationFailed,
            .stale, .running => unreachable,
            .not_run => if (c.require_validation) return error.ValidationRequired,
            .passed => {},
        };
        if (c.require_validation and (c.partial or c.validation_argv.len == 0 or !eq(c.source_validation.input, c.sourceRoot()) or
            !eq(c.candidate_validation.input, c.merged_root) or !eq(c.source_validation.command_hash, c.candidate_validation.command_hash)))
            return error.ValidationStale;
    }
};

pub const Preview = struct {
    target: Target = .origin,
    include_parent: bool = false,
    request_id: Str,
    require_validation: bool = true,
    new_files: []const Str = &.{},
    paths: ?[]const Str = null,
    candidate_id: Str = "",
    resolutions: []const afs.selection.Resolution = &.{},
};

pub fn get(p: Project, id: Str) !Candidate {
    var c = try p.db.get(Candidate, "candidate", id) orelse return error.CandidateNotFound;
    c.validation_blocked = try c.blocked(p);
    return c;
}

fn view(p: Project, base: git.Base, id: Str, local_files: []const Str) !View {
    if (id.len == 0) {
        const state = try files.capture(p.db, base, p.source, .{ .checkout = base.source, .known = local_files });
        return .{ .id = "", .root = state.root, .index = state.index_root, .disk = state, .revision = 0, .epoch = 0 };
    }
    const w = try p.get(id);
    if (!eq(base.id, w.base_id)) return error.UnrelatedWorkspace;
    var v = View{ .id = id, .root = w.root, .index = w.index_root, .revision = w.revision, .epoch = w.lease_epoch };
    if (w.onDisk()) {
        const path = try checkout.checkedPath(p, w);
        const state = try files.capture(p.db, base, path, .{ .previous = w.root, .index_root = w.index_root });
        if (state.identity.git_inode != w.git_inode or state.identity.common_inode != w.git_inode) return error.WorkspaceIdentityChanged;
        v.disk = state;
        v.root = state.root;
        v.index = state.index_root;
    } else if (w.state != .snapshot and w.state != .suspended) return error.WorkspaceBusy;
    return v;
}

const Destination = struct {
    id: Str,
    common: Str,
    direct: bool,
};

fn destination(w: Workspace, target: Target, include_parent: bool) !Destination {
    const direct = target == .main and w.parent_id.len > 0;
    if (include_parent and !direct) return error.InvalidMergeScope;
    if (!direct) return .{ .id = w.parent_id, .common = w.fork_root, .direct = false };
    if (w.main_root.len == 0 or w.initial_root.len == 0) return error.UnrelatedWorkspace;
    const progress = if (include_parent) w.family_progress else w.main_progress;
    return .{ .id = "", .common = if (progress.len != 0) progress else if (include_parent) w.main_root else w.initial_root, .direct = true };
}

fn localFiles(p: Project, source: Workspace) ![]const Str {
    if (source.parent_id.len == 0) return source.local_files;
    var names: std.ArrayList(Str) = .empty;
    var w = source;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        if ((try seen.getOrPut(p.a, w.id)).found_existing) return error.UnrelatedWorkspace;
        try names.appendSlice(p.a, w.local_files);
        if (w.parent_id.len == 0) return names.items;
        w = try p.get(w.parent_id);
        if (!eq(source.base_id, w.base_id)) return error.UnrelatedWorkspace;
    }
}

fn targetView(p: Project, base: git.Base, w: Workspace, id: Str, delta: []const journal.Patch, partial: bool) !View {
    if (id.len > 0) return view(p, base, id, &.{});
    const names = try localFiles(p, w);
    if (partial) return local.project(p, base, delta, names);
    return view(p, base, "", names);
}

fn checkParent(p: Project, w: Workspace, delta: []const journal.Patch, target: View) !void {
    var reader = tree.Reader{ .db = p.db };
    for (delta) |patch| {
        const initial = try reader.get(w.initial_root, patch.path);
        if (!tree.Entry.matches(initial, patch.before)) continue;
        if (tree.Entry.matches(initial, try reader.get(w.main_root, patch.path))) continue;
        const actual = try reader.get(target.root, patch.path);
        if (!tree.Entry.matches(initial, actual) and !tree.Entry.matches(patch.after, actual)) return error.ParentChangesRequired;
    }
}

pub fn preview(p: Project, expected: Binding, req: Preview) !Candidate {
    const sig = try fs.signature(p.a, .{ "preview", expected, req });
    if (try p.replay(Str, req.request_id, sig)) |id| return get(p, id);
    if (req.candidate_id.len != 0 or req.resolutions.len != 0) {
        if (req.target != .origin or req.include_parent or req.candidate_id.len == 0 or req.paths != null or req.new_files.len != 0 or !req.require_validation) return error.InvalidConflictResolution;
        const previous = try get(p, req.candidate_id);
        const base = try recheck(p, expected, previous);
        try p.db.begin();
        errdefer p.db.rollback();
        const resolved = try afs.selection.resolve(p.db, base, previous, req.resolutions);
        return publish(p, req, sig, .{
            .base_id = previous.base_id,
            .common_root = previous.common_root,
            .destination = previous.destination,
            .include_parent = previous.include_parent,
            .progress_revision = previous.progress_revision,
            .partial = previous.partial,
            .source = previous.source,
            .target = previous.target,
            .selected_root = previous.selected_root,
            .paths = previous.paths,
            .merged = .{ .root = resolved, .conflicts = &.{}, .clean = true },
        });
    }
    const w = try checkout.checkpoint(p, expected, req.new_files);
    const base = try p.baseOf(w);
    try journal.checkAvailable(p.db, w.id);
    const dest = try destination(w, req.target, req.include_parent);
    try journal.checkAvailable(p.db, dest.id);
    try p.db.begin();
    errdefer p.db.rollback();
    try tree.checkInheritance(p.db, w.root);
    try tree.checkInheritance(p.db, dest.common);
    const source = try view(p, base, w.id, &.{});
    if (!eq(source.root, w.root) or !eq(source.index, w.index_root)) return error.ConcurrentWorkspaceChange;
    const chosen = try afs.selection.project(p.db, dest.common, source.root, req.paths);
    const delta = try journal.diff(p.db, dest.common, chosen);
    const moves = try integrate.movesFor(p.db, w, dest.common, delta);
    const partial = dest.id.len == 0 and base.protection == .native;
    const target = try targetView(p, base, w, dest.id, delta, partial);
    if (dest.direct and !req.include_parent) try checkParent(p, w, delta, target);
    const merged = try integrate.combine(p, base, delta, target.root, moves, req.paths != null);
    return publish(p, req, sig, .{
        .base_id = base.id,
        .common_root = dest.common,
        .destination = req.target,
        .include_parent = req.include_parent,
        .progress_revision = w.progress_revision,
        .partial = partial,
        .source = source,
        .target = target,
        .selected_root = if (req.paths == null) "" else chosen,
        .paths = req.paths,
        .merged = merged,
    });
}

const Plan = struct {
    base_id: Str,
    common_root: Str,
    destination: Target = .origin,
    include_parent: bool = false,
    progress_revision: u64 = 0,
    partial: bool = false,
    source: View,
    target: View,
    selected_root: Str,
    paths: ?[]const Str,
    merged: integrate.Result,
};

/// Called in the transaction that built this exact candidate.
fn publish(p: Project, req: Preview, sig: Str, plan: Plan) !Candidate {
    const target = plan.target;
    const merged = plan.merged;
    const patches = try journal.diff(p.db, target.root, merged.root);
    try afs.selection.check(p.db, plan.paths, patches, merged.conflicts);
    if (merged.clean) {
        if (target.disk) |disk| {
            try journal.preflight(p.db, disk.identity.path, patches);
        } else if (try p.db.get(afs.recovery.Seal, "seal", target.id)) |seal| {
            try afs.private_files.checkTree(p, seal.private_files, merged.root);
        }
    }
    const paths = try p.a.alloc(Str, patches.len);
    for (paths, patches) |*path, patch| path.* = patch.path;
    var candidate: Candidate = .{
        .id = try fs.newId(p.a),
        .base_id = plan.base_id,
        .common_root = plan.common_root,
        .destination = plan.destination,
        .include_parent = plan.include_parent,
        .progress_revision = plan.progress_revision,
        .partial = plan.partial,
        .source = plan.source,
        .selected_root = plan.selected_root,
        .paths = plan.paths,
        .resolved_from = req.candidate_id,
        .target = target,
        .merged_root = merged.root,
        .changes = paths,
        .patch_digest = try fs.signature(p.a, patches),
        .conflicts = merged.conflicts,
        .clean = merged.clean,
        .require_validation = req.require_validation,
    };
    try p.db.requireV2();
    candidate.validation_blocked = try candidate.blocked(p);
    try p.db.put("candidate", candidate.id, candidate);
    try p.db.put("latest_candidate", plan.source.id, candidate.id);
    try p.record(req.request_id, sig, candidate.id);
    try p.db.commit();
    return candidate;
}

pub fn recheck(p: Project, expected: Binding, c: Candidate) !git.Base {
    try p.checkBinding(expected);
    if (!eq(c.source.id, expected.workspace_id)) return error.StaleWorkspaceBinding;
    const w = try p.get(c.source.id);
    const dest = try destination(w, c.destination, c.include_parent);
    if (!eq(c.common_root, dest.common) or !eq(c.target.id, dest.id) or !eq(c.base_id, w.base_id) or
        w.progress_revision != c.progress_revision) return error.StaleCandidate;
    const base = try p.baseOf(w);
    try journal.checkAvailable(p.db, w.id);
    try journal.checkAvailable(p.db, c.target.id);
    try p.db.begin();
    defer p.db.rollback();
    for ([_]Str{ c.source.root, c.common_root, c.target.root, c.merged_root }) |root|
        try tree.checkInheritance(p.db, root);
    const current = try view(p, base, c.source.id, &.{});
    const delta = try journal.diff(p.db, c.common_root, c.sourceRoot());
    const target = try targetView(p, base, w, c.target.id, delta, c.partial);
    if (!eq(try fs.signature(p.a, current), try fs.signature(p.a, c.source)) or
        !eq(try fs.signature(p.a, target), try fs.signature(p.a, c.target))) return error.StaleCandidate;
    if (c.clean) {
        const patches = try journal.diff(p.db, target.root, c.merged_root);
        try afs.selection.check(p.db, c.paths, patches, c.conflicts);
        if (target.disk) |disk| try journal.preflight(p.db, disk.identity.path, patches);
        if (!eq(c.patch_digest, try fs.signature(p.a, patches))) return error.StaleCandidate;
    }
    return base;
}

/// Replace a provisional projection with a complete candidate only after
/// proving every reviewed input and the exact write set stayed identical.
pub fn freeze(p: Project, base: git.Base, c: *Candidate) !void {
    if (!c.partial) return;
    const source = try p.get(c.source.id);
    try p.db.begin();
    errdefer p.db.rollback();
    const target = try view(p, base, "", try localFiles(p, source));
    const before = c.target.disk.?;
    const now = target.disk.?;
    if (!before.identity.sameCheckout(now.identity) or !eq(before.identity.commit, now.identity.commit) or
        !eq(before.index_digest, now.index_digest)) return error.StaleCandidate;
    var reader = tree.Reader{ .db = p.db };
    for (try journal.diff(p.db, c.common_root, c.sourceRoot())) |change| {
        if (!tree.Entry.matches(try reader.get(target.root, change.path), try reader.get(c.target.root, change.path)))
            return error.StaleCandidate;
    }
    const patches = try journal.diff(p.db, c.target.root, c.merged_root);
    const ops = try p.a.alloc(tree.Replacement, patches.len);
    for (patches, ops) |patch, *op| op.* = .{ .path = patch.path, .value = patch.after };
    c.target = target;
    c.merged_root = try tree.overlay(p.db, target.root, ops);
    const full = try journal.diff(p.db, target.root, c.merged_root);
    try journal.preflight(p.db, now.identity.path, full);
    if (!eq(c.patch_digest, try fs.signature(p.a, full))) return error.StaleCandidate;
    c.partial = false;
    c.validation_blocked = try c.blocked(p);
    try p.db.commit();
}

pub const Applied = struct {
    candidate_id: Str,
    target_id: Str,
    changed: usize,
    verified: bool = false,
};

pub fn apply(p: Project, expected: Binding, candidate_id: Str, request_id: Str) !Applied {
    const sig = try fs.signature(p.a, .{ "apply", expected, candidate_id });
    if (try p.replay(Applied, request_id, sig)) |result| return result;
    var c = try get(p, candidate_id);
    try c.ready();
    if (c.source_validation.state == .passed or c.candidate_validation.state == .passed)
        try afs.verify.checkContext(p.a, c);
    const tool = if (c.target.disk != null and c.target.disk.?.identity.git_dir.len > 0) git.selectTool(p.a) else null;
    defer if (tool) |batch| batch.restore();
    const writer = if (c.target.id.len == 0 and c.target.disk != null)
        try @import("writer.zig").acquire(p.db, c.target.disk.?.identity.path)
    else
        null;
    defer if (writer) |guard| guard.close();
    const base = try recheck(p, expected, c);
    var log: ?journal.Log = null;
    var source = try p.get(c.source.id);
    if (c.target.disk) |disk| {
        const patches = try journal.diff(p.db, c.target.root, c.merged_root);
        if (c.target.id.len == 0) source.local_files = try publishedPaths(p, source.local_files, patches);
        log = try journal.beginChecked(p.db, request_id, c.source.id, c.target.id, base, disk, patches, c.patch_digest);
        try log.?.write(p.db, patches.len);
    }
    try p.db.begin();
    errdefer p.db.rollback();
    if (log) |*l| {
        try l.finish(p.db);
        // Verify all inputs again. A change to an untouched file during the
        // journal must not be recorded as the validated result.
        const disk = c.target.disk.?;
        const actual = if (c.partial)
            (try local.project(p, base, try journal.diff(p.db, c.common_root, c.sourceRoot()), try localFiles(p, source))).disk.?
        else
            try files.capture(p.db, base, disk.identity.path, .{
                .checkout = if (c.target.id.len == 0) base.source else null,
                .known = if (c.target.id.len == 0) try localFiles(p, source) else &.{},
                .index_root = c.target.index,
                .previous = if (c.target.id.len == 0) "" else c.merged_root,
            });
        if (!disk.identity.sameCheckout(actual.identity) or !eq(disk.identity.commit, actual.identity.commit) or
            !eq(disk.index_digest, actual.index_digest) or (try journal.diff(p.db, actual.root, c.merged_root)).len != 0)
            return error.ConcurrentWorkspaceChange;
    }
    if (c.target.id.len > 0) {
        var target = try p.get(c.target.id);
        if (target.revision != c.target.revision) return error.StaleCandidate;
        try afs.recovery.advanceSeal(p, target, c.merged_root);
        target.root = c.merged_root;
        target.index_root = c.target.index;
        target.revision += 1;
        try p.db.put("workspace", target.id, target);
    }
    // Further synchronization uses the last accepted source as common base,
    // so inherited or already accepted edits are not re-applied.
    if (source.parent_id.len > 0 and c.target.id.len == 0) {
        if (c.include_parent) source.family_progress = c.sourceRoot() else source.main_progress = c.sourceRoot();
    } else source.fork_root = c.sourceRoot();
    source.progress_revision += 1;
    try p.db.put("workspace", source.id, source);
    c.applied = true;
    try p.db.put("candidate", c.id, c);
    const result = Applied{
        .candidate_id = c.id,
        .target_id = c.target.id,
        .changed = c.changes.len,
        .verified = !c.partial and c.source_validation.state == .passed and c.candidate_validation.state == .passed,
    };
    try p.record(request_id, sig, result);
    try p.db.commit();
    if (writer) |guard| guard.finished();
    return result;
}

/// Additions remain untracked in the local Git index. Keep the precise set
/// of paths the user approved, so a later merge can edit them without
/// treating unrelated untracked files as project inputs.
fn publishedPaths(p: Project, previous: []const Str, patches: []const journal.Patch) ![]const Str {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (previous) |path| try names.put(p.a, path, {});
    for (patches) |patch| {
        if (patch.after == null) {
            _ = names.remove(patch.path);
        } else if (patch.before == null) try names.put(p.a, patch.path, {});
    }
    const paths = try p.a.alloc(Str, names.count());
    var iter = names.keyIterator();
    for (paths) |*path| path.* = (iter.next() orelse return error.InvalidState).*;
    return paths;
}
