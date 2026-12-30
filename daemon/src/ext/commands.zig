//! Slash-command and skill catalog of one runtime (Go runtime.commands).
//! This file ports domain.MergeAgentCommands, agent.BuiltinCommandsForRuntime,
//! agent.DiscoverRuntimeCommands, extensions.DiscoverSystemSkills and
//! extensions.DiscoverManagedCommands.
//! All functions allocate from `a` and free nothing. Pass an arena.
const std = @import("std");
const shared = @import("shared");
const ext = @import("ext.zig");
const Allocator = std.mem.Allocator;

pub const kind_command = "command";
pub const kind_skill = "skill";

/// The ASCII characters that Go strings.TrimSpace removes.
const whitespace = " \t\r\n\x0b\x0c";
/// Go reads skill and command files without a limit. This limit only stops huge files.
const max_file_bytes: usize = 16 << 20;

/// One slash command or skill (Go domain.AgentCommand).
pub const AgentCommand = struct {
    name: []const u8 = "",
    display_name: []const u8 = "",
    description: []const u8 = "",
    argument_hint: []const u8 = "",
    /// kind_command or kind_skill. Probed items can carry other text.
    kind: []const u8 = "",
    /// "builtin", "user", "project", "plugin", "system" or "host".
    scope: []const u8 = "",
    /// Full path of the SKILL.md or prompt .md file.
    path: []const u8 = "",
    /// Runtime ID, for example "codex".
    source: []const u8 = "",
    /// Local UI action of a host command, for example "new" or "speed:fast".
    host_action: []const u8 = "",
};

/// Input of `discoverManaged`.
pub const Request = struct {
    runtime: []const u8 = "",
    worktree: []const u8 = "",
    project_path: []const u8 = "",
    /// Home directory of the user. Empty skips the scans under home.
    home: []const u8 = "",
    /// Commands from the cached probe of the runtime.
    probed: []const AgentCommand = &.{},
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn lowerTrim(a: Allocator, s: []const u8) ![]u8 {
    return std.ascii.allocLowerString(a, std.mem.trim(u8, s, whitespace));
}

// -- Merge (Go domain.MergeAgentCommands) ------------------------------------

/// Merges `lists` into one catalog. The first item of a name wins.
/// A later item with the same name (case ignored) fills the empty fields of the first item.
/// The result is sorted by `sortRank`, then by name with case ignored. The sort is stable.
pub fn merge(a: Allocator, lists: []const []const AgentCommand) ![]AgentCommand {
    return mergeFiltered(a, lists, &.{});
}

fn mergeFiltered(a: Allocator, lists: []const []const AgentCommand, disabled: *const ext.DisabledSkills) ![]AgentCommand {
    var out: std.ArrayList(AgentCommand) = .empty;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    for (lists) |list| {
        for (list) |item| {
            // Filter before deduplication so a disabled copy cannot shadow an
            // enabled skill with the same name or return via a cached probe.
            if (disabled.contains(a, item.path)) continue;
            var it = item;
            it.name = std.mem.trim(u8, std.mem.trimStart(u8, item.name, "/$"), whitespace);
            if (it.name.len == 0 or std.mem.startsWith(u8, it.name, "__")) continue;
            if (it.kind.len == 0) it.kind = kind_command;
            const key = try std.ascii.allocLowerString(a, it.name);
            if (it.path.len == 0 and eql(it.kind, kind_skill) and disabled.names.contains(key)) continue;
            if (seen.get(key)) |idx| {
                enrich(&out.items[idx], it);
                continue;
            }
            try seen.put(a, key, out.items.len);
            try out.append(a, it);
        }
    }
    std.mem.sort(AgentCommand, out.items, {}, lessThan);
    return out.items;
}

/// Copies the fields that `cur` lacks from `item`. A skill with a path turns a command into a skill.
fn enrich(cur: *AgentCommand, item: AgentCommand) void {
    if (cur.path.len == 0) cur.path = item.path;
    if (cur.description.len == 0) cur.description = item.description;
    if (cur.display_name.len == 0) cur.display_name = item.display_name;
    if (cur.argument_hint.len == 0) cur.argument_hint = item.argument_hint;
    if (eql(cur.kind, kind_command) and eql(item.kind, kind_skill) and item.path.len > 0) cur.kind = kind_skill;
    if (cur.host_action.len == 0) cur.host_action = item.host_action;
}

fn lessThan(_: void, x: AgentCommand, y: AgentCommand) bool {
    const rx = sortRank(x);
    const ry = sortRank(y);
    if (rx != ry) return rx < ry;
    return std.ascii.orderIgnoreCase(x.name, y.name) == .lt;
}

/// Returns the sort group of `c` (Go commandSortRank). Skills come before commands.
pub fn sortRank(c: AgentCommand) u8 {
    const s = c.scope;
    if (eql(c.kind, kind_skill)) {
        if (eql(s, "project")) return 0;
        if (eql(s, "user")) return 1;
        if (eql(s, "system") or eql(s, "builtin")) return 3;
        return 2;
    }
    if (eql(s, "project")) return 10;
    if (eql(s, "builtin")) return 11;
    if (eql(s, "plugin")) return 13;
    if (eql(s, "host")) return 14;
    return 12;
}

/// Returns the items of `cmds` whose scope is one of `scopes`.
fn filterScopes(a: Allocator, cmds: []const AgentCommand, scopes: []const []const u8) ![]const AgentCommand {
    var out: std.ArrayList(AgentCommand) = .empty;
    for (cmds) |c| {
        for (scopes) |s| if (eql(c.scope, s)) {
            try out.append(a, c);
            break;
        };
    }
    return out.items;
}

// -- Built-in commands (Go agent.BuiltinCommandsForRuntime) ------------------

/// The host commands of Kephal. Every runtime gets them. `builtinCommands` sets the source.
const host_common = [_]AgentCommand{
    .{ .name = "new", .description = "Start a fresh session in the current project", .kind = kind_command, .scope = "host", .host_action = "new" },
    .{ .name = "model", .description = "Switch model, thinking level, or agent", .kind = kind_command, .scope = "host", .host_action = "model" },
    .{ .name = "effort", .description = "Set thinking effort level", .argument_hint = "<low|medium|high|xhigh|max|ultra>", .kind = kind_command, .scope = "host", .host_action = "effort" },
    .{ .name = "diff", .description = "Open workspace file changes and diff review", .kind = kind_command, .scope = "host", .host_action = "diff" },
    .{ .name = "settings", .description = "Open Kephal settings", .kind = kind_command, .scope = "host", .host_action = "settings" },
};

const codex_builtins = [_]AgentCommand{
    .{ .name = "compact", .description = "Compact conversation context via Codex thread/compact/start", .kind = kind_command, .scope = "builtin", .source = "codex" },
    .{ .name = "review", .description = "Review current workspace changes and highlight bugs or regressions", .argument_hint = "[focus]", .kind = kind_command, .scope = "builtin", .source = "codex" },
    .{ .name = "plan", .description = "Draft a step-by-step implementation plan before editing files", .argument_hint = "<task>", .kind = kind_command, .scope = "builtin", .source = "codex" },
    .{ .name = "fast", .description = "Switch Codex speed tier to Fast", .kind = kind_command, .scope = "host", .source = "codex", .host_action = "speed:fast" },
    .{ .name = "ultrafast", .description = "Switch Codex speed tier to Ultrafast", .kind = kind_command, .scope = "host", .source = "codex", .host_action = "speed:ultrafast" },
    .{ .name = "standard", .description = "Switch Codex speed tier back to Standard", .kind = kind_command, .scope = "host", .source = "codex", .host_action = "speed:standard" },
};

const claude_builtins = [_]AgentCommand{
    .{ .name = "compact", .description = "Compact conversation history to free context window", .argument_hint = "[instructions]", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "clear", .description = "Start a fresh session in the current project", .kind = kind_command, .scope = "host", .source = "claude", .host_action = "new" },
    .{ .name = "init", .description = "Initialize a CLAUDE.md file with codebase documentation", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "review", .description = "Review current code changes for defects and style", .argument_hint = "[focus]", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "security-review", .description = "Run a security review of pending changes on the current branch", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "plan", .description = "Create a structured implementation plan before making edits", .argument_hint = "<task>", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "usage", .description = "Show session cost and plan usage summary", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "recap", .description = "Generate a concise recap of the current session", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "goal", .description = "Set a goal and work thoroughly until achieved", .argument_hint = "<goal>", .kind = kind_command, .scope = "builtin", .source = "claude" },
    .{ .name = "reload-skills", .description = "Reload skills added or changed on disk", .kind = kind_command, .scope = "builtin", .source = "claude" },
};

const agy_builtins = [_]AgentCommand{
    .{ .name = "goal", .description = "Run an autonomous goal loop until the objective is fully achieved", .argument_hint = "<goal>", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "compact", .description = "Compact and summarize conversation context", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "plan", .description = "Build a detailed step-by-step plan before execution", .argument_hint = "<task>", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "boost", .description = "Deep thinking, strategic planning, and rigorous verification mode", .argument_hint = "<task>", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "grill-me", .description = "Interactive interview to resolve design decisions before coding", .argument_hint = "[topic]", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "teamwork", .description = "Coordinate a team of autonomous agents in parallel", .argument_hint = "<task>", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "browser", .description = "Browse, inspect, and interact with web applications", .argument_hint = "<url or task>", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "schedule", .description = "Run an instruction on a recurring schedule or timer", .argument_hint = "<schedule>", .kind = kind_command, .scope = "builtin", .source = "agy" },
    .{ .name = "learn", .description = "Capture and persist learned workflows or setup knowledge", .argument_hint = "[topic]", .kind = kind_command, .scope = "builtin", .source = "agy" },
};

const pi_builtins = [_]AgentCommand{
    .{ .name = "compact", .description = "Compact conversation history via Pi RPC compaction", .argument_hint = "[instructions]", .kind = kind_command, .scope = "builtin", .source = "pi" },
    .{ .name = "fast", .description = "Switch ChatGPT/Codex speed tier to Fast", .kind = kind_command, .scope = "host", .source = "pi", .host_action = "speed:fast" },
    .{ .name = "ultrafast", .description = "Switch ChatGPT/Codex speed tier to Ultrafast", .kind = kind_command, .scope = "host", .source = "pi", .host_action = "speed:ultrafast" },
    .{ .name = "standard", .description = "Switch ChatGPT/Codex speed tier back to Standard", .kind = kind_command, .scope = "host", .source = "pi", .host_action = "speed:standard" },
};

const dim_builtins = [_]AgentCommand{
    .{ .name = "compact", .description = "Compact conversation history on the active branch", .kind = kind_command, .scope = "builtin", .source = "dim" },
    .{ .name = "usage", .description = "Show provider account subscription and quota usage", .kind = kind_command, .scope = "builtin", .source = "dim" },
    .{ .name = "goal", .description = "Inspect or set an autonomous branch goal", .argument_hint = "[set|edit|pause|resume|clear] [objective]", .kind = kind_command, .scope = "builtin", .source = "dim" },
    .{ .name = "loop", .description = "Start or manage scheduled agent loops", .argument_hint = "[interval] <prompt> | stop [id]", .kind = kind_command, .scope = "builtin", .source = "dim" },
    .{ .name = "fast", .description = "Switch speed tier to Fast", .kind = kind_command, .scope = "host", .source = "dim", .host_action = "speed:fast" },
    .{ .name = "ultrafast", .description = "Switch speed tier to Ultrafast", .kind = kind_command, .scope = "host", .source = "dim", .host_action = "speed:ultrafast" },
    .{ .name = "standard", .description = "Switch speed tier back to Standard", .kind = kind_command, .scope = "host", .source = "dim", .host_action = "speed:standard" },
};

const BuiltinTable = struct { runtime: []const u8, cmds: []const AgentCommand };

const builtin_tables = [_]BuiltinTable{
    .{ .runtime = "codex", .cmds = &codex_builtins },
    .{ .runtime = "claude", .cmds = &claude_builtins },
    .{ .runtime = "agy", .cmds = &agy_builtins },
    .{ .runtime = "pi", .cmds = &pi_builtins },
    .{ .runtime = "dim", .cmds = &dim_builtins },
};

/// Returns the built-in CLI commands of `runtime_id`, then the host commands.
/// An unknown runtime gets only the host commands. Their source is the runtime ID.
pub fn builtinCommands(a: Allocator, runtime_id: []const u8) ![]const AgentCommand {
    const rt = try lowerTrim(a, runtime_id);
    var out: std.ArrayList(AgentCommand) = .empty;
    for (builtin_tables) |t| {
        if (eql(t.runtime, rt)) try out.appendSlice(a, t.cmds);
    }
    for (host_common) |c| {
        var h = c;
        h.source = rt;
        if (eql(rt, "codex") and eql(c.name, "effort")) h.argument_hint = "<low|medium|high|xhigh|max|ultra|persistent>";
        try out.append(a, h);
    }
    return out.items;
}

// -- Disk scans (Go agent.ScanSkillsDir, agent.ScanMarkdownCommandsDir) ------

const DirEntry = struct { name: []const u8, is_dir: bool };

/// Lists `dir_path` sorted by name, like Go os.ReadDir.
/// A symlink is not a directory here, as in Go. A missing directory gives an empty list.
fn readDirSorted(a: Allocator, dir_path: []const u8) ![]const DirEntry {
    var dir = std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io());
    var out: std.ArrayList(DirEntry) = .empty;
    var it = dir.iterate();
    while (it.next(io()) catch null) |e| {
        try out.append(a, .{ .name = try a.dupe(u8, e.name), .is_dir = e.kind == .directory });
    }
    std.mem.sort(DirEntry, out.items, {}, entryLess);
    return out.items;
}

fn entryLess(_: void, x: DirEntry, y: DirEntry) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

fn joinUnder(a: Allocator, base: []const u8, sub: []const []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(a, base);
    try parts.appendSlice(a, sub);
    return std.fs.path.join(a, parts.items);
}

/// Reads `<dir>/<name>/SKILL.md` for each subdirectory of `dir` as a skill.
/// The subdirectories of `.system` give skills of scope "system". Other dot directories are skipped.
pub fn scanSkillsDir(a: Allocator, dir: []const u8, source: []const u8, scope: []const u8) ![]const AgentCommand {
    var out: std.ArrayList(AgentCommand) = .empty;
    if (std.mem.trim(u8, dir, whitespace).len == 0) return out.items;
    for (try readDirSorted(a, dir)) |e| {
        if (!e.is_dir) continue;
        const sub = try std.fs.path.join(a, &.{ dir, e.name });
        if (eql(e.name, ".system")) {
            for (try readDirSorted(a, sub)) |se| {
                if (se.is_dir) try readSkill(a, &out, try std.fs.path.join(a, &.{ sub, se.name }), se.name, source, "system");
            }
        } else if (!std.mem.startsWith(u8, e.name, ".")) {
            try readSkill(a, &out, sub, e.name, source, scope);
        }
    }
    return out.items;
}

/// Adds the skill in `skill_dir` to `out`. The frontmatter name wins over `fallback_name`.
fn readSkill(a: Allocator, out: *std.ArrayList(AgentCommand), skill_dir: []const u8, fallback_name: []const u8, source: []const u8, scope: []const u8) !void {
    const skill_md = try std.fs.path.join(a, &.{ skill_dir, "SKILL.md" });
    const fm = try ext.readSkillMetadata(a, skill_md) orelse return;
    var name = std.mem.trim(u8, fm.name, whitespace);
    if (name.len == 0) name = fallback_name;
    if (name.len == 0 or std.mem.startsWith(u8, name, "__")) return;
    if (isAgySwarmHelper(source, scope, name)) return;
    try out.append(a, .{
        .name = name,
        .description = fm.description,
        .argument_hint = fm.argument_hint,
        .kind = kind_skill,
        .scope = scope,
        .path = skill_md,
        .source = source,
    });
}

/// AGY marks its internal swarm helper skills as not for users.
fn isAgySwarmHelper(source: []const u8, scope: []const u8, name: []const u8) bool {
    if (!eql(source, "agy") or !eql(scope, "builtin")) return false;
    return eql(name, "swarm_monitor") or eql(name, "swarm_narrator") or eql(name, "swarm_pane");
}

/// Reads each `*.md` file under `dir` as a slash command.
/// A file in a subdirectory gets a colon name: `sc/analyze.md` gives `sc:analyze`.
/// Dot subdirectories are skipped.
pub fn scanMarkdownCommandsDir(a: Allocator, dir: []const u8, source: []const u8, scope: []const u8) ![]const AgentCommand {
    var out: std.ArrayList(AgentCommand) = .empty;
    if (std.mem.trim(u8, dir, whitespace).len == 0 or !ext.isDirPath(io(), dir)) return out.items;
    try walkMarkdown(a, &out, dir, "", .{ .source = source, .scope = scope });
    return out.items;
}

const Tag = struct { source: []const u8, scope: []const u8 };

/// Walks `dir` depth first in name order, like Go filepath.WalkDir.
/// `prefix` is the colon name of `dir` below the scan root.
fn walkMarkdown(a: Allocator, out: *std.ArrayList(AgentCommand), dir: []const u8, prefix: []const u8, tag: Tag) !void {
    for (try readDirSorted(a, dir)) |e| {
        const path = try std.fs.path.join(a, &.{ dir, e.name });
        if (!e.is_dir) {
            try readMarkdownCommand(a, out, path, prefix, e.name, tag);
        } else if (!std.mem.startsWith(u8, e.name, ".")) {
            const sub_prefix = if (prefix.len == 0) e.name else try std.fmt.allocPrint(a, "{s}:{s}", .{ prefix, e.name });
            try walkMarkdown(a, out, path, sub_prefix, tag);
        }
    }
}

/// Adds the command in `path` to `out` when `name` ends in ".md" (case ignored).
/// Without a frontmatter description, the first body line gives the description.
fn readMarkdownCommand(a: Allocator, out: *std.ArrayList(AgentCommand), path: []const u8, prefix: []const u8, name: []const u8, tag: Tag) !void {
    const ext_name = goExt(name);
    if (!std.ascii.eqlIgnoreCase(ext_name, ".md")) return;
    const stem = name[0 .. name.len - ext_name.len];
    const slug = if (prefix.len == 0) stem else try std.fmt.allocPrint(a, "{s}:{s}", .{ prefix, stem });
    if (slug.len == 0 or std.mem.startsWith(u8, slug, "__")) return;
    const raw = ext.readFileOpt(a, path, max_file_bytes) orelse return;
    const fm = try ext.parseFrontmatter(a, raw);
    const desc = if (fm.description.len > 0) fm.description else try firstBodyLine(a, fm.body);
    try out.append(a, .{
        .name = slug,
        .description = desc,
        .argument_hint = fm.argument_hint,
        .kind = kind_command,
        .scope = tag.scope,
        .path = path,
        .source = tag.source,
    });
}

/// Returns the extension of `name` from its last dot, like Go filepath.Ext.
fn goExt(name: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    return name[i..];
}

/// Returns the first non-empty body line without leading markdown marks, cut to 120 bytes.
fn firstBodyLine(a: Allocator, body: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |ln| {
        const t = std.mem.trim(u8, std.mem.trimStart(u8, ln, "#>-* "), whitespace);
        if (t.len > 0) return safeText(a, t, 120);
    }
    return "";
}

/// Drops invalid UTF-8 and cuts `s` to `max` bytes plus an ellipsis (Go agent.SafeText).
fn safeText(a: Allocator, s: []const u8, max: usize) ![]const u8 {
    const valid = try dropInvalidUtf8(a, s);
    if (valid.len <= max) return valid;
    return std.mem.concat(a, u8, &.{ try dropInvalidUtf8(a, valid[0..max]), "\u{2026}" });
}

/// Removes the bytes of invalid UTF-8 sequences (Go strings.ToValidUTF8 with "").
fn dropInvalidUtf8(a: Allocator, s: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n: usize = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (n > 1 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(a, s[i .. i + n]);
            i += n;
        } else {
            if (n == 1 and s[i] < 0x80) try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

// -- Runtime catalog (Go agent.DiscoverRuntimeCommands) ----------------------

const ScanKind = enum { skills, markdown };
const Scan = struct { kind: ScanKind, sub: []const []const u8, scope: []const u8 };

/// The directories that one runtime reads. `project` is under the worktree, `user` is under home.
const RuntimeScans = struct {
    runtime: []const u8,
    /// Claude adds the probed list after the user scans, so a user skill gets its SKILL.md path.
    probed_after_user: bool,
    project: []const Scan,
    user: []const Scan,
};

const runtime_scans = [_]RuntimeScans{
    .{ .runtime = "codex", .probed_after_user = false, .project = &.{
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "project" },
        .{ .kind = .skills, .sub = &.{ ".codex", "skills" }, .scope = "project" },
        .{ .kind = .markdown, .sub = &.{ ".codex", "prompts" }, .scope = "project" },
    }, .user = &.{
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".codex", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".cua-driver", "skills" }, .scope = "user" },
        .{ .kind = .markdown, .sub = &.{ ".codex", "prompts" }, .scope = "user" },
    } },
    .{ .runtime = "claude", .probed_after_user = true, .project = &.{
        .{ .kind = .skills, .sub = &.{ ".claude", "skills" }, .scope = "project" },
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "project" },
        .{ .kind = .markdown, .sub = &.{ ".claude", "commands" }, .scope = "project" },
    }, .user = &.{
        .{ .kind = .skills, .sub = &.{ ".claude", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "user" },
        .{ .kind = .markdown, .sub = &.{ ".claude", "commands" }, .scope = "user" },
    } },
    .{ .runtime = "agy", .probed_after_user = false, .project = &.{
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "project" },
        .{ .kind = .skills, .sub = &.{ ".agent", "skills" }, .scope = "project" },
        .{ .kind = .markdown, .sub = &.{ ".agents", "workflows" }, .scope = "project" },
        .{ .kind = .markdown, .sub = &.{ ".agent", "workflows" }, .scope = "project" },
    }, .user = &.{
        .{ .kind = .skills, .sub = &.{ ".gemini", "config", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".gemini", "antigravity-cli", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".gemini", "antigravity", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "user" },
        .{ .kind = .markdown, .sub = &.{ ".gemini", "config", "workflows" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".gemini", "antigravity-cli", "builtin", "skills" }, .scope = "builtin" },
    } },
    .{ .runtime = "pi", .probed_after_user = false, .project = &.{
        .{ .kind = .skills, .sub = &.{ ".pi", "skills" }, .scope = "project" },
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "project" },
        .{ .kind = .markdown, .sub = &.{ ".pi", "prompts" }, .scope = "project" },
    }, .user = &.{
        .{ .kind = .skills, .sub = &.{ ".pi", "agent", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "user" },
        .{ .kind = .markdown, .sub = &.{ ".pi", "agent", "prompts" }, .scope = "user" },
    } },
    .{ .runtime = "opencode", .probed_after_user = false, .project = &.{
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "project" },
        .{ .kind = .skills, .sub = &.{ ".opencode", "skills" }, .scope = "project" },
        .{ .kind = .markdown, .sub = &.{ ".opencode", "commands" }, .scope = "project" },
    }, .user = &.{
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".config", "opencode", "skills" }, .scope = "user" },
        .{ .kind = .markdown, .sub = &.{ ".config", "opencode", "commands" }, .scope = "user" },
    } },
    .{ .runtime = "dim", .probed_after_user = false, .project = &.{
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "project" },
        .{ .kind = .skills, .sub = &.{ ".dimcode", "skills" }, .scope = "project" },
    }, .user = &.{
        .{ .kind = .skills, .sub = &.{ ".agents", "skills" }, .scope = "user" },
        .{ .kind = .skills, .sub = &.{ ".dimcode", "skills" }, .scope = "user" },
    } },
};

fn findScans(rt: []const u8) ?*const RuntimeScans {
    for (&runtime_scans) |*s| if (eql(s.runtime, rt)) return s;
    return null;
}

/// Builds the full catalog of `runtime_id` without clean startup.
/// It reads the project directories under `worktree` and the user directories under `home`,
/// adds `probed` and the built-in commands, and merges all lists.
/// An unknown runtime gives an empty catalog.
pub fn discoverRuntimeCommands(a: Allocator, runtime_id: []const u8, worktree: []const u8, home: []const u8, probed: []const AgentCommand) ![]const AgentCommand {
    return discoverUnisolated(a, try lowerTrim(a, runtime_id), worktree, home, probed, &.{});
}

fn discoverUnisolated(a: Allocator, rt: []const u8, worktree: []const u8, home: []const u8, probed: []const AgentCommand, disabled: *const ext.DisabledSkills) ![]const AgentCommand {
    const spec = findScans(rt) orelse return &.{};
    const wt = std.mem.trim(u8, worktree, whitespace);
    var lists: std.ArrayList([]const AgentCommand) = .empty;
    if (wt.len > 0) try appendScans(a, &lists, wt, spec.project, rt);
    if (!spec.probed_after_user and probed.len > 0) try lists.append(a, probed);
    if (home.len > 0) try appendScans(a, &lists, home, spec.user, rt);
    if (spec.probed_after_user and probed.len > 0) try lists.append(a, probed);
    try lists.append(a, try builtinCommands(a, rt));
    return mergeFiltered(a, lists.items, disabled);
}

fn appendScans(a: Allocator, lists: *std.ArrayList([]const AgentCommand), base: []const u8, scans: []const Scan, source: []const u8) !void {
    for (scans) |s| {
        const dir = try joinUnder(a, base, s.sub);
        try lists.append(a, switch (s.kind) {
            .skills => try scanSkillsDir(a, dir, source, s.scope),
            .markdown => try scanMarkdownCommandsDir(a, dir, source, s.scope),
        });
    }
}

// -- System skills (Go extensions.DiscoverSystemSkills) -----------------------

/// Returns the system skills and commands of `rt` that clean startup keeps.
/// Codex adds its `~/.codex/skills/.system` skills. AGY adds its built-in CLI skills.
pub fn systemCommands(a: Allocator, rt: []const u8, home: []const u8) ![]const AgentCommand {
    if (eql(rt, "codex")) return systemScan(a, rt, home, &.{ ".codex", "skills", ".system" }, "system");
    if (eql(rt, "agy")) return systemScan(a, rt, home, &.{ ".gemini", "antigravity-cli", "builtin", "skills" }, "builtin");
    if (eql(rt, "claude") or eql(rt, "pi") or eql(rt, "dim")) return builtinSystem(a, rt);
    return &.{};
}

fn builtinSystem(a: Allocator, rt: []const u8) ![]const AgentCommand {
    return filterScopes(a, try builtinCommands(a, rt), &.{ "builtin", "system" });
}

fn systemScan(a: Allocator, rt: []const u8, home: []const u8, sub: []const []const u8, scope: []const u8) ![]const AgentCommand {
    var lists: std.ArrayList([]const AgentCommand) = .empty;
    if (home.len > 0) try lists.append(a, try scanSkillsDir(a, try joinUnder(a, home, sub), rt, scope));
    try lists.append(a, try builtinSystem(a, rt));
    return merge(a, lists.items);
}

// -- Managed catalog (Go extensions.DiscoverManagedCommands) ------------------

/// Returns the composer catalog of one runtime.
/// With clean startup off, keep native commands but still honor explicit skill exclusions.
/// With clean startup on, it merges the enabled managed skills, the probed commands of scope
/// builtin, system or host, the system skills, and the built-in commands.
/// Go also adds the slash commands of moejs script plugins first.
/// The Zig plugin model has no script commands, so that list is not added.
pub fn discoverManaged(a: Allocator, settings: *const ext.ExtensionSettings, req: Request) ![]const AgentCommand {
    const rt = try lowerTrim(a, req.runtime);
    var disabled: ext.DisabledSkills = .{};
    const selected = try skillCommands(a, rt, try enabledSkills(a, settings, rt, req, &disabled));
    if (!settings.clean_startup) {
        const native = try discoverUnisolated(a, rt, firstNonEmpty(req.worktree, req.project_path), req.home, req.probed, &disabled);
        return merge(a, &.{ native, selected });
    }
    const lists = [_][]const AgentCommand{
        selected,
        try filterScopes(a, req.probed, &.{ "builtin", "system", "host" }),
        try systemCommands(a, rt, req.home),
        try builtinCommands(a, rt),
    };
    return mergeFiltered(a, &lists, &disabled);
}

fn firstNonEmpty(x: []const u8, y: []const u8) []const u8 {
    const tx = std.mem.trim(u8, x, whitespace);
    return if (tx.len > 0) tx else std.mem.trim(u8, y, whitespace);
}

/// Returns the skills that the plan enables for `rt` (the skill part of Go buildResolvedPlan).
/// Standalone skills come first. A skill of an enabled plugin follows when its name is new.
fn enabledSkills(a: Allocator, settings: *const ext.ExtensionSettings, rt: []const u8, req: Request, disabled: *ext.DisabledSkills) ![]const ext.SkillItem {
    const work_root = firstNonEmpty(req.worktree, req.project_path);
    const proj_ov = ext.effectiveProjectOverride(a, settings, req.project_path, req.worktree);
    const plugin_ov: ?std.StringArrayHashMapUnmanaged(bool) = if (proj_ov) |po| po.plugins else null;
    var out: std.ArrayList(ext.SkillItem) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (try ext.discoverVisibleSkills(a, settings, req.home, work_root)) |sk| {
        if (!ext.skillEnabled(sk, proj_ov, rt)) {
            try disabled.add(a, sk.skill_file);
            try disabled.names.put(a, try std.ascii.allocLowerString(a, sk.name), {});
            continue;
        }
        try out.append(a, sk);
        try seen.put(a, try std.ascii.allocLowerString(a, sk.name), {});
    }
    if (!settings.clean_startup) return out.items;
    for (try visiblePlugins(a, settings, req.home, work_root)) |up| {
        if (!ext.applyBoolOverride(up.item.enabled, plugin_ov, up.item.key) or !ext.runtimeFilterAllows(up.item.runtimes, rt)) continue;
        for (up.skills) |sk| {
            const low = try std.ascii.allocLowerString(a, sk.name);
            if (seen.contains(low)) continue;
            try seen.put(a, low, {});
            try out.append(a, sk);
        }
    }
    return out.items;
}

/// Returns the visible plugins plus the host plugins that Kephal follows live.
/// The visible hooks and MCP servers decide which host items another source already loads.
fn visiblePlugins(a: Allocator, settings: *const ext.ExtensionSettings, home: []const u8, work_root: []const u8) ![]const ext.UnpackedPlugin {
    const hooks = try ext.discoverVisibleHooks(a, settings, home, work_root);
    const mcps = try ext.discoverVisibleMcps(a, settings, home, work_root);
    const plugins = try ext.discoverVisiblePlugins(a, settings, home, work_root);
    const live = try ext.resolveHostLive(a, settings, home, hooks, mcps, plugins);
    return std.mem.concat(a, ext.UnpackedPlugin, &.{ plugins, live.plugins.items });
}

/// Turns enabled skills into skill commands (Go toAgentSkillCommands).
fn skillCommands(a: Allocator, rt: []const u8, skills: []const ext.SkillItem) ![]const AgentCommand {
    const out = try a.alloc(AgentCommand, skills.len);
    for (skills, out) |sk, *c| c.* = .{
        .name = sk.name,
        .description = sk.description,
        .kind = kind_skill,
        .scope = skillScope(sk),
        .path = sk.skill_file,
        .source = rt,
    };
    return out;
}

fn skillScope(sk: ext.SkillItem) []const u8 {
    if (sk.plugin_id.len > 0) return "plugin";
    if (eql(sk.origin, "project-agents")) return "project";
    return "user";
}

// -- Probe cache and JSON ----------------------------------------------------

/// Reads the "Commands" of `rt` from the probe map JSON of the daemon (`{"<rt>": Info, ...}`).
/// Like Go cachedRuntimes, only an entry with "Available": true counts.
/// Bad JSON or a missing entry gives an empty list.
pub fn probedCommands(a: Allocator, probe_json: []const u8, rt: []const u8) ![]const AgentCommand {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, probe_json, .{}) catch return &.{};
    if (root != .object) return &.{};
    const info_v = root.object.get(rt) orelse return &.{};
    if (info_v != .object) return &.{};
    const info = info_v.object;
    if (!ext.jsonBool(info, "Available", false)) return &.{};
    const list_v = info.get("Commands") orelse return &.{};
    if (list_v != .array) return &.{};
    var out: std.ArrayList(AgentCommand) = .empty;
    for (list_v.array.items) |v| {
        if (v == .object) try out.append(a, commandFromJson(v.object));
    }
    return out.items;
}

fn commandFromJson(o: std.json.ObjectMap) AgentCommand {
    return .{
        .name = ext.jsonString(o, "name"),
        .display_name = ext.jsonString(o, "displayName"),
        .description = ext.jsonString(o, "description"),
        .argument_hint = ext.jsonString(o, "argumentHint"),
        .kind = ext.jsonString(o, "kind"),
        .scope = ext.jsonString(o, "scope"),
        .path = ext.jsonString(o, "path"),
        .source = ext.jsonString(o, "source"),
        .host_action = ext.jsonString(o, "hostAction"),
    };
}

/// Writes `cmds` as a JSON array of Go domain.AgentCommand objects.
/// "name" and "kind" are always present. Other empty fields are left out.
pub fn writeJsonAlloc(a: Allocator, cmds: []const AgentCommand) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    for (cmds, 0..) |c, i| {
        if (i > 0) try rb.appendByte(a, ',');
        try writeCommand(&rb, a, c);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

fn writeCommand(rb: *shared.json_raw.RawBuilder, a: Allocator, c: AgentCommand) !void {
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "name", c.name);
    try optionalField(rb, a, &f, "displayName", c.display_name);
    try optionalField(rb, a, &f, "description", c.description);
    try optionalField(rb, a, &f, "argumentHint", c.argument_hint);
    try rb.fieldString(a, &f, "kind", c.kind);
    try optionalField(rb, a, &f, "scope", c.scope);
    try optionalField(rb, a, &f, "path", c.path);
    try optionalField(rb, a, &f, "source", c.source);
    try optionalField(rb, a, &f, "hostAction", c.host_action);
    try rb.endObject(a);
}

fn optionalField(rb: *shared.json_raw.RawBuilder, a: Allocator, f: *bool, key: []const u8, val: []const u8) !void {
    if (val.len > 0) try rb.fieldString(a, f, key, val);
}
