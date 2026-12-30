//! Acceptance proves that a reviewed worker still merges into its intended
//! target and passes the approved check there. Publishing the candidate remains
//! a separate, explicit operation. A review diff is never used to rebuild files.
const std = @import("std");
const host = @import("../agentic.zig");
const afs = @import("../../agenticfs/mod.zig");
const Daemon = @import("../actor.zig").Daemon;
const A = std.mem.Allocator;
const Str = []const u8;
const eq = afs.fs.eq;
const getStr = @import("shared").fields.string;

pub const Plan = struct {
    worker: Str,
    token: Str,
    target: Str,
    target_token: Str,
    check: Str,
    review_id: Str,
    snapshot_id: Str,

    pub fn init(a: A, task: std.json.ObjectMap, worker: std.json.ObjectMap) !?Plan {
        if (!eq(getStr(worker, "WorkspaceMode"), "agenticfs")) return null;
        return .{
            .worker = try a.dupe(u8, getStr(task, "WorkerThreadID")),
            .token = try a.dupe(u8, getStr(worker, "WorkspaceToken")),
            .target = try a.dupe(u8, getStr(task, "TargetThreadID")),
            .target_token = try a.dupe(u8, getStr(task, "TargetWorkspaceToken")),
            .check = try a.dupe(u8, getStr(task, "Check")),
            .review_id = try a.dupe(u8, getStr(task, "ReviewID")),
            .snapshot_id = try a.dupe(u8, getStr(task, "SnapshotID")),
        };
    }

    pub fn recheckLocked(self: Plan, d: *Daemon, task: std.json.ObjectMap) !void {
        if (!eq(self.worker, getStr(task, "WorkerThreadID")) or !eq(self.target, getStr(task, "TargetThreadID")) or
            !eq(self.review_id, getStr(task, "ReviewID")) or !eq(self.snapshot_id, getStr(task, "SnapshotID")) or
            !eq(self.check, getStr(task, "Check")) or !d.pty.bindings.current(self.worker, self.token) or
            !d.pty.bindings.current(self.target, self.target_token) or d.thread_leases.contains(self.worker) or
            d.thread_leases.contains(self.target)) return error.StaleCandidate;
    }
};

pub const Result = struct {
    guard: afs.Project,
    candidate: afs.merge.Candidate,

    pub fn record(self: Result, a: A, task: *std.json.ObjectMap) !void {
        const c = self.candidate;
        try task.put(a, "CandidateID", .{ .string = c.id });
        try task.put(a, "CandidateRoot", .{ .string = c.merged_root });
        try task.put(a, "TargetRoot", .{ .string = c.target.root });
        try task.put(a, "SourceValidation", .{ .string = @tagName(c.source_validation.state) });
        try task.put(a, "MergeClean", .{ .bool = c.clean });
        try task.put(a, "CandidateValidation", .{ .string = @tagName(c.candidate_validation.state) });
    }
};

pub fn validate(a: A, d: *Daemon, plan: Plan, evidence: std.json.ObjectMap, files: anytype) !Result {
    if (plan.check.len == 0 or !eq(plan.check, getStr(evidence, "Command")) or
        !eq(plan.token, getStr(evidence, "WorkspaceToken"))) return error.InvalidEvidence;
    const ctx = try host.Context.load(a, d, plan.worker);
    const target = try host.Context.load(a, d, plan.target);
    try ctx.requireWriter();
    if (!eq(ctx.project, target.project) or !eq(target.token, plan.target_token)) return error.StaleCandidate;
    const p = try ctx.open(a, d);
    var open = true;
    errdefer if (open) p.close();
    const b = try ctx.expected(p, plan.token);
    const w = try p.get(b.workspace_id);
    const target_binding = try target.expected(p, plan.target_token);
    if (!eq(target_binding.workspace_id, w.parent_id) or (w.parent_id.len == 0 and !eq(target.path, ctx.source))) return error.StaleCandidate;
    try host.ensureIdle(d, p, w.id, ctx.path, "", true);
    try host.ensureIdle(d, p, w.parent_id, target.path, "", true);
    // A visible but untracked file is not automatically authorized source.
    // It can be staged or explicitly selected at a workspace checkpoint.
    for (files) |file| {
        if (eq(file.status, "?") and try afs.tree.lookup(p.db, w.root, file.path) == null) return error.UnclassifiedTaskFile;
    }
    const preview = try afs.merge.preview(p, b, .{ .request_id = try afs.fs.newId(a) });
    _ = try host.install(d, p, b);
    if (!preview.clean) return .{ .guard = p, .candidate = preview };
    const argv = try @import("../../dag/engine.zig").shellArgv(a, plan.check);
    const job = try afs.verify.prepare(p, b, preview.id, argv, try afs.fs.newId(a));
    defer job.cleanup();
    p.close();
    open = false;
    const report = afs.verify.run(a, job, @import("agenticfs.zig").Wrapper{ .d = d, .scope = ctx });
    const final = try ctx.open(a, d);
    errdefer final.close();
    const verified = try afs.verify.finish(final, job, report);
    _ = try target.expected(final, plan.target_token);
    try host.ensureIdle(d, final, w.id, ctx.path, "", true);
    try host.ensureIdle(d, final, w.parent_id, target.path, "", true);
    return .{ .guard = final, .candidate = verified };
}
