const std = @import("std");
const b = @import("mod.zig");
const Str = []const u8;

pub fn canonical(raw: Str) Str {
    return b.fallback(b.p.canonicalRuntimeId(raw), raw);
}

pub fn runtimeID(rt: b.p.RuntimeInfo) Str {
    return canonical(b.fallback(rt.ID, rt.Name));
}

/// Runtime ids in display order. The model picker and the terminal "+" menu read this one list.
pub const runtime_order = [_]Str{ "codex", "agy", "claude", "dim", "pi", "opencode" };

pub fn runtimeName(id: Str) Str {
    inline for (.{ .{ "codex", "OpenAI (Codex)" }, .{ "agy", "AGY" }, .{ "claude", "Claude Code" }, .{ "dim", "DimAgent" }, .{ "pi", "pi" }, .{ "opencode", "OpenCode" } }) |pair| {
        if (b.same(id, pair[0])) return pair[1];
    }
    return id;
}

pub fn isDefault(level: Str) bool {
    return level.len == 0 or std.ascii.eqlIgnoreCase(level, "default");
}

pub fn effortLabel(s: *const b.WorkbenchState, level: Str) Str {
    if (isDefault(level)) return s.tr("Default", "默认");
    inline for (.{ .{ "low", "Low", "低" }, .{ "medium", "Medium", "中" }, .{ "high", "High", "高" }, .{ "xhigh", "Extra high", "极高" }, .{ "max", "Max", "最大" }, .{ "ultra", "Ultra", "Ultra" } }) |v| {
        if (std.ascii.eqlIgnoreCase(v[0], level)) return s.tr(v[1], v[2]);
    }
    return level;
}

pub fn effortDescription(s: *const b.WorkbenchState, level: Str) Str {
    inline for (.{
        .{ "low", "Fast responses with light reasoning for quick edits.", "轻量思考、更快响应，适合简单查询与快速修改。" },
        .{ "medium", "Balanced speed and reasoning depth for daily tasks.", "兼顾响应速度与推理质量，适合日常开发任务。" },
        .{ "high", "Deep reasoning for architecture and multi-file refactoring.", "深度推理，适合架构设计与跨文件复杂重构。" },
        .{ "xhigh", "Extended reasoning budget for tough debugging and design.", "更高思考预算，适合疑难排查与复杂方案推演。" },
        .{ "max", "Maximum thinking budget for the hardest tasks.", "最大思考深度，倾注全部推理预算攻克难题。" },
        .{ "ultra", "Maximum reasoning with automatic task delegation.", "极致思考深度，并支持自动拆解与委派复杂任务。" },
    }) |v| if (std.ascii.eqlIgnoreCase(level, v[0])) return s.tr(v[1], v[2]);
    return s.tr("Use the CLI or model's built-in default thinking level.", "使用 CLI 或模型内置的默认思考深度。");
}

fn displayName(a: std.mem.Allocator, name: Str, id: Str) !Str {
    if (name.len != 0 and !b.same(name, id)) return name;
    if (std.mem.indexOfAny(u8, id, "-_") == null) return id;
    const label = try a.dupe(u8, id);
    var word_start = true;
    for (label) |*ch| {
        if (ch.* == '-' or ch.* == '_') {
            ch.* = ' ';
            word_start = true;
        } else {
            if (word_start) ch.* = std.ascii.toUpper(ch.*);
            word_start = false;
        }
    }
    if (std.mem.startsWith(u8, label, "Gpt ")) @memcpy(label[0..3], "GPT");
    return label;
}

pub const Row = struct {
    choice: b.Model,
    label: Str,
    resolved: Str = "",
    aliases: []const Str = &.{},
    levels: []const Str = &.{},
    default_effort: Str = "",
    service_tiers: []const b.p.ServiceTierOption = &.{},
    default_service_tier: Str = "",
    orchestrator: ?b.p.OrchestratorRoleOptions = null,
    context: i64 = 0,
    is_default: bool = false,

    fn fromInfo(runtime: Str, m: b.p.ModelInfo) Row {
        return .{
            .choice = .{ .runtime = runtime, .model = m.id, .provider = m.custom_provider_id },
            .label = m.name,
            .levels = m.efforts orelse &.{},
            .default_effort = m.default_effort,
            .service_tiers = m.service_tiers orelse &.{},
            .default_service_tier = m.default_service_tier,
            .orchestrator = m.orchestrator,
            .is_default = m.is_default,
            .resolved = m.resolved_id,
            .aliases = m.aliases orelse &.{},
            .context = if (m.context_window) |cw| if (cw.default > 0) cw.default else cw.max else 0,
        };
    }

    pub fn matches(row: Row, m: b.Model) bool {
        if (!b.same(row.choice.runtime, canonical(m.runtime))) return false;
        if (!b.same(row.choice.provider, m.provider)) return false;
        if (m.model.len == 0) return row.is_default;
        if (b.same(row.choice.model, m.model) or b.same(row.resolved, m.model)) return true;
        for (row.aliases) |alias| if (b.same(alias, m.model)) return true;
        return false;
    }

    pub fn builtinEffort(row: Row) Str {
        for ([_]Str{ row.default_effort, "high", "medium" }) |pref| {
            for (row.levels) |level| if (!isDefault(level) and b.same(pref, level)) return level;
        }
        for (row.levels) |level| if (!isDefault(level)) return level;
        return "";
    }

    pub fn effort(row: Row, preferred: Str) Str {
        for (row.levels) |level| if (!isDefault(level) and b.same(preferred, level)) return level;
        return row.builtinEffort();
    }

    /// The same provider deployment may be exposed with a qualified ID, a
    /// resolved ID, or an alias on a different execution agent.
    pub fn sameDeployment(row: Row, other: Row) bool {
        if (!b.same(row.choice.provider, other.choice.provider)) return false;
        for ([_]Str{ other.choice.model, other.resolved }) |model| {
            if (model.len != 0 and row.matches(.{ .runtime = row.choice.runtime, .provider = row.choice.provider, .model = model })) return true;
        }
        for (other.aliases) |alias| {
            if (alias.len != 0 and row.matches(.{ .runtime = row.choice.runtime, .provider = row.choice.provider, .model = alias })) return true;
        }
        return false;
    }

    pub fn brandSlug(row: Row) Str {
        return b.rich.ai_logo.catalogModelBrandSlug(b.fallback(row.choice.provider, row.choice.runtime), row.choice.model, row.label);
    }
};

// Enabled settings can arrive before runtime discovery. Legacy providers without
// an explicit agent list inherit the daemon's protocol-compatible runtimes.
fn providerAgents(p: b.p.ProviderConfig) []const Str {
    if (p.agents) |agents| if (agents.len > 0) return agents;
    const api = std.mem.trim(u8, p.api, " \r\n\t");
    inline for (.{ "anthropic", "anthropic-messages", "claude" }) |name|
        if (std.ascii.eqlIgnoreCase(api, name)) return &.{ "claude", "dim", "pi", "opencode" };
    inline for (.{ "google", "gemini", "google-generative-ai" }) |name|
        if (std.ascii.eqlIgnoreCase(api, name)) return &.{ "dim", "pi", "opencode" };
    inline for (.{ "multi", "multi-protocol", "magpie", "magpie-gateway", "opencode-go", "opencode_go", "opencode" }) |name|
        if (std.ascii.eqlIgnoreCase(api, name)) return &.{ "codex", "claude", "dim", "pi", "opencode" };
    return &.{ "codex", "dim", "pi", "opencode" };
}

pub const Group = struct {
    key: u64,
    name: Str,
    provider_id: Str,
    custom: bool,
    rows: std.ArrayList(Row) = .empty,
};

pub const Catalog = struct {
    groups: std.ArrayList(Group) = .empty,
    a: std.mem.Allocator,

    pub fn groupKey(id: Str, custom: bool) u64 {
        return b.keyId(if (custom) b.id("rail.provider") else b.id("rail.runtime"), id);
    }

    fn group(cat: *Catalog, id: Str, custom: bool, name: Str) !*Group {
        const key = groupKey(id, custom);
        for (cat.groups.items) |*g| if (g.key == key) return g;
        const g = try cat.groups.addOne(cat.a);
        g.* = .{ .key = key, .name = name, .provider_id = id, .custom = custom };
        return g;
    }

    pub fn find(cat: Catalog, selected: b.Model) ?Row {
        for (cat.groups.items) |g| for (g.rows.items) |row| {
            if (row.matches(selected)) return row;
        };
        return null;
    }

    pub fn init(f: *b.Frame, selected: b.Model, full: bool) !Catalog {
        var cat = Catalog{ .a = f.c.temp() };
        var known: std.AutoHashMapUnmanaged(u64, void) = .empty;
        // Keep discovery order deterministic even when the daemon returns a map.
        if (full) for (runtime_order) |id| {
            for (f.s.runtimes) |rt| if (b.same(runtimeID(rt), id)) {
                _ = try cat.group(id, false, runtimeName(id));
                break;
            };
        };
        for (f.s.runtimes) |rt| {
            const id = runtimeID(rt);
            if (id.len == 0 or (!full and !b.same(id, selected.runtime))) continue;
            if (full) _ = try cat.group(id, false, runtimeName(id));
            for (rt.Models orelse &.{}) |m| {
                if (m.id.len == 0) continue;
                var row = Row.fromInfo(id, m);
                if (!full and !row.matches(selected)) continue;
                row.label = try displayName(cat.a, m.name, m.id);
                const custom = m.custom_provider_id;
                const g = if (custom.len == 0) try cat.group(id, false, runtimeName(id)) else try cat.group(custom, true, custom);
                if ((try known.getOrPut(cat.a, b.composer.modelKey(row.choice))).found_existing) continue;
                try g.rows.append(cat.a, row);
                if (!full) return cat;
            }
        }
        if (f.store.settings) |sets| for (sets.value.settings.model_providers orelse &.{}) |p| {
            if (!p.enabled or (!full and !b.same(p.id, selected.provider))) continue;
            const g = try cat.group(p.id, true, p.id);
            g.name = b.fallback(p.name, p.id);
            for (p.models orelse &.{}) |m| {
                if (!m.enabled or m.is_group or m.id.len == 0) continue;
                const qualified = try std.fmt.allocPrint(cat.a, "{s}/{s}", .{ p.id, m.id });
                if (!full and !b.same(qualified, selected.model) and !b.same(m.id, selected.model)) continue;
                for (providerAgents(p)) |agent| {
                    const runtime = b.p.canonicalRuntimeId(agent);
                    if (runtime.len == 0 or (!full and !b.same(runtime, selected.runtime))) continue;
                    if (m.agents) |agents| if (agents.len > 0) {
                        for (agents) |allowed| {
                            if (b.same(runtime, canonical(allowed))) break;
                        } else continue;
                    };
                    const choice = b.Model{ .runtime = runtime, .model = qualified, .provider = p.id };
                    const key = b.composer.modelKey(choice);
                    if ((try known.getOrPut(cat.a, key)).found_existing) continue;
                    const bare = b.Model{ .runtime = runtime, .model = m.id, .provider = p.id };
                    if (known.contains(b.composer.modelKey(bare))) continue;
                    try g.rows.append(cat.a, .{
                        .choice = choice,
                        .resolved = m.id,
                        .label = try displayName(cat.a, m.name, m.id),
                        .levels = m.efforts orelse &.{},
                        .service_tiers = m.service_tiers orelse &.{},
                        .default_service_tier = m.default_service_tier,
                        .context = m.context_window,
                    });
                }
            }
        };
        if (selected.model.len > 0 and cat.find(selected) == null) {
            const custom = selected.provider.len != 0;
            // A click later in this paint can replace the draft's string arena.
            const choice = b.Model{ .runtime = try cat.a.dupe(u8, selected.runtime), .provider = try cat.a.dupe(u8, selected.provider), .model = try cat.a.dupe(u8, selected.model) };
            const id = b.fallback(choice.provider, choice.runtime);
            const g = try cat.group(id, custom, if (custom) id else runtimeName(id));
            try g.rows.append(cat.a, .{ .choice = choice, .label = try displayName(cat.a, "", choice.model) });
        }
        return cat;
    }
};
