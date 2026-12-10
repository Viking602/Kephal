//! Workspace, Git, Worktree, Diff, Snapshot-based Turn Attribution, and Path-Jailed File I/O.
//! Replaces ~6,000 LOC of Go `internal/workspace/*` + `app/turn_attribution.go` cleanly.
const std = @import("std");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

pub const CommandOutput = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: CommandOutput, a: Allocator) void {
        a.free(self.stdout);
        a.free(self.stderr);
    }
};

pub fn runCommand(a: Allocator, cwd: []const u8, argv: []const []const u8) !CommandOutput {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const res = try std.process.run(a, io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(2 << 20),
    });
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{
        .exit_code = code,
        .stdout = res.stdout,
        .stderr = res.stderr,
    };
}

pub fn gitHead(a: Allocator, dir: []const u8) ![]u8 {
    const out = try runCommand(a, dir, &.{ "git", "rev-parse", "HEAD" });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GitFailed;
    return a.dupe(u8, std.mem.trim(u8, out.stdout, " \t\r\n"));
}

pub fn gitBranch(a: Allocator, dir: []const u8) ![]u8 {
    const out = try runCommand(a, dir, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GitFailed;
    return a.dupe(u8, std.mem.trim(u8, out.stdout, " \t\r\n"));
}

pub fn gitRoot(a: Allocator, dir: []const u8) ![]u8 {
    const out = try runCommand(a, dir, &.{ "git", "rev-parse", "--show-toplevel" });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GitFailed;
    return a.dupe(u8, std.mem.trim(u8, out.stdout, " \t\r\n"));
}

pub fn gitStatusPorcelain(a: Allocator, dir: []const u8) ![]u8 {
    const out = try runCommand(a, dir, &.{ "git", "status", "--porcelain=v1", "-uall" });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GitFailed;
    return a.dupe(u8, out.stdout);
}

pub fn gitDiff(a: Allocator, dir: []const u8, path: []const u8) ![]u8 {
    const out = if (path.len > 0)
        try runCommand(a, dir, &.{ "git", "diff", "HEAD", "--", path })
    else
        try runCommand(a, dir, &.{ "git", "diff", "HEAD" });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GitFailed;
    return a.dupe(u8, out.stdout);
}

pub fn gitWorktreeAdd(a: Allocator, repo_root: []const u8, worktree_path: []const u8, branch_name: []const u8, base_commit: []const u8) !void {
    const out = if (base_commit.len > 0)
        try runCommand(a, repo_root, &.{ "git", "worktree", "add", "-b", branch_name, worktree_path, base_commit })
    else
        try runCommand(a, repo_root, &.{ "git", "worktree", "add", "-b", branch_name, worktree_path });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GitWorktreeFailed;
}

pub const PreparedWorkspace = struct {
    worktree: []u8,
    branch: []u8,
    base_commit: []u8,
    workspace_mode: []u8,

    pub fn deinit(self: PreparedWorkspace, a: Allocator) void {
        a.free(self.worktree);
        a.free(self.branch);
        a.free(self.base_commit);
        a.free(self.workspace_mode);
    }
};

/// Matches Go `workspace.Prepare` (`backend/internal/workspace/git.go:318-365`) 1:1:
/// - Plain directories or `local` mode use `project_path` directly.
/// - Git repos in `worktree` mode create `<data_dir>/worktrees/<thread_id>` on branch `kephal/<thread_id>`.
pub fn prepareThreadWorkspaceAlloc(
    a: Allocator,
    data_dir: []const u8,
    project_path: []const u8,
    git_root: []const u8,
    proj_branch: []const u8,
    base_commit: []const u8,
    effective_ws_mode: []const u8,
    thread_id: []const u8,
) !PreparedWorkspace {
    const has_git_baseline = base_commit.len > 0;
    const use_worktree = has_git_baseline and std.ascii.eqlIgnoreCase(effective_ws_mode, "worktree");
    if (!use_worktree) {
        return .{
            .worktree = try a.dupe(u8, project_path),
            .branch = try a.dupe(u8, if (has_git_baseline) proj_branch else ""),
            .base_commit = try a.dupe(u8, if (has_git_baseline) base_commit else ""),
            .workspace_mode = try a.dupe(u8, ""),
        };
    }

    const parent = try std.fs.path.join(a, &.{ data_dir, "worktrees" });
    defer a.free(parent);
    const wt_path = try std.fs.path.join(a, &.{ parent, thread_id });
    errdefer a.free(wt_path);
    const branch_name = try std.fmt.allocPrint(a, "kephal/{s}", .{thread_id});
    errdefer a.free(branch_name);
    const commit_dup = try a.dupe(u8, base_commit);
    errdefer a.free(commit_dup);
    const mode_dup = try a.dupe(u8, "worktree");
    errdefer a.free(mode_dup);

    if (!std.mem.eql(u8, data_dir, ":memory:")) {
        const io = std.Io.Threaded.global_single_threaded.io();
        try std.Io.Dir.cwd().createDirPath(io, parent);
        const already_exists = if (std.Io.Dir.cwd().statFile(io, wt_path, .{})) |_| true else |_| false;
        if (!already_exists) {
            const hooks_path = try std.fs.path.join(a, &.{ data_dir, "no-hooks" });
            defer a.free(hooks_path);
            const hooks_arg = try std.fmt.allocPrint(a, "core.hooksPath={s}", .{hooks_path});
            defer a.free(hooks_arg);
            const repo = if (git_root.len > 0) git_root else project_path;
            const out = try runCommand(a, repo, &.{
                "git",
                "-c",
                hooks_arg,
                "worktree",
                "add",
                "-b",
                branch_name,
                wt_path,
                base_commit,
            });
            defer out.deinit(a);
            if (out.exit_code != 0) return error.GitWorktreeFailed;
        }
    }

    return .{
        .worktree = wt_path,
        .branch = branch_name,
        .base_commit = commit_dup,
        .workspace_mode = mode_dup,
    };
}

pub fn gitWorktreeRemove(a: Allocator, repo_root: []const u8, worktree_path: []const u8) !void {
    const out = try runCommand(a, repo_root, &.{ "git", "worktree", "remove", "--force", worktree_path });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GitWorktreeFailed;
}

/// Format git status changes as JSON array matching Kephal `changes` RPC (`[]const p.Change`).
pub fn changesJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, "[]");
    const raw = gitStatusPorcelain(a, dir) catch return a.dupe(u8, "[]");
    defer a.free(raw);

    // Optional numstat lookup for added/removed line counts
    const Stats = struct { added: i64 = 0, removed: i64 = 0, binary: bool = false };
    var stats_map: std.StringHashMapUnmanaged(Stats) = .empty;
    defer {
        var kit = stats_map.keyIterator();
        while (kit.next()) |k| a.free(k.*);
        stats_map.deinit(a);
    }
    if (runCommand(a, dir, &.{ "git", "diff", "--numstat", "HEAD" })) |ns| {
        defer ns.deinit(a);
        if (ns.exit_code == 0) {
            var nit = std.mem.splitScalar(u8, ns.stdout, '\n');
            while (nit.next()) |line| {
                const tr = std.mem.trim(u8, line, "\r");
                if (tr.len == 0) continue;
                var cols = std.mem.splitScalar(u8, tr, '\t');
                const add_s = cols.next() orelse continue;
                const rem_s = cols.next() orelse continue;
                const p = cols.next() orelse continue;
                const is_bin = std.mem.eql(u8, add_s, "-") or std.mem.eql(u8, rem_s, "-");
                const st: Stats = .{
                    .added = if (is_bin) 0 else std.fmt.parseInt(i64, add_s, 10) catch 0,
                    .removed = if (is_bin) 0 else std.fmt.parseInt(i64, rem_s, 10) catch 0,
                    .binary = is_bin,
                };
                if (stats_map.getPtr(p)) |existing| {
                    existing.* = st;
                } else {
                    const k = a.dupe(u8, p) catch continue;
                    stats_map.put(a, k, st) catch a.free(k);
                }
            }
        }
    } else |_| {}

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var af = true;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (line.len < 4) continue;
        const xy = std.mem.trim(u8, line[0..2], " ");
        var path = std.mem.trim(u8, line[3..], " \r");
        if (std.mem.indexOf(u8, path, " -> ")) |arrow| path = path[arrow + 4 ..];
        if (path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"') path = path[1 .. path.len - 1];
        if (path.len == 0) continue;
        const st = stats_map.get(path) orelse Stats{};
        if (!af) try rb.appendByte(a, ',') else af = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "Path", path);
        try rb.fieldString(a, &f, "Status", if (xy.len > 0) xy else "M");
        try rb.fieldInt(a, &f, "Added", st.added);
        try rb.fieldInt(a, &f, "Removed", st.removed);
        try rb.fieldBool(a, &f, "Binary", st.binary);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

/// File diff JSON matching `p.FileDiff` (`Path`, `Before`, `After`, `Status`, `Binary`).
pub fn fileDiffJsonAlloc(a: Allocator, dir: []const u8, rel_path: []const u8) ![]u8 {
    if (dir.len == 0 or rel_path.len == 0) {
        return a.dupe(u8, "{\"Path\":\"\",\"Before\":\"\",\"After\":\"\",\"Status\":\"\",\"Binary\":false}");
    }
    var before: []u8 = &.{};
    defer if (before.len > 0) a.free(before);
    const spec = try std.fmt.allocPrint(a, "HEAD:{s}", .{rel_path});
    defer a.free(spec);
    if (runCommand(a, dir, &.{ "git", "show", spec })) |res| {
        defer res.deinit(a);
        if (res.exit_code == 0) before = try a.dupe(u8, res.stdout);
    } else |_| {}

    var after: []u8 = &.{};
    defer if (after.len > 0) a.free(after);
    if (readFileChecked(a, dir, rel_path)) |fc| {
        defer fc.deinit(a);
        after = try a.dupe(u8, fc.text);
    } else |_| {}

    const binary = (std.mem.indexOfScalar(u8, before, 0) != null) or (std.mem.indexOfScalar(u8, after, 0) != null);
    const status = if (before.len == 0 and after.len > 0) "A" else if (before.len > 0 and after.len == 0) "D" else "M";

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "Path", rel_path);
    try rb.fieldString(a, &f, "Before", if (binary) "" else before);
    try rb.fieldString(a, &f, "After", if (binary) "" else after);
    try rb.fieldString(a, &f, "Status", status);
    try rb.fieldBool(a, &f, "Binary", binary);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Directory listing JSON matching `[]const p.FileNode` (`Name`, `Path`, `Directory`).
pub fn listFilesJsonAlloc(a: Allocator, root_dir: []const u8, rel_dir: []const u8) ![]u8 {
    if (root_dir.len == 0) return a.dupe(u8, "[]");
    const target_dir = if (rel_dir.len > 0)
        try resolveJailedPath(a, root_dir, rel_dir)
    else
        try a.dupe(u8, root_dir);
    defer a.free(target_dir);

    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, target_dir, .{ .iterate = true }) catch return a.dupe(u8, "[]");
    defer dir.close(io);

    const Node = struct { name: []u8, path: []u8, is_dir: bool };
    var nodes: std.ArrayList(Node) = .empty;
    defer {
        for (nodes.items) |n| {
            a.free(n.name);
            a.free(n.path);
        }
        nodes.deinit(a);
    }

    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (std.mem.eql(u8, ent.name, ".git")) continue;
        const rel_path = if (rel_dir.len > 0)
            try std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, rel_dir, "/"), ent.name })
        else
            try a.dupe(u8, ent.name);
        try nodes.append(a, .{
            .name = try a.dupe(u8, ent.name),
            .path = rel_path,
            .is_dir = ent.kind == .directory,
        });
    }

    std.mem.sort(Node, nodes.items, {}, struct {
        fn lessThan(_: void, lhs: Node, rhs: Node) bool {
            if (lhs.is_dir != rhs.is_dir) return lhs.is_dir;
            return std.ascii.lessThanIgnoreCase(lhs.name, rhs.name);
        }
    }.lessThan);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var af = true;
    for (nodes.items) |n| {
        if (!af) try rb.appendByte(a, ',') else af = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "Name", n.name);
        try rb.fieldString(a, &f, "Path", n.path);
        try rb.fieldBool(a, &f, "Directory", n.is_dir);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

/// Git branches JSON matching `p.GitBranchesResult`.
pub fn gitBranchesJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, "{\"dir\":\"\",\"current\":\"\",\"detached\":false,\"commit\":\"\",\"branches\":[]}");
    const cur = gitBranch(a, dir) catch try a.dupe(u8, "");
    defer a.free(cur);
    const head = gitHead(a, dir) catch try a.dupe(u8, "");
    defer a.free(head);
    const detached = std.mem.eql(u8, cur, "HEAD");

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "dir", dir);
    try rb.fieldString(a, &f, "current", if (detached) "" else cur);
    try rb.fieldBool(a, &f, "detached", detached);
    try rb.fieldString(a, &f, "commit", head);
    try rb.fieldKey(a, &f, "branches");
    try rb.beginArray(a);
    if (runCommand(a, dir, &.{ "git", "branch", "--format=%(refname:short)%x1f%(HEAD)%x1f%(objectname:short)%x1f%(upstream:short)" })) |out| {
        defer out.deinit(a);
        if (out.exit_code == 0) {
            var af = true;
            var lines = std.mem.splitScalar(u8, out.stdout, '\n');
            while (lines.next()) |line| {
                const tr = std.mem.trim(u8, line, "\r");
                if (tr.len == 0) continue;
                var cols = std.mem.splitScalar(u8, tr, 0x1f);
                const name = cols.next() orelse continue;
                const is_cur = std.mem.eql(u8, cols.next() orelse "", "*");
                const commit = cols.next() orelse "";
                const upstream = cols.next() orelse "";
                if (!af) try rb.appendByte(a, ',') else af = false;
                var bf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &bf, "name", name);
                try rb.fieldBool(a, &bf, "current", is_cur);
                try rb.fieldBool(a, &bf, "remote", false);
                try rb.fieldString(a, &bf, "upstream", upstream);
                try rb.fieldString(a, &bf, "commit", commit);
                try rb.endObject(a);
            }
        }
    } else |_| {}
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Git log JSON matching Kephal `git.log` RPC (`p.GitLogResult`).
pub fn gitLogJsonAlloc(a: Allocator, dir: []const u8, limit: usize) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, "{\"dir\":\"\",\"is_git\":false,\"commits\":[],\"branches\":[]}");
    const cur = gitBranch(a, dir) catch {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "dir", dir);
        try rb.fieldBool(a, &f, "is_git", false);
        try rb.fieldRaw(a, &f, "commits", "[]");
        try rb.fieldRaw(a, &f, "branches", "[]");
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    };
    defer a.free(cur);
    const head = gitHead(a, dir) catch try a.dupe(u8, "");
    defer a.free(head);
    const detached = std.mem.eql(u8, cur, "HEAD");

    var lim_buf: [16]u8 = undefined;
    const lim_n = @max(1, @min(if (limit == 0) @as(usize, 50) else limit, 200));
    const lim_str = std.fmt.bufPrint(&lim_buf, "-{d}", .{lim_n}) catch "-50";
    const out = runCommand(a, dir, &.{ "git", "log", lim_str, "--format=%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s" }) catch {
        return a.dupe(u8, "{\"dir\":\"\",\"is_git\":false,\"commits\":[],\"branches\":[]}");
    };
    defer out.deinit(a);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var rf = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &rf, "dir", dir);
    try rb.fieldBool(a, &rf, "is_git", out.exit_code == 0);
    try rb.fieldString(a, &rf, "current_branch", if (detached) "" else cur);
    try rb.fieldString(a, &rf, "head_hash", head);
    try rb.fieldBool(a, &rf, "detached", detached);
    try rb.fieldKey(a, &rf, "commits");
    try rb.beginArray(a);
    var af = true;
    if (out.exit_code == 0) {
        var lines = std.mem.splitScalar(u8, out.stdout, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, "\r");
            if (trimmed.len == 0) continue;
            var cols = std.mem.splitScalar(u8, trimmed, 0x1f);
            const hash = cols.next() orelse continue;
            const short_hash = cols.next() orelse "";
            const parents_str = cols.next() orelse "";
            const author_name = cols.next() orelse "";
            const author_email = cols.next() orelse "";
            const author_unix = std.fmt.parseInt(i64, cols.next() orelse "0", 10) catch 0;
            const subject = cols.next() orelse "";
            if (!af) try rb.appendByte(a, ',') else af = false;
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "hash", hash);
            try rb.fieldString(a, &f, "short_hash", short_hash);
            try rb.fieldKey(a, &f, "parents");
            try rb.beginArray(a);
            var pf = true;
            var pit = std.mem.tokenizeScalar(u8, parents_str, ' ');
            while (pit.next()) |par| {
                if (!pf) try rb.appendByte(a, ',') else pf = false;
                try rb.appendQuoted(a, par);
            }
            try rb.endArray(a);
            try rb.fieldString(a, &f, "author_name", author_name);
            try rb.fieldString(a, &f, "author_email", author_email);
            try rb.fieldInt(a, &f, "author_unix", author_unix);
            try rb.fieldString(a, &f, "subject", subject);
            try rb.fieldBool(a, &f, "is_head", std.mem.eql(u8, hash, head));
            try rb.endObject(a);
        }
    }
    try rb.endArray(a);
    try rb.fieldBool(a, &rf, "has_more", false);
    try rb.fieldRaw(a, &rf, "branches", "[]");
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Snapshot-based Turn Attribution: compares git status before vs after a turn to yield
/// exact attributed modified/created files without 1,800 lines of heuristic stdout parsing!
pub fn diffTurnAttributionAlloc(a: Allocator, before_status: []const u8, after_status: []const u8) ![]u8 {
    var before_set: std.StringHashMapUnmanaged(void) = .empty;
    defer before_set.deinit(a);
    var bit = std.mem.splitScalar(u8, before_status, '\n');
    while (bit.next()) |line| {
        if (line.len > 0) try before_set.put(a, line, {});
    }

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var af = true;
    var ait = std.mem.splitScalar(u8, after_status, '\n');
    while (ait.next()) |line| {
        if (line.len < 4) continue;
        if (before_set.contains(line)) continue;
        const path = std.mem.trim(u8, line[3..], " \r");
        if (path.len == 0) continue;
        if (!af) try rb.appendByte(a, ',') else af = false;
        try rb.appendQuoted(a, path);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

// ── Path-Jailed File I/O with SHA-256 Optimistic Locking ─────────────────────

pub fn resolveJailedPath(a: Allocator, root: []const u8, rel: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(rel)) return error.PathEscapesRoot;
    const joined = try std.fs.path.resolveAlloc(a, &.{ root, rel });
    errdefer a.free(joined);
    const norm_root = try std.fs.path.resolveAlloc(a, &.{root});
    defer a.free(norm_root);
    if (!std.mem.startsWith(u8, joined, norm_root)) return error.PathEscapesRoot;
    if (joined.len > norm_root.len and joined[norm_root.len] != std.fs.path.sep) return error.PathEscapesRoot;
    return joined;
}

pub fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub const FileContent = struct {
    text: []u8,
    digest: [64]u8,

    pub fn deinit(self: FileContent, a: Allocator) void {
        a.free(self.text);
    }
};

pub fn readFileChecked(a: Allocator, root: []const u8, rel: []const u8) !FileContent {
    const full = try resolveJailedPath(a, root, rel);
    defer a.free(full);
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(16 << 20));
    return .{ .text = bytes, .digest = sha256Hex(bytes) };
}

pub fn saveFileChecked(a: Allocator, root: []const u8, rel: []const u8, expected_digest: []const u8, new_text: []const u8) ![64]u8 {
    const full = try resolveJailedPath(a, root, rel);
    defer a.free(full);
    const io = std.Io.Threaded.global_single_threaded.io();
    if (expected_digest.len > 0) {
        const cur = try std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(16 << 20));
        defer a.free(cur);
        const cur_dig = sha256Hex(cur);
        if (!std.mem.eql(u8, &cur_dig, expected_digest)) return error.DigestMismatch;
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = new_text });
    return sha256Hex(new_text);
}

test "workspace path jail, SHA-256 optimistic lock, and turn attribution diff" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.PathEscapesRoot, resolveJailedPath(a, "/tmp/proj", "../../etc/passwd"));
    const safe = try resolveJailedPath(a, "/tmp/proj", "src/main.zig");
    defer a.free(safe);
    try std.testing.expectEqualStrings("/tmp/proj/src/main.zig", safe);

    const attr = try diffTurnAttributionAlloc(a, " M a.go\n", " M a.go\n?? b.zig\n M c.zig\n");
    defer a.free(attr);
    try std.testing.expectEqualStrings("[\"b.zig\",\"c.zig\"]", attr);
}
