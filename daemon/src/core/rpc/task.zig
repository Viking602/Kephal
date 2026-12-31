//! task.* and review.* RPC methods for handoff tasks: acceptance, a user
//! revision request and the review read. Port of Go internal/app/tasks.go
//! (acceptTask), internal/store/tasks.go (AcceptTask) and the review.get case
//! of internal/app/rpc.go.
//!
//! Task acceptance compares the current worker worktree with the snapshot in
//! the verification evidence. Go compares a hash of its own JSON encoding; this
//! port compares the snapshot fields (head, patch, file digests) instead, so it
//! also accepts evidence that the Go daemon wrote.
const std = @import("std");
const shared = @import("shared");
const rpc = @import("registry.zig");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Store = @import("../../store/db.zig").Store;
const workspace = @import("../../workspace/workspace.zig");
const task_life = @import("../task_life.zig");
const c_libs = @import("../../c_libs.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const methods = [_]rpc.Method{
    // Blocking: the snapshot capture runs git, so it runs without actor_mu.
    .{ .method = "task.accept", .handle = taskAccept, .blocking = true },
    .{ .method = "task.delegate", .handle = taskDelegate },
    .{ .method = "review.get", .handle = reviewGet },
};

/// Largest artifact body (Go maxArtifactSize).
const max_artifact_bytes: usize = 16 << 20;
/// Git output limit of a snapshot patch (Go gitOutputLimit).
const git_output_limit: usize = 6 << 20;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const getStr = @import("shared").fields.string;

fn getInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

/// Reads one JSON row ("SELECT data ... WHERE id=?"). The caller frees the
/// result with deinit. Returns null when no row matches.
fn loadRow(a: Allocator, st: *Store, sql: []const u8, id: []const u8) !?std.json.Parsed(std.json.Value) {
    const rows = try st.queryRawJsonArray(sql, &.{id});
    defer st.allocator.free(rows);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, rows, .{});
    if (parsed.value != .array or parsed.value.array.items.len == 0 or parsed.value.array.items[0] != .object) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

fn rowObject(p: std.json.Parsed(std.json.Value)) *std.json.ObjectMap {
    return &p.value.array.items[0].object;
}

/// True when the thread runs a turn now: a live writer lease or an active run.
fn threadBusyLocked(d: *Daemon, thread_id: []const u8) bool {
    if (d.thread_leases.contains(thread_id)) return true;
    if (d.store.getActiveRunJsonForThreadAlloc(thread_id) catch null) |raw| {
        d.store.allocator.free(raw);
        return true;
    }
    return false;
}

/// Writes the task, records a TaskStateChanged event and tells the GUI.
/// Caller holds actor_mu.
pub fn saveTaskLocked(d: *Daemon, a: Allocator, task: std.json.Value, run_id: []const u8) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(a, task, .{});
    errdefer a.free(json);
    const id = getStr(task.object, "ID");
    const worker = getStr(task.object, "WorkerThreadID");
    const seq = try d.store.emitEvent("TaskStateChanged", "host", worker, run_id, 0, null);
    try d.store.updateTaskJson(id, json);
    d.event_cv.broadcast(io());
    d.broadcastDelta(seq, .{ .tasks = true }, worker, .event_meta, worker);
    return json;
}

// -- task.accept ---------------------------------------------------------------

/// What phase 1 of task.accept read under actor_mu.
const agentic_task = @import("agenticfs_task.zig");
const afs = @import("../../agenticfs/mod.zig");
const AcceptPlan = struct {
    workspace: ?agentic_task.Plan,
    evidence_id: []u8,
    worktree: []u8,
    base_commit: []u8,
    artifact: []u8,

    fn deinit(self: *AcceptPlan, a: Allocator) void {
        a.free(self.evidence_id);
        a.free(self.worktree);
        a.free(self.base_commit);
        a.free(self.artifact);
    }
};

/// Params: ID (task). Accepts a ready task when its accepted review and its
/// verification evidence still match the worker worktree. A changed worktree
/// blocks the task as stale. Result: the task.
fn taskAccept(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const d = ctx.daemon;
    const P = struct { ID: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const id = std.mem.trim(u8, p.value.ID, " \t\r\n");
    if (id.len == 0) return error.InvalidParams;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var plan = blk: {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        break :blk try prepareAcceptLocked(d, a, arena.allocator(), id);
    };
    defer plan.deinit(a);

    // Phase 2 without actor_mu: read the evidence and capture the worktree.
    const art = try std.json.parseFromSlice(std.json.Value, a, plan.artifact, .{});
    defer art.deinit();
    if (art.value != .object or !std.mem.eql(u8, getStr(art.value.object, "Kind"), "verification")) return error.InvalidEvidence;
    const body = loadArtifactBodyAlloc(a, d.data_dir, art.value.object) catch return error.InvalidEvidence;
    defer a.free(body);
    const ev = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return error.InvalidEvidence;
    defer ev.deinit();
    if (ev.value != .object or !getBool(ev.value.object, "Passed") or getStr(ev.value.object, "FinalDigest").len == 0) return error.InvalidEvidence;
    const ev_snap = ev.value.object.get("Snapshot") orelse return error.InvalidEvidence;
    if (ev_snap != .object) return error.InvalidEvidence;

    const current = if (plan.workspace) |managed|
        try captureForThread(arena.allocator(), d, managed.worker, managed.token, plan.worktree, plan.base_commit, null)
    else
        try captureSnapshot(arena.allocator(), plan.worktree, plan.base_commit);
    var stale = !sameSnapshot(current, plan.base_commit, ev_snap.object);
    const validated = if (!stale and plan.workspace != null)
        try agentic_task.validate(arena.allocator(), d, plan.workspace.?, ev.value.object, current.files)
    else
        null;
    defer if (validated) |result| result.guard.close();
    if (validated != null) {
        const managed = plan.workspace.?;
        const after = try captureForThread(arena.allocator(), d, managed.worker, managed.token, plan.worktree, plan.base_commit, validated.?.guard);
        stale = !sameSnapshot(after, plan.base_commit, ev_snap.object);
    }

    // Phase 3 under actor_mu: the task must still be ready with this evidence.
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    const row = (try loadRow(a, &d.store, "SELECT data FROM tasks WHERE id=?", id)) orelse return error.NotFound;
    defer row.deinit();
    const task = rowObject(row);
    if (!std.mem.eql(u8, getStr(task.*, "State"), "ready") or !std.mem.eql(u8, getStr(task.*, "EvidenceID"), plan.evidence_id)) return error.Conflict;
    const t = row.arena.allocator();
    if (plan.workspace) |managed| try managed.recheckLocked(d, task.*);
    if (validated) |result| {
        try result.record(t, task);
        result.candidate.ready() catch |err| {
            try task.put(t, "State", .{ .string = "blocked" });
            try task.put(t, "Detail", .{ .string = @errorName(err) });
            return saveTaskLocked(d, a, row.value.array.items[0], "");
        };
    }
    if (stale) {
        try task.put(t, "State", .{ .string = "blocked" });
        try task.put(t, "Detail", .{ .string = "The verified worktree snapshot changed. Verification is stale." });
    } else {
        try task.put(t, "State", .{ .string = "accepted" });
        try task.put(t, "Detail", .{ .string = "" });
    }
    return saveTaskLocked(d, a, row.value.array.items[0], "");
}

fn prepareAcceptLocked(d: *Daemon, a: Allocator, scratch: Allocator, id: []const u8) !AcceptPlan {
    const st = &d.store;
    const row = (try loadRow(a, st, "SELECT data FROM tasks WHERE id=?", id)) orelse return error.NotFound;
    defer row.deinit();
    const task = rowObject(row).*;
    if (!std.mem.eql(u8, getStr(task, "State"), "ready")) return error.Conflict;

    if (getStr(task, "ReviewerThreadID").len > 0) {
        const rev = (try loadRow(a, st, "SELECT data FROM reviews WHERE id=?", getStr(task, "ReviewID"))) orelse return error.Conflict;
        defer rev.deinit();
        const r = rowObject(rev).*;
        const decision = if (r.get("Verdict")) |v| (if (v == .object) getStr(v.object, "decision") else "") else "";
        if (!std.mem.eql(u8, decision, "accepted") or getInt(r, "Attempt") != getInt(task, "Attempt") or
            !std.mem.eql(u8, getStr(r, "SnapshotID"), getStr(task, "SnapshotID")) or
            !std.mem.eql(u8, getStr(r, "EvidenceID"), getStr(task, "EvidenceID")))
            return error.NoAcceptedReview;
    }

    const worker = getStr(task, "WorkerThreadID");
    const th = (try loadRow(a, st, "SELECT data FROM threads WHERE id=?", worker)) orelse return error.NotFound;
    defer th.deinit();
    if (threadBusyLocked(d, worker)) return error.ThreadRunning;

    const evidence_id = getStr(task, "EvidenceID");
    if (evidence_id.len == 0) return error.InvalidEvidence;
    const art = (try loadRow(a, st, "SELECT data FROM artifacts WHERE id=?", evidence_id)) orelse return error.InvalidEvidence;
    defer art.deinit();
    const art_json = try std.json.Stringify.valueAlloc(a, art.value.array.items[0], .{});
    errdefer a.free(art_json);

    const thread = rowObject(th).*;
    const ev_id = try a.dupe(u8, evidence_id);
    errdefer a.free(ev_id);
    const wt = try a.dupe(u8, getStr(thread, "Worktree"));
    errdefer a.free(wt);
    return .{ .workspace = try agentic_task.Plan.init(scratch, task, thread), .evidence_id = ev_id, .worktree = wt, .base_commit = try a.dupe(u8, getStr(thread, "BaseCommit")), .artifact = art_json };
}

/// Body of an artifact. A Zig artifact row holds the body in "Content". A Go
/// artifact row holds Digest and Size; its body is
/// <data_dir>/artifacts/<digest>.json.zst (or a legacy .json file).
pub fn loadArtifactBodyAlloc(a: Allocator, data_dir: []const u8, art: std.json.ObjectMap) ![]u8 {
    if (art.get("Content")) |c| if (c == .string) return a.dupe(u8, c.string);
    const digest = getStr(art, "Digest");
    const size = getInt(art, "Size");
    if (digest.len != 64 or size <= 0 or size > max_artifact_bytes) return error.InvalidArtifact;
    for (digest) |ch| if (!std.ascii.isHex(ch)) return error.InvalidArtifact;
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.NotFound;

    const zst_name = try std.fmt.allocPrint(a, "{s}.json.zst", .{digest});
    defer a.free(zst_name);
    const zst_path = try std.fs.path.join(a, &.{ data_dir, "artifacts", zst_name });
    defer a.free(zst_path);
    const raw = if (std.Io.Dir.cwd().readFileAlloc(io(), zst_path, a, .limited(max_artifact_bytes + 4096))) |compressed| blk: {
        defer a.free(compressed);
        break :blk try c_libs.zstd.decompressAlloc(a, compressed, max_artifact_bytes);
    } else |err| blk: {
        if (err != error.FileNotFound) return err;
        const json_name = try std.fmt.allocPrint(a, "{s}.json", .{digest});
        defer a.free(json_name);
        const json_path = try std.fs.path.join(a, &.{ data_dir, "artifacts", json_name });
        defer a.free(json_path);
        break :blk try std.Io.Dir.cwd().readFileAlloc(io(), json_path, a, .limited(max_artifact_bytes + 1));
    };
    errdefer a.free(raw);
    const hex = workspace.sha256Hex(raw);
    if (raw.len != @as(usize, @intCast(size)) or !std.ascii.eqlIgnoreCase(&hex, digest)) return error.ArtifactDigestMismatch;
    return raw;
}

// -- Worktree snapshot (Go workspace.Capture) ------------------------------------

pub const SnapshotFile = struct {
    path: []const u8,
    status: []const u8,
    /// Empty for a deleted file.
    digest: []const u8,
};

pub const Snapshot = struct {
    head: []const u8 = "",
    patch: []const u8 = "",
    files: []const SnapshotFile = &.{},
};

/// Port of Go workspace.visible: paths that a snapshot never reads.
pub fn visible(name: []const u8) bool {
    if (name.len == 0) return false;
    var it = std.mem.splitScalar(u8, name, '/');
    var buf: [256]u8 = undefined;
    while (it.next()) |part_raw| {
        if (part_raw.len > buf.len) continue;
        const p = buf[0..part_raw.len];
        std.ascii.lowerString(p, part_raw);
        const hidden = [_][]const u8{ ".git", ".ssh", ".aws", ".gnupg", "node_modules", ".next", "dist", "coverage", "__pycache__" };
        for (hidden) |h| if (std.mem.eql(u8, p, h)) return false;
        if (std.mem.eql(u8, p, ".env") or (std.mem.startsWith(u8, p, ".env.") and !std.mem.eql(u8, p, ".env.example") and !std.mem.eql(u8, p, ".env.sample"))) return false;
        const secret = [_][]const u8{ ".npmrc", "credentials.json", "id_rsa", "id_ed25519" };
        for (secret) |s| if (std.mem.eql(u8, p, s)) return false;
        if (std.mem.endsWith(u8, p, ".pem") or std.mem.endsWith(u8, p, ".key") or std.mem.endsWith(u8, p, ".pfx")) return false;
    }
    return true;
}

pub fn isLocal(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or rel[0] == '\\') return false;
    if (rel.len > 1 and rel[1] == ':') return false;
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn git(a: Allocator, dir: []const u8, args: []const []const u8) !workspace.CommandOutput {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ "git", "-c", "core.quotepath=false", "-C", dir });
    try argv.appendSlice(a, args);
    return workspace.runCommand(a, "", argv.items);
}

/// Check native evidence against the authorized live tree, including file
/// modes and deletions. Acceptance already holds a project guard on recheck.
pub fn captureForThread(arena: Allocator, d: *Daemon, thread: []const u8, token: []const u8, path: []const u8, commit: []const u8, held: ?afs.Project) !Snapshot {
    if (token.len == 0) return captureSnapshot(arena, path, commit);
    const host = @import("../agentic.zig");
    const ctx = try host.Context.load(arena, d, thread);
    if (!afs.fs.eq(ctx.token, token) or !afs.fs.eq(ctx.path, path)) return error.StaleWorkspaceBinding;
    if (!afs.fs.eq(ctx.mode, "agenticfs")) return captureSnapshot(arena, path, commit);
    const p = held orelse try ctx.open(arena, d);
    defer if (held == null) p.close();
    const b = try ctx.expected(p, token);
    const w = try p.get(b.workspace_id);
    if (!afs.fs.eq(path, try afs.checkout.checkedPath(p, w))) return error.WorkspaceIdentityChanged;
    if (w.format != .native_v2) return captureSnapshot(arena, path, commit);
    try afs.journal.checkAvailable(p.db, w.id);
    const base = try p.baseOf(w);
    try p.db.begin();
    defer p.db.rollback();
    const state = try afs.files.capture(p.db, base, path, .{ .previous = w.root, .index_root = w.index_root });
    var files: std.ArrayList(SnapshotFile) = .empty;
    var patch: std.ArrayList(u8) = .empty;
    for (try afs.journal.diff(p.db, w.fork_root, state.root)) |item| {
        if (!visible(item.path) or afs.tree.restricted(item.path)) continue;
        try files.append(arena, .{
            .path = item.path,
            .status = if (item.before == null) "A" else if (item.after == null) "D" else "M",
            .digest = if (item.after) |e| e.blob else "",
        });
        if (patch.items.len >= git_output_limit) continue;
        try patch.print(arena, "--- {s}\n+++ {s}\n", .{ item.path, item.path });
        var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer work.deinit();
        for ([_]?afs.tree.Entry{ item.before, item.after }, [_]u8{ '-', '+' }) |version, sign| {
            const e = version orelse continue;
            const bytes = try e.read(p.db.withAllocator(work.allocator()), base);
            if (bytes.len > git_output_limit -| patch.items.len or std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) {
                try patch.print(arena, "{c} [content omitted, SHA-256 {s}]\n", .{ sign, e.blob });
                continue;
            }
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                if (patch.items.len >= git_output_limit) break;
                if (lines.peek() == null and line.len == 0) break;
                try patch.print(arena, "{c}{s}\n", .{ sign, line });
            }
        }
    }
    return .{ .head = state.root, .files = files.items, .patch = patch.items };
}

/// Captures the worktree changes against base_commit. Use an arena: the
/// result and its temporary data are not freed one by one.
pub fn captureSnapshot(arena: Allocator, worktree: []const u8, base_commit: []const u8) !Snapshot {
    if (base_commit.len == 0) return .{};
    var files: std.ArrayList(SnapshotFile) = .empty;

    const tracked = try git(arena, worktree, &.{ "diff", "--name-status", "-z", "--no-renames", "--no-ext-diff", base_commit, "--" });
    if (tracked.exit_code != 0) return error.GitFailed;
    var items: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, tracked.stdout, 0);
    while (it.next()) |item| try items.append(arena, item);
    var i: usize = 0;
    while (i + 1 < items.items.len) : (i += 2) {
        if (visible(items.items[i + 1])) try files.append(arena, .{ .path = items.items[i + 1], .status = items.items[i], .digest = "" });
    }
    const untracked = try git(arena, worktree, &.{ "ls-files", "--others", "--exclude-standard", "-z" });
    if (untracked.exit_code != 0) return error.GitFailed;
    var ut = std.mem.splitScalar(u8, untracked.stdout, 0);
    while (ut.next()) |name| {
        if (name.len > 0 and visible(name)) try files.append(arena, .{ .path = name, .status = "?", .digest = "" });
    }

    const head = try git(arena, worktree, &.{ "rev-parse", "--verify", "HEAD" });
    if (head.exit_code != 0) return error.GitFailed;

    var pathspecs: std.ArrayList([]const u8) = .empty;
    for (files.items) |*f| {
        if (!std.mem.eql(u8, f.status, "D")) f.digest = try fileDigestAlloc(arena, worktree, f.path);
        if (!std.mem.eql(u8, f.status, "?")) try pathspecs.append(arena, try std.fmt.allocPrint(arena, ":(literal){s}", .{f.path}));
    }
    const patch = if (pathspecs.items.len > 0) try capturePatch(arena, worktree, base_commit, pathspecs.items) else "";
    return .{ .head = head.stdout, .patch = patch, .files = files.items };
}

/// Go captureGitPatch: a binary diff, then a text diff, then a stat when the
/// output passes the limit.
fn capturePatch(arena: Allocator, dir: []const u8, base: []const u8, paths: []const []const u8) ![]const u8 {
    const modes = [_][]const u8{ "--binary", "", "--stat" };
    for (modes) |mode| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "diff", "--no-ext-diff", "--no-textconv", "--no-renames" });
        if (mode.len > 0) try args.append(arena, mode);
        try args.appendSlice(arena, &.{ base, "--" });
        try args.appendSlice(arena, paths);
        const out = git(arena, dir, args.items) catch continue;
        if (out.exit_code != 0) return error.GitFailed;
        if (out.stdout.len > git_output_limit) continue;
        return out.stdout;
    }
    return std.fmt.allocPrint(arena, "diff omitted: output exceeded {d} MiB snapshot limit across {d} tracked files", .{ git_output_limit >> 20, paths.len });
}

fn digestHex(arena: Allocator, data: []const []const u8) ![]const u8 {
    var h = Sha256.init(.{});
    for (data) |part| h.update(part);
    var out: [Sha256.digest_length]u8 = undefined;
    h.final(&out);
    const hex = std.fmt.bytesToHex(out, .lower);
    return arena.dupe(u8, &hex);
}

/// Go captureSnapshotFile digest: a symlink hashes its target, a directory its
/// name, a regular file its content.
fn fileDigestAlloc(arena: Allocator, worktree: []const u8, rel: []const u8) ![]const u8 {
    if (!isLocal(rel) or !visible(rel)) return error.InvalidPath;
    const path = try std.fs.path.join(arena, &.{ worktree, rel });
    const cwd = std.Io.Dir.cwd();
    const st = try cwd.statFile(io(), path, .{ .follow_symlinks = false });
    switch (st.kind) {
        .sym_link => {
            var buf: [4096]u8 = undefined;
            const n = try cwd.readLink(io(), path, &buf);
            return digestHex(arena, &.{ "symlink:", buf[0..n] });
        },
        .directory => return digestHex(arena, &.{ "dir:", rel }),
        .file => {},
        else => return error.UnsupportedFileType,
    }
    const file = try cwd.openFile(io(), path, .{});
    defer file.close(io());
    var h = Sha256.init(.{});
    var chunk: [32 << 10]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io(), &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        h.update(chunk[0..n]);
    }
    var out: [Sha256.digest_length]u8 = undefined;
    h.final(&out);
    const hex = std.fmt.bytesToHex(out, .lower);
    return arena.dupe(u8, &hex);
}

/// A Go snapshot file embeds Change, so Path and Status sit on the file object.
/// An explicit "Change" object is also read.
fn fileField(o: std.json.ObjectMap, key: []const u8) []const u8 {
    if (o.get(key)) |v| if (v == .string) return v.string;
    if (o.get("Change")) |c| if (c == .object) return getStr(c.object, key);
    return "";
}

/// True when the captured snapshot equals the evidence snapshot.
pub fn sameSnapshot(cur: Snapshot, base_commit: []const u8, ev: std.json.ObjectMap) bool {
    const ev_base = getStr(ev, "BaseCommit");
    if (ev_base.len > 0 and !std.mem.eql(u8, ev_base, base_commit)) return false;
    const ws = " \t\r\n";
    if (!std.mem.eql(u8, std.mem.trim(u8, cur.head, ws), std.mem.trim(u8, getStr(ev, "Head"), ws))) return false;
    if (!std.mem.eql(u8, cur.patch, getStr(ev, "Patch"))) return false;
    const ev_files: []const std.json.Value = if (ev.get("Files")) |v| (if (v == .array) v.array.items else &.{}) else &.{};
    if (ev_files.len != cur.files.len) return false;
    for (ev_files) |fv| {
        if (fv != .object) return false;
        const path = fileField(fv.object, "Path");
        const match = for (cur.files) |f| {
            if (std.mem.eql(u8, f.path, path)) break f;
        } else return false;
        if (!std.mem.eql(u8, match.status, fileField(fv.object, "Status"))) return false;
        if (!std.mem.eql(u8, match.digest, getStr(fv.object, "Digest"))) return false;
    }
    return true;
}

/// The snapshot in the Go JSON shape (embedded Change fields).
pub fn snapshotJsonAlloc(a: Allocator, snap: Snapshot, base_commit: []const u8) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "BaseCommit", base_commit);
    try rb.fieldString(a, &f, "Head", snap.head);
    try rb.fieldString(a, &f, "Patch", snap.patch);
    try rb.fieldKey(a, &f, "Files");
    try rb.beginArray(a);
    var ff = true;
    for (snap.files) |file| {
        try rb.appendArrayRawItem(a, &ff, "");
        var of = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &of, "Path", file.path);
        try rb.fieldString(a, &of, "Status", file.status);
        try rb.fieldString(a, &of, "Digest", file.digest);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

// -- task.delegate ----------------------------------------------------------------

/// Two forms. Result: the task.
///   - Params: ID (task), Action "request_revision". The GUI sends it: the
///     worker session gets a new revision turn, as after a Go review with
///     revision_requested.
///   - Params: SourceThreadID, TargetThreadID, Title, Request, Contract, Check,
///     WakeSource, Review, ReviewerModel (Go DelegateParams). Creates a new
///     handoff task (task_life.createLocked).
fn taskDelegate(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const d = ctx.daemon;
    const P = struct {
        ID: []const u8 = "",
        Action: []const u8 = "",
        SourceThreadID: []const u8 = "",
        TargetThreadID: []const u8 = "",
        Title: []const u8 = "",
        Request: []const u8 = "",
        Contract: []const u8 = "",
        Check: []const u8 = "",
        WakeSource: bool = false,
        Review: bool = false,
        ReviewerModel: []const u8 = "",
    };
    const p = try ctx.parse(P);
    defer p.deinit();
    if (p.value.Action.len == 0 and p.value.ID.len == 0 and (p.value.SourceThreadID.len > 0 or p.value.TargetThreadID.len > 0)) {
        return task_life.createLocked(d, a, ctx.command_id, .{
            .SourceThreadID = p.value.SourceThreadID,
            .TargetThreadID = p.value.TargetThreadID,
            .Title = p.value.Title,
            .Request = p.value.Request,
            .Contract = p.value.Contract,
            .Check = p.value.Check,
            .WakeSource = p.value.WakeSource,
            .Review = p.value.Review,
            .ReviewerModel = p.value.ReviewerModel,
        });
    }
    const id = std.mem.trim(u8, p.value.ID, " \t\r\n");
    if (id.len == 0 or !std.mem.eql(u8, p.value.Action, "request_revision")) return error.InvalidParams;

    const row = (try loadRow(a, &d.store, "SELECT data FROM tasks WHERE id=?", id)) orelse return error.NotFound;
    defer row.deinit();
    const task = rowObject(row);
    const state = getStr(task.*, "State");
    const revisable = [_][]const u8{ "ready", "reviewing", "blocked" };
    for (revisable) |s| {
        if (std.mem.eql(u8, state, s)) break;
    } else return error.Conflict;
    const worker = getStr(task.*, "WorkerThreadID");
    if (worker.len == 0) return error.InvalidState;
    if (threadBusyLocked(d, worker)) return error.ThreadRunning;

    // A running review is now out of date.
    const review_run = getStr(task.*, "ReviewRunID");
    if (std.mem.eql(u8, state, "reviewing") and review_run.len > 0) {
        const params = try std.json.Stringify.valueAlloc(a, .{ .RunID = review_run }, .{});
        defer a.free(params);
        if (d.handleCoreLocked("run.cancel", "", params, false)) |res| d.allocator.free(res.body) else |_| {}
    }

    var prompt: std.ArrayList(u8) = .empty;
    defer prompt.deinit(a);
    try prompt.appendSlice(a, "Revise the current task worktree because the user requested a revision. Preserve the original task and contract, leave the changes uncommitted, and summarize the fixes.");
    const review_id = getStr(task.*, "ReviewID");
    if (review_id.len > 0) {
        if (try loadRow(a, &d.store, "SELECT data FROM reviews WHERE id=?", review_id)) |rev| {
            defer rev.deinit();
            if (rowObject(rev).get("Verdict")) |v| if (v == .object) if (v.object.get("findings")) |fnd| if (fnd == .array and fnd.array.items.len > 0) {
                const text = try std.json.Stringify.valueAlloc(a, fnd, .{});
                defer a.free(text);
                try prompt.appendSlice(a, "\n\nLatest review findings:\n");
                try prompt.appendSlice(a, text);
            };
        }
    }

    const send_params = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = worker, .Text = prompt.items }, .{});
    defer a.free(send_params);
    const res = try d.handleCoreLocked("run.send", "", send_params, false);
    defer d.allocator.free(res.body);
    const run = try std.json.parseFromSlice(std.json.Value, a, res.body, .{});
    defer run.deinit();
    if (run.value != .object) return error.InvalidState;
    const run_id = getStr(run.value.object, "ID");

    const t = row.arena.allocator();
    try task.put(t, "WorkerRunID", .{ .string = try t.dupe(u8, run_id) });
    try task.put(t, "Attempt", .{ .integer = getInt(task.*, "Attempt") + 1 });
    inline for (.{ "CheckRunID", "ReviewRunID", "SnapshotID", "EvidenceID" }) |k| try task.put(t, k, .{ .string = "" });
    try task.put(t, "State", .{ .string = "queued" });
    try task.put(t, "Detail", .{ .string = "Changes requested by the user. A revision is queued." });
    const queued = try saveTaskLocked(d, a, row.value.array.items[0], run_id);
    if (!std.mem.eql(u8, getStr(run.value.object, "State"), "running")) return queued;
    // The revision turn started at once: the task claims it (Go claimTask).
    a.free(queued);
    try task_life.claimLocked(d, a, run_id);
    try task.put(t, "State", .{ .string = "implementing" });
    return std.json.Stringify.valueAlloc(a, row.value.array.items[0], .{});
}

// -- review.get -------------------------------------------------------------------

/// Params: ID (review). Result: the review with Stale set when the task moved
/// past the reviewed snapshot (Go rpc.go review.get).
fn reviewGet(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const st = &ctx.daemon.store;
    const P = struct { ID: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const id = std.mem.trim(u8, p.value.ID, " \t\r\n");
    if (id.len == 0) return error.InvalidParams;
    const rev = (try loadRow(a, st, "SELECT data FROM reviews WHERE id=?", id)) orelse return error.NotFound;
    defer rev.deinit();
    const r = rowObject(rev);
    const trow = (try loadRow(a, st, "SELECT data FROM tasks WHERE id=?", getStr(r.*, "TaskID"))) orelse return error.NotFound;
    defer trow.deinit();
    const task = rowObject(trow).*;
    const decision = if (r.get("Verdict")) |v| (if (v == .object) getStr(v.object, "decision") else "") else "";
    const state = getStr(task, "State");
    const stale = !std.mem.eql(u8, getStr(task, "SnapshotID"), getStr(r.*, "SnapshotID")) or
        !std.mem.eql(u8, getStr(task, "EvidenceID"), getStr(r.*, "EvidenceID")) or
        (std.mem.eql(u8, decision, "accepted") and !std.mem.eql(u8, state, "ready") and !std.mem.eql(u8, state, "accepted"));
    try r.put(rev.arena.allocator(), "Stale", .{ .bool = stale });
    return std.json.Stringify.valueAlloc(a, rev.value.array.items[0], .{});
}

test {
    _ = @import("task_tests.zig");
    _ = @import("../task_life_tests.zig");
}
