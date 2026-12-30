//! A small typed projection lets thread creation skip all provider catalogs.
const std = @import("std");
const agents = @import("../runtime/title.zig");
const efforts = @import("../runtime/effort.zig");
const string = @import("projects.zig").string;
const Str = []const u8;
const Runtime = struct {
    runtime: Str = "",
    workspace_mode: Str = "",
    mode: Str = "",
    model: Str = "",
    effort: Str = "",
    service_tier: Str = "",
    orchestrator: ?std.json.Value = null,
};

const Section = struct { runtimes: ?std.json.ArrayHashMap(std.json.Value) = null };
const State = struct {
    settings: ?Section = null,
    runtimes: ?std.json.ArrayHashMap(std.json.Value) = null,
};

fn lookup(arena: std.mem.Allocator, state_json: Str, rt: Str) !Runtime {
    const state = try std.json.parseFromSliceLeaky(State, arena, state_json, .{ .ignore_unknown_fields = true });
    const list = (if (state.settings) |s| s.runtimes else state.runtimes) orelse return .{};
    const v = list.map.get(rt) orelse return .{};
    if (v != .object) return .{};
    var result: Runtime = .{};
    inline for (.{ "mode", "model", "effort", "service_tier" }) |key| {
        if (v.object.get(key)) |field| if (field == .string) {
            @field(result, key) = std.mem.trim(u8, field.string, " \t\r\n");
        };
    }
    if (v.object.get("orchestrator")) |obj| if (obj == .object) {
        result.orchestrator = obj;
    };
    return result;
}

pub const normalizeEffortLevel = efforts.normalize;

pub fn normalizeServiceTier(tier: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, tier, " \t\r\n");
    if (s.len == 0) return "";
    if (std.ascii.eqlIgnoreCase(s, "default") or std.ascii.eqlIgnoreCase(s, "standard")) return "default";
    if (std.ascii.eqlIgnoreCase(s, "fast") or std.ascii.eqlIgnoreCase(s, "priority")) return "fast";
    if (std.ascii.eqlIgnoreCase(s, "ultrafast")) return "ultrafast";
    return null;
}

pub fn normalizeWorkspaceMode(mode: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, mode, " \t\r\n");
    if (s.len == 0) return "";
    if (std.ascii.eqlIgnoreCase(s, "local")) return "local";
    if (std.ascii.eqlIgnoreCase(s, "worktree")) return "worktree";
    if (std.ascii.eqlIgnoreCase(s, "agenticfs")) return "agenticfs";
    if (std.ascii.eqlIgnoreCase(s, "isolated")) return "isolated";
    return null;
}

/// The project inspector and thread.create must agree on all inherited values.
pub fn resolve(arena: std.mem.Allocator, state_json: Str, project: std.json.Value, requested: Str) !Runtime {
    const saved = string(project, "DefaultRuntime");
    const chosen = if (requested.len != 0) requested else if (agents.isKnownRuntime(saved)) saved else "codex";
    if (!agents.isKnownRuntime(chosen)) return error.InvalidParams;
    const rt = try std.ascii.allocLowerString(arena, chosen);
    var cfg = try lookup(arena, state_json, rt);
    cfg.runtime = rt;
    const workspace = @import("shared").protocol.projectWorkspaceMode(normalizeWorkspaceMode(string(project, "WorkspaceMode")) orelse "");
    cfg.workspace_mode = if (workspace.len == 0) "local" else workspace;
    cfg.effort = normalizeEffortLevel(cfg.effort) orelse "";
    cfg.service_tier = normalizeServiceTier(cfg.service_tier) orelse "";
    if (saved.len == 0 or std.ascii.eqlIgnoreCase(saved, rt)) {
        const model = string(project, "DefaultModel");
        const effort = normalizeEffortLevel(string(project, "DefaultEffort")) orelse "";
        const tier = normalizeServiceTier(string(project, "DefaultServiceTier")) orelse "";
        if (model.len != 0) {
            cfg.effort = efforts.inherited(cfg.model, model, cfg.effort);
            cfg.model = model;
        }
        if (effort.len != 0) cfg.effort = effort;
        if (tier.len != 0) cfg.service_tier = tier;
    }
    cfg.effort = efforts.forRuntime(rt, cfg.effort);
    if (!agents.runtimeSupportsSpeed(rt)) {
        cfg.service_tier = "";
    } else if (cfg.service_tier.len == 0) cfg.service_tier = "default";
    return cfg;
}
