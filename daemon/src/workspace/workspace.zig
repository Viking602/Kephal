//! Workspace, Git, Worktree, Diff, Snapshot-based Turn Attribution, and Path-Jailed File I/O.
//! Replaces ~6,000 LOC of Go `internal/workspace/*` + `app/turn_attribution.go` cleanly.
const std = @import("std");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

/// The current process environment, for `std.Io.Threaded.init(.{ .environ = ... })`.
pub fn processEnviron() std.process.Environ {
    return .{ .block = if (@import("builtin").os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) } };
}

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
    // `Threaded.init(.{})` defaults to an EMPTY child environment; git then runs without
    // HOME/USERPROFILE (no global excludesFile, safe.directory, autocrlf ...). Inherit ours.
    var threaded = std.Io.Threaded.init(a, .{ .environ = processEnviron() });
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

const Change = struct {
    Path: []const u8,
    Status: []const u8,
    Added: i64 = 0,
    Removed: i64 = 0,
    Binary: bool = false,
};

/// Count untracked additions without following a link out of the worktree or
/// allocating the entire file. Match Git's first-8000-bytes binary check.
fn countWorkingFile(root: std.Io.Dir, change: *Change) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const stat = root.statFile(io, change.Path, .{ .follow_symlinks = false }) catch return;
    if (stat.kind == .sym_link) {
        var link: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = root.readLink(io, change.Path, &link) catch return;
        change.Added = @intCast(std.mem.count(u8, link[0..len], "\n") + @intFromBool(len > 0 and link[len - 1] != '\n'));
        return;
    }
    if (stat.kind != .file) return;
    const file = root.openFile(io, change.Path, .{ .follow_symlinks = false, .resolve_beneath = true }) catch return;
    defer file.close(io);
    var buf: [32 * 1024]u8 = undefined;
    var sniff: usize = 8000;
    var lines: i64 = 0;
    var unterminated = false;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return,
        };
        if (n == 0) continue;
        const head = @min(n, sniff);
        if (std.mem.indexOfScalar(u8, buf[0..head], 0) != null) {
            change.Binary = true;
            return;
        }
        sniff -= head;
        lines += @intCast(std.mem.count(u8, buf[0..n], "\n"));
        unterminated = buf[n - 1] != '\n';
    }
    change.Added = lines + @intFromBool(unterminated);
}

fn applyNumstat(a: Allocator, root: []const u8, paths: []const []const u8, changes: []Change, by_path: *const std.StringHashMapUnmanaged(usize)) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ "git", "--literal-pathspecs", "diff", "--numstat", "-z", "--find-renames", "--no-ext-diff", "HEAD", "--" });
    try argv.appendSlice(a, paths);
    const diff = try runCommand(a, root, argv.items);
    defer diff.deinit(a);
    if (diff.exit_code != 0) return error.GitFailed;

    var records = std.mem.splitScalar(u8, diff.stdout, 0);
    while (records.next()) |record| {
        var cols = std.mem.splitScalar(u8, record, '\t');
        const added = cols.next() orelse continue;
        const removed = cols.next() orelse continue;
        var path = cols.rest();
        if (path.len == 0) {
            _ = records.next() orelse break; // rename source
            path = records.next() orelse break;
        }
        const change = &changes[by_path.get(path) orelse continue];
        change.Binary = std.mem.eql(u8, added, "-");
        if (!change.Binary) {
            change.Added = try std.fmt.parseInt(i64, added, 10);
            change.Removed = try std.fmt.parseInt(i64, removed, 10);
        }
    }
}

/// Both the title bar and Changes panel use this list. Let Git evaluate its
/// standard excludes, including nested ignore files, negations and user config.
pub fn changesJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, "[]");
    const root = gitRoot(a, dir) catch return a.dupe(u8, "[]");
    defer a.free(root);
    const status = try runCommand(a, root, &.{ "git", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=no", "--renames" });
    defer status.deinit(a);
    if (status.exit_code != 0) return error.GitFailed;
    if (status.stdout.len == 0) return a.dupe(u8, "[]");

    // --with-tree also checks staged deletions, whose names have left the index.
    const ls_args = [_][]const u8{ "git", "ls-files", "-z", "--cached", "--ignored", "--exclude-standard", "--with-tree=HEAD" };
    var excluded = try runCommand(a, root, &ls_args);
    const has_head = excluded.exit_code == 0;
    if (!has_head) {
        excluded.deinit(a);
        excluded = try runCommand(a, root, ls_args[0 .. ls_args.len - 1]);
    }
    defer excluded.deinit(a);
    if (excluded.exit_code != 0) return error.GitFailed;
    var ignored: std.StringHashMapUnmanaged(void) = .empty;
    defer ignored.deinit(a);
    var excluded_paths = std.mem.tokenizeScalar(u8, excluded.stdout, 0);
    while (excluded_paths.next()) |path| try ignored.put(a, path, {});

    const io = std.Io.Threaded.global_single_threaded.io();
    const worktree = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer worktree.close(io);
    var changes: std.ArrayList(Change) = .empty;
    defer changes.deinit(a);
    var tracked: std.StringHashMapUnmanaged(usize) = .empty;
    defer tracked.deinit(a);
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(a);
    var batch_bytes: usize = 0;
    var records = std.mem.splitScalar(u8, status.stdout, 0);
    while (records.next()) |record| {
        if (record.len < 4) continue;
        var code = std.mem.trim(u8, record[0..2], " ");
        var path = record[3..];
        if (std.mem.indexOfAny(u8, code, "RC") != null) {
            const source = records.next() orelse return error.InvalidGitStatus;
            if (ignored.contains(path)) {
                if (ignored.contains(source) or code[0] == 'C') continue;
                path = source;
                code = "D";
            } else if (ignored.contains(source)) {
                code = "A";
            } else if (ignored.count() > 0) {
                try paths.append(a, source);
                batch_bytes += source.len + 3;
            }
        }
        if (ignored.contains(path) or std.mem.endsWith(u8, path, "/")) continue;
        const untracked = std.mem.eql(u8, code, "??");
        const index = changes.items.len;
        try changes.append(a, .{ .Path = path, .Status = if (untracked) "?" else code });
        if (untracked or !has_head) {
            countWorkingFile(worktree, &changes.items[index]);
        } else {
            try tracked.put(a, path, index);
            if (ignored.count() > 0) {
                // Only diff visible files. Keep a rename pair in the same batch
                // and leave room under the Windows command-line limit.
                try paths.append(a, path);
                batch_bytes += path.len + 3;
                if (batch_bytes >= 10_000) {
                    try applyNumstat(a, root, paths.items, changes.items, &tracked);
                    paths.clearRetainingCapacity();
                    batch_bytes = 0;
                }
            }
        }
    }
    if (tracked.count() > 0 and (ignored.count() == 0 or paths.items.len > 0))
        try applyNumstat(a, root, paths.items, changes.items, &tracked);
    return std.json.Stringify.valueAlloc(a, changes.items, .{});
}

/// File diff JSON matching `p.FileDiff` (`Path`, `Before`, `After`, `Status`, `Binary`).
pub fn fileDiffJsonAlloc(a: Allocator, dir: []const u8, rel_path: []const u8) ![]u8 {
    if (dir.len == 0 or rel_path.len == 0) {
        return a.dupe(u8, "{\"Path\":\"\",\"Before\":\"\",\"After\":\"\",\"Status\":\"\",\"Binary\":false}");
    }
    const root = gitRoot(a, dir) catch try a.dupe(u8, dir);
    defer a.free(root);
    var before: []u8 = &.{};
    defer if (before.len > 0) a.free(before);
    const spec = try std.fmt.allocPrint(a, "HEAD:{s}", .{rel_path});
    defer a.free(spec);
    if (runCommand(a, root, &.{ "git", "show", spec })) |res| {
        defer res.deinit(a);
        if (res.exit_code == 0) before = try a.dupe(u8, res.stdout);
    } else |_| {}

    var after: []u8 = &.{};
    defer if (after.len > 0) a.free(after);
    if (readFileChecked(a, root, rel_path)) |fc| {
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
    const expected = try std.fs.path.resolveAlloc(a, &.{ "/tmp/proj", "src", "main.zig" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, safe);

    const attr = try diffTurnAttributionAlloc(a, " M a.go\n", " M a.go\n?? b.zig\n M c.zig\n");
    defer a.free(attr);
    try std.testing.expectEqualStrings("[\"b.zig\",\"c.zig\"]", attr);
}

test "changes summary excludes git-ignored files (untracked and tracked-but-ignored)" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const repo = try temp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(repo);

    const W = struct {
        fn file(al: Allocator, root: []const u8, rel: []const u8, data: []const u8) !void {
            const p = try std.fs.path.join(al, &.{ root, rel });
            defer al.free(p);
            if (std.fs.path.dirname(p)) |d| try std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), d);
            try std.Io.Dir.cwd().writeFile(std.Io.Threaded.global_single_threaded.io(), .{ .sub_path = p, .data = data });
        }
        fn git(al: Allocator, root: []const u8, args: []const []const u8) !void {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(al);
            try argv.appendSlice(al, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.autocrlf=false", "-c", "commit.gpgsign=false" });
            try argv.appendSlice(al, args);
            const out = try runCommand(al, root, argv.items);
            defer out.deinit(al);
            if (out.exit_code != 0) return error.GitFailed;
        }
    };

    try W.git(a, repo, &.{ "init", "-q" });
    try W.file(a, repo, ".gitignore", "zig-out/\nnode_modules/\nbin/\n*.log\nbuild/\n");
    try W.file(a, repo, "src/.gitignore", "dist/*\n!dist/keep.txt\n");
    try W.file(a, repo, ".git/info/exclude", "local-only/\n");
    const global_excludes = try std.fs.path.join(a, &.{ repo, ".git", "global-ignore" });
    defer a.free(global_excludes);
    try W.file(a, repo, ".git/global-ignore", "*.user\n");
    try W.git(a, repo, &.{ "config", "core.excludesFile", global_excludes });
    try W.file(a, repo, "a.txt", "one\ntwo\n");
    try W.file(a, repo, "build/gen.txt", "generated\n");
    try W.file(a, repo, "old.log", "tracked once\n");
    try W.git(a, repo, &.{ "add", "-f", "old.log" });
    try W.git(a, repo, &.{ "add", ".gitignore", "a.txt", "src/.gitignore" });
    try W.git(a, repo, &.{ "add", "-f", "build/gen.txt" }); // tracked, but matches an ignore rule
    try W.git(a, repo, &.{ "commit", "-q", "-m", "init" });

    try W.git(a, repo, &.{ "rm", "-q", "old.log" });
    try W.file(a, repo, "src/dist/generated.txt", "noise\n");
    try W.file(a, repo, "local-only/dev", "noise\n");
    try W.file(a, repo, "sample.user", "noise\n");
    try W.file(a, repo, "src/dist/keep.txt", "explicitly included");

    // Real edits that must be counted.
    try W.file(a, repo, "a.txt", "one\nTWO\nthree\n");
    try W.file(a, repo, "src/new.zig", "const a = 1;\nconst b = 2;\nconst c = 3;\n");
    // Ignored noise that must never be counted.
    try W.file(a, repo, "zig-out/bin/app.exe", "MZ\x00\x00binary");
    try W.file(a, repo, "node_modules/pkg/index.js", "module.exports = 1;\nmodule.exports = 2;\n");
    try W.file(a, repo, "bin/tool.txt", "x\ny\nz\n");
    try W.file(a, repo, "debug.log", "log\nlog\nlog\nlog\n");
    try W.file(a, repo, "build/gen.txt", "generated\nmore\nmore\nmore\n");

    const subdir = try std.fs.path.join(a, &.{ repo, "src" });
    defer a.free(subdir);
    const json = try changesJsonAlloc(a, subdir);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice([]const Change, a, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 3), parsed.value.len);
    var total_add: i64 = 0;
    var total_rem: i64 = 0;
    var saw_a = false;
    var saw_new = false;
    for (parsed.value) |c| {
        total_add += c.Added;
        total_rem += c.Removed;
        if (std.mem.eql(u8, c.Path, "a.txt")) {
            saw_a = true;
            try std.testing.expectEqualStrings("M", c.Status);
            try std.testing.expectEqual(@as(i64, 2), c.Added);
            try std.testing.expectEqual(@as(i64, 1), c.Removed);
        } else if (std.mem.eql(u8, c.Path, "src/new.zig")) {
            saw_new = true;
            try std.testing.expectEqualStrings("?", c.Status);
            try std.testing.expectEqual(@as(i64, 3), c.Added);
        } else if (std.mem.eql(u8, c.Path, "src/dist/keep.txt")) {
            try std.testing.expectEqual(@as(i64, 1), c.Added);
        } else {
            std.debug.print("unexpected change entry: {s}\n", .{c.Path});
            return error.UnexpectedChange;
        }
    }
    try std.testing.expect(saw_a and saw_new);
    try std.testing.expectEqual(@as(i64, 6), total_add);
    try std.testing.expectEqual(@as(i64, 1), total_rem);
}
