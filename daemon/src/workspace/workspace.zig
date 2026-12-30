//! Workspace, Git, Worktree, Diff, Snapshot-based Turn Attribution, and Path-Jailed File I/O.
//! Replaces ~6,000 LOC of Go `internal/workspace/*` + `app/turn_attribution.go` cleanly.
const std = @import("std");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

/// The current process environment, for `std.Io.Threaded.init(.{ .environ = ... })`.
pub fn processEnviron() std.process.Environ {
    return .{ .block = if (@import("builtin").os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) } };
}

var proc_io_mu: std.Io.Mutex = .init;
var proc_io_ready: std.atomic.Value(bool) = .init(false);
var proc_io_instance: std.Io.Threaded = undefined;

/// Process-wide `std.Io.Threaded` shared by every child-process spawn in the daemon.
/// On Windows, `std.Io.Threaded` serializes `CreateProcessW(..., bInheritHandles = TRUE)`
/// with a per-instance `process_spawn_mutex` so inheritable stdio pipes created by one
/// thread cannot leak into a concurrent thread's child process (which otherwise keeps
/// stdout/stderr write handles open after a fast CLI like `--version` exits and triggers
/// false `error.Timeout` failures). Sharing one singleton guarantees every spawn acquires
/// the exact same mutex.
pub fn sharedProcIo() std.Io {
    if (!proc_io_ready.load(.acquire)) {
        const g = std.Io.Threaded.global_single_threaded.io();
        proc_io_mu.lockUncancelable(g);
        defer proc_io_mu.unlock(g);
        if (!proc_io_ready.load(.monotonic)) {
            proc_io_instance = std.Io.Threaded.init(std.heap.c_allocator, .{
                .environ = processEnviron(),
                .stack_size = shared.worker_thread.stack_size,
            });
            proc_io_ready.store(true, .release);
        }
    }
    return proc_io_instance.io();
}

/// The variables that the launcher wrapper of a Kephal package (the Nix package
/// wraps bin/kephal) prefixes for Kephal's own binaries: kephal-gui and the CEF
/// engine load libraries and GTK/GIO modules through them. The wrapper saves the
/// value it found as KEPHAL_HOST_<name>; "" means that the variable was unset.
pub const wrapper_vars = [_][:0]const u8{ "LD_LIBRARY_PATH", "XDG_DATA_DIRS", "GIO_EXTRA_MODULES", "GDK_PIXBUF_MODULE_FILE" };

/// The wrapper values that restoreHostEnviron took out of this process.
var wrapper_values: [wrapper_vars.len]?[]const u8 = @splat(null);

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Gives this process the values that the launcher wrapper found, so terminals,
/// agent runtimes and DAG nodes (every child that inherits processEnviron) never
/// get the library path of the Kephal package. putWrapperEnviron gives the wrapper
/// values back to Kephal's own sidecars. Call it once at daemon start, before any
/// thread starts. Without KEPHAL_HOST_<name> it changes nothing.
pub fn restoreHostEnviron() void {
    if (@import("builtin").os.tag == .windows) return;
    var changed: usize = 0;
    inline for (wrapper_vars, 0..) |name, i| {
        const host_key = "KEPHAL_HOST_" ++ name;
        if (std.c.getenv(host_key)) |saved| {
            if (std.c.getenv(name)) |value| wrapper_values[i] = std.heap.c_allocator.dupe(u8, std.mem.span(value)) catch null;
            _ = if (saved[0] == 0) unsetenv(name) else setenv(name, saved, 1);
            _ = unsetenv(host_key);
            changed += 1;
        }
    }
    if (changed == 0) return;
    // The start code gave the global Io a slice of the environment array of the
    // process start. unsetenv moves the later entries down inside that array, so
    // the old slice now ends in null entries, and setenv can move the array. The
    // next process spawn through the global Io scans that slice for PATH and
    // reads a null entry (daemon segfault in Io.Threaded.scanEnviron). Give the
    // global Io the current array.
    const g = std.Io.Threaded.global_single_threaded;
    g.environ = .{ .process_environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } };
    g.environ_initialized = false;
    if (proc_io_ready.load(.acquire)) {
        proc_io_instance.environ = .{ .process_environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } };
        proc_io_instance.environ_initialized = false;
    }
    std.log.info("daemon: restored {d} host environment variable(s) from the launcher wrapper", .{changed});
}

/// Puts the wrapper values back into env, for a Kephal sidecar that needs the
/// libraries of the Kephal package (the CEF engine).
pub fn putWrapperEnviron(env: *std.process.Environ.Map) !void {
    for (wrapper_vars, wrapper_values) |name, value| if (value) |v| try env.put(name, v);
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
    const io = sharedProcIo();

    const res = try std.process.run(a, io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(2 << 20),
        .create_no_window = true,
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
    // Logical workspaces must be resolved by the project selector first.
    if (std.ascii.eqlIgnoreCase(effective_ws_mode, "agenticfs") or std.ascii.eqlIgnoreCase(effective_ws_mode, "isolated"))
        return error.WorkspaceNeedsActivation;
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
        const is_dir = ent.kind == .directory or blk: {
            if (ent.kind != .sym_link) break :blk false;
            var sub = dir.openDir(io, ent.name, .{}) catch break :blk false;
            sub.close(io);
            break :blk true;
        };
        try nodes.append(a, .{
            .name = try a.dupe(u8, ent.name),
            .path = rel_path,
            .is_dir = is_dir,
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

pub const GitLogOptions = struct {
    branch: []const u8 = "",
    query: []const u8 = "",
    first_parent: bool = false,
    include_branches: bool = false,
    limit: usize = 0,
    skip: usize = 0,
};

pub const GitActionOptions = struct {
    action: []const u8 = "",
    target: []const u8 = "",
    new_name: []const u8 = "",
    mode: []const u8 = "",
    message: []const u8 = "",
    path: []const u8 = "",
    force: bool = false,
};

fn isSafeGitRevision(rev_in: []const u8) bool {
    const rev = std.mem.trim(u8, rev_in, " \t\r\n");
    if (rev.len == 0 or rev.len > 256 or rev[0] == '-') return false;
    for (rev) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
    }
    return true;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const GitRefItem = struct {
    name: []const u8,
    kind: []const u8,
    current: bool = false,
};

fn refKindRank(kind: []const u8) u8 {
    if (std.mem.eql(u8, kind, "head")) return 0;
    if (std.mem.eql(u8, kind, "local")) return 1;
    if (std.mem.eql(u8, kind, "remote")) return 2;
    if (std.mem.eql(u8, kind, "tag")) return 3;
    return 4;
}

/// Parses `%D` with `--decorate=full` into IntelliJ GitRefManager-ordered refs.
fn parseGitDecorationsAlloc(a: Allocator, raw_in: []const u8) ![]GitRefItem {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len == 0) return &.{};
    var out: std.ArrayList(GitRefItem) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const tok = std.mem.trim(u8, part, " \t\r\n");
        if (tok.len == 0) continue;
        if (std.mem.startsWith(u8, tok, "HEAD -> ")) {
            var target = std.mem.trim(u8, tok["HEAD -> ".len..], " \t");
            if (std.mem.startsWith(u8, target, "refs/heads/")) target = target["refs/heads/".len..];
            if (target.len > 0) try out.append(a, .{ .name = target, .kind = "head", .current = true });
        } else if (std.mem.eql(u8, tok, "HEAD")) {
            try out.append(a, .{ .name = "HEAD", .kind = "head", .current = true });
        } else if (std.mem.startsWith(u8, tok, "tag: ")) {
            var name = std.mem.trim(u8, tok["tag: ".len..], " \t");
            if (std.mem.startsWith(u8, name, "refs/tags/")) name = name["refs/tags/".len..];
            if (name.len > 0) try out.append(a, .{ .name = name, .kind = "tag" });
        } else if (std.mem.startsWith(u8, tok, "refs/tags/")) {
            const name = tok["refs/tags/".len..];
            if (name.len > 0) try out.append(a, .{ .name = name, .kind = "tag" });
        } else if (std.mem.startsWith(u8, tok, "refs/heads/")) {
            const name = tok["refs/heads/".len..];
            if (name.len > 0) try out.append(a, .{ .name = name, .kind = "local" });
        } else if (std.mem.startsWith(u8, tok, "refs/remotes/")) {
            const name = tok["refs/remotes/".len..];
            if (name.len == 0 or std.mem.endsWith(u8, name, "/HEAD") or std.mem.indexOfScalar(u8, name, '/') == null) continue;
            try out.append(a, .{ .name = name, .kind = "remote" });
        }
    }
    std.mem.sort(GitRefItem, out.items, {}, struct {
        fn lessThan(_: void, lhs: GitRefItem, rhs: GitRefItem) bool {
            const lr = refKindRank(lhs.kind);
            const rr = refKindRank(rhs.kind);
            if (lr != rr) return lr < rr;
            return std.mem.order(u8, lhs.name, rhs.name) == .lt;
        }
    }.lessThan);
    return out.toOwnedSlice(a);
}

fn appendRefsJson(rb: *shared.json_raw.RawBuilder, a: Allocator, refs: []const GitRefItem) !void {
    try rb.beginArray(a);
    var first = true;
    for (refs) |r| {
        if (!first) try rb.appendByte(a, ',') else first = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "name", r.name);
        try rb.fieldString(a, &f, "kind", r.kind);
        if (r.current) try rb.fieldBool(a, &f, "current", true);
        try rb.endObject(a);
    }
    try rb.endArray(a);
}

fn parseUpstreamTrack(track_in: []const u8) struct { ahead: i64, behind: i64 } {
    var track = std.mem.trim(u8, track_in, " \t\r\n");
    if (track.len >= 2 and track[0] == '[' and track[track.len - 1] == ']') {
        track = track[1 .. track.len - 1];
    }
    if (track.len == 0 or std.mem.eql(u8, track, "gone")) return .{ .ahead = 0, .behind = 0 };
    var ahead: i64 = 0;
    var behind: i64 = 0;
    var it = std.mem.splitScalar(u8, track, ',');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (std.mem.startsWith(u8, part, "ahead ")) {
            ahead = std.fmt.parseInt(i64, std.mem.trim(u8, part["ahead ".len..], " \t"), 10) catch 0;
        } else if (std.mem.startsWith(u8, part, "behind ")) {
            behind = std.fmt.parseInt(i64, std.mem.trim(u8, part["behind ".len..], " \t"), 10) catch 0;
        }
    }
    return .{ .ahead = ahead, .behind = behind };
}

const GitBranchEntry = struct {
    name: []u8,
    current: bool = false,
    remote: bool = false,
    upstream: []u8 = &.{},
    commit: []u8 = &.{},
    worktree: []u8 = &.{},

    fn deinit(self: *GitBranchEntry, a: Allocator) void {
        a.free(self.name);
        if (self.upstream.len > 0) a.free(self.upstream);
        if (self.commit.len > 0) a.free(self.commit);
        if (self.worktree.len > 0) a.free(self.worktree);
    }
};

const RefInventory = struct {
    branches: []GitBranchEntry = &.{},
    current_branch: []u8 = &.{},
    head_hash: []u8 = &.{},
    upstream: []u8 = &.{},
    ahead: i64 = 0,
    behind: i64 = 0,

    fn deinit(self: *RefInventory, a: Allocator) void {
        for (self.branches) |*b| b.deinit(a);
        if (self.branches.len > 0) a.free(self.branches);
        if (self.current_branch.len > 0) a.free(self.current_branch);
        if (self.head_hash.len > 0) a.free(self.head_hash);
        if (self.upstream.len > 0) a.free(self.upstream);
        self.* = .{};
    }
};

fn collectOtherWorktreeBranchesAlloc(a: Allocator, dir: []const u8) std.StringHashMapUnmanaged([]u8) {
    var map: std.StringHashMapUnmanaged([]u8) = .empty;
    const cur_real: [:0]u8 = std.Io.Dir.cwd().realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), dir, a) catch (a.dupeSentinel(u8, dir, 0) catch return map);
    defer a.free(cur_real);
    const out = runCommand(a, dir, &.{ "git", "worktree", "list", "--porcelain" }) catch return map;
    defer out.deinit(a);
    if (out.exit_code != 0) return map;

    var wt_path: []const u8 = "";
    var lines = std.mem.splitScalar(u8, out.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "worktree ")) {
            wt_path = std.mem.trim(u8, line["worktree ".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "branch refs/heads/")) {
            const br = std.mem.trim(u8, line["branch refs/heads/".len..], " \t");
            if (br.len > 0 and wt_path.len > 0) {
                const wt_real: [:0]u8 = std.Io.Dir.cwd().realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), wt_path, a) catch (a.dupeSentinel(u8, wt_path, 0) catch continue);
                const same = std.mem.eql(u8, wt_real, cur_real);
                a.free(wt_real);
                if (!same) {
                    const k = a.dupe(u8, br) catch continue;
                    const v = a.dupe(u8, wt_path) catch {
                        a.free(k);
                        continue;
                    };
                    if (map.fetchPut(a, k, v) catch null) |old| {
                        a.free(old.key);
                        a.free(old.value);
                    }
                }
            }
        } else if (line.len == 0) {
            wt_path = "";
        }
    }
    return map;
}

fn freeStringMap(a: Allocator, map: *std.StringHashMapUnmanaged([]u8)) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        a.free(kv.key_ptr.*);
        a.free(kv.value_ptr.*);
    }
    map.deinit(a);
}

fn queryRefInventoryAlloc(a: Allocator, dir: []const u8, include_worktrees: bool) !RefInventory {
    const out = try runCommand(a, dir, &.{
        "git",
        "for-each-ref",
        "--sort=-committerdate",
        "--format=%(refname)%09%(refname:short)%09%(upstream:short)%09%(upstream:track)%09%(objectname:short)%09%(objectname)%09%(HEAD)",
        "refs/heads",
        "refs/remotes",
    });
    defer out.deinit(a);
    if (out.exit_code != 0) {
        if (containsAsciiIgnoreCase(out.stderr, "not a git repository")) return error.NotAGitRepo;
        return error.GitFailed;
    }

    var other_wt: std.StringHashMapUnmanaged([]u8) = if (include_worktrees)
        collectOtherWorktreeBranchesAlloc(a, dir)
    else
        .empty;
    defer freeStringMap(a, &other_wt);

    var inv: RefInventory = .{};
    errdefer inv.deinit(a);
    var locals: std.ArrayList(GitBranchEntry) = .empty;
    defer {
        for (locals.items) |*b| b.deinit(a);
        locals.deinit(a);
    }
    var remotes: std.ArrayList(GitBranchEntry) = .empty;
    defer {
        for (remotes.items) |*b| b.deinit(a);
        remotes.deinit(a);
    }
    var local_set: std.StringHashMapUnmanaged(void) = .empty;
    defer local_set.deinit(a);

    var lines = std.mem.splitScalar(u8, out.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        const full_ref = std.mem.trim(u8, cols.next() orelse continue, " \t");
        const short_name = std.mem.trim(u8, cols.next() orelse continue, " \t");
        const upstream = std.mem.trim(u8, cols.next() orelse "", " \t");
        const track = std.mem.trim(u8, cols.next() orelse "", " \t");
        const short_sha = std.mem.trim(u8, cols.next() orelse "", " \t");
        const full_sha = std.mem.trim(u8, cols.next() orelse "", " \t");
        const head_mark = std.mem.trim(u8, cols.next() orelse "", " \t");
        if (short_name.len == 0) continue;

        if (std.mem.startsWith(u8, full_ref, "refs/heads/")) {
            const is_cur = std.mem.eql(u8, head_mark, "*");
            if (is_cur) {
                if (inv.current_branch.len > 0) a.free(inv.current_branch);
                inv.current_branch = try a.dupe(u8, short_name);
                if (inv.head_hash.len > 0) a.free(inv.head_hash);
                inv.head_hash = if (full_sha.len > 0) try a.dupe(u8, full_sha) else &.{};
                if (inv.upstream.len > 0) a.free(inv.upstream);
                inv.upstream = if (upstream.len > 0) try a.dupe(u8, upstream) else &.{};
                const trk = parseUpstreamTrack(track);
                inv.ahead = trk.ahead;
                inv.behind = trk.behind;
            }
            const name_dup = try a.dupe(u8, short_name);
            errdefer a.free(name_dup);
            try local_set.put(a, name_dup, {});
            const wt = other_wt.get(short_name);
            try locals.append(a, .{
                .name = name_dup,
                .current = is_cur,
                .remote = false,
                .upstream = if (upstream.len > 0) try a.dupe(u8, upstream) else &.{},
                .commit = if (short_sha.len > 0) try a.dupe(u8, short_sha) else &.{},
                .worktree = if (wt) |w| try a.dupe(u8, w) else &.{},
            });
        } else if (std.mem.startsWith(u8, full_ref, "refs/remotes/")) {
            if (std.mem.endsWith(u8, short_name, "/HEAD") or std.mem.indexOfScalar(u8, short_name, '/') == null) continue;
            try remotes.append(a, .{
                .name = try a.dupe(u8, short_name),
                .current = false,
                .remote = true,
                .commit = if (short_sha.len > 0) try a.dupe(u8, short_sha) else &.{},
            });
        }
    }

    var ordered: std.ArrayList(GitBranchEntry) = .empty;
    errdefer {
        for (ordered.items) |*b| b.deinit(a);
        ordered.deinit(a);
    }
    // Pin active local branch first, then remaining locals, then unshadowed remote branches.
    for (locals.items) |*b| {
        if (b.current) {
            try ordered.append(a, b.*);
            b.* = .{ .name = &.{} };
        }
    }
    for (locals.items) |*b| {
        if (b.name.len > 0) {
            try ordered.append(a, b.*);
            b.* = .{ .name = &.{} };
        }
    }
    for (remotes.items) |*b| {
        if (std.mem.indexOfScalar(u8, b.name, '/')) |slash| {
            const bare = b.name[slash + 1 ..];
            if (local_set.contains(bare)) continue;
        }
        try ordered.append(a, b.*);
        b.* = .{ .name = &.{} };
    }
    inv.branches = try ordered.toOwnedSlice(a);
    return inv;
}

fn appendBranchesJson(rb: *shared.json_raw.RawBuilder, a: Allocator, branches: []const GitBranchEntry) !void {
    try rb.beginArray(a);
    var af = true;
    for (branches) |b| {
        if (!af) try rb.appendByte(a, ',') else af = false;
        var bf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &bf, "name", b.name);
        try rb.fieldBool(a, &bf, "current", b.current);
        try rb.fieldBool(a, &bf, "remote", b.remote);
        if (b.upstream.len > 0) try rb.fieldString(a, &bf, "upstream", b.upstream);
        if (b.commit.len > 0) try rb.fieldString(a, &bf, "commit", b.commit);
        if (b.worktree.len > 0) try rb.fieldString(a, &bf, "worktree", b.worktree);
        try rb.endObject(a);
    }
    try rb.endArray(a);
}

const HeadState = struct {
    branch: []u8 = &.{},
    commit: []u8 = &.{},
    detached: bool = false,

    fn deinit(self: *HeadState, a: Allocator) void {
        if (self.branch.len > 0) a.free(self.branch);
        if (self.commit.len > 0) a.free(self.commit);
        self.* = .{};
    }
};

fn queryHeadStateAlloc(a: Allocator, dir: []const u8) !HeadState {
    const out = try runCommand(a, dir, &.{ "git", "rev-parse", "HEAD", "--abbrev-ref", "HEAD" });
    defer out.deinit(a);
    if (out.exit_code != 0) {
        if (runCommand(a, dir, &.{ "git", "symbolic-ref", "--short", "HEAD" })) |sym| {
            defer sym.deinit(a);
            if (sym.exit_code == 0) {
                return .{ .branch = try a.dupe(u8, std.mem.trim(u8, sym.stdout, " \t\r\n")) };
            }
        } else |_| {}
        return error.GitFailed;
    }
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.stdout, "\r\n"), '\n');
    const sha = std.mem.trim(u8, lines.next() orelse "", " \t\r");
    const abbr = std.mem.trim(u8, lines.next() orelse "", " \t\r");
    if (std.mem.eql(u8, abbr, "HEAD")) {
        return .{
            .branch = try a.dupe(u8, sha[0..@min(7, sha.len)]),
            .commit = try a.dupe(u8, sha),
            .detached = true,
        };
    }
    return .{
        .branch = try a.dupe(u8, abbr),
        .commit = try a.dupe(u8, sha),
        .detached = false,
    };
}

/// Git branches JSON matching `p.GitBranchesResult` (local + unshadowed remote branches + worktree flags).
pub fn gitBranchesJsonAlloc(a: Allocator, dir: []const u8) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, "{\"dir\":\"\",\"current\":\"\",\"detached\":false,\"commit\":\"\",\"branches\":[]}");
    var inv = queryRefInventoryAlloc(a, dir, true) catch {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "dir", dir);
        try rb.fieldString(a, &f, "current", "");
        try rb.fieldBool(a, &f, "detached", false);
        try rb.fieldString(a, &f, "commit", "");
        try rb.fieldRaw(a, &f, "branches", "[]");
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    };
    defer inv.deinit(a);

    var head_st: HeadState = .{};
    defer head_st.deinit(a);
    var cur_br: []const u8 = inv.current_branch;
    var head_sha: []const u8 = inv.head_hash;
    var detached = false;
    if (head_sha.len == 0) {
        if (queryHeadStateAlloc(a, dir)) |hs| {
            head_st = hs;
            cur_br = head_st.branch;
            head_sha = head_st.commit;
            detached = head_st.detached;
        } else |_| {}
    }

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "dir", dir);
    try rb.fieldString(a, &f, "current", cur_br);
    try rb.fieldBool(a, &f, "detached", detached);
    try rb.fieldString(a, &f, "commit", head_sha);
    try rb.fieldKey(a, &f, "branches");
    try appendBranchesJson(&rb, a, inv.branches);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Full Git log JSON matching Kephal Go `workspace.ListLog` / `p.GitLogResult` 1:1.
pub fn gitLogJsonAlloc(a: Allocator, dir: []const u8, opts: GitLogOptions) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, "{\"dir\":\"\",\"is_git\":false,\"commits\":[],\"branches\":[]}");

    const branch = std.mem.trim(u8, opts.branch, " \t\r\n");
    const query = std.mem.trim(u8, opts.query, " \t\r\n");
    if (branch.len > 0 and !std.mem.eql(u8, branch, "--all") and !std.mem.eql(u8, branch, "HEAD") and !isSafeGitRevision(branch)) {
        return error.InvalidBranchFilter;
    }

    const limit: usize = @max(1, @min(if (opts.limit == 0) @as(usize, 120) else opts.limit, 500));
    const skip: usize = opts.skip;

    var inv = queryRefInventoryAlloc(a, dir, opts.include_branches) catch |err| switch (err) {
        error.NotAGitRepo => {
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
        },
        else => RefInventory{},
    };
    defer inv.deinit(a);

    var head_st: HeadState = .{};
    defer head_st.deinit(a);
    var cur_br: []const u8 = inv.current_branch;
    var head_sha: []const u8 = inv.head_hash;
    var detached = false;
    if (head_sha.len == 0) {
        if (queryHeadStateAlloc(a, dir)) |hs| {
            head_st = hs;
            if (cur_br.len == 0) cur_br = head_st.branch;
            head_sha = head_st.commit;
            detached = head_st.detached;
        } else |_| {}
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{
        "git",
        "log",
        "--date-order",
        "--decorate=full",
        "--format=%x1e%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s%x1f%D",
    });
    if (opts.first_parent) try argv.append(a, "--first-parent");

    var max_buf: [32]u8 = undefined;
    var skip_buf: [32]u8 = undefined;
    if (query.len == 0) {
        try argv.append(a, try std.fmt.bufPrint(&max_buf, "--max-count={d}", .{limit + 1}));
        if (skip > 0) try argv.append(a, try std.fmt.bufPrint(&skip_buf, "--skip={d}", .{skip}));
    } else {
        const scan_limit = @max(@as(usize, 2500), skip + limit + 250);
        try argv.append(a, try std.fmt.bufPrint(&max_buf, "--max-count={d}", .{scan_limit}));
    }

    const is_all = branch.len == 0 or std.mem.eql(u8, branch, "--all");
    if (is_all) {
        try argv.appendSlice(a, &.{ "--branches", "--remotes", "--tags" });
        if (head_sha.len > 0) try argv.append(a, "HEAD");
    } else if (std.mem.eql(u8, branch, "HEAD")) {
        try argv.append(a, "HEAD");
    } else {
        try argv.append(a, branch);
    }
    try argv.append(a, "--");

    const out = runCommand(a, dir, argv.items) catch {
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
    defer out.deinit(a);

    if (out.exit_code != 0 and containsAsciiIgnoreCase(out.stderr, "not a git repository")) {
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
    }

    const ParsedCommit = struct {
        hash: []const u8,
        short_hash: []const u8,
        parents: []const u8,
        author_name: []const u8,
        author_email: []const u8,
        author_unix: i64,
        subject: []const u8,
        refs: []GitRefItem,
        is_head: bool,
    };
    var commits: std.ArrayList(ParsedCommit) = .empty;
    defer {
        for (commits.items) |cm| if (cm.refs.len > 0) a.free(cm.refs);
        commits.deinit(a);
    }

    if (out.exit_code == 0) {
        var recs = std.mem.splitScalar(u8, out.stdout, 0x1e);
        while (recs.next()) |raw_rec| {
            const rec = std.mem.trim(u8, raw_rec, "\r\n");
            if (rec.len == 0) continue;
            var cols = std.mem.splitScalar(u8, rec, 0x1f);
            const hash = std.mem.trim(u8, cols.next() orelse continue, " \t\r\n");
            if (hash.len == 0) continue;
            const short_hash = std.mem.trim(u8, cols.next() orelse "", " \t\r\n");
            const parents_str = cols.next() orelse "";
            const author_name = cols.next() orelse "";
            const author_email = cols.next() orelse "";
            const author_unix = std.fmt.parseInt(i64, std.mem.trim(u8, cols.next() orelse "0", " \t\r\n"), 10) catch 0;
            const subject = cols.next() orelse "";
            const deco_raw = cols.next() orelse "";
            const refs = try parseGitDecorationsAlloc(a, deco_raw);
            var is_head = head_sha.len > 0 and std.mem.eql(u8, hash, head_sha);
            if (!is_head) {
                for (refs) |r| if (std.mem.eql(u8, r.kind, "head")) {
                    is_head = true;
                    break;
                };
            }
            if (query.len > 0) {
                var matched = containsAsciiIgnoreCase(subject, query) or
                    containsAsciiIgnoreCase(author_name, query) or
                    containsAsciiIgnoreCase(author_email, query) or
                    (hash.len >= query.len and std.ascii.eqlIgnoreCase(hash[0..query.len], query)) or
                    containsAsciiIgnoreCase(short_hash, query);
                if (!matched) {
                    for (refs) |r| {
                        if (containsAsciiIgnoreCase(r.name, query)) {
                            matched = true;
                            break;
                        }
                    }
                }
                if (!matched) {
                    if (refs.len > 0) a.free(refs);
                    continue;
                }
            }
            try commits.append(a, .{
                .hash = hash,
                .short_hash = short_hash,
                .parents = parents_str,
                .author_name = author_name,
                .author_email = author_email,
                .author_unix = author_unix,
                .subject = subject,
                .refs = refs,
                .is_head = is_head,
            });
        }
    }

    var page: []const ParsedCommit = commits.items;
    var has_more = false;
    if (query.len > 0) {
        if (skip >= page.len) {
            page = &.{};
        } else {
            page = page[skip..];
            if (page.len > limit) {
                has_more = true;
                page = page[0..limit];
            }
        }
    } else if (page.len > limit) {
        has_more = true;
        page = page[0..limit];
    }

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var rf = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &rf, "dir", dir);
    try rb.fieldBool(a, &rf, "is_git", true);
    if (cur_br.len > 0) try rb.fieldString(a, &rf, "current_branch", cur_br);
    if (head_sha.len > 0) try rb.fieldString(a, &rf, "head_hash", head_sha);
    if (detached) try rb.fieldBool(a, &rf, "detached", true);
    if (inv.upstream.len > 0) try rb.fieldString(a, &rf, "upstream", inv.upstream);
    if (inv.ahead > 0) try rb.fieldInt(a, &rf, "ahead", inv.ahead);
    if (inv.behind > 0) try rb.fieldInt(a, &rf, "behind", inv.behind);
    if (branch.len > 0) try rb.fieldString(a, &rf, "branch_filter", branch);
    try rb.fieldKey(a, &rf, "commits");
    try rb.beginArray(a);
    var af = true;
    for (page) |cm| {
        if (!af) try rb.appendByte(a, ',') else af = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "hash", cm.hash);
        try rb.fieldString(a, &f, "short_hash", cm.short_hash);
        try rb.fieldKey(a, &f, "parents");
        try rb.beginArray(a);
        var pf = true;
        var pit = std.mem.tokenizeScalar(u8, cm.parents, ' ');
        while (pit.next()) |par| {
            if (!pf) try rb.appendByte(a, ',') else pf = false;
            try rb.appendQuoted(a, par);
        }
        try rb.endArray(a);
        try rb.fieldString(a, &f, "author_name", cm.author_name);
        if (cm.author_email.len > 0) try rb.fieldString(a, &f, "author_email", cm.author_email);
        try rb.fieldInt(a, &f, "author_unix", cm.author_unix);
        try rb.fieldString(a, &f, "subject", cm.subject);
        if (cm.refs.len > 0) {
            try rb.fieldKey(a, &f, "refs");
            try appendRefsJson(&rb, a, cm.refs);
        }
        if (cm.is_head) try rb.fieldBool(a, &f, "is_head", true);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    if (has_more) try rb.fieldBool(a, &rf, "has_more", true);
    if (opts.include_branches) {
        try rb.fieldKey(a, &rf, "branches");
        try appendBranchesJson(&rb, a, inv.branches);
    } else {
        try rb.fieldRaw(a, &rf, "branches", "[]");
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Full commit metadata + changed files (`git.commit.detail`), matching Go `workspace.InspectCommit` 1:1.
pub fn gitCommitDetailJsonAlloc(a: Allocator, dir: []const u8, hash_in: []const u8) ![]u8 {
    const hash = std.mem.trim(u8, hash_in, " \t\r\n");
    if (dir.len == 0 or !isSafeGitRevision(hash)) return error.InvalidCommitRevision;

    const meta = try runCommand(a, dir, &.{
        "git",
        "show",
        "--no-patch",
        "--decorate=full",
        "--format=%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%cn%x1f%ct%x1f%s%x1f%b%x1f%D",
        hash,
        "--",
    });
    defer meta.deinit(a);
    if (meta.exit_code != 0) return error.GitFailed;

    var cols = std.mem.splitScalar(u8, std.mem.trimEnd(u8, meta.stdout, "\r\n"), 0x1f);
    const full_hash = std.mem.trim(u8, cols.next() orelse return error.GitFailed, " \t\r\n");
    const short_hash = std.mem.trim(u8, cols.next() orelse "", " \t\r\n");
    const parents_str = cols.next() orelse "";
    const author_name = cols.next() orelse "";
    const author_email = cols.next() orelse "";
    const author_unix = std.fmt.parseInt(i64, std.mem.trim(u8, cols.next() orelse "0", " \t\r\n"), 10) catch 0;
    const committer_name = cols.next() orelse "";
    const committer_unix = std.fmt.parseInt(i64, std.mem.trim(u8, cols.next() orelse "0", " \t\r\n"), 10) catch 0;
    const subject = cols.next() orelse "";
    const body = std.mem.trim(u8, cols.next() orelse "", " \t\r\n");
    const deco_raw = cols.next() orelse "";
    const refs = try parseGitDecorationsAlloc(a, deco_raw);
    defer if (refs.len > 0) a.free(refs);

    var first_parent: []const u8 = "";
    {
        var pit = std.mem.tokenizeScalar(u8, parents_str, ' ');
        if (pit.next()) |p0| first_parent = p0;
    }

    const status_out = if (first_parent.len > 0)
        try runCommand(a, dir, &.{ "git", "diff", "-M", "--name-status", "-z", first_parent, full_hash })
    else
        try runCommand(a, dir, &.{ "git", "diff-tree", "--no-commit-id", "-r", "--root", "-M", "--name-status", "-z", full_hash });
    defer status_out.deinit(a);

    const numstat_out = if (first_parent.len > 0)
        runCommand(a, dir, &.{ "git", "diff", "-M", "--numstat", "-z", first_parent, full_hash }) catch null
    else
        runCommand(a, dir, &.{ "git", "diff-tree", "--no-commit-id", "-r", "--root", "-M", "--numstat", "-z", full_hash }) catch null;
    defer if (numstat_out) |ns| ns.deinit(a);

    const Stat = struct { added: i64 = 0, removed: i64 = 0, binary: bool = false };
    var stats: std.StringHashMapUnmanaged(Stat) = .empty;
    defer stats.deinit(a);
    if (numstat_out) |ns| if (ns.exit_code == 0) {
        var toks: std.ArrayList([]const u8) = .empty;
        defer toks.deinit(a);
        var tit = std.mem.splitScalar(u8, ns.stdout, 0);
        while (tit.next()) |tk| try toks.append(a, tk);
        var i: usize = 0;
        while (i < toks.items.len) : (i += 1) {
            const tok = toks.items[i];
            if (tok.len == 0) continue;
            var parts = std.mem.splitScalar(u8, tok, '\t');
            const p0 = parts.next() orelse continue;
            const p1 = parts.next() orelse continue;
            var p2 = parts.rest();
            var st: Stat = .{};
            if (std.mem.eql(u8, p0, "-") and std.mem.eql(u8, p1, "-")) {
                st.binary = true;
            } else {
                st.added = std.fmt.parseInt(i64, p0, 10) catch 0;
                st.removed = std.fmt.parseInt(i64, p1, 10) catch 0;
            }
            if (p2.len == 0 and i + 2 < toks.items.len) {
                p2 = toks.items[i + 2];
                i += 2;
            }
            if (p2.len > 0) try stats.put(a, p2, st);
        }
    };

    const CommitFile = struct {
        path: []const u8,
        old_path: []const u8 = "",
        status: []const u8,
        added: i64 = 0,
        removed: i64 = 0,
        binary: bool = false,
    };
    var files: std.ArrayList(CommitFile) = .empty;
    defer files.deinit(a);
    var total_added: i64 = 0;
    var total_removed: i64 = 0;

    if (status_out.exit_code == 0) {
        var toks: std.ArrayList([]const u8) = .empty;
        defer toks.deinit(a);
        var tit = std.mem.splitScalar(u8, status_out.stdout, 0);
        while (tit.next()) |tk| try toks.append(a, tk);
        var i: usize = 0;
        while (i < toks.items.len) {
            const st_tok = std.mem.trim(u8, toks.items[i], " \t\r\n");
            if (st_tok.len == 0) {
                i += 1;
                continue;
            }
            const code = st_tok[0..1];
            if ((code[0] == 'R' or code[0] == 'C') and i + 2 < toks.items.len) {
                const old_p = toks.items[i + 1];
                const new_p = toks.items[i + 2];
                const s_entry = stats.get(new_p) orelse Stat{};
                total_added += s_entry.added;
                total_removed += s_entry.removed;
                try files.append(a, .{
                    .path = new_p,
                    .old_path = old_p,
                    .status = code,
                    .added = s_entry.added,
                    .removed = s_entry.removed,
                    .binary = s_entry.binary,
                });
                i += 3;
            } else if (i + 1 < toks.items.len) {
                const p_tok = toks.items[i + 1];
                const s_entry = stats.get(p_tok) orelse Stat{};
                total_added += s_entry.added;
                total_removed += s_entry.removed;
                try files.append(a, .{
                    .path = p_tok,
                    .status = code,
                    .added = s_entry.added,
                    .removed = s_entry.removed,
                    .binary = s_entry.binary,
                });
                i += 2;
            } else {
                break;
            }
        }
    }

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "hash", full_hash);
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
    if (author_email.len > 0) try rb.fieldString(a, &f, "author_email", author_email);
    try rb.fieldInt(a, &f, "author_unix", author_unix);
    if (committer_name.len > 0) try rb.fieldString(a, &f, "committer_name", committer_name);
    if (committer_unix > 0) try rb.fieldInt(a, &f, "committer_unix", committer_unix);
    try rb.fieldString(a, &f, "subject", subject);
    if (body.len > 0) try rb.fieldString(a, &f, "body", body);
    if (refs.len > 0) {
        try rb.fieldKey(a, &f, "refs");
        try appendRefsJson(&rb, a, refs);
    }
    try rb.fieldKey(a, &f, "files");
    try rb.beginArray(a);
    var ff = true;
    for (files.items) |cf| {
        if (!ff) try rb.appendByte(a, ',') else ff = false;
        var cff = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &cff, "path", cf.path);
        if (cf.old_path.len > 0) try rb.fieldString(a, &cff, "old_path", cf.old_path);
        try rb.fieldString(a, &cff, "status", cf.status);
        if (cf.added > 0) try rb.fieldInt(a, &cff, "added", cf.added);
        if (cf.removed > 0) try rb.fieldInt(a, &cff, "removed", cf.removed);
        if (cf.binary) try rb.fieldBool(a, &cff, "binary", true);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    if (total_added > 0) try rb.fieldInt(a, &f, "total_added", total_added);
    if (total_removed > 0) try rb.fieldInt(a, &f, "total_removed", total_removed);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Before/after diff of a single file within a commit (`git.commit.diff`), matching `p.FileDiff`.
pub fn gitCommitDiffJsonAlloc(a: Allocator, dir: []const u8, hash_in: []const u8, path_in: []const u8, old_path_in: []const u8) ![]u8 {
    const hash = std.mem.trim(u8, hash_in, " \t\r\n");
    const path = std.mem.trim(u8, path_in, " \t\r\n");
    const old_path = std.mem.trim(u8, old_path_in, " \t\r\n");
    if (dir.len == 0 or path.len == 0 or !isSafeGitRevision(hash) or path[0] == '-' or (old_path.len > 0 and old_path[0] == '-')) {
        return error.InvalidParams;
    }

    var parent_hash: []u8 = &.{};
    defer if (parent_hash.len > 0) a.free(parent_hash);
    if (runCommand(a, dir, &.{ "git", "rev-list", "--parents", "-n", "1", hash })) |par| {
        defer par.deinit(a);
        if (par.exit_code == 0) {
            var it = std.mem.tokenizeAny(u8, par.stdout, " \t\r\n");
            _ = it.next(); // commit itself
            if (it.next()) |p0| parent_hash = try a.dupe(u8, p0);
        }
    } else |_| {}

    var before: []u8 = &.{};
    defer if (before.len > 0) a.free(before);
    if (parent_hash.len > 0) {
        const prev_path = if (old_path.len > 0) old_path else path;
        const spec = try std.fmt.allocPrint(a, "{s}:{s}", .{ parent_hash, prev_path });
        defer a.free(spec);
        if (runCommand(a, dir, &.{ "git", "show", spec })) |res| {
            defer res.deinit(a);
            if (res.exit_code == 0) before = try a.dupe(u8, res.stdout);
        } else |_| {}
    }

    var after: []u8 = &.{};
    defer if (after.len > 0) a.free(after);
    {
        const spec = try std.fmt.allocPrint(a, "{s}:{s}", .{ hash, path });
        defer a.free(spec);
        if (runCommand(a, dir, &.{ "git", "show", spec })) |res| {
            defer res.deinit(a);
            if (res.exit_code == 0) after = try a.dupe(u8, res.stdout);
        } else |_| {}
    }

    const binary = (std.mem.indexOfScalar(u8, before, 0) != null) or (std.mem.indexOfScalar(u8, after, 0) != null);
    const status = if (old_path.len > 0 and !std.mem.eql(u8, old_path, path))
        "R"
    else if (before.len == 0 and after.len > 0)
        "A"
    else if (before.len > 0 and after.len == 0)
        "D"
    else
        "M";

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "Path", path);
    try rb.fieldString(a, &f, "Before", if (binary) "" else before);
    try rb.fieldString(a, &f, "After", if (binary) "" else after);
    try rb.fieldString(a, &f, "Status", status);
    try rb.fieldBool(a, &f, "Binary", binary);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Switch, track, or create a Git branch (`git.checkout`), matching Go `CheckoutBranchAt`.
pub fn gitCheckoutJsonAlloc(a: Allocator, dir: []const u8, branch_in: []const u8, start_point_in: []const u8, create: bool, remote: bool) ![]u8 {
    const branch = std.mem.trim(u8, branch_in, " \t\r\n");
    const start_point = std.mem.trim(u8, start_point_in, " \t\r\n");
    if (dir.len == 0 or !isSafeGitRevision(branch)) return error.InvalidBranchName;
    if (start_point.len > 0 and !isSafeGitRevision(start_point)) return error.InvalidStartPoint;

    if (create) {
        const chk = try runCommand(a, dir, &.{ "git", "check-ref-format", "--branch", branch });
        defer chk.deinit(a);
        if (chk.exit_code != 0) return error.InvalidBranchName;
        const out = if (start_point.len > 0)
            try runCommand(a, dir, &.{ "git", "checkout", "-b", branch, start_point })
        else
            try runCommand(a, dir, &.{ "git", "checkout", "-b", branch });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitCheckoutFailed;
    } else if (remote) {
        const slash = std.mem.indexOfScalar(u8, branch, '/') orelse return error.InvalidBranchName;
        const bare = branch[slash + 1 ..];
        if (bare.len == 0) return error.InvalidBranchName;
        const ref_full = try std.fmt.allocPrint(a, "refs/heads/{s}", .{bare});
        defer a.free(ref_full);
        const verify = try runCommand(a, dir, &.{ "git", "show-ref", "--verify", "--quiet", ref_full });
        defer verify.deinit(a);
        const out = if (verify.exit_code == 0)
            try runCommand(a, dir, &.{ "git", "checkout", bare })
        else
            try runCommand(a, dir, &.{ "git", "checkout", "--track", branch });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitCheckoutFailed;
    } else {
        const out = try runCommand(a, dir, &.{ "git", "checkout", branch });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitCheckoutFailed;
    }

    var hs = try queryHeadStateAlloc(a, dir);
    defer hs.deinit(a);
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "dir", dir);
    try rb.fieldString(a, &f, "branch", hs.branch);
    try rb.fieldString(a, &f, "commit", hs.commit);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn formatActionResultAlloc(a: Allocator, dir: []const u8, summary: []const u8) ![]u8 {
    var hs = queryHeadStateAlloc(a, dir) catch HeadState{};
    defer hs.deinit(a);
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "dir", dir);
    try rb.fieldString(a, &f, "branch", hs.branch);
    try rb.fieldString(a, &f, "commit", hs.commit);
    if (hs.detached) try rb.fieldBool(a, &f, "detached", true);
    if (summary.len > 0) try rb.fieldString(a, &f, "summary", summary);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Executes JetBrains git4idea-style repository, branch, and commit actions (`git.action` / `git.sync`).
pub fn gitActionJsonAlloc(a: Allocator, dir: []const u8, opts: GitActionOptions) ![]u8 {
    if (dir.len == 0) return error.InvalidParams;
    const action = std.mem.trim(u8, opts.action, " \t\r\n");
    const target = std.mem.trim(u8, opts.target, " \t\r\n");
    const new_name = std.mem.trim(u8, opts.new_name, " \t\r\n");
    const mode = std.mem.trim(u8, opts.mode, " \t\r\n");
    const message = std.mem.trim(u8, opts.message, " \t\r\n");
    const rel_path = std.mem.trim(u8, opts.path, " \t\r\n");

    if (std.ascii.eqlIgnoreCase(action, "fetch")) {
        const out = try runCommand(a, dir, &.{ "git", "fetch", "--all", "--prune" });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        return formatActionResultAlloc(a, dir, "Fetched all remotes");
    }
    if (std.ascii.eqlIgnoreCase(action, "pull")) {
        const out = try runCommand(a, dir, &.{ "git", "pull" });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        return formatActionResultAlloc(a, dir, "Pulled latest changes");
    }
    if (std.ascii.eqlIgnoreCase(action, "push")) {
        var hs = try queryHeadStateAlloc(a, dir);
        defer hs.deinit(a);
        if (hs.detached) return error.DetachedHead;
        const up = try runCommand(a, dir, &.{ "git", "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}" });
        defer up.deinit(a);
        if (up.exit_code == 0) {
            const out = try runCommand(a, dir, &.{ "git", "push" });
            defer out.deinit(a);
            if (out.exit_code != 0) return error.GitActionFailed;
        } else {
            var remote_name: []const u8 = "origin";
            var rem_buf: []u8 = &.{};
            defer if (rem_buf.len > 0) a.free(rem_buf);
            if (runCommand(a, dir, &.{ "git", "remote" })) |rem| {
                defer rem.deinit(a);
                var it = std.mem.tokenizeAny(u8, rem.stdout, " \t\r\n");
                var first: ?[]const u8 = null;
                var has_origin = false;
                while (it.next()) |r| {
                    if (first == null) first = r;
                    if (std.mem.eql(u8, r, "origin")) has_origin = true;
                }
                if (first == null) return error.NoGitRemote;
                if (!has_origin) {
                    rem_buf = try a.dupe(u8, first.?);
                    remote_name = rem_buf;
                }
            } else |_| {}
            const out = try runCommand(a, dir, &.{ "git", "push", "-u", remote_name, hs.branch });
            defer out.deinit(a);
            if (out.exit_code != 0) return error.GitActionFailed;
        }
        const msg = try std.fmt.allocPrint(a, "Pushed {s}", .{hs.branch});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "merge")) {
        if (!isSafeGitRevision(target)) return error.InvalidParams;
        const out = try runCommand(a, dir, &.{ "git", "merge", target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Merged {s}", .{target});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "rebase")) {
        if (!isSafeGitRevision(target)) return error.InvalidParams;
        const out = try runCommand(a, dir, &.{ "git", "rebase", target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Rebased onto {s}", .{target});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "rename_branch")) {
        if (!isSafeGitRevision(target) or !isSafeGitRevision(new_name)) return error.InvalidParams;
        const chk = try runCommand(a, dir, &.{ "git", "check-ref-format", "--branch", new_name });
        defer chk.deinit(a);
        if (chk.exit_code != 0) return error.InvalidBranchName;
        const out = try runCommand(a, dir, &.{ "git", "branch", "-m", target, new_name });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Renamed branch to {s}", .{new_name});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "delete_branch")) {
        if (!isSafeGitRevision(target)) return error.InvalidParams;
        const flag: []const u8 = if (opts.force) "-D" else "-d";
        const out = try runCommand(a, dir, &.{ "git", "branch", flag, target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Deleted branch {s}", .{target});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "checkout_commit")) {
        if (!isSafeGitRevision(target)) return error.InvalidParams;
        const out = try runCommand(a, dir, &.{ "git", "checkout", "--detach", target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Checked out {s}", .{target[0..@min(7, target.len)]});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "cherry_pick")) {
        if (!isSafeGitRevision(target)) return error.InvalidParams;
        var is_merge = false;
        if (runCommand(a, dir, &.{ "git", "rev-list", "--parents", "-n", "1", target })) |par| {
            defer par.deinit(a);
            var it = std.mem.tokenizeAny(u8, par.stdout, " \t\r\n");
            var cnt: usize = 0;
            while (it.next() != null) cnt += 1;
            is_merge = cnt > 2;
        } else |_| {}
        const out = if (is_merge)
            try runCommand(a, dir, &.{ "git", "cherry-pick", "-m", "1", target })
        else
            try runCommand(a, dir, &.{ "git", "cherry-pick", target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Cherry-picked {s}", .{target[0..@min(7, target.len)]});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "revert")) {
        if (!isSafeGitRevision(target)) return error.InvalidParams;
        var is_merge = false;
        if (runCommand(a, dir, &.{ "git", "rev-list", "--parents", "-n", "1", target })) |par| {
            defer par.deinit(a);
            var it = std.mem.tokenizeAny(u8, par.stdout, " \t\r\n");
            var cnt: usize = 0;
            while (it.next() != null) cnt += 1;
            is_merge = cnt > 2;
        } else |_| {}
        const out = if (is_merge)
            try runCommand(a, dir, &.{ "git", "revert", "--no-edit", "-m", "1", target })
        else
            try runCommand(a, dir, &.{ "git", "revert", "--no-edit", target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Reverted {s}", .{target[0..@min(7, target.len)]});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "reset") or std.ascii.eqlIgnoreCase(action, "undo_commit")) {
        const reset_target = if (std.ascii.eqlIgnoreCase(action, "undo_commit")) "HEAD~1" else target;
        if (!isSafeGitRevision(reset_target)) return error.InvalidParams;
        const flag: []const u8 = if (std.ascii.eqlIgnoreCase(action, "undo_commit") or std.ascii.eqlIgnoreCase(mode, "soft"))
            "--soft"
        else if (std.ascii.eqlIgnoreCase(mode, "hard"))
            "--hard"
        else if (mode.len == 0 or std.ascii.eqlIgnoreCase(mode, "mixed"))
            "--mixed"
        else
            return error.InvalidParams;
        const out = try runCommand(a, dir, &.{ "git", "reset", flag, reset_target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Reset ({s}) to {s}", .{ flag[2..], reset_target[0..@min(7, reset_target.len)] });
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "amend")) {
        if (message.len == 0) return error.InvalidParams;
        const out = try runCommand(a, dir, &.{ "git", "commit", "--amend", "--only", "-m", message });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        return formatActionResultAlloc(a, dir, "Updated commit message");
    }
    if (std.ascii.eqlIgnoreCase(action, "create_tag")) {
        if (!isSafeGitRevision(new_name) or !isSafeGitRevision(target)) return error.InvalidParams;
        const ref_full = try std.fmt.allocPrint(a, "refs/tags/{s}", .{new_name});
        defer a.free(ref_full);
        const chk = try runCommand(a, dir, &.{ "git", "check-ref-format", ref_full });
        defer chk.deinit(a);
        if (chk.exit_code != 0) return error.InvalidTagName;
        const out = try runCommand(a, dir, &.{ "git", "tag", new_name, target });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Created tag {s}", .{new_name});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "delete_tag")) {
        const tag_name = if (target.len > 0) target else new_name;
        if (!isSafeGitRevision(tag_name)) return error.InvalidParams;
        const out = try runCommand(a, dir, &.{ "git", "tag", "-d", tag_name });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Deleted tag {s}", .{tag_name});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    if (std.ascii.eqlIgnoreCase(action, "restore_file")) {
        if (!isSafeGitRevision(target) or rel_path.len == 0 or rel_path[0] == '-') return error.InvalidParams;
        const out = try runCommand(a, dir, &.{ "git", "checkout", target, "--", rel_path });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GitActionFailed;
        const msg = try std.fmt.allocPrint(a, "Restored {s}", .{rel_path});
        defer a.free(msg);
        return formatActionResultAlloc(a, dir, msg);
    }
    return error.UnsupportedGitAction;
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

fn isUnsafePathSegmentForOs(seg: []const u8, comptime os_tag: std.Target.Os.Tag) bool {
    if (seg.len == 0) return false;
    if (std.mem.indexOfScalar(u8, seg, 0) != null) return true;
    // On Windows, ':' introduces drive prefixes (e.g. C:\...) or NTFS Alternate Data
    // Streams (e.g. file.txt:stream). On macOS/Linux, ':' is an ordinary filename char.
    if (os_tag == .windows and std.mem.indexOfScalar(u8, seg, ':') != null) return true;
    // Windows strips trailing spaces and dots from each path component before opening it
    // (turning ".. " into ".." and ".git." into ".git"). Reject any non-canonical segment
    // that reduces to empty / "." / ".." universally, and any trailing space/dot on Windows.
    if (!std.mem.eql(u8, seg, ".") and !std.mem.eql(u8, seg, "..")) {
        const trimmed = std.mem.trimEnd(u8, seg, " .");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..")) return true;
        if (os_tag == .windows and (seg[seg.len - 1] == ' ' or seg[seg.len - 1] == '.')) return true;
    }
    return false;
}

fn isUnsafePathSegment(seg: []const u8) bool {
    return isUnsafePathSegmentForOs(seg, @import("builtin").os.tag);
}

fn pathStartsWithBoundary(path: []const u8, root: []const u8) bool {
    if (path.len < root.len) return false;
    const prefix_matches = if (@import("builtin").os.tag == .windows)
        std.ascii.eqlIgnoreCase(path[0..root.len], root)
    else
        std.mem.eql(u8, path[0..root.len], root);
    if (!prefix_matches) return false;
    if (path.len == root.len) return true;
    if (root.len > 0 and (root[root.len - 1] == '/' or root[root.len - 1] == '\\')) return true;
    return path[root.len] == '/' or path[root.len] == '\\';
}

fn pathEqualsPlatform(a_path: []const u8, b_path: []const u8) bool {
    return if (@import("builtin").os.tag == .windows)
        std.ascii.eqlIgnoreCase(a_path, b_path)
    else
        std.mem.eql(u8, a_path, b_path);
}

pub fn resolveJailedPath(a: Allocator, root: []const u8, rel: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(rel)) return error.PathEscapesRoot;
    var seg_it = std.mem.splitAny(u8, rel, "/\\");
    while (seg_it.next()) |seg| {
        if (isUnsafePathSegment(seg)) return error.PathEscapesRoot;
    }
    const joined = try std.fs.path.resolveAlloc(a, &.{ root, rel });
    errdefer a.free(joined);
    const norm_root = try std.fs.path.resolveAlloc(a, &.{root});
    defer a.free(norm_root);
    if (!pathStartsWithBoundary(joined, norm_root)) return error.PathEscapesRoot;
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

pub const FileView = struct {
    text: []u8 = &.{},
    digest: [64]u8 = @splat(0),
    has_digest: bool = false,
    binary: bool = false,

    pub fn deinit(self: FileView, a: Allocator) void {
        if (self.text.len > 0) a.free(self.text);
    }
};

pub const max_view_file_bytes: usize = 16 << 20;

pub fn readFileChecked(a: Allocator, root: []const u8, rel: []const u8) !FileContent {
    const full = try resolveJailedPath(a, root, rel);
    defer a.free(full);
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(max_view_file_bytes));
    return .{ .text = bytes, .digest = sha256Hex(bytes) };
}

/// Read a workspace file for the editor/viewer without failing with `StreamTooLong`
/// on large build artifacts or binaries exceeding `max_view_file_bytes`.
pub fn readFileForView(a: Allocator, root: []const u8, rel: []const u8) !FileView {
    return readFileForViewLimit(a, root, rel, max_view_file_bytes);
}

fn readFileForViewLimit(a: Allocator, root: []const u8, rel: []const u8, max_bytes: usize) !FileView {
    const full = try resolveJailedPath(a, root, rel);
    defer a.free(full);
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = try std.Io.Dir.cwd().openFile(io, full, .{ .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InvalidFilePath;
    if (stat.size > max_bytes) {
        return .{ .text = &.{}, .has_digest = false, .binary = true };
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(max_bytes));
    const digest = sha256Hex(bytes);
    const binary = std.mem.indexOfScalar(u8, bytes, 0) != null;
    if (binary) {
        a.free(bytes);
        return .{ .text = &.{}, .digest = digest, .has_digest = true, .binary = true };
    }
    return .{ .text = bytes, .digest = digest, .has_digest = true, .binary = false };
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

fn isProtectedWorkspaceRel(rel: []const u8) bool {
    const trimmed = std.mem.trim(u8, rel, " \t\r\n/\\");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..")) return true;
    var it = std.mem.splitAny(u8, trimmed, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const win_norm = std.mem.trimEnd(u8, seg, " .");
        if (std.ascii.eqlIgnoreCase(seg, ".git") or std.ascii.eqlIgnoreCase(win_norm, ".git")) return true;
    }
    return false;
}

/// Verifies that no intermediate directory between `norm_root` and `full` is a symlink/junction
/// and that the real canonical parent directory remains inside `realPath(norm_root)`.
fn assertNoIntermediateSymlinkEscape(a: Allocator, io: std.Io, norm_root: []const u8, full: []const u8) !void {
    const real_root = try std.Io.Dir.cwd().realPathFileAlloc(io, norm_root, a);
    defer a.free(real_root);

    var tail = full[norm_root.len..];
    while (tail.len > 0 and (tail[0] == '/' or tail[0] == '\\')) tail = tail[1..];
    if (tail.len == 0) return error.CannotDeleteRoot;

    // Collect relative components; all except the final component are intermediate directories.
    var comps: std.ArrayList([]const u8) = .empty;
    defer comps.deinit(a);
    var it = std.mem.splitAny(u8, tail, "/\\");
    while (it.next()) |seg| {
        if (seg.len > 0) try comps.append(a, seg);
    }
    if (comps.items.len == 0) return error.CannotDeleteRoot;

    var cur = try a.dupe(u8, norm_root);
    defer a.free(cur);
    if (comps.items.len > 1) {
        for (comps.items[0 .. comps.items.len - 1]) |seg| {
            const next = try std.fs.path.join(a, &.{ cur, seg });
            a.free(cur);
            cur = next;

            if (@import("builtin").os.tag == .windows) {
                const wprefix = try std.unicode.utf8ToUtf16LeAllocZ(a, cur);
                defer a.free(wprefix);
                const k32 = struct {
                    const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;
                    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
                    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
                };
                const attrs = k32.GetFileAttributesW(wprefix.ptr);
                if (attrs == k32.INVALID_FILE_ATTRIBUTES) return error.FileNotFound;
                if ((attrs & k32.FILE_ATTRIBUTE_REPARSE_POINT) != 0) return error.PathEscapesRoot;
            } else {
                var link_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.Io.Dir.cwd().readLink(io, cur, &link_buf)) |_| {
                    return error.PathEscapesRoot;
                } else |err| switch (err) {
                    error.NotLink => {},
                    error.FileNotFound => return error.FileNotFound,
                    else => return err,
                }
            }
        }
    }

    // Confirm the canonical parent directory resolves inside canonical `real_root`.
    const real_parent = try std.Io.Dir.cwd().realPathFileAlloc(io, cur, a);
    defer a.free(real_parent);
    if (!pathStartsWithBoundary(real_parent, real_root)) return error.PathEscapesRoot;
}

/// Safely deletes a file or directory inside `root`, refusing workspace escape,
/// Windows trailing dot/space normalization tricks, intermediate symlinks/junctions,
/// root deletion, `.git` paths, and recursive traversal into directory symlinks/junctions.
pub fn deletePathJailed(a: Allocator, root: []const u8, rel: []const u8) !void {
    if (isProtectedWorkspaceRel(rel)) return error.ProtectedPath;
    const full = try resolveJailedPath(a, root, rel);
    defer a.free(full);
    const norm_root = try std.fs.path.resolveAlloc(a, &.{root});
    defer a.free(norm_root);
    if (pathEqualsPlatform(full, norm_root)) return error.CannotDeleteRoot;

    const io = std.Io.Threaded.global_single_threaded.io();
    try assertNoIntermediateSymlinkEscape(a, io, norm_root, full);

    if (@import("builtin").os.tag == .windows) {
        const wpath = try std.unicode.utf8ToUtf16LeAllocZ(a, full);
        defer a.free(wpath);
        const k32 = struct {
            const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;
            const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
            const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
            extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
            extern "kernel32" fn RemoveDirectoryW([*:0]const u16) callconv(.winapi) i32;
        };
        const attrs = k32.GetFileAttributesW(wpath.ptr);
        if (attrs == k32.INVALID_FILE_ATTRIBUTES) return error.FileNotFound;
        if ((attrs & k32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 and (attrs & k32.FILE_ATTRIBUTE_DIRECTORY) != 0) {
            if (k32.RemoveDirectoryW(wpath.ptr) == 0) return error.DeleteFailed;
            return;
        }
        if ((attrs & k32.FILE_ATTRIBUTE_DIRECTORY) != 0) {
            try std.Io.Dir.cwd().deleteTree(io, full);
            return;
        }
        try std.Io.Dir.cwd().deleteFile(io, full);
        return;
    }

    std.Io.Dir.cwd().deleteFile(io, full) catch |err| switch (err) {
        error.IsDir => try std.Io.Dir.cwd().deleteTree(io, full),
        else => return err,
    };
}

test "workspace path jail, SHA-256 optimistic lock, delete safety, and turn attribution diff" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.PathEscapesRoot, resolveJailedPath(a, "/tmp/proj", "../../etc/passwd"));
    try std.testing.expectError(error.PathEscapesRoot, resolveJailedPath(a, "/tmp/proj", ".. /outside.txt"));
    try std.testing.expectError(error.PathEscapesRoot, resolveJailedPath(a, "/tmp/proj", "sub/.. /outside.txt"));
    // Colon is a normal filename character on POSIX, but blocked on Windows (drive/ADS).
    try std.testing.expect(!isUnsafePathSegmentForOs("2026-12-16T12:00:00.log", .linux));
    try std.testing.expect(!isUnsafePathSegmentForOs("foo:bar.txt", .macos));
    try std.testing.expect(isUnsafePathSegmentForOs("foo:bar.txt", .windows));
    try std.testing.expect(isUnsafePathSegmentForOs("C:escape.txt", .windows));
    try std.testing.expect(isUnsafePathSegmentForOs("bad\x00name", .linux));
    const safe = try resolveJailedPath(a, "/tmp/proj", "src/main.zig");
    defer a.free(safe);
    const expected = try std.fs.path.resolveAlloc(a, &.{ "/tmp/proj", "src", "main.zig" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, safe);

    // Path-jailed deletion deletes files & subdirectories while blocking escapes, root, .git,
    // Windows trailing-space/dot tricks, and intermediate symlink/junction traversal.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "ws/sub/nested");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/victim.txt", .data = "safe" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/keep.txt", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/remove.txt", .data = "bye" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/sub/nested/a.txt", .data = "nested" });
    const root_path = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(root_path);
    const outside_path = try tmp.dir.realPathFileAlloc(io, "outside", a);
    defer a.free(outside_path);

    try std.testing.expectError(error.ProtectedPath, deletePathJailed(a, root_path, ""));
    try std.testing.expectError(error.ProtectedPath, deletePathJailed(a, root_path, "."));
    try std.testing.expectError(error.ProtectedPath, deletePathJailed(a, root_path, ".git"));
    try std.testing.expectError(error.ProtectedPath, deletePathJailed(a, root_path, ".git."));
    try std.testing.expectError(error.ProtectedPath, deletePathJailed(a, root_path, ".git /HEAD"));
    try std.testing.expectError(error.ProtectedPath, deletePathJailed(a, root_path, ".git/HEAD"));
    try std.testing.expectError(error.PathEscapesRoot, deletePathJailed(a, root_path, "../outside/victim.txt"));
    try std.testing.expectError(error.PathEscapesRoot, deletePathJailed(a, root_path, ".. /outside/victim.txt"));

    // Create a junction (Windows) or symlink (POSIX) inside workspace pointing to `outside`,
    // and verify deleting through it is blocked without harming `outside/victim.txt`.
    const link_path = try std.fs.path.join(a, &.{ root_path, "extlink" });
    defer a.free(link_path);
    var link_created = false;
    if (@import("builtin").os.tag == .windows) {
        const res = std.process.run(a, sharedProcIo(), .{
            .argv = &.{ "cmd.exe", "/c", "mklink", "/J", link_path, outside_path },
        }) catch null;
        if (res) |r| {
            a.free(r.stdout);
            a.free(r.stderr);
            link_created = switch (r.term) {
                .exited => |code| code == 0,
                else => false,
            };
        }
    } else {
        std.Io.Dir.cwd().symLink(io, outside_path, link_path, .{ .is_directory = true }) catch {};
        link_created = true;
    }
    if (link_created) {
        try std.testing.expectError(error.PathEscapesRoot, deletePathJailed(a, root_path, "extlink/victim.txt"));
        _ = try tmp.dir.statFile(io, "outside/victim.txt", .{});
        // Deleting the junction/symlink itself removes only the link, leaving `outside/victim.txt` intact.
        try deletePathJailed(a, root_path, "extlink");
        _ = try tmp.dir.statFile(io, "outside/victim.txt", .{});
    }

    try deletePathJailed(a, root_path, "remove.txt");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ws/remove.txt", .{}));
    try deletePathJailed(a, root_path, "sub");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ws/sub/nested/a.txt", .{}));
    _ = try tmp.dir.statFile(io, "ws/keep.txt", .{});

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

test "full Git engine: log with refs/branches/query/skip, commit detail/diff, checkout, and actions" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const repo = try temp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(repo);

    const H = struct {
        fn file(al: Allocator, root: []const u8, rel: []const u8, data: []const u8) !void {
            const p = try std.fs.path.join(al, &.{ root, rel });
            defer al.free(p);
            try std.Io.Dir.cwd().writeFile(std.Io.Threaded.global_single_threaded.io(), .{ .sub_path = p, .data = data });
        }
        fn git(al: Allocator, root: []const u8, args: []const []const u8) !void {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(al);
            try argv.appendSlice(al, &.{ "git", "-c", "user.name=Alice", "-c", "user.email=alice@example.com", "-c", "core.autocrlf=false", "-c", "commit.gpgsign=false" });
            try argv.appendSlice(al, args);
            const out = try runCommand(al, root, argv.items);
            defer out.deinit(al);
            if (out.exit_code != 0) return error.GitFailed;
        }
    };

    try H.git(a, repo, &.{ "init", "-q", "-b", "main" });
    try H.file(a, repo, "hello.txt", "line1\n");
    try H.git(a, repo, &.{ "add", "hello.txt" });
    try H.git(a, repo, &.{ "commit", "-q", "-m", "initial commit" });

    // Create feature branch via gitCheckoutJsonAlloc
    const co1 = try gitCheckoutJsonAlloc(a, repo, "feat/demo", "", true, false);
    defer a.free(co1);
    try std.testing.expect(std.mem.indexOf(u8, co1, "\"branch\":\"feat/demo\"") != null);

    try H.file(a, repo, "hello.txt", "line1\nline2\n");
    try H.file(a, repo, "extra.zig", "pub const x = 1;\n");
    try H.git(a, repo, &.{ "add", "hello.txt", "extra.zig" });
    try H.git(a, repo, &.{ "commit", "-q", "-m", "feat: add extra\n\nDetailed commit body." });

    // Tag HEAD via gitActionJsonAlloc
    const tag_res = try gitActionJsonAlloc(a, repo, .{ .action = "create_tag", .target = "HEAD", .new_name = "v0.1.0" });
    defer a.free(tag_res);
    try std.testing.expect(std.mem.indexOf(u8, tag_res, "Created tag v0.1.0") != null);

    // Query full log with branches & refs
    const log_json = try gitLogJsonAlloc(a, repo, .{ .include_branches = true });
    defer a.free(log_json);
    const parsed_log = try std.json.parseFromSlice(std.json.Value, a, log_json, .{});
    defer parsed_log.deinit();
    const obj = parsed_log.value.object;
    try std.testing.expect(obj.get("is_git").?.bool);
    try std.testing.expectEqualStrings("feat/demo", obj.get("current_branch").?.string);
    const commits = obj.get("commits").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), commits.len);
    const head_cm = commits[0].object;
    try std.testing.expect(head_cm.get("is_head").?.bool);
    try std.testing.expect(head_cm.get("refs").?.array.items.len >= 2); // feat/demo + v0.1.0
    try std.testing.expectEqual(@as(usize, 2), obj.get("branches").?.array.items.len);

    // Search query filter
    const q_json = try gitLogJsonAlloc(a, repo, .{ .query = "extra" });
    defer a.free(q_json);
    const pq = try std.json.parseFromSlice(std.json.Value, a, q_json, .{});
    defer pq.deinit();
    try std.testing.expectEqual(@as(usize, 1), pq.value.object.get("commits").?.array.items.len);

    // Inspect commit detail & per-file diff
    const head_hash = head_cm.get("hash").?.string;
    const det_json = try gitCommitDetailJsonAlloc(a, repo, head_hash);
    defer a.free(det_json);
    const pdet = try std.json.parseFromSlice(std.json.Value, a, det_json, .{});
    defer pdet.deinit();
    try std.testing.expectEqualStrings("Detailed commit body.", pdet.value.object.get("body").?.string);
    try std.testing.expectEqual(@as(usize, 2), pdet.value.object.get("files").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 2), pdet.value.object.get("total_added").?.integer);

    const diff_json = try gitCommitDiffJsonAlloc(a, repo, head_hash, "hello.txt", "");
    defer a.free(diff_json);
    const pdiff = try std.json.parseFromSlice(std.json.Value, a, diff_json, .{});
    defer pdiff.deinit();
    try std.testing.expectEqualStrings("line1\n", pdiff.value.object.get("Before").?.string);
    try std.testing.expectEqualStrings("line1\nline2\n", pdiff.value.object.get("After").?.string);

    // Rename & delete tag
    const del_tag = try gitActionJsonAlloc(a, repo, .{ .action = "delete_tag", .target = "v0.1.0" });
    defer a.free(del_tag);
    const ren_br = try gitActionJsonAlloc(a, repo, .{ .action = "rename_branch", .target = "feat/demo", .new_name = "feat/renamed" });
    defer a.free(ren_br);
    try std.testing.expect(std.mem.indexOf(u8, ren_br, "\"branch\":\"feat/renamed\"") != null);
}

test "readFileForView reports oversized and binary files cleanly without StreamTooLong" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "note.txt", .data = "hello world" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "small.bin", .data = "MZ\x90\x00\x03" });
    var big_buf: [68]u8 = @splat('x');
    @memcpy(big_buf[0..4], "MZ\x90\x00");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "big.exe", .data = &big_buf });

    const text_v = try readFileForViewLimit(a, root, "note.txt", 32);
    defer text_v.deinit(a);
    try t.expect(!text_v.binary);
    try t.expect(text_v.has_digest);
    try t.expectEqualStrings("hello world", text_v.text);

    const bin_v = try readFileForViewLimit(a, root, "small.bin", 32);
    defer bin_v.deinit(a);
    try t.expect(bin_v.binary);
    try t.expect(bin_v.has_digest);
    try t.expectEqual(@as(usize, 0), bin_v.text.len);

    const big_v = try readFileForViewLimit(a, root, "big.exe", 32);
    defer big_v.deinit(a);
    try t.expect(big_v.binary);
    try t.expect(!big_v.has_digest);
    try t.expectEqual(@as(usize, 0), big_v.text.len);
}
