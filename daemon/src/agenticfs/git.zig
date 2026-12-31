//! Local Git plumbing. No user git config, environment redirects, hooks, automatic
//! maintenance, prompts, partial-clone downloads, shared writable gitdirs or indices.
const std = @import("std");
const workspace = @import("../workspace/workspace.zig");
const fs = @import("path.zig");
const Db = @import("db.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Dir = std.Io.Dir;
const eq = fs.eq;
const io = fs.io;
const fmt = std.fmt.allocPrint;
const null_file = if (fs.windows) "NUL" else "/dev/null";

pub fn stripOverrides(env: *std.process.Environ.Map) void {
    var n = env.keys().len;
    while (n > 0) {
        n -= 1;
        const k = env.keys()[n];
        if (std.ascii.startsWithIgnoreCase(k, "GIT_")) _ = env.swapRemove(k);
    }
}

// /usr/bin/git is an xcrun shim on macOS. Resolve the selected tool once
// during a synchronous batch. Never bypass a custom Git or cache across uses
// of xcode-select. The daemon's threaded IO stays on the caller's thread.
threadlocal var tool: Str = "git";

pub const BatchTool = struct {
    previous: Str,

    pub fn restore(self: BatchTool) void {
        tool = self.previous;
    }
};

pub fn selectTool(a: A) BatchTool {
    const saved = BatchTool{ .previous = tool };
    if (@import("builtin").os.tag == .macos and eq(tool, "git")) {
        tool = appleGit(a) catch "git";
    }
    return saved;
}

fn appleGit(a: A) !Str {
    const path = workspace.processEnviron().getPosix("PATH") orelse return "git";
    var parts = std.mem.splitScalar(u8, path, ':');
    while (parts.next()) |dir| {
        if (eq(dir, "/usr/bin")) break;
        if (!std.fs.path.isAbsolute(dir) or try fs.exists(try fs.join(a, dir, "git"))) return "git";
    } else return "git";
    const result = try std.process.run(a, io(), .{
        .argv = &.{ "/usr/bin/xcrun", "--find", "git" },
        .cwd = .{ .path = "/" },
        .stdout_limit = .limited(std.fs.max_path_bytes),
        .stderr_limit = .limited(4096),
    });
    const exe = std.mem.trimEnd(u8, result.stdout, "\n\r");
    if (!result.term.eql(.success) or !std.fs.path.isAbsolute(exe) or !std.mem.endsWith(u8, exe, "/bin/git")) return "git";
    return exe;
}

const Invocation = struct {
    env: std.process.Environ.Map,
    argv: []const Str,
};

/// The bounded pack workers use the same Git isolation as ordinary commands.
pub fn invocation(scratch: A, args: []const Str) !Invocation {
    var env = try workspace.processEnviron().createMap(scratch);
    stripOverrides(&env);
    try env.put("GIT_CONFIG_GLOBAL", null_file);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_ATTR_NOSYSTEM", "1");
    try env.put("GIT_ALLOW_PROTOCOL", "file");
    if (!eq(args[0], "check-ignore")) try env.put("GIT_LITERAL_PATHSPECS", "1");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_NO_REPLACE_OBJECTS", "1");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_OPTIONAL_LOCKS", "0");
    try env.put("LC_ALL", "C");
    var argv: std.ArrayList(Str) = .empty;
    try argv.appendSlice(scratch, &.{
        tool,                           "-c",                   "core.hooksPath=" ++ null_file, "-c",                  "maintenance.auto=false", "-c",                        "gc.auto=0",
        "-c",                           "core.fsmonitor=false", "-c",                           "core.autocrlf=false", "-c",                     "core.untrackedCache=false", "-c",
        "fetch.writeCommitGraph=false", "-c",                   "commit.gpgSign=false",         "-c",                  "user.name=Kephal",       "-c",                        "user.email=agenticfs@localhost",
    });
    if (fs.windows) try argv.appendSlice(scratch, &.{ "-c", "core.longpaths=true" });
    try argv.appendSlice(scratch, args);
    return .{ .argv = argv.items, .env = env };
}

pub fn run(a: A, cwd: Str, args: []const Str) !workspace.CommandOutput {
    if (cwd.len == 0) return error.InvalidProjectRoot;
    var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer temp.deinit();
    const command = try invocation(temp.allocator(), args);
    const result = try std.process.run(a, io(), .{
        .argv = command.argv,
        .cwd = .{ .path = cwd },
        .environ_map = &command.env,
        .stdout_limit = .limited(Db.object_limit),
        .stderr_limit = .limited(512 << 10),
        .create_no_window = true,
    });
    return .{ .exit_code = switch (result.term) {
        .exited => |v| v,
        else => 255,
    }, .stdout = result.stdout, .stderr = result.stderr };
}

pub fn verifyObjects(a: A, repo: Str, commit: Str) !std.process.Child {
    const check = try invocation(a, &.{ "fsck", "--full", "--no-dangling", "--no-reflogs", commit });
    return std.process.spawn(io(), .{
        .argv = check.argv,
        .cwd = .{ .path = repo },
        .environ_map = &check.env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
}

pub fn raw(a: A, cwd: Str, args: []const Str) !Str {
    const result = try run(a, cwd, args);
    defer a.free(result.stderr);
    if (result.exit_code != 0) {
        a.free(result.stdout);
        return error.AgenticGitFailed;
    }
    return result.stdout;
}

pub fn cmd(a: A, cwd: Str, args: []const Str) !Str {
    return std.mem.trimEnd(u8, try raw(a, cwd, args), "\r\n");
}

pub fn oidValid(id: Str) bool {
    if (id.len != 40 and id.len != 64) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

pub fn blobId(a: A, contents: Str, sha256: bool) !Str {
    return if (sha256) gitHash(std.crypto.hash.sha2.Sha256, a, contents) else gitHash(std.crypto.hash.Sha1, a, contents);
}

fn gitHash(comptime H: type, a: A, contents: Str) !Str {
    var h = H.init(.{});
    var header: [48]u8 = undefined;
    h.update(try std.fmt.bufPrint(&header, "blob {d}\x00", .{contents.len}));
    h.update(contents);
    return a.dupe(u8, &std.fmt.bytesToHex(h.finalResult(), .lower));
}

pub const Identity = struct {
    path: Str,
    inode: u64,
    git_dir: Str = "",
    git_inode: u64 = 0,
    common_dir: Str = "",
    common_inode: u64 = 0,
    format: Str = "sha1",
    commit: Str = "",
    tree: Str = "",
    branch: Str = "",

    pub fn checkBorrowedRoot(self: Identity, a: A) !void {
        if (self.inode != try fs.inode(self.path) or self.common_inode != try fs.inode(self.common_dir))
            return error.AgenticBaseUnavailable;
        // Git for Windows prints forward slashes. Compare the same canonical
        // representation recorded by identify(), including linked worktrees.
        const reported = try cmd(a, self.path, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
        if (!eq(try fs.canonical(a, reported), self.common_dir)) return error.AgenticBaseUnavailable;
    }

    pub fn sameCheckout(x: Identity, y: Identity) bool {
        return x.inode == y.inode and x.git_inode == y.git_inode and x.common_inode == y.common_inode and
            eq(x.path, y.path) and eq(x.git_dir, y.git_dir) and eq(x.common_dir, y.common_dir) and eq(x.format, y.format) and
            eq(x.branch, y.branch) and (x.branch.len != 0 or eq(x.commit, y.commit));
    }
};

pub fn identify(a: A, root: Str) !Identity {
    const path = try fs.canonical(a, root);
    const info = cmd(a, path, &.{
        "rev-parse", "--show-toplevel", "--absolute-git-dir", "--path-format=absolute", "--git-common-dir", "--show-object-format", "HEAD", "HEAD^{tree}", "--symbolic-full-name", "HEAD",
    }) catch return error.CommittedGitRootRequired;
    var lines = std.mem.splitScalar(u8, info, '\n');
    const checkout = try fs.canonical(a, lines.next() orelse return error.InvalidProjectRoot);
    if (!eq(checkout, path)) return error.InvalidProjectRoot;
    const git_dir = try fs.canonical(a, lines.next() orelse return error.InvalidProjectRoot);
    const common = try fs.canonical(a, lines.next() orelse return error.InvalidProjectRoot);
    const format = lines.next() orelse return error.UnsupportedObjectFormat;
    const head = lines.next() orelse return error.InvalidProjectRoot;
    const tree = lines.next() orelse return error.InvalidProjectRoot;
    const symbolic = lines.next() orelse return error.InvalidProjectRoot;
    if ((!eq(format, "sha1") and !eq(format, "sha256")) or lines.next() != null or !oidValid(head) or !oidValid(tree))
        return error.UnsupportedObjectFormat;
    const branch = if (eq(symbolic, "HEAD")) "" else if (std.mem.startsWith(u8, symbolic, "refs/")) symbolic else return error.InvalidProjectRoot;
    return .{ .path = path, .inode = try fs.inode(path), .git_dir = git_dir, .git_inode = try fs.inode(git_dir), .common_dir = common, .common_inode = try fs.inode(common), .format = format, .branch = branch, .commit = head, .tree = tree };
}

// copy, borrow and files keep their original, Git-backed checkout semantics.
pub const Protection = enum { native, copy, borrow, files };
pub const Base = struct {
    id: Str,
    source: Identity,
    protection: Protection,
    ref: Str = "",
    root: Str = "",
    bytes: u64 = 0,

    pub fn repo(self: Base, db: Db) !Str {
        return switch (self.protection) {
            .copy => fs.join(db.a, try fs.join(db.a, db.root, "bases"), self.id),
            .borrow => self.source.path,
            .files, .native => error.NoGitBaseline,
        };
    }

    pub fn check(self: Base, db: Db) !void {
        if (self.protection == .files or self.protection == .native) return;
        const path = try self.repo(db);
        if (self.protection == .borrow) {
            try self.source.checkBorrowedRoot(db.a);
            const symbolic = try run(db.a, path, &.{ "symbolic-ref", "-q", self.ref });
            if (symbolic.exit_code != 1) return error.AgenticBaseUnavailable;
        }
        const resolved = try cmd(db.a, path, &.{ "rev-parse", "--revs-only", "--end-of-options", self.ref, try fmt(db.a, "{s}^{{tree}}", .{self.ref}) });
        var lines = std.mem.splitScalar(u8, resolved, '\n');
        if (!eq(lines.next() orelse "", self.source.commit) or !eq(lines.next() orelse "", self.source.tree) or lines.next() != null)
            return error.AgenticBaseUnavailable;
    }

    pub fn read(self: Base, db: Db, id: Str) !Str {
        if (!oidValid(id)) return error.CorruptAgenticObject;
        if (self.protection == .borrow) self.check(db) catch return error.AgenticBaseUnavailable;
        const bytes = raw(db.a, try self.repo(db), &.{ "cat-file", "blob", id }) catch return error.AgenticBaseUnavailable;
        if (!eq(id, try blobId(db.a, bytes, self.isSha256()))) return error.CorruptAgenticObject;
        return bytes;
    }

    pub fn isSha256(self: Base) bool {
        return eq(self.source.format, "sha256");
    }
};

pub fn initRepo(a: A, path: Str, format: Str, bare: bool) !void {
    _ = try Dir.cwd().createDirPathStatus(io(), path, fs.private_dir);
    _ = try cmd(a, path, &.{ "init", "-q", "--template=", try fmt(a, "--object-format={s}", .{format}), "--initial-branch=agenticfs", if (bare) "--bare" else "." });
}

pub fn fetch(a: A, path: Str, source: Str, oid: Str, ref: Str) !void {
    if (!std.fs.path.isAbsolute(source) or !oidValid(oid)) return error.InvalidProjectRoot;
    const spec = try fmt(a, "{s}:{s}", .{ oid, ref });
    // A local fetch strips the caller's -c settings from its upload-pack
    // process. The source object path can exceed MAX_PATH as well.
    const upload = if (fs.windows) "--upload-pack=git -c core.longpaths=true upload-pack" else "--upload-pack=git-upload-pack";
    _ = try cmd(a, path, &.{ "fetch", "-q", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "--no-auto-maintenance", "--depth=1", upload, "--", source, spec });
}

const pack = @import("pack.zig");

pub fn prepare(db: Db, base: Base) !void {
    return prepareListed(db, base, null);
}

pub fn prepareListed(db: Db, base: Base, plan: ?pack.Plan) !void {
    const a = db.a;
    const src = base.source;
    const destination = try base.repo(db);
    if (base.protection == .borrow) {
        if (try fs.exists(try fs.join(a, src.common_dir, "objects/info/alternates"))) return error.UnsafeAgenticBase;
        if ((try run(a, src.path, &.{ "symbolic-ref", "-q", base.ref })).exit_code != 1) return error.UnsafeAgenticBase;
        const zero: [64]u8 = @splat('0');
        _ = try cmd(a, src.path, &.{ "update-ref", "--no-deref", base.ref, src.commit, zero[0..src.commit.len] });
    } else {
        if (try fs.exists(destination)) return error.UnknownBaseOwner;
        const stage = try fs.stagingPath(a, destination);
        defer Dir.cwd().deleteTree(io(), stage) catch {};
        try initRepo(a, stage, src.format, true);
        _ = try cmd(a, stage, &.{ "config", "core.fsync", "all" });
        if (plan) |jobs| {
            try jobs.write(db, stage, base);
        } else {
            try fetch(a, stage, src.path, src.commit, base.ref);
        }
        if (try fs.exists(try fs.join(a, stage, "objects/info/alternates"))) return error.UnsafeAgenticBase;
        try @import("lifecycle.zig").inventory(db, base, stage);
        try Dir.cwd().renamePreserve(stage, .cwd(), destination, io());
        try @import("lifecycle.zig").syncParent(destination);
    }
    try base.check(db);
}

pub fn treeListing(a: A, path: Str, tree: Str) !Str {
    if (!oidValid(tree)) return error.InvalidProjectRoot;
    return raw(a, path, &.{ "ls-tree", "-rzl", "--full-tree", tree });
}
