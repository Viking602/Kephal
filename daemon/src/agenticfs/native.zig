//! Import only the approved source version. Persist immutable files first,
//! then commit their locators and the workspace reference in SQLite.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const io = fs.io;
const git = afs.git;
const tree = afs.tree;
const Entry = tree.Entry;
const objects = @import("objects.zig");
const clone = @import("clone.zig");
const threshold = @import("chunks.zig").threshold;
const Str = []const u8;
const A = std.mem.Allocator;
const eq = fs.eq;
const temp = std.heap.smp_allocator;

pub fn plainIdentity(a: A, path: Str) !git.Identity {
    const root = try fs.canonical(a, path);
    if (!eq(root, path)) return error.TargetCheckoutChanged;
    var ancestor = root;
    while (true) {
        if (try fs.exists(try fs.join(a, ancestor, ".git"))) return error.TargetCheckoutChanged;
        ancestor = std.fs.path.dirname(ancestor) orelse break;
    }
    return .{ .path = root, .inode = try fs.inode(root), .format = "native" };
}

/// Explicit manifests also work in a repository before its first commit.
/// Track the unborn ref and index without broadening the authorized paths.
pub fn selectedIdentity(a: A, root: Str) !git.Identity {
    if (!try fs.exists(try fs.join(a, root, ".git"))) return plainIdentity(a, root);
    const info = try git.cmd(a, root, &.{ "rev-parse", "--show-toplevel", "--absolute-git-dir", "--path-format=absolute", "--git-common-dir" });
    var lines = std.mem.splitScalar(u8, info, '\n');
    const path = try fs.canonical(a, lines.next() orelse return error.InvalidProjectRoot);
    const git_dir = try fs.canonical(a, lines.next() orelse return error.InvalidProjectRoot);
    const common = try fs.canonical(a, lines.next() orelse return error.InvalidProjectRoot);
    if (!eq(path, root) or lines.next() != null) return error.TargetCheckoutChanged;
    const branch = git.cmd(a, root, &.{ "symbolic-ref", "-q", "HEAD" }) catch return error.TargetCheckoutChanged;
    if (!std.mem.startsWith(u8, branch, "refs/heads/") or
        (try git.run(a, root, &.{ "rev-parse", "--verify", "-q", "HEAD" })).exit_code != 1) return error.TargetCheckoutChanged;
    if (try fs.exists(try fs.join(a, git_dir, "index.lock"))) return error.WorkspaceBusy;
    return .{ .path = path, .inode = try fs.inode(path), .git_dir = git_dir, .git_inode = try fs.inode(git_dir), .common_dir = common, .common_inode = try fs.inode(common), .branch = branch, .format = "unborn" };
}

const Scope = struct { source: git.Identity, paths: []const Str };

pub fn remembered(p: afs.Project) !?[]const Str {
    const scope = try p.db.get(Scope, "meta", "folder_scope") orelse return null;
    const identity = selectedIdentity(p.a, p.source) catch |err| {
        if (err == error.TargetCheckoutChanged and try fs.exists(try fs.join(p.a, p.source, ".git"))) {
            _ = git.identify(p.a, p.source) catch return err;
            return null;
        }
        return err;
    };
    if (!scope.source.sameCheckout(identity)) return error.TargetCheckoutChanged;
    return scope.paths;
}

/// A batch process is opened lazily only for paths where the checked-out
/// bytes cannot prove the requested revision. Never give it a user path.
pub const Batch = struct {
    child: ?std.process.Child = null,

    pub fn close(self: *Batch) void {
        if (self.child) |*child| child.kill(io());
    }

    pub fn read(self: *Batch, a: A, path: Str, oid: Str) ![]u8 {
        if (!git.oidValid(oid)) return error.InvalidGitTree;
        if (self.child == null) {
            const cmd = try git.invocation(a, &.{ "cat-file", "--batch" });
            self.child = try std.process.spawn(io(), .{
                .argv = cmd.argv,
                .environ_map = &cmd.env,
                .cwd = .{ .path = path },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
                .create_no_window = true,
            });
        }
        const child = &self.child.?;
        var line: [65]u8 = undefined;
        try child.stdin.?.writeStreamingAll(io(), try std.fmt.bufPrint(&line, "{s}\n", .{oid}));
        var buffer: [8192]u8 = undefined;
        var out = child.stdout.?.readerStreaming(io(), &buffer);
        const header = try out.interface.takeDelimiter('\n') orelse return error.InvalidGitTree;
        var fields = std.mem.splitScalar(u8, header, ' ');
        if (!eq(fields.next() orelse "", oid) or !eq(fields.next() orelse "", "blob")) return error.InvalidGitTree;
        const len = try std.fmt.parseUnsigned(usize, fields.next() orelse return error.InvalidGitTree, 10);
        if (len > afs.Db.object_limit or fields.next() != null) return error.AgenticObjectTooLarge;
        const bytes = try temp.alloc(u8, len);
        errdefer temp.free(bytes);
        try out.interface.readSliceAll(bytes);
        if (try out.interface.takeByte() != '\n' or !eq(try git.blobId(a, bytes, oid.len == 64), oid))
            return error.CorruptAgenticObject;
        return bytes;
    }
};

const Input = struct {
    path: Str,
    size: u64,
    mode: tree.Mode = .file,
    oid: Str = "",
    digest: [64]u8 = undefined,
    frame: ?Str = null,
    chunk_input: ?Str = null,
    cloned: bool = false,
    offset: ?usize = null,

    fn identify(self: *Input, bytes: Str) !void {
        if (self.size != bytes.len) return error.ConcurrentWorkspaceChange;
        if (self.mode == .link) try fs.validateLink(self.path, bytes);
        self.digest = fs.hash(bytes);
    }

    fn encode(self: *Input, bytes: Str, chunk: bool) !void {
        if (chunk and bytes.len >= threshold) {
            self.chunk_input = try temp.dupe(u8, bytes);
        } else self.frame = try @import("shared").zstd.compressAlloc(temp, bytes, 1);
    }
};

const Work = struct {
    root: Str,
    items: []Input,
    cursor: std.atomic.Value(usize) = .init(0),
    verify: bool,
    destination: ?std.Io.Dir = null,
    db: afs.Db,
    chunk: bool = false,

    fn run(self: *Work) anyerror!void {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        while (true) {
            const i = self.cursor.fetchAdd(1, .monotonic);
            if (i >= self.items.len) return;
            const item = &self.items[i];
            defer _ = scratch.reset(.retain_capacity);
            const file = (afs.files.read(temp, self.root, item.path) catch |err| switch (err) {
                error.UnsafeAgenticLink, error.UnsupportedAgenticFile, error.NotDir, error.SymLinkLoop, error.AgenticObjectTooLarge => if (item.oid.len > 0) continue else return err,
                else => return err,
            }) orelse {
                if (item.oid.len != 0) continue;
                return error.ConcurrentWorkspaceChange;
            };
            defer temp.free(file.bytes);
            if (self.verify) {
                if (file.mode != item.mode or !eq(&item.digest, &fs.hash(file.bytes))) return error.ConcurrentWorkspaceChange;
                continue;
            }
            if (item.oid.len > 0) {
                if (item.size != file.bytes.len or !eq(item.oid, try git.blobId(scratch.allocator(), file.bytes, item.oid.len == 64))) continue;
            } else item.mode = file.mode;
            try item.identify(file.bytes);
            if (self.destination) |dir| {
                if (item.size >= threshold and item.mode != .link) {
                    item.cloned = try clone.protect(self.db.withAllocator(scratch.allocator()), dir, self.root, item.path, file, &item.digest);
                    if (item.cloned) continue;
                }
            }
            try item.encode(file.bytes, self.chunk);
        }
    }

    fn process(self: *Work) !void {
        var jobs: [6]std.Io.Future(anyerror!void) = undefined;
        const count = @min(self.items.len, jobs.len, std.Thread.getCpuCount() catch 1);
        for (jobs[0..count]) |*job| job.* = io().async(run, .{self});
        var failed: ?anyerror = null;
        for (jobs[0..count]) |*job| job.await(io()) catch |err| {
            failed = err;
        };
        if (failed) |err| return err;
    }
};

/// On success the caller owns the open transaction and publishes the branch,
/// scope, control-generation check and creation receipt together.
pub fn beginImport(p: afs.Project, policy: afs.Policy, allowed: ?[]const Str) !git.Base {
    const tool = if (allowed == null) git.selectTool(p.a) else null;
    defer if (tool) |batch| batch.restore();
    const src = if (allowed != null) selectedIdentity(p.a, p.source) catch |err| switch (err) {
        error.TargetCheckoutChanged => return error.CommittedGitRootRequired,
        else => return err,
    } else try git.identify(p.a, p.source);
    const key = try fs.signature(p.a, .{ "native-v2", src });
    if (allowed == null) if (try p.db.get(git.Base, "base", key)) |base| {
        if (base.protection != .native or !eq(base.id, key)) return error.CorruptAgenticObject;
        if (base.bytes > policy.max_base_bytes) return error.AgenticBaseBudgetExceeded;
        try p.db.begin();
        return base;
    };
    var base = git.Base{ .id = key, .source = src, .protection = .native };
    const inputs = if (allowed) |names| blk: {
        if (names.len == 0) return error.FileSelectionRequired;
        const items = try p.a.alloc(Input, names.len);
        for (names, items) |path, *item| {
            try tree.authorize(p.db, path);
            var parent = try fs.parent(src.path, path, .read);
            defer parent.close(io());
            const st = try parent.statFile(io(), std.fs.path.basename(path), .{ .follow_symlinks = false });
            if (st.kind != .file and st.kind != .sym_link) return error.UnsupportedAgenticFile;
            if (st.size > afs.Db.object_limit) return error.AgenticObjectTooLarge;
            base.bytes += st.size;
            if (base.bytes > policy.max_base_bytes) return error.AgenticBaseBudgetExceeded;
            item.* = .{ .path = path, .size = st.size };
        }
        break :blk items;
    } else blk: {
        const manifest = try tree.fromGit(p.a, try git.treeListing(p.a, src.path, src.tree), policy.max_base_bytes);
        const items = try p.a.alloc(Input, manifest.entries.len);
        for (items, manifest.entries, manifest.sizes) |*item, e, size| {
            try tree.authorize(p.db, e.path);
            item.* = .{ .path = e.path, .oid = e.id, .mode = e.mode, .size = size };
        }
        base.bytes = manifest.bytes;
        break :blk items;
    };
    try afs.cache.requireSpace(p, base.bytes);
    try p.db.begin();
    errdefer p.db.rollback();
    try p.db.requireV2();
    const writer = try afs.Db.Importer.init(p.db);
    defer writer.deinit();
    var batch = Batch{};
    defer batch.close();
    var dest: ?std.Io.Dir = if (policy.native_clone and clone.supported and !policy.chunk_large_files) try objects.open(p.db, true) else null;
    defer if (dest) |*dir| dir.close(io());
    const entries = try p.a.alloc(Entry, inputs.len);
    var start: usize = 0;
    while (start < inputs.len) {
        var end = start;
        var bytes: u64 = 0;
        while (end < inputs.len and end - start < 4096 and bytes + inputs[end].size <= afs.Db.object_limit) : (end += 1)
            bytes += inputs[end].size;
        const items = inputs[start..end];
        defer for (items) |item| {
            if (item.frame) |frame| temp.free(frame);
            if (item.chunk_input) |data| temp.free(data);
        };
        var work = Work{ .root = src.path, .items = items, .verify = false, .db = p.db, .destination = dest, .chunk = policy.chunk_large_files };
        try work.process();
        var unique: objects.Ids = .empty;
        var length: usize = 0;
        for (items, entries[start..end]) |*item, *entry| {
            if (!item.cloned and item.frame == null and item.chunk_input == null) {
                const raw = try batch.read(p.a, src.path, item.oid);
                defer temp.free(raw);
                try item.identify(raw);
                try item.encode(raw, work.chunk);
            }
            entry.* = try Entry.native(p.a, item.path, item.mode, &item.digest);
            if ((try unique.getOrPut(p.a, &item.digest)).found_existing or try writer.exists(&item.digest)) continue;
            if (item.cloned) {
                try writer.add(&item.digest, objects.locator(&item.digest, 0, @intCast(item.size), true));
                continue;
            }
            if (item.chunk_input) |data| {
                _ = try p.db.intern("blob", data);
                continue;
            }
            item.offset = length;
            length += item.frame.?.len;
        }
        if (length > 0) {
            const frames = try temp.alloc(u8, length);
            defer temp.free(frames);
            for (items) |item| if (item.offset) |offset| {
                @memcpy(frames[offset..][0..item.frame.?.len], item.frame.?);
            };
            const segment = try objects.publish(p.db, frames);
            for (items) |item| if (item.offset) |offset| {
                try writer.add(&item.digest, objects.locator(&segment, offset, item.frame.?.len, false));
            };
        }
        start = end;
    }
    if (dest) |dir| try afs.files.syncDir(dir);
    base.root = try tree.save(p.db, entries);
    if (allowed) |paths| {
        var check = Work{ .root = src.path, .items = inputs, .verify = true, .db = p.db };
        try check.process();
        if (!src.sameCheckout(try selectedIdentity(p.a, src.path))) return error.TargetCheckoutChanged;
        base.id = try fs.signature(p.a, .{ key, base.root });
        try p.db.put("meta", "folder_scope", Scope{ .source = src, .paths = paths });
    } else {
        const actual = try git.identify(p.a, src.path);
        if (!src.sameCheckout(actual) or !eq(src.commit, actual.commit) or !eq(src.tree, actual.tree)) return error.TargetCheckoutChanged;
    }
    try p.db.put("base", base.id, base);
    return base;
}
