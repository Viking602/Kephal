//! Extensions Subsystem: Skills, Hooks, and MCP Server Registry (ZERO `pluginjs`/`moejs`!).
//! Per explicit architectural directive, all JS plugins (`pluginjs`, `plugins.go`, `host_live.go`,
//! `pi_plugins.go`, `pi_compat.go`, `pi_marketplace.go`) are permanently removed.
const std = @import("std");
const shared = @import("shared");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

pub const SkillItem = struct {
    id: []u8,
    name: []u8,
    path: []u8,
    description: []u8,
};

pub const HookItem = struct {
    id: []u8,
    event: []u8, // e.g. "PreToolUse", "PostToolUse", "SessionStart"
    command: []u8,
    enabled: bool = true,
};

pub const McpServerConfig = struct {
    id: []u8,
    name: []u8,
    command: []u8,
    args_json: []u8,
    enabled: bool = true,
};

pub const ExtensionsStore = struct {
    allocator: Allocator,
    skills: std.ArrayList(SkillItem) = .empty,
    hooks: std.ArrayList(HookItem) = .empty,
    mcps: std.ArrayList(McpServerConfig) = .empty,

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

    /// Scan a directory of `<skill_dir>/SKILL.md` entries and register discovered skills.
    pub fn scanSkillsDir(self: *ExtensionsStore, dir_path: []const u8) !usize {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return 0;
        defer dir.close(io);
        var count: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const skill_md = try std.fs.path.join(a, &.{ dir_path, entry.name, "SKILL.md" });
            defer a.free(skill_md);
            const raw = std.Io.Dir.cwd().readFileAlloc(io, skill_md, a, .limited(64 << 10)) catch continue;
            defer a.free(raw);
            const desc = extractFrontmatterField(raw, "description");
            try self.skills.append(a, .{
                .id = try a.dupe(u8, entry.name),
                .name = try a.dupe(u8, entry.name),
                .path = try a.dupe(u8, skill_md),
                .description = try a.dupe(u8, desc),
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

fn extractFrontmatterField(raw: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \r\t");
        if (std.mem.startsWith(u8, t, key) and t.len > key.len and t[key.len] == ':') {
            return std.mem.trim(u8, t[key.len + 1 ..], " \"'\t");
        }
    }
    return "";
}

test "ExtensionsStore scans SKILL.md frontmatter and serializes without any plugins" {
    const a = std.testing.allocator;
    var ext: ExtensionsStore = .{ .allocator = a };
    defer ext.deinit();
    const json = try ext.toJsonAlloc();
    defer a.free(json);
    try std.testing.expectEqualStrings("{\"skills\":[],\"hooks\":[],\"mcps\":[]}", json);
    try std.testing.expectEqualStrings("fast zig skill", extractFrontmatterField("---\nname: foo\ndescription: \"fast zig skill\"\n---", "description"));
}
