const std = @import("std");
const afs = @import("mod.zig");
const Db = @import("db.zig");
const fs = @import("path.zig");
const temp = @import("../test_tmp.zig");
const t = std.testing;
const Str = []const u8;
const Dir = std.Io.Dir;
const io = fs.io;

test "agenticFS rollback and reopen keep the last full-synchronous root and deduplicate bytes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-storage");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const id = try fs.digest(a, "v1");
    {
        const db = try Db.open(a, root);
        defer db.close();
        try db.begin();
        try db.put("root", "a", try db.intern("blob", "v1"));
        try db.put("root", "b", try db.intern("blob", "v1"));
        try db.commit();
        try db.begin();
        try db.put("root", "a", try db.intern("blob", "v2"));
        // Close the connection mid-transaction.
    }
    const db = try Db.open(a, root);
    defer db.close();
    try t.expectEqualStrings(id, (try db.get(Str, "root", "a")).?);
    try t.expectEqualStrings("v1", try db.object("blob", id));
    try t.expectEqual(1, (try db.keys("blob")).len);
}

test "agenticFS inventory leaves missing storage untouched and reopens a released owner" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-inventory");
    try Dir.cwd().createDir(io(), root, fs.private_dir);
    defer Dir.cwd().deleteTree(io(), root) catch {};
    try t.expectError(error.FileNotFound, Db.tryExisting(a, root));
    try t.expect(!try fs.exists(try fs.join(a, root, "owner.lock")));
    try t.expect(!try fs.exists(try fs.join(a, root, "agenticfs.sqlite")));
    {
        const db = try Db.open(a, root);
        defer db.close();
        try db.put("root", "current", "saved");
    }
    const inventory = try Db.tryExisting(a, root);
    defer inventory.close();
    try t.expectEqualStrings("saved", (try inventory.get(Str, "root", "current")).?);
}

test "agenticFS staging uses short unique siblings outside the published namespace" {
    const destination = try fs.join(t.allocator, "bases", &fs.hash("long id"));
    defer t.allocator.free(destination);
    const first = try fs.stagingPath(t.allocator, destination);
    defer t.allocator.free(first);
    const second = try fs.stagingPath(t.allocator, destination);
    defer t.allocator.free(second);
    try t.expect(!fs.eq(first, second));
    for ([_]Str{ first, second }) |stage| {
        try t.expectEqualStrings("bases", std.fs.path.dirname(stage).?);
        try t.expect(stage.len < destination.len);
        try t.expect(std.fs.path.basename(stage)[0] == '.');
    }
}

test "agenticFS portable names and links" {
    for ([_]Str{ ".git/config", "a/.GiT/hooks", "GIT~1", "../test", "a//b", "b.", "COM1.txt", "C:\\data", "/etc", "a/./b", "a/b\u{0301}" }) |path|
        try t.expectError(error.InvalidAgenticPath, fs.validate(path));
    try fs.validate("src/分支.zig");
    try fs.validateLink("src/header", "../include/header");
    try t.expectError(error.UnsafeAgenticLink, fs.validateLink("header", "link-to-root/../outside"));
    try t.expectError(error.UnsafeAgenticLink, fs.validateLink("src/header", "../../config"));
}

test "agenticFS write parents support durable creation and removal at every depth" {
    const root = temp.path("afs-sync-parent");
    try Dir.cwd().createDir(io(), root, fs.private_dir);
    defer Dir.cwd().deleteTree(io(), root) catch {};
    try t.expectError(error.FileNotFound, fs.parent(root, "missing/file", .modify));
    for ([_]Str{ "top", "src/mid", "src/lib/nested" }) |path| {
        const name = std.fs.path.basename(path);
        var created = try fs.parent(root, path, .create);
        defer created.close(io());
        try created.writeFile(io(), .{ .sub_path = name, .data = "test" });
        try afs.files.syncDir(created);
        var existing = try fs.parent(root, path, .modify);
        defer existing.close(io());
        try existing.deleteFile(io(), name);
        try afs.files.syncDir(existing);
    }
}

const git = @import("git.zig");
const tree = @import("tree.zig");

const Fixture = struct {
    a: std.mem.Allocator,
    root: Str,
    src: Str,
    data: Str,

    fn init(a: std.mem.Allocator, comptime name: Str) !Fixture {
        const root = temp.path(name);
        const f = Fixture{ .a = a, .root = root, .src = try fs.join(a, root, "main project"), .data = try fs.join(a, root, "data") };
        try Dir.cwd().createDir(io(), root, fs.private_dir);
        errdefer f.deinit();
        try git.initRepo(a, f.src, "sha1", false);
        try f.write("src/main.txt", "A\nmiddle\nmiddle\nmiddle\nmiddle\nmiddle\nZ\n");
        try f.write("run", "base\n");
        try f.write(".gitignore", "out/\n.env*\n*.db\n");
        _ = try f.command(&.{ "add", "." });
        _ = try f.command(&.{ "commit", "-qm", "initial" });
        return f;
    }
    fn deinit(f: Fixture) void {
        Dir.cwd().deleteTree(io(), f.root) catch {};
    }
    fn write(f: Fixture, path: Str, contents: Str) !void {
        var dir = try fs.parent(f.src, path, .create);
        defer dir.close(io());
        try dir.writeFile(io(), .{ .sub_path = std.fs.path.basename(path), .data = contents });
    }
    fn command(f: Fixture, args: []const Str) !Str {
        return git.cmd(f.a, f.src, args);
    }
};

test "agenticFS read-only shallow baseline and independent sparse tree" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-git");
    defer f.deinit();
    const db = try Db.open(a, f.data);
    defer db.close();
    const origin = try git.identify(a, f.src);
    const base: git.Base = .{ .id = "first", .source = origin, .protection = .copy, .ref = "refs/heads/base" };
    try git.prepare(db, base);
    const manifest = try tree.fromGit(a, try git.treeListing(a, try base.repo(db), origin.tree), 10000);
    const root = try tree.save(db, manifest.entries);
    try t.expectEqualStrings("base\n", try (try tree.lookup(db, root, "run")).?.read(db, base));
    const changed = try tree.edit(db, base, root, &.{
        .{ .path = "run", .expected_digest = &fs.hash("base\n"), .action = .rename, .to = "run2" },
        .{ .path = "src", .action = .delete, .expected_digest = (try tree.lookup(db, root, "src")).?.id },
        .{ .path = "new", .expected_digest = "", .content = "second" },
    });
    try t.expect((try tree.lookup(db, changed, "src/main.txt")) == null);
    try t.expect((try tree.lookup(db, root, "src/main.txt")) != null);
    try t.expectEqualStrings("base\n", try (try tree.lookup(db, changed, "run2")).?.read(db, base));
    try t.expectEqual(1, (try db.keys("blob")).len);
    try t.expectError(error.AgenticPathCollision, tree.edit(db, base, changed, &.{.{ .path = "New", .expected_digest = "", .content = "third" }}));
    try t.expectError(error.NotDir, tree.edit(db, base, changed, &.{.{ .path = "new/child", .expected_digest = "", .content = "third" }}));
}

const Project = afs.Project;

fn setControl(f: Fixture, enabled: bool) !void {
    const db = try afs.feature.open(f.a, f.data);
    defer db.close();
    _ = try afs.feature.set(db, enabled, null, try fs.newId(f.a), "");
}

fn openEnabled(f: Fixture, protection: git.Protection) !Project {
    try setControl(f, true);
    const p = try Project.open(f.a, f.data, "example", f.src);
    errdefer p.close();
    _ = try p.configure(.{ .protection = protection });
    return p;
}

test "agenticFS 100 forks share one protected base, no directories, no source writes, replay across restart and policy change" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-fork");
    defer f.deinit();
    const refs = try f.command(&.{"show-ref"});
    const status = try f.command(&.{ "status", "--porcelain=v2" });
    const trees = try f.command(&.{ "worktree", "list", "--porcelain" });
    try t.expect(!try Project.configured(a, f.data, "example"));
    const first: afs.New = .{ .thread_id = "a", .request_id = "fork-1" };
    var id: Str = "";
    {
        const p = try Project.open(a, f.data, "example", f.src);
        defer p.close();
        try setControl(f, false);
        try t.expectError(error.AgenticDisabled, p.create(first));
        try setControl(f, true);
        var policy = try p.configure(.{ .protection = .copy, .max_base_bytes = 4 });
        try t.expectError(error.AgenticBaseBudgetExceeded, p.create(first));
        policy.max_base_bytes = 1 << 20;
        policy = try p.configure(policy);
        const result = try p.create(first);
        id = result.workspace.id;
        const size1 = try p.db.scalar("PRAGMA page_count") * try p.db.scalar("PRAGMA page_size");
        for (2..101) |i| {
            const child = try p.create(.{ .thread_id = "a", .request_id = try std.fmt.allocPrint(a, "fork-{d}", .{i}), .enter = false });
            try t.expectEqualStrings(id, child.workspace.parent_id);
            try t.expectEqualStrings(result.workspace.root, child.workspace.root);
        }
        const size100 = try p.db.scalar("PRAGMA page_count") * try p.db.scalar("PRAGMA page_size");
        try t.expect(size100 - size1 < 1 << 20);
        try t.expectEqual(1, (try p.db.keys("base")).len);
        try t.expectEqual(0, (try p.db.keys("blob")).len);
        try t.expectEqual(2, (try p.db.keys("tree")).len);
        try t.expect(!try fs.exists(try fs.join(a, p.db.root, "runs")));
        try t.expect(!try fs.exists(try fs.join(a, p.db.root, "cache")));
        try t.expectEqualStrings(refs, try f.command(&.{"show-ref"}));
        try t.expectEqualStrings(status, try f.command(&.{ "status", "--porcelain=v2" }));
        try t.expectEqualStrings(trees, try f.command(&.{ "worktree", "list", "--porcelain" }));
        try setControl(f, false);
        _ = try p.configure(policy);
        try t.expectError(error.AgenticPolicyChanged, p.configure(policy));
    }
    try t.expect(try Project.configured(a, f.data, "example"));
    const p = try Project.open(a, f.data, "example", f.src);
    defer p.close();
    try t.expectEqualStrings(id, (try p.create(first)).workspace.id);
    try t.expectError(error.OperationIdReused, p.create(.{ .thread_id = "a", .request_id = "fork-1", .name = "changed" }));
    try t.expectError(error.AgenticDisabled, p.create(.{ .thread_id = "a", .request_id = "more" }));
    try t.expectEqual(100, (try p.list()).len);
    try t.expectEqualStrings(id, (try p.binding("a")).workspace_id);
    try Dir.cwd().deleteTree(io(), f.src);
    const base = try p.baseOf(try p.get(id));
    try base.check(p.db);
    try t.expectEqualStrings("base\n", try (try tree.lookup(p.db, base.root, "run")).?.read(p.db, base));
}

test "agenticFS batch rollback, stable child, stale revision and A-B-A binding are enforced" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-aba");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const first = try p.create(.{ .thread_id = "t", .request_id = "c1" });
    const invalid = &[_]tree.Change{ .{ .path = "new", .content = "first", .expected_digest = "" }, .{ .path = "run", .content = "second", .expected_digest = "bogus" } };
    try t.expectError(error.DigestMismatch, p.edit(first.binding, 1, "invalid", invalid));
    try t.expectEqual(0, (try p.db.keys("blob")).len);
    const v2 = try p.edit(first.binding, 1, "edit", invalid[0..1]);
    try t.expectEqualStrings(v2.root, (try p.edit(first.binding, 1, "edit", invalid[0..1])).root);
    const second = try p.create(.{ .thread_id = "t", .request_id = "c2" });
    try t.expectEqualStrings(v2.root, second.workspace.fork_root);
    const back = try p.bind(second.binding, first.workspace.id);
    try t.expectError(error.StaleWorkspaceBinding, p.edit(first.binding, 2, "late", invalid[0..1]));
    try t.expectError(error.StaleWorkspaceRevision, p.edit(back, 1, "old", invalid[0..1]));
    const v3 = try p.edit(back, 2, "undo", &.{.{ .path = "new", .action = .delete, .expected_digest = &fs.hash("first") }});
    try t.expectEqualStrings(first.workspace.root, v3.root);
    try t.expectError(error.StaleWorkspaceRevision, p.edit(back, 1, "aba", invalid[0..1]));
    try t.expectEqualStrings(v2.root, (try p.get(second.workspace.id)).root);
}

test "agenticFS borrowed baseline uses an owned direct ref and fails closed on ref loss" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-borrowed");
    defer f.deinit();
    const p = try openEnabled(f, .borrow);
    defer p.close();
    const first = try p.create(.{ .thread_id = "t", .request_id = "c1" });
    const base = try p.baseOf(first.workspace);
    try t.expect(std.mem.startsWith(u8, base.ref, "refs/kephal/agenticfs/"));
    try t.expectEqualStrings(base.source.commit, try f.command(&.{ "rev-parse", base.ref }));
    try t.expect(!try fs.exists(try fs.join(p.a, p.db.root, "bases")));
    _ = try f.command(&.{ "update-ref", "--no-deref", "-d", base.ref, base.source.commit });
    try t.expectError(error.AgenticBaseUnavailable, p.create(.{ .thread_id = "t", .request_id = "no", .source_id = "" }));
    try t.expectError(error.AgenticBaseUnavailable, p.create(.{ .thread_id = "t", .request_id = "no-child" }));
    const entry = (try tree.lookup(p.db, first.workspace.root, "run")).?;
    try t.expectError(error.AgenticBaseUnavailable, entry.read(p.db, base));
}

test "agenticFS Git export keeps an indexed subtree when the worktree replaces it with a file" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-file-over-tree");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const first = try p.create(.{ .thread_id = "t", .request_id = "start" });
    const dir = (try tree.lookup(p.db, first.workspace.root, "src")).?;
    const deleted = try p.edit(first.binding, 1, "remove", &.{.{ .action = .delete, .path = "src", .expected_digest = dir.id }});
    _ = try p.edit(first.binding, deleted.revision, "replace", &.{.{ .path = "src", .expected_digest = "", .content = "single file" }});
    const ex = try afs.recovery.exportSource(p, first.binding, "export", &.{});
    try t.expectEqualStrings("single file", (try afs.files.read(p.a, ex.path, "src")).?.bytes);
    try t.expectEqualStrings("src/main.txt", try git.cmd(p.a, ex.path, &.{ "ls-files", "--", "src" }));
}

test "agenticFS explicitly carries separate index and working versions without importing ignored or unrelated files" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-staged");
    defer f.deinit();
    try f.write("run", "staged");
    _ = try f.command(&.{ "add", "run" });
    try f.write("run", "working");
    try f.write("approved", "new");
    try f.write("private-config.json", "private");
    try f.write(".env.local", "secret");
    const status = try f.command(&.{ "status", "--porcelain=v2" });
    const p = try openEnabled(f, .copy);
    defer p.close();
    const head = (try p.create(.{ .thread_id = "t", .request_id = "first", .enter = false })).workspace;
    const base = try p.baseOf(head);
    try t.expectEqualStrings(base.root, head.root);
    try t.expectError(error.IgnoredPath, p.create(.{ .thread_id = "t", .request_id = "ignored", .include_local_changes = true, .new_files = &.{".env.local"} }));
    const result = (try p.create(.{ .thread_id = "t", .request_id = "second", .include_local_changes = true, .new_files = &.{"approved"} })).workspace;
    try t.expectEqualStrings("staged", try (try tree.lookup(p.db, result.index_root, "run")).?.read(p.db, base));
    try t.expectEqualStrings("working", try (try tree.lookup(p.db, result.root, "run")).?.read(p.db, base));
    try t.expectEqualStrings("new", try (try tree.lookup(p.db, result.root, "approved")).?.read(p.db, base));
    try t.expect((try tree.lookup(p.db, result.root, "private-config.json")) == null);
    try t.expect((try tree.lookup(p.db, result.root, ".env.local")) == null);
    try t.expectEqualStrings(status, try f.command(&.{ "status", "--porcelain=v2" }));
}

const checkout = afs.checkout;

test "agenticFS A and B have independent local Git, tags, refs, stash, leases, files and cache paths" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-activate");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const first = try p.create(.{ .thread_id = "t", .request_id = "first" });
    const edited = try p.edit(first.binding, 1, "edit", &.{
        .{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "modified", .mode = .executable },
        .{ .path = "src/extra.zig", .expected_digest = "", .content = "hello" },
    });
    const child = try p.create(.{ .thread_id = "t", .request_id = "child" });
    const b = try checkout.activate(p, child.binding);
    try t.expectError(error.StaleWorkspaceBinding, checkout.activate(p, child.binding));
    try t.expectEqualStrings("modified", (try afs.files.read(a, b.path, "run")).?.bytes);
    try t.expectEqualStrings("hello", (try afs.files.read(a, b.path, "src/extra.zig")).?.bytes);
    _ = try git.cmd(a, b.path, &.{ "branch", "shared-name" });
    _ = try git.cmd(a, b.path, &.{ "tag", "shared-name" });
    _ = try git.cmd(a, b.path, &.{ "stash", "push", "-qu" });
    try t.expectEqualStrings("base\n", (try afs.files.read(a, b.path, "run")).?.bytes);
    const back = try p.bind(b.binding, edited.id);
    const one = try checkout.activate(p, back);
    try t.expect(!fs.eq(one.cache, b.cache));
    try t.expect(!fs.eq(one.path, b.path));
    try t.expectEqualStrings("modified", (try afs.files.read(a, one.path, "run")).?.bytes);
    _ = try git.cmd(a, one.path, &.{ "branch", "shared-name" });
    _ = try git.cmd(a, one.path, &.{ "tag", "shared-name" });
    try t.expectEqualStrings("", try git.cmd(a, one.path, &.{ "stash", "list" }));
    try t.expect((try git.cmd(a, b.path, &.{ "stash", "list" })).len > 0);
    try t.expectEqualStrings("", try f.command(&.{"tag"}));
    try t.expectEqualStrings("", try f.command(&.{ "stash", "list" }));
    try t.expectEqualStrings("", try f.command(&.{ "status", "--porcelain" }));
    try t.expectEqualStrings(one.path, (try checkout.activate(p, one.binding)).path);
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(a, one.path, "run"), .data = "changed by shell" });
    const saved = try checkout.checkpoint(p, one.binding, &.{});
    try t.expect(saved.revision > edited.revision);
    try t.expectEqualStrings("changed by shell", try (try tree.lookup(p.db, saved.root, "run")).?.read(p.db, try p.baseOf(saved)));
    try t.expectError(error.WorkspaceNeedsCheckpoint, p.create(.{ .thread_id = "t", .request_id = "third" }));
}

test "agenticFS reconstructs private index and keeps read-only base after source disappears" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-restore");
    defer f.deinit();
    try f.write("run", "index");
    _ = try f.command(&.{ "add", "run" });
    try f.write("run", "working");
    const p = try openEnabled(f, .copy);
    defer p.close();
    const first = try p.create(.{ .thread_id = "t", .request_id = "first", .include_local_changes = true });
    try Dir.cwd().deleteTree(io(), f.src);
    const active = try checkout.activate(p, first.binding);
    try t.expectEqualStrings("index", try git.cmd(p.a, active.path, &.{ "show", ":run" }));
    try t.expectEqualStrings("working", (try afs.files.read(p.a, active.path, "run")).?.bytes);
    try t.expectEqualStrings(first.workspace.root, (try checkout.checkpoint(p, active.binding, &.{})).root);
}

const merge = afs.merge;
const original_text = "A\nmiddle\nmiddle\nmiddle\nmiddle\nmiddle\nZ\n";
const left_text = "AA\nmiddle\nmiddle\nmiddle\nmiddle\nmiddle\nZ\n";
const right_text = "A\nmiddle\nmiddle\nmiddle\nmiddle\nmiddle\nZZ\n";
const merged_text = "AA\nmiddle\nmiddle\nmiddle\nmiddle\nmiddle\nZZ\n";

test "agenticFS preview child into parent then merge to local preserves the original index, private data and unrelated edits" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-merge");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    try f.write("run", "staged");
    _ = try f.command(&.{ "add", "run" });
    try f.write("run", "user edited");
    try f.write(".env.local", "secret");
    try f.write("local.db", "private");
    const refs = try f.command(&.{"show-ref"});
    const parent = try p.create(.{ .thread_id = "t", .request_id = "c1" });
    _ = try p.edit(parent.binding, 1, "edit", &.{.{ .path = "src/main.txt", .expected_digest = &fs.hash(original_text), .content = left_text }});
    const child = try p.create(.{ .thread_id = "t", .request_id = "c2" });
    _ = try p.edit(child.binding, 1, "edit2", &.{.{ .path = "src/new", .expected_digest = "", .content = "child" }});
    const parent_merge = try merge.preview(p, child.binding, .{ .request_id = "p1", .require_validation = false });
    try t.expectEqual(1, parent_merge.changes.len);
    try t.expectEqualStrings(parent.workspace.id, parent_merge.target.id);
    _ = try merge.apply(p, child.binding, parent_merge.id, "apply1");
    const back = try p.bind(child.binding, parent.workspace.id);
    try f.write("src/main.txt", right_text);
    const index = try afs.files.indexDigest(p.a, try git.identify(p.a, f.src));
    const local = try merge.preview(p, back, .{ .request_id = "p2", .require_validation = false });
    try t.expect(local.clean);
    try t.expectEqual(2, local.changes.len);
    try t.expectEqualStrings("", local.target.id);
    try t.expectEqualStrings(right_text, (try afs.files.read(p.a, f.src, "src/main.txt")).?.bytes);
    try t.expect((try afs.files.read(p.a, f.src, "src/new")) == null);
    _ = try merge.apply(p, back, local.id, "apply2");
    try t.expectEqual(2, (try merge.apply(p, back, local.id, "apply2")).changed);
    try t.expectEqualStrings(merged_text, (try afs.files.read(p.a, f.src, "src/main.txt")).?.bytes);
    try t.expectEqualStrings("child", (try afs.files.read(p.a, f.src, "src/new")).?.bytes);
    try t.expectEqualStrings("user edited", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    try t.expectEqualStrings("secret", (try afs.files.read(p.a, f.src, ".env.local")).?.bytes);
    try t.expectEqualStrings("private", (try afs.files.read(p.a, f.src, "local.db")).?.bytes);
    try t.expectEqualStrings(index, try afs.files.indexDigest(p.a, try git.identify(p.a, f.src)));
    try t.expectEqualStrings(refs, try f.command(&.{"show-ref"}));
}

test "agenticFS blocks stale candidate, same-line conflict, new file collision and branch replacement" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-conflict");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const active = try p.create(.{ .thread_id = "t", .request_id = "create" });
    const b = active.binding;
    _ = try p.edit(b, 1, "e", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "A\n" }});
    const stale = try merge.preview(p, b, .{ .request_id = "p", .require_validation = false });
    try f.write("run", "B\n");
    try t.expectError(error.StaleCandidate, merge.apply(p, b, stale.id, "apply1"));
    const conflict = try merge.preview(p, b, .{ .request_id = "p2", .require_validation = false });
    try t.expect(!conflict.clean);
    try t.expectEqualStrings("run", conflict.conflicts[0]);
    try t.expectError(error.MergeConflict, merge.apply(p, b, conflict.id, "apply2"));
    try t.expectEqualStrings("B\n", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    try f.write("run", "base\n");
    _ = try p.edit(b, 2, "e2", &.{.{ .path = "added", .expected_digest = "", .content = "new" }});
    try f.write("added", "user");
    try t.expectError(error.UntrackedPathCollision, merge.preview(p, b, .{ .request_id = "p3" }));
    _ = try f.command(&.{ "switch", "-qc", "other" });
    try t.expectError(error.TargetCheckoutChanged, merge.preview(p, b, .{ .request_id = "p4" }));
}

test "agenticFS an interrupted write is recoverable, third party edits stop rollback" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try interruptedWriter(arena.allocator(), .copy);
}

test "agenticFS native distinct project IDs fence interrupted writes to the same main directory" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try interruptedWriter(arena.allocator(), .native);
}

fn interruptedWriter(a: std.mem.Allocator, protection: git.Protection) !void {
    const f = try Fixture.init(a, "afs-log");
    defer f.deinit();
    const writer = @import("writer.zig");
    const other = try Project.open(a, f.data, "other", f.src);
    defer other.close();
    var owner: Str = "";
    {
        const p = try openEnabled(f, protection);
        defer p.close();
        const initial = try p.create(.{ .thread_id = "t", .request_id = "create" });
        const b = initial.binding;
        owner = b.workspace_id;
        const held = try writer.acquire(p.db, f.src);
        defer held.close();
        try t.expectError(error.WorkspaceBusy, writer.acquire(other.db, f.src));
        const w = try p.edit(b, 1, "edit", &.{
            .{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "change1" },
            .{ .path = "src/main.txt", .expected_digest = &fs.hash(original_text), .content = "change2" },
        });
        const c = try merge.preview(p, b, .{ .request_id = "preview" });
        const changes = try afs.journal.diff(p.db, c.target.root, c.merged_root);
        var log = try afs.journal.begin(p.db, "partial", owner, "", try p.baseOf(w), c.target.disk.?, changes);
        try log.write(p.db, 1);
    }
    try t.expectError(error.WorkspaceRecoveryRequired, writer.acquire(other.db, f.src));
    const p = try Project.open(f.a, f.data, "example", f.src);
    defer p.close();
    try t.expectError(error.WorkspaceRecoveryRequired, afs.journal.checkAvailable(p.db, ""));
    try t.expectEqualStrings("change1", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    try f.write("run", "third party");
    try t.expectError(error.RecoveryConflict, afs.journal.rollback(p.db, "partial", owner));
    try t.expectEqualStrings("third party", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    try f.write("run", "change1");
    try afs.journal.rollback(p.db, "partial", owner);
    try t.expectEqualStrings("base\n", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    try afs.journal.checkAvailable(p.db, "");
    const available = try writer.acquire(other.db, f.src);
    available.finished();
    available.close();
}

const TestVerifier = struct {
    pub fn wrap(_: TestVerifier, _: std.mem.Allocator, argv: []const Str, _: Str, _: *std.process.Environ.Map) ![]const Str {
        return argv;
    }
};

test "agenticFS a clean 6..4 merge fails its actual validation while source passes, a new candidate verifies before apply" {
    try validationScenario(.copy);
}

test "agenticFS native freezes full inputs and retains failed verification across projections" {
    try validationScenario(.native);
}

fn validationScenario(protection: git.Protection) !void {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-validation");
    defer f.deinit();
    try f.write("min", "1\n");
    try f.write("max", "8\n");
    _ = try f.command(&.{ "add", "min", "max" });
    _ = try f.command(&.{ "commit", "-qm", "range" });
    const p = try openEnabled(f, protection);
    defer p.close();
    const first = try p.create(.{ .thread_id = "t", .request_id = "create" });
    const b = first.binding;
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "min", .content = "6\n", .expected_digest = &fs.hash("1\n") }});
    try f.write("max", "4\n");
    const broken = try merge.preview(p, b, .{ .request_id = "p1" });
    try t.expect(broken.clean);
    try t.expectEqual(merge.Outcome.not_run, broken.candidate_validation.state);
    try t.expectError(error.ValidationRequired, merge.apply(p, b, broken.id, "no"));
    const argv = &[_]Str{ "/bin/sh", "-c", "read min < min; read max < max; echo \"$min..$max\"; test \"$min\" -le \"$max\"" };
    const job = try afs.verify.prepare(p, b, broken.id, argv, "job");
    try t.expectError(error.VerificationInProgress, afs.verify.prepare(p, b, broken.id, argv, "duplicate"));
    defer job.cleanup();
    const report = afs.verify.run(p.a, job, TestVerifier{});
    try t.expectEqualStrings("6..8\n", report.source_output);
    try t.expectEqualStrings("6..4\n", report.candidate_output);
    const result = try afs.verify.finish(p, job, report);
    try t.expect(result.clean);
    try t.expectEqual(merge.Outcome.passed, result.source_validation.state);
    try t.expectEqual(merge.Outcome.failed, result.candidate_validation.state);
    try t.expectError(error.ValidationFailed, merge.apply(p, b, broken.id, "no2"));
    const bypass = try merge.preview(p, b, .{ .request_id = "unchecked", .require_validation = false });
    try t.expect(bypass.validation_blocked);
    try t.expectError(error.ValidationFailed, merge.apply(p, b, bypass.id, "no3"));
    const weaker = try afs.verify.prepare(p, b, bypass.id, &.{ "/bin/sh", "-c", "test -f min" }, "weaker");
    defer weaker.cleanup();
    const built = try afs.verify.finish(p, weaker, afs.verify.run(p.a, weaker, TestVerifier{}));
    try t.expectEqual(merge.Outcome.passed, built.candidate_validation.state);
    try t.expect(built.validation_blocked);
    try t.expectError(error.ValidationFailed, merge.apply(p, b, built.id, "no4"));
    try t.expectEqualStrings("1\n", (try afs.files.read(p.a, f.src, "min")).?.bytes);
    try f.write("max", "7\n");
    if (protection == .native) {
        const changed = try merge.preview(p, b, .{ .request_id = "changed", .require_validation = false });
        const weaker_again = try afs.verify.prepare(p, b, changed.id, &.{ "/bin/sh", "-c", "test -f min" }, "weaker-again");
        defer weaker_again.cleanup();
        const passed = try afs.verify.finish(p, weaker_again, afs.verify.run(p.a, weaker_again, TestVerifier{}));
        try t.expect(passed.validation_blocked);
        try t.expectError(error.ValidationFailed, merge.apply(p, b, changed.id, "unchecked-new"));
        const racing = try afs.verify.prepare(p, b, changed.id, argv, "racing");
        defer racing.cleanup();
        const results = afs.verify.run(p.a, racing, TestVerifier{});
        try f.write("max", "3\n");
        try t.expectError(error.StaleCandidate, afs.verify.finish(p, racing, results));
        try f.write("max", "7\n");
    }
    const fixed = try merge.preview(p, b, .{ .request_id = "p2" });
    const aborted = try afs.verify.prepare(p, b, fixed.id, argv, "aborted");
    defer aborted.cleanup();
    try afs.verify.interruptPending(p);
    try t.expectError(error.ValidationStale, merge.apply(p, b, fixed.id, "stale"));
    const retry = try afs.verify.prepare(p, b, fixed.id, argv, "retry");
    defer retry.cleanup();
    const ok = try afs.verify.finish(p, retry, afs.verify.run(p.a, retry, TestVerifier{}));
    try t.expectEqual(merge.Outcome.passed, ok.candidate_validation.state);
    try t.expect((try merge.apply(p, b, ok.id, "yes")).verified);
    try t.expectEqualStrings("6\n", (try afs.files.read(p.a, f.src, "min")).?.bytes);
}

test "agenticFS sealing retains private files and busy writers, then restores the exclusive path, refs and edits after cache eviction" {
    if (@import("builtin").os.tag != .macos and @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-seal");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    var config = try p.policy();
    config.idle_cache_bytes = 0;
    _ = try p.configure(config);
    const created = try p.create(.{ .thread_id = "t", .request_id = "create" });
    const active = try checkout.activate(p, created.binding);
    _ = try git.cmd(p.a, active.path, &.{ "tag", "mine" });
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(p.a, active.path, "run"), .data = "edited" });
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(p.a, active.cache, "intermediate"), .data = "cache" });
    const fast = try afs.cache.budget(p, false);
    try t.expectEqual(1, fast.unmeasured_active);
    const measured = try afs.maintenance.run(p, false, false);
    try t.expectEqual(5, measured.cache.resident_bytes);
    try t.expectEqual(0, measured.cache.unmeasured_active);
    const private = try fs.join(p.a, active.path, ".env.local");
    try Dir.cwd().writeFile(io(), .{ .sub_path = private, .data = "personal" });
    const busy = try afs.recovery.suspendWorkspace(p, active.binding, false, &.{});
    try t.expectEqualStrings("writers_not_excluded", busy.workspace.retained_reason);
    const saved_run = (try tree.lookup(p.db, busy.workspace.root, "run")).?;
    try t.expectEqualStrings("edited", try saved_run.read(p.db, try p.baseOf(busy.workspace)));
    const retained = try afs.recovery.suspendWorkspace(p, active.binding, true, &.{});
    try t.expectEqualStrings("private_files_or_metadata", retained.workspace.retained_reason);
    try t.expect(try fs.exists(private));
    try t.expect(try fs.exists(active.cache));
    try Dir.cwd().deleteFile(io(), private);
    const saved = try afs.recovery.suspendWorkspace(p, active.binding, true, &.{});
    try t.expectEqual(.suspended, saved.workspace.state);
    try t.expect(saved.released_source_bytes > 0);
    try t.expectEqual(5, saved.released_cache_bytes);
    try t.expect(!try fs.exists(try fs.join(p.a, active.path, "run")));
    try t.expect(!try fs.exists(active.cache));
    try t.expectError(error.StaleWorkspaceBinding, checkout.activate(p, active.binding));
    const restored = try checkout.activate(p, try p.binding("t"));
    try t.expectEqualStrings(active.path, restored.path);
    try t.expectEqualStrings("edited", (try afs.files.read(p.a, restored.path, "run")).?.bytes);
    try t.expectEqualStrings("mine", try git.cmd(p.a, restored.path, &.{"tag"}));
}

test "agenticFS explicitly selected non-Git sources export and merge without private files" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-select");
    defer f.deinit();
    try Dir.cwd().deleteTree(io(), try fs.join(f.a, f.src, ".git"));
    try f.write(".env.local", "secret");
    const p = try openEnabled(f, .copy);
    defer p.close();
    try t.expectError(error.CommittedGitRootRequired, p.create(.{ .thread_id = "t", .request_id = "no" }));
    const initial = try p.create(.{ .thread_id = "t", .request_id = "yes", .import_files = &.{ "run", "src/main.txt" } });
    _ = try p.edit(initial.binding, 1, "e", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "changed" }});
    const c = try merge.preview(p, initial.binding, .{ .request_id = "preview", .require_validation = false });
    _ = try merge.apply(p, initial.binding, c.id, "apply");
    try t.expectEqualStrings("changed", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    try t.expect(!try fs.exists(try fs.join(f.a, f.src, ".git")));
    try setControl(f, false);
    const exported = try afs.recovery.exportSource(p, initial.binding, "export", &.{});
    try t.expectEqualStrings("changed", (try afs.files.read(p.a, exported.path, "run")).?.bytes);
    try t.expect(!try fs.exists(try fs.join(p.a, exported.path, ".env.local")));
    try t.expect(!try fs.exists(try fs.join(p.a, exported.path, ".git")));
}

test "agenticFS GC marks checkpoint, fork and candidate roots, only frees unreachable history" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-gc");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const first = try p.create(.{ .thread_id = "one", .request_id = "create-a" });
    const b = first.binding;
    const versions = [_]Str{ "pin", "fork", "candidate", "garbage", "current" };
    var w = first.workspace;
    var digest = try fs.digest(a, "base\n");
    var child: Str = "";
    var pinned: Str = "";
    for (versions, 0..) |bytes, i| {
        w = try p.edit(b, w.revision, bytes, &.{.{ .path = "run", .expected_digest = digest, .content = bytes }});
        digest = try fs.digest(a, bytes);
        switch (i) {
            0 => pinned = (try afs.maintenance.pin(p, b, "save", "pin", &.{})).id,
            1 => child = (try p.create(.{ .thread_id = "one", .request_id = "create-b", .enter = false })).workspace.id,
            2 => _ = try afs.merge.preview(p, b, .{ .request_id = "preview" }),
            else => {},
        }
    }
    const initial = try afs.maintenance.run(p, false, false);
    try t.expect(initial.dry_run and initial.removable_objects > 0);
    const trash = try fs.digest(a, "garbage");
    try t.expect(try p.db.has("blob", trash));
    const actual = try afs.maintenance.run(p, true, true);
    try t.expectEqual(initial.removable_bytes, actual.removable_bytes);
    try t.expect(!try p.db.has("blob", trash));
    try t.expectEqualStrings("fork", try (try tree.lookup(p.db, (try p.get(child)).root, "run")).?.read(p.db, try p.baseOf(w)));
    try t.expectEqualStrings("candidate", try p.db.object("blob", try fs.digest(a, "candidate")));
    const fork = try p.create(.{ .thread_id = "two", .request_id = "pinned", .checkpoint_id = pinned });
    try t.expectEqualStrings("pin", try (try tree.lookup(p.db, fork.workspace.root, "run")).?.read(p.db, try p.baseOf(w)));
    try t.expectEqual(0, (try afs.maintenance.run(p, false, false)).removable_objects);
}

test "agenticFS cache profiles isolate versions, targets, inputs, permissions and rebuilds without deleting a busy cache" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-cache");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const first = try p.create(.{ .thread_id = "t", .request_id = "create" });
    var spec = afs.cache.Profile{ .tool = "tool/../../evil", .version = "1", .target = "native", .mode = "ci", .inputs = "deps1" };
    try t.expectError(error.WorkspaceNeedsActivation, afs.cache.select(p, first.binding, "rw", spec, "before"));
    const lease = try checkout.activate(p, first.binding);
    const b = lease.binding;
    const original = try afs.cache.select(p, b, "rw", spec, "one");
    try t.expect(!original.existing and fs.within(lease.cache, original.path));
    try t.expect(!std.mem.containsAtLeast(u8, original.path, 1, "evil"));
    try t.expect(!(try afs.cache.select(p, b, "rw", spec, "one")).existing);
    const warm = try afs.cache.select(p, b, "rw", spec, "two");
    try t.expect(warm.existing and fs.eq(warm.path, original.path));
    try t.expect(!(try afs.cache.select(p, b, "limited", spec, "three")).existing);
    inline for (.{ "tool", "version", "target", "mode", "inputs" }) |key| {
        var changed = spec;
        @field(changed, key) = "different";
        try t.expect(!fs.eq(original.path, (try afs.cache.select(p, b, "rw", changed, key)).path));
    }
    spec.fresh = true;
    const clean = try afs.cache.select(p, b, "rw", spec, "rebuild");
    try t.expect(!clean.existing and !fs.eq(clean.path, original.path));
    try t.expectEqualStrings(clean.path, (try afs.cache.select(p, b, "rw", spec, "rebuild")).path);
    spec.fresh = false;
    try t.expectError(error.StaleCacheGrant, afs.cache.select(p, b, "rw", spec, "two"));
    try t.expect(try fs.exists(original.path));
    try t.expectEqualStrings(clean.path, (try afs.cache.select(p, b, "rw", spec, "after")).path);
}

test "agenticFS a full SQLite volume cannot publish an unbacked root or drop the previous one" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-full");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    var old: Str = undefined;
    {
        const db = try Db.open(a, root);
        defer db.close();
        old = try db.intern("blob", "survives");
        try db.put("root", "live", old);
        const pages = try db.scalar("PRAGMA page_count");
        try t.expectEqual(pages, try db.scalar(try std.fmt.allocPrint(a, "PRAGMA max_page_count={d}", .{pages})));
        const content = try a.alloc(u8, 512 * 1024);
        io().random(content);
        try db.begin();
        try db.put("root", "live", try fs.digest(a, content));
        const saved = try db.intern("blob", content);
        try t.expectEqual(76, try db.bytesUsed("blob", saved));
        // Exhaust the metadata pages *after* the external object is durable.
        const long_name = try a.alloc(u8, 16 * 1024);
        @memset(long_name, 'x');
        try t.expectError(error.NoSpaceLeft, db.put("meta", "names", long_name));
        db.rollback();
    }
    const db = try Db.open(a, root);
    defer db.close();
    try t.expectEqualStrings(old, (try db.get(Str, "root", "live")).?);
    try t.expectEqualStrings("survives", try db.object("blob", old));
    try t.expectEqual(1, (try db.keys("blob")).len);
    const objects = @import("objects.zig");
    var live: objects.Ids = .empty;
    try db.markSegment("blob", old, &live);
    const inventory = try objects.inventory(db, &live);
    try t.expectEqual(1, inventory.stale.items.len);
    try inventory.retire(db);
    try t.expectEqualStrings("survives", try db.object("blob", old));
}

test "agenticFS optional clones cannot adopt dirty local bytes or writable hard links" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-clone");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    try f.write("run", "private local data");
    for ([_]bool{ false, true }, 0..) |allow, i| {
        var config = try p.policy();
        config.native_clone = allow;
        _ = try p.configure(config);
        const created = try p.create(.{ .thread_id = "t", .request_id = try std.fmt.allocPrint(a, "new{d}", .{i}), .source_id = "" });
        const active = try checkout.activate(p, created.binding);
        const count = (try p.get(created.workspace.id)).cloned_files;
        if (!allow) try t.expectEqual(0, count);
        try t.expect(count <= 2);
        try t.expectEqualStrings("base\n", (try afs.files.read(a, active.path, "run")).?.bytes);
        try t.expectEqualStrings("private local data", (try afs.files.read(a, f.src, "run")).?.bytes);
        const src = (try afs.files.read(a, f.src, "src/main.txt")).?;
        const clone = (try afs.files.read(a, active.path, "src/main.txt")).?;
        try t.expectEqualStrings(src.bytes, clone.bytes);
        try t.expect(src.stat.inode != clone.stat.inode and clone.stat.nlink == 1);
        try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(a, active.path, "src/main.txt"), .data = "branch only" });
        try t.expectEqualStrings(src.bytes, (try afs.files.read(a, f.src, "src/main.txt")).?.bytes);
    }
}

test "agenticFS selecting a new file excludes unrelated staged and working changes, later merges can update published untracked paths" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-select-new");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    try f.write("run", "staged");
    _ = try f.command(&.{ "add", "run" });
    try f.write("run", "unstaged");
    try f.write("new", "selected");
    try f.write("private", "secret");
    const original_index = try afs.files.indexDigest(a, try git.identify(a, f.src));
    const c = try p.create(.{ .thread_id = "t", .request_id = "create", .new_files = &.{"new"} });
    const w = c.workspace;
    const base = try p.baseOf(w);
    try t.expectEqualStrings(base.root, w.index_root);
    try t.expectEqualStrings("base\n", try (try tree.lookup(p.db, w.root, "run")).?.read(p.db, base));
    try t.expect((try tree.lookup(p.db, w.root, "private")) == null);
    try t.expectEqual(1, (try p.db.keys("blob")).len);
    const changed = try p.edit(c.binding, 1, "edit", &.{
        .{ .path = "new", .expected_digest = &fs.hash("selected"), .content = "edit 1" },
        .{ .path = "introduced", .expected_digest = "", .content = "applied" },
    });
    const first = try merge.preview(p, c.binding, .{ .request_id = "first", .require_validation = false });
    _ = try merge.apply(p, c.binding, first.id, "first-apply");
    _ = try p.edit(c.binding, changed.revision, "more", &.{.{ .path = "introduced", .expected_digest = &fs.hash("applied"), .content = "edit 2" }});
    const second = try merge.preview(p, c.binding, .{ .request_id = "second", .require_validation = false });
    try t.expect(second.clean);
    try t.expectEqual(1, second.changes.len);
    _ = try merge.apply(p, c.binding, second.id, "second-apply");
    try t.expectEqualStrings("edit 2", (try afs.files.read(a, f.src, "introduced")).?.bytes);
    try t.expectEqualStrings("unstaged", (try afs.files.read(a, f.src, "run")).?.bytes);
    try t.expectEqualStrings("secret", (try afs.files.read(a, f.src, "private")).?.bytes);
    try t.expectEqualStrings(original_index, try afs.files.indexDigest(a, try git.identify(a, f.src)));
}

test "agenticFS a corrupt saved payload cannot release even the first source file" {
    if (@import("builtin").os.tag != .macos and @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-verify-seal");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const a = try p.create(.{ .thread_id = "t", .request_id = "new" });
    const active = try checkout.activate(p, a.binding);
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(p.a, active.path, "src/main.txt"), .data = "only copy" });
    const w = try checkout.checkpoint(p, active.binding, &.{});
    const entry = tree.find(try tree.list(p.db, w.root), "src/main.txt").?;
    try p.db.put("blob", entry.blob, "invalid Zstd");
    try t.expectError(error.CorruptAgenticObject, afs.recovery.suspendWorkspace(p, active.binding, true, &.{}));
    try t.expectEqual(.active, (try p.get(w.id)).state);
    try t.expect(!try p.db.has("seal", w.id));
    try t.expectEqualStrings("base\n", (try afs.files.read(p.a, active.path, "run")).?.bytes);
    try t.expectEqualStrings("only copy", (try afs.files.read(p.a, active.path, "src/main.txt")).?.bytes);
    try t.expect(try fs.exists(try fs.join(p.a, active.path, ".gitignore")));
}

test "agenticFS interrupted publish and seal retain identity, reject foreign edits and resume without stale tokens" {
    if (@import("builtin").os.tag != .macos and @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-interrupted-seal");
    defer f.deinit();
    const active = blk: {
        const p = try openEnabled(f, .copy);
        defer p.close();
        const a = try p.create(.{ .thread_id = "t", .request_id = "new" });
        // Simulate interruption between publishing the staged path and lease.
        const lease = try checkout.activate(p, a.binding);
        var w = try p.get(a.binding.workspace_id);
        w.state = .preparing;
        try p.db.put("workspace", w.id, w);
        break :blk lease;
    };
    const saved = blk: {
        const p = try Project.open(f.a, f.data, "example", f.src);
        defer p.close();
        const current = try checkout.activate(p, active.binding);
        try t.expectEqualStrings(active.path, current.path);
        try t.expectError(error.StaleWorkspaceBinding, checkout.activate(p, active.binding));
        var w = (try afs.recovery.suspendWorkspace(p, current.binding, true, &.{})).workspace;
        try t.expectEqual(.suspended, w.state);
        w.state = .sealing;
        try p.db.put("workspace", w.id, w);
        try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(p.a, active.path, "run"), .data = "base\n" });
        try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(p.a, active.path, "src/main.txt"), .data = "edited after crash" });
        break :blk try p.binding("t");
    };
    const p = try Project.open(f.a, f.data, "example", f.src);
    defer p.close();
    try t.expectError(error.RecoveryConflict, checkout.activate(p, saved));
    try t.expectEqualStrings("edited after crash", (try afs.files.read(p.a, active.path, "src/main.txt")).?.bytes);
    try t.expect(!try fs.exists(try fs.join(p.a, active.path, ".gitignore")));
    try Dir.cwd().deleteFile(io(), try fs.join(p.a, active.path, "src/main.txt"));
    const restored = try checkout.activate(p, saved);
    try t.expectEqualStrings(active.path, restored.path);
    try t.expectEqualStrings(original_text, (try afs.files.read(p.a, active.path, "src/main.txt")).?.bytes);
    try t.expect(!try p.db.has("seal", saved.workspace_id));
    try t.expectError(error.StaleWorkspaceBinding, checkout.activate(p, saved));
}

fn releaseConfirmed(p: Project, kind: afs.lifecycle.Kind, id: Str, op: Str) !afs.lifecycle.Result {
    const plan = try afs.lifecycle.release(p, .{ .kind = kind, .id = id }, false, "");
    try t.expect(!plan.committed);
    const request = afs.lifecycle.Request{ .kind = kind, .id = id, .proof = plan.proof };
    const applied = try afs.lifecycle.release(p, request, true, op);
    try t.expect(applied.committed and !applied.cleanup_pending);
    const replay = try afs.lifecycle.release(p, request, true, op);
    try t.expectEqualStrings(applied.proof, replay.proof);
    return applied;
}

test "agenticFS release is explicit, rejects dependencies, preserves private additions, and reclaims only its bare repository" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-release");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const initial = afs.New{ .thread_id = "t", .request_id = "first" };
    const x = try p.create(initial);
    const base = try p.baseOf(x.workspace);
    const path = try base.repo(p.db);
    const pin = try afs.maintenance.pin(p, x.binding, "pin", "restore point", &.{});
    const y = try p.create(.{ .thread_id = "t", .request_id = "second", .checkpoint_id = pin.id });
    const preview = try afs.merge.preview(p, y.binding, .{ .request_id = "test-preview" });
    const parent = afs.lifecycle.Request{ .kind = .workspace, .id = x.workspace.id };
    const child = afs.lifecycle.Request{ .kind = .workspace, .id = y.workspace.id };
    const root = afs.lifecycle.Request{ .kind = .base, .id = base.id };
    try t.expectError(error.BaseInUse, afs.lifecycle.release(p, root, false, ""));
    try t.expectError(error.WorkspaceHasChildren, afs.lifecycle.release(p, parent, false, ""));
    try t.expectError(error.WorkspaceStillBound, afs.lifecycle.release(p, child, false, ""));
    _ = try p.bind(y.binding, "");
    try t.expectError(error.WorkspaceHasCandidates, afs.lifecycle.release(p, child, false, ""));
    _ = try releaseConfirmed(p, .candidate, preview.id, "release-candidate");
    try t.expectError(error.StaleReleasePreview, afs.lifecycle.release(p, child, true, "missing-proof"));
    _ = try releaseConfirmed(p, .workspace, y.workspace.id, "release-child");
    try t.expectError(error.WorkspaceHasCheckpoints, afs.lifecycle.release(p, parent, false, ""));
    _ = try releaseConfirmed(p, .checkpoint, pin.id, "release-pin");
    _ = try releaseConfirmed(p, .workspace, x.workspace.id, "release-parent");
    try t.expectError(error.WorkspaceReleased, p.create(initial));
    const temp_file = try fs.join(p.a, path, "foreign");
    try Dir.cwd().writeFile(io(), .{ .sub_path = temp_file, .data = "mine" });
    try t.expectError(error.UnrecognizedBaseEntry, afs.lifecycle.release(p, root, false, ""));
    try t.expect(try fs.exists(temp_file));
    try Dir.cwd().deleteFile(io(), temp_file);
    _ = try releaseConfirmed(p, .base, base.id, "release-base");
    try t.expect(!try fs.exists(path));
    try t.expectEqual(0, (try p.list()).len);
    try t.expectEqual(0, (try afs.maintenance.run(p, true, false)).live_objects);
    try t.expectEqualStrings("base\n", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    const fresh = try p.create(.{ .thread_id = "t", .request_id = "next" });
    try t.expectEqualStrings("Workspace 3", fresh.workspace.name);
    try t.expect(try fs.exists(path));
}

test "agenticFS changing a logical workspace requires a verified export before release" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-save-first");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const x = try p.create(.{ .thread_id = "t", .request_id = "first" });
    const change = afs.lifecycle.Request{ .kind = .workspace, .id = x.workspace.id };
    const local = try p.bind(x.binding, "");
    const preview = try afs.lifecycle.release(p, change, false, "");
    const selected = try p.bind(local, x.workspace.id);
    _ = try p.edit(selected, 1, "edit", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "private edit" }});
    const back = try p.bind(selected, "");
    try t.expectError(error.WorkspaceExportRequired, afs.lifecycle.release(p, change, false, ""));
    const active = try p.bind(back, x.workspace.id);
    const ex = try afs.recovery.exportSource(p, active, "export", &.{});
    _ = try p.bind(active, "");
    try t.expectError(error.StaleReleasePreview, afs.lifecycle.release(p, .{ .kind = .workspace, .id = x.workspace.id, .proof = preview.proof }, true, "stale"));
    _ = try releaseConfirmed(p, .workspace, x.workspace.id, "release");
    _ = try afs.maintenance.run(p, true, false);
    try t.expectEqualStrings("private edit", (try afs.files.read(p.a, ex.path, "run")).?.bytes);
}

test "agenticFS detaches a borrowed baseline before releasing the exact owned ref" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-detach");
    defer f.deinit();
    const p = try openEnabled(f, .borrow);
    defer p.close();
    const refs = try f.command(&.{"show-ref"});
    const x = try p.create(.{ .thread_id = "t", .request_id = "first" });
    const base = try p.baseOf(x.workspace);
    const pin = try afs.maintenance.pin(p, x.binding, "pin", "before detach", &.{});
    try t.expect(!fs.eq(refs, try f.command(&.{"show-ref"})));
    _ = try releaseConfirmed(p, .detach, base.id, "detach");
    try t.expectEqualStrings(refs, try f.command(&.{"show-ref"}));
    try t.expectEqual(.copy, (try p.baseOf(x.workspace)).protection);
    try Dir.cwd().deleteTree(io(), f.src);
    const y = try p.create(.{ .thread_id = "t", .request_id = "second", .checkpoint_id = pin.id });
    const lease = try checkout.activate(p, y.binding);
    try t.expectEqualStrings("base\n", (try afs.files.read(p.a, lease.path, "run")).?.bytes);
    _ = try p.bind(lease.binding, "");
    try t.expectError(error.WorkspaceHasPrivateState, afs.lifecycle.release(p, .{ .kind = .workspace, .id = y.workspace.id }, false, ""));
}

test "agenticFS tracked private names require host approval before protection and after revocation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-sensitive");
    defer f.deinit();
    try f.write("src/.env.local", "private fixture");
    try f.write("src/.aws/name", "scoped fixture");
    _ = try f.command(&.{ "add", "-f", "src/.env.local", "src/.aws/name" });
    _ = try f.command(&.{ "commit", "-qm", "configuration" });
    const refs = try f.command(&.{"show-ref"});
    const p = try openEnabled(f, .borrow);
    defer p.close();
    const request = afs.New{ .thread_id = "t", .request_id = "create" };
    try t.expectError(error.SourceApprovalRequired, p.create(request));
    try t.expectEqualStrings(refs, try f.command(&.{"show-ref"}));
    try t.expectEqual(0, (try p.db.keys("base")).len);
    try tree.setApprovals(p.db, &.{".env.local"});
    try t.expectError(error.SourceApprovalRequired, p.create(request));
    try tree.setApprovals(p.db, &.{ "src/.env.local", "src/.aws/name" });
    const first = try p.create(request);
    const pin = try afs.maintenance.pin(p, first.binding, "pin", "source approval", &.{});
    try tree.setApprovals(p.db, &.{});
    const base = try p.baseOf(first.workspace);
    const original = first.workspace.root;
    const dir = (try tree.lookup(p.db, original, "src/.aws")).?;
    try t.expectError(error.SourceApprovalRequired, tree.edit(p.db, base, original, &.{.{ .action = .rename, .path = "src/.env.local", .to = "public", .expected_digest = &fs.hash("private fixture") }}));
    try t.expectError(error.SourceApprovalRequired, tree.edit(p.db, base, original, &.{.{ .action = .rename, .path = "src/.aws", .to = "other", .expected_digest = dir.id }}));
    try t.expectError(error.SourceApprovalRequired, p.create(.{ .thread_id = "t", .request_id = "from-pin", .checkpoint_id = pin.id }));
    try t.expectError(error.SourceApprovalRequired, p.create(.{ .thread_id = "t", .request_id = "root", .source_id = "" }));
    try t.expectEqual(1, (try p.list()).len);
}

test "agenticFS a suspended parent receives snapshot edits and a child merge before activation" {
    if (@import("builtin").os.tag != .macos and @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-suspended-parent");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const a = try p.create(.{ .thread_id = "t", .request_id = "parent" });
    const active = try checkout.activate(p, a.binding);
    _ = try afs.recovery.suspendWorkspace(p, active.binding, true, &.{});
    const b = try p.binding("t");
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "saved while idle" }});
    const child = try p.create(.{ .thread_id = "t", .request_id = "child" });
    _ = try p.edit(child.binding, 1, "edit-child", &.{.{ .path = "added", .expected_digest = "", .content = "from child" }});
    const c = try merge.preview(p, child.binding, .{ .request_id = "preview", .require_validation = false });
    _ = try merge.apply(p, child.binding, c.id, "publish");
    _ = try afs.maintenance.run(p, true, false);
    const parent = try checkout.activate(p, try p.bind(child.binding, b.workspace_id));
    try t.expectEqualStrings("saved while idle", (try afs.files.read(p.a, parent.path, "run")).?.bytes);
    try t.expectEqualStrings("from child", (try afs.files.read(p.a, parent.path, "added")).?.bytes);
}

test "agenticFS global idle budget skips busy projects and stale grants, preserving active caches" {
    if (@import("builtin").os.tag != .macos and @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-global");
    defer f.deinit();
    try setControl(f, true);
    var paths: [3]Str = undefined;
    var old: afs.cache.Grant = undefined;
    for ([_]Str{ "one", "two", "three" }, 0..) |id, i| {
        const p = try Project.open(f.a, f.data, id, f.src);
        defer p.close();
        const created = try p.create(.{ .thread_id = id, .request_id = "create" });
        const active = try checkout.activate(p, created.binding);
        paths[i] = active.cache;
        try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(p.a, active.cache, "item"), .data = "cache" });
        if (i == 2) continue;
        const sealed = try afs.recovery.suspendWorkspace(p, active.binding, true, &.{});
        try t.expectEqual(.suspended, sealed.workspace.state);
        if (i == 0) old = (try p.db.get(afs.cache.Grant, "cache", active.binding.workspace_id)).?;
    }
    const inventory = try afs.global_cache.maintain(f.a, f.data, .{}, false);
    try t.expectEqual(10, inventory.idle_bytes);
    try t.expectEqual(3, inventory.projects);
    try t.expect(inventory.idle_budget == null);
    {
        const p = try Project.open(f.a, f.data, "one", f.src);
        defer p.close();
        const initial = try afs.global_cache.maintain(f.a, f.data, .{ .idle_cache_bytes = 0 }, true);
        try t.expectEqual(1, initial.skipped_projects);
        try t.expectEqual(5, initial.removed_bytes);
        try t.expect(!try fs.exists(paths[1]));
        _ = try checkout.activate(p, try p.binding("one"));
        try t.expectError(error.StaleCacheGrant, afs.cache.evict(p, old));
        try t.expect(try fs.exists(paths[0]));
        _ = try afs.recovery.suspendWorkspace(p, try p.binding("one"), true, &.{});
    }
    const again = (try afs.global_cache.afterSuspend(f.a, f.data)).?;
    try t.expectEqual(5, again.removed_bytes);
    try t.expect(!try fs.exists(paths[0]));
    try t.expect(try fs.exists(paths[2]));
    _ = try afs.global_cache.maintain(f.a, f.data, .{ .reset = true }, true);
    try t.expect(try afs.global_cache.afterSuspend(f.a, f.data) == null);
}

fn setMode(f: Fixture, path: Str, mode: u16) !void {
    const file = try Dir.cwd().openFile(io(), try fs.join(f.a, f.src, path), .{ .follow_symlinks = false });
    defer file.close(io());
    try file.setPermissions(io(), .fromMode(mode));
}

test "agenticFS previews bind permission bits and rollback restores a deleted private file without widening access" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-permissions");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const initial = try p.create(.{ .thread_id = "one", .request_id = "first" });
    const b = initial.binding;
    const w = try p.edit(b, 1, "delete", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .action = .delete }});
    try setMode(f, "run", 0o644);
    const stale = try merge.preview(p, b, .{ .request_id = "old", .require_validation = false });
    try setMode(f, "run", 0o600);
    try t.expectError(error.StaleCandidate, merge.apply(p, b, stale.id, "do-not-delete"));
    const candidate = try merge.preview(p, b, .{ .request_id = "current" });
    const patches = try afs.journal.diff(p.db, candidate.target.root, candidate.merged_root);
    var log = try afs.journal.beginChecked(p.db, "interrupted", w.id, "", try p.baseOf(w), candidate.target.disk.?, patches, candidate.patch_digest);
    try log.write(p.db, 1);
    try t.expect(try afs.files.read(p.a, f.src, "run") == null);
    try afs.journal.rollback(p.db, "interrupted", w.id);
    const restored = (try afs.files.read(p.a, f.src, "run")).?;
    try t.expectEqualStrings("base\n", restored.bytes);
    try t.expectEqual(0o600, restored.stat.permissions.toMode() & 0o7777);
    _ = try p.edit(b, w.revision, "new-edit", &.{.{ .path = "run", .content = "private\n", .expected_digest = "" }});
    const edit = try merge.preview(p, b, .{ .request_id = "update", .require_validation = false });
    _ = try merge.apply(p, b, edit.id, "publish");
    const updated = (try afs.files.read(p.a, f.src, "run")).?;
    try t.expectEqualStrings("private\n", updated.bytes);
    try t.expectEqual(0o600, updated.stat.permissions.toMode() & 0o7777);
}

test "agenticFS three-way rename carries the target edit and binary and delete-modify conflicts stay in preview" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-rename-conflicts");
    defer f.deinit();
    try f.write("icon.bin", "\x00\xff\x10");
    _ = try f.command(&.{ "add", "icon.bin" });
    _ = try f.command(&.{ "commit", "-qm", "binary" });
    const p = try openEnabled(f, .copy);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "one", .request_id = "first" })).binding;
    const w = try p.edit(b, 1, "rename", &.{.{ .path = "src/main.txt", .to = "src/moved.txt", .action = .rename, .expected_digest = &fs.hash(original_text) }});
    try f.write("src/main.txt", left_text);
    const renamed = try merge.preview(p, b, .{ .request_id = "renamed", .require_validation = false });
    try t.expect(renamed.clean);
    try t.expectEqual(2, renamed.changes.len);
    _ = try merge.apply(p, b, renamed.id, "publish");
    try t.expect(try afs.files.read(p.a, f.src, "src/main.txt") == null);
    try t.expectEqualStrings(left_text, (try afs.files.read(p.a, f.src, "src/moved.txt")).?.bytes);
    _ = try p.edit(b, w.revision, "conflicting", &.{
        .{ .path = "run", .expected_digest = &fs.hash("base\n"), .action = .delete },
        .{ .path = "icon.bin", .expected_digest = &fs.hash("\x00\xff\x10"), .content = "\x00aaa" },
    });
    try f.write("run", "local edit");
    try f.write("icon.bin", "\x00bbb");
    const conflict = try merge.preview(p, b, .{ .request_id = "conflict", .require_validation = false });
    try t.expect(!conflict.clean);
    try t.expectEqual(2, conflict.conflicts.len);
    try t.expectError(error.MergeConflict, merge.apply(p, b, conflict.id, "blocked"));
    try t.expectEqualStrings("local edit", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    try t.expectEqualStrings("\x00bbb", (try afs.files.read(p.a, f.src, "icon.bin")).?.bytes);
}

test "agenticFS custom attributes block destructive publication and prevent sealing" {
    const os = @import("builtin").os.tag;
    if (!os.isDarwin() and os != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-attributes");
    defer f.deinit();
    const Attr = struct {
        fn set(a: std.mem.Allocator, dir: Str) !void {
            const file = try Dir.cwd().openFile(io(), try fs.join(a, dir, "run"), .{ .follow_symlinks = false });
            defer file.close(io());
            const key = "user.kephal.example";
            const result = if (os.isDarwin()) blk: {
                const Mac = struct {
                    extern "c" fn fsetxattr(c_int, [*:0]const u8, [*]const u8, usize, u32, c_int) c_int;
                };
                break :blk Mac.fsetxattr(file.handle, key, "custom", 6, 0, 0);
            } else blk: {
                const Linux = struct {
                    extern "c" fn fsetxattr(c_int, [*:0]const u8, [*]const u8, usize, c_int) c_int;
                };
                break :blk Linux.fsetxattr(file.handle, key, "custom", 6, 0);
            };
            if (result != 0) return error.SkipZigTest;
        }
    };
    const p = try openEnabled(f, .copy);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "one", .request_id = "first" })).binding;
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "run", .content = "new", .expected_digest = &fs.hash("base\n") }});
    const candidate = try merge.preview(p, b, .{ .request_id = "before", .require_validation = false });
    try Attr.set(f.a, f.src);
    try t.expectError(error.UnsupportedWorkspaceMetadata, merge.apply(p, b, candidate.id, "blocked"));
    try t.expectEqualStrings("base\n", (try afs.files.read(p.a, f.src, "run")).?.bytes);
    const active = try checkout.activate(p, b);
    try Attr.set(f.a, active.path);
    const retained = try afs.recovery.suspendWorkspace(p, active.binding, true, &.{});
    try t.expectEqualStrings("private_files_or_metadata", retained.workspace.retained_reason);
    try t.expectEqualStrings("new", (try afs.files.read(p.a, active.path, "run")).?.bytes);
}

test "agenticFS low disk reserve reclaims only sealed managed cache, checks free space again and never touches live caches" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-pressure");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const a = try checkout.activate(p, (try p.create(.{ .thread_id = "one", .request_id = "one" })).binding);
    const b = try checkout.activate(p, (try p.create(.{ .thread_id = "two", .request_id = "two" })).binding);
    for ([_]Str{ a.cache, b.cache }) |dir|
        try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(f.a, dir, "cache"), .data = "object" });
    _ = try afs.recovery.suspendWorkspace(p, a.binding, true, &.{});
    try t.expect(try fs.exists(a.cache));
    var policy = try p.policy();
    policy.reserve_bytes = std.math.maxInt(u64);
    _ = try p.configure(policy);
    _ = try afs.maintenance.run(p, false, false);
    try t.expect(try fs.exists(a.cache));
    try t.expectError(error.NoSpaceLeft, afs.cache.requireSpace(p, 1024));
    try t.expect(!try fs.exists(a.cache));
    try t.expectEqualStrings("object", (try afs.files.read(f.a, b.cache, "cache")).?.bytes);
}

test "agenticFS path copies touch only the edited ancestors, skip equal subtrees and never resurrect deleted descendants" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-path-copy");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const db = try Db.open(a, root);
    defer db.close();
    const base = git.Base{ .id = "tree", .source = .{ .path = root, .inode = try fs.inode(root) }, .protection = .files };
    const count = 256;
    const original = try a.alloc(tree.Entry, count + 2);
    try db.begin();
    for (original[0..count], 0..) |*file, i| {
        const path = try std.fmt.allocPrint(a, "vendor/lib-{d}/src/library", .{i});
        file.* = try tree.store(db, base, path, .file, "shared");
    }
    original[count] = try tree.store(db, base, "src/old/first", .file, "before");
    original[count + 1] = try tree.store(db, base, "src/old/second", .file, "second");
    const before = try tree.save(db, original);
    try db.commit();
    const vendor = (try tree.lookup(db, before, "vendor")).?.id;
    const changes = [_]tree.Change{
        .{ .path = "src/old/first", .expected_digest = &fs.hash("before"), .content = "after" },
        .{ .path = "src/old/third", .expected_digest = "", .content = "added" },
    };
    // Make reads of the unrelated subtree fail inside a rolled-back transaction.
    // Neither a narrow edit nor a comparison should request its payload.
    {
        try db.begin();
        defer db.rollback();
        try db.remove("tree", vendor);
        try t.expectError(error.MissingAgenticObject, tree.list(db, before));
        const after = try tree.edit(db, base, before, &changes);
        const diff = try afs.journal.diff(db, before, after);
        try t.expectEqual(2, diff.len);
        try t.expectEqualStrings("src/old/first", diff[0].path);
        try t.expectEqualStrings("src/old/third", diff[1].path);
    }
    const old_nodes = (try db.keys("tree")).len;
    const after = try tree.edit(db, base, before, &changes);
    try t.expectEqual(old_nodes + 3, (try db.keys("tree")).len);
    try t.expectEqualStrings(vendor, (try tree.lookup(db, after, "vendor")).?.id);
    try t.expectEqualStrings(after, try tree.save(db, try tree.list(db, after)));
    const recreated = try tree.edit(db, base, after, &.{
        .{ .path = "src/old", .expected_digest = (try tree.lookup(db, after, "src/old")).?.id, .action = .delete },
        .{ .path = "src/old/new", .expected_digest = "", .content = "new" },
    });
    try t.expectEqual(count + 1, (try tree.list(db, recreated)).len);
    try t.expect((try tree.lookup(db, recreated, "src/old/first")) == null);
    try t.expectEqualStrings("new", try (try tree.lookup(db, recreated, "src/old/new")).?.read(db, base));
    const renamed = try tree.edit(db, base, recreated, &.{.{ .path = "src", .expected_digest = (try tree.lookup(db, recreated, "src")).?.id, .action = .rename, .to = "lib" }});
    const patch = try afs.journal.diff(db, recreated, renamed);
    try t.expectEqual(2, patch.len);
    try t.expectEqualStrings("lib/old/new", patch[0].path);
    try t.expectEqualStrings("src/old/new", patch[1].path);
    try t.expectEqualStrings("before", try (try tree.lookup(db, before, "src/old/first")).?.read(db, base));
}

test "agenticFS host-selected private text survives partial migration and restart without entering a fork, export or object store" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-private");
    defer f.deinit();
    const names = [_]Str{ ".env.local", "cfg/settings.json" };
    const values = [_]Str{ "fixture-value=not-sent-to-source\n", "{\"setting\":\"private example\"}" };
    var owner: Str = "";
    var path: Str = "";
    var identities: [2]u64 = undefined;
    {
        const p = try openEnabled(f, .copy);
        defer p.close();
        const a = try checkout.activate(p, (try p.create(.{ .thread_id = "one", .request_id = "create" })).binding);
        path = a.path;
        owner = a.binding.workspace_id;
        for (names, values, 0..) |name, bytes, i| {
            var dir = try fs.parent(path, name, .create);
            defer dir.close(io());
            try dir.writeFile(io(), .{ .sub_path = std.fs.path.basename(name), .data = bytes, .flags = .{ .permissions = fs.private_file } });
            identities[i] = @intCast((try afs.files.read(f.a, path, name)).?.stat.inode);
        }
        try t.expectError(error.PrivateSourceCollision, afs.recovery.suspendSelected(p, a.binding, true, .{ .new_files = &.{names[1]}, .private_files = &names }));
        try t.expectError(error.PrivateSourceCollision, afs.recovery.suspendSelected(p, a.binding, true, .{ .private_files = &.{"run"} }));
        const database = try fs.join(f.a, path, "local.db");
        try Dir.cwd().writeFile(io(), .{ .sub_path = database, .data = "SQLite format 3\x00" });
        const retained = try afs.recovery.suspendSelected(p, a.binding, true, .{ .private_files = &.{ names[0], names[1], "local.db" } });
        try t.expectEqualStrings("unsupported_private_file", retained.workspace.retained_reason);
        try t.expect(try fs.exists(database));
        for (names) |name| try t.expect(try fs.exists(try fs.join(f.a, path, name)));
        try Dir.cwd().deleteFile(io(), database);
        const result = try afs.recovery.suspendSelected(p, a.binding, true, .{ .private_files = &names });
        try t.expectEqual(.suspended, result.workspace.state);
        try t.expectEqual(2, result.preserved_private_files);
        for (names, values) |name, bytes| {
            try t.expect(!try fs.exists(try fs.join(p.a, path, name)));
            try t.expect(!try p.db.has("blob", &fs.hash(bytes)));
            try t.expect(try tree.lookup(p.db, result.workspace.root, name) == null);
        }
        const saved = (try p.db.get(afs.recovery.Seal, "seal", owner)).?;
        const b = try p.create(.{ .thread_id = "child", .request_id = "child", .source_id = owner, .saved = true });
        const child = try checkout.activate(p, b.binding);
        const exported = try afs.recovery.exportSource(p, try p.binding("one"), "export", &.{});
        for (names) |name| {
            try t.expect(!try fs.exists(try fs.join(f.a, child.path, name)));
            try t.expect(!try fs.exists(try fs.join(f.a, exported.path, name)));
        }
        try t.expectError(error.PrivateSourceCollision, p.edit(try p.binding("one"), result.workspace.revision, "collision", &.{.{ .path = names[1], .expected_digest = "", .content = "source now?" }}));
        // Simulate a kill between the two private renames during restore.
        try afs.private_files.transfer(p, owner, path, saved.private_files[0..1], .restore);
        try t.expect(try fs.exists(try fs.join(f.a, path, names[0])));
        try t.expect(!try fs.exists(try fs.join(f.a, path, names[1])));
    }
    const p = try Project.open(f.a, f.data, "example", f.src);
    defer p.close();
    const b = try p.binding("one");
    const blocker = try fs.join(f.a, path, names[1]);
    try Dir.cwd().writeFile(io(), .{ .sub_path = blocker, .data = "late private write" });
    try t.expectError(error.RecoveryConflict, checkout.activate(p, b));
    try t.expectEqualStrings("late private write", (try afs.files.read(f.a, path, names[1])).?.bytes);
    try Dir.cwd().deleteFile(io(), blocker);
    const active = try checkout.activate(p, b);
    for (names, values, identities) |name, bytes, inode| {
        const file = (try afs.files.read(f.a, active.path, name)).?;
        try t.expectEqual(inode, file.stat.inode);
        try t.expectEqualStrings(bytes, file.bytes);
        try t.expectEqual(0o600, file.stat.permissions.toMode() & 0o777);
    }
    try t.expect(!try p.db.has("seal", owner));
}

test "agenticFS keep_sources preserves untouched file identities, pins recovery data and allows cache eviction" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-warm");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "w", .request_id = "create" })).binding;
    _ = try p.edit(b, 1, "edited", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "v1" }});
    var active = try checkout.activate(p, b);
    const name = "src/main.txt";
    const original = (try afs.files.read(f.a, active.path, name)).?.stat;
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(f.a, active.cache, "object"), .data = "hot" });
    const warm: afs.recovery.SuspendOptions = .{ .keep_sources = true };
    const first = try afs.recovery.suspendSelected(p, active.binding, true, warm);
    try t.expect(first.workspace.kept_sources and first.workspace.state == .suspended);
    try t.expectEqual(0, first.released_source_bytes);
    try t.expectEqual(3, (try afs.cache.budget(p, false)).idle_bytes);
    try t.expectError(error.StaleWorkspaceBinding, checkout.activate(p, active.binding));
    const now = try p.binding("w");
    _ = try p.edit(now, first.workspace.revision, "while-asleep", &.{
        .{ .path = "run", .expected_digest = &fs.hash("v1"), .content = "v2" },
        .{ .path = "src/extra", .expected_digest = "", .content = "added" },
    });
    _ = try afs.maintenance.run(p, true, true);
    try t.expect(try p.db.has("blob", &fs.hash("v1")));
    const late = try fs.join(f.a, active.path, "run");
    try Dir.cwd().writeFile(io(), .{ .sub_path = late, .data = "late writer" });
    try t.expectError(error.RecoveryConflict, checkout.activate(p, now));
    try t.expectEqualStrings("late writer", (try afs.files.read(f.a, active.path, "run")).?.bytes);
    try Dir.cwd().writeFile(io(), .{ .sub_path = late, .data = "v1" });
    active = try checkout.activate(p, now);
    try t.expectEqualStrings("v2", (try afs.files.read(f.a, active.path, "run")).?.bytes);
    try t.expectEqualStrings("added", (try afs.files.read(f.a, active.path, "src/extra")).?.bytes);
    try t.expectEqualStrings("hot", (try afs.files.read(f.a, active.cache, "object")).?.bytes);
    var policy = try p.policy();
    policy.idle_cache_bytes = 0;
    _ = try p.configure(policy);
    const second = try afs.recovery.suspendSelected(p, active.binding, true, warm);
    try t.expectEqual(3, second.released_cache_bytes);
    try t.expect(!try fs.exists(active.cache));
    const resumed = try checkout.activate(p, try p.binding("w"));
    try t.expect(!try fs.exists(try fs.join(f.a, resumed.cache, "object")));
    const kept = (try afs.files.read(f.a, resumed.path, name)).?.stat;
    try t.expectEqual(original.inode, kept.inode);
    try t.expectEqual(original.mtime.nanoseconds, kept.mtime.nanoseconds);
    try t.expect(!(try p.get(b.workspace_id)).kept_sources);
    _ = try afs.maintenance.run(p, true, false);
    try t.expect(!try p.db.has("blob", &fs.hash("v1")));
}

test "agenticFS validates a selected source, preserves the other edits and rejects rename changes outside the chosen paths" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-scope");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "w", .request_id = "new" })).binding;
    _ = try p.edit(b, 1, "two", &.{
        .{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "selected\n" },
        .{ .path = "src/main.txt", .expected_digest = &fs.hash(original_text), .content = left_text },
    });
    try t.expectError(error.InvalidMergeScope, merge.preview(p, b, .{ .request_id = "empty", .paths = &.{} }));
    try t.expectError(error.UnchangedMergePath, merge.preview(p, b, .{ .request_id = "wrong", .paths = &.{"missing"} }));
    const first = try merge.preview(p, b, .{ .request_id = "first", .paths = &.{"run"} });
    try t.expect(!fs.eq(first.source.root, first.sourceRoot()));
    try t.expectEqual(1, first.changes.len);
    try t.expectEqualStrings("run", first.changes[0]);
    try t.expectError(error.NotInCandidate, afs.selection.inspect(p, b, first.id, "src/main.txt"));
    _ = try afs.maintenance.run(p, true, false);
    const job = try afs.verify.prepare(p, b, first.id, &.{ "/bin/sh", "-c", "read a < run && read b < src/main.txt && test \"$a/$b\" = selected/A" }, "verify");
    defer job.cleanup();
    const checked = try afs.verify.finish(p, job, afs.verify.run(f.a, job, TestVerifier{}));
    try t.expectEqualStrings(first.sourceRoot(), checked.source_validation.input);
    try t.expect(checked.source_validation.state == .passed and checked.candidate_validation.state == .passed);
    _ = try merge.apply(p, b, first.id, "first-apply");
    try t.expectEqualStrings(original_text, (try afs.files.read(f.a, f.src, "src/main.txt")).?.bytes);
    try t.expectEqualStrings("selected\n", (try afs.files.read(f.a, f.src, "run")).?.bytes);
    const next = try merge.preview(p, b, .{ .request_id = "remaining", .require_validation = false });
    try t.expectEqual(1, next.changes.len);
    try t.expectEqualStrings("src/main.txt", next.changes[0]);
    _ = try f.command(&.{ "mv", "src/main.txt", "src/new.txt" });
    try t.expectError(error.MergeExceedsScope, merge.preview(p, b, .{ .request_id = "outside", .paths = &.{"src/main.txt"} }));
    try t.expectEqualStrings(original_text, (try afs.files.read(f.a, f.src, "src/new.txt")).?.bytes);
    _ = try f.command(&.{ "mv", "src/new.txt", "src/main.txt" });
    const correct = try merge.preview(p, b, .{ .request_id = "remaining-2", .require_validation = false });
    _ = try merge.apply(p, b, correct.id, "second-apply");
    try t.expectEqualStrings(left_text, (try afs.files.read(f.a, f.src, "src/main.txt")).?.bytes);
    try t.expectEqual(0, (try merge.preview(p, b, .{ .request_id = "nothing-left" })).changes.len);
}

test "agenticFS inspect and resolve use frozen conflict inputs, block stale answers and require fresh validation" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-resolve");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "one", .request_id = "start" })).binding;
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "agent\n" }});
    try f.write("run", "local\n");
    const conflict = try merge.preview(p, b, .{ .request_id = "conflict", .paths = &.{"run"} });
    try t.expect(!conflict.clean);
    const review = try afs.selection.inspect(p, b, conflict.id, "run");
    try t.expect(review.conflict);
    try t.expectEqualStrings("base\n", review.base.?.content.?);
    try t.expectEqualStrings("agent\n", review.source.?.content.?);
    try t.expectEqualStrings("local\n", review.target.?.content.?);
    try t.expectError(error.NotInCandidate, afs.selection.inspect(p, b, conflict.id, ".gitignore"));
    try t.expectError(error.IncompleteConflictResolution, merge.preview(p, b, .{ .request_id = "missing", .candidate_id = conflict.id }));
    try t.expectError(error.InvalidConflictResolution, merge.preview(p, b, .{ .request_id = "wrong", .candidate_id = conflict.id, .resolutions = &.{.{ .path = "src/main.txt", .take = .source }} }));
    const decision = merge.Preview{ .request_id = "resolve", .candidate_id = conflict.id, .resolutions = &.{.{ .path = "run", .take = .text, .content = "both\n" }} };
    try f.write("run", "third\n");
    try t.expectError(error.StaleCandidate, merge.preview(p, b, decision));
    try t.expectEqualStrings("local\n", (try afs.selection.inspect(p, b, conflict.id, "run")).target.?.content.?);
    try f.write("run", "local\n");
    const chosen = try merge.preview(p, b, decision);
    try t.expectEqualStrings(chosen.id, (try merge.preview(p, b, decision)).id);
    try t.expect(chosen.clean and chosen.require_validation);
    try t.expectEqualStrings(conflict.id, chosen.resolved_from);
    try t.expect(!(try merge.get(p, conflict.id)).clean);
    try t.expectError(error.ValidationRequired, merge.apply(p, b, chosen.id, "before-check"));
    try t.expectEqualStrings("local\n", (try afs.files.read(f.a, f.src, "run")).?.bytes);
    const job = try afs.verify.prepare(p, b, chosen.id, &.{ "/bin/sh", "-c", "read v < run && echo \"$v\" && test \"$v\" != local" }, "checks");
    defer job.cleanup();
    const report = afs.verify.run(f.a, job, TestVerifier{});
    try t.expectEqualStrings("agent\n", report.source_output);
    try t.expectEqualStrings("both\n", report.candidate_output);
    _ = try afs.verify.finish(p, job, report);
    _ = try merge.apply(p, b, chosen.id, "write");
    try t.expectEqualStrings("both\n", (try afs.files.read(f.a, f.src, "run")).?.bytes);
    try t.expectEqualStrings("base", try f.command(&.{ "show", ":run" }));
}

test "agenticFS each failed verification needs its own successful rerun on the same source and merge" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = try Fixture.init(arena.allocator(), "afs-separate-verification");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "t", .request_id = "new" })).binding;
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "changed\n" }});
    const initial = try merge.preview(p, b, .{ .request_id = "preview" });
    const first = try fs.join(p.a, f.root, "first-ready");
    const second = try fs.join(p.a, f.root, "second-ready");
    for ([_]Str{ first, second, second, first }, 0..) |flag, index| {
        if (index >= 2) try Dir.cwd().writeFile(io(), .{ .sub_path = flag, .data = "" });
        const args = &[_]Str{ "/bin/sh", "-c", "test -f \"$1\"", "probe", flag };
        const job = try afs.verify.prepare(p, b, initial.id, args, try fs.newId(p.a));
        defer job.cleanup();
        const c = try afs.verify.finish(p, job, afs.verify.run(p.a, job, TestVerifier{}));
        try t.expectEqual(index >= 2, c.candidate_validation.state == .passed);
        try t.expectEqual(index != 3, c.validation_blocked);
        if (index != 3) try t.expectError(error.ValidationFailed, merge.apply(p, b, c.id, "publish"));
    }
    _ = try merge.apply(p, b, initial.id, "publish");
    try t.expectEqualStrings("changed\n", (try afs.files.read(p.a, f.src, "run")).?.bytes);
}

fn chunkFixture(a: std.mem.Allocator) ![]u8 {
    const data = try a.alloc(u8, 512 << 10);
    var generator = std.Random.DefaultPrng.init(73652);
    generator.random().bytes(data);
    for (data) |*b| b.* = 'a' + b.* % 26;
    return data;
}

test "agenticFS chunked edits share data across forks, survive policy changes, GC and activation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-chunked-gc");
    defer f.deinit();
    const first = try chunkFixture(a);
    const next = try std.mem.concat(a, u8, &.{ first[0..75000], "one inserted line\n", first[75000..] });
    const id = try fs.digest(a, first);
    const next_id = try fs.digest(a, next);
    var child_id: Str = "";
    {
        const p = try Project.open(a, f.data, "example", f.src);
        defer p.close();
        try setControl(f, true);
        const policy = try p.configure(.{ .chunk_large_files = true });
        const b = (try p.create(.{ .thread_id = "t", .request_id = "new" })).binding;
        const w = try p.edit(b, 1, "e1", &.{.{ .path = "big", .content = first, .expected_digest = "" }});
        try t.expect(!try p.db.has("blob", id) and try p.db.has("manifest", id));
        const count = (try p.db.keys("chunk")).len;
        try t.expect(count >= 16 and count <= 64);
        try t.expectEqual(0, try p.db.scalar("SELECT count(*) FROM records WHERE kind IN ('blob','chunk') AND length(value)<>76"));
        const child = try p.create(.{ .thread_id = "t", .request_id = "fork", .enter = false });
        child_id = child.workspace.id;
        _ = try p.edit(b, w.revision, "e2", &.{.{ .path = "big", .content = next, .expected_digest = id }});
        const updated = (try p.db.keys("chunk")).len;
        try t.expect(updated > count and updated < count + count / 2);
        try t.expectEqualStrings(next, try p.db.object("blob", next_id));
        try setControl(f, false);
        _ = try p.configure(.{ .chunk_large_files = false, .revision = policy.revision });
        try t.expectEqualStrings(next_id, try p.db.intern("blob", next));
        try t.expect(!try p.db.has("blob", next_id));
        _ = try afs.maintenance.run(p, true, true);
        try t.expectEqualStrings(first, try p.db.object("blob", id));
        try t.expectEqualStrings(next, try p.db.object("blob", next_id));
    }
    const p = try Project.open(a, f.data, "example", f.src);
    defer p.close();
    try t.expect(!(try p.policy()).chunk_large_files);
    try t.expectError(error.WorkspaceExportRequired, afs.lifecycle.release(p, .{ .kind = .workspace, .id = child_id }, false, ""));
    const current = try p.binding("t");
    const selected = try p.bind(current, child_id);
    const backup = try afs.recovery.exportSource(p, selected, "export-child", &.{});
    _ = try p.bind(selected, current.workspace_id);
    _ = try releaseConfirmed(p, .workspace, child_id, "release-branch");
    _ = try afs.maintenance.run(p, true, true);
    try t.expect(!try p.db.has("manifest", id));
    try t.expectEqualStrings(first, (try afs.files.read(a, backup.path, "big")).?.bytes);
    try t.expectEqualStrings(next, try p.db.object("blob", next_id));
    const active = try afs.checkout.activate(p, try p.binding("t"));
    try t.expectEqualStrings(next, (try afs.files.read(a, active.path, "big")).?.bytes);
    const exported = try afs.recovery.exportSource(p, active.binding, "export", &.{});
    try t.expectEqualStrings(next, (try afs.files.read(a, exported.path, "big")).?.bytes);
}

test "agenticFS chunked writes roll back after interruption and disk full, tiny encodings stay whole" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-chunked-abort");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const bytes = try chunkFixture(a);
    const tiny = try a.alloc(u8, bytes.len);
    @memset(tiny, 'a');
    const id = try fs.digest(a, bytes);
    {
        const db = try Db.open(a, root);
        defer db.close();
        try db.put("meta", "policy", afs.Policy{ .chunk_large_files = true });
        const compact = try db.intern("blob", tiny);
        try t.expect(try db.has("blob", compact) and !try db.has("manifest", compact));
        try db.begin();
        try t.expectEqualStrings(id, try db.intern("blob", bytes));
        try t.expect(try db.has("manifest", id));
        // Closing a connection before COMMIT emulates an interrupted write.
    }
    const reopened = try Db.open(a, root);
    defer reopened.close();
    try t.expect(!try reopened.has("manifest", id));
    try t.expectEqual(0, (try reopened.keys("chunk")).len);
    const limit = try reopened.scalar("PRAGMA page_count");
    try t.expectEqual(limit, try reopened.scalar(try std.fmt.allocPrint(a, "PRAGMA max_page_count={d}", .{limit})));
    try t.expectError(error.NoSpaceLeft, reopened.intern("blob", bytes));
    try t.expect(!try reopened.has("manifest", id));
    try t.expectEqual(0, (try reopened.keys("chunk")).len);
    try t.expectEqualStrings(tiny, try reopened.object("blob", &fs.hash(tiny)));
}

test "agenticFS chunked data damage blocks reuse, activation and sweeping any pending objects" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-chunked-corrupt");
    defer f.deinit();
    const p = try Project.open(a, f.data, "example", f.src);
    defer p.close();
    try setControl(f, true);
    _ = try p.configure(.{ .chunk_large_files = true });
    const b = (try p.create(.{ .thread_id = "t", .request_id = "new" })).binding;
    const bytes = try chunkFixture(a);
    const digest = &fs.hash(bytes);
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "big", .content = bytes, .expected_digest = "" }});
    const trash = try p.db.intern("blob", "deliberately unreferenced");
    const chunks = try p.db.keys("chunk");
    try t.expect(chunks.len > 0);
    try p.db.put("chunk", chunks[0], "corrupt");
    try t.expectError(error.CorruptAgenticObject, p.db.intern("blob", bytes));
    try t.expectError(error.CorruptAgenticObject, p.db.object("blob", digest));
    try t.expectError(error.CorruptAgenticObject, afs.maintenance.run(p, true, false));
    try t.expect(try p.db.has("blob", trash));
    try t.expectError(error.CorruptAgenticObject, afs.checkout.activate(p, b));
    try t.expect((try p.get(b.workspace_id)).state == .snapshot);
    try p.db.remove("chunk", chunks[0]);
    try t.expectError(error.MissingAgenticObject, afs.maintenance.run(p, true, false));
    try p.db.put("manifest", digest, "bad manifest");
    try t.expectError(error.CorruptAgenticObject, afs.maintenance.run(p, true, false));
    try t.expect(try p.db.has("blob", trash));
}

test "agenticFS one durable control gates every project without inheriting legacy flags or replaying old settings" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-control");
    defer f.deinit();
    try t.expectEqual(afs.feature.State{ .enabled = true, .revision = 0 }, try afs.feature.read(a, f.data));
    try t.expect(!try fs.exists(try fs.join(a, f.data, "agenticfs")));
    const p = try Project.open(a, f.data, "a", f.src);
    defer p.close();
    const other = try Project.open(a, f.data, "b", f.src);
    defer other.close();
    try p.db.put("meta", "policy", .{ .enabled = true, .native_clone = false, .revision = 8 });
    try other.db.put("meta", "policy", .{ .enabled = false });
    const create: afs.New = .{ .thread_id = "t", .request_id = "new" };
    try setControl(f, false);
    try t.expectError(error.AgenticDisabled, p.create(create));
    try t.expect(!(try p.policy()).native_clone and (try p.policy()).revision == 8);
    try t.expectEqual(9, (try p.configure(try p.policy())).revision);
    {
        const db = try afs.feature.open(a, f.data);
        defer db.close();
        try t.expectEqual(afs.feature.State{ .enabled = true, .revision = 2 }, try afs.feature.set(db, true, 1, "enable", "host"));
        try t.expectError(error.OperationIdReused, afs.feature.set(db, false, 1, "enable", "host"));
        try t.expectError(error.AgenticPolicyChanged, afs.feature.set(db, false, 0, "lost", "host"));
        try t.expectEqual(2, (try afs.feature.set(db, true, null, "same", "host")).revision);
    }
    const first = try p.create(create);
    const second = try other.create(create);
    try setControl(f, false);
    {
        const db = try afs.feature.open(a, f.data);
        defer db.close();
        try t.expectEqual(afs.feature.State{ .enabled = false, .revision = 3 }, try afs.feature.set(db, true, 1, "enable", "host"));
    }
    const next: afs.New = .{ .thread_id = "t", .request_id = "fork" };
    try t.expectError(error.AgenticDisabled, p.create(next));
    try t.expectError(error.AgenticDisabled, other.create(next));
    try t.expectEqualStrings(first.workspace.id, (try p.binding("t")).workspace_id);
    try t.expectEqualStrings(second.workspace.id, (try other.binding("t")).workspace_id);
    try setControl(f, true);
    try t.expectError(error.AgenticPolicyChanged, afs.feature.guard(a, f.data, 2));
    try t.expectError(error.AgenticPolicyChanged, p.create(.{ .thread_id = "t", .request_id = "race", .expected_control = 2 }));
    try t.expectEqual(1, (try p.list()).len);
    try t.expect((try afs.feature.read(a, f.data)).enabled);
    try t.expect((try afs.feature.read(a, try fs.join(a, f.data, "another-kephal"))).enabled);
}

test "agenticFS independent loose and packed bases contain only the exact tip, even on detached HEAD" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-exact-base");
    defer f.deinit();
    try f.write(".env.local", "not inherited\n");
    _ = try f.command(&.{ "add", "-f", ".env.local" });
    _ = try f.command(&.{ "commit", "-qm", "old private data" });
    const previous = try f.command(&.{ "rev-parse", "HEAD" });
    const secret = try f.command(&.{ "rev-parse", "HEAD:.env.local" });
    _ = try f.command(&.{ "tag", "outside-tip" });
    _ = try f.command(&.{ "rm", "-q", ".env.local" });
    const payload = try a.alloc(u8, 4 << 20);
    @memset(payload, 'a');
    try f.write("src/a", payload);
    // Repeated blobs and even identical subtrees must only be sent once.
    try f.write("left/value", payload);
    try f.write("right/value", payload);
    @memset(payload, 'b');
    try f.write("src/b", payload);
    _ = try f.command(&.{ "add", "-A" });
    _ = try f.command(&.{ "commit", "-qm", "shared tip" });
    _ = try f.command(&.{ "switch", "-q", "--detach" });
    const head = try git.identify(a, f.src);
    try t.expectEqualStrings("", head.branch);
    try f.write("run", "unsaved and private\n");
    const refs = try f.command(&.{"show-ref"});
    try setControl(f, true);

    const Scenario = enum { parallel, clone, repacked };
    for ([_]Scenario{ .parallel, .clone, .repacked }) |scenario| {
        const native = scenario != .parallel;
        if (scenario == .repacked) _ = try f.command(&.{ "gc", "--quiet" });
        const p = try Project.open(a, f.data, @tagName(scenario), f.src);
        defer p.close();
        _ = try p.configure(.{ .native_clone = native, .protection = .copy });
        const first = try p.create(.{ .thread_id = "t", .request_id = "first" });
        const base = try p.baseOf(first.workspace);
        const repo = try base.repo(p.db);
        try t.expectEqualStrings(head.commit, try git.cmd(a, repo, &.{ "rev-parse", base.ref }));
        try t.expectEqualStrings("1", try git.cmd(a, repo, &.{ "rev-list", "--count", base.ref }));
        try t.expectEqualStrings("base\n", try git.raw(a, repo, &.{ "show", "refs/heads/base:run" }));
        try t.expect(!try fs.exists(try fs.join(a, repo, "objects/info/alternates")));
        try t.expect(!try fs.exists(try fs.join(a, p.db.root, "runs")));
        for ([_]Str{ previous, secret }) |oid|
            try t.expect((try git.run(a, repo, &.{ "cat-file", "-e", oid })).exit_code != 0);
        try t.expectEqualStrings(refs, try f.command(&.{"show-ref"}));
        try t.expectEqualStrings("unsaved and private\n", (try afs.files.read(a, f.src, "run")).?.bytes);
        const info = try tree.forCopy(a, head, 1 << 25);
        const pack = @import("pack.zig");
        const plan = try pack.planCopy(p.db, base, info.objects, 0, native);
        if (scenario == .repacked) {
            // The single pack needs no temporary repack space.
            if (std.mem.indexOfScalar(u8, head.common_dir, std.fs.path.delimiter) == null)
                try t.expect(plan != null and plan.?.batches.len == 1);
            try Dir.cwd().deleteTree(io(), f.src);
        } else try t.expect(plan == null);
        if (native) {
            const live = try afs.checkout.activate(p, first.binding);
            try t.expectEqualStrings(head.commit, try git.cmd(a, live.path, &.{ "rev-parse", "HEAD" }));
            try t.expectEqualStrings("base\n", (try afs.files.read(a, live.path, "run")).?.bytes);
            try t.expectEqualStrings(payload, (try afs.files.read(a, live.path, "src/b")).?.bytes);
            try t.expect((try git.run(a, live.path, &.{ "cat-file", "-e", secret })).exit_code != 0);
            _ = try git.cmd(a, live.path, &.{ "tag", "workspace-only" });
            try t.expectEqualStrings("", try git.cmd(a, repo, &.{"tag"}));
            try t.expect(!try fs.exists(try fs.join(a, live.path, ".git/objects/info/alternates")));
        } else {
            _ = try p.bind(first.binding, "");
            _ = try releaseConfirmed(p, .workspace, first.workspace.id, "release-workspace");
            _ = try releaseConfirmed(p, .base, base.id, "release-base");
            try t.expect(!try fs.exists(repo));
        }
    }
}

test "agenticFS mixed loose and packed objects survive source removal without importing old revisions" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-mixed-objects");
    defer f.deinit();
    const older = try a.alloc(u8, 4 << 20);
    @memset(older, 'a');
    try f.write("src/older", older);
    try f.write(".env.local", "only in history\n");
    _ = try f.command(&.{ "add", "-f", "src/older", ".env.local" });
    _ = try f.command(&.{ "commit", "-qm", "older" });
    const previous = try f.command(&.{ "rev-parse", "HEAD" });
    const secret = try f.command(&.{ "rev-parse", "HEAD:.env.local" });
    _ = try f.command(&.{ "gc", "--quiet" });
    _ = try f.command(&.{ "rm", "-q", ".env.local" });
    const newer = try a.alloc(u8, 4 << 20);
    @memset(newer, 'b');
    try f.write("src/newer", newer);
    _ = try f.command(&.{ "add", "src/newer" });
    _ = try f.command(&.{ "commit", "-qm", "newer" });
    const p = try openEnabled(f, .copy);
    defer p.close();
    const made = try p.create(.{ .thread_id = "t", .request_id = "mixed" });
    const base = try p.baseOf(made.workspace);
    const repo = try base.repo(p.db);
    try Dir.cwd().deleteTree(io(), f.src);
    const run = try afs.checkout.activate(p, made.binding);
    for ([_]Str{ repo, run.path }) |where| {
        _ = try git.cmd(a, where, &.{ "fsck", "--full", "--no-dangling", base.source.commit });
        for ([_]Str{ previous, secret }) |oid|
            try t.expect((try git.run(a, where, &.{ "cat-file", "-e", oid })).exit_code != 0);
    }
    try t.expect(!try fs.exists(try fs.join(a, repo, "objects/info/alternates")));
    try t.expect(!try fs.exists(try fs.join(a, run.path, ".git/objects/info/alternates")));
    try t.expectEqualStrings(older, (try afs.files.read(a, run.path, "src/older")).?.bytes);
    try t.expectEqualStrings(newer, (try afs.files.read(a, run.path, "src/newer")).?.bytes);
}

test "agenticFS incomplete object import fails before publication and retry uses a clean stage" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-incomplete-copy");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const tip = try git.identify(a, f.src);
    const id = try fs.signature(a, .{ tip, git.Protection.copy });
    const base = git.Base{ .id = id, .source = tip, .protection = .copy, .ref = "refs/heads/base" };
    const stage = try base.repo(p.db);
    try p.db.put("preparing", id, base);
    // Simulate a worker that returned success without a required object.
    // A ref alone is insufficient to publish the new workspace.
    try git.initRepo(a, stage, "sha1", true);
    _ = try git.cmd(a, stage, &.{ "config", "core.fsync", "all" });
    const stream = try fs.join(a, stage, "refs/heads/base");
    try Dir.cwd().writeFile(io(), .{ .sub_path = stream, .data = tip.commit });
    try t.expectError(error.AgenticGitFailed, afs.lifecycle.inventory(p.db, base, stage));
    try t.expect(!try p.db.has("base_inventory", id));
    try t.expect(!try p.db.has("base", id));
    try t.expectEqual(0, (try p.list()).len);
    const req: afs.New = .{ .thread_id = "retry", .request_id = "same" };
    try t.expectError(error.UnknownBaseOwner, p.create(req));
    try t.expect(try fs.exists(stream));
    try Dir.cwd().deleteTree(io(), stage);
    const saved = try p.create(req);
    try t.expectEqualStrings(id, saved.workspace.base_id);
    try t.expect(!try p.db.has("preparing", id));
    try t.expect(try p.db.has("base_inventory", id));
    try t.expectEqual(1, (try p.list()).len);
}

test "agenticFS failed loose clone never installs partial object prefixes" {
    if (!@import("clone.zig").supported) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-partial-objects");
    defer f.deinit();
    const p = try openEnabled(f, .copy);
    defer p.close();
    const tip = try git.identify(a, f.src);
    const repo = try fs.join(a, f.root, "destination");
    try git.initRepo(a, repo, tip.format, true);
    const source = try fs.join(a, tip.common_dir, "objects");
    const missing: [40]u8 = @splat('0');
    try t.expect(!try @import("clone.zig").looseObjects(p.db, source, repo, &.{ tip.commit, tip.tree, &missing }));
    var objects = try Dir.cwd().openDir(io(), try fs.join(a, repo, "objects"), .{ .iterate = true });
    defer objects.close(io());
    var it = objects.iterate();
    while (try it.next(io())) |entry| try t.expect(fs.eq(entry.name, "pack") or fs.eq(entry.name, "info"));
    try git.fetch(a, repo, f.src, tip.commit, "refs/heads/base");
    try t.expectEqualStrings("base", try git.cmd(a, repo, &.{ "show", "refs/heads/base:run" }));
}
test "agenticFS native folder reuses approved paths, survives source loss, leases and 100 lazy branches" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-native-forks");
    const f = Fixture{ .a = a, .root = root, .src = try fs.join(a, root, "src"), .data = try fs.join(a, root, "data") };
    _ = try Dir.cwd().createDirPathStatus(io(), f.src, fs.private_dir);
    defer f.deinit();
    try f.write("dir/a", "original");
    try f.write("b", "unchanged");
    try f.write("private", "not inherited");
    var binding: afs.Binding = undefined;
    {
        const p = try openEnabled(f, .native);
        defer p.close();
        const first = try p.create(.{ .thread_id = "t", .request_id = "first", .import_files = &.{ "dir/a", "b" } });
        binding = first.binding;
        const original_control = try afs.feature.read(a, f.data);
        try setControl(f, false);
        try setControl(f, true);
        try t.expectError(error.AgenticPolicyChanged, p.create(.{ .thread_id = "t", .request_id = "old-fork", .expected_control = original_control.revision }));
        try t.expectEqual(1, (try p.list()).len);
        try t.expect((try p.binding("t")).matches(binding));
        try t.expectEqual(.native_v2, first.workspace.format);
        try t.expectEqual(2, try p.db.scalar("PRAGMA user_version"));
        try f.write("dir/a", "second");
        const second = try p.create(.{ .thread_id = "u", .request_id = "again" });
        try t.expect(!fs.eq(second.workspace.root, first.workspace.root));
        try t.expect(try tree.lookup(p.db, second.workspace.root, "private") == null);
        try Dir.cwd().deleteTree(io(), f.src);
        for (1..100) |i| {
            const fork = try p.create(.{ .thread_id = "t", .request_id = try std.fmt.allocPrint(a, "child-{d}", .{i}), .enter = false });
            try t.expectEqualStrings(first.workspace.root, fork.workspace.root);
        }
        try t.expectEqual(3, (try p.db.keys("blob")).len);
        try t.expect(!try fs.exists(try fs.join(a, p.db.root, "runs")));
        try t.expect(!try fs.exists(try fs.join(a, p.db.root, "cache")));
        _ = try afs.maintenance.run(p, true, false);
    }
    const p = try Project.open(a, f.data, "example", f.src);
    defer p.close();
    const live = try afs.checkout.activate(p, binding);
    try t.expectEqualStrings("original", (try afs.files.read(a, live.path, "dir/a")).?.bytes);
    try t.expect(!try fs.exists(try fs.join(a, live.path, ".git")));
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(a, live.path, "b"), .data = "shell" });
    const saved = try afs.checkout.checkpoint(p, live.binding, &.{});
    try t.expectEqual(2, saved.revision);
    if (!fs.windows) {
        const sealed = try afs.recovery.suspendWorkspace(p, live.binding, true, &.{});
        try t.expectEqual(.suspended, sealed.workspace.state);
        const resumed = try afs.checkout.activate(p, try p.binding("t"));
        try t.expectEqualStrings("shell", (try afs.files.read(a, resumed.path, "b")).?.bytes);
        try t.expectError(error.StaleWorkspaceBinding, p.checkBinding(live.binding));
    }
    const exported = try afs.recovery.exportSource(p, try p.binding("t"), "export", &.{});
    try t.expectEqualStrings("shell", (try afs.files.read(a, exported.path, "b")).?.bytes);
    try t.expect(!try fs.exists(try fs.join(a, exported.path, ".git")));
}

test "agenticFS native Git adapter imports exact HEAD, staged and local versions without a shared gitdir" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-native-exact");
    defer f.deinit();
    try f.write("run", "staged");
    _ = try f.command(&.{ "add", "run" });
    try f.write("run", "working");
    try Dir.cwd().deleteFile(io(), try fs.join(a, f.src, "src/main.txt"));
    try f.write("unknown", "private");
    const p = try openEnabled(f, .native);
    defer p.close();
    const before = try afs.files.indexDigest(a, try git.identify(a, f.src));
    const first = try p.create(.{ .thread_id = "t", .request_id = "first" });
    const base = try p.baseOf(first.workspace);
    try t.expectEqual(.native, base.protection);
    try t.expectError(error.NoGitBaseline, base.repo(p.db));
    const original = (try tree.lookup(p.db, base.root, "run")).?;
    try t.expectEqualStrings("base\n", try original.read(p.db, base));
    try t.expectEqualStrings(&fs.hash("base\n"), original.blob);
    try t.expectEqualStrings(original_text, try (try tree.lookup(p.db, base.root, "src/main.txt")).?.read(p.db, base));
    const dirty = try p.create(.{ .thread_id = "u", .request_id = "second", .include_local_changes = true });
    try t.expectEqualStrings("working", try (try tree.lookup(p.db, dirty.workspace.root, "run")).?.read(p.db, base));
    try t.expectEqualStrings("staged", try (try tree.lookup(p.db, dirty.workspace.index_root, "run")).?.read(p.db, base));
    try t.expect(try tree.lookup(p.db, dirty.workspace.root, "unknown") == null);
    const exported = try afs.recovery.exportSource(p, dirty.binding, "export", &.{});
    try t.expectEqualStrings("working", (try afs.files.read(a, exported.path, "run")).?.bytes);
    try t.expectEqualStrings("staged", (try afs.files.read(a, exported.index_path, "run")).?.bytes);
    const active = try afs.checkout.activate(p, dirty.binding);
    try t.expect(!try fs.exists(try fs.join(a, active.path, ".git")));
    try t.expectEqualStrings("working", (try afs.files.read(a, active.path, "run")).?.bytes);
    _ = try afs.editCurrent(p, active.binding, 1, "edit", &.{.{ .path = "run", .expected_digest = &fs.hash("working"), .content = "merged" }});
    const candidate = try merge.preview(p, active.binding, .{ .request_id = "preview", .require_validation = false });
    try t.expect(candidate.partial);
    _ = try merge.apply(p, active.binding, candidate.id, "apply");
    try t.expectEqualStrings("merged", (try afs.files.read(a, f.src, "run")).?.bytes);
    try t.expectEqualStrings(before, try afs.files.indexDigest(a, try git.identify(a, f.src)));
    try t.expectEqualStrings("staged", try f.command(&.{ "show", ":run" }));
}

test "agenticFS native projected paths skip unrelated files, partial application advances only selected source leaves" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-native-quick");
    defer f.deinit();
    try Dir.cwd().deleteTree(io(), try fs.join(a, f.src, ".git"));
    try f.write("other", "safe");
    const p = try openEnabled(f, .native);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "t", .request_id = "create", .import_files = &.{ "run", "src/main.txt", "other" } })).binding;
    _ = try p.edit(b, 1, "changes", &.{
        .{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "new" },
        .{ .path = "src/main.txt", .expected_digest = &fs.hash(original_text), .content = left_text },
    });
    try f.write("other", "unrelated change");
    const first = try merge.preview(p, b, .{ .request_id = "first", .paths = &.{"run"}, .require_validation = false });
    try t.expect(first.partial and first.clean);
    try t.expect(!try p.db.has("blob", &fs.hash("unrelated change")));
    _ = try merge.apply(p, b, first.id, "publish");
    try f.write("run", "later");
    try f.write("src/main.txt", right_text);
    const rest = try merge.preview(p, b, .{ .request_id = "rest", .require_validation = false });
    try t.expectEqual(1, rest.changes.len);
    try t.expectEqualStrings("src/main.txt", rest.changes[0]);
    _ = try merge.apply(p, b, rest.id, "second");
    try t.expectEqualStrings(merged_text, (try afs.files.read(a, f.src, "src/main.txt")).?.bytes);
    try t.expectEqualStrings("later", (try afs.files.read(a, f.src, "run")).?.bytes);
    try t.expectEqualStrings("unrelated change", (try afs.files.read(a, f.src, "other")).?.bytes);
    try t.expect(!try p.db.has("blob", &fs.hash("unrelated change")));
    try t.expectEqual(0, (try merge.preview(p, b, .{ .request_id = "done" })).changes.len);
}

test "agenticFS native child keeps independent parent, direct and inherited progress across GC" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-native-child");
    defer f.deinit();
    try Dir.cwd().deleteTree(io(), try fs.join(a, f.src, ".git"));
    const p = try openEnabled(f, .native);
    defer p.close();
    const parent = try p.create(.{ .thread_id = "t", .request_id = "parent", .import_files = &.{ "run", "src/main.txt" } });
    _ = try p.edit(parent.binding, 1, "parent-edit", &.{.{ .path = "run", .expected_digest = &fs.hash("base\n"), .content = "parent" }});
    const child = try p.create(.{ .thread_id = "t", .request_id = "child" });
    const b = child.binding;
    _ = try p.edit(b, 1, "child-edit", &.{.{ .path = "src/main.txt", .expected_digest = &fs.hash(original_text), .content = left_text }});
    const direct = try merge.preview(p, b, .{ .request_id = "direct", .target = .main, .require_validation = false });
    try t.expectEqual(1, direct.changes.len);
    try t.expectEqualStrings("", direct.target.id);
    _ = try merge.apply(p, b, direct.id, "direct-write");
    try t.expectEqualStrings("base\n", (try afs.files.read(a, f.src, "run")).?.bytes);
    try t.expectEqualStrings(left_text, (try afs.files.read(a, f.src, "src/main.txt")).?.bytes);
    const origin = try merge.preview(p, b, .{ .request_id = "origin", .require_validation = false });
    try t.expectEqualStrings(parent.workspace.id, origin.target.id);
    try t.expectEqual(1, origin.changes.len);
    _ = try merge.apply(p, b, origin.id, "origin-write");
    _ = try afs.maintenance.run(p, true, false);
    _ = try p.edit(b, 2, "child-second", &.{.{ .path = "run", .expected_digest = &fs.hash("parent"), .content = "child" }});
    try t.expectError(error.ParentChangesRequired, merge.preview(p, b, .{ .request_id = "blocked", .target = .main }));
    const all = try merge.preview(p, b, .{ .request_id = "parents", .target = .main, .include_parent = true, .require_validation = false });
    try t.expectEqual(1, all.changes.len);
    _ = try merge.apply(p, b, all.id, "parents-write");
    try t.expectEqualStrings("child", (try afs.files.read(a, f.src, "run")).?.bytes);
    try t.expectEqual(0, (try merge.preview(p, b, .{ .request_id = "done", .target = .main, .include_parent = true })).changes.len);
}

test "agenticFS native external segment failure cannot publish a branch or hide a damaged snapshot" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-objects-v2");
    defer f.deinit();
    const p = try openEnabled(f, .native);
    defer p.close();
    const folder = try fs.join(a, p.db.root, "objects-v2");
    try Dir.cwd().writeFile(io(), .{ .sub_path = folder, .data = "foreign" });
    const request = afs.New{ .thread_id = "t", .request_id = "first" };
    if (p.create(request)) |_| return error.ExpectedPublishFailure else |err| try t.expect(err == error.NotDir or err == error.AccessDenied);
    try t.expectEqual(0, (try p.list()).len);
    try t.expectEqual(0, (try p.db.keys("blob")).len);
    try t.expectEqualStrings("", (try p.binding("t")).workspace_id);
    try Dir.cwd().deleteFile(io(), folder);
    const created = try p.create(request);
    try t.expectEqual(3, try p.db.scalar("SELECT count(*) FROM records WHERE kind='blob' AND length(value)=76 AND substr(value,1,4)=x'4B464F32'"));
    const objects = @import("objects.zig");
    var ids: objects.Ids = .empty;
    const inventory = try objects.inventory(p.db, &ids);
    try t.expectEqual(1, inventory.stale.items.len);
    var dir = try objects.open(p.db, false);
    defer dir.close(io());
    try dir.writeFile(io(), .{ .sub_path = inventory.stale.items[0], .data = "damaged" });
    try t.expectError(error.CorruptAgenticObject, p.db.object("blob", &fs.hash("base\n")));
    try t.expectError(error.CorruptAgenticObject, afs.checkout.activate(p, created.binding));
    try t.expectError(error.CorruptAgenticObject, afs.maintenance.run(p, true, false));
    try t.expectEqual(.snapshot, (try p.get(created.workspace.id)).state);
    try t.expect(!try fs.exists(try afs.checkout.runPath(p, created.workspace.id)));
}

test "agenticFS native reads old inline objects alongside new external objects without rewriting either" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-legacy-payload");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const raw = "legacy version";
    const id = try fs.digest(a, raw);
    {
        const db = try Db.open(a, root);
        defer db.close();
        const frame = try @import("shared").zstd.compressAlloc(a, raw, 3);
        const stmt = try std.fmt.allocPrintSentinel(a, "INSERT INTO records VALUES('blob','{s}',x'{s}')", .{ id, try std.fmt.allocPrint(a, "{x}", .{frame}) }, 0);
        try @import("../c_libs.zig").sqlite.exec(db.handle, stmt);
        try t.expectEqual(1, try db.scalar("PRAGMA user_version"));
        try t.expectEqualStrings(raw, try db.object("blob", id));
        try t.expectEqual(76, try db.bytesUsed("blob", try db.intern("blob", "current")));
    }
    const reopened = try Db.open(a, root);
    defer reopened.close();
    try t.expectEqual(2, try reopened.scalar("PRAGMA user_version"));
    try t.expectEqualStrings(raw, try reopened.object("blob", id));
    try t.expectEqualStrings("current", try reopened.object("blob", &fs.hash("current")));
}

test "agenticFS native manifest in an unborn repository stays scoped and cannot write after first commit" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-unborn");
    defer f.deinit();
    try Dir.cwd().deleteTree(io(), try fs.join(a, f.src, ".git"));
    try git.initRepo(a, f.src, "sha1", false);
    _ = try f.command(&.{ "add", "src/main.txt" });
    const p = try openEnabled(f, .native);
    defer p.close();
    const request = afs.New{ .thread_id = "t", .request_id = "first", .import_files = &.{"run"} };
    const staged = try p.stageCreation(request);
    try t.expect(staged.control_revision != null);
    try t.expectEqualStrings(staged.result.workspace.id, (try p.binding("t")).workspace_id);
    p.db.rollback();
    try t.expectEqual(0, (try p.list()).len);
    try t.expectEqualStrings("", (try p.binding("t")).workspace_id);
    const created = try p.create(request);
    const first = created.workspace;
    try t.expectEqual(1, (try tree.list(p.db, first.root)).len);
    const id = (try p.baseOf(first)).source;
    const old = try afs.files.indexDigest(a, id);
    const b = created.binding;
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "run", .content = "next", .expected_digest = &fs.hash("base\n") }});
    const c = try merge.preview(p, b, .{ .request_id = "preview", .require_validation = false });
    try t.expect(!(try merge.apply(p, b, c.id, "publish")).verified);
    try t.expectEqualStrings(old, try afs.files.indexDigest(a, id));
    _ = try f.command(&.{ "commit", "-qm", "first commit" });
    try t.expectError(error.TargetCheckoutChanged, merge.preview(p, b, .{ .request_id = "stale" }));
    const next = try p.create(.{ .thread_id = "u", .request_id = "committed" });
    try t.expect(try tree.lookup(p.db, next.workspace.root, "src/main.txt") != null);
    try t.expect(try tree.lookup(p.db, next.workspace.root, "run") == null);
}

test "agenticFS native large baselines preserve exact bytes across clone, compression and chunking" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-native-large");
    defer f.deinit();
    const data = try chunkFixture(a);
    const id = try fs.digest(a, data);
    try f.write("big", data);
    try f.write("duplicate", data);
    _ = try f.command(&.{ "add", "big", "duplicate" });
    _ = try f.command(&.{ "commit", "-qm", "large" });
    try setControl(f, true);
    for ([_]Str{ "clone", "compressed", "chunks" }, 0..) |project, i| {
        const p = try Project.open(a, f.data, project, f.src);
        defer p.close();
        _ = try p.configure(.{ .native_clone = i == 0, .chunk_large_files = i == 2 });
        const first = try p.create(.{ .thread_id = "t", .request_id = "create" });
        try t.expectEqual(i == 2, try p.db.has("manifest", id));
        try t.expectEqual(0, try p.db.scalar("SELECT count(*) FROM records WHERE kind IN ('blob','chunk') AND length(value)<>76"));
        if (i == 1) try t.expectEqual(0, try p.db.scalar("SELECT count(*) FROM records WHERE kind='blob' AND substr(value,1,4)=x'4B465232'"));
        try f.write("big", "edited");
        try f.write("duplicate", "local");
        try t.expectEqualStrings(data, try p.db.object("blob", id));
        _ = try afs.maintenance.run(p, true, false);
        const lease = try afs.checkout.activate(p, first.binding);
        try t.expectEqualStrings(data, (try afs.files.read(a, lease.path, "big")).?.bytes);
        try t.expectEqualStrings(data, (try afs.files.read(a, lease.path, "duplicate")).?.bytes);
        try f.write("big", data);
        try f.write("duplicate", data);
    }
}

test "agenticFS native sweep never deletes a segment hidden by a misdirected locator" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, "afs-wrong-offset");
    defer f.deinit();
    const p = try openEnabled(f, .native);
    defer p.close();
    const b = (try p.create(.{ .thread_id = "t", .request_id = "create" })).binding;
    const data = "independent data";
    _ = try p.edit(b, 1, "edit", &.{.{ .path = "run", .content = data, .expected_digest = &fs.hash("base\n") }});
    const id = try fs.digest(a, data);
    const wrong = try p.db.intern("blob", "different bytes");
    const sql = @import("../c_libs.zig").sqlite;
    const statement = try std.fmt.allocPrintSentinel(a, "UPDATE records SET value=(SELECT value FROM records WHERE kind='blob' AND id='{s}') WHERE kind='blob' AND id='{s}'", .{ wrong, id }, 0);
    try sql.exec(p.db.handle, statement);
    try t.expectError(error.CorruptAgenticObject, afs.maintenance.run(p, true, false));
    const objects = @import("objects.zig");
    var ids: objects.Ids = .empty;
    try t.expectEqual(3, (try objects.inventory(p.db, &ids)).stale.items.len);
}
