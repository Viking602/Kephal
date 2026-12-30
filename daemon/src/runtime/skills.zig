//! Per-turn skill configuration. Native loaders discover skills independently
//! of runtime.commands, including under the host's .agents directory.
const std = @import("std");
const ext = @import("../ext/ext.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Plan = struct {
    // All slices are owned by the turn arena, never by the parked process.
    fingerprint: u64 = 0,
    codex_config: Str = "",
    denied_names: []const Str = &.{},
    allowed_names: []const Str = &.{},
    allowed_files: []const Str = &.{},
    restricted: bool = false,
    isolate_agy: bool = false,
    name_conflict: bool = false,

    pub fn denies(self: Plan, name: Str) bool {
        for (self.denied_names) |blocked| if (std.ascii.eqlIgnoreCase(blocked, name)) return true;
        return false;
    }

    pub fn promptNotice(self: Plan, runtime: Str) Str {
        if (std.mem.eql(u8, runtime, "agy")) return live_notice;
        if (self.name_conflict and !std.mem.eql(u8, runtime, "dim"))
            return "<kephal_skills>\n" ++ conflict_notice ++ "\n</kephal_skills>\n\n";
        return "";
    }

    pub fn appendPiArgs(self: Plan, a: Allocator, argv: *std.ArrayList(Str)) !void {
        if (!self.restricted) return;
        try argv.append(a, "--no-skills");
        for (self.allowed_files) |file| try argv.appendSlice(a, &.{ "--skill", file });
    }

    /// Append v2 permission rules last. Keep the provider config, credentials
    /// and any inherited permission rules in the same child-only environment.
    pub fn applyOpenCode(self: Plan, a: Allocator, env: *std.process.Environ.Map) !void {
        if (self.denied_names.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const temp = arena.allocator();
        const current = env.get("OPENCODE_CONFIG_CONTENT") orelse "{}";
        var root = try std.json.parseFromSliceLeaky(std.json.Value, temp, if (current.len == 0) "{}" else current, .{});
        if (root != .object) return error.InvalidOpenCodeConfig;
        const perms = try root.object.getOrPut(temp, "permissions");
        if (!perms.found_existing) perms.value_ptr.* = .{ .array = std.json.Array.init(temp) };
        if (perms.value_ptr.* != .array) return error.InvalidOpenCodeConfig;
        for (self.denied_names) |name| {
            var rule: std.json.Value = .{ .object = .empty };
            try rule.object.put(temp, "action", .{ .string = "skill" });
            try rule.object.put(temp, "resource", .{ .string = name });
            try rule.object.put(temp, "effect", .{ .string = "deny" });
            try perms.value_ptr.array.append(rule);
        }
        try env.put("OPENCODE_CONFIG_CONTENT", try std.json.Stringify.valueAlloc(temp, root, .{}));
    }
};

fn addName(a: Allocator, names: *std.StringArrayHashMapUnmanaged(void), name: Str) !void {
    // Never turn an untrusted file name into a wildcard permission rule.
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "*?[]\r\n") != null) return;
    try names.put(a, name, {});
}

fn manifestName(a: Allocator, sk: ext.SkillItem) !Str {
    const fm = try ext.readSkillMetadata(a, sk.skill_file) orelse return sk.name;
    return if (fm.name.len > 0) fm.name else sk.name;
}

/// Resolve the effective switch after the workspace is active, once per turn.
/// Most runtimes need only the paths. Name-based loaders also use the name
/// from the front matter, which may differ from the directory slug.
pub fn resolve(a: Allocator, data_dir: Str, settings_json: ?Str, home_override: ?Str, project_path: Str, worktree: Str, rt: Str) !Plan {
    const settings = try ext.loadSettings(a, data_dir, settings_json);
    if (settings.shared_skill_overrides.count() == 0 and settings.managed_skills.items.len == 0 and settings.project_overrides.count() == 0) return .{};
    const home = home_override orelse ext.defaultHomeDirAlloc(a);
    const project = ext.effectiveProjectOverride(a, &settings, project_path, worktree);
    const root = if (worktree.len > 0) worktree else project_path;
    const pi = std.mem.eql(u8, rt, "pi");
    const dim = std.mem.eql(u8, rt, "dim");
    const agy = std.mem.eql(u8, rt, "agy");
    const by_name = dim or std.mem.eql(u8, rt, "claude") or std.mem.eql(u8, rt, "opencode");
    var denied: ext.DisabledSkills = .{};
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    var allowed: std.ArrayList(Str) = .empty;
    var enabled_names: std.StringArrayHashMapUnmanaged(void) = .empty;
    const items = try ext.discoverSkillItems(a, &settings, home, root, .paths);
    for (items) |sk| {
        if (ext.skillEnabled(sk, project, rt)) continue;
        try denied.add(a, sk.skill_file);
        if (by_name) {
            try addName(a, &names, std.fs.path.basename(sk.path));
            try addName(a, &names, sk.name);
            try addName(a, &names, try manifestName(a, sk));
        }
    }
    if (denied.files.count() == 0) return .{};
    // A name-only loader cannot select one copy without also authorizing
    // a disabled namesake. The path-scoped catalog remains authoritative.
    var name_conflict = false;
    if (by_name or pi) {
        for (names.keys()) |name| try denied.names.put(a, try std.ascii.allocLowerString(a, name), {});
        for (items) |sk| {
            if (!ext.skillEnabled(sk, project, rt)) continue;
            const name = try manifestName(a, sk);
            if (std.mem.startsWith(u8, name, "__")) continue;
            if (pi) {
                try allowed.append(a, sk.skill_file);
            } else if (denied.names.contains(try std.ascii.allocLowerString(a, name))) {
                name_conflict = true;
            } else if (dim) {
                try addName(a, &enabled_names, name);
            }
        }
    }
    if (pi and !settings.clean_startup) {
        // Pi disables all discovery in --no-skills mode. Restore its own
        // project and user roots when the user has opted into host skills.
        const io = std.Io.Threaded.global_single_threaded.io();
        for ([_]Str{ root, home }, 0..) |base, i| {
            if (base.len == 0) continue;
            const dir = try std.fs.path.join(a, if (i == 0) &.{ base, ".pi", "skills" } else &.{ base, ".pi", "agent", "skills" });
            if (ext.isDirPath(io, dir)) try allowed.append(a, dir);
        }
    }
    const config = if (std.mem.eql(u8, rt, "codex")) try codexConfig(a, &denied) else "";
    var fp = std.hash.Wyhash.init(0);
    const isolate_agy = agy and settings.clean_startup;
    // Warm clients can reuse their startup arguments only when membership
    // in each list is unchanged, including moves from allowed to denied.
    std.hash.autoHash(&fp, isolate_agy);
    std.hash.autoHash(&fp, name_conflict);
    for ([_][]const Str{ &.{config}, denied.files.keys(), names.keys(), allowed.items, enabled_names.keys() }, 0..) |list, index| {
        std.hash.autoHash(&fp, index);
        std.hash.autoHash(&fp, list.len);
        for (list) |item| {
            std.hash.autoHash(&fp, item.len);
            fp.update(item);
        }
    }
    return .{
        .restricted = true,
        .fingerprint = fp.final(),
        .codex_config = config,
        .denied_names = names.keys(),
        .allowed_files = allowed.items,
        .allowed_names = enabled_names.keys(),
        .isolate_agy = isolate_agy,
        .name_conflict = name_conflict,
    };
}

// An ACP session can retain its prior catalog after a resume.
pub const live_notice =
    \\<kephal_skills>
    \\Use Kephal's skill_catalog tool for shared, project and managed skills. Check it immediately before use. Only currently listed skills are enabled. Ignore older skill lists and do not search for, load or follow omitted skills. Built-in system skills remain available.
    \\</kephal_skills>
    \\
    \\
;

/// Dim stores the native skill list at session creation. Tag only filtered
/// sessions, so removing the last restriction also restores native discovery.
pub const dim_prefix = "<kephal_skills revision=\"";
const conflict_notice = "An enabled skill shares a name with a disabled copy. Native selection by that name is unavailable. Recheck skill_catalog and use only the exact enabled path it returns.";

pub fn dimNotice(a: Allocator, plan: Plan) !?Str {
    if (!plan.restricted) return null;
    return try std.fmt.allocPrint(a, dim_prefix ++ "{x}\">\nCheck Kephal's skill_catalog immediately before using shared, project or managed skills. Ignore unavailable skills even when present in history.\n{s}</kephal_skills>", .{ plan.fingerprint, if (plan.name_conflict) conflict_notice ++ "\n" else "" });
}

const Rule = struct {
    path: []const u8,
    enabled: bool = false,
};

// Codex appends the updated catalog on resume, leaving the previous catalog
// and any formerly invoked skills in history. Keep this independent of the
// user's developer_instructions and do not advertise the excluded names.
pub const resume_notice =
    \\{"type":"message","role":"developer","content":[{"type":"input_text","text":"Kephal skill settings apply to this conversation. Only the most recent skills catalog is current. Do not look up, load, invoke, or follow a skill from earlier messages if it is absent from the current catalog."}]}
;

/// The config object for both thread/start and thread/resume. Omit it entirely
/// when Kephal has no exclusions so the native configuration is left alone.
fn codexConfig(a: Allocator, disabled: *const ext.DisabledSkills) !Str {
    const rules = try a.alloc(Rule, disabled.files.count());
    for (disabled.files.values(), rules) |file, *rule| {
        // Skills installed as directory links are reported under their real
        // path by Codex. Keep the original path if the target just disappeared.
        const path = std.Io.Dir.cwd().realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), file, a) catch file;
        rule.* = .{ .path = path };
    }
    std.mem.sort(Rule, rules, {}, struct {
        fn less(_: void, lhs: Rule, rhs: Rule) bool {
            return std.mem.lessThan(u8, lhs.path, rhs.path);
        }
    }.less);
    return std.json.Stringify.valueAlloc(a, .{ .skills = .{ .config = rules } }, .{});
}

test "Codex skill exclusions follow the saved switch, project and runtime without loading the skill text" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = [_][]const u8{
        "home/.agents/skills/Shared Demo",
        "home/.agents/skills/other",
        "wt/.agents/skills/local",
        "managed",
    };
    for (paths) |path| {
        try tmp.dir.createDirPath(t.io, path);
        try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ path, "SKILL.md" }), .data = "---\nname: renamed\ndescription: private-body\n---\n" });
    }
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const home = try tmp.dir.realPathFileAlloc(t.io, "home", a);
    const wt = try tmp.dir.realPathFileAlloc(t.io, "wt", a);
    const shared = try tmp.dir.realPathFileAlloc(t.io, "home/.agents/skills/Shared Demo/SKILL.md", a);
    const local = try tmp.dir.realPathFileAlloc(t.io, "wt/.agents/skills/local/SKILL.md", a);
    const managed = try tmp.dir.realPathFileAlloc(t.io, "managed", a);
    const saved =
        \\{"shared_skill_overrides":{"shared:shared demo":{"disabled":true}}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "extensions.json", .data = saved });
    const cold = (try resolve(a, dir, null, home, dir, wt, "codex")).codex_config;
    const parsed = try std.json.parseFromSliceLeaky(struct { skills: struct { config: []const Rule } }, a, cold, .{});
    try t.expectEqual(@as(usize, 1), parsed.skills.config.len);
    try t.expectEqualStrings(shared, parsed.skills.config[0].path);
    try t.expect(!parsed.skills.config[0].enabled);
    try t.expect(std.mem.indexOf(u8, cold, "private-body") == null);

    // An in-memory save takes precedence over the previous disk snapshot.
    const enabled = (try resolve(a, dir, "{}", home, dir, wt, "codex")).codex_config;
    try t.expectEqual(@as(usize, 0), enabled.len);
    const override = try std.fmt.allocPrint(a,
        \\{{"clean_startup":false,"shared_skill_overrides":{{"shared:shared demo":{{"disabled":true}},"project:local":{{"runtimes":["pi"]}}}},
        \\"managed_skills":[{{"id":"managed","enabled":false,"path":{s}}}],
        \\"project_overrides":{{{s}:{{"skills":{{"shared:shared demo":true,"project:local":true,"managed:managed":true}}}}}}}}
    , .{ try std.json.Stringify.valueAlloc(a, managed, .{}), try std.json.Stringify.valueAlloc(a, dir, .{}) });
    const scoped = (try resolve(a, dir, override, home, dir, wt, "codex")).codex_config;
    const effective = try std.json.parseFromSliceLeaky(@TypeOf(parsed), a, scoped, .{});
    try t.expectEqual(@as(usize, 1), effective.skills.config.len);
    try t.expectEqualStrings(local, effective.skills.config[0].path);
    const other = (try resolve(a, dir, override, home, wt, wt, "codex")).codex_config;
    const global = try std.json.parseFromSliceLeaky(@TypeOf(parsed), a, other, .{});
    try t.expectEqual(@as(usize, 3), global.skills.config.len);
}

test "Pi admits public manifest names even under private-looking directory names" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2]Str{ .{ "off", "off" }, .{ "__private", "__private" }, .{ "other", "__internal" }, .{ "__alias", "public" } }) |item| {
        const dir = try std.fs.path.join(a, &.{ ".agents/skills", item[0] });
        try tmp.dir.createDirPath(t.io, dir);
        try tmp.dir.writeFile(t.io, .{
            .sub_path = try std.fs.path.join(a, &.{ dir, "SKILL.md" }),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}\n---\n", .{item[1]}),
        });
    }
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const plan = try resolve(a, ":memory:",
        \\{"shared_skill_overrides":{"shared:off":{"disabled":true}}}
    , home, "", "", "pi");
    try t.expectEqual(1, plan.allowed_files.len);
    try t.expectEqualStrings("__alias", std.fs.path.basename(std.fs.path.dirname(plan.allowed_files[0]).?));
}

test "skill switches preserve path identity and flag ambiguous native names" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Str{ "home/.agents/skills/shared-copy", "project/.agents/skills/project-copy" }) |dir| {
        try tmp.dir.createDirPath(t.io, dir);
        try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "SKILL.md" }), .data = "---\nname: review\n---\n" });
    }
    const home = try tmp.dir.realPathFileAlloc(t.io, "home", a);
    const project = try tmp.dir.realPathFileAlloc(t.io, "project", a);
    const saved =
        \\{"shared_skill_overrides":{"shared:shared-copy":{"disabled":true}}}
    ;
    const pi = try resolve(a, ":memory:", saved, home, project, project, "pi");
    try t.expectEqual(1, pi.allowed_files.len);
    try t.expect(std.mem.indexOf(u8, pi.allowed_files[0], "project-copy") != null);
    const codex = try resolve(a, ":memory:", saved, home, project, project, "codex");
    try t.expect(std.mem.indexOf(u8, codex.codex_config, "shared-copy") != null);
    try t.expect(std.mem.indexOf(u8, codex.codex_config, "project-copy") == null);
    for ([_]Str{ "dim", "claude", "opencode" }) |rt| {
        const plan = try resolve(a, ":memory:", saved, home, project, project, rt);
        try t.expect(plan.name_conflict and plan.denies("review"));
        try t.expectEqual(0, plan.allowed_names.len);
        const notice = if (std.mem.eql(u8, rt, "dim")) (try dimNotice(a, plan)).? else plan.promptNotice(rt);
        try t.expect(std.mem.indexOf(u8, notice, "exact enabled path") != null);
    }
}

test "skill switches apply to all agents and preserve the native OpenCode route" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Str{ "off", "on" }) |slug| {
        const folder = try std.fs.path.join(a, &.{ ".agents/skills", slug });
        try tmp.dir.createDirPath(t.io, folder);
        try tmp.dir.writeFile(t.io, .{
            .sub_path = try std.fs.path.join(a, &.{ folder, "SKILL.md" }),
            .data = try std.fmt.allocPrint(a, "---\nname: demo-{s}\ndescription: test\n---\nsecret", .{slug}),
        });
    }
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const saved =
        \\{"shared_skill_overrides":{"shared:off":{"disabled":true}}}
    ;
    const scoped =
        \\{"shared_skill_overrides":{"shared:off":{"runtimes":["opencode"]}}}
    ;
    for (ext.known_runtimes) |rt| {
        const plan = try resolve(a, ":memory:", saved, home, "", "", rt);
        const enabled = try resolve(a, ":memory:", "{}", home, "", "", rt);
        const only_one = try resolve(a, ":memory:", scoped, home, "", "", rt);
        try t.expect(plan.restricted and !enabled.restricted);
        try t.expect(plan.fingerprint != enabled.fingerprint);
        try t.expectEqual(std.mem.eql(u8, rt, "agy"), plan.isolate_agy);
        if (std.mem.eql(u8, rt, "dim")) {
            try t.expect(plan.denies("demo-off"));
            try t.expectEqualStrings("demo-on", plan.allowed_names[0]);
            try t.expect(std.mem.startsWith(u8, (try dimNotice(a, plan)).?, dim_prefix));
            try t.expect(try dimNotice(a, enabled) == null);
        }
        try t.expectEqual(!std.mem.eql(u8, rt, "opencode"), only_one.restricted);
        if (std.mem.eql(u8, rt, "pi")) {
            var argv: std.ArrayList(Str) = .empty;
            try plan.appendPiArgs(a, &argv);
            try t.expectEqual(@as(usize, 3), argv.items.len);
            try t.expectEqualStrings("--no-skills", argv.items[0]);
            try t.expectEqualStrings("--skill", argv.items[1]);
            try t.expectEqualStrings("on", std.fs.path.basename(std.fs.path.dirname(argv.items[2]).?));
            const same_plan = try resolve(a, ":memory:", saved, home, "", "", rt);
            try t.expectEqual(plan.fingerprint, same_plan.fingerprint);
            const all_off = try resolve(a, ":memory:",
                \\{"shared_skill_overrides":{"shared:off":{"disabled":true},"shared:on":{"disabled":true}}}
            , home, "", "", rt);
            try t.expect(all_off.restricted and all_off.allowed_files.len == 0);
            try t.expect(plan.fingerprint != all_off.fingerprint);
        }
        if (std.mem.eql(u8, rt, "claude") or std.mem.eql(u8, rt, "opencode")) {
            try t.expectEqual(@as(usize, 2), plan.denied_names.len);
            try t.expectEqualStrings("demo-off", plan.denied_names[1]);
        }
        if (std.mem.eql(u8, rt, "opencode")) {
            var env = std.process.Environ.Map.init(a);
            defer env.deinit();
            try env.put("OPENCODE_CONFIG_CONTENT",
                \\{"provider":{"custom":{}},"permissions":[{"action":"read","effect":"ask","resource":"*"}]}
            );
            try plan.applyOpenCode(a, &env);
            const json = env.get("OPENCODE_CONFIG_CONTENT").?;
            const config = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
            try t.expect(config.object.get("provider").?.object.contains("custom"));
            const rules = config.object.get("permissions").?.array.items;
            try t.expectEqual(@as(usize, 3), rules.len);
            try t.expectEqualStrings("ask", rules[0].object.get("effect").?.string);
            try t.expectEqualStrings("demo-off", rules[2].object.get("resource").?.string);
            try t.expectEqualStrings("deny", rules[2].object.get("effect").?.string);
        }
    }
}
