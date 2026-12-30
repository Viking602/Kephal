//! Exercise the same router, actor, PTYs and project database used by IPC.
const std = @import("std");
const afs = @import("../../agenticfs/mod.zig");
const Daemon = @import("../actor.zig").Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const temp = @import("../../test_tmp.zig");
const t = std.testing;
const Str = []const u8;
const fs = afs.fs;
const io = fs.io;
const Dir = std.Io.Dir;

const TestApp = struct {
    a: std.mem.Allocator,
    d: *Daemon,
    subs: *Subsystems,

    fn start(a: std.mem.Allocator, data: Str) !TestApp {
        try Dir.cwd().createDirPath(io(), data);
        const d = try Daemon.init(t.allocator, data, "test", "test", "");
        errdefer d.deinit();
        const subs = try Subsystems.init(t.allocator, "test", d.data_dir, "", &d.store);
        subs.attach(d);
        return .{ .a = a, .d = d, .subs = subs };
    }

    fn close(app: TestApp) void {
        app.subs.deinit();
        app.d.deinit();
    }

    fn seed(app: TestApp, path: Str) !void {
        return app.seedNamed(path, "project", "thread");
    }

    fn seedNamed(app: TestApp, path: Str, project_id: Str, thread_id: Str) !void {
        try afs.git.initRepo(app.a, path, "sha1", false);
        try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(app.a, path, "file.txt"), .data = "initial" });
        _ = try afs.git.cmd(app.a, path, &.{ "add", "file.txt" });
        _ = try afs.git.cmd(app.a, path, &.{ "commit", "-qm", "initial" });
        const head = try afs.git.cmd(app.a, path, &.{ "rev-parse", "HEAD" });
        try app.d.store.upsertProject(project_id, path, try std.json.Stringify.valueAlloc(app.a, .{ .ID = project_id, .Path = path, .GitRoot = path, .Branch = "agenticfs", .BaseCommit = head, .Name = "example" }, .{}));
        const thread = try std.json.Stringify.valueAlloc(app.a, .{ .ID = thread_id, .ProjectID = project_id, .Worktree = path, .Title = "example", .Runtime = "codex", .PermissionMode = "full-access" }, .{});
        try app.d.store.upsertThread(thread_id, project_id, path, 1, "hot", "2026-01-01", thread, thread);
    }

    fn call(app: TestApp, method: Str, id: Str, params: anytype) !std.json.Value {
        const raw = try std.json.Stringify.valueAlloc(app.a, params, .{});
        const response = try app.d.dispatchRpc(method, id, raw, false);
        defer response.deinit(t.allocator);
        return std.json.parseFromSliceLeaky(std.json.Value, app.a, response.body, .{ .allocate = .alloc_always });
    }
};

fn field(v: std.json.Value, key: Str) std.json.Value {
    return v.object.get(key).?;
}

test "agenticFS daemon routes create, edit, activate, switch, stale PTY rejection, restart and disabled fallback" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-rpc");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const data = try fs.join(a, root, "store");
    const src = try fs.join(a, root, "project");
    var saved_token: Str = "";
    var active_path: Str = "";
    {
        const app = try TestApp.start(a, data);
        defer app.close();
        try app.seed(src);
        const initial = try app.call("agenticfs.status", "", .{ .ThreadID = "thread" });
        try t.expect(field(field(initial, "control"), "enabled").bool);
        const first = try app.call("agenticfs.new", "new", .{ .ThreadID = "thread" });
        const token = field(field(first, "current"), "WorkspaceToken").string;
        try t.expectEqualStrings("agenticfs", field(first, "backend").string);
        try t.expectEqualStrings("", field(field(first, "current"), "Worktree").string);
        try t.expectError(error.WorkspaceNeedsActivation, app.d.store.resolveWorkspaceDirAlloc("project", "thread"));
        const replay = try app.call("agenticfs.new", "new", .{ .ThreadID = "thread" });
        try t.expectEqualStrings(field(first, "workspace_id").string, field(replay, "workspace_id").string);
        const retry = try app.call("agenticfs.new", "new", .{ .ThreadID = "thread", .WorkspaceToken = token });
        try t.expectEqualStrings(field(first, "workspace_id").string, field(retry, "workspace_id").string);
        try t.expectError(error.StaleWorkspaceBinding, app.call("agenticfs.new", "new", .{ .ThreadID = "thread", .WorkspaceToken = "not-the-old-or-new-token" }));
        try t.expectError(error.Forbidden, app.call("agenticfs.maintain", "foreign", .{ .ThreadID = "thread", .WorkspaceToken = token, .FromAgent = true, .global_cache = afs.global_cache.Request{} }));
        try t.expectError(error.Forbidden, app.call("agenticfs.maintain", "foreign", .{ .ThreadID = "thread", .WorkspaceToken = token, .FromAgent = true, .release = .{ .kind = "workspace", .id = field(first, "workspace_id").string } }));
        const seen = try app.call("agenticfs.files", "read", .{ .ThreadID = "thread", .WorkspaceToken = token, .action = "read", .path = "file.txt" });
        try t.expectEqualStrings("initial", field(seen, "content").string);
        _ = try app.call("agenticfs.files", "edit", .{ .ThreadID = "thread", .WorkspaceToken = token, .action = "edit", .revision = 1, .changes = .{.{ .path = "file.txt", .content = "edited", .expected_digest = field(seen, "digest").string }} });
        const active = try app.call("agenticfs.activate", "activate", .{ .ThreadID = "thread", .WorkspaceToken = token });
        const epoch1 = field(active, "WorkspaceToken").string;
        active_path = field(active, "Worktree").string;
        try t.expectEqualStrings("edited", (try afs.files.read(a, active_path, "file.txt")).?.bytes);
        try t.expectEqualStrings("initial", (try afs.files.read(a, src, "file.txt")).?.bytes);
        try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.attach", "", .{ .ThreadID = "thread" }));
        try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.input", "", .{ .ThreadID = "thread", .WorkspaceToken = token, .input = "eA==" }));
        const second = try app.call("agenticfs.new", "new2", .{ .ThreadID = "thread", .WorkspaceToken = epoch1 });
        const token_b = field(field(second, "current"), "WorkspaceToken").string;
        try t.expectError(error.StaleWorkspaceBinding, app.call("agenticfs.files", "late", .{ .ThreadID = "thread", .WorkspaceToken = epoch1, .action = "list" }));
        const back = try app.call("agenticfs.switch", "back", .{ .ThreadID = "thread", .WorkspaceToken = token_b });
        saved_token = field(field(back, "current"), "WorkspaceToken").string;
        try t.expect(!fs.eq(epoch1, saved_token));
        try t.expectEqualStrings(active_path, field(field(back, "current"), "Worktree").string);
        try app.d.pty.bindings.fence(t.allocator, "thread", saved_token);
        const old_receipt = try app.call("agenticfs.new", "new", .{ .ThreadID = "thread" });
        try t.expectEqualStrings(field(first, "workspace_id").string, field(old_receipt, "workspace_id").string);
        try t.expect(app.d.pty.bindings.current("thread", saved_token));
        try t.expectError(error.OperationIdReused, app.call("agenticfs.new", "new", .{ .ThreadID = "thread", .name = "different" }));
        try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.resize", "", .{ .ThreadID = "thread", .WorkspaceToken = epoch1 }));
        try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.split", "", .{ .ThreadID = "thread", .WorkspaceToken = epoch1 }));
        try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.stop", "", .{ .ThreadID = "thread", .WorkspaceToken = epoch1 }));
    }
    const app = try TestApp.start(a, data);
    defer app.close();
    try t.expect(app.d.pty.bindings.current("thread", saved_token));
    const restored = try app.call("agenticfs.status", "", .{ .ThreadID = "thread" });
    try t.expectEqualStrings(active_path, field(field(restored, "current"), "Worktree").string);
    try t.expectEqual(2, field(restored, "workspaces").array.items.len);
    _ = try app.call("agenticfs.configure", "off", .{ .ThreadID = "thread", .WorkspaceToken = saved_token, .enabled = false });
    const native = try app.call("agenticfs.new", "fallback", .{ .ThreadID = "thread", .WorkspaceToken = saved_token });
    try t.expectEqualStrings("worktree", field(native, "backend").string);
    try t.expect(try fs.exists(active_path));
    try t.expectEqualStrings("initial", (try afs.files.read(a, src, "file.txt")).?.bytes);
}

test "agenticFS daemon session creation, GUI file RPCs and thread forks keep distinct bindings" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-fork");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const src = try fs.join(a, root, "project");
    const app = try TestApp.start(a, try fs.join(a, root, "store"));
    defer app.close();
    try app.seed(src);
    _ = try app.call("agenticfs.configure", "enable", .{ .ProjectID = "project", .enabled = true });
    const plain = try app.call("thread.create", "local", .{ .ProjectID = "project", .WorkspaceMode = "local" });
    try t.expectEqualStrings(src, field(plain, "Worktree").string);
    try t.expect(plain.object.get("WorkspaceToken") == null);
    const wt = try app.call("thread.create", "git", .{ .ProjectID = "project", .WorkspaceMode = "worktree" });
    try t.expectEqualStrings("worktree", field(wt, "WorkspaceMode").string);
    try t.expect(wt.object.get("WorkspaceToken") == null);
    const old_thread = field(wt, "ID").string;
    // Legacy worktrees retain the spelling of TMPDIR (e.g. /var on macOS).
    // AgenticFS records Git's canonical checkout path when it takes ownership.
    const old_path = try fs.canonical(a, field(wt, "Worktree").string);
    const old_inode = try fs.inode(old_path);
    const migrated = try app.call("agenticfs.new", "migrate", .{ .ThreadID = old_thread });
    const ret = try app.call("agenticfs.switch", "previous", .{ .ThreadID = old_thread, .WorkspaceToken = field(field(migrated, "current"), "WorkspaceToken").string });
    try t.expectEqualStrings("worktree", field(ret, "backend").string);
    const restored_path = field(field(ret, "current"), "Worktree").string;
    try t.expectEqualStrings(old_path, restored_path);
    try t.expectEqual(old_inode, try fs.inode(restored_path));
    const managed = try app.call("thread.create", "isolated", .{ .ProjectID = "project", .WorkspaceMode = "isolated" });
    const thread = field(managed, "ID").string;
    const token = field(managed, "WorkspaceToken").string;
    try t.expectEqualStrings("agenticfs", field(managed, "WorkspaceMode").string);
    try t.expectEqualStrings("", field(managed, "Worktree").string);
    try t.expectError(error.WorkspaceAlreadyBound, app.call("agenticfs.switch", "steal", .{ .ThreadID = "thread", .workspace_id = field(managed, "WorkspaceID").string }));
    try t.expect(app.d.pty.bindings.current("thread", ""));
    try t.expectError(error.StaleWorkspaceBinding, app.call("tool.subagent_start", "", .{ .ThreadID = thread, .agent = "codex", .prompt = "stale" }));
    try t.expectError(error.StaleWorkspaceBinding, app.call("thread.create", "old-parent", .{ .ProjectID = "project", .ParentThreadID = thread, .WorkspaceMode = "isolated", .ParentWorkspaceToken = "expired" }));
    const nodes = try app.call("files", "", .{ .ThreadID = thread, .WorkspaceToken = token });
    try t.expectEqualStrings("file.txt", field(nodes.array.items[0], "Path").string);
    const original = try app.call("file", "", .{ .ThreadID = thread, .WorkspaceToken = token, .Path = "file.txt" });
    try t.expectEqualStrings("initial", field(original, "Text").string);
    const req = .{ .ThreadID = thread, .WorkspaceToken = token, .WorkspaceRevision = field(original, "WorkspaceRevision").integer, .Path = "file.txt", .Text = "v2", .Digest = field(original, "Digest").string };
    const saved = try app.call("file.save", "save", req);
    try t.expectEqual(2, field(saved, "WorkspaceRevision").integer);
    try t.expectError(error.StaleWorkspaceRevision, app.call("file.save", "stale", req));
    const diff = try app.call("diff", "", .{ .ThreadID = thread, .WorkspaceToken = token, .Path = "file.txt" });
    try t.expectEqualStrings("v2", field(diff, "After").string);
    try t.expectEqualStrings("initial", field(diff, "Before").string);
    try t.expectError(error.StaleWorkspaceBinding, app.call("thread.fork", "old", .{ .ThreadID = thread, .Latest = true }));
    const branch = try app.call("thread.fork", "fork", .{ .ThreadID = thread, .WorkspaceToken = token, .Latest = true });
    try t.expect(!fs.eq(field(managed, "WorkspaceID").string, field(branch, "WorkspaceID").string));
    try t.expect(!fs.eq(field(managed, "TerminalID").string, field(branch, "TerminalID").string));
    _ = try app.call("file.delete", "delete", .{ .ThreadID = thread, .WorkspaceToken = token, .WorkspaceRevision = 2, .Path = "file.txt" });
    try t.expectError(error.FileNotFound, app.call("file", "", .{ .ThreadID = thread, .WorkspaceToken = token, .Path = "file.txt" }));
    const inherited = try app.call("file", "", .{ .ThreadID = field(branch, "ID").string, .WorkspaceToken = field(branch, "WorkspaceToken").string, .Path = "file.txt" });
    try t.expectEqualStrings("v2", field(inherited, "Text").string);
    const child_id = field(branch, "ID").string;
    const child = try app.call("agenticfs.activate", "child", .{ .ThreadID = child_id, .WorkspaceToken = field(branch, "WorkspaceToken").string });
    const child_token = field(child, "WorkspaceToken").string;
    const child_path = field(child, "Worktree").string;
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(a, child_path, "file.txt"), .data = "from shell" });
    const opened = try app.call("file", "", .{ .ThreadID = child_id, .WorkspaceToken = child_token, .Path = "file.txt" });
    try t.expectEqualStrings("from shell", field(opened, "Text").string);
    _ = try app.call("file.save", "child-save", .{ .ThreadID = child_id, .WorkspaceToken = child_token, .WorkspaceRevision = field(opened, "WorkspaceRevision").integer, .Path = "file.txt", .Digest = field(opened, "Digest").string, .Text = "from editor" });
    try t.expectEqualStrings("from editor", (try afs.files.read(a, child_path, "file.txt")).?.bytes);
    try t.expectEqualStrings("initial", (try afs.files.read(a, src, "file.txt")).?.bytes);
}

fn shellMarker(app: TestApp, token: Str, dir: Str, pane: u32, name: Str) !void {
    const cmd = try std.fmt.allocPrint(app.a, "{{ pwd -P; printf '%s\\n' \"$KEPHAL_PANE_ID\"; }} > {s}.tmp && mv {s}.tmp {s}\n", .{ name, name, name });
    const enc = std.base64.standard.Encoder;
    const data = enc.encode(try app.a.alloc(u8, enc.calcSize(cmd.len)), cmd);
    _ = try app.call("terminal.input", "", .{ .ThreadID = "thread", .WorkspaceToken = token, .input = data, .pane = pane });
    const until = std.Io.Clock.awake.now(io()).toMilliseconds() + 8000;
    while (std.Io.Clock.awake.now(io()).toMilliseconds() < until) {
        if (try afs.files.read(app.a, dir, name)) |file| if (file.bytes.len > 0) {
            const expected = try std.fmt.allocPrint(app.a, "{s}\nthread:thread:{d}\n", .{ dir, pane });
            try t.expectEqualStrings(expected, file.bytes);
            return;
        };
        io().sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.TestTimeout;
}

test "agenticFS daemon real split shells survive switching and an unsafe suspension cannot recycle their lease" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-pty");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const src = try fs.join(a, root, "project");
    const app = try TestApp.start(a, try fs.join(a, root, "store"));
    defer app.close();
    try app.seed(src);
    t.allocator.free(try app.d.pty.saveConfigJsonAlloc(t.allocator, "{\"shell\":\"custom\",\"custom_shell_path\":\"/bin/sh\"}"));
    _ = try app.call("agenticfs.configure", "on", .{ .ThreadID = "thread", .enabled = true });
    const new_a = try app.call("agenticfs.new", "new", .{ .ThreadID = "thread" });
    const first = try app.call("agenticfs.activate", "act", .{ .ThreadID = "thread", .WorkspaceToken = field(field(new_a, "current"), "WorkspaceToken").string });
    const dir_a = field(first, "Worktree").string;
    const old = field(first, "WorkspaceToken").string;
    const new_b = try app.call("agenticfs.new", "fork", .{ .ThreadID = "thread", .WorkspaceToken = old, .enter = false });
    _ = try app.call("terminal.attach", "", .{ .ThreadID = "thread", .WorkspaceToken = old });
    _ = try app.call("terminal.split", "", .{ .ThreadID = "thread", .WorkspaceToken = old, .Vertical = true });
    try shellMarker(app, old, dir_a, 1, "one");
    try shellMarker(app, old, dir_a, 2, "two");
    const switched = try app.call("agenticfs.switch", "toB", .{ .ThreadID = "thread", .WorkspaceToken = old, .workspace_id = field(new_b, "workspace_id").string });
    const second = try app.call("agenticfs.activate", "actB", .{ .ThreadID = "thread", .WorkspaceToken = field(field(switched, "current"), "WorkspaceToken").string });
    const current = field(second, "WorkspaceToken").string;
    const dir_b = field(second, "Worktree").string;
    _ = try app.call("terminal.attach", "", .{ .ThreadID = "thread", .WorkspaceToken = current });
    try shellMarker(app, current, dir_b, 1, "third");
    try t.expectError(error.StaleWorkspaceBinding, app.call("run.send", "old-send", .{ .ThreadID = "thread", .WorkspaceToken = old, .Text = "late" }));
    try t.expectError(error.StaleWorkspaceBinding, app.call("run.check", "old-check", .{ .ThreadID = "thread", .WorkspaceToken = old, .Text = "exit 1" }));
    const back = field(try app.call("agenticfs.switch", "toA", .{ .ThreadID = "thread", .WorkspaceToken = current }), "current");
    const token = field(back, "WorkspaceToken").string;
    try t.expectEqualStrings(field(first, "TerminalID").string, field(back, "TerminalID").string);
    try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.input", "", .{ .ThreadID = "thread", .WorkspaceToken = old, .input = "eA==" }));
    const keep = try app.call("agenticfs.suspend", "suspend", .{ .ThreadID = "thread", .WorkspaceToken = token, .exclusive = true });
    try t.expectEqualStrings("retained", field(field(keep, "current"), "WorkspaceState").string);
    const again = try app.call("agenticfs.activate", "resume", .{ .ThreadID = "thread", .WorkspaceToken = token });
    try t.expectEqualStrings(token, field(again, "WorkspaceToken").string);
    const layout = try app.call("terminal.layout", "", .{ .ThreadID = "thread", .WorkspaceToken = token });
    try t.expectEqual(2, field(layout, "panes").array.items.len);
    try shellMarker(app, token, dir_a, 2, "fourth");
    try t.expect(try afs.files.read(a, dir_b, "fourth") == null);
    try t.expect(try afs.files.read(a, dir_a, "third") == null);
    try t.expect(try afs.files.read(a, src, "one") == null);
    _ = try app.call("terminal.stop", "", .{ .ThreadID = "thread", .WorkspaceToken = token });
    const moved = field(try app.call("agenticfs.switch", "back", .{ .ThreadID = "thread", .WorkspaceToken = token }), "current");
    _ = try app.call("terminal.stop", "", .{ .ThreadID = "thread", .WorkspaceToken = field(moved, "WorkspaceToken").string });

    // Leave two live groups (including an inactive split) on the thread.
    const current_b = field(moved, "WorkspaceToken").string;
    _ = try app.call("terminal.attach", "", .{ .ThreadID = "thread", .WorkspaceToken = current_b });
    _ = try app.call("terminal.split", "", .{ .ThreadID = "thread", .WorkspaceToken = current_b, .Vertical = true });
    const selected = field(try app.call("agenticfs.switch", "again", .{ .ThreadID = "thread", .WorkspaceToken = current_b }), "current");
    const current_a = field(selected, "WorkspaceToken").string;
    _ = try app.call("terminal.attach", "", .{ .ThreadID = "thread", .WorkspaceToken = current_a });
    _ = try app.call("thread.delete", "delete", .{ .ThreadID = "thread" });
    try t.expect(!app.d.pty.bindings.current("thread", current_a));
    try t.expect(app.d.pty.retainThreadSession(field(selected, "TerminalID").string) == null);
    try t.expect(app.d.pty.retainThreadSession(field(moved, "TerminalID").string) == null);
}

test "agenticFS daemon accepting a reviewed change revalidates the exact candidate and does not publish it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const task = @import("task.zig");
    const sql = @import("../../c_libs.zig").sqlite;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-accept");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const src = try fs.join(a, root, "project");
    const app = try TestApp.start(a, try fs.join(a, root, "store"));
    defer app.close();
    try app.seed(src);
    const rules = try fs.join(a, src, "rules");
    try Dir.cwd().writeFile(io(), .{ .sub_path = rules, .data = "min=1\n#1\n#2\n#3\n#4\n#5\nmax=8\n" });
    _ = try afs.git.cmd(a, src, &.{ "add", "rules" });
    _ = try afs.git.cmd(a, src, &.{ "commit", "-qm", "constraints" });
    _ = try app.call("agenticfs.configure", "enable", .{ .enabled = true });
    const managed = try app.call("thread.create", "w", .{ .ProjectID = "project", .WorkspaceMode = "agenticfs", .PermissionMode = "full-access" });
    const thread = field(managed, "ID").string;
    const active = try app.call("agenticfs.activate", "", .{ .ThreadID = thread, .WorkspaceToken = field(managed, "WorkspaceToken").string });
    const path = field(active, "Worktree").string;
    const commit = field(active, "BaseCommit").string;
    const token = field(active, "WorkspaceToken").string;
    const check = ". ./rules && test $min -le $max";
    try Dir.cwd().writeFile(io(), .{ .sub_path = try fs.join(a, path, "rules"), .data = "min=6\n#1\n#2\n#3\n#4\n#5\nmax=8\n" });
    const snap = try task.captureForThread(a, app.d, thread, token, path, commit, null);
    const content = try std.json.Stringify.valueAlloc(a, .{
        .Command = check,
        .Passed = true,
        .FinalDigest = "test-evidence",
        .Snapshot = try std.json.parseFromSliceLeaky(std.json.Value, a, try task.snapshotJsonAlloc(a, snap, commit), .{}),
        .WorkspaceToken = token,
    }, .{});
    const art = try std.json.Stringify.valueAlloc(a, .{ .ID = "evidence", .Kind = "verification", .RunID = "done", .Content = content }, .{});
    try app.d.store.upsertRun("done", thread, "completed", 1, "{}", "{}");
    try app.d.store.insertArtifact("evidence", "done", art);
    const entry = try std.json.Stringify.valueAlloc(a, .{
        .ID = "test",
        .State = "ready",
        .WorkerThreadID = thread,
        .TargetThreadID = "thread",
        .SourceThreadID = "thread",
        .EvidenceID = "evidence",
        .SnapshotID = "approved",
        .Check = check,
    }, .{});
    const insert = try std.fmt.allocPrint(a, "INSERT INTO tasks(id,source_thread_id,target_thread_id,worker_thread_id,ordinal,data) VALUES('test','thread','thread','{s}',1,'{s}')", .{ thread, entry });
    try sql.exec(app.d.store.db, try a.dupeSentinel(u8, insert, 0));
    const bad = "min=1\n#1\n#2\n#3\n#4\n#5\nmax=4\n";
    try Dir.cwd().writeFile(io(), .{ .sub_path = rules, .data = bad });
    const blocked = try app.call("task.accept", "reject", .{ .ID = "test" });
    try t.expectEqualStrings("blocked", field(blocked, "State").string);
    try t.expect(field(blocked, "MergeClean").bool);
    try t.expectEqualStrings("passed", field(blocked, "SourceValidation").string);
    try t.expectEqualStrings("failed", field(blocked, "CandidateValidation").string);
    try t.expectEqualStrings(bad, (try afs.files.read(a, src, "rules")).?.bytes);
    try app.d.store.updateTaskJson("test", entry);
    const good = "min=1\n#1\n#2\n#3\n#4\n#5\nmax=9\n";
    try Dir.cwd().writeFile(io(), .{ .sub_path = rules, .data = good });
    const accepted = try app.call("task.accept", "accept", .{ .ID = "test" });
    try t.expectEqualStrings("accepted", field(accepted, "State").string);
    try t.expectEqualStrings("passed", field(accepted, "CandidateValidation").string);
    try t.expect(field(accepted, "CandidateID").string.len > 0);
    try t.expectEqualStrings(good, (try afs.files.read(a, src, "rules")).?.bytes);
}

test "agenticFS daemon run.check materializes a lazy snapshot and receives the private build cache" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-check");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const src = try fs.join(a, root, "project");
    const app = try TestApp.start(a, try fs.join(a, root, "store"));
    defer app.close();
    try app.seed(src);
    _ = try app.call("agenticfs.configure", "enable", .{ .enabled = true });
    const new = try app.call("agenticfs.new", "new", .{ .ThreadID = "thread", .mode = "agenticfs" });
    const token = field(field(new, "current"), "WorkspaceToken").string;
    const running = try app.call("run.check", "check", .{ .ThreadID = "thread", .WorkspaceToken = token, .Text = "test -d \"$KEPHAL_BUILD_CACHE\" && pwd -P > \"$KEPHAL_BUILD_CACHE/verified-cwd\"" });
    const until = std.Io.Clock.awake.now(io()).toMilliseconds() + 15000;
    while (app.d.active_runs.load(.acquire) > 0 and std.Io.Clock.awake.now(io()).toMilliseconds() < until)
        io().sleep(.fromMilliseconds(10), .awake) catch {};
    try t.expectEqual(0, app.d.active_runs.load(.acquire));
    const run = (try app.d.store.getRunJsonAlloc(field(running, "ID").string)).?;
    defer t.allocator.free(run);
    const final = try std.json.parseFromSliceLeaky(std.json.Value, a, run, .{});
    try t.expectEqualStrings("completed", field(final, "State").string);
    const view = field(try app.call("agenticfs.status", "", .{ .ThreadID = "thread" }), "current");
    const cache = field(view, "BuildCache").string;
    const path = field(view, "Worktree").string;
    try t.expect(!fs.eq(src, path) and !fs.within(path, cache));
    try t.expectEqualStrings(path, std.mem.trimEnd(u8, (try afs.files.read(a, cache, "verified-cwd")).?.bytes, "\r\n"));
}

test "agenticFS missing project store fences even a tokenless terminal and resumes only after the original store returns" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-missing-store");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const data = try fs.join(a, root, "data");
    const dir = try afs.Project.path(a, data, "project");
    const kept = try fs.join(a, root, "kept");
    const token = blk: {
        const app = try TestApp.start(a, data);
        defer app.close();
        try app.seed(try fs.join(a, root, "src"));
        _ = try app.call("agenticfs.configure", "enable", .{ .enabled = true });
        const new = try app.call("agenticfs.new", "explicit", .{ .ThreadID = "thread", .mode = "agenticfs" });
        const first = field(field(new, "current"), "WorkspaceToken").string;
        const active = try app.call("agenticfs.activate", "", .{ .ThreadID = "thread", .WorkspaceToken = first });
        break :blk field(active, "WorkspaceToken").string;
    };
    try Dir.cwd().renamePreserve(dir, .cwd(), kept, io());
    {
        const app = try TestApp.start(a, data);
        defer app.close();
        try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.attach", "", .{ .ThreadID = "thread" }));
        try t.expectError(error.StaleWorkspaceBinding, app.call("terminal.attach", "", .{ .ThreadID = "thread", .WorkspaceToken = token }));
        try t.expectError(error.AgenticStorageUnavailable, app.call("agenticfs.status", "", .{ .ThreadID = "thread" }));
        try t.expect(!try fs.exists(dir));
    }
    try Dir.cwd().renamePreserve(kept, .cwd(), dir, io());
    const restored = try TestApp.start(a, data);
    defer restored.close();
    try t.expect(restored.d.pty.bindings.current("thread", token));
}

test "agenticFS directory reservation excludes new terminals, nested shells, editors and run.check until publication" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-reservation");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const data = try fs.join(a, root, "store");
    const src = try fs.join(a, root, "project");
    const app = try TestApp.start(a, data);
    defer app.close();
    try app.seed(src);
    const nested = try fs.join(a, src, ".git");
    {
        const hold = try app.d.pty.reserveDirectory(src);
        defer hold.release();
        try t.expectError(error.WorkspaceBusy, app.d.pty.reserveDirectory(src));
        try t.expectError(error.WorkspaceBusy, app.d.pty.reserveDirectory(root));
        try t.expectError(error.WorkspaceBusy, app.d.pty.requireDirectory(nested));
        try app.d.pty.requireDirectory(data);
        try t.expectError(error.WorkspaceBusy, app.call("terminal.attach", "", .{ .ThreadID = "thread" }));
        try t.expectError(error.WorkspaceBusy, app.call("cli.spawn", "test-cli", .{ .project_id = "project" }));
        try t.expectError(error.WorkspaceBusy, app.call("file.delete", "test-delete", .{ .ThreadID = "thread", .Path = "file.txt" }));
        try t.expectError(error.WorkspaceBusy, app.call("run.check", "held-check", .{ .ThreadID = "thread", .Text = "exit 1" }));
    }
    try app.d.pty.requireDirectory(nested);
    const other = try app.d.pty.reserveDirectory(src);
    other.release();
    try t.expectEqualStrings("initial", (try afs.files.read(a, src, "file.txt")).?.bytes);
}

test "agenticFS switching during an agent turn leaves its running lease pinned until the next turn" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-next-turn");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const src = try fs.join(a, root, "project");
    const app = try TestApp.start(a, try fs.join(a, root, "data"));
    defer app.close();
    try app.seed(src);
    _ = try app.call("agenticfs.configure", "enable", .{ .ThreadID = "thread", .enabled = true });
    const d = app.d;
    {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        try d.thread_leases.put(d.allocator, try d.allocator.dupe(u8, "thread"), .{
            .run_id = try d.allocator.dupe(u8, "previous"),
            .writer_id = try d.allocator.dupe(u8, "old-writer"),
            .epoch = 1,
            .workspace_path = fs.hash(try fs.canonical(a, src)),
        });
    }
    defer {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        if (d.thread_leases.fetchRemove("thread")) |entry| {
            d.allocator.free(entry.key);
            var lease = entry.value;
            lease.deinit(d.allocator);
        }
    }
    const result = try app.call("agenticfs.new", "agent-new", .{ .ThreadID = "thread", .FromAgent = true });
    try t.expect(field(result, "pending_next_turn").bool and !field(result, "entered").bool);
    const selection = field(result, "current");
    try t.expectEqualStrings("snapshot", field(selection, "WorkspaceState").string);
    try t.expectError(error.StaleWorkspaceBinding, app.call("agenticfs.activate", "late", .{ .ThreadID = "thread", .FromAgent = true }));
    try t.expectError(error.StaleWorkspaceBinding, app.call("file.save", "late-write", .{ .ThreadID = "thread", .Path = "file.txt", .Text = "stale" }));
    const live = d.thread_leases.get("thread").?;
    try t.expectEqualStrings("", live.binding());
    try t.expectEqualStrings("previous", live.run_id);
    try t.expectEqualStrings("initial", (try afs.files.read(a, src, "file.txt")).?.bytes);
}

test "agenticFS automatic isolation keeps Git subdirectories and unsupported trees on worktrees" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-compatible-sources");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const src = try fs.join(a, root, "project");
    const data = try fs.join(a, root, "store");
    const app = try TestApp.start(a, data);
    defer app.close();
    try app.seed(src);
    const sub = try fs.join(a, src, "sub");
    try Dir.cwd().createDirPath(io(), sub);
    const nested = try app.call("project.open", "", .{ .Path = sub });
    const id = field(nested, "ID").string;
    const isolated = try app.call("thread.create", "subdir", .{ .ProjectID = id, .WorkspaceMode = "isolated" });
    try t.expectEqualStrings("worktree", field(isolated, "WorkspaceMode").string);
    try t.expect(try fs.exists(try fs.join(a, field(isolated, "Worktree").string, "file.txt")));
    try t.expect(!try afs.Project.configured(a, data, id));
    try t.expectError(error.InvalidProjectRoot, app.call("thread.create", "subdir-strict", .{ .ProjectID = id, .WorkspaceMode = "agenticfs" }));
    const retry = try app.call("thread.create", "subdir-retry", .{ .ProjectID = id, .WorkspaceMode = "isolated" });
    try t.expectEqualStrings("worktree", field(retry, "WorkspaceMode").string);

    // A gitlink is enough to test submodule handling without a network clone.
    const head = try afs.git.cmd(a, src, &.{ "rev-parse", "HEAD" });
    _ = try afs.git.cmd(a, src, &.{ "update-index", "--add", "--cacheinfo", "160000", head, "vendor" });
    _ = try afs.git.cmd(a, src, &.{ "commit", "-qm", "gitlink" });
    _ = try app.call("project.open", "", .{ .Path = src });
    const fallback = try app.call("thread.create", "gitlink", .{ .ProjectID = "project", .WorkspaceMode = "isolated" });
    try t.expectEqualStrings("worktree", field(fallback, "WorkspaceMode").string);
    try t.expect(fallback.object.get("WorkspaceToken") == null);
    try t.expectError(error.AgenticSubmoduleUnsupported, app.call("thread.create", "strict-gitlink", .{ .ProjectID = "project", .WorkspaceMode = "agenticfs" }));
    _ = try app.call("agenticfs.configure", "storage-limit", .{ .ProjectID = "project", .max_base_bytes = 1 });
    try t.expectError(error.AgenticBaseBudgetExceeded, app.call("thread.create", "honor-limit", .{ .ProjectID = "project", .WorkspaceMode = "isolated" }));
}

test "agenticFS inherited folder preferences preserve local behavior without changing an explicit isolation request" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-inherited-folder");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const data = try fs.join(a, root, "store");
    const app = try TestApp.start(a, data);
    defer app.close();
    for ([_]Str{ "plain", "unborn" }) |name| {
        const dir = try fs.join(a, root, name);
        try Dir.cwd().createDirPath(io(), dir);
        if (fs.eq(name, "unborn")) try afs.git.initRepo(a, dir, "sha1", false);
        const project = try app.call("project.open", "", .{ .Path = dir });
        const id = field(project, "ID").string;
        _ = try app.call("project.update", try std.mem.concat(a, u8, &.{ "prefer-", name }), .{ .ProjectID = id, .WorkspaceMode = "worktree" });
        const local = try app.call("thread.create", name, .{ .ProjectID = id });
        try t.expectEqualStrings(dir, field(local, "Worktree").string);
        try t.expect(!try afs.Project.configured(a, data, id));
        try t.expectError(error.CommittedGitRootRequired, app.call("thread.create", try std.mem.concat(a, u8, &.{ "explicit-", name }), .{ .ProjectID = id, .WorkspaceMode = "isolated" }));
    }
}

test "agenticFS recovers an unreadable startup switch on a revision-zero enable" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const obstacle = "agenticfs/control/agenticfs.sqlite";
    try tmp.dir.createDirPath(t.io, obstacle);
    const app = try TestApp.start(a, data);
    defer app.close();
    const before = try app.call("settings.get", "", struct {}{});
    try t.expect(!field(field(before, "agenticfs"), "enabled").bool);
    try tmp.dir.deleteDir(t.io, obstacle);
    const recovered = try app.call("agenticfs.configure", "repair-control", .{ .enabled = true, .control_revision = 0 });
    try t.expect(field(field(recovered, "control"), "enabled").bool);
    try t.expectEqual(0, field(field(recovered, "control"), "revision").integer);
    const after = try app.call("settings.get", "", struct {}{});
    try t.expect(field(field(after, "agenticfs"), "enabled").bool);
}

test "agenticFS relative data directory supports isolation and retains an opt-out on restart" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(t.io, a);
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const relative = try std.fs.path.relativeAlloc(a, cwd, null, cwd, dir);
    try t.expect(!std.fs.path.isAbsolute(relative));
    const source = try temp.createDirAlloc(a, t.io, "afs-relative");
    defer Dir.cwd().deleteTree(t.io, source) catch {};
    {
        const app = try TestApp.start(a, relative);
        defer app.close();
        try app.seed(source);
        const first = try app.call("thread.create", "relative-isolation", .{ .ProjectID = "project", .WorkspaceMode = "isolated" });
        try t.expectEqualStrings("agenticfs", field(first, "WorkspaceMode").string);
        _ = try app.call("agenticfs.configure", "relative-off", .{ .enabled = false, .control_revision = 0 });
    }
    const app = try TestApp.start(a, relative);
    defer app.close();
    try t.expect(std.fs.path.isAbsolute(app.d.data_dir));
    const settings = try app.call("settings.get", "", struct {}{});
    try t.expect(!field(field(settings, "agenticfs"), "enabled").bool);
    try t.expectEqual(1, field(field(settings, "agenticfs"), "revision").integer);
}

test "agenticFS global control works before opening a project and governs old and new projects across restarts" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = temp.path("afs-all-projects");
    defer Dir.cwd().deleteTree(io(), root) catch {};
    const data = try fs.join(a, root, "store");
    const cmd = .{ .enabled = true, .control_revision = 1 };
    {
        const app = try TestApp.start(a, data);
        defer app.close();
        const initial = try app.call("agenticfs.status", "", struct {}{});
        try t.expect(field(field(initial, "control"), "enabled").bool);
        try t.expectEqual(0, field(field(initial, "control"), "revision").integer);
        const defaults = try app.call("settings.get", "", struct {}{});
        try t.expect(field(field(defaults, "agenticfs"), "enabled").bool);
        try t.expect(!try fs.exists(try fs.join(a, data, "agenticfs/control")));
        _ = try app.call("agenticfs.configure", "initial-off", .{ .enabled = false, .control_revision = 0 });
        try t.expectError(error.MissingThread, app.call("agenticfs.configure", "unbound", .{ .FromAgent = true, .enabled = true }));
        try t.expectError(error.InvalidWorkspaceRequest, app.call("agenticfs.configure", "mixed", .{ .enabled = true, .native_clone = true }));
        const on = try app.call("agenticfs.configure", "global-on", cmd);
        try t.expectEqualStrings("global", field(on, "scope").string);
        const settings = try app.call("settings.get", "", struct {}{});
        try t.expect(field(field(settings, "agenticfs"), "enabled").bool);
        try t.expectEqual(2, field(field(settings, "agenticfs"), "revision").integer);
        const saved = try app.call("settings.save", "other-preferences", struct {}{});
        try t.expect(field(field(saved, "agenticfs"), "enabled").bool);
        try t.expect(!try fs.exists(try fs.join(a, data, "agenticfs/projects")));
    }
    var id: Str = "";
    var token: Str = "";
    {
        const app = try TestApp.start(a, data);
        defer app.close();
        try app.seed(try fs.join(a, root, "first"));
        try app.seedNamed(try fs.join(a, root, "second"), "second", "thread-b");
        for ([_]Str{ "project", "second" }) |project| {
            const status = try app.call("agenticfs.status", "", .{ .ProjectID = project });
            try t.expect(field(field(status, "control"), "enabled").bool);
            try t.expect(!field(status, "policy").object.contains("enabled"));
            try t.expect(!try afs.Project.configured(a, data, project));
        }
        _ = try app.call("agenticfs.configure", "project-budget", .{ .ProjectID = "project", .idle_cache_bytes = 4096 });
        const legacy = try app.call("project.update", "legacy", .{ .ProjectID = "project", .WorkspaceMode = "worktree" });
        try t.expectEqualStrings("isolated", field(legacy, "WorkspaceMode").string);
        const first = try app.call("thread.create", "global-thread", .{ .ProjectID = "project" });
        try t.expectEqualStrings("agenticfs", field(first, "WorkspaceMode").string);
        const second = try app.call("agenticfs.new", "global-new", .{ .ThreadID = "thread-b", .FromAgent = true });
        try t.expectEqualStrings("agenticfs", field(second, "backend").string);
        id = field(second, "workspace_id").string;
        token = field(field(second, "current"), "WorkspaceToken").string;
        try t.expectError(error.StaleWorkspaceBinding, app.call("agenticfs.configure", "wrong", .{ .ThreadID = "thread-b", .FromAgent = true, .enabled = false }));
        try t.expectError(error.AgenticPolicyChanged, app.call("agenticfs.configure", "stale", .{ .enabled = false, .control_revision = 0 }));
        _ = try app.call("agenticfs.configure", "global-off", .{ .ThreadID = "thread-b", .FromAgent = true, .WorkspaceToken = token, .enabled = false, .control_revision = 2 });
        const replay = try app.call("agenticfs.configure", "global-on", cmd);
        try t.expect(!field(field(replay, "control"), "enabled").bool);
        try t.expectEqual(3, field(field(replay, "control"), "revision").integer);
        try t.expectError(error.AgenticDisabled, app.call("thread.create", "force", .{ .ProjectID = "project", .WorkspaceMode = "agenticfs" }));
        try t.expectError(error.AgenticDisabled, app.call("agenticfs.new", "once", .{ .ThreadID = "thread", .mode = "agenticfs" }));
        try t.expectError(error.AgenticPolicyChanged, app.call("agenticfs.new", "old-ui", .{ .ThreadID = "thread", .control_revision = 2 }));
        const preference = try app.call("project.update", "legacy-on", .{ .ProjectID = "project", .WorkspaceMode = "agenticfs" });
        try t.expectEqualStrings("isolated", field(preference, "WorkspaceMode").string);
        const fallback = try app.call("thread.create", "fallback", .{ .ProjectID = "project" });
        try t.expectEqualStrings("worktree", field(fallback, "WorkspaceMode").string);
    }
    const app = try TestApp.start(a, data);
    defer app.close();
    const settings = try app.call("settings.get", "", struct {}{});
    try t.expect(!field(field(settings, "agenticfs"), "enabled").bool);
    const current = try app.call("agenticfs.status", "", .{ .ThreadID = "thread-b" });
    try t.expectEqualStrings(id, field(field(current, "current"), "WorkspaceID").string);
    try t.expectEqualStrings(token, field(current, "workspace_token").string);
    try t.expect(!field(field(current, "control"), "enabled").bool);
    try t.expectEqual(1, field(current, "workspaces").array.items.len);
    const project = try app.call("agenticfs.status", "", .{ .ProjectID = "project" });
    try t.expectEqual(4096, field(field(project, "policy"), "idle_cache_bytes").integer);
    try t.expectEqual(1, field(project, "workspaces").array.items.len);
}
