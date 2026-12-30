//! File panel adapter. GUI and MCP publish through the same CAS or disk
//! journal. A pathless snapshot is valid and is never resolved to the project.
const std = @import("std");
const afs = @import("../agenticfs/mod.zig");
const host = @import("agentic.zig");
const Daemon = @import("actor.zig").Daemon;
const workspace = @import("../workspace/workspace.zig");
const fs = afs.fs;
const eq = fs.eq;
const Str = []const u8;
const A = std.mem.Allocator;
const Params = struct {
    ThreadID: Str = "",
    ProjectID: Str = "",
    WorkspaceToken: Str = "",
    WorkspaceRevision: u64 = 0,
    Path: Str = "",
    File: Str = "",
    Dir: Str = "",
    Text: Str = "",
    Digest: Str = "",
};

pub fn relevant(method: Str) bool {
    return eq(method, "file") or eq(method, "files") or eq(method, "file.save") or eq(method, "file.delete") or
        eq(method, "changes") or eq(method, "diff") or std.mem.startsWith(u8, method, "git.");
}

fn json(d: *Daemon, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(d.allocator, value, .{});
}

fn invalid(bytes: Str) bool {
    return bytes.len > 4 << 20 or std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes);
}

const Node = struct { Name: Str, Path: Str, Directory: bool };
const Change = struct { Path: Str, Status: Str, Added: i64 = 0, Removed: i64 = 0, Binary: bool = false };

fn list(d: *Daemon, p: afs.Project, w: afs.Workspace, rel: Str) ![]u8 {
    const root = if (rel.len == 0) w.root else blk: {
        const node = try afs.tree.lookup(p.db, w.root, rel) orelse return error.FileNotFound;
        if (node.mode != .directory) return error.NotDir;
        break :blk node.id;
    };
    const entries = try p.db.load([]const afs.tree.Entry, "tree", root);
    const nodes = try p.a.alloc(Node, entries.len);
    for (entries, nodes) |e, *node| {
        node.* = .{ .Name = e.path, .Directory = e.mode == .directory, .Path = if (rel.len == 0) e.path else try std.mem.concat(p.a, u8, &.{ rel, "/", e.path }) };
    }
    return json(d, nodes);
}

fn delta(d: *Daemon, p: afs.Project, w: afs.Workspace, base: afs.git.Base, method: Str, rel: Str) ![]u8 {
    if (eq(method, "changes")) {
        const patches = try afs.journal.diff(p.db, w.fork_root, w.root);
        const changes = try p.a.alloc(Change, patches.len);
        for (patches, changes) |patch, *node| {
            node.* = .{ .Path = patch.path, .Status = if (patch.before == null) "A" else if (patch.after == null) "D" else "M" };
        }
        return json(d, changes);
    }
    const old = try afs.tree.lookup(p.db, w.fork_root, rel);
    const new = try afs.tree.lookup(p.db, w.root, rel);
    const before = if (old) |e| try e.read(p.db, base) else "";
    const after = if (new) |e| try e.read(p.db, base) else "";
    const binary = invalid(before) or invalid(after);
    const code: Str = if (old == null) "A" else if (new == null) "D" else "M";
    return json(d, .{ .Path = rel, .Before = if (binary) "" else before, .After = if (binary) "" else after, .Status = code, .Binary = binary });
}

/// A local editor can target the same directory as apply(). Serialize
/// legacy writes with a configured project even before its first binding.
/// Recheck the route after waiting: a switch could have won the race.
fn guardLocalWrite(d: *Daemon, a: A, q: Params, guard: *?afs.Project) !void {
    if (!std.fs.path.isAbsolute(d.data_dir)) return;
    const ctx = if (q.ThreadID.len > 0) try host.Context.load(a, d, q.ThreadID) else null;
    const id = if (ctx) |c| c.project else q.ProjectID;
    if (id.len == 0 or !try afs.Project.configured(a, d.data_dir, id)) return;
    if (q.ProjectID.len > 0 and !eq(id, q.ProjectID)) return error.ProjectMismatch;
    const source = if (ctx) |c| c.source else blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        const root = try d.store.resolveWorkspaceDirAlloc(id, "") orelse return error.WorkspaceNotFound;
        defer d.allocator.free(root);
        break :blk try a.dupe(u8, root);
    };
    const p = try afs.Project.open(a, d.data_dir, id, source);
    guard.* = p;
    if (ctx) |c| {
        _ = try c.expected(p, "");
        if (!d.pty.bindings.current(c.thread, "")) return error.StaleWorkspaceBinding;
    }
    try afs.journal.checkAvailable(p.db, "");
}

/// For native Git commands keep the project guard through dispatch. This
/// prevents a switch racing the lookup from moving a write to a different cwd.
pub fn route(d: *Daemon, a: A, method: Str, command_id: Str, raw: Str, guard: *?afs.Project) !?[]u8 {
    const q = try std.json.parseFromSliceLeaky(Params, a, if (raw.len == 0 or eq(raw, "null")) "{}" else raw, .{ .ignore_unknown_fields = true });
    const write = eq(method, "file.save") or eq(method, "file.delete") or eq(method, "git.checkout") or eq(method, "git.sync") or eq(method, "git.action");
    if ((q.ThreadID.len == 0 and q.WorkspaceToken.len > 0) or !d.pty.bindings.current(q.ThreadID, q.WorkspaceToken)) return error.StaleWorkspaceBinding;
    if (q.WorkspaceToken.len == 0) {
        if (write) try guardLocalWrite(d, a, q, guard);
        return null;
    }
    const ctx = try host.Context.load(a, d, q.ThreadID);
    if (q.ProjectID.len != 0 and !eq(q.ProjectID, ctx.project)) return error.ProjectMismatch;
    const p = try ctx.open(a, d);
    guard.* = p;
    const b = try ctx.expected(p, q.WorkspaceToken);
    if (b.workspace_id.len == 0) {
        if (write and b.native_id.len == 0) try afs.journal.checkAvailable(p.db, "");
        return null;
    }
    var w = try p.get(b.workspace_id);
    try afs.journal.checkAvailable(p.db, w.id);
    if (w.state == .quarantined or w.state == .sealing or w.state == .preparing) return error.WorkspaceBusy;
    const path = if (w.onDisk()) try afs.checkout.checkedPath(p, w) else "";
    if (!eq(path, ctx.path)) return error.StaleWorkspaceBinding;
    if (std.mem.startsWith(u8, method, "git.")) {
        if (w.format == .native_v2) return error.NoGitBaseline;
        if (path.len == 0) return error.WorkspaceNeedsActivation;
        if (q.Dir.len != 0 and !eq(q.Dir, path)) return error.StaleWorkspaceBinding;
        if ((eq(method, "git.log") or eq(method, "git.branches")) and q.Path.len != 0 and !eq(q.Path, path)) return error.StaleWorkspaceBinding;
        return null;
    }
    const rel = if (q.File.len > 0) q.File else q.Path;
    if (eq(method, "files")) {
        if (w.onDisk()) return try workspace.listFilesJsonAlloc(d.allocator, path, rel);
        return try list(d, p, w, rel);
    }
    const base = try p.baseOf(w);
    if (eq(method, "file")) {
        // A shell can have edited the directory since the last snapshot.
        // Hand the editor the revision belonging to the content it opens.
        if (w.onDisk()) {
            const revision = w.revision;
            w = try afs.checkout.checkpoint(p, b, &.{});
            if (w.revision != revision) _ = try host.install(d, p, b);
        }
        const bytes = if (w.onDisk()) (try afs.files.read(a, path, rel) orelse return error.FileNotFound).bytes else blk: {
            const entry = try afs.tree.lookup(p.db, w.root, rel) orelse return error.FileNotFound;
            break :blk try entry.read(p.db, base);
        };
        const binary = invalid(bytes);
        return try json(d, .{ .Path = rel, .Text = if (binary) "" else bytes, .Digest = try fs.digest(a, bytes), .Binary = binary, .WorkspaceRevision = w.revision });
    }
    if (eq(method, "diff") or eq(method, "changes")) {
        if (w.onDisk()) {
            if (w.format != .native_v2) return null;
            const revision = w.revision;
            w = try afs.checkout.checkpoint(p, b, &.{});
            if (w.revision != revision) _ = try host.install(d, p, b);
        }
        return try delta(d, p, w, base, method, rel);
    }
    try ctx.requireWriter();
    const deleting = eq(method, "file.delete");
    if (!deleting and !eq(method, "file.save")) return error.InvalidParams;
    const expected_digest = if (deleting and q.Digest.len == 0) blk: {
        const old = try afs.tree.lookup(p.db, w.root, rel) orelse return error.FileNotFound;
        break :blk try old.digest(p.db, base);
    } else q.Digest;
    const id = if (command_id.len != 0) command_id else try fs.newId(a);
    const next = try afs.editCurrent(p, b, q.WorkspaceRevision, id, &.{.{
        .action = if (deleting) .delete else .write,
        .path = rel,
        .expected_digest = expected_digest,
        .content = q.Text,
    }});
    _ = try host.install(d, p, b);
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        @import("task_life.zig").staleForThreadLocked(d, q.ThreadID);
        _ = try d.store.emitEvent(if (deleting) "FileDeleted" else "FileSaved", "agenticfs", q.ThreadID, "", 0, null);
        d.event_cv.broadcast(io);
    }
    if (deleting) return try json(d, .{ .Path = rel, .WorkspaceRevision = next.revision });
    return try json(d, .{ .Path = rel, .Text = q.Text, .Digest = try fs.digest(a, q.Text), .Binary = false, .WorkspaceRevision = next.revision });
}
