//! Extensions Subsystem: Skills, MCP Servers, Read-Only Plugin Metadata, and Lifecycle Hooks.
//! Pure-Zig implementation (zero JS/moejs script runtime). Strictly read-only against private
//! host CLI directories (`~/.claude`, `~/.codex`, `~/.gemini`, `~/.pi`, `~/.dimcode`).
const std = @import("std");
const config_store = @import("../config/mod.zig");
const builtin = @import("builtin");
const shared = @import("shared");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
pub const known_runtimes = [_][]const u8{ "codex", "claude", "agy", "pi", "dim", "opencode" };

const max_skill_bytes: usize = 512 << 10;
const max_config_bytes: usize = 8 << 20;
const max_import_bytes: usize = 20 << 20;
const max_import_files: usize = 200;

// ── Legacy lightweight store (kept for router compatibility) ─────────────────

pub const LegacySkillItem = struct {
    id: []u8,
    name: []u8,
    path: []u8,
    description: []u8,
};

pub const LegacyHookItem = struct {
    id: []u8,
    event: []u8,
    command: []u8,
    enabled: bool = true,
};

pub const LegacyMcpServerConfig = struct {
    id: []u8,
    name: []u8,
    command: []u8,
    args_json: []u8,
    enabled: bool = true,
};

pub const ExtensionsStore = struct {
    allocator: Allocator,
    skills: std.ArrayList(LegacySkillItem) = .empty,
    hooks: std.ArrayList(LegacyHookItem) = .empty,
    mcps: std.ArrayList(LegacyMcpServerConfig) = .empty,

    pub fn deinit(self: *ExtensionsStore) void {
        const a = self.allocator;
        for (self.skills.items) |s| {
            a.free(s.id);
            a.free(s.name);
            a.free(s.path);
            a.free(s.description);
        }
        self.skills.deinit(a);
        for (self.hooks.items) |h| {
            a.free(h.id);
            a.free(h.event);
            a.free(h.command);
        }
        self.hooks.deinit(a);
        for (self.mcps.items) |m| {
            a.free(m.id);
            a.free(m.name);
            a.free(m.command);
            a.free(m.args_json);
        }
        self.mcps.deinit(a);
    }

    pub fn scanSkillsDir(self: *ExtensionsStore, dir_path: []const u8) !usize {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return 0;
        defer dir.close(io);
        var count: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const sub_dir = try std.fs.path.join(a, &.{ dir_path, entry.name });
            defer a.free(sub_dir);
            if (!isDirPath(io, sub_dir)) continue;
            const skill_md = try std.fs.path.join(a, &.{ sub_dir, "SKILL.md" });
            defer a.free(skill_md);
            const raw = std.Io.Dir.cwd().readFileAlloc(io, skill_md, a, .limited(64 << 10)) catch continue;
            defer a.free(raw);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const fm = try parseFrontmatter(arena.allocator(), raw);
            const name = if (fm.name.len > 0) fm.name else entry.name;
            try self.skills.append(a, .{
                .id = try a.dupe(u8, entry.name),
                .name = try a.dupe(u8, name),
                .path = try a.dupe(u8, skill_md),
                .description = try a.dupe(u8, fm.description),
            });
            count += 1;
        }
        return count;
    }

    pub fn runHook(self: *const ExtensionsStore, event: []const u8, cwd: []const u8) !void {
        for (self.hooks.items) |h| {
            if (!h.enabled or !std.mem.eql(u8, h.event, event)) continue;
            const out = workspace.runCommand(self.allocator, cwd, &.{ "/bin/sh", "-c", h.command }) catch continue;
            out.deinit(self.allocator);
        }
    }

    pub fn toJsonAlloc(self: *const ExtensionsStore) ![]u8 {
        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try rb.appendRaw(a, "{\"skills\":[");
        for (self.skills.items, 0..) |s, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "id", s.id);
            try rb.fieldString(a, &f, "name", s.name);
            try rb.fieldString(a, &f, "path", s.path);
            try rb.fieldString(a, &f, "description", s.description);
            try rb.endObject(a);
        }
        try rb.appendRaw(a, "],\"hooks\":[");
        for (self.hooks.items, 0..) |h, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "id", h.id);
            try rb.fieldString(a, &f, "event", h.event);
            try rb.fieldString(a, &f, "command", h.command);
            try rb.fieldBool(a, &f, "enabled", h.enabled);
            try rb.endObject(a);
        }
        try rb.appendRaw(a, "],\"mcps\":[");
        for (self.mcps.items, 0..) |m, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "id", m.id);
            try rb.fieldString(a, &f, "name", m.name);
            try rb.fieldString(a, &f, "command", m.command);
            try rb.fieldBool(a, &f, "enabled", m.enabled);
            try rb.endObject(a);
        }
        try rb.appendRaw(a, "]}");
        return rb.buf.toOwnedSlice(a);
    }
};

// ── Domain types (arena-allocated per request) ───────────────────────────────

pub const Frontmatter = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    argument_hint: []const u8 = "",
    body: []const u8 = "",
};

const ExtensionOverride = struct {
    disabled: bool = false,
    runtimes: []const []const u8 = &.{},
};

const ManagedSkill = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    path: []const u8 = "",
    origin: []const u8 = "kephal",
    enabled: bool = true,
    runtimes: []const []const u8 = &.{},
};

pub const KV = struct { key: []const u8, val: []const u8 };

pub const MCPServerConfig = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    transport: []const u8 = "stdio",
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    cwd: []const u8 = "",
    env: []const KV = &.{},
    url: []const u8 = "",
    headers: []const KV = &.{},
    bearer_token_env: []const u8 = "",
    startup_timeout_sec: i64 = 0,
    tool_timeout_sec: i64 = 0,
    origin: []const u8 = "kephal",
    source_path: []const u8 = "",
    enabled: bool = true,
    runtimes: []const []const u8 = &.{},
};

pub const ManagedPlugin = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "",
    description: []const u8 = "",
    path: []const u8 = "",
    source: []const u8 = "",
    format: []const u8 = "",
    origin: []const u8 = "kephal",
    enabled: bool = true,
    runtimes: []const []const u8 = &.{},
};

pub const HookConfig = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    event: []const u8 = "",
    matcher: []const u8 = "",
    command: []const u8 = "",
    cwd: []const u8 = "",
    timeout_sec: i64 = 0,
    mode: []const u8 = "unified",
    origin: []const u8 = "kephal",
    source_path: []const u8 = "",
    enabled: bool = true,
    runtimes: []const []const u8 = &.{},
    project_path: []const u8 = "",
};

const ProjectExtensionOverride = struct {
    skills: std.StringArrayHashMapUnmanaged(bool) = .empty,
    mcps: std.StringArrayHashMapUnmanaged(bool) = .empty,
    plugins: std.StringArrayHashMapUnmanaged(bool) = .empty,
    hooks: std.StringArrayHashMapUnmanaged(bool) = .empty,
};

pub const ExtensionSettings = struct {
    version: i64 = 1,
    clean_startup: bool = true,
    project_native_hooks: bool = true,
    host_live: bool = true,
    shared_skill_overrides: std.StringArrayHashMapUnmanaged(ExtensionOverride) = .empty,
    managed_skills: std.ArrayList(ManagedSkill) = .empty,
    shared_mcp_overrides: std.StringArrayHashMapUnmanaged(ExtensionOverride) = .empty,
    mcp_servers: std.ArrayList(MCPServerConfig) = .empty,
    shared_plugin_overrides: std.StringArrayHashMapUnmanaged(ExtensionOverride) = .empty,
    managed_plugins: std.ArrayList(ManagedPlugin) = .empty,
    shared_hook_overrides: std.StringArrayHashMapUnmanaged(ExtensionOverride) = .empty,
    hooks: std.ArrayList(HookConfig) = .empty,
    project_overrides: std.StringArrayHashMapUnmanaged(ProjectExtensionOverride) = .empty,
};

pub const SkillItem = struct {
    key: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    path: []const u8 = "",
    skill_file: []const u8 = "",
    origin: []const u8 = "",
    plugin_id: []const u8 = "",
    enabled: bool = false,
    read_only: bool = false,
    runtimes: []const []const u8 = &.{},
    editable: bool = true,
};

pub const MCPItem = struct {
    key: []const u8 = "",
    config: MCPServerConfig = .{},
    plugin_id: []const u8 = "",
    read_only: bool = false,
};

pub const PluginItem = struct {
    key: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "",
    description: []const u8 = "",
    path: []const u8 = "",
    source: []const u8 = "",
    format: []const u8 = "",
    origin: []const u8 = "",
    enabled: bool = false,
    runtimes: []const []const u8 = &.{},
    skill_names: []const []const u8 = &.{},
    mcp_ids: []const []const u8 = &.{},
    hook_events: []const []const u8 = &.{},
    claude_native_extra: []const []const u8 = &.{},
    pi_native_extra: []const []const u8 = &.{},
};

pub const UnpackedPlugin = struct {
    item: PluginItem = .{},
    skills: []const SkillItem = &.{},
    mcps: []const MCPItem = &.{},
    hooks: []const HookItem = &.{},
};

pub const HookItem = struct {
    key: []const u8 = "",
    config: HookConfig = .{},
    plugin_id: []const u8 = "",
    read_only: bool = false,
};

const HostSkillCandidate = struct {
    key: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    path: []const u8 = "",
    origin: []const u8 = "",
    imported: bool = false,
};

const HostMCPCandidate = struct {
    key: []const u8 = "",
    config: MCPServerConfig = .{},
    imported: bool = false,
    state: []const u8 = "",
    state_note: []const u8 = "",
};

const HostPluginCandidate = struct {
    key: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "",
    description: []const u8 = "",
    path: []const u8 = "",
    source: []const u8 = "",
    format: []const u8 = "",
    origin: []const u8 = "",
    skill_count: i64 = 0,
    mcp_count: i64 = 0,
    hook_count: i64 = 0,
    claude_native_extra: []const []const u8 = &.{},
    pi_native_extra: []const []const u8 = &.{},
    imported: bool = false,
    state: []const u8 = "",
    state_note: []const u8 = "",
};

const HostHookCandidate = struct {
    key: []const u8 = "",
    config: HookConfig = .{},
    imported: bool = false,
    state: []const u8 = "",
    state_note: []const u8 = "",
};

const ActiveHook = struct {
    key: []const u8 = "",
    name: []const u8 = "",
    event: []const u8 = "",
    matcher: []const u8 = "",
    source: []const u8 = "",
    origin: []const u8 = "",
    source_path: []const u8 = "",
    plugin_id: []const u8 = "",
};

const ActiveMCP = struct {
    key: []const u8 = "",
    id: []const u8 = "",
    source: []const u8 = "",
    origin: []const u8 = "",
    plugin_id: []const u8 = "",
};

const ExtensionSummary = struct {
    runtime: []const u8 = "",
    clean_startup: bool = true,
    enabled_skill_count: i64 = 0,
    disabled_skill_count: i64 = 0,
    enabled_mcp_count: i64 = 0,
    enabled_plugin_count: i64 = 0,
    enabled_hook_count: i64 = 0,
    isolated_sources: []const []const u8 = &.{},
    active_hooks: []const ActiveHook = &.{},
    active_mcps: []const ActiveMCP = &.{},
};

const HostDecision = struct {
    state: []const u8 = "not_loaded",
    note: []const u8 = "",
};

const HostLive = struct {
    hooks: std.ArrayList(HookItem) = .empty,
    mcps: std.ArrayList(MCPItem) = .empty,
    plugins: std.ArrayList(UnpackedPlugin) = .empty,
    decisions: std.StringArrayHashMapUnmanaged(HostDecision) = .empty,
    missing_plugins: std.ArrayList(HostPluginCandidate) = .empty,
};

const RawSkillEntry = struct {
    slug: []const u8,
    name: []const u8,
    description: []const u8,
    dir: []const u8,
    skill_file: []const u8,
    origin: []const u8,
};

pub const MutateResult = struct {
    settings_json: []u8,
    state_json: []u8,

    pub fn deinit(self: MutateResult, a: Allocator) void {
        a.free(self.settings_json);
        a.free(self.state_json);
    }
};

// ── Path, Environment & String Utilities ─────────────────────────────────────

fn getIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn defaultHomeDirAlloc(a: Allocator) []u8 {
    var env = (std.process.Environ{
        .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    }).createMap(a) catch return &.{};
    defer env.deinit();
    if (is_windows) {
        if (env.get("USERPROFILE")) |v| {
            const t = std.mem.trim(u8, v, " \t\r\n");
            if (t.len > 0) return a.dupe(u8, t) catch &.{};
        }
        if (env.get("HOMEDRIVE")) |hd| if (env.get("HOMEPATH")) |hp| {
            return std.fmt.allocPrint(a, "{s}{s}", .{ hd, hp }) catch &.{};
        };
    }
    if (env.get("HOME")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) return a.dupe(u8, t) catch &.{};
    }
    return &.{};
}

pub fn isDirPath(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

pub fn isFilePath(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

pub fn readFileOpt(a: Allocator, path: []const u8, limit: usize) ?[]u8 {
    if (path.len == 0) return null;
    const io = getIo();
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(limit)) catch null;
}

fn canonicalDirKey(a: Allocator, dir: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, dir, " \t\r\n");
    if (trimmed.len == 0) return "";
    // Match Go `platform.CanonicalPath`: normalize separators, casing (Windows),
    // and trailing slashes WITHOUT dereferencing junctions/symlinks so host CLI
    // junctions into ~/.agents still appear as "Imported" candidates.
    var out = a.alloc(u8, trimmed.len) catch return trimmed;
    var n: usize = 0;
    for (trimmed) |ch| {
        var c = ch;
        if (c == '\\') c = '/';
        if (is_windows) c = std.ascii.toLower(c);
        if (c == '/' and n > 0 and out[n - 1] == '/') continue;
        out[n] = c;
        n += 1;
    }
    while (n > 1 and out[n - 1] == '/') {
        if (is_windows and n == 3 and out[1] == ':') break;
        n -= 1;
    }
    return out[0..n];
}

fn toLowerAlloc(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

pub fn eqlIgnoreCase(x: []const u8, y: []const u8) bool {
    return std.ascii.eqlIgnoreCase(x, y);
}

fn lessIgnoreCase(x: []const u8, y: []const u8) bool {
    const n = @min(x.len, y.len);
    for (0..n) |i| {
        const ax = std.ascii.toLower(x[i]);
        const ay = std.ascii.toLower(y[i]);
        if (ax != ay) return ax < ay;
    }
    return x.len < y.len;
}

pub fn slugifyAlloc(a: Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var buf: std.ArrayList(u8) = .empty;
    var last_dash = false;
    for (trimmed) |ch| {
        const c = std.ascii.toLower(ch);
        if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) {
            try buf.append(a, c);
            last_dash = false;
        } else if (c == '-' or c == '_' or c == '.' or c == ' ' or c == '/' or c == ':') {
            if (buf.items.len > 0 and !last_dash) {
                try buf.append(a, '-');
                last_dash = true;
            }
        }
        if (buf.items.len >= 60) break;
    }
    const clean = std.mem.trim(u8, buf.items, "-._");
    if (clean.len == 0) {
        buf.deinit(a);
        return a.dupe(u8, "custom");
    }
    const res = try a.dupe(u8, clean);
    buf.deinit(a);
    return res;
}

fn isKnownRuntime(rt: []const u8) bool {
    for (known_runtimes) |k| if (eqlIgnoreCase(k, rt)) return true;
    return false;
}

fn canonicalRuntimeId(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    for (known_runtimes) |k| if (eqlIgnoreCase(k, t)) return k;
    return "";
}

fn normalizeRuntimeFilter(a: Allocator, runtimes: []const []const u8) ![]const []const u8 {
    if (runtimes.len == 0) return &.{};
    var seen: [known_runtimes.len]bool = @splat(false);
    var count: usize = 0;
    for (runtimes) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        for (known_runtimes, 0..) |k, i| {
            if (eqlIgnoreCase(k, t)) {
                if (!seen[i]) {
                    seen[i] = true;
                    count += 1;
                }
                break;
            }
        }
    }
    if (count == 0 or count >= known_runtimes.len) return &.{};
    var out = try a.alloc([]const u8, count);
    var idx: usize = 0;
    for (known_runtimes, 0..) |k, i| {
        if (seen[i]) {
            out[idx] = k;
            idx += 1;
        }
    }
    return out;
}

pub fn runtimeFilterAllows(runtimes: []const []const u8, rt: []const u8) bool {
    if (rt.len == 0) return false;
    if (runtimes.len == 0) return true;
    for (runtimes) |id| if (eqlIgnoreCase(std.mem.trim(u8, id, " \t"), rt)) return true;
    return false;
}

fn isReservedMCPID(id: []const u8) bool {
    const t = std.mem.trim(u8, id, " \t\r\n");
    return eqlIgnoreCase(t, "kephal") or eqlIgnoreCase(t, "kephal_computer") or eqlIgnoreCase(t, "kephal_browser");
}

fn runtimeFromHostOrigin(origin: []const u8) []const u8 {
    if (origin.len > 5 and std.ascii.startsWithIgnoreCase(origin, "host-")) {
        return canonicalRuntimeId(origin[5..]);
    }
    return "";
}

fn runtimeFromProjectOrigin(origin: []const u8) []const u8 {
    if (eqlIgnoreCase(origin, "project-agents")) return "";
    if (origin.len > 8 and std.ascii.startsWithIgnoreCase(origin, "project-")) {
        return canonicalRuntimeId(origin[8..]);
    }
    return "";
}

fn originRank(o: []const u8) u8 {
    if (eqlIgnoreCase(o, "project-agents") or runtimeFromProjectOrigin(o).len > 0) return 0;
    if (eqlIgnoreCase(o, "kephal")) return 1;
    if (runtimeFromHostOrigin(o).len > 0) return 2;
    if (eqlIgnoreCase(o, "shared-agents")) return 3;
    return 4;
}

pub fn normalizeHookEvent(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (eqlIgnoreCase(t, "sessionstart") or eqlIgnoreCase(t, "session_start")) return "SessionStart";
    if (eqlIgnoreCase(t, "userpromptsubmit") or eqlIgnoreCase(t, "user_prompt_submit") or eqlIgnoreCase(t, "preinvocation") or eqlIgnoreCase(t, "pre_invocation") or eqlIgnoreCase(t, "preprompt")) return "UserPromptSubmit";
    if (eqlIgnoreCase(t, "pretooluse") or eqlIgnoreCase(t, "pre_tool_use")) return "PreToolUse";
    if (eqlIgnoreCase(t, "posttooluse") or eqlIgnoreCase(t, "post_tool_use")) return "PostToolUse";
    if (eqlIgnoreCase(t, "stop") or eqlIgnoreCase(t, "postresponse") or eqlIgnoreCase(t, "post_response") or eqlIgnoreCase(t, "postinvocation") or eqlIgnoreCase(t, "post_invocation")) return "Stop";
    if (eqlIgnoreCase(t, "notification")) return "Notification";
    if (eqlIgnoreCase(t, "precompact") or eqlIgnoreCase(t, "pre_compact")) return "PreCompact";
    if (eqlIgnoreCase(t, "postcompact") or eqlIgnoreCase(t, "post_compact")) return "PostCompact";
    if (eqlIgnoreCase(t, "permissionrequest") or eqlIgnoreCase(t, "permission_request")) return "PermissionRequest";
    if (eqlIgnoreCase(t, "sessionend") or eqlIgnoreCase(t, "session_end")) return "SessionEnd";
    return "";
}

fn hookEventSupportsRuntime(ev_raw: []const u8, rt: []const u8) bool {
    const ev = normalizeHookEvent(ev_raw);
    if (ev.len == 0 or !isKnownRuntime(rt)) return false;
    if (std.mem.eql(u8, ev, "SessionStart") or std.mem.eql(u8, ev, "UserPromptSubmit") or std.mem.eql(u8, ev, "PreToolUse") or std.mem.eql(u8, ev, "PostToolUse") or std.mem.eql(u8, ev, "Stop") or std.mem.eql(u8, ev, "Notification")) return true;
    if (std.mem.eql(u8, ev, "PreCompact") or std.mem.eql(u8, ev, "PostCompact") or std.mem.eql(u8, ev, "SessionEnd")) {
        return eqlIgnoreCase(rt, "claude") or eqlIgnoreCase(rt, "codex") or eqlIgnoreCase(rt, "pi");
    }
    if (std.mem.eql(u8, ev, "PermissionRequest")) {
        return eqlIgnoreCase(rt, "claude") or eqlIgnoreCase(rt, "codex") or eqlIgnoreCase(rt, "dim");
    }
    return false;
}

fn isolatedSourcesForRuntime(rt: []const u8) []const []const u8 {
    if (eqlIgnoreCase(rt, "opencode")) return &.{ "~/.config/opencode", "~/.agents/skills", ".opencode/" };
    if (eqlIgnoreCase(rt, "claude")) return &.{ "~/.claude/skills", "~/.claude/plugins", "~/.claude/settings.json", "~/.claude.json", ".claude/", ".mcp.json" };
    if (eqlIgnoreCase(rt, "codex")) return &.{ "~/.codex/config.toml", "~/.codex/skills", "~/.codex/plugins", "~/.codex/hooks.json", "codex_apps" };
    if (eqlIgnoreCase(rt, "agy")) return &.{ "~/.gemini/config", "~/.gemini/antigravity-cli/skills" };
    if (eqlIgnoreCase(rt, "pi")) return &.{ "~/.pi/agent/skills", "~/.pi/agent/extensions", "~/.pi/agent/mcp.json", "~/.pi/agent/settings.json", ".pi/" };
    if (eqlIgnoreCase(rt, "dim")) return &.{ "~/.dimcode/skills", "~/.dimcode/hooks.json", "~/.dimcode/mcp.json", "~/.agents/skills", ".dimcode/" };
    return &.{};
}

// ── SKILL.md YAML Frontmatter Parser ─────────────────────────────────────────

fn collapseSpaces(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_space = true;
    for (s) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (!in_space) {
                try out.append(a, ' ');
                in_space = true;
            }
        } else {
            try out.append(a, ch);
            in_space = false;
        }
    }
    const trimmed = std.mem.trimEnd(u8, out.items, " ");
    return try a.dupe(u8, trimmed);
}

/// The catalog, command list and native launchers need the same metadata.
/// Only retain frontmatter, even when the skill has a large Markdown body.
pub fn readSkillMetadata(a: Allocator, path: []const u8) !?Frontmatter {
    const io = getIo();
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false }) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(a);
    while (prefix.items.len < max_skill_bytes) {
        const n = file.readPositionalAll(io, &buf, prefix.items.len) catch return null;
        const chunk = buf[0..n];
        if (prefix.items.len == 0) {
            const text = if (std.mem.startsWith(u8, chunk, "\xef\xbb\xbf")) chunk[3..] else chunk;
            if (!std.mem.startsWith(u8, text, "---\n") and !std.mem.startsWith(u8, text, "---\r\n")) return Frontmatter{};
        }
        // Include the previous three bytes when a delimiter straddles reads.
        const start = @max(3, prefix.items.len -| 3);
        try prefix.appendSlice(a, chunk);
        if (std.mem.indexOf(u8, prefix.items[start..], "\n---")) |i| {
            return try parseFrontmatter(a, prefix.items[0 .. start + i + 4]);
        }
        if (n < buf.len) return Frontmatter{};
    }
    return null;
}

pub fn parseFrontmatter(a: Allocator, raw: []const u8) !Frontmatter {
    // Normalize CRLF -> LF and strip UTF-8 BOM.
    var norm_buf: std.ArrayList(u8) = .empty;
    var src = raw;
    if (std.mem.startsWith(u8, src, "\xef\xbb\xbf")) src = src[3..];
    for (src) |ch| {
        if (ch != '\r') try norm_buf.append(a, ch);
    }
    const text = norm_buf.items;
    if (!std.mem.startsWith(u8, text, "---\n")) {
        return .{ .body = std.mem.trim(u8, text, " \t\n") };
    }
    const rest = text[4..];
    const end_idx = std.mem.indexOf(u8, rest, "\n---") orelse {
        return .{ .body = std.mem.trim(u8, text, " \t\n") };
    };
    const header = rest[0..end_idx];
    var body = rest[end_idx + 4 ..];
    if (std.mem.indexOfScalar(u8, body, '\n')) |nl| {
        body = body[nl + 1 ..];
    } else {
        body = "";
    }

    var fm = Frontmatter{ .body = std.mem.trim(u8, body, " \t\n") };
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, header, '\n');
    while (it.next()) |ln| try lines.append(a, ln);

    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const line = lines.items[i];
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0 or t[0] == '#') continue;
        if (line[0] == ' ' or line[0] == '\t') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (colon == 0) continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        var val = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.mem.eql(u8, val, ">") or std.mem.eql(u8, val, ">-") or std.mem.eql(u8, val, "|") or std.mem.eql(u8, val, "|-")) {
            const fold = val[0] == '>';
            var block: std.ArrayList([]const u8) = .empty;
            while (i + 1 < lines.items.len) {
                const next = lines.items[i + 1];
                const nt = std.mem.trim(u8, next, " \t");
                if (nt.len == 0) {
                    try block.append(a, "");
                    i += 1;
                    continue;
                }
                if (next[0] != ' ' and next[0] != '\t') break;
                try block.append(a, nt);
                i += 1;
            }
            val = std.mem.trim(u8, try std.mem.join(a, if (fold) " " else "\n", block.items), " \t\n");
        } else {
            val = std.mem.trim(u8, val, "\"'");
        }

        if (eqlIgnoreCase(key, "name")) {
            fm.name = val;
        } else if (eqlIgnoreCase(key, "description")) {
            fm.description = try collapseSpaces(a, val);
        } else if (eqlIgnoreCase(key, "argument-hint") or eqlIgnoreCase(key, "argumenthint") or eqlIgnoreCase(key, "argument_hint")) {
            fm.argument_hint = val;
        }
    }
    return fm;
}

// ── ExtensionSettings JSON Load / Parse / Serialize ──────────────────────────

pub const jsonString = @import("shared").fields.string;

pub fn jsonBool(obj: std.json.ObjectMap, key: []const u8, default_val: bool) bool {
    const v = obj.get(key) orelse return default_val;
    return if (v == .bool) v.bool else default_val;
}

fn jsonInt(obj: std.json.ObjectMap, key: []const u8, default_val: i64) i64 {
    const v = obj.get(key) orelse return default_val;
    return switch (v) {
        .integer => v.integer,
        .float => blk: {
            if (!std.math.isFinite(v.float)) break :blk default_val;
            if (v.float < -9.0e18 or v.float > 9.0e18) break :blk default_val;
            break :blk @intFromFloat(v.float);
        },
        else => default_val,
    };
}

fn jsonStringSlice(a: Allocator, v_opt: ?std.json.Value) ![]const []const u8 {
    const v = v_opt orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |it| {
        if (it == .string) try out.append(a, try a.dupe(u8, it.string));
    }
    return out.items;
}

fn jsonStringMap(a: Allocator, v_opt: ?std.json.Value) ![]const KV {
    const v = v_opt orelse return &.{};
    if (v != .object) return &.{};
    var out: std.ArrayList(KV) = .empty;
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == .string) {
            try out.append(a, .{
                .key = try a.dupe(u8, e.key_ptr.*),
                .val = try a.dupe(u8, e.value_ptr.string),
            });
        }
    }
    return out.items;
}

fn parseOverrideMap(a: Allocator, v_opt: ?std.json.Value) !std.StringArrayHashMapUnmanaged(ExtensionOverride) {
    var out: std.StringArrayHashMapUnmanaged(ExtensionOverride) = .empty;
    const v = v_opt orelse return out;
    if (v != .object) return out;
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        const o = e.value_ptr.object;
        const disabled = jsonBool(o, "disabled", false);
        const rts = try normalizeRuntimeFilter(a, try jsonStringSlice(a, o.get("runtimes")));
        if (disabled or rts.len > 0) {
            try out.put(a, try a.dupe(u8, e.key_ptr.*), .{ .disabled = disabled, .runtimes = rts });
        }
    }
    return out;
}

fn parseBoolMap(a: Allocator, v_opt: ?std.json.Value) !std.StringArrayHashMapUnmanaged(bool) {
    var out: std.StringArrayHashMapUnmanaged(bool) = .empty;
    const v = v_opt orelse return out;
    if (v != .object) return out;
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == .bool) {
            try out.put(a, try a.dupe(u8, e.key_ptr.*), e.value_ptr.bool);
        }
    }
    return out;
}

pub fn parseMcpConfigFromObj(a: Allocator, o: std.json.ObjectMap, default_origin: []const u8) !MCPServerConfig {
    const url = std.mem.trim(u8, jsonString(o, "url"), " \t\r\n");
    const cmd = std.mem.trim(u8, jsonString(o, "command"), " \t\r\n");
    const raw_tr = std.mem.trim(u8, jsonString(o, "transport"), " \t\r\n");
    const transport: []const u8 = if (eqlIgnoreCase(raw_tr, "http") or eqlIgnoreCase(raw_tr, "https") or eqlIgnoreCase(raw_tr, "sse") or eqlIgnoreCase(raw_tr, "streamable-http") or (raw_tr.len == 0 and url.len > 0))
        "http"
    else
        "stdio";
    const id_raw = std.mem.trim(u8, jsonString(o, "id"), " \t\r\n");
    const name_raw = std.mem.trim(u8, jsonString(o, "name"), " \t\r\n");
    const id = if (id_raw.len > 0) try a.dupe(u8, id_raw) else try slugifyAlloc(a, name_raw);
    const name = if (name_raw.len > 0) try a.dupe(u8, name_raw) else id;
    const orig_raw = std.mem.trim(u8, jsonString(o, "origin"), " \t\r\n");
    return .{
        .id = id,
        .name = name,
        .description = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "description"), " \t\r\n")),
        .transport = transport,
        .command = try a.dupe(u8, cmd),
        .args = try jsonStringSlice(a, o.get("args")),
        .cwd = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "cwd"), " \t\r\n")),
        .env = try jsonStringMap(a, o.get("env")),
        .url = try a.dupe(u8, url),
        .headers = try jsonStringMap(a, o.get("headers")),
        .bearer_token_env = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "bearer_token_env"), " \t\r\n")),
        .startup_timeout_sec = std.math.clamp(jsonInt(o, "startup_timeout_sec", 0), 0, 600),
        .tool_timeout_sec = std.math.clamp(jsonInt(o, "tool_timeout_sec", 0), 0, 3600),
        .origin = if (orig_raw.len > 0) try a.dupe(u8, orig_raw) else default_origin,
        .source_path = try a.dupe(u8, jsonString(o, "source_path")),
        .enabled = jsonBool(o, "enabled", true),
        .runtimes = try normalizeRuntimeFilter(a, try jsonStringSlice(a, o.get("runtimes"))),
    };
}

fn parseSettingsFromJsonValue(a: Allocator, val: std.json.Value) !ExtensionSettings {
    var s = ExtensionSettings{};
    if (val != .object) return s;
    const root_obj = blk: {
        if (val.object.get("settings")) |inner| {
            if (inner == .object) break :blk inner.object;
        }
        break :blk val.object;
    };

    s.version = jsonInt(root_obj, "version", 1);
    if (s.version <= 0) s.version = 1;
    s.clean_startup = jsonBool(root_obj, "clean_startup", true);
    s.project_native_hooks = jsonBool(root_obj, "project_native_hooks", true);
    s.host_live = jsonBool(root_obj, "host_live", true);
    s.shared_skill_overrides = try parseOverrideMap(a, root_obj.get("shared_skill_overrides"));
    s.shared_mcp_overrides = try parseOverrideMap(a, root_obj.get("shared_mcp_overrides"));
    s.shared_plugin_overrides = try parseOverrideMap(a, root_obj.get("shared_plugin_overrides"));
    s.shared_hook_overrides = try parseOverrideMap(a, root_obj.get("shared_hook_overrides"));

    if (root_obj.get("managed_skills")) |arr| if (arr == .array) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (arr.array.items) |it| {
            if (it != .object) continue;
            const o = it.object;
            const path = std.mem.trim(u8, jsonString(o, "path"), " \t\r\n");
            if (path.len == 0) continue;
            const name_raw = std.mem.trim(u8, jsonString(o, "name"), " \t\r\n");
            const id_raw = std.mem.trim(u8, jsonString(o, "id"), " \t\r\n");
            const id = if (id_raw.len > 0) try a.dupe(u8, id_raw) else try slugifyAlloc(a, if (name_raw.len > 0) name_raw else std.fs.path.basename(path));
            const low = try toLowerAlloc(a, id);
            if (seen.contains(low)) continue;
            try seen.put(a, low, {});
            const orig_raw = std.mem.trim(u8, jsonString(o, "origin"), " \t\r\n");
            try s.managed_skills.append(a, .{
                .id = id,
                .name = if (name_raw.len > 0) try a.dupe(u8, name_raw) else try a.dupe(u8, std.fs.path.basename(path)),
                .description = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "description"), " \t\r\n")),
                .path = try a.dupe(u8, path),
                .origin = if (orig_raw.len > 0) try a.dupe(u8, orig_raw) else "kephal",
                .enabled = jsonBool(o, "enabled", true),
                .runtimes = try normalizeRuntimeFilter(a, try jsonStringSlice(a, o.get("runtimes"))),
            });
        }
    };

    if (root_obj.get("mcp_servers")) |arr| if (arr == .array) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (arr.array.items) |it| {
            if (it != .object) continue;
            const cfg = try parseMcpConfigFromObj(a, it.object, "kephal");
            if (cfg.id.len == 0 or isReservedMCPID(cfg.id)) continue;
            if (cfg.command.len == 0 and cfg.url.len == 0) continue;
            const low = try toLowerAlloc(a, cfg.id);
            if (seen.contains(low)) continue;
            try seen.put(a, low, {});
            try s.mcp_servers.append(a, cfg);
        }
    };

    if (root_obj.get("managed_plugins")) |arr| if (arr == .array) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (arr.array.items) |it| {
            if (it != .object) continue;
            const o = it.object;
            const path = std.mem.trim(u8, jsonString(o, "path"), " \t\r\n");
            if (path.len == 0) continue;
            const name_raw = std.mem.trim(u8, jsonString(o, "name"), " \t\r\n");
            const id_raw = std.mem.trim(u8, jsonString(o, "id"), " \t\r\n");
            const id = if (id_raw.len > 0) try a.dupe(u8, id_raw) else try slugifyAlloc(a, if (name_raw.len > 0) name_raw else std.fs.path.basename(path));
            const low = try toLowerAlloc(a, id);
            if (seen.contains(low)) continue;
            try seen.put(a, low, {});
            const orig_raw = std.mem.trim(u8, jsonString(o, "origin"), " \t\r\n");
            try s.managed_plugins.append(a, .{
                .id = id,
                .name = if (name_raw.len > 0) try a.dupe(u8, name_raw) else try a.dupe(u8, std.fs.path.basename(path)),
                .version = try a.dupe(u8, jsonString(o, "version")),
                .description = try a.dupe(u8, jsonString(o, "description")),
                .path = try a.dupe(u8, path),
                .source = try a.dupe(u8, jsonString(o, "source")),
                .format = try a.dupe(u8, jsonString(o, "format")),
                .origin = if (orig_raw.len > 0) try a.dupe(u8, orig_raw) else "kephal",
                .enabled = jsonBool(o, "enabled", true),
                .runtimes = try normalizeRuntimeFilter(a, try jsonStringSlice(a, o.get("runtimes"))),
            });
        }
    };

    if (root_obj.get("hooks")) |arr| if (arr == .array) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (arr.array.items) |it| {
            if (it != .object) continue;
            const o = it.object;
            const ev = normalizeHookEvent(jsonString(o, "event"));
            const cmd = std.mem.trim(u8, jsonString(o, "command"), " \t\r\n");
            if (ev.len == 0 or cmd.len == 0) continue;
            const name_raw = std.mem.trim(u8, jsonString(o, "name"), " \t\r\n");
            const id_raw = std.mem.trim(u8, jsonString(o, "id"), " \t\r\n");
            const id = if (id_raw.len > 0) try a.dupe(u8, id_raw) else try slugifyAlloc(a, try std.fmt.allocPrint(a, "{s}-{s}", .{ if (name_raw.len > 0) name_raw else ev, ev }));
            const low = try toLowerAlloc(a, id);
            if (seen.contains(low)) continue;
            try seen.put(a, low, {});
            const orig_raw = std.mem.trim(u8, jsonString(o, "origin"), " \t\r\n");
            const mode_raw = std.mem.trim(u8, jsonString(o, "mode"), " \t\r\n");
            try s.hooks.append(a, .{
                .id = id,
                .name = if (name_raw.len > 0) try a.dupe(u8, name_raw) else id,
                .description = try a.dupe(u8, jsonString(o, "description")),
                .event = ev,
                .matcher = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "matcher"), " \t\r\n")),
                .command = try a.dupe(u8, cmd),
                .cwd = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "cwd"), " \t\r\n")),
                .timeout_sec = std.math.clamp(jsonInt(o, "timeout_sec", 0), 0, 600),
                .mode = if (eqlIgnoreCase(mode_raw, "native")) "native" else "unified",
                .origin = if (orig_raw.len > 0) try a.dupe(u8, orig_raw) else "kephal",
                .source_path = try a.dupe(u8, jsonString(o, "source_path")),
                .enabled = jsonBool(o, "enabled", true),
                .runtimes = try normalizeRuntimeFilter(a, try jsonStringSlice(a, o.get("runtimes"))),
                .project_path = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "project_path"), " \t\r\n")),
            });
        }
    };

    if (root_obj.get("project_overrides")) |po| if (po == .object) {
        var it = po.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .object) continue;
            const o = e.value_ptr.object;
            try s.project_overrides.put(a, try a.dupe(u8, e.key_ptr.*), .{
                .skills = try parseBoolMap(a, o.get("skills")),
                .mcps = try parseBoolMap(a, o.get("mcps")),
                .plugins = try parseBoolMap(a, o.get("plugins")),
                .hooks = try parseBoolMap(a, o.get("hooks")),
            });
        }
    };

    return s;
}

pub fn loadSettings(a: Allocator, data_dir: []const u8, mem_override: ?[]const u8) !ExtensionSettings {
    if (mem_override) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len > 0 and t[0] == '{') {
            if (std.json.parseFromSlice(std.json.Value, a, t, .{})) |parsed| {
                return parseSettingsFromJsonValue(a, parsed.value);
            } else |_| {}
        }
    }
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return .{};
    const doc = try config_store.loadExtensions(a, data_dir) orelse return .{};
    return parseSettingsFromJsonValue(a, doc);
}
// ── Shared / Project Roots & Skills Scanner ──────────────────────────────────

fn existingAgentsRoots(a: Allocator, base: []const u8) ![]const []const u8 {
    if (base.len == 0) return &.{};
    const io = getIo();
    var roots: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ ".agents", ".agent" }) |sub| {
        const dir = try std.fs.path.join(a, &.{ base, sub });
        if (isDirPath(io, dir)) try roots.append(a, dir);
    }
    return roots.items;
}

pub fn scanSkillRoot(a: Allocator, skills_dir: []const u8, origin: []const u8) ![]const RawSkillEntry {
    return scanSkillRootMode(a, skills_dir, origin, .metadata);
}

pub const SkillScan = enum { metadata, paths };

fn scanSkillRootMode(a: Allocator, skills_dir: []const u8, origin: []const u8, mode: SkillScan) ![]const RawSkillEntry {
    const io = getIo();
    var dir = std.Io.Dir.cwd().openDir(io, skills_dir, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList(RawSkillEntry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const sub_dir = try std.fs.path.join(a, &.{ skills_dir, entry.name });
        if (!isDirPath(io, sub_dir)) continue;
        const skill_file = try std.fs.path.join(a, &.{ sub_dir, "SKILL.md" });
        const fm = if (mode == .metadata)
            (try readSkillMetadata(a, skill_file)) orelse continue
        else if (isFilePath(io, skill_file)) Frontmatter{} else continue;
        const name = if (fm.name.len > 0) fm.name else try a.dupe(u8, entry.name);
        // A path-only scan knows the slug, not the manifest's public name.
        if (mode == .metadata and std.mem.startsWith(u8, name, "__")) continue;
        try out.append(a, .{
            .slug = try a.dupe(u8, entry.name),
            .name = name,
            .description = fm.description,
            .dir = sub_dir,
            .skill_file = skill_file,
            .origin = origin,
        });
    }
    return out.items;
}

pub fn discoverVisibleSkills(a: Allocator, settings: *const ExtensionSettings, home: []const u8, worktree: []const u8) ![]SkillItem {
    return discoverSkillItems(a, settings, home, worktree, .metadata);
}

pub fn discoverSkillItems(a: Allocator, settings: *const ExtensionSettings, home: []const u8, worktree: []const u8, mode: SkillScan) ![]SkillItem {
    var out: std.ArrayList(SkillItem) = .empty;
    var seen_key: std.StringHashMapUnmanaged(void) = .empty;
    var seen_canon: std.StringHashMapUnmanaged(void) = .empty;

    const Helper = struct {
        fn add(
            alloc: Allocator,
            st: *const ExtensionSettings,
            list: *std.ArrayList(SkillItem),
            sk_map: *std.StringHashMapUnmanaged(void),
            cn_map: *std.StringHashMapUnmanaged(void),
            e: RawSkillEntry,
        ) !void {
            const prefix = if (eqlIgnoreCase(e.origin, "project-agents")) "project:" else "shared:";
            const key = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, try toLowerAlloc(alloc, e.slug) });
            if (sk_map.contains(key)) return;
            const canon = canonicalDirKey(alloc, e.dir);
            if (canon.len > 0) {
                if (cn_map.contains(canon)) return;
                try cn_map.put(alloc, canon, {});
            }
            try sk_map.put(alloc, key, {});
            const ov = st.shared_skill_overrides.get(key) orelse ExtensionOverride{};
            try list.append(alloc, .{
                .key = key,
                .name = e.name,
                .description = e.description,
                .path = e.dir,
                .skill_file = e.skill_file,
                .origin = e.origin,
                .enabled = !ov.disabled,
                .runtimes = ov.runtimes,
                .editable = true,
            });
        }
    };

    for (try existingAgentsRoots(a, worktree)) |root| {
        const sd = try std.fs.path.join(a, &.{ root, "skills" });
        for (try scanSkillRootMode(a, sd, "project-agents", mode)) |e| {
            try Helper.add(a, settings, &out, &seen_key, &seen_canon, e);
        }
    }
    for (try existingAgentsRoots(a, home)) |root| {
        const sd = try std.fs.path.join(a, &.{ root, "skills" });
        for (try scanSkillRootMode(a, sd, "shared-agents", mode)) |e| {
            try Helper.add(a, settings, &out, &seen_key, &seen_canon, e);
        }
    }
    for (settings.managed_skills.items) |sk| {
        if (sk.path.len == 0) continue;
        const skill_file = try std.fs.path.join(a, &.{ sk.path, "SKILL.md" });
        var name = sk.name;
        var desc = sk.description;
        if (mode == .metadata) if (try readSkillMetadata(a, skill_file)) |fm| {
            if (fm.name.len > 0) name = fm.name;
            if (fm.description.len > 0) desc = fm.description;
        };
        if (name.len == 0) name = std.fs.path.basename(sk.path);
        const key = try std.fmt.allocPrint(a, "managed:{s}", .{try toLowerAlloc(a, sk.id)});
        if (seen_key.contains(key)) continue;
        const canon = canonicalDirKey(a, sk.path);
        if (canon.len > 0) {
            if (seen_canon.contains(canon)) continue;
            try seen_canon.put(a, canon, {});
        }
        try seen_key.put(a, key, {});
        try out.append(a, .{
            .key = key,
            .name = name,
            .description = desc,
            .path = sk.path,
            .skill_file = skill_file,
            .origin = if (sk.origin.len > 0) sk.origin else "kephal",
            .enabled = sk.enabled,
            .runtimes = sk.runtimes,
            .editable = true,
        });
    }

    std.mem.sort(SkillItem, out.items, {}, struct {
        fn less(_: void, x: SkillItem, y: SkillItem) bool {
            const rx = originRank(x.origin);
            const ry = originRank(y.origin);
            if (rx != ry) return rx < ry;
            return lessIgnoreCase(x.name, y.name);
        }
    }.less);
    return out.items;
}

// ── MCP Parsers (JSON + Codex TOML) & Scanners ───────────────────────────────

fn parseMcpJsonSnippet(a: Allocator, raw: []const u8, origin: []const u8, source_path: []const u8) ![]MCPServerConfig {
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return &.{};
    if (parsed.value != .object) return &.{};
    const top = parsed.value.object;
    const servers_obj = blk: {
        if (top.get("mcpServers")) |m| if (m == .object) break :blk m.object;
        if (top.get("mcp_servers")) |m| if (m == .object) break :blk m.object;
        break :blk top;
    };

    var out: std.ArrayList(MCPServerConfig) = .empty;
    var it = servers_obj.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        const def = e.value_ptr.object;
        const url = blk: {
            const url1 = std.mem.trim(u8, jsonString(def, "url"), " \t\r\n");
            if (url1.len > 0) break :blk url1;
            const url2 = std.mem.trim(u8, jsonString(def, "serverUrl"), " \t\r\n");
            if (url2.len > 0) break :blk url2;
            break :blk std.mem.trim(u8, jsonString(def, "httpUrl"), " \t\r\n");
        };
        const cmd = std.mem.trim(u8, jsonString(def, "command"), " \t\r\n");
        if (url.len == 0 and cmd.len == 0) continue;
        const typ = std.mem.trim(u8, jsonString(def, "type"), " \t\r\n");
        const transport: []const u8 = if (url.len > 0 or eqlIgnoreCase(typ, "http") or eqlIgnoreCase(typ, "streamable-http") or eqlIgnoreCase(typ, "sse"))
            "http"
        else
            "stdio";
        var headers = try jsonStringMap(a, def.get("headers"));
        if (headers.len == 0) headers = try jsonStringMap(a, def.get("http_headers"));
        const disabled = jsonBool(def, "disabled", false);
        const enabled = if (def.get("enabled")) |ev| (if (ev == .bool) ev.bool else !disabled) else !disabled;
        const id = try a.dupe(u8, std.mem.trim(u8, e.key_ptr.*, " \t\r\n"));
        if (id.len == 0) continue;
        try out.append(a, .{
            .id = id,
            .name = id,
            .transport = transport,
            .command = try a.dupe(u8, cmd),
            .args = try jsonStringSlice(a, def.get("args")),
            .cwd = try a.dupe(u8, std.mem.trim(u8, jsonString(def, "cwd"), " \t\r\n")),
            .env = try jsonStringMap(a, def.get("env")),
            .url = try a.dupe(u8, url),
            .headers = headers,
            .bearer_token_env = try a.dupe(u8, std.mem.trim(u8, jsonString(def, "bearer_token_env_var"), " \t\r\n")),
            .startup_timeout_sec = std.math.clamp(jsonInt(def, "startup_timeout_sec", 0), 0, 600),
            .tool_timeout_sec = std.math.clamp(jsonInt(def, "tool_timeout_sec", 0), 0, 3600),
            .origin = origin,
            .source_path = source_path,
            .enabled = enabled,
        });
    }
    std.mem.sort(MCPServerConfig, out.items, {}, struct {
        fn less(_: void, x: MCPServerConfig, y: MCPServerConfig) bool {
            return lessIgnoreCase(x.id, y.id);
        }
    }.less);
    return out.items;
}

fn parseJsonMcpFile(a: Allocator, path: []const u8, origin: []const u8) ![]MCPServerConfig {
    const raw = readFileOpt(a, path, max_config_bytes) orelse return &.{};
    return parseMcpJsonSnippet(a, raw, origin, path);
}

fn readClaudeJsonMcps(a: Allocator, path: []const u8) ![]MCPServerConfig {
    const raw = readFileOpt(a, path, max_config_bytes) orelse return &.{};
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return &.{};
    if (parsed.value != .object) return &.{};
    const servers = parsed.value.object.get("mcpServers") orelse return &.{};
    if (servers != .object) return &.{};
    const sub_json = std.json.Stringify.valueAlloc(a, servers, .{}) catch return &.{};
    const wrapped = try std.fmt.allocPrint(a, "{{\"mcpServers\":{s}}}", .{sub_json});
    return parseMcpJsonSnippet(a, wrapped, "host-claude", path);
}

fn stripTomlComment(line: []const u8) []const u8 {
    var in_double = false;
    var in_single = false;
    var escaped = false;
    for (line, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_double) {
            if (ch == '\\') escaped = true else if (ch == '"') in_double = false;
            continue;
        }
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == '#') {
            return std.mem.trim(u8, line[0..i], " \t\r");
        }
    }
    return std.mem.trim(u8, line, " \t\r");
}

fn unquoteTomlString(a: Allocator, raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len < 2) return null;
    if (t[0] == '\'' and t[t.len - 1] == '\'') return a.dupe(u8, t[1 .. t.len - 1]) catch null;
    if (t[0] == '"' and t[t.len - 1] == '"') {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i + 1 < t.len) : (i += 1) {
            if (t[i] == '\\' and i + 2 < t.len) {
                i += 1;
                const ch: u8 = switch (t[i]) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    '\\' => '\\',
                    '"' => '"',
                    else => t[i],
                };
                out.append(a, ch) catch return null;
            } else {
                out.append(a, t[i]) catch return null;
            }
        }
        return out.items;
    }
    return null;
}

fn parseTomlStringArray(a: Allocator, raw: []const u8) ?[]const []const u8 {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len < 2 or t[0] != '[' or t[t.len - 1] != ']') return null;
    const inner = t[1 .. t.len - 1];
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) {
        while (i < inner.len and (inner[i] == ' ' or inner[i] == '\t' or inner[i] == ',')) i += 1;
        if (i >= inner.len) break;
        const quote = inner[i];
        if (quote != '"' and quote != '\'') break;
        const start = i;
        i += 1;
        var esc = false;
        while (i < inner.len) : (i += 1) {
            if (esc) {
                esc = false;
                continue;
            }
            if (quote == '"' and inner[i] == '\\') {
                esc = true;
                continue;
            }
            if (inner[i] == quote) {
                i += 1;
                break;
            }
        }
        if (unquoteTomlString(a, inner[start..i])) |s| {
            out.append(a, s) catch return null;
        }
    }
    return out.items;
}

fn splitTomlSectionPath(a: Allocator, sec: []const u8) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < sec.len) {
        while (i < sec.len and (sec[i] == ' ' or sec[i] == '\t' or sec[i] == '.')) i += 1;
        if (i >= sec.len) break;
        if (sec[i] == '"' or sec[i] == '\'') {
            const q = sec[i];
            const start = i;
            i += 1;
            var esc = false;
            while (i < sec.len) : (i += 1) {
                if (esc) {
                    esc = false;
                    continue;
                }
                if (q == '"' and sec[i] == '\\') {
                    esc = true;
                    continue;
                }
                if (sec[i] == q) {
                    i += 1;
                    break;
                }
            }
            const s = unquoteTomlString(a, sec[start..i]) orelse std.mem.trim(u8, sec[start..i], "\"'");
            try parts.append(a, s);
        } else {
            const start = i;
            while (i < sec.len and sec[i] != '.') i += 1;
            const tok = std.mem.trim(u8, sec[start..i], " \t");
            if (tok.len > 0) try parts.append(a, try a.dupe(u8, tok));
        }
    }
    return parts.items;
}

fn parseCodexTomlMcps(a: Allocator, path: []const u8, origin: []const u8) ![]MCPServerConfig {
    const raw = readFileOpt(a, path, max_config_bytes) orelse return &.{};
    const Builder = struct {
        cfg: MCPServerConfig,
        env: std.ArrayList(KV) = .empty,
        headers: std.ArrayList(KV) = .empty,
    };
    var map: std.StringArrayHashMapUnmanaged(Builder) = .empty;

    var cur_id: []const u8 = "";
    var cur_sub: []const u8 = "";
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = stripTomlComment(raw_line);
        if (line.len == 0) continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            cur_id = "";
            cur_sub = "";
            if (std.mem.startsWith(u8, line, "[[")) continue;
            const sec = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            const parts = try splitTomlSectionPath(a, sec);
            if (parts.len >= 2 and std.mem.eql(u8, parts[0], "mcp_servers")) {
                cur_id = parts[1];
                if (parts.len >= 3) cur_sub = parts[2];
                if (!map.contains(cur_id)) {
                    try map.put(a, cur_id, .{ .cfg = .{
                        .id = cur_id,
                        .name = cur_id,
                        .transport = "stdio",
                        .origin = origin,
                        .source_path = path,
                        .enabled = true,
                    } });
                }
            }
            continue;
        }
        if (cur_id.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k_raw = std.mem.trim(u8, line[0..eq], " \t");
        const key = unquoteTomlString(a, k_raw) orelse k_raw;
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const b = map.getPtr(cur_id) orelse continue;
        if (std.mem.eql(u8, cur_sub, "env")) {
            if (unquoteTomlString(a, val)) |s| try b.env.append(a, .{ .key = try a.dupe(u8, key), .val = s });
        } else if (std.mem.eql(u8, cur_sub, "http_headers")) {
            if (unquoteTomlString(a, val)) |s| try b.headers.append(a, .{ .key = try a.dupe(u8, key), .val = s });
        } else if (cur_sub.len == 0) {
            if (std.mem.eql(u8, key, "command")) {
                if (unquoteTomlString(a, val)) |s| {
                    b.cfg.command = s;
                    b.cfg.transport = "stdio";
                }
            } else if (std.mem.eql(u8, key, "args")) {
                if (parseTomlStringArray(a, val)) |arr| b.cfg.args = arr;
            } else if (std.mem.eql(u8, key, "cwd")) {
                if (unquoteTomlString(a, val)) |s| b.cfg.cwd = s;
            } else if (std.mem.eql(u8, key, "url")) {
                if (unquoteTomlString(a, val)) |s| {
                    b.cfg.url = s;
                    b.cfg.transport = "http";
                }
            } else if (std.mem.eql(u8, key, "bearer_token_env_var")) {
                if (unquoteTomlString(a, val)) |s| b.cfg.bearer_token_env = s;
            } else if (std.mem.eql(u8, key, "enabled")) {
                if (std.mem.eql(u8, val, "true")) b.cfg.enabled = true else if (std.mem.eql(u8, val, "false")) b.cfg.enabled = false;
            } else if (std.mem.eql(u8, key, "startup_timeout_sec")) {
                if (std.fmt.parseInt(i64, val, 10)) |n| b.cfg.startup_timeout_sec = n else |_| {}
            } else if (std.mem.eql(u8, key, "tool_timeout_sec")) {
                if (std.fmt.parseInt(i64, val, 10)) |n| b.cfg.tool_timeout_sec = n else |_| {}
            }
        }
    }

    var out: std.ArrayList(MCPServerConfig) = .empty;
    for (map.values()) |*b| {
        if (b.cfg.command.len == 0 and b.cfg.url.len == 0) continue;
        b.cfg.env = b.env.items;
        b.cfg.headers = b.headers.items;
        try out.append(a, b.cfg);
    }
    return out.items;
}

pub fn discoverVisibleMcps(a: Allocator, settings: *const ExtensionSettings, home: []const u8, worktree: []const u8) ![]MCPItem {
    var out: std.ArrayList(MCPItem) = .empty;
    var seen_id: std.StringHashMapUnmanaged(void) = .empty;

    for (settings.mcp_servers.items) |srv| {
        const low = try toLowerAlloc(a, std.mem.trim(u8, srv.id, " \t"));
        if (low.len == 0 or isReservedMCPID(low) or seen_id.contains(low)) continue;
        try seen_id.put(a, low, {});
        try out.append(a, .{
            .key = try std.fmt.allocPrint(a, "managed-mcp:{s}", .{low}),
            .config = srv,
        });
    }

    const addDisc = struct {
        fn run(alloc: Allocator, st: *const ExtensionSettings, list: *std.ArrayList(MCPItem), seen: *std.StringHashMapUnmanaged(void), cfg_in: MCPServerConfig) !void {
            const low = try toLowerAlloc(alloc, std.mem.trim(u8, cfg_in.id, " \t"));
            if (low.len == 0 or isReservedMCPID(low) or seen.contains(low)) return;
            try seen.put(alloc, low, {});
            const prefix = if (eqlIgnoreCase(cfg_in.origin, "project-agents")) "project-mcp:" else "shared-mcp:";
            const key = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, low });
            const ov = st.shared_mcp_overrides.get(key) orelse ExtensionOverride{};
            var cfg = cfg_in;
            cfg.enabled = !ov.disabled;
            cfg.runtimes = ov.runtimes;
            try list.append(alloc, .{ .key = key, .config = cfg });
        }
    }.run;

    for (try existingAgentsRoots(a, worktree)) |root| {
        for ([_][]const u8{ "mcp.json", "mcp_config.json" }) |fname| {
            const p = try std.fs.path.join(a, &.{ root, fname });
            for (try parseJsonMcpFile(a, p, "project-agents")) |cfg| try addDisc(a, settings, &out, &seen_id, cfg);
        }
    }
    for (try existingAgentsRoots(a, home)) |root| {
        for ([_][]const u8{ "mcp.json", "mcp_config.json" }) |fname| {
            const p = try std.fs.path.join(a, &.{ root, fname });
            for (try parseJsonMcpFile(a, p, "shared-agents")) |cfg| try addDisc(a, settings, &out, &seen_id, cfg);
        }
    }

    std.mem.sort(MCPItem, out.items, {}, struct {
        fn less(_: void, x: MCPItem, y: MCPItem) bool {
            const rx = originRank(x.config.origin);
            const ry = originRank(y.config.origin);
            if (rx != ry) return rx < ry;
            return lessIgnoreCase(x.config.id, y.config.id);
        }
    }.less);
    return out.items;
}

// ── Hooks Parser & Scanners ──────────────────────────────────────────────────

fn fileDisablesAllHooks(a: Allocator, raw: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return false;
    if (parsed.value != .object) return false;
    return jsonBool(parsed.value.object, "disableAllHooks", false);
}

fn expandPluginVars(a: Allocator, s: []const u8, plugin_root: []const u8) ![]const u8 {
    if (plugin_root.len == 0 or std.mem.indexOf(u8, s, "PLUGIN_ROOT") == null) return s;
    const step1 = try std.mem.replaceOwned(u8, a, s, "${CLAUDE_PLUGIN_ROOT}", plugin_root);
    return try std.mem.replaceOwned(u8, a, step1, "${PLUGIN_ROOT}", plugin_root);
}

fn parseHooksJson(a: Allocator, raw: []const u8, origin: []const u8, source_path: []const u8, plugin_root: []const u8) ![]HookConfig {
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return &.{};
    if (parsed.value != .object) return &.{};
    const top = parsed.value.object;

    var out: std.ArrayList(HookConfig) = .empty;
    var seq: usize = 0;

    const Appender = struct {
        fn appendEventGroups(
            alloc: Allocator,
            list: *std.ArrayList(HookConfig),
            seq_ptr: *usize,
            orig: []const u8,
            src_path: []const u8,
            plug_root: []const u8,
            group_name: []const u8,
            enabled: bool,
            ev_raw: []const u8,
            val: std.json.Value,
        ) !void {
            const ev = normalizeHookEvent(ev_raw);
            if (ev.len == 0 or val != .array) return;
            for (val.array.items) |gval| {
                if (gval != .object) continue;
                const g = gval.object;
                const matcher = std.mem.trim(u8, jsonString(g, "matcher"), " \t\r\n");
                const mode: []const u8 = if (eqlIgnoreCase(orig, "shared-agents") or eqlIgnoreCase(orig, "project-agents") or eqlIgnoreCase(orig, "kephal"))
                    "unified"
                else
                    "native";

                if (g.get("hooks")) |h_arr| if (h_arr == .array and h_arr.array.items.len > 0) {
                    for (h_arr.array.items) |hval| {
                        if (hval != .object) continue;
                        const ho = hval.object;
                        const htype = jsonString(ho, "type");
                        if (htype.len > 0 and !eqlIgnoreCase(htype, "command")) continue;
                        const cmd_raw = std.mem.trim(u8, jsonString(ho, "command"), " \t\r\n");
                        if (cmd_raw.len == 0) continue;
                        const cmd = try expandPluginVars(alloc, cmd_raw, plug_root);
                        seq_ptr.* += 1;
                        const base_name = if (group_name.len > 0) group_name else ev;
                        const id = try slugifyAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}-{s}-{d}", .{ base_name, ev, seq_ptr.* }));
                        try list.append(alloc, .{
                            .id = id,
                            .name = try alloc.dupe(u8, base_name),
                            .event = ev,
                            .matcher = try alloc.dupe(u8, matcher),
                            .command = cmd,
                            .cwd = plug_root,
                            .timeout_sec = jsonInt(ho, "timeout", 0),
                            .mode = mode,
                            .origin = orig,
                            .source_path = src_path,
                            .enabled = enabled,
                        });
                    }
                    continue;
                };

                // Flat handler object (AGY style).
                const flat_type = jsonString(g, "type");
                if (flat_type.len > 0 and !eqlIgnoreCase(flat_type, "command")) continue;
                const flat_cmd = std.mem.trim(u8, jsonString(g, "command"), " \t\r\n");
                if (flat_cmd.len == 0) continue;
                const cmd = try expandPluginVars(alloc, flat_cmd, plug_root);
                seq_ptr.* += 1;
                const base_name = if (group_name.len > 0) group_name else ev;
                const id = try slugifyAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}-{s}-{d}", .{ base_name, ev, seq_ptr.* }));
                try list.append(alloc, .{
                    .id = id,
                    .name = try alloc.dupe(u8, base_name),
                    .event = ev,
                    .matcher = try alloc.dupe(u8, matcher),
                    .command = cmd,
                    .cwd = plug_root,
                    .timeout_sec = jsonInt(g, "timeout", 0),
                    .mode = mode,
                    .origin = orig,
                    .source_path = src_path,
                    .enabled = enabled,
                });
            }
        }
    };

    // Format 1: Claude / Codex {"hooks": {"<Event>": [...]}}
    if (top.get("hooks")) |hb| if (hb == .object) {
        var ev_keys: std.ArrayList([]const u8) = .empty;
        var it = hb.object.iterator();
        while (it.next()) |e| try ev_keys.append(a, e.key_ptr.*);
        std.mem.sort([]const u8, ev_keys.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        for (ev_keys.items) |ev_name| {
            const val = hb.object.get(ev_name) orelse continue;
            try Appender.appendEventGroups(a, &out, &seq, origin, source_path, plugin_root, "", true, ev_name, val);
        }
        return out.items;
    };

    // Format 2: AGY {"hook-name": {"enabled": true, "PreToolUse": [...]}}
    var names: std.ArrayList([]const u8) = .empty;
    var it = top.iterator();
    while (it.next()) |e| try names.append(a, e.key_ptr.*);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    for (names.items) |name| {
        const spec_val = top.get(name) orelse continue;
        if (spec_val != .object) continue;
        const spec = spec_val.object;
        const enabled = jsonBool(spec, "enabled", true);
        var ev_keys: std.ArrayList([]const u8) = .empty;
        var sit = spec.iterator();
        while (sit.next()) |se| try ev_keys.append(a, se.key_ptr.*);
        std.mem.sort([]const u8, ev_keys.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        for (ev_keys.items) |ev_name| {
            if (std.mem.eql(u8, ev_name, "enabled")) continue;
            const ev_val = spec.get(ev_name) orelse continue;
            try Appender.appendEventGroups(a, &out, &seq, origin, source_path, plugin_root, name, enabled, ev_name, ev_val);
        }
    }
    return out.items;
}

fn parseHooksJsonFile(a: Allocator, path: []const u8, origin: []const u8, plugin_root: []const u8) ![]HookConfig {
    const raw = readFileOpt(a, path, max_config_bytes) orelse return &.{};
    return parseHooksJson(a, raw, origin, path, plugin_root);
}

fn hookSignature(a: Allocator, hk: HookConfig) ![]const u8 {
    return try std.fmt.allocPrint(a, "{s}\x00{s}\x00{s}", .{
        normalizeHookEvent(hk.event),
        std.mem.trim(u8, hk.matcher, " \t"),
        std.mem.trim(u8, hk.command, " \t"),
    });
}

fn hookScopeAllows(a: Allocator, hk: HookConfig, project_path: []const u8, worktree: []const u8) bool {
    const scope = canonicalDirKey(a, hk.project_path);
    if (scope.len == 0) return true;
    for ([_][]const u8{ project_path, worktree }) |cand| {
        const k = canonicalDirKey(a, cand);
        if (k.len > 0 and std.mem.eql(u8, k, scope)) return true;
    }
    return false;
}

pub fn discoverVisibleHooks(a: Allocator, settings: *const ExtensionSettings, home: []const u8, worktree: []const u8) ![]HookItem {
    var out: std.ArrayList(HookItem) = .empty;
    var seen_key: std.StringHashMapUnmanaged(void) = .empty;

    for (settings.hooks.items) |hk| {
        const key = try std.fmt.allocPrint(a, "managed-hook:{s}", .{try toLowerAlloc(a, std.mem.trim(u8, hk.id, " \t"))});
        if (seen_key.contains(key)) continue;
        try seen_key.put(a, key, {});
        try out.append(a, .{ .key = key, .config = hk });
    }

    const addShared = struct {
        fn run(alloc: Allocator, st: *const ExtensionSettings, list: *std.ArrayList(HookItem), seen: *std.StringHashMapUnmanaged(void), path: []const u8, origin: []const u8) !void {
            for (try parseHooksJsonFile(alloc, path, origin, "")) |hk_in| {
                const prefix = if (eqlIgnoreCase(origin, "project-agents")) "project-hook:" else "shared-hook:";
                const key = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, try toLowerAlloc(alloc, hk_in.id) });
                if (seen.contains(key)) continue;
                try seen.put(alloc, key, {});
                const ov = st.shared_hook_overrides.get(key) orelse ExtensionOverride{};
                var hk = hk_in;
                hk.enabled = hk.enabled and !ov.disabled;
                hk.runtimes = ov.runtimes;
                try list.append(alloc, .{ .key = key, .config = hk });
            }
        }
    }.run;

    for (try existingAgentsRoots(a, worktree)) |root| {
        try addShared(a, settings, &out, &seen_key, try std.fs.path.join(a, &.{ root, "hooks.json" }), "project-agents");
    }

    // Project-native hooks (read-only)
    if (worktree.len > 0 and settings.project_native_hooks) {
        const proj_files = [_]struct { rt: []const u8, origin: []const u8, rel: []const u8 }{
            .{ .rt = "claude", .origin = "project-claude", .rel = ".claude/settings.json" },
            .{ .rt = "claude", .origin = "project-claude", .rel = ".claude/settings.local.json" },
            .{ .rt = "codex", .origin = "project-codex", .rel = ".codex/hooks.json" },
            .{ .rt = "dim", .origin = "project-dim", .rel = ".dimcode/hooks.json" },
        };
        for (proj_files) |pf| {
            const path = try std.fs.path.join(a, &.{ worktree, pf.rel });
            const raw = readFileOpt(a, path, max_config_bytes) orelse continue;
            if (fileDisablesAllHooks(a, raw)) continue;
            for (try parseHooksJson(a, raw, pf.origin, path, "")) |hk_in| {
                var hk = hk_in;
                const base = std.fs.path.basename(pf.rel);
                hk.id = try slugifyAlloc(a, try std.fmt.allocPrint(a, "{s}-{s}", .{ base, hk.id }));
                hk.name = try std.fmt.allocPrint(a, "{s} · {s}", .{ hk.event, pf.rel });
                hk.mode = "unified";
                const rt_slice = try a.alloc([]const u8, 1);
                rt_slice[0] = pf.rt;
                hk.runtimes = rt_slice;
                const key = try std.fmt.allocPrint(a, "project-native-hook:{s}:{s}", .{ pf.origin, try toLowerAlloc(a, hk.id) });
                if (seen_key.contains(key)) continue;
                try seen_key.put(a, key, {});
                if (settings.shared_hook_overrides.get(key)) |ov| {
                    if (ov.disabled) hk.enabled = false;
                }
                try out.append(a, .{ .key = key, .config = hk });
            }
        }
    }

    for (try existingAgentsRoots(a, home)) |root| {
        try addShared(a, settings, &out, &seen_key, try std.fs.path.join(a, &.{ root, "hooks.json" }), "shared-agents");
    }

    std.mem.sort(HookItem, out.items, {}, struct {
        fn less(_: void, x: HookItem, y: HookItem) bool {
            const rx = originRank(x.config.origin);
            const ry = originRank(y.config.origin);
            if (rx != ry) return rx < ry;
            const eo = std.mem.order(u8, x.config.event, y.config.event);
            if (eo != .eq) return eo == .lt;
            return lessIgnoreCase(x.config.name, y.config.name);
        }
    }.less);
    return out.items;
}

// ── Read-Only Plugin Metadata Inspector (Zero JS Execution) ──────────────────

fn dirHasEntries(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    const first = it.next(io) catch return false;
    return first != null;
}

pub fn isPiExtensionFile(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return eqlIgnoreCase(ext, ".ts") or eqlIgnoreCase(ext, ".js") or eqlIgnoreCase(ext, ".mjs");
}

pub fn inspectPluginPath(a: Allocator, path: []const u8, origin: []const u8) !?UnpackedPlugin {
    const clean = std.mem.trim(u8, path, " \t\r\n");
    if (clean.len == 0) return null;
    const io = getIo();
    if (!isDirPath(io, clean)) {
        if (!isFilePath(io, clean) or !isPiExtensionFile(clean)) return null;
        const base = std.fs.path.basename(clean);
        const ext = std.fs.path.extension(base);
        const name = base[0 .. base.len - ext.len];
        const id = try slugifyAlloc(a, name);
        const pi_extra = try a.alloc([]const u8, 1);
        pi_extra[0] = "extensions";
        return .{
            .item = .{
                .id = id,
                .name = try a.dupe(u8, name),
                .path = try a.dupe(u8, clean),
                .format = "pi",
                .origin = origin,
                .enabled = true,
                .pi_native_extra = pi_extra,
            },
        };
    }

    var format: []const u8 = "";
    var found_man = false;
    var man_name: []const u8 = "";
    var man_version: []const u8 = "";
    var man_desc: []const u8 = "";
    var man_mcps: []MCPServerConfig = &.{};
    var has_cmd_json = false;
    var has_agents_json = false;
    var has_lsp_json = false;
    var has_styles_json = false;

    const candidates = [_]struct { rel: []const u8, fmt: []const u8 }{
        .{ .rel = ".claude-plugin/plugin.json", .fmt = "claude" },
        .{ .rel = ".codex-plugin/plugin.json", .fmt = "codex" },
        .{ .rel = "plugin.json", .fmt = "agy" },
    };
    for (candidates) |cand| {
        const mpath = try std.fs.path.join(a, &.{ clean, cand.rel });
        const raw = readFileOpt(a, mpath, max_config_bytes) orelse continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch continue;
        if (parsed.value != .object) continue;
        const o = parsed.value.object;
        format = cand.fmt;
        found_man = true;
        man_name = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "name"), " \t\r\n"));
        man_version = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "version"), " \t\r\n"));
        man_desc = try a.dupe(u8, std.mem.trim(u8, jsonString(o, "description"), " \t\r\n"));
        if (o.get("mcpServers")) |ms| if (ms == .object) {
            const sub_json = std.json.Stringify.valueAlloc(a, ms, .{}) catch "";
            if (sub_json.len > 0) {
                const wrapped = try std.fmt.allocPrint(a, "{{\"mcpServers\":{s}}}", .{sub_json});
                man_mcps = try parseMcpJsonSnippet(a, wrapped, origin, mpath);
            }
        };
        if (o.get("commands")) |v| if (v != .null) {
            has_cmd_json = true;
        };
        if (o.get("agents")) |v| if (v != .null) {
            has_agents_json = true;
        };
        if (o.get("lspServers")) |v| if (v != .null) {
            has_lsp_json = true;
        };
        if (o.get("outputStyles")) |v| if (v != .null) {
            has_styles_json = true;
        };
        break;
    }

    // Check package.json for Pi package conventions (read-only).
    var is_pi = false;
    var pi_extra: std.ArrayList([]const u8) = .empty;
    var pi_skill_roots: std.ArrayList([]const u8) = .empty;
    if (!found_man) {
        const pkg_path = try std.fs.path.join(a, &.{ clean, "package.json" });
        if (readFileOpt(a, pkg_path, max_config_bytes)) |raw| {
            if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
                if (parsed.value == .object) {
                    const po = parsed.value.object;
                    if (po.get("pi")) |pi_val| if (pi_val == .object) {
                        is_pi = true;
                        if (man_name.len == 0) man_name = try a.dupe(u8, std.mem.trim(u8, jsonString(po, "name"), " \t\r\n"));
                        if (man_version.len == 0) man_version = try a.dupe(u8, std.mem.trim(u8, jsonString(po, "version"), " \t\r\n"));
                        if (man_desc.len == 0) man_desc = try a.dupe(u8, std.mem.trim(u8, jsonString(po, "description"), " \t\r\n"));
                        if (pi_val.object.get("skills")) |skv| if (skv == .array) {
                            for (skv.array.items) |sv| if (sv == .string and sv.string.len > 0) {
                                try pi_skill_roots.append(a, try std.fs.path.join(a, &.{ clean, sv.string }));
                            };
                        };
                        if (pi_val.object.get("extensions") != null) try pi_extra.append(a, "extensions");
                    };
                }
            } else |_| {}
        }
        if (dirHasEntries(io, try std.fs.path.join(a, &.{ clean, "extensions" }))) {
            is_pi = true;
            if (pi_extra.items.len == 0) try pi_extra.append(a, "extensions");
        }
    }

    // Unpack skills under <root>/skills/* and pi.skills roots
    var raw_skills: std.ArrayList(RawSkillEntry) = .empty;
    var seen_skill_dir: std.StringHashMapUnmanaged(void) = .empty;
    for (try scanSkillRoot(a, try std.fs.path.join(a, &.{ clean, "skills" }), origin)) |sk| {
        const ck = canonicalDirKey(a, sk.dir);
        if (ck.len > 0) try seen_skill_dir.put(a, ck, {});
        try raw_skills.append(a, sk);
    }
    for (pi_skill_roots.items) |sr| {
        for (try scanSkillRoot(a, sr, origin)) |sk| {
            const ck = canonicalDirKey(a, sk.dir);
            if (ck.len > 0 and seen_skill_dir.contains(ck)) continue;
            if (ck.len > 0) try seen_skill_dir.put(a, ck, {});
            try raw_skills.append(a, sk);
        }
    }

    // Unpack MCPs
    var raw_mcps: std.ArrayList(MCPServerConfig) = .empty;
    var seen_mcp: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const u8{ ".mcp.json", "mcp.json", "mcp_config.json", "" }) |fname| {
        const list = if (fname.len > 0)
            try parseJsonMcpFile(a, try std.fs.path.join(a, &.{ clean, fname }), origin)
        else
            man_mcps;
        for (list) |srv_in| {
            const low = try toLowerAlloc(a, std.mem.trim(u8, srv_in.id, " \t"));
            if (low.len == 0 or isReservedMCPID(low) or seen_mcp.contains(low)) continue;
            try seen_mcp.put(a, low, {});
            var srv = srv_in;
            srv.command = try expandPluginVars(a, srv.command, clean);
            srv.cwd = try expandPluginVars(a, srv.cwd, clean);
            try raw_mcps.append(a, srv);
        }
    }

    // Unpack Hooks under <root>/hooks/hooks.json or <root>/hooks.json
    var raw_hooks: std.ArrayList(HookConfig) = .empty;
    for ([_][]const u8{ "hooks/hooks.json", "hooks.json" }) |rel| {
        const parsed = try parseHooksJsonFile(a, try std.fs.path.join(a, &.{ clean, rel }), origin, clean);
        if (parsed.len > 0) {
            try raw_hooks.appendSlice(a, parsed);
            break;
        }
    }

    var claude_extra: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, format, "claude")) {
        if (dirHasEntries(io, try std.fs.path.join(a, &.{ clean, "commands" })) or has_cmd_json) try claude_extra.append(a, "commands");
        if (dirHasEntries(io, try std.fs.path.join(a, &.{ clean, "agents" })) or has_agents_json) try claude_extra.append(a, "agents");
        if (isFilePath(io, try std.fs.path.join(a, &.{ clean, ".lsp.json" })) or has_lsp_json) try claude_extra.append(a, "lsp");
        if (has_styles_json) try claude_extra.append(a, "outputStyles");
    }

    if (!found_man and !is_pi and raw_skills.items.len == 0 and raw_mcps.items.len == 0 and raw_hooks.items.len == 0) {
        return null;
    }
    if (format.len == 0) {
        format = if (is_pi) "pi" else "generic";
    }
    const base_name = std.fs.path.basename(clean);
    const display_name = if (man_name.len > 0) man_name else try a.dupe(u8, base_name);
    const plugin_id = try slugifyAlloc(a, display_name);

    var skills: std.ArrayList(SkillItem) = .empty;
    var skill_names: std.ArrayList([]const u8) = .empty;
    for (raw_skills.items) |sk| {
        try skills.append(a, .{
            .key = try std.fmt.allocPrint(a, "plugin:{s}:skill:{s}", .{ plugin_id, try toLowerAlloc(a, sk.slug) }),
            .name = sk.name,
            .description = sk.description,
            .path = sk.dir,
            .skill_file = sk.skill_file,
            .origin = origin,
            .plugin_id = plugin_id,
            .enabled = true,
            .read_only = true,
            .editable = false,
        });
        try skill_names.append(a, sk.name);
    }

    var mcps: std.ArrayList(MCPItem) = .empty;
    var mcp_ids: std.ArrayList([]const u8) = .empty;
    for (raw_mcps.items) |m| {
        try mcps.append(a, .{
            .key = try std.fmt.allocPrint(a, "plugin:{s}:mcp:{s}", .{ plugin_id, try toLowerAlloc(a, m.id) }),
            .config = m,
            .plugin_id = plugin_id,
            .read_only = true,
        });
        try mcp_ids.append(a, m.id);
    }

    var hooks: std.ArrayList(HookItem) = .empty;
    var hook_events: std.ArrayList([]const u8) = .empty;
    var seen_ev: std.StringHashMapUnmanaged(void) = .empty;
    for (raw_hooks.items) |h| {
        try hooks.append(a, .{
            .key = try std.fmt.allocPrint(a, "plugin:{s}:hook:{s}", .{ plugin_id, try toLowerAlloc(a, h.id) }),
            .config = h,
            .plugin_id = plugin_id,
            .read_only = true,
        });
        if (!seen_ev.contains(h.event)) {
            try seen_ev.put(a, h.event, {});
            try hook_events.append(a, h.event);
        }
    }

    return .{
        .item = .{
            .id = plugin_id,
            .name = display_name,
            .version = man_version,
            .description = man_desc,
            .path = try a.dupe(u8, clean),
            .format = format,
            .origin = origin,
            .enabled = true,
            .skill_names = skill_names.items,
            .mcp_ids = mcp_ids.items,
            .hook_events = hook_events.items,
            .claude_native_extra = claude_extra.items,
            .pi_native_extra = pi_extra.items,
        },
        .skills = skills.items,
        .mcps = mcps.items,
        .hooks = hooks.items,
    };
}

pub fn discoverVisiblePlugins(a: Allocator, settings: *const ExtensionSettings, home: []const u8, worktree: []const u8) ![]UnpackedPlugin {
    var out: std.ArrayList(UnpackedPlugin) = .empty;
    var seen_key: std.StringHashMapUnmanaged(void) = .empty;
    var seen_canon: std.StringHashMapUnmanaged(void) = .empty;
    const io = getIo();

    const scanDir = struct {
        fn run(alloc: Allocator, io_in: std.Io, st: *const ExtensionSettings, list: *std.ArrayList(UnpackedPlugin), sk: *std.StringHashMapUnmanaged(void), sc: *std.StringHashMapUnmanaged(void), plugins_dir: []const u8, origin: []const u8) !void {
            var dir = std.Io.Dir.cwd().openDir(io_in, plugins_dir, .{ .iterate = true }) catch return;
            defer dir.close(io_in);
            var it = dir.iterate();
            while (try it.next(io_in)) |entry| {
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                const full = try std.fs.path.join(alloc, &.{ plugins_dir, entry.name });
                if (!isDirPath(io_in, full)) continue;
                var up = (try inspectPluginPath(alloc, full, origin)) orelse continue;
                const prefix = if (eqlIgnoreCase(origin, "project-agents")) "project-plugin:" else "shared-plugin:";
                const key = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, try toLowerAlloc(alloc, up.item.id) });
                if (sk.contains(key)) continue;
                const canon = canonicalDirKey(alloc, up.item.path);
                if (canon.len > 0) {
                    if (sc.contains(canon)) continue;
                    try sc.put(alloc, canon, {});
                }
                try sk.put(alloc, key, {});
                const ov = st.shared_plugin_overrides.get(key) orelse ExtensionOverride{};
                up.item.key = key;
                up.item.enabled = !ov.disabled;
                up.item.runtimes = ov.runtimes;
                try list.append(alloc, up);
            }
        }
    }.run;

    for (try existingAgentsRoots(a, worktree)) |root| {
        try scanDir(a, io, settings, &out, &seen_key, &seen_canon, try std.fs.path.join(a, &.{ root, "plugins" }), "project-agents");
    }
    for (try existingAgentsRoots(a, home)) |root| {
        try scanDir(a, io, settings, &out, &seen_key, &seen_canon, try std.fs.path.join(a, &.{ root, "plugins" }), "shared-agents");
    }

    for (settings.managed_plugins.items) |pl| {
        const origin = if (pl.origin.len > 0) pl.origin else "kephal";
        var up = (try inspectPluginPath(a, pl.path, origin)) orelse UnpackedPlugin{
            .item = .{
                .id = pl.id,
                .name = pl.name,
                .version = pl.version,
                .description = pl.description,
                .path = pl.path,
                .source = pl.source,
                .format = pl.format,
                .origin = origin,
            },
        };
        const key = try std.fmt.allocPrint(a, "managed-plugin:{s}", .{try toLowerAlloc(a, pl.id)});
        if (seen_key.contains(key)) continue;
        try seen_key.put(a, key, {});
        up.item.key = key;
        up.item.id = pl.id;
        if (pl.name.len > 0) up.item.name = pl.name;
        if (pl.source.len > 0) up.item.source = pl.source;
        up.item.enabled = pl.enabled;
        up.item.runtimes = pl.runtimes;
        try out.append(a, up);
    }

    std.mem.sort(UnpackedPlugin, out.items, {}, struct {
        fn less(_: void, x: UnpackedPlugin, y: UnpackedPlugin) bool {
            const rx = originRank(x.item.origin);
            const ry = originRank(y.item.origin);
            if (rx != ry) return rx < ry;
            return lessIgnoreCase(x.item.name, y.item.name);
        }
    }.less);
    return out.items;
}

// ── Read-Only Host Candidate Scanners & Host-Live Follow ─────────────────────

fn scanHostMcpConfigs(a: Allocator, home: []const u8) ![]MCPServerConfig {
    var out: std.ArrayList(MCPServerConfig) = .empty;
    if (home.len == 0) return &.{};
    try out.appendSlice(a, try readClaudeJsonMcps(a, try std.fs.path.join(a, &.{ home, ".claude.json" })));
    try out.appendSlice(a, try parseJsonMcpFile(a, try std.fs.path.join(a, &.{ home, ".claude", "settings.json" }), "host-claude"));
    try out.appendSlice(a, try parseCodexTomlMcps(a, try std.fs.path.join(a, &.{ home, ".codex", "config.toml" }), "host-codex"));
    try out.appendSlice(a, try parseJsonMcpFile(a, try std.fs.path.join(a, &.{ home, ".gemini", "config", "mcp_config.json" }), "host-agy"));
    try out.appendSlice(a, try parseJsonMcpFile(a, try std.fs.path.join(a, &.{ home, ".pi", "agent", "mcp.json" }), "host-pi"));
    return out.items;
}

fn scanHostHookConfigs(a: Allocator, home: []const u8) !struct { items: []HostHookCandidate, disabled_files: std.StringHashMapUnmanaged(void) } {
    var out: std.ArrayList(HostHookCandidate) = .empty;
    var disabled_files: std.StringHashMapUnmanaged(void) = .empty;
    if (home.len == 0) return .{ .items = &.{}, .disabled_files = disabled_files };

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const files = [_]struct { rt: []const u8, origin: []const u8, rel: []const u8 }{
        .{ .rt = "claude", .origin = "host-claude", .rel = ".claude/settings.json" },
        .{ .rt = "codex", .origin = "host-codex", .rel = ".codex/hooks.json" },
        .{ .rt = "agy", .origin = "host-agy", .rel = ".gemini/config/hooks.json" },
        .{ .rt = "dim", .origin = "host-dim", .rel = ".dimcode/hooks.json" },
    };
    for (files) |f| {
        const path = try std.fs.path.join(a, &.{ home, f.rel });
        const raw = readFileOpt(a, path, max_config_bytes) orelse continue;
        if (fileDisablesAllHooks(a, raw)) try disabled_files.put(a, path, {});
        for (try parseHooksJson(a, raw, f.origin, path, "")) |hk_in| {
            var hk = hk_in;
            const rts = try a.alloc([]const u8, 1);
            rts[0] = f.rt;
            hk.runtimes = rts;
            const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ f.origin, try toLowerAlloc(a, hk.id) });
            if (seen.contains(key)) continue;
            try seen.put(a, key, {});
            try out.append(a, .{ .key = key, .config = hk });
        }
    }
    return .{ .items = out.items, .disabled_files = disabled_files };
}

fn claudeInstalledPlugins(a: Allocator, home: []const u8) !std.StringArrayHashMapUnmanaged([]const u8) {
    var out: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    if (home.len == 0) return out;
    const path = try std.fs.path.join(a, &.{ home, ".claude", "plugins", "installed_plugins.json" });
    const raw = readFileOpt(a, path, max_config_bytes) orelse return out;
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return out;
    if (parsed.value != .object) return out;
    const plugins_val = parsed.value.object.get("plugins") orelse return out;
    if (plugins_val != .object) return out;

    var it = plugins_val.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .array) continue;
        const arr = e.value_ptr.array.items;
        var idx: usize = arr.len;
        while (idx > 0) {
            idx -= 1;
            if (arr[idx] != .object) continue;
            const ip = std.mem.trim(u8, jsonString(arr[idx].object, "installPath"), " \t\r\n");
            if (ip.len > 0) {
                try out.put(a, try a.dupe(u8, e.key_ptr.*), try a.dupe(u8, ip));
                break;
            }
        }
    }
    return out;
}

fn claudeEnabledPlugins(a: Allocator, home: []const u8, installed: *const std.StringArrayHashMapUnmanaged([]const u8)) !struct { enabled: std.StringHashMapUnmanaged([]const u8), missing: [][]const u8 } {
    var enabled: std.StringHashMapUnmanaged([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    if (home.len == 0) return .{ .enabled = enabled, .missing = &.{} };

    const path = try std.fs.path.join(a, &.{ home, ".claude", "settings.json" });
    const raw = readFileOpt(a, path, max_config_bytes) orelse return .{ .enabled = enabled, .missing = &.{} };
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return .{ .enabled = enabled, .missing = &.{} };
    if (parsed.value != .object) return .{ .enabled = enabled, .missing = &.{} };
    const ep = parsed.value.object.get("enabledPlugins") orelse return .{ .enabled = enabled, .missing = &.{} };
    if (ep != .object) return .{ .enabled = enabled, .missing = &.{} };

    var names: std.ArrayList([]const u8) = .empty;
    var it = ep.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == .bool and e.value_ptr.bool) try names.append(a, try a.dupe(u8, e.key_ptr.*));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);

    for (names.items) |name| {
        const ip = installed.get(name) orelse {
            try missing.append(a, name);
            continue;
        };
        const canon = canonicalDirKey(a, ip);
        if (canon.len > 0) try enabled.put(a, canon, name);
    }
    return .{ .enabled = enabled, .missing = missing.items };
}

fn scanHostSkillsAndMcps(a: Allocator, home: []const u8, visible_skills: []const SkillItem, visible_mcps: []const MCPItem) !struct { skills: []HostSkillCandidate, mcps: []HostMCPCandidate } {
    if (home.len == 0) return .{ .skills = &.{}, .mcps = &.{} };

    var known_skill_names: std.StringHashMapUnmanaged(void) = .empty;
    var known_skill_paths: std.StringHashMapUnmanaged(void) = .empty;
    for (visible_skills) |sk| {
        try known_skill_names.put(a, try toLowerAlloc(a, std.mem.trim(u8, sk.name, " \t")), {});
        const c = canonicalDirKey(a, sk.path);
        if (c.len > 0) try known_skill_paths.put(a, c, {});
    }
    var known_mcp_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (visible_mcps) |m| {
        try known_mcp_ids.put(a, try toLowerAlloc(a, std.mem.trim(u8, m.config.id, " \t")), {});
    }

    var host_skills: std.ArrayList(HostSkillCandidate) = .empty;
    var seen_skill: std.StringHashMapUnmanaged(void) = .empty;
    const skill_sources = [_]struct { parts: []const []const u8, origin: []const u8 }{
        .{ .parts = &.{ ".claude", "skills" }, .origin = "host-claude" },
        .{ .parts = &.{ ".codex", "skills" }, .origin = "host-codex" },
        .{ .parts = &.{ ".gemini", "config", "skills" }, .origin = "host-agy" },
        .{ .parts = &.{ ".gemini", "antigravity-cli", "skills" }, .origin = "host-agy" },
        .{ .parts = &.{ ".pi", "agent", "skills" }, .origin = "host-pi" },
    };
    for (skill_sources) |src| {
        var join_parts: [4][]const u8 = undefined;
        join_parts[0] = home;
        for (src.parts, 0..) |pt, i| join_parts[i + 1] = pt;
        const dir = try std.fs.path.join(a, join_parts[0 .. 1 + src.parts.len]);
        for (try scanSkillRoot(a, dir, src.origin)) |e| {
            const canon = canonicalDirKey(a, e.dir);
            if (canon.len > 0 and known_skill_paths.contains(canon)) continue;
            const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ src.origin, try toLowerAlloc(a, e.slug) });
            if (seen_skill.contains(key)) continue;
            try seen_skill.put(a, key, {});
            const low_name = try toLowerAlloc(a, std.mem.trim(u8, e.name, " \t"));
            try host_skills.append(a, .{
                .key = key,
                .name = e.name,
                .description = e.description,
                .path = e.dir,
                .origin = src.origin,
                .imported = known_skill_names.contains(low_name),
            });
        }
    }
    std.mem.sort(HostSkillCandidate, host_skills.items, {}, struct {
        fn less(_: void, x: HostSkillCandidate, y: HostSkillCandidate) bool {
            const oo = std.mem.order(u8, x.origin, y.origin);
            if (oo != .eq) return oo == .lt;
            return lessIgnoreCase(x.name, y.name);
        }
    }.less);

    var host_mcps: std.ArrayList(HostMCPCandidate) = .empty;
    var seen_mcp: std.StringHashMapUnmanaged(void) = .empty;
    for (try scanHostMcpConfigs(a, home)) |cfg| {
        const low = try toLowerAlloc(a, std.mem.trim(u8, cfg.id, " \t"));
        if (low.len == 0 or isReservedMCPID(low)) continue;
        const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ cfg.origin, low });
        if (seen_mcp.contains(key)) continue;
        try seen_mcp.put(a, key, {});
        try host_mcps.append(a, .{
            .key = key,
            .config = cfg,
            .imported = known_mcp_ids.contains(low),
        });
    }
    std.mem.sort(HostMCPCandidate, host_mcps.items, {}, struct {
        fn less(_: void, x: HostMCPCandidate, y: HostMCPCandidate) bool {
            const oo = std.mem.order(u8, x.config.origin, y.config.origin);
            if (oo != .eq) return oo == .lt;
            return lessIgnoreCase(x.config.id, y.config.id);
        }
    }.less);

    return .{ .skills = host_skills.items, .mcps = host_mcps.items };
}

fn scanHostPlugins(a: Allocator, home: []const u8, visible: []const UnpackedPlugin) !std.ArrayList(HostPluginCandidate) {
    var out: std.ArrayList(HostPluginCandidate) = .empty;
    if (home.len == 0) return out;

    var known_ids: std.StringHashMapUnmanaged(void) = .empty;
    var known_paths: std.StringHashMapUnmanaged(void) = .empty;
    for (visible) |up| {
        try known_ids.put(a, try toLowerAlloc(a, up.item.id), {});
        const c = canonicalDirKey(a, up.item.path);
        if (c.len > 0) try known_paths.put(a, c, {});
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const Adder = struct {
        fn add(alloc: Allocator, list: *std.ArrayList(HostPluginCandidate), seen_map: *std.StringHashMapUnmanaged(void), kids: *const std.StringHashMapUnmanaged(void), kpaths: *const std.StringHashMapUnmanaged(void), path: []const u8, origin: []const u8, source: []const u8) !void {
            const up = (try inspectPluginPath(alloc, path, origin)) orelse return;
            const low_id = try toLowerAlloc(alloc, up.item.id);
            const key = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ origin, low_id });
            if (seen_map.contains(key)) return;
            try seen_map.put(alloc, key, {});
            const canon = canonicalDirKey(alloc, up.item.path);
            const imported = kids.contains(low_id) or (canon.len > 0 and kpaths.contains(canon));
            try list.append(alloc, .{
                .key = key,
                .id = up.item.id,
                .name = up.item.name,
                .version = up.item.version,
                .description = up.item.description,
                .path = up.item.path,
                .source = source,
                .format = up.item.format,
                .origin = origin,
                .skill_count = @intCast(up.skills.len),
                .mcp_count = @intCast(up.mcps.len),
                .hook_count = @intCast(up.hooks.len),
                .claude_native_extra = up.item.claude_native_extra,
                .pi_native_extra = up.item.pi_native_extra,
                .imported = imported,
            });
        }
    };

    // 1. Claude Code installed_plugins.json
    const installed = try claudeInstalledPlugins(a, home);
    var claude_names: std.ArrayList([]const u8) = .empty;
    for (installed.keys()) |k| try claude_names.append(a, k);
    std.mem.sort([]const u8, claude_names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    for (claude_names.items) |name| {
        const path = installed.get(name) orelse continue;
        try Adder.add(a, &out, &seen, &known_ids, &known_paths, path, "host-claude", name);
    }

    // 2. Codex ~/.codex/plugins (direct dirs + cache/*/*/*)
    const io = getIo();
    const codex_dir = try std.fs.path.join(a, &.{ home, ".codex", "plugins" });
    if (std.Io.Dir.cwd().openDir(io, codex_dir, .{ .iterate = true })) |d_val| {
        var d = d_val;
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| {
            if (e.name.len == 0 or e.name[0] == '.' or std.mem.eql(u8, e.name, "cache") or std.mem.eql(u8, e.name, "data")) continue;
            try Adder.add(a, &out, &seen, &known_ids, &known_paths, try std.fs.path.join(a, &.{ codex_dir, e.name }), "host-codex", "");
        }
    } else |_| {}
    // Codex cache/*/*/* (3 levels deep, reverse sorted so newest version wins)
    const cache_root = try std.fs.path.join(a, &.{ codex_dir, "cache" });
    var cache_paths: std.ArrayList([]const u8) = .empty;
    if (std.Io.Dir.cwd().openDir(io, cache_root, .{ .iterate = true })) |d1_val| {
        var d1 = d1_val;
        defer d1.close(io);
        var it1 = d1.iterate();
        while (try it1.next(io)) |e1| {
            if (e1.name.len == 0 or e1.name[0] == '.') continue;
            const p1 = try std.fs.path.join(a, &.{ cache_root, e1.name });
            var d2 = std.Io.Dir.cwd().openDir(io, p1, .{ .iterate = true }) catch continue;
            defer d2.close(io);
            var it2 = d2.iterate();
            while (try it2.next(io)) |e2| {
                if (e2.name.len == 0 or e2.name[0] == '.') continue;
                const p2 = try std.fs.path.join(a, &.{ p1, e2.name });
                var d3 = std.Io.Dir.cwd().openDir(io, p2, .{ .iterate = true }) catch continue;
                defer d3.close(io);
                var it3 = d3.iterate();
                while (try it3.next(io)) |e3| {
                    if (e3.name.len == 0 or e3.name[0] == '.') continue;
                    try cache_paths.append(a, try std.fs.path.join(a, &.{ p2, e3.name }));
                }
            }
        }
    } else |_| {}
    std.mem.sort([]const u8, cache_paths.items, {}, struct {
        fn greater(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .gt;
        }
    }.greater);
    for (cache_paths.items) |cp| try Adder.add(a, &out, &seen, &known_ids, &known_paths, cp, "host-codex", "");

    // 3. AGY ~/.gemini/config/plugins/*
    const agy_dir = try std.fs.path.join(a, &.{ home, ".gemini", "config", "plugins" });
    if (std.Io.Dir.cwd().openDir(io, agy_dir, .{ .iterate = true })) |d_val| {
        var d = d_val;
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            try Adder.add(a, &out, &seen, &known_ids, &known_paths, try std.fs.path.join(a, &.{ agy_dir, e.name }), "host-agy", "");
        }
    } else |_| {}

    // 4. Pi ~/.pi/agent/extensions/*
    const pi_ext_dir = try std.fs.path.join(a, &.{ home, ".pi", "agent", "extensions" });
    if (std.Io.Dir.cwd().openDir(io, pi_ext_dir, .{ .iterate = true })) |d_val| {
        var d = d_val;
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            try Adder.add(a, &out, &seen, &known_ids, &known_paths, try std.fs.path.join(a, &.{ pi_ext_dir, e.name }), "host-pi", "");
        }
    } else |_| {}

    std.mem.sort(HostPluginCandidate, out.items, {}, struct {
        fn less(_: void, x: HostPluginCandidate, y: HostPluginCandidate) bool {
            const oo = std.mem.order(u8, x.origin, y.origin);
            if (oo != .eq) return oo == .lt;
            return lessIgnoreCase(x.name, y.name);
        }
    }.less);
    return out;
}

fn scanHostHooks(a: Allocator, home: []const u8, visible: []const HookItem) ![]HostHookCandidate {
    var known_sigs: std.StringHashMapUnmanaged(void) = .empty;
    for (visible) |it| try known_sigs.put(a, try hookSignature(a, it.config), {});
    const scanned = try scanHostHookConfigs(a, home);
    for (scanned.items) |*cand| {
        cand.imported = known_sigs.contains(try hookSignature(a, cand.config));
    }
    std.mem.sort(HostHookCandidate, scanned.items, {}, struct {
        fn less(_: void, x: HostHookCandidate, y: HostHookCandidate) bool {
            const oo = std.mem.order(u8, x.config.origin, y.config.origin);
            if (oo != .eq) return oo == .lt;
            return std.mem.order(u8, x.config.event, y.config.event) == .lt;
        }
    }.less);
    return scanned.items;
}

const kephal_copy_marker = "\x00kephal-copy";

fn ownerOf(key: []const u8, origin: []const u8) []const u8 {
    if (std.mem.startsWith(u8, key, "managed")) return kephal_copy_marker;
    if (eqlIgnoreCase(origin, "kephal")) return "Kephal (imported copy)";
    if (eqlIgnoreCase(origin, "shared-agents")) return "~/.agents";
    if (eqlIgnoreCase(origin, "project-agents")) return "project .agents";
    return origin;
}

fn mcpEndpoint(a: Allocator, cfg: MCPServerConfig) ![]const u8 {
    const u = std.mem.trim(u8, cfg.url, " \t");
    if (u.len > 0) return try std.fmt.allocPrint(a, "url\x00{s}", .{u});
    const c = std.mem.trim(u8, cfg.command, " \t");
    if (c.len > 0) {
        const args_joined = try std.mem.join(a, "\x00", cfg.args);
        return try std.fmt.allocPrint(a, "cmd\x00{s}\x00{s}", .{ c, args_joined });
    }
    return "";
}

pub fn resolveHostLive(
    a: Allocator,
    settings: *const ExtensionSettings,
    home: []const u8,
    other_hooks: []const HookItem,
    other_mcps: []const MCPItem,
    other_plugins: []const UnpackedPlugin,
) !HostLive {
    var res = HostLive{};
    if (home.len == 0) return res;
    const on = settings.host_live;

    // 1. Hooks
    var hook_owner: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (other_hooks) |it| {
        const sig = try hookSignature(a, it.config);
        if (!hook_owner.contains(sig)) try hook_owner.put(a, sig, ownerOf(it.key, it.config.origin));
    }
    const host_hooks = try scanHostHookConfigs(a, home);
    for (host_hooks.items) |cand| {
        var hk = cand.config;
        const sig = try hookSignature(a, hk);
        if (hook_owner.get(sig)) |owner| {
            if (std.mem.eql(u8, owner, kephal_copy_marker)) {
                try res.decisions.put(a, cand.key, .{ .state = "imported", .note = "Kephal copy is used" });
            } else {
                try res.decisions.put(a, cand.key, .{ .state = "not_loaded", .note = try std.fmt.allocPrint(a, "Same hook already loads from {s}", .{owner}) });
            }
        } else if (!on) {
            try res.decisions.put(a, cand.key, .{ .state = "not_loaded", .note = "Host config follow is off" });
        } else if ((settings.shared_hook_overrides.get(cand.key) orelse ExtensionOverride{}).disabled) {
            try res.decisions.put(a, cand.key, .{ .state = "not_loaded", .note = "Switched off" });
        } else if (host_hooks.disabled_files.contains(hk.source_path)) {
            try res.decisions.put(a, cand.key, .{ .state = "not_loaded", .note = try std.fmt.allocPrint(a, "disableAllHooks is set in {s}", .{hk.source_path}) });
        } else if (!hk.enabled) {
            try res.decisions.put(a, cand.key, .{ .state = "not_loaded", .note = try std.fmt.allocPrint(a, "Disabled in {s}", .{hk.source_path}) });
        } else {
            try res.decisions.put(a, cand.key, .{ .state = "live", .note = "" });
            hk.mode = "unified";
            hk.enabled = true;
            try res.hooks.append(a, .{ .key = cand.key, .config = hk });
        }
    }

    // 2. MCP servers
    var mcp_owner_id: std.StringHashMapUnmanaged([]const u8) = .empty;
    var mcp_owner_ep: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (other_mcps) |m| {
        const own = ownerOf(m.key, m.config.origin);
        try mcp_owner_id.put(a, try toLowerAlloc(a, std.mem.trim(u8, m.config.id, " \t")), own);
        const ep = try mcpEndpoint(a, m.config);
        if (ep.len > 0) try mcp_owner_ep.put(a, ep, own);
    }
    var seen_mcp: std.StringHashMapUnmanaged(void) = .empty;
    for (try scanHostMcpConfigs(a, home)) |cfg_in| {
        const low = try toLowerAlloc(a, std.mem.trim(u8, cfg_in.id, " \t"));
        if (low.len == 0 or isReservedMCPID(low)) continue;
        const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ cfg_in.origin, low });
        if (seen_mcp.contains(key)) continue;
        try seen_mcp.put(a, key, {});
        const rt = runtimeFromHostOrigin(cfg_in.origin);
        const owner = mcp_owner_id.get(low) orelse blk: {
            const ep = try mcpEndpoint(a, cfg_in);
            break :blk if (ep.len > 0) mcp_owner_ep.get(ep) else null;
        };
        const ov = settings.shared_mcp_overrides.get(key) orelse ExtensionOverride{};
        const norm_src = try std.mem.replaceOwned(u8, a, cfg_in.source_path, "\\", "/");
        if (owner) |own| {
            if (std.mem.eql(u8, own, kephal_copy_marker)) {
                try res.decisions.put(a, key, .{ .state = "imported", .note = "Kephal copy is used" });
            } else {
                try res.decisions.put(a, key, .{ .state = "not_loaded", .note = try std.fmt.allocPrint(a, "Same server already loads from {s}", .{own}) });
            }
        } else if (eqlIgnoreCase(rt, "claude") and std.mem.endsWith(u8, norm_src, ".claude/settings.json")) {
            try res.decisions.put(a, key, .{ .state = "not_loaded", .note = "Claude Code does not load MCP servers from settings.json" });
        } else if (!on) {
            try res.decisions.put(a, key, .{ .state = "not_loaded", .note = "Host config follow is off" });
        } else if (ov.disabled) {
            try res.decisions.put(a, key, .{ .state = "not_loaded", .note = "Switched off" });
        } else if (!cfg_in.enabled) {
            try res.decisions.put(a, key, .{ .state = "not_loaded", .note = try std.fmt.allocPrint(a, "Disabled in {s}", .{cfg_in.source_path}) });
        } else {
            try res.decisions.put(a, key, .{ .state = "live", .note = "" });
            var cfg = cfg_in;
            if (ov.runtimes.len > 0) {
                cfg.runtimes = ov.runtimes;
            } else if (rt.len > 0) {
                const rts = try a.alloc([]const u8, 1);
                rts[0] = rt;
                cfg.runtimes = rts;
            }
            cfg.enabled = true;
            try res.mcps.append(a, .{ .key = key, .config = cfg });
        }
    }

    // 3. Plugins: Claude enabledPlugins only
    var plug_owner_path: std.StringHashMapUnmanaged([]const u8) = .empty;
    var plug_owner_id: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (other_plugins) |up| {
        const own = ownerOf(up.item.key, up.item.origin);
        const c = canonicalDirKey(a, up.item.path);
        if (c.len > 0) try plug_owner_path.put(a, c, own);
        try plug_owner_id.put(a, try toLowerAlloc(a, up.item.id), own);
    }
    const installed = try claudeInstalledPlugins(a, home);
    const ce = try claudeEnabledPlugins(a, home, &installed);
    var names: std.ArrayList([]const u8) = .empty;
    for (installed.keys()) |k| try names.append(a, k);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);

    for (names.items) |name| {
        const path = installed.get(name) orelse continue;
        var up = (try inspectPluginPath(a, path, "host-claude")) orelse continue;
        const low_id = try toLowerAlloc(a, up.item.id);
        const key = try std.fmt.allocPrint(a, "host-claude:{s}", .{low_id});
        const canon = canonicalDirKey(a, up.item.path);
        const owner = (if (canon.len > 0) plug_owner_path.get(canon) else null) orelse plug_owner_id.get(low_id);
        const is_enabled = canon.len > 0 and ce.enabled.contains(canon);
        if (owner) |own| {
            if (std.mem.eql(u8, own, kephal_copy_marker)) {
                try res.decisions.put(a, key, .{ .state = "imported", .note = "Kephal copy is used" });
            } else {
                try res.decisions.put(a, key, .{ .state = "not_loaded", .note = try std.fmt.allocPrint(a, "Same plugin already loads from {s}", .{own}) });
            }
        } else if (!is_enabled) {
            try res.decisions.put(a, key, .{ .state = "not_loaded", .note = "Not enabled in ~/.claude/settings.json" });
        } else if (!on) {
            try res.decisions.put(a, key, .{ .state = "not_loaded", .note = "Host config follow is off" });
        } else if ((settings.shared_plugin_overrides.get(key) orelse ExtensionOverride{}).disabled) {
            try res.decisions.put(a, key, .{ .state = "not_loaded", .note = "Switched off" });
        } else {
            try res.decisions.put(a, key, .{ .state = "live", .note = "" });
            up.item.key = key;
            up.item.source = name;
            up.item.enabled = true;
            const rts = try a.alloc([]const u8, 1);
            rts[0] = "claude";
            up.item.runtimes = rts;
            try res.plugins.append(a, up);
        }
    }
    for (ce.missing) |name| {
        const key = try std.fmt.allocPrint(a, "host-claude:{s}", .{try toLowerAlloc(a, name)});
        const note = "Enabled in ~/.claude/settings.json but not installed under ~/.claude/plugins";
        try res.decisions.put(a, key, .{ .state = "not_loaded", .note = note });
        try res.missing_plugins.append(a, .{
            .key = key,
            .id = name,
            .name = name,
            .source = name,
            .format = "claude",
            .origin = "host-claude",
            .state = "not_loaded",
            .state_note = note,
        });
    }
    return res;
}

fn itemSourceOf(key: []const u8, plugin_id: []const u8, builtin_prefix: []const u8, origin: []const u8) []const u8 {
    if (plugin_id.len > 0 or std.mem.startsWith(u8, key, "plugin:")) return "plugin";
    if (std.mem.startsWith(u8, key, builtin_prefix)) return "builtin";
    if (runtimeFromHostOrigin(origin).len > 0) return "host";
    if (eqlIgnoreCase(origin, "shared-agents")) return "shared";
    if (eqlIgnoreCase(origin, "project-agents") or runtimeFromProjectOrigin(origin).len > 0) return "project";
    return "kephal";
}

pub fn effectiveProjectOverride(a: Allocator, settings: *const ExtensionSettings, project_path: []const u8, worktree: []const u8) ?ProjectExtensionOverride {
    if (settings.project_overrides.count() == 0) return null;
    for ([_][]const u8{ project_path, worktree }) |cand| {
        // project.settings.save preserves the project's original Windows path.
        if (cand.len > 0) if (settings.project_overrides.get(cand)) |ov| return ov;
        const k = canonicalDirKey(a, cand);
        if (k.len > 0) {
            if (settings.project_overrides.get(k)) |ov| return ov;
        }
    }
    return null;
}

pub fn applyBoolOverride(global_enabled: bool, map_opt: ?std.StringArrayHashMapUnmanaged(bool), key: []const u8) bool {
    const m = map_opt orelse return global_enabled;
    if (m.get(key)) |forced| return forced;
    return global_enabled;
}

pub fn skillEnabled(sk: SkillItem, project: ?ProjectExtensionOverride, rt: []const u8) bool {
    return applyBoolOverride(sk.enabled, if (project) |po| po.skills else null, sk.key) and runtimeFilterAllows(sk.runtimes, rt);
}

/// The runtime can discover shared skills independently of our command menu.
/// Resolve the same keys without loading any skill bodies on the turn path.
pub const DisabledSkills = struct {
    files: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn add(self: *DisabledSkills, a: Allocator, path: []const u8) !void {
        try self.files.put(a, canonicalDirKey(a, path), path);
    }

    pub fn contains(self: *const DisabledSkills, a: Allocator, path: []const u8) bool {
        return self.files.count() != 0 and path.len != 0 and self.files.contains(canonicalDirKey(a, path));
    }
};

fn summarizeRuntime(
    a: Allocator,
    rt: []const u8,
    settings: *const ExtensionSettings,
    project_path: []const u8,
    worktree: []const u8,
    visible_skills: []const SkillItem,
    visible_mcps: []const MCPItem,
    visible_plugins: []const UnpackedPlugin,
    visible_hooks: []const HookItem,
    live: *const HostLive,
) !ExtensionSummary {
    const proj_ov = effectiveProjectOverride(a, settings, project_path, worktree);

    var en_skills: i64 = 0;
    var dis_skills: i64 = 0;
    var seen_skill: std.StringHashMapUnmanaged(void) = .empty;
    for (visible_skills) |sk| {
        if (skillEnabled(sk, proj_ov, rt)) {
            en_skills += 1;
            try seen_skill.put(a, try toLowerAlloc(a, sk.name), {});
        } else {
            dis_skills += 1;
        }
    }

    var active_mcps: std.ArrayList(ActiveMCP) = .empty;
    var seen_mcp: std.StringHashMapUnmanaged(void) = .empty;
    var all_mcps: std.ArrayList(MCPItem) = .empty;
    try all_mcps.appendSlice(a, visible_mcps);
    if (settings.host_live) try all_mcps.appendSlice(a, live.mcps.items);
    for (all_mcps.items) |m| {
        const eff = applyBoolOverride(m.config.enabled, if (proj_ov) |po| po.mcps else null, m.key);
        if (eff and runtimeFilterAllows(m.config.runtimes, rt)) {
            const low = try toLowerAlloc(a, m.config.id);
            if (seen_mcp.contains(low)) continue;
            try seen_mcp.put(a, low, {});
            try active_mcps.append(a, .{
                .key = m.key,
                .id = m.config.id,
                .source = itemSourceOf(m.key, m.plugin_id, "builtin-mcp:", m.config.origin),
                .origin = m.config.origin,
                .plugin_id = m.plugin_id,
            });
        }
    }

    var active_hooks: std.ArrayList(ActiveHook) = .empty;
    var seen_hook: std.StringHashMapUnmanaged(void) = .empty;
    var all_hooks: std.ArrayList(HookItem) = .empty;
    try all_hooks.appendSlice(a, visible_hooks);
    if (settings.host_live) try all_hooks.appendSlice(a, live.hooks.items);
    for (all_hooks.items) |hk| {
        const eff = applyBoolOverride(hk.config.enabled, if (proj_ov) |po| po.hooks else null, hk.key);
        if (!eff or !hookScopeAllows(a, hk.config, project_path, worktree) or !runtimeFilterAllows(hk.config.runtimes, rt) or !hookEventSupportsRuntime(hk.config.event, rt)) continue;
        const sig = try hookSignature(a, hk.config);
        if (seen_hook.contains(sig)) continue;
        try seen_hook.put(a, sig, {});
        try active_hooks.append(a, .{
            .key = hk.key,
            .name = if (hk.config.name.len > 0) hk.config.name else hk.config.id,
            .event = hk.config.event,
            .matcher = hk.config.matcher,
            .source = itemSourceOf(hk.key, hk.plugin_id, "builtin-hook:", hk.config.origin),
            .origin = hk.config.origin,
            .source_path = hk.config.source_path,
            .plugin_id = hk.plugin_id,
        });
    }

    var en_plugins: i64 = 0;
    var all_plugins: std.ArrayList(UnpackedPlugin) = .empty;
    try all_plugins.appendSlice(a, visible_plugins);
    if (settings.host_live) try all_plugins.appendSlice(a, live.plugins.items);
    for (all_plugins.items) |up| {
        const eff = applyBoolOverride(up.item.enabled, if (proj_ov) |po| po.plugins else null, up.item.key);
        if (!eff or !runtimeFilterAllows(up.item.runtimes, rt)) continue;
        en_plugins += 1;
        for (up.skills) |sk| {
            const low = try toLowerAlloc(a, sk.name);
            if (seen_skill.contains(low)) continue;
            try seen_skill.put(a, low, {});
            en_skills += 1;
        }
        for (up.mcps) |m| {
            const low = try toLowerAlloc(a, m.config.id);
            if (seen_mcp.contains(low)) continue;
            try seen_mcp.put(a, low, {});
            try active_mcps.append(a, .{
                .key = m.key,
                .id = m.config.id,
                .source = itemSourceOf(m.key, m.plugin_id, "builtin-mcp:", m.config.origin),
                .origin = m.config.origin,
                .plugin_id = m.plugin_id,
            });
        }
        for (up.hooks) |hk| {
            if (!hk.config.enabled or !hookEventSupportsRuntime(hk.config.event, rt)) continue;
            const sig = try hookSignature(a, hk.config);
            if (seen_hook.contains(sig)) continue;
            try seen_hook.put(a, sig, {});
            try active_hooks.append(a, .{
                .key = hk.key,
                .name = if (hk.config.name.len > 0) hk.config.name else hk.config.id,
                .event = hk.config.event,
                .matcher = hk.config.matcher,
                .source = itemSourceOf(hk.key, hk.plugin_id, "builtin-hook:", hk.config.origin),
                .origin = hk.config.origin,
                .source_path = hk.config.source_path,
                .plugin_id = hk.plugin_id,
            });
        }
    }

    return .{
        .runtime = rt,
        .clean_startup = settings.clean_startup,
        .enabled_skill_count = en_skills,
        .disabled_skill_count = dis_skills,
        .enabled_mcp_count = @intCast(active_mcps.items.len),
        .enabled_plugin_count = en_plugins,
        .enabled_hook_count = @intCast(active_hooks.items.len),
        .isolated_sources = isolatedSourcesForRuntime(rt),
        .active_hooks = active_hooks.items,
        .active_mcps = active_mcps.items,
    };
}

// ── JSON Serialization ───────────────────────────────────────────────────────

fn writeStringArray(rb: *shared.json_raw.RawBuilder, a: Allocator, arr: []const []const u8) !void {
    try rb.beginArray(a);
    for (arr, 0..) |s, i| {
        if (i > 0) try rb.appendByte(a, ',');
        try rb.appendQuoted(a, s);
    }
    try rb.endArray(a);
}

fn writeKvMap(rb: *shared.json_raw.RawBuilder, a: Allocator, kvs: []const KV) !void {
    try rb.beginObject(a);
    var first = true;
    for (kvs) |kv| try rb.fieldString(a, &first, kv.key, kv.val);
    try rb.endObject(a);
}

fn writeOverrideMap(rb: *shared.json_raw.RawBuilder, a: Allocator, m: *const std.StringArrayHashMapUnmanaged(ExtensionOverride)) !void {
    try rb.beginObject(a);
    var first = true;
    var it = m.iterator();
    while (it.next()) |e| {
        try rb.fieldKey(a, &first, e.key_ptr.*);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldBool(a, &f, "disabled", e.value_ptr.disabled);
        if (e.value_ptr.runtimes.len > 0) {
            try rb.fieldKey(a, &f, "runtimes");
            try writeStringArray(rb, a, e.value_ptr.runtimes);
        }
        try rb.endObject(a);
    }
    try rb.endObject(a);
}

fn writeBoolMap(rb: *shared.json_raw.RawBuilder, a: Allocator, m: *const std.StringArrayHashMapUnmanaged(bool)) !void {
    try rb.beginObject(a);
    var first = true;
    var it = m.iterator();
    while (it.next()) |e| try rb.fieldBool(a, &first, e.key_ptr.*, e.value_ptr.*);
    try rb.endObject(a);
}

fn writeMcpConfig(rb: *shared.json_raw.RawBuilder, a: Allocator, cfg: MCPServerConfig) !void {
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "id", cfg.id);
    try rb.fieldString(a, &f, "name", cfg.name);
    if (cfg.description.len > 0) try rb.fieldString(a, &f, "description", cfg.description);
    try rb.fieldString(a, &f, "transport", cfg.transport);
    if (cfg.command.len > 0) try rb.fieldString(a, &f, "command", cfg.command);
    if (cfg.args.len > 0) {
        try rb.fieldKey(a, &f, "args");
        try writeStringArray(rb, a, cfg.args);
    }
    if (cfg.cwd.len > 0) try rb.fieldString(a, &f, "cwd", cfg.cwd);
    if (cfg.env.len > 0) {
        try rb.fieldKey(a, &f, "env");
        try writeKvMap(rb, a, cfg.env);
    }
    if (cfg.url.len > 0) try rb.fieldString(a, &f, "url", cfg.url);
    if (cfg.headers.len > 0) {
        try rb.fieldKey(a, &f, "headers");
        try writeKvMap(rb, a, cfg.headers);
    }
    if (cfg.bearer_token_env.len > 0) try rb.fieldString(a, &f, "bearer_token_env", cfg.bearer_token_env);
    if (cfg.startup_timeout_sec > 0) try rb.fieldInt(a, &f, "startup_timeout_sec", cfg.startup_timeout_sec);
    if (cfg.tool_timeout_sec > 0) try rb.fieldInt(a, &f, "tool_timeout_sec", cfg.tool_timeout_sec);
    if (cfg.origin.len > 0) try rb.fieldString(a, &f, "origin", cfg.origin);
    if (cfg.source_path.len > 0) try rb.fieldString(a, &f, "source_path", cfg.source_path);
    try rb.fieldBool(a, &f, "enabled", cfg.enabled);
    if (cfg.runtimes.len > 0) {
        try rb.fieldKey(a, &f, "runtimes");
        try writeStringArray(rb, a, cfg.runtimes);
    }
    try rb.endObject(a);
}

fn writeHookConfig(rb: *shared.json_raw.RawBuilder, a: Allocator, hk: HookConfig) !void {
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "id", hk.id);
    if (hk.name.len > 0) try rb.fieldString(a, &f, "name", hk.name);
    if (hk.description.len > 0) try rb.fieldString(a, &f, "description", hk.description);
    try rb.fieldString(a, &f, "event", hk.event);
    if (hk.matcher.len > 0) try rb.fieldString(a, &f, "matcher", hk.matcher);
    try rb.fieldString(a, &f, "command", hk.command);
    if (hk.cwd.len > 0) try rb.fieldString(a, &f, "cwd", hk.cwd);
    if (hk.timeout_sec > 0) try rb.fieldInt(a, &f, "timeout_sec", hk.timeout_sec);
    if (hk.mode.len > 0) try rb.fieldString(a, &f, "mode", hk.mode);
    if (hk.origin.len > 0) try rb.fieldString(a, &f, "origin", hk.origin);
    if (hk.source_path.len > 0) try rb.fieldString(a, &f, "source_path", hk.source_path);
    try rb.fieldBool(a, &f, "enabled", hk.enabled);
    if (hk.runtimes.len > 0) {
        try rb.fieldKey(a, &f, "runtimes");
        try writeStringArray(rb, a, hk.runtimes);
    }
    if (hk.project_path.len > 0) try rb.fieldString(a, &f, "project_path", hk.project_path);
    try rb.endObject(a);
}

fn writeSettings(rb: *shared.json_raw.RawBuilder, a: Allocator, s: *const ExtensionSettings) !void {
    var f = true;
    try rb.beginObject(a);
    try rb.fieldInt(a, &f, "version", s.version);
    try rb.fieldBool(a, &f, "clean_startup", s.clean_startup);
    try rb.fieldBool(a, &f, "project_native_hooks", s.project_native_hooks);
    try rb.fieldBool(a, &f, "host_live", s.host_live);
    if (s.shared_skill_overrides.count() > 0) {
        try rb.fieldKey(a, &f, "shared_skill_overrides");
        try writeOverrideMap(rb, a, &s.shared_skill_overrides);
    }
    if (s.managed_skills.items.len > 0) {
        try rb.fieldKey(a, &f, "managed_skills");
        try rb.beginArray(a);
        for (s.managed_skills.items, 0..) |sk, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var sf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &sf, "id", sk.id);
            try rb.fieldString(a, &sf, "name", sk.name);
            if (sk.description.len > 0) try rb.fieldString(a, &sf, "description", sk.description);
            try rb.fieldString(a, &sf, "path", sk.path);
            if (sk.origin.len > 0) try rb.fieldString(a, &sf, "origin", sk.origin);
            try rb.fieldBool(a, &sf, "enabled", sk.enabled);
            if (sk.runtimes.len > 0) {
                try rb.fieldKey(a, &sf, "runtimes");
                try writeStringArray(rb, a, sk.runtimes);
            }
            try rb.endObject(a);
        }
        try rb.endArray(a);
    }
    if (s.shared_mcp_overrides.count() > 0) {
        try rb.fieldKey(a, &f, "shared_mcp_overrides");
        try writeOverrideMap(rb, a, &s.shared_mcp_overrides);
    }
    if (s.mcp_servers.items.len > 0) {
        try rb.fieldKey(a, &f, "mcp_servers");
        try rb.beginArray(a);
        for (s.mcp_servers.items, 0..) |srv, i| {
            if (i > 0) try rb.appendByte(a, ',');
            try writeMcpConfig(rb, a, srv);
        }
        try rb.endArray(a);
    }
    if (s.shared_plugin_overrides.count() > 0) {
        try rb.fieldKey(a, &f, "shared_plugin_overrides");
        try writeOverrideMap(rb, a, &s.shared_plugin_overrides);
    }
    if (s.managed_plugins.items.len > 0) {
        try rb.fieldKey(a, &f, "managed_plugins");
        try rb.beginArray(a);
        for (s.managed_plugins.items, 0..) |pl, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var pf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &pf, "id", pl.id);
            try rb.fieldString(a, &pf, "name", pl.name);
            if (pl.version.len > 0) try rb.fieldString(a, &pf, "version", pl.version);
            if (pl.description.len > 0) try rb.fieldString(a, &pf, "description", pl.description);
            try rb.fieldString(a, &pf, "path", pl.path);
            if (pl.source.len > 0) try rb.fieldString(a, &pf, "source", pl.source);
            if (pl.format.len > 0) try rb.fieldString(a, &pf, "format", pl.format);
            if (pl.origin.len > 0) try rb.fieldString(a, &pf, "origin", pl.origin);
            try rb.fieldBool(a, &pf, "enabled", pl.enabled);
            if (pl.runtimes.len > 0) {
                try rb.fieldKey(a, &pf, "runtimes");
                try writeStringArray(rb, a, pl.runtimes);
            }
            try rb.endObject(a);
        }
        try rb.endArray(a);
    }
    if (s.shared_hook_overrides.count() > 0) {
        try rb.fieldKey(a, &f, "shared_hook_overrides");
        try writeOverrideMap(rb, a, &s.shared_hook_overrides);
    }
    if (s.hooks.items.len > 0) {
        try rb.fieldKey(a, &f, "hooks");
        try rb.beginArray(a);
        for (s.hooks.items, 0..) |hk, i| {
            if (i > 0) try rb.appendByte(a, ',');
            try writeHookConfig(rb, a, hk);
        }
        try rb.endArray(a);
    }
    if (s.project_overrides.count() > 0) {
        try rb.fieldKey(a, &f, "project_overrides");
        try rb.beginObject(a);
        var pf = true;
        var it = s.project_overrides.iterator();
        while (it.next()) |e| {
            try rb.fieldKey(a, &pf, e.key_ptr.*);
            var of = true;
            try rb.beginObject(a);
            if (e.value_ptr.skills.count() > 0) {
                try rb.fieldKey(a, &of, "skills");
                try writeBoolMap(rb, a, &e.value_ptr.skills);
            }
            if (e.value_ptr.mcps.count() > 0) {
                try rb.fieldKey(a, &of, "mcps");
                try writeBoolMap(rb, a, &e.value_ptr.mcps);
            }
            if (e.value_ptr.plugins.count() > 0) {
                try rb.fieldKey(a, &of, "plugins");
                try writeBoolMap(rb, a, &e.value_ptr.plugins);
            }
            if (e.value_ptr.hooks.count() > 0) {
                try rb.fieldKey(a, &of, "hooks");
                try writeBoolMap(rb, a, &e.value_ptr.hooks);
            }
            try rb.endObject(a);
        }
        try rb.endObject(a);
    }
    try rb.endObject(a);
}

pub fn serializeSettingsAlloc(out_alloc: Allocator, s: *const ExtensionSettings) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(out_alloc);
    try writeSettings(&rb, out_alloc, s);
    return rb.buf.toOwnedSlice(out_alloc);
}

pub fn buildStateJsonFromSettings(
    out_alloc: Allocator,
    a: Allocator,
    settings: *const ExtensionSettings,
    data_dir: []const u8,
    home: []const u8,
    worktree: []const u8,
    project_path: []const u8,
    include_host: bool,
) ![]u8 {
    const work_root = if (worktree.len > 0) worktree else project_path;
    const skills = try discoverVisibleSkills(a, settings, home, work_root);
    const mcps = try discoverVisibleMcps(a, settings, home, work_root);
    const plugins = try discoverVisiblePlugins(a, settings, home, work_root);
    const hooks = try discoverVisibleHooks(a, settings, home, work_root);
    const live = try resolveHostLive(a, settings, home, hooks, mcps, plugins);

    var summaries: [known_runtimes.len]ExtensionSummary = undefined;
    for (known_runtimes, 0..) |rt, i| {
        summaries[i] = try summarizeRuntime(a, rt, settings, project_path, work_root, skills, mcps, plugins, hooks, &live);
    }

    var host_skills: []HostSkillCandidate = &.{};
    var host_mcps: []HostMCPCandidate = &.{};
    var host_plugins_list: std.ArrayList(HostPluginCandidate) = .empty;
    var host_hooks: []HostHookCandidate = &.{};
    if (include_host) {
        const sm = try scanHostSkillsAndMcps(a, home, skills, mcps);
        host_skills = sm.skills;
        host_mcps = sm.mcps;
        host_plugins_list = try scanHostPlugins(a, home, plugins);
        host_hooks = try scanHostHooks(a, home, hooks);

        for (host_hooks) |*c| {
            if (live.decisions.get(c.key)) |d| {
                c.state = d.state;
                c.state_note = d.note;
            } else if (c.imported) {
                c.state = "imported";
                c.state_note = "Kephal copy is used";
            } else {
                c.state = "not_loaded";
            }
        }
        for (host_mcps) |*c| {
            if (live.decisions.get(c.key)) |d| {
                c.state = d.state;
                c.state_note = d.note;
            } else if (c.imported) {
                c.state = "imported";
                c.state_note = "Kephal copy is used";
            } else {
                c.state = "not_loaded";
            }
        }
        for (host_plugins_list.items) |*c| {
            if (live.decisions.get(c.key)) |d| {
                c.state = d.state;
                c.state_note = d.note;
            } else if (c.imported) {
                c.state = "imported";
                c.state_note = "Kephal copy is used";
            } else {
                c.state = "not_loaded";
                if (!eqlIgnoreCase(c.origin, "host-claude")) {
                    c.state_note = "Live follow covers Claude enabledPlugins only; use Import";
                }
            }
        }
        try host_plugins_list.appendSlice(a, live.missing_plugins.items);
    }

    const shared_dir = if (home.len > 0) try std.fs.path.join(a, &.{ home, ".agents" }) else "";

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(out_alloc);
    var top_f = true;
    try rb.beginObject(out_alloc);

    try rb.fieldKey(out_alloc, &top_f, "settings");
    try writeSettings(&rb, out_alloc, settings);

    try rb.fieldKey(out_alloc, &top_f, "skills");
    try rb.beginArray(out_alloc);
    for (skills, 0..) |sk, i| {
        if (i > 0) try rb.appendByte(out_alloc, ',');
        var f = true;
        try rb.beginObject(out_alloc);
        try rb.fieldString(out_alloc, &f, "key", sk.key);
        try rb.fieldString(out_alloc, &f, "name", sk.name);
        if (sk.description.len > 0) try rb.fieldString(out_alloc, &f, "description", sk.description);
        try rb.fieldString(out_alloc, &f, "path", sk.path);
        if (sk.skill_file.len > 0) try rb.fieldString(out_alloc, &f, "skill_file", sk.skill_file);
        try rb.fieldString(out_alloc, &f, "origin", sk.origin);
        if (sk.plugin_id.len > 0) try rb.fieldString(out_alloc, &f, "plugin_id", sk.plugin_id);
        try rb.fieldBool(out_alloc, &f, "enabled", sk.enabled);
        try rb.fieldBool(out_alloc, &f, "read_only", sk.read_only);
        if (sk.runtimes.len > 0) {
            try rb.fieldKey(out_alloc, &f, "runtimes");
            try writeStringArray(&rb, out_alloc, sk.runtimes);
        }
        try rb.fieldBool(out_alloc, &f, "editable", sk.editable);
        try rb.endObject(out_alloc);
    }
    try rb.endArray(out_alloc);

    try rb.fieldKey(out_alloc, &top_f, "mcps");
    try rb.beginArray(out_alloc);
    for (mcps, 0..) |m, i| {
        if (i > 0) try rb.appendByte(out_alloc, ',');
        var f = true;
        try rb.beginObject(out_alloc);
        try rb.fieldString(out_alloc, &f, "key", m.key);
        try rb.fieldKey(out_alloc, &f, "config");
        try writeMcpConfig(&rb, out_alloc, m.config);
        if (m.plugin_id.len > 0) try rb.fieldString(out_alloc, &f, "plugin_id", m.plugin_id);
        try rb.fieldBool(out_alloc, &f, "read_only", m.read_only);
        try rb.endObject(out_alloc);
    }
    try rb.endArray(out_alloc);

    try rb.fieldKey(out_alloc, &top_f, "plugins");
    try rb.beginArray(out_alloc);
    for (plugins, 0..) |up, i| {
        const pl = up.item;
        if (i > 0) try rb.appendByte(out_alloc, ',');
        var f = true;
        try rb.beginObject(out_alloc);
        try rb.fieldString(out_alloc, &f, "key", pl.key);
        try rb.fieldString(out_alloc, &f, "id", pl.id);
        try rb.fieldString(out_alloc, &f, "name", pl.name);
        if (pl.version.len > 0) try rb.fieldString(out_alloc, &f, "version", pl.version);
        if (pl.description.len > 0) try rb.fieldString(out_alloc, &f, "description", pl.description);
        try rb.fieldString(out_alloc, &f, "path", pl.path);
        if (pl.source.len > 0) try rb.fieldString(out_alloc, &f, "source", pl.source);
        if (pl.format.len > 0) try rb.fieldString(out_alloc, &f, "format", pl.format);
        try rb.fieldString(out_alloc, &f, "origin", pl.origin);
        try rb.fieldBool(out_alloc, &f, "enabled", pl.enabled);
        if (pl.runtimes.len > 0) {
            try rb.fieldKey(out_alloc, &f, "runtimes");
            try writeStringArray(&rb, out_alloc, pl.runtimes);
        }
        if (pl.skill_names.len > 0) {
            try rb.fieldKey(out_alloc, &f, "skill_names");
            try writeStringArray(&rb, out_alloc, pl.skill_names);
        }
        if (pl.mcp_ids.len > 0) {
            try rb.fieldKey(out_alloc, &f, "mcp_ids");
            try writeStringArray(&rb, out_alloc, pl.mcp_ids);
        }
        if (pl.hook_events.len > 0) {
            try rb.fieldKey(out_alloc, &f, "hook_events");
            try writeStringArray(&rb, out_alloc, pl.hook_events);
        }
        if (pl.claude_native_extra.len > 0) {
            try rb.fieldKey(out_alloc, &f, "claude_native_extra");
            try writeStringArray(&rb, out_alloc, pl.claude_native_extra);
        }
        if (pl.pi_native_extra.len > 0) {
            try rb.fieldKey(out_alloc, &f, "pi_native_extra");
            try writeStringArray(&rb, out_alloc, pl.pi_native_extra);
        }
        try rb.endObject(out_alloc);
    }
    try rb.endArray(out_alloc);

    try rb.fieldKey(out_alloc, &top_f, "hooks");
    try rb.beginArray(out_alloc);
    for (hooks, 0..) |hk, i| {
        if (i > 0) try rb.appendByte(out_alloc, ',');
        var f = true;
        try rb.beginObject(out_alloc);
        try rb.fieldString(out_alloc, &f, "key", hk.key);
        try rb.fieldKey(out_alloc, &f, "config");
        try writeHookConfig(&rb, out_alloc, hk.config);
        if (hk.plugin_id.len > 0) try rb.fieldString(out_alloc, &f, "plugin_id", hk.plugin_id);
        try rb.fieldBool(out_alloc, &f, "read_only", hk.read_only);
        try rb.endObject(out_alloc);
    }
    try rb.endArray(out_alloc);

    if (include_host) {
        try rb.fieldKey(out_alloc, &top_f, "host_skills");
        try rb.beginArray(out_alloc);
        for (host_skills, 0..) |c, i| {
            if (i > 0) try rb.appendByte(out_alloc, ',');
            var f = true;
            try rb.beginObject(out_alloc);
            try rb.fieldString(out_alloc, &f, "key", c.key);
            try rb.fieldString(out_alloc, &f, "name", c.name);
            if (c.description.len > 0) try rb.fieldString(out_alloc, &f, "description", c.description);
            try rb.fieldString(out_alloc, &f, "path", c.path);
            try rb.fieldString(out_alloc, &f, "origin", c.origin);
            try rb.fieldBool(out_alloc, &f, "imported", c.imported);
            try rb.endObject(out_alloc);
        }
        try rb.endArray(out_alloc);

        try rb.fieldKey(out_alloc, &top_f, "host_mcps");
        try rb.beginArray(out_alloc);
        for (host_mcps, 0..) |c, i| {
            if (i > 0) try rb.appendByte(out_alloc, ',');
            var f = true;
            try rb.beginObject(out_alloc);
            try rb.fieldString(out_alloc, &f, "key", c.key);
            try rb.fieldKey(out_alloc, &f, "config");
            try writeMcpConfig(&rb, out_alloc, c.config);
            try rb.fieldBool(out_alloc, &f, "imported", c.imported);
            if (c.state.len > 0) try rb.fieldString(out_alloc, &f, "state", c.state);
            if (c.state_note.len > 0) try rb.fieldString(out_alloc, &f, "state_note", c.state_note);
            try rb.endObject(out_alloc);
        }
        try rb.endArray(out_alloc);

        try rb.fieldKey(out_alloc, &top_f, "host_plugins");
        try rb.beginArray(out_alloc);
        for (host_plugins_list.items, 0..) |c, i| {
            if (i > 0) try rb.appendByte(out_alloc, ',');
            var f = true;
            try rb.beginObject(out_alloc);
            try rb.fieldString(out_alloc, &f, "key", c.key);
            try rb.fieldString(out_alloc, &f, "id", c.id);
            try rb.fieldString(out_alloc, &f, "name", c.name);
            if (c.version.len > 0) try rb.fieldString(out_alloc, &f, "version", c.version);
            if (c.description.len > 0) try rb.fieldString(out_alloc, &f, "description", c.description);
            if (c.path.len > 0) try rb.fieldString(out_alloc, &f, "path", c.path);
            if (c.source.len > 0) try rb.fieldString(out_alloc, &f, "source", c.source);
            if (c.format.len > 0) try rb.fieldString(out_alloc, &f, "format", c.format);
            try rb.fieldString(out_alloc, &f, "origin", c.origin);
            try rb.fieldInt(out_alloc, &f, "skill_count", c.skill_count);
            try rb.fieldInt(out_alloc, &f, "mcp_count", c.mcp_count);
            try rb.fieldInt(out_alloc, &f, "hook_count", c.hook_count);
            if (c.claude_native_extra.len > 0) {
                try rb.fieldKey(out_alloc, &f, "claude_native_extra");
                try writeStringArray(&rb, out_alloc, c.claude_native_extra);
            }
            if (c.pi_native_extra.len > 0) {
                try rb.fieldKey(out_alloc, &f, "pi_native_extra");
                try writeStringArray(&rb, out_alloc, c.pi_native_extra);
            }
            try rb.fieldBool(out_alloc, &f, "imported", c.imported);
            if (c.state.len > 0) try rb.fieldString(out_alloc, &f, "state", c.state);
            if (c.state_note.len > 0) try rb.fieldString(out_alloc, &f, "state_note", c.state_note);
            try rb.endObject(out_alloc);
        }
        try rb.endArray(out_alloc);

        try rb.fieldKey(out_alloc, &top_f, "host_hooks");
        try rb.beginArray(out_alloc);
        for (host_hooks, 0..) |c, i| {
            if (i > 0) try rb.appendByte(out_alloc, ',');
            var f = true;
            try rb.beginObject(out_alloc);
            try rb.fieldString(out_alloc, &f, "key", c.key);
            try rb.fieldKey(out_alloc, &f, "config");
            try writeHookConfig(&rb, out_alloc, c.config);
            try rb.fieldBool(out_alloc, &f, "imported", c.imported);
            if (c.state.len > 0) try rb.fieldString(out_alloc, &f, "state", c.state);
            if (c.state_note.len > 0) try rb.fieldString(out_alloc, &f, "state_note", c.state_note);
            try rb.endObject(out_alloc);
        }
        try rb.endArray(out_alloc);
    }

    try rb.fieldKey(out_alloc, &top_f, "summaries");
    try rb.beginObject(out_alloc);
    var sum_f = true;
    for (summaries) |sum| {
        try rb.fieldKey(out_alloc, &sum_f, sum.runtime);
        var f = true;
        try rb.beginObject(out_alloc);
        try rb.fieldString(out_alloc, &f, "runtime", sum.runtime);
        try rb.fieldBool(out_alloc, &f, "clean_startup", sum.clean_startup);
        try rb.fieldInt(out_alloc, &f, "enabled_skill_count", sum.enabled_skill_count);
        try rb.fieldInt(out_alloc, &f, "disabled_skill_count", sum.disabled_skill_count);
        try rb.fieldInt(out_alloc, &f, "enabled_mcp_count", sum.enabled_mcp_count);
        try rb.fieldInt(out_alloc, &f, "enabled_plugin_count", sum.enabled_plugin_count);
        try rb.fieldInt(out_alloc, &f, "enabled_hook_count", sum.enabled_hook_count);
        try rb.fieldKey(out_alloc, &f, "isolated_sources");
        try writeStringArray(&rb, out_alloc, sum.isolated_sources);
        if (sum.active_hooks.len > 0) {
            try rb.fieldKey(out_alloc, &f, "active_hooks");
            try rb.beginArray(out_alloc);
            for (sum.active_hooks, 0..) |ah, i| {
                if (i > 0) try rb.appendByte(out_alloc, ',');
                var hf = true;
                try rb.beginObject(out_alloc);
                try rb.fieldString(out_alloc, &hf, "key", ah.key);
                try rb.fieldString(out_alloc, &hf, "name", ah.name);
                try rb.fieldString(out_alloc, &hf, "event", ah.event);
                if (ah.matcher.len > 0) try rb.fieldString(out_alloc, &hf, "matcher", ah.matcher);
                try rb.fieldString(out_alloc, &hf, "source", ah.source);
                try rb.fieldString(out_alloc, &hf, "origin", ah.origin);
                if (ah.source_path.len > 0) try rb.fieldString(out_alloc, &hf, "source_path", ah.source_path);
                if (ah.plugin_id.len > 0) try rb.fieldString(out_alloc, &hf, "plugin_id", ah.plugin_id);
                try rb.endObject(out_alloc);
            }
            try rb.endArray(out_alloc);
        }
        if (sum.active_mcps.len > 0) {
            try rb.fieldKey(out_alloc, &f, "active_mcps");
            try rb.beginArray(out_alloc);
            for (sum.active_mcps, 0..) |am, i| {
                if (i > 0) try rb.appendByte(out_alloc, ',');
                var mf = true;
                try rb.beginObject(out_alloc);
                try rb.fieldString(out_alloc, &mf, "key", am.key);
                try rb.fieldString(out_alloc, &mf, "id", am.id);
                try rb.fieldString(out_alloc, &mf, "source", am.source);
                try rb.fieldString(out_alloc, &mf, "origin", am.origin);
                if (am.plugin_id.len > 0) try rb.fieldString(out_alloc, &mf, "plugin_id", am.plugin_id);
                try rb.endObject(out_alloc);
            }
            try rb.endArray(out_alloc);
        }
        try rb.endObject(out_alloc);
    }
    try rb.endObject(out_alloc);

    if (shared_dir.len > 0) try rb.fieldString(out_alloc, &top_f, "shared_agents_dir", shared_dir);
    if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:")) try rb.fieldString(out_alloc, &top_f, "data_dir", data_dir);

    try rb.endObject(out_alloc);
    return rb.buf.toOwnedSlice(out_alloc);
}

// ── Public RPC Entrypoints ───────────────────────────────────────────────────

pub fn getStateJsonAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var worktree: []const u8 = "";
    var project_path: []const u8 = "";
    var include_host: bool = false;
    const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
            if (parsed.value == .object) {
                worktree = jsonString(parsed.value.object, "worktree");
                project_path = jsonString(parsed.value.object, "project_path");
                include_host = jsonBool(parsed.value.object, "include_host", false);
            }
        } else |_| {}
    }

    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const settings = try loadSettings(a, data_dir, mem_settings_json);
    return buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, include_host);
}

pub fn saveSettingsAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) !MutateResult {
    return saveSettingsForProjectsAlloc(out_alloc, data_dir, home_override, params_json, "[]");
}

pub fn saveSettingsForProjectsAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
    project_list: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var worktree: []const u8 = "";
    var project_path: []const u8 = "";
    var include_host: bool = true;
    const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
    const parsed = try std.json.parseFromSlice(std.json.Value, a, if (trimmed.len > 0 and trimmed[0] == '{') trimmed else "{}", .{});
    if (parsed.value == .object) {
        worktree = jsonString(parsed.value.object, "worktree");
        project_path = jsonString(parsed.value.object, "project_path");
        include_host = jsonBool(parsed.value.object, "include_host", true);
    }
    const settings = try parseSettingsFromJsonValue(a, parsed.value);
    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, project_list);

    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, include_host);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

fn copyDirBounded(a: Allocator, src_dir: []const u8, dst_dir: []const u8, total_bytes: *usize, total_files: *usize) !void {
    const io = getIo();
    try std.Io.Dir.cwd().createDirPath(io, dst_dir);
    var dir = std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or std.mem.eql(u8, entry.name, ".git")) continue;
        const src_child = try std.fs.path.join(a, &.{ src_dir, entry.name });
        const dst_child = try std.fs.path.join(a, &.{ dst_dir, entry.name });
        if (isDirPath(io, src_child)) {
            try copyDirBounded(a, src_child, dst_child, total_bytes, total_files);
        } else if (isFilePath(io, src_child)) {
            total_files.* += 1;
            if (total_files.* > max_import_files) return error.SkillTooManyFiles;
            const remaining = if (total_bytes.* < max_import_bytes) max_import_bytes - total_bytes.* else 0;
            const content = std.Io.Dir.cwd().readFileAlloc(io, src_child, a, .limited(remaining)) catch return error.SkillTooLarge;
            total_bytes.* += content.len;
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_child, .data = content });
        }
    }
}

pub fn createSkillAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const name = std.mem.trim(u8, jsonString(o, "name"), " \t\r\n");
    if (name.len == 0) return error.InvalidSkillName;
    const desc = std.mem.trim(u8, jsonString(o, "description"), " \t\r\n");
    const raw_body = blk: {
        const c = jsonString(o, "content");
        if (c.len > 0) break :blk c;
        break :blk jsonString(o, "body");
    };
    const into_shared = jsonBool(o, "into_shared", false);
    const worktree = jsonString(o, "worktree");
    const project_path = jsonString(o, "project_path");

    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const slug = try slugifyAlloc(a, name);
    const base_dir = if (into_shared)
        try std.fs.path.join(a, &.{ home, ".agents", "skills", slug })
    else if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:"))
        try std.fs.path.join(a, &.{ data_dir, "skills", slug })
    else
        return error.DataDirRequired;

    const io = getIo();
    try std.Io.Dir.cwd().createDirPath(io, base_dir);
    const skill_file = try std.fs.path.join(a, &.{ base_dir, "SKILL.md" });
    const full_doc = if (std.mem.startsWith(u8, std.mem.trimStart(u8, raw_body, " \t\r\n"), "---"))
        raw_body
    else
        try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: \"{s}\"\n---\n\n{s}\n", .{ name, desc, raw_body });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = skill_file, .data = full_doc });

    var settings = try loadSettings(a, data_dir, mem_settings_json);
    if (!into_shared) {
        var replaced = false;
        for (settings.managed_skills.items) |*sk| {
            if (eqlIgnoreCase(sk.id, slug)) {
                sk.name = name;
                sk.description = desc;
                sk.path = base_dir;
                sk.enabled = true;
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            try settings.managed_skills.append(a, .{
                .id = slug,
                .name = name,
                .description = desc,
                .path = base_dir,
                .origin = "kephal",
                .enabled = true,
            });
        }
    }
    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, "[]");
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

fn resolveSkillFile(a: Allocator, settings: *const ExtensionSettings, home: []const u8, worktree: []const u8, key: []const u8, path: []const u8) ![]const u8 {
    if (key.len > 0) {
        for (try discoverVisibleSkills(a, settings, home, worktree)) |sk| {
            if (eqlIgnoreCase(sk.key, key) or eqlIgnoreCase(sk.name, key)) return sk.skill_file;
        }
    }
    if (path.len > 0) {
        if (std.mem.endsWith(u8, path, "SKILL.md")) return path;
        return try std.fs.path.join(a, &.{ path, "SKILL.md" });
    }
    return error.SkillNotFound;
}

pub fn readSkillContentJsonAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const key = std.mem.trim(u8, jsonString(o, "key"), " \t\r\n");
    const path = std.mem.trim(u8, jsonString(o, "path"), " \t\r\n");
    const worktree = jsonString(o, "worktree");
    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const settings = try loadSettings(a, data_dir, mem_settings_json);
    const skill_file = try resolveSkillFile(a, &settings, home, worktree, key, path);
    const raw = readFileOpt(a, skill_file, max_skill_bytes) orelse return error.SkillNotFound;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(out_alloc);
    var f = true;
    try rb.beginObject(out_alloc);
    try rb.fieldString(out_alloc, &f, "path", skill_file);
    try rb.fieldString(out_alloc, &f, "content", raw);
    try rb.endObject(out_alloc);
    return rb.buf.toOwnedSlice(out_alloc);
}

pub fn saveSkillContentJsonAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const key = std.mem.trim(u8, jsonString(o, "key"), " \t\r\n");
    const path = std.mem.trim(u8, jsonString(o, "path"), " \t\r\n");
    const content = jsonString(o, "content");
    const worktree = jsonString(o, "worktree");
    const project_path = jsonString(o, "project_path");
    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const settings = try loadSettings(a, data_dir, mem_settings_json);
    const skill_file = try resolveSkillFile(a, &settings, home, worktree, key, path);
    const io = getIo();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = skill_file, .data = content });
    return buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
}

pub fn deleteSkillAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const key = std.mem.trim(u8, jsonString(o, "key"), " \t\r\n");
    const worktree = jsonString(o, "worktree");
    const project_path = jsonString(o, "project_path");
    const target_id = if (std.mem.startsWith(u8, key, "managed:")) key["managed:".len..] else key;

    var settings = try loadSettings(a, data_dir, mem_settings_json);
    var kept: std.ArrayList(ManagedSkill) = .empty;
    const managed_root = if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:"))
        canonicalDirKey(a, try std.fs.path.join(a, &.{ data_dir, "skills" }))
    else
        "";
    for (settings.managed_skills.items) |sk| {
        if (eqlIgnoreCase(sk.id, target_id) or eqlIgnoreCase(sk.name, target_id)) {
            if (managed_root.len > 0) {
                const ck = canonicalDirKey(a, sk.path);
                if (ck.len > managed_root.len and std.mem.startsWith(u8, ck, managed_root)) {
                    std.Io.Dir.cwd().deleteTree(getIo(), sk.path) catch {};
                }
            }
            continue;
        }
        try kept.append(a, sk);
    }
    settings.managed_skills = kept;

    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, "[]");
    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

pub fn importSkillAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const key = std.mem.trim(u8, jsonString(o, "key"), " \t\r\n");
    var src_dir = std.mem.trim(u8, jsonString(o, "source_dir"), " \t\r\n");
    var origin = std.mem.trim(u8, jsonString(o, "origin"), " \t\r\n");
    const into_shared = jsonBool(o, "into_shared", false);
    const worktree = jsonString(o, "worktree");
    const project_path = jsonString(o, "project_path");

    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    var settings = try loadSettings(a, data_dir, mem_settings_json);
    if (src_dir.len == 0 and key.len > 0) {
        const vis_skills = try discoverVisibleSkills(a, &settings, home, worktree);
        const vis_mcps = try discoverVisibleMcps(a, &settings, home, worktree);
        const host = try scanHostSkillsAndMcps(a, home, vis_skills, vis_mcps);
        for (host.skills) |cand| {
            if (eqlIgnoreCase(cand.key, key)) {
                src_dir = cand.path;
                if (origin.len == 0) origin = cand.origin;
                break;
            }
        }
    }
    if (src_dir.len == 0) return error.SkillNotFound;
    const skill_md = try std.fs.path.join(a, &.{ src_dir, "SKILL.md" });
    const raw = readFileOpt(a, skill_md, max_skill_bytes) orelse return error.SkillNotFound;
    const fm = try parseFrontmatter(a, raw);
    const name = if (fm.name.len > 0) fm.name else std.fs.path.basename(src_dir);
    const slug = try slugifyAlloc(a, name);

    const dst_dir = if (into_shared)
        try std.fs.path.join(a, &.{ home, ".agents", "skills", slug })
    else if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:"))
        try std.fs.path.join(a, &.{ data_dir, "skills", slug })
    else
        return error.DataDirRequired;

    var total_bytes: usize = 0;
    var total_files: usize = 0;
    try copyDirBounded(a, src_dir, dst_dir, &total_bytes, &total_files);

    if (!into_shared) {
        var replaced = false;
        for (settings.managed_skills.items) |*sk| {
            if (eqlIgnoreCase(sk.id, slug)) {
                sk.name = name;
                sk.description = fm.description;
                sk.path = dst_dir;
                sk.origin = if (origin.len > 0) origin else "kephal";
                sk.enabled = true;
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            try settings.managed_skills.append(a, .{
                .id = slug,
                .name = name,
                .description = fm.description,
                .path = dst_dir,
                .origin = if (origin.len > 0) origin else "kephal",
                .enabled = true,
            });
        }
    }
    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, "[]");
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

pub fn importMcpJsonAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const snippet = std.mem.trim(u8, jsonString(o, "json"), " \t\r\n");
    const worktree = jsonString(o, "worktree");
    const project_path = jsonString(o, "project_path");
    const imported = try parseMcpJsonSnippet(a, snippet, "kephal", "");
    if (imported.len == 0) return error.NoMcpServersFound;

    var settings = try loadSettings(a, data_dir, mem_settings_json);
    for (imported) |srv| {
        if (isReservedMCPID(srv.id)) continue;
        var replaced = false;
        for (settings.mcp_servers.items) |*existing| {
            if (eqlIgnoreCase(existing.id, srv.id)) {
                existing.* = srv;
                replaced = true;
                break;
            }
        }
        if (!replaced) try settings.mcp_servers.append(a, srv);
    }

    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, "[]");
    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

pub fn importPluginAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const key = std.mem.trim(u8, jsonString(o, "key"), " \t\r\n");
    var src_path = blk: {
        const p1 = std.mem.trim(u8, jsonString(o, "source_dir"), " \t\r\n");
        if (p1.len > 0) break :blk p1;
        break :blk std.mem.trim(u8, jsonString(o, "path"), " \t\r\n");
    };
    var origin = std.mem.trim(u8, jsonString(o, "origin"), " \t\r\n");
    var source = std.mem.trim(u8, jsonString(o, "source"), " \t\r\n");
    const worktree = jsonString(o, "worktree");
    const project_path = jsonString(o, "project_path");

    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    var settings = try loadSettings(a, data_dir, mem_settings_json);
    if (src_path.len == 0 and key.len > 0) {
        const vis_plugins = try discoverVisiblePlugins(a, &settings, home, worktree);
        const host_plugins = try scanHostPlugins(a, home, vis_plugins);
        for (host_plugins.items) |cand| {
            if (eqlIgnoreCase(cand.key, key)) {
                src_path = cand.path;
                if (origin.len == 0) origin = cand.origin;
                if (source.len == 0) source = cand.source;
                break;
            }
        }
    }
    if (src_path.len == 0) return error.PluginNotFound;
    const up = (try inspectPluginPath(a, src_path, if (origin.len > 0) origin else "kephal")) orelse return error.InvalidPlugin;

    var replaced = false;
    for (settings.managed_plugins.items) |*pl| {
        if (eqlIgnoreCase(pl.id, up.item.id)) {
            pl.name = up.item.name;
            pl.version = up.item.version;
            pl.description = up.item.description;
            pl.path = up.item.path;
            pl.source = source;
            pl.format = up.item.format;
            pl.origin = if (origin.len > 0) origin else "kephal";
            pl.enabled = true;
            replaced = true;
            break;
        }
    }
    if (!replaced) {
        try settings.managed_plugins.append(a, .{
            .id = up.item.id,
            .name = up.item.name,
            .version = up.item.version,
            .description = up.item.description,
            .path = up.item.path,
            .source = source,
            .format = up.item.format,
            .origin = if (origin.len > 0) origin else "kephal",
            .enabled = true,
        });
    }

    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, "[]");
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

pub fn deletePluginAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    params_json: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
    if (parsed.value != .object) return error.InvalidParams;
    const o = parsed.value.object;
    const raw_id = blk: {
        const k = std.mem.trim(u8, jsonString(o, "key"), " \t\r\n");
        if (k.len > 0) break :blk k;
        break :blk std.mem.trim(u8, jsonString(o, "id"), " \t\r\n");
    };
    const target_id = if (std.mem.startsWith(u8, raw_id, "managed-plugin:")) raw_id["managed-plugin:".len..] else raw_id;
    const worktree = jsonString(o, "worktree");
    const project_path = jsonString(o, "project_path");

    var settings = try loadSettings(a, data_dir, mem_settings_json);
    var kept: std.ArrayList(ManagedPlugin) = .empty;
    for (settings.managed_plugins.items) |pl| {
        if (eqlIgnoreCase(pl.id, target_id)) continue;
        try kept.append(a, pl);
    }
    settings.managed_plugins = kept;

    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, "[]");
    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

// ── Managed Pi plugin records (used by ext/pi.zig) ──────────────────────────

/// Returns the managed plugins of the current settings. Memory comes from `a` (use an arena).
pub fn loadManagedPlugins(a: Allocator, data_dir: []const u8, mem_settings_json: ?[]const u8) ![]const ManagedPlugin {
    const settings = try loadSettings(a, data_dir, mem_settings_json);
    return settings.managed_plugins.items;
}

/// Adds `pl` to the managed plugins, or replaces the record with the same id or source.
/// A replaced record keeps its runtime filter.
pub fn upsertManagedPluginAlloc(
    out_alloc: Allocator,
    data_dir: []const u8,
    mem_settings_json: ?[]const u8,
    home_override: ?[]const u8,
    pl: ManagedPlugin,
    worktree: []const u8,
    project_path: []const u8,
) !MutateResult {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var settings = try loadSettings(a, data_dir, mem_settings_json);
    var replaced = false;
    for (settings.managed_plugins.items) |*cur| {
        const same_id = eqlIgnoreCase(cur.id, pl.id);
        const src = std.mem.trim(u8, pl.source, " \t\r\n");
        const same_src = src.len > 0 and eqlIgnoreCase(std.mem.trim(u8, cur.source, " \t\r\n"), src);
        if (!same_id and !same_src) continue;
        var next = pl;
        if (cur.runtimes.len > 0) next.runtimes = cur.runtimes;
        cur.* = next;
        replaced = true;
        break;
    }
    if (!replaced) try settings.managed_plugins.append(a, pl);

    const settings_json = try serializeSettingsAlloc(out_alloc, &settings);
    errdefer out_alloc.free(settings_json);
    try config_store.saveExtensions(out_alloc, data_dir, settings_json, "[]");
    const home = if (home_override) |h| h else defaultHomeDirAlloc(a);
    const state_json = try buildStateJsonFromSettings(out_alloc, a, &settings, data_dir, home, worktree, project_path, true);
    return .{ .settings_json = settings_json, .state_json = state_json };
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "skill metadata keeps a split CRLF header and discards the private body" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header = "\xef\xbb\xbf---\r\nname: from-manifest\r\ndescription: sample\r\n#";
    const pad = try a.alloc(u8, 4094 - header.len);
    @memset(pad, 'x');
    const body = try a.alloc(u8, max_skill_bytes);
    @memset(body, 'b');
    const raw = try std.mem.concat(a, u8, &.{ header, pad, "\r\n---\r\nprivate text", body });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "SKILL.md", .data = raw });
    const path = try tmp.dir.realPathFileAlloc(t.io, "SKILL.md", a);
    const fm = (try readSkillMetadata(a, path)).?;
    try t.expectEqualStrings("from-manifest", fm.name);
    try t.expectEqualStrings("sample", fm.description);
    try t.expectEqualStrings("", fm.body);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "SKILL.md", .data = "private body\n---\nname: ignored\n---\n" });
    try t.expectEqualDeep(Frontmatter{}, (try readSkillMetadata(a, path)).?);
}

test "ExtensionsStore scans SKILL.md frontmatter and serializes cleanly" {
    const a = std.testing.allocator;
    var ext: ExtensionsStore = .{ .allocator = a };
    defer ext.deinit();
    const json = try ext.toJsonAlloc();
    defer a.free(json);
    try std.testing.expectEqualStrings("{\"skills\":[],\"hooks\":[],\"mcps\":[]}", json);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const fm = try parseFrontmatter(arena.allocator(), "---\nname: foo\ndescription: >-\n  fast zig\n  skill\n---\n# Body\n");
    try std.testing.expectEqualStrings("foo", fm.name);
    try std.testing.expectEqualStrings("fast zig skill", fm.description);
    try std.testing.expectEqualStrings("# Body", fm.body);
}

test "getStateJsonAlloc scans shared skills, Codex TOML MCPs, Claude plugins, and computes per-runtime summaries" {
    const a = std.testing.allocator;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);

    // 1. Shared skill under ~/.agents/skills/demo-skill/SKILL.md
    try tmp.dir.createDirPath(io, ".agents/skills/demo-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".agents/skills/demo-skill/SKILL.md",
        .data = "---\nname: demo-skill\ndescription: \"Demo shared skill\"\n---\n# Demo\n",
    });

    // 2. Host Codex MCP in ~/.codex/config.toml
    try tmp.dir.createDirPath(io, ".codex");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".codex/config.toml",
        .data = "[mcp_servers.docs]\ncommand = \"npx\"\nargs = [\"-y\", \"docs-mcp\"]\n",
    });

    // 3. Host Claude plugin enabled in settings.json + installed_plugins.json
    try tmp.dir.createDirPath(io, ".claude/plugins/my-plug/.claude-plugin");
    try tmp.dir.createDirPath(io, ".claude/plugins/my-plug/skills/plug-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".claude/plugins/my-plug/.claude-plugin/plugin.json",
        .data = "{\"name\":\"my-plug\",\"version\":\"1.0.0\",\"description\":\"Test plugin\"}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".claude/plugins/my-plug/skills/plug-skill/SKILL.md",
        .data = "---\nname: plug-skill\ndescription: \"Plugin skill\"\n---\n",
    });
    const plug_dir = try std.fs.path.join(a, &.{ home, ".claude", "plugins", "my-plug" });
    defer a.free(plug_dir);
    var rb_ip: shared.json_raw.RawBuilder = .{};
    defer rb_ip.deinit(a);
    try rb_ip.appendRaw(a, "{\"plugins\":{\"my-plug@market\":[{\"installPath\":");
    try rb_ip.appendQuoted(a, plug_dir);
    try rb_ip.appendRaw(a, "}]}}");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/plugins/installed_plugins.json", .data = rb_ip.buf.items });
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/settings.json", .data = "{\"enabledPlugins\":{\"my-plug@market\":true}}" });

    const out = try getStateJsonAlloc(a, ":memory:", null, home, "{\"include_host\":true}");
    defer a.free(out);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, out, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    try std.testing.expectEqual(@as(usize, 1), root.get("skills").?.array.items.len);
    try std.testing.expectEqualStrings("demo-skill", root.get("skills").?.array.items[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 1), root.get("host_mcps").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), root.get("host_plugins").?.array.items.len);

    const summaries = root.get("summaries").?.object;
    // AGY/Pi/Dim get 1 shared skill
    try std.testing.expectEqual(@as(i64, 1), summaries.get("agy").?.object.get("enabled_skill_count").?.integer);
    // Codex gets 1 shared skill + 1 live MCP
    try std.testing.expectEqual(@as(i64, 1), summaries.get("codex").?.object.get("enabled_skill_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summaries.get("codex").?.object.get("enabled_mcp_count").?.integer);
    // Claude gets 1 shared skill + 1 enabled plugin + 1 unpacked plugin skill
    try std.testing.expectEqual(@as(i64, 2), summaries.get("claude").?.object.get("enabled_skill_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summaries.get("claude").?.object.get("enabled_plugin_count").?.integer);
}
