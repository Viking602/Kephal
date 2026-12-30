//! Drive the actual CLI and stdio bridge. Only Git is exposed in the
//! daemon's PATH, and no command uses a developer's account or daemon.
const std = @import("std");
const t = std.testing;
const Env = @import("e2e.zig").Env;
const afs = @import("../agenticfs/mod.zig");
const fs = afs.fs;
const Str = []const u8;
const A = std.mem.Allocator;
const V = std.json.Value;

fn workspace(a: A, e: *Env, thread: Str, args: []const Str) !V {
    const prefix: []const Str = if (thread.len == 0) &.{"workspace"} else &.{ "workspace", "--thread-id", thread };
    const argv = try std.mem.concat(a, Str, &.{ prefix, args });
    var out = try e.run(argv, null);
    defer out.deinit(e.a);
    if (out.code != 0) {
        std.debug.print("workspace {s}: {s}\n", .{ args[0], out.stderr });
        return error.UnexpectedExitCode;
    }
    return std.json.parseFromSliceLeaky(V, a, out.stdout, .{ .allocate = .alloc_always });
}

fn field(o: V, key: Str) V {
    return o.object.get(key).?;
}

test "agenticFS CLI and stdio MCP create once, reject old grants, disable and keep saved work" {
    if (@import("builtin").os.tag == .windows or !try fs.exists("/usr/bin/git")) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try Env.init(t.allocator);
    defer env.deinit();
    const root = try fs.join(a, env.root, "work");
    const cwd = std.Io.Dir.cwd();
    try cwd.symLink(fs.io(), "/usr/bin/git", try fs.join(a, env.bin_dir, "git"), .{});
    try afs.git.initRepo(a, root, "sha1", false);
    try cwd.writeFile(fs.io(), .{ .sub_path = try fs.join(a, root, "file.txt"), .data = "start" });
    _ = try afs.git.cmd(a, root, &.{ "add", "file.txt" });
    _ = try afs.git.cmd(a, root, &.{ "commit", "-qm", "initial" });
    try env.startDaemon(&.{"--exit-with-parent"}, .pipe);
    try t.expect(!field(field(try workspace(a, &env, "", &.{"status"}), "control"), "enabled").bool);
    const enabled = try workspace(a, &env, "", &.{"enable"});
    try t.expectEqualStrings("global", field(enabled, "scope").string);
    try t.expect(field(field(enabled, "control"), "enabled").bool);
    const thread = try env.newThread("agenticfs");
    defer env.a.free(thread);
    try t.expect(field(field(try workspace(a, &env, thread, &.{"status"}), "control"), "enabled").bool);
    try env.environ.put("KEPHAL_WORKSPACE_TOKEN", &@as([64]u8, @splat('a')));
    try env.environ.put("KEPHAL_THREAD_ID", thread);
    const input =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"workspace_new","arguments":{}}}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"workspace_new","arguments":{"WorkspaceToken":"forged","ThreadID":"other"}}}
        \\
    ;
    var mcp = try env.run(&.{ "mcp", "--thread-id", thread }, input);
    defer mcp.deinit(env.a);
    try t.expectEqual(@as(?u8, 0), mcp.code);
    var responses = std.mem.tokenizeScalar(u8, mcp.stdout, '\n');
    var good: usize = 0;
    var stale: usize = 0;
    while (responses.next()) |line| {
        const response = try std.json.parseFromSliceLeaky(V, a, line, .{});
        if (field(response, "id").integer == 1) continue;
        const result = field(response, "result");
        const body = try std.json.parseFromSliceLeaky(V, a, field(field(result, "content").array.items[0], "text").string, .{});
        if (result.object.get("isError")) |is_error| {
            try t.expect(is_error.bool);
            try t.expectEqualStrings("StaleWorkspaceBinding", field(body, "message").string);
            stale += 1;
        } else {
            try t.expectEqualStrings("agenticfs", field(body, "backend").string);
            try t.expect(field(body, "entered").bool);
            good += 1;
        }
    }
    try t.expectEqual(1, good);
    try t.expectEqual(1, stale);
    _ = env.environ.swapRemove("KEPHAL_WORKSPACE_TOKEN");
    _ = env.environ.swapRemove("KEPHAL_THREAD_ID");
    const status = try workspace(a, &env, thread, &.{"status"});
    try t.expectEqual(1, field(status, "workspaces").array.items.len);
    try t.expectEqualStrings("", field(field(status, "current"), "Worktree").string);
    const token = field(status, "workspace_token").string;
    const active = try workspace(a, &env, thread, &.{"activate"});
    try t.expect(!fs.eq(token, field(active, "WorkspaceToken").string));
    try t.expect(!fs.eq(root, field(active, "Worktree").string));
    var old = try env.run(&.{ "workspace", "switch", "local", "--thread-id", thread, "--binding", token }, null);
    defer old.deinit(env.a);
    try t.expect(old.code == 1 and @import("e2e.zig").contains(old.stderr, "StaleWorkspaceBinding"));
    const another = try workspace(a, &env, thread, &.{ "new", "--command-id", "cli-new-replay" });
    const replay = try workspace(a, &env, thread, &.{ "new", "--command-id", "cli-new-replay" });
    const id = field(another, "workspace_id").string;
    try t.expectEqualStrings(id, field(replay, "workspace_id").string);
    _ = try workspace(a, &env, thread, &.{ "switch", "previous" });
    const dry_input = try std.json.Stringify.valueAlloc(a, .{ .release = .{ .kind = "workspace", .id = id } }, .{});
    const plan = try workspace(a, &env, thread, &.{ "maintain", dry_input });
    try t.expect(!field(plan, "committed").bool);
    const proof = field(plan, "proof").string;
    try t.expectEqual(64, proof.len);
    const confirmed = try std.json.Stringify.valueAlloc(a, .{ .release = .{ .kind = "workspace", .id = id, .proof = proof } }, .{});
    const released = try workspace(a, &env, thread, &.{ "maintain", confirmed, "--confirm", "--command-id", "cli-release" });
    try t.expect(field(released, "committed").bool);
    const global = try workspace(a, &env, thread, &.{ "maintain", "{\"global_cache\":{\"idle_cache_bytes\":0},\"collect\":true}", "--confirm" });
    try t.expectEqual(0, field(global, "idle_budget").integer);
    const report = try workspace(a, &env, thread, &.{ "maintain", "{\"global_cache\":{}}" });
    try t.expect(field(report, "dry_run").bool);
    _ = try workspace(a, &env, "", &.{"disable"});
    const file = try workspace(a, &env, thread, &.{ "files", "{\"action\":\"read\",\"path\":\"file.txt\"}" });
    try t.expectEqualStrings("start", field(file, "content").string);
    const off = try workspace(a, &env, thread, &.{"status"});
    try t.expect(!field(field(off, "control"), "enabled").bool);
    try t.expectEqual(1, field(off, "workspaces").array.items.len);
}

fn runTurn(a: A, e: *Env, thread: Str, token: Str) !V {
    const params = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = thread, .WorkspaceToken = token, .Text = "check my workspace" }, .{});
    const run = try e.rpcId("run.send", params);
    defer e.a.free(run);
    try e.waitActiveRuns(0);
    return field(try workspace(a, e, thread, &.{"status"}), "current");
}

test "agenticFS fake Codex receives separate A B A directories and no stale process can return from the pool" {
    if (@import("builtin").os.tag == .windows or !try fs.exists("/usr/bin/git")) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try Env.init(t.allocator);
    defer env.deinit();
    const root = try fs.join(a, env.root, "work");
    const cwd = std.Io.Dir.cwd();
    try cwd.symLink(fs.io(), "/usr/bin/git", try fs.join(a, env.bin_dir, "git"), .{});
    try afs.git.initRepo(a, root, "sha1", false);
    try cwd.writeFile(fs.io(), .{ .sub_path = try fs.join(a, root, "source"), .data = "start" });
    _ = try afs.git.cmd(a, root, &.{ "add", "source" });
    _ = try afs.git.cmd(a, root, &.{ "commit", "-qm", "initial" });
    const log = try fs.join(a, env.root, "turns.txt");
    const script = try std.mem.concat(a, u8, &.{
        "#!/bin/sh\nout='", log, "'\n",
        \\if [ "$1" = --version ]; then echo "codex-cli 0.126.0"; exit 0; fi
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) echo '{"jsonrpc":"2.0","id":1,"result":{}}' ;;
        \\    *'"method":"thread/resume"'*) echo 'unexpected resume' >> "$out"; exit 57 ;;
        \\    *'"method":"thread/start"'*)
        \\      echo '{"jsonrpc":"2.0","id":2,"result":{"thread":{"id":"ct-test"}}}' ;;
        \\    *'"method":"turn/start"'*)
        \\      printf '%s|%s|%s|%s\n' "$PWD" "$KEPHAL_BUILD_CACHE" "$KEPHAL_WORKSPACE_BINDING" "$$" >> "$out"
        \\      echo '{"jsonrpc":"2.0","id":3,"result":{"turn":{"id":"turn-test"}}}'
        \\      echo '{"method":"turn/started","params":{"threadId":"ct-test","turn":{"id":"turn-test"}}}'
        \\      echo '{"method":"turn/completed","params":{"threadId":"ct-test","turn":{"id":"turn-test","status":"completed"}}}' ;;
        \\  esac
        \\done
        \\
    });
    try cwd.writeFile(fs.io(), .{ .sub_path = try fs.join(a, env.bin_dir, "codex"), .data = script, .flags = .{ .permissions = if (fs.windows) .default_file else .fromMode(0o755) } });
    try env.startDaemon(&.{"--exit-with-parent"}, .pipe);
    const thread = try env.newThread("run from snapshots");
    defer env.a.free(thread);
    _ = try workspace(a, &env, thread, &.{"enable"});
    const wa = field(try workspace(a, &env, thread, &.{"new"}), "current");
    const left = try runTurn(a, &env, thread, field(wa, "WorkspaceToken").string);
    const wb = field(try workspace(a, &env, thread, &.{"new"}), "current");
    const right = try runTurn(a, &env, thread, field(wb, "WorkspaceToken").string);
    const previous = field(try workspace(a, &env, thread, &.{"switch"}), "current");
    const back = try runTurn(a, &env, thread, field(previous, "WorkspaceToken").string);
    try t.expectEqualStrings(field(left, "Worktree").string, field(back, "Worktree").string);
    try t.expect(!fs.eq(field(left, "WorkspaceToken").string, field(back, "WorkspaceToken").string));
    try t.expect(!fs.eq(field(left, "BuildCache").string, field(right, "BuildCache").string));
    const text = try cwd.readFileAlloc(fs.io(), log, a, .limited(4096));
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var seen = std.StringHashMapUnmanaged(void).empty;
    for ([_]V{ left, right, back }) |expected| {
        var values = std.mem.splitScalar(u8, lines.next() orelse return error.MissingTurn, '|');
        for ([_]Str{ "Worktree", "BuildCache", "WorkspaceToken" }) |key| {
            try t.expectEqualStrings(field(expected, key).string, values.next() orelse return error.MalformedTurn);
        }
        const pid = values.next() orelse return error.MissingPid;
        try t.expect(!(try seen.getOrPut(a, pid)).found_existing);
    }
    try t.expect(lines.next() == null);
}

test "agenticFS native CLI can fork, resolve, verify and apply in a plain folder with no Git on PATH" {
    if (fs.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try Env.init(t.allocator);
    defer env.deinit();
    try env.environ.put("PATH", env.bin_dir);
    const root = try fs.join(a, env.root, "plain");
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(fs.io(), root, fs.private_dir);
    const path = try fs.join(a, root, "file.txt");
    try cwd.writeFile(fs.io(), .{ .sub_path = path, .data = "before\n" });
    try env.startDaemon(&.{"--exit-with-parent"}, .pipe);
    const project = try env.rpcId("project.open", try std.json.Stringify.valueAlloc(a, .{ .Path = root, .Name = "plain" }, .{}));
    defer env.a.free(project);
    const thread = try env.rpcId("thread.create", try std.json.Stringify.valueAlloc(a, .{
        .ProjectID = project,
        .Runtime = "codex",
        .PermissionMode = "full-access",
        .WorkspaceMode = "local",
    }, .{}));
    defer env.a.free(thread);
    _ = try workspace(a, &env, "", &.{"enable"});
    const first = try workspace(a, &env, thread, &.{ "new", "{\"import_files\":[\"file.txt\"]}" });
    const current = field(first, "current");
    try t.expectEqualStrings("native_v2", field(current, "WorkspaceFormat").string);
    const child = try workspace(a, &env, thread, &.{"new"});
    try t.expectEqualStrings("", field(field(child, "current"), "Worktree").string);
    const run = field(try workspace(a, &env, thread, &.{"activate"}), "Worktree").string;
    try t.expect(!try fs.exists(try fs.join(a, run, ".git")));
    try cwd.writeFile(fs.io(), .{ .sub_path = try fs.join(a, run, "file.txt"), .data = "source\n" });
    try cwd.writeFile(fs.io(), .{ .sub_path = path, .data = "target\n" });
    const preview = try workspace(a, &env, thread, &.{ "preview", "{\"target\":\"main\"}" });
    try t.expect(!field(preview, "clean").bool and field(preview, "partial").bool);
    const resolved = try workspace(a, &env, thread, &.{ "preview", try std.json.Stringify.valueAlloc(a, .{
        .candidate_id = field(preview, "id").string,
        .resolutions = .{.{ .path = "file.txt", .take = "text", .content = "both\n" }},
    }, .{}) });
    const id = field(resolved, "id").string;
    try t.expectEqualStrings("target\n", (try afs.files.read(a, root, "file.txt")).?.bytes);
    const checked = try workspace(a, &env, thread, &.{
        "verify", id,
        \\{"argv":["/bin/sh","-c","read line < file.txt && test ! -e .git && echo \"$line\""]}
    });
    try t.expect(!field(field(checked, "candidate"), "partial").bool);
    try t.expectEqualStrings("source\n", field(field(checked, "report"), "source_output").string);
    try t.expectEqualStrings("both\n", field(field(checked, "report"), "candidate_output").string);
    _ = try workspace(a, &env, thread, &.{ "apply", id, "--confirm" });
    try t.expectEqualStrings("both\n", (try afs.files.read(a, root, "file.txt")).?.bytes);
    try t.expectEqualStrings("source\n", (try afs.files.read(a, run, "file.txt")).?.bytes);
    try t.expect(!try fs.exists(try fs.join(a, root, ".git")));
}
