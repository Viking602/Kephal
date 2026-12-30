//! Tests of the runtime.commands catalog (ext/commands.zig) and of the RPC.
const std = @import("std");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const ext = @import("../../ext/ext.zig");
const commands = @import("../../ext/commands.zig");
const rc_rpc = @import("runtime_commands.zig");
const AgentCommand = commands.AgentCommand;
const testing = std.testing;

/// A temporary directory with its absolute path.
const Tmp = struct {
    tmp: testing.TmpDir,
    path: []const u8,

    fn init(a: std.mem.Allocator) !Tmp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(testing.io, ".", a) };
    }

    /// Writes `data` to `sub_path` and creates the parent directories.
    fn put(self: *Tmp, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn sub(self: *const Tmp, a: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fs.path.join(a, &.{ self.path, rel });
    }
};

fn find(cmds: []const AgentCommand, name: []const u8) ?AgentCommand {
    for (cmds) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

fn namesAlloc(a: std.mem.Allocator, cmds: []const AgentCommand) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cmds, 0..) |c, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, c.name);
    }
    return out.items;
}

test "merge keeps the first item, fills its empty fields and sorts by rank and name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = [_]AgentCommand{
        .{ .name = "/Review", .scope = "builtin" },
        .{ .name = "__hidden" },
        .{ .name = "$  " },
        .{ .name = "zeta", .kind = "skill", .scope = "user", .path = "/z" },
        .{ .name = "alpha", .kind = "skill", .scope = "project" },
        .{ .name = "new", .scope = "host", .host_action = "new" },
    };
    const second = [_]AgentCommand{
        .{ .name = "review", .description = "Review code", .kind = "skill", .path = "/r/SKILL.md", .argument_hint = "[focus]" },
        .{ .name = "Beta", .scope = "plugin" },
        .{ .name = "NEW", .description = "later" },
    };
    const out = try commands.merge(a, &.{ &first, &second });
    try testing.expectEqualStrings("alpha,zeta,Review,Beta,new", try namesAlloc(a, out));
    const review = find(out, "Review").?;
    try testing.expectEqualStrings("skill", review.kind);
    try testing.expectEqualStrings("Review code", review.description);
    try testing.expectEqualStrings("/r/SKILL.md", review.path);
    try testing.expectEqualStrings("[focus]", review.argument_hint);
    try testing.expectEqualStrings("command", find(out, "Beta").?.kind);
    try testing.expectEqualStrings("later", find(out, "new").?.description);
}

test "builtinCommands lists the CLI commands, then the host commands with the runtime as source" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const codex = try commands.builtinCommands(a, " Codex ");
    try testing.expectEqual(@as(usize, 11), codex.len);
    try testing.expectEqualStrings("compact", codex[0].name);
    try testing.expectEqualStrings("builtin", codex[0].scope);
    try testing.expectEqualStrings("speed:fast", find(codex, "fast").?.host_action);
    try testing.expectEqualStrings("codex", codex[10].source);
    try testing.expectEqualStrings("settings", codex[10].name);

    const other = try commands.builtinCommands(a, "ZZ");
    try testing.expectEqualStrings("new,model,effort,diff,settings", try namesAlloc(a, other));
    for (other) |c| try testing.expectEqualStrings("zz", c.source);
}

test "scanSkillsDir reads SKILL.md files, adds .system skills and skips hidden ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try Tmp.init(a);
    defer tmp.tmp.cleanup();
    try tmp.put("skills/a/SKILL.md", "---\nname: alpha-x\ndescription: First skill\nargument-hint: <arg>\n---\nBody\n");
    try tmp.put("skills/b/SKILL.md", "No frontmatter\n");
    try tmp.put("skills/.system/sys/SKILL.md", "---\ndescription: System\n---\n");
    try tmp.put("skills/.hidden/SKILL.md", "x");
    try tmp.put("skills/__x/SKILL.md", "x");
    try tmp.put("skills/c/README.md", "x");
    try tmp.put("skills/swarm_pane/SKILL.md", "x");
    try tmp.put("skills/note.txt", "x");

    const dir = try tmp.sub(a, "skills");
    const out = try commands.scanSkillsDir(a, dir, "agy", "builtin");
    try testing.expectEqualStrings("sys,alpha-x,b", try namesAlloc(a, out));
    try testing.expectEqualStrings("system", out[0].scope);
    try testing.expectEqualStrings("skill", out[1].kind);
    try testing.expectEqualStrings("First skill", out[1].description);
    try testing.expectEqualStrings("<arg>", out[1].argument_hint);
    try testing.expect(std.mem.endsWith(u8, out[1].path, "SKILL.md"));

    const user = try commands.scanSkillsDir(a, dir, "codex", "user");
    try testing.expectEqualStrings("sys,alpha-x,b,swarm_pane", try namesAlloc(a, user));
    try testing.expectEqual(@as(usize, 0), (try commands.scanSkillsDir(a, try tmp.sub(a, "missing"), "codex", "user")).len);
}

test "scanMarkdownCommandsDir names nested files with colons and takes the first body line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try Tmp.init(a);
    defer tmp.tmp.cleanup();
    try tmp.put("cmds/plan.md", "---\ndescription: Plan it\nargument-hint: <task>\n---\nbody\n");
    try tmp.put("cmds/sc/analyze.MD", "\n# Analyze the code\nmore\n");
    const xs: [130]u8 = @splat('x');
    try tmp.put("cmds/long.md", "- " ++ xs ++ "\n");
    try tmp.put("cmds/.git/x.md", "x");
    try tmp.put("cmds/notes.txt", "x");
    try tmp.put("cmds/__private.md", "x");

    const out = try commands.scanMarkdownCommandsDir(a, try tmp.sub(a, "cmds"), "claude", "project");
    try testing.expectEqualStrings("long,plan,sc:analyze", try namesAlloc(a, out));
    try testing.expectEqualStrings(xs[0..120] ++ "\u{2026}", out[0].description);
    try testing.expectEqualStrings("Plan it", out[1].description);
    try testing.expectEqualStrings("<task>", out[1].argument_hint);
    try testing.expectEqualStrings("command", out[1].kind);
    try testing.expectEqualStrings("Analyze the code", out[2].description);
    try testing.expectEqualStrings("claude", out[2].source);
    try testing.expectEqualStrings("project", out[2].scope);
}

test "discoverRuntimeCommands puts project skills first and adds the probed commands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try Tmp.init(a);
    defer tmp.tmp.cleanup();
    try tmp.put("wt/.claude/skills/dup/SKILL.md", "---\ndescription: project copy\n---\n");
    try tmp.put("home/.claude/skills/dup/SKILL.md", "---\ndescription: user copy\n---\n");
    try tmp.put("home/.claude/commands/hello.md", "Say hello\n");
    const probed = [_]AgentCommand{
        .{ .name = "dup", .description = "probed" },
        .{ .name = "probed-cmd", .scope = "user" },
    };
    const wt = try tmp.sub(a, "wt");
    const home = try tmp.sub(a, "home");

    const out = try commands.discoverRuntimeCommands(a, "Claude", wt, home, &probed);
    const dup = find(out, "dup").?;
    try testing.expectEqualStrings("skill", dup.kind);
    try testing.expectEqualStrings("project", dup.scope);
    try testing.expectEqualStrings("project copy", dup.description);
    try testing.expectEqualStrings("dup", out[0].name);
    try testing.expectEqualStrings("Say hello", find(out, "hello").?.description);
    try testing.expect(find(out, "probed-cmd") != null);
    try testing.expectEqualStrings("claude", find(out, "new").?.source);
    try testing.expectEqualStrings("host", out[out.len - 1].scope);

    try testing.expectEqual(@as(usize, 0), (try commands.discoverRuntimeCommands(a, "zz", wt, home, &probed)).len);
}

test "discoverManaged keeps managed skills and only builtin, system and host probes under clean startup" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try Tmp.init(a);
    defer tmp.tmp.cleanup();
    try tmp.put("home/.agents/skills/shared-one/SKILL.md", "---\ndescription: Shared\n---\n");
    try tmp.put("home/.claude/skills/native/SKILL.md", "x");
    try tmp.put("home/.claude/commands/hello.md", "Say hello\n");
    try tmp.put("home/.codex/skills/.system/sys-skill/SKILL.md", "x");
    try tmp.put("home/.codex/skills/codex-user/SKILL.md", "x");
    try tmp.put("wt/.agents/skills/proj-one/SKILL.md", "x");
    const probed = [_]AgentCommand{
        .{ .name = "probe-user", .scope = "user" },
        .{ .name = "probe-builtin", .scope = "builtin" },
    };
    var req: commands.Request = .{ .runtime = "Claude", .worktree = try tmp.sub(a, "wt"), .home = try tmp.sub(a, "home"), .probed = &probed };

    const clean: ext.ExtensionSettings = .{};
    const out = try commands.discoverManaged(a, &clean, req);
    try testing.expectEqualStrings("proj-one", out[0].name);
    try testing.expectEqualStrings("project", out[0].scope);
    const shared_one = find(out, "shared-one").?;
    try testing.expectEqualStrings("user", shared_one.scope);
    try testing.expectEqualStrings("claude", shared_one.source);
    try testing.expectEqualStrings("Shared", shared_one.description);
    try testing.expect(find(out, "native") == null);
    try testing.expect(find(out, "hello") == null);
    try testing.expect(find(out, "probe-user") == null);
    try testing.expect(find(out, "probe-builtin") != null);
    try testing.expect(find(out, "compact") != null);

    req.runtime = "codex";
    const codex = try commands.discoverManaged(a, &clean, req);
    try testing.expectEqualStrings("system", find(codex, "sys-skill").?.scope);
    try testing.expect(find(codex, "codex-user") == null);

    req.runtime = "claude";
    const open: ext.ExtensionSettings = .{ .clean_startup = false };
    const full = try commands.discoverManaged(a, &open, req);
    try testing.expect(find(full, "native") != null);
    try testing.expect(find(full, "hello") != null);
    try testing.expect(find(full, "probe-user") != null);
}

test "skill switches filter direct scans and stale probes before merging same-name copies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try Tmp.init(a);
    defer tmp.tmp.cleanup();
    try tmp.put("home/.agents/skills/one/SKILL.md", "---\nname: same-name\ndescription: allowed copy\n---\n");
    try tmp.put("home/.agents/skills/two/SKILL.md", "---\nname: renamed\ndescription: hidden\n---\n");
    try tmp.put("wt/.agents/skills/local/SKILL.md", "---\nname: same-name\ndescription: hidden copy\n---\n");
    const hidden = try tmp.sub(a, "home/.agents/skills/two/SKILL.md");
    const req: commands.Request = .{
        .runtime = "codex",
        .home = try tmp.sub(a, "home"),
        .worktree = try tmp.sub(a, "wt"),
        .probed = &.{
            .{ .name = "renamed", .kind = "skill", .scope = "host", .path = hidden },
            .{ .name = "$Renamed", .kind = "skill", .scope = "host" },
            .{ .name = "regular-command", .kind = "command", .scope = "host" },
        },
    };
    var settings = try ext.loadSettings(a, "",
        \\{"shared_skill_overrides":{"shared:two":{"disabled":true},"project:local":{"runtimes":["pi"]}}}
    );
    for ([_]bool{ true, false }) |clean| {
        settings.clean_startup = clean;
        const out = try commands.discoverManaged(a, &settings, req);
        try testing.expect(find(out, "renamed") == null);
        try testing.expectEqualStrings("allowed copy", find(out, "same-name").?.description);
        try testing.expect(find(out, "regular-command") != null);
    }
    const restored = try commands.discoverManaged(a, &.{}, req);
    try testing.expect(find(restored, "renamed") != null);
    try testing.expectEqualStrings("hidden copy", find(restored, "same-name").?.description);
}

test "probedCommands reads the Commands of an available runtime only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const probe =
        \\{"claude":{"Available":true,"Commands":[{"name":"x","displayName":"X","kind":"skill","scope":"user","argumentHint":"[a]","hostAction":"h","path":"/p","source":"claude","description":"d"}]},
        \\"codex":{"Available":false,"Commands":[{"name":"y"}]}}
    ;
    const got = try commands.probedCommands(a, probe, "claude");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("X", got[0].display_name);
    try testing.expectEqualStrings("[a]", got[0].argument_hint);
    try testing.expectEqualStrings("h", got[0].host_action);
    try testing.expectEqual(@as(usize, 0), (try commands.probedCommands(a, probe, "codex")).len);
    try testing.expectEqual(@as(usize, 0), (try commands.probedCommands(a, probe, "pi")).len);
    try testing.expectEqual(@as(usize, 0), (try commands.probedCommands(a, "", "pi")).len);
}

test "writeJsonAlloc writes the Go field names and leaves out empty fields" {
    const a = testing.allocator;
    const empty = try commands.writeJsonAlloc(a, &.{});
    defer a.free(empty);
    try testing.expectEqualStrings("[]", empty);
    const cmds = [_]AgentCommand{
        .{ .name = "fast", .description = "Go \"fast\"", .kind = "command", .scope = "host", .source = "codex", .host_action = "speed:fast" },
        .{ .name = "s", .display_name = "S", .argument_hint = "<x>", .kind = "skill", .path = "/s/SKILL.md" },
    };
    const out = try commands.writeJsonAlloc(a, &cmds);
    defer a.free(out);
    try testing.expectEqualStrings(
        \\[{"name":"fast","description":"Go \"fast\"","kind":"command","scope":"host","source":"codex","hostAction":"speed:fast"},{"name":"s","displayName":"S","argumentHint":"<x>","kind":"skill","path":"/s/SKILL.md"}]
    , out);
}

test "runtime.commands returns the catalog through the dispatch path" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", dir);
    defer d.deinit();
    const subs = try Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
    defer subs.deinit();
    subs.attach(d);
    try tmp.dir.createDirPath(testing.io, "home");
    const home = try std.fs.path.join(a, &.{ dir, "home" });
    defer a.free(home);
    rc_rpc.home_override = home;
    defer rc_rpc.home_override = null;
    a.free(d.probe_json);
    d.probe_json = try a.dupe(u8,
        \\{"codex":{"ID":"codex","Available":true,"Commands":[
        \\{"name":"kephal-test-probe-builtin","kind":"command","scope":"builtin","source":"codex"},
        \\{"name":"kephal-test-probe-user","kind":"command","scope":"user","source":"codex"}]}}
    );

    const res = try d.dispatchRpc("runtime.commands", "", "{}", false);
    defer res.deinit(a);
    const got = try std.json.parseFromSlice(std.json.Value, a, res.body, .{});
    defer got.deinit();
    try testing.expect(got.value == .array);
    var saw_fast = false;
    var saw_probe = false;
    for (got.value.array.items) |v| {
        const name = ext.jsonString(v.object, "name");
        try testing.expect(!std.mem.eql(u8, name, "kephal-test-probe-user"));
        if (std.mem.eql(u8, name, "kephal-test-probe-builtin")) saw_probe = true;
        if (std.mem.eql(u8, name, "fast")) {
            saw_fast = true;
            try testing.expectEqualStrings("speed:fast", ext.jsonString(v.object, "hostAction"));
            try testing.expectEqualStrings("codex", ext.jsonString(v.object, "source"));
            try testing.expectEqualStrings("command", ext.jsonString(v.object, "kind"));
        }
    }
    try testing.expect(saw_fast and saw_probe);

    const other = try d.dispatchRpc("runtime.commands", "", "{\"Runtime\":\" ZZ \"}", false);
    defer other.deinit(a);
    try testing.expect(std.mem.indexOf(u8, other.body, "{\"name\":\"new\",\"description\":\"Start a fresh session in the current project\",\"kind\":\"command\",\"scope\":\"host\",\"source\":\"zz\",\"hostAction\":\"new\"}") != null);
}
