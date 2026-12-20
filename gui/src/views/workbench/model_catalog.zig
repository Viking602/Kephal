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
    inline for (.{ .{ "codex", "OpenAI (Codex)" }, .{ "agy", "AGY" }, .{ "claude", "Claude Code" }, .{ "dim", "DimAgent" }, .{ "pi", "Pi" }, .{ "opencode", "OpenCode" } }) |pair| {
        if (b.same(id, pair[0])) return pair[1];
    }
    return id;
}

pub fn isDefault(level: Str) bool {
    return level.len == 0 or std.ascii.eqlIgnoreCase(level, "default");
}

pub fn effortLabel(s: *const b.WorkbenchState, level: Str) Str {
    if (isDefault(level)) return s.tr("Default", "默认");
    inline for (.{ .{ "low", "Low", "低" }, .{ "medium", "Medium", "中" }, .{ "high", "High", "高" }, .{ "xhigh", "Extra high", "极高" }, .{ "max", "Max", "最大" }, .{ "ultra", "Ultra", "极致" }, .{ "persistent", "Persistent", "持续" } }) |v| {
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
        .{ "persistent", "Keep working on long tasks. May use your allowance faster.", "持续推进长任务，可能更快消耗额度。" },
    }) |v| if (std.ascii.eqlIgnoreCase(level, v[0])) return s.tr(v[1], v[2]);
    return s.tr("Use the CLI or model's built-in default thinking level.", "使用 CLI 或模型内置的默认思考深度。");
}

fn displayName(a: std.mem.Allocator, name: Str, id: Str) !Str {
    return b.app.model_name.resolveDisplayName(a, name, id);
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
    codex_oauth: bool = false,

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
        for (row.levels) |level| if (!isDefault(level) and !b.same(level, "persistent")) return level;
        return "";
    }

    pub fn effort(row: Row, preferred: Str) Str {
        for (row.levels) |level| if (!isDefault(level) and b.same(preferred, level)) return level;
        return row.builtinEffort();
    }

    /// The same provider deployment may be exposed with a qualified ID, a
    /// resolved ID, or an alias on a different execution agent.
    /// Policy:
    /// - Third-party custom providers (`provider.len > 0`) may switch across all non-AGY agents.
    /// - Among built-in OAuth logins, ONLY Codex OAuth (`codex_oauth`) may share across agents.
    /// - All other built-in OAuth runtimes (AGY, Claude Code, DimAgent, Pi, OpenCode) never share across agents.
    pub fn sameDeployment(row: Row, other: Row) bool {
        if (!b.same(row.choice.provider, other.choice.provider)) return false;
        if (row.choice.provider.len == 0) {
            if (row.codex_oauth and other.codex_oauth) {
                // Shared Codex OAuth deployment across codex + dim/pi/opencode.
            } else if (!b.same(row.choice.runtime, other.choice.runtime)) {
                return false;
            }
        }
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

/// Canonical agents eligible for third-party custom providers: every agent except `agy`.
pub const custom_provider_agents = b.p.custom_provider_agents;

/// Agents permitted to reuse shared Codex OAuth sessions (ONLY Codex OAuth may be shared; never `agy`).
pub const codex_oauth_shared_agents = [_]Str{ "dim", "pi", "opencode" };

pub fn opencodeInstalled(f: *const b.Frame) bool {
    for (f.s.runtimes) |rt| {
        if (b.same(runtimeID(rt), "opencode") and rt.Available) return true;
    }
    return false;
}

pub fn isOpenCodeGoId(raw: Str) bool {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(t, "opencode-go") or std.ascii.startsWithIgnoreCase(t, "opencode-go-");
}

pub fn isOpenCodeGoUrl(raw: Str) bool {
    const u = std.mem.trim(u8, raw, " \t\r\n");
    if (u.len == 0) return false;
    return b.contains(u, "/inference/go") or b.contains(u, "/zen/go");
}

pub fn isOpenCodeGoProvider(p: b.p.ProviderConfig) bool {
    return isOpenCodeGoId(p.id) or isOpenCodeGoUrl(p.base_url);
}

pub fn isOpenCodeGoProviderId(f: *const b.Frame, provider_id: Str) bool {
    if (provider_id.len == 0) return false;
    if (isOpenCodeGoId(provider_id)) return true;
    if (f.store.settings) |sets| for (sets.value.settings.model_providers orelse &.{}) |p| {
        if (b.same(p.id, provider_id)) return isOpenCodeGoProvider(p);
    };
    return false;
}

pub fn providerDisplayName(f: *const b.Frame, provider_id: Str) Str {
    if (f.store.settings) |sets| for (sets.value.settings.model_providers orelse &.{}) |p| {
        if (b.same(p.id, provider_id)) return b.fallback(p.name, p.id);
    };
    return provider_id;
}

fn modelAllowsRuntime(m: b.p.CustomModelEntry, runtime: Str) bool {
    if (m.agents) |agents| if (agents.len > 0) {
        for (agents) |allowed| {
            if (b.same(runtime, canonical(allowed))) return true;
        }
        return false;
    };
    return true;
}

fn appendProviderModelRow(
    cat: *Catalog,
    g: *Group,
    known: *std.AutoHashMapUnmanaged(u64, void),
    p: b.p.ProviderConfig,
    m: b.p.CustomModelEntry,
    qualified: Str,
    runtime: Str,
    selected: b.Model,
    full: bool,
) !void {
    if (runtime.len == 0 or b.same(runtime, "agy") or (!full and !b.same(runtime, selected.runtime))) return;
    if (!modelAllowsRuntime(m, runtime)) return;
    const choice = b.Model{ .runtime = runtime, .model = qualified, .provider = p.id };
    const key = b.composer.modelKey(choice);
    if ((try known.getOrPut(cat.a, key)).found_existing) return;
    const bare = b.Model{ .runtime = runtime, .model = m.id, .provider = p.id };
    if (known.contains(b.composer.modelKey(bare))) return;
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

pub const Group = struct {
    key: u64,
    name: Str,
    provider_id: Str,
    custom: bool,
    rows: std.ArrayList(Row) = .empty,
};

pub fn officialAccount(runtime_id: Str, account: b.p.AccountInfo) bool {
    if (!account.isUsable()) return false;
    const method = std.mem.trim(u8, account.auth_method, " \r\n\t");
    const endpoint = std.mem.trim(u8, account.endpoint, " \r\n\t");
    if (endpoint.len > 0 and !(std.ascii.eqlIgnoreCase(runtime_id, "dim") and std.ascii.eqlIgnoreCase(method, "oauth"))) return false;
    for ([_]Str{
        "custom_providers", "custom_provider",   "codex_bridge",
        "auth_token",       "api_key",           "apikey",
        "openai_api_key",   "anthropic_api_key", "gemini-api-key",
        "gemini_api_key",   "bearer",            "token",
        "none",             "unknown",
    }) |blocked| {
        if (std.ascii.eqlIgnoreCase(method, blocked)) return false;
    }
    return true;
}

fn providerConfigExpired(f: *const b.Frame, provider_id: Str) bool {
    if (provider_id.len == 0) return false;
    if (f.store.settings) |sets| for (sets.value.settings.model_providers orelse &.{}) |p| {
        if (b.same(p.id, provider_id)) return b.p.providerOAuthExpired(p, f.s.provider_oauth);
    };
    for (f.s.provider_oauth) |st| {
        if (b.same(st.provider_id, provider_id)) return st.isExpired();
    }
    return false;
}

pub fn selectionAccountExpired(f: *const b.Frame, selected: b.Model) bool {
    if (selected.provider.len > 0) return providerConfigExpired(f, selected.provider);
    const rt_id = canonical(selected.runtime);
    if (std.ascii.startsWithIgnoreCase(selected.model, "openai-codex/")) {
        // Shared Codex OAuth model on dim/pi/opencode (or Pi's own openai-codex OAuth).
        if (b.same(rt_id, "pi")) {
            for (f.s.runtimes) |rt| {
                if (b.same(runtimeID(rt), "pi")) {
                    if (rt.Account) |acc| {
                        if (b.p.modelBelongsToExpiredOAuthProvider("pi", selected.model, acc)) return true;
                        for (acc.oauth_providers orelse &.{}) |op| {
                            if (b.same(op.id, "openai-codex") and op.isUsable()) return false;
                        }
                    }
                    break;
                }
            }
        }
        for (f.s.runtimes) |rt| {
            if (!b.same(runtimeID(rt), "codex")) continue;
            if (rt.Account) |acc| return acc.isExpired() or !officialAccount("codex", acc);
            return false;
        }
    }
    for (f.s.runtimes) |rt| {
        if (!b.same(runtimeID(rt), rt_id)) continue;
        const acc = rt.Account orelse return false;
        if (b.same(rt_id, "opencode")) {
            return b.p.modelBelongsToExpiredOAuthProvider(rt_id, selected.model, acc);
        }
        if (b.same(rt_id, "pi")) {
            if (acc.isExpired()) return true;
            return b.p.modelBelongsToExpiredOAuthProvider(rt_id, selected.model, acc);
        }
        return acc.isExpired();
    }
    return false;
}

pub fn modelUsableForRuntime(f: *const b.Frame, rt: b.p.RuntimeInfo, m: b.p.ModelInfo) bool {
    const id = runtimeID(rt);
    if (m.custom_provider_id.len > 0) {
        return !providerConfigExpired(f, m.custom_provider_id);
    }
    const acc = rt.Account orelse return true;
    if (b.same(id, "opencode")) {
        return !b.p.modelBelongsToExpiredOAuthProvider(id, m.id, acc);
    }
    if (!rt.Available or acc.isExpired() or !officialAccount(id, acc)) return false;
    if (b.same(id, "pi") and b.p.modelBelongsToExpiredOAuthProvider(id, m.id, acc)) return false;
    return true;
}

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
        // Codex OAuth is shared with dim/pi/opencode by default (no toggle needed; all other OAuth runtimes stay isolated).
        const share_codex_oauth = true;
        const oc_installed = opencodeInstalled(f);
        for (f.s.runtimes) |rt| {
            const id = runtimeID(rt);
            const is_codex = b.same(id, "codex");
            const check_codex_shared = share_codex_oauth and is_codex and selected.provider.len == 0;
            if (id.len == 0 or (!full and !b.same(id, selected.runtime) and !check_codex_shared)) continue;
            if (full) _ = try cat.group(id, false, runtimeName(id));
            const codex_oauth_ready = is_codex and share_codex_oauth and rt.Available and
                (rt.Account == null or officialAccount("codex", rt.Account.?));
            for (rt.Models orelse &.{}) |m| {
                if (m.id.len == 0) continue;
                const custom = m.custom_provider_id;
                if (custom.len > 0 and b.same(id, "agy")) continue;
                if (!modelUsableForRuntime(f, rt, m)) continue;
                var row = Row.fromInfo(id, m);
                row.codex_oauth = is_codex and custom.len == 0;
                const label = try displayName(cat.a, m.name, m.id);
                row.label = label;
                const g = if (custom.len == 0)
                    try cat.group(id, false, runtimeName(id))
                else if (oc_installed and isOpenCodeGoProviderId(f, custom))
                    try cat.group("opencode", false, runtimeName("opencode"))
                else
                    try cat.group(custom, true, providerDisplayName(f, custom));
                if (full or row.matches(selected)) {
                    if (!(try known.getOrPut(cat.a, b.composer.modelKey(row.choice))).found_existing) {
                        try g.rows.append(cat.a, row);
                        if (!full) return cat;
                    }
                }
                // ONLY Codex OAuth may be shared with other agents (dim / pi / opencode) when enabled.
                if (row.codex_oauth and codex_oauth_ready) {
                    const qualified = try std.fmt.allocPrint(cat.a, "openai-codex/{s}", .{m.id});
                    const shared_levels = try m.sharedCodexEfforts(cat.a);
                    for (codex_oauth_shared_agents) |shared_rt| {
                        if (!full and !b.same(shared_rt, selected.runtime)) continue;
                        var srow = row;
                        srow.levels = shared_levels;
                        if (b.same(srow.default_effort, "persistent")) srow.default_effort = "";
                        srow.choice = .{ .runtime = shared_rt, .model = qualified, .provider = "" };
                        srow.resolved = m.id;
                        srow.is_default = false;
                        srow.codex_oauth = true;
                        if (!full and !srow.matches(selected)) continue;
                        if ((try known.getOrPut(cat.a, b.composer.modelKey(srow.choice))).found_existing) continue;
                        try g.rows.append(cat.a, srow);
                        if (!full) return cat;
                    }
                }
            }
        }
        if (f.store.settings) |sets| for (sets.value.settings.model_providers orelse &.{}) |p| {
            if (!p.enabled or (!full and !b.same(p.id, selected.provider))) continue;
            if (b.p.providerOAuthExpired(p, f.s.provider_oauth)) continue;
            const merge_into_opencode = oc_installed and isOpenCodeGoProvider(p);
            const g = if (merge_into_opencode)
                try cat.group("opencode", false, runtimeName("opencode"))
            else blk: {
                const grp = try cat.group(p.id, true, p.id);
                grp.name = b.fallback(p.name, p.id);
                break :blk grp;
            };
            const agents = b.p.providerAgents(p);
            for (p.models orelse &.{}) |m| {
                if (!m.enabled or m.is_group or m.id.len == 0) continue;
                const qualified = try std.fmt.allocPrint(cat.a, "{s}/{s}", .{ p.id, m.id });
                if (!full and !b.same(qualified, selected.model) and !b.same(m.id, selected.model)) continue;
                // When OpenCode Go is merged into OpenCode, prefer OpenCode as the default agent while keeping
                // all other non-AGY agents (Codex/Claude/Dim/Pi) shareable via OAuth in Quick Config.
                if (merge_into_opencode) {
                    for (agents) |agent| {
                        const runtime = b.p.canonicalRuntimeId(agent);
                        if (b.same(runtime, "opencode")) {
                            try appendProviderModelRow(&cat, g, &known, p, m, qualified, runtime, selected, full);
                            break;
                        }
                    }
                }
                for (agents) |agent| {
                    const runtime = b.p.canonicalRuntimeId(agent);
                    try appendProviderModelRow(&cat, g, &known, p, m, qualified, runtime, selected, full);
                }
            }
        };
        if (selected.model.len > 0 and cat.find(selected) == null and (!full or !selectionAccountExpired(f, selected))) {
            const custom = selected.provider.len != 0;
            // A click later in this paint can replace the draft's string arena.
            const choice = b.Model{ .runtime = try cat.a.dupe(u8, selected.runtime), .provider = try cat.a.dupe(u8, selected.provider), .model = try cat.a.dupe(u8, selected.model) };
            const merge_sel = custom and oc_installed and isOpenCodeGoProviderId(f, choice.provider);
            const g = if (merge_sel)
                try cat.group("opencode", false, runtimeName("opencode"))
            else blk: {
                const id = b.fallback(choice.provider, choice.runtime);
                break :blk try cat.group(id, custom, if (custom) providerDisplayName(f, id) else runtimeName(id));
            };
            try g.rows.append(cat.a, .{ .choice = choice, .label = try displayName(cat.a, "", choice.model) });
        }
        return cat;
    }
};

test "sameDeployment shares only Codex OAuth and third-party custom providers, never other OAuth runtimes" {
    const t = std.testing;

    // 1. Codex OAuth rows share across codex + dim/pi/opencode.
    const codex_row = Row{ .choice = .{ .runtime = "codex", .model = "gpt-5.4" }, .label = "GPT-5.4", .codex_oauth = true };
    const pi_shared = Row{ .choice = .{ .runtime = "pi", .model = "openai-codex/gpt-5.4" }, .resolved = "gpt-5.4", .label = "GPT-5.4", .codex_oauth = true };
    try t.expect(codex_row.sameDeployment(pi_shared));
    try t.expect(pi_shared.sameDeployment(codex_row));

    // 2. Non-Codex OAuth runtimes (e.g. Claude vs Pi, AGY vs Dim) NEVER share even with identical model IDs.
    const claude_row = Row{ .choice = .{ .runtime = "claude", .model = "claude-sonnet-4-6" }, .label = "Claude Sonnet 4.6" };
    const pi_claude = Row{ .choice = .{ .runtime = "pi", .model = "claude-sonnet-4-6" }, .label = "Claude Sonnet 4.6" };
    try t.expect(!claude_row.sameDeployment(pi_claude));
    try t.expect(!pi_claude.sameDeployment(claude_row));

    const agy_row = Row{ .choice = .{ .runtime = "agy", .model = "gemini-4-neon" }, .label = "Gemini 4 Neon" };
    const dim_row = Row{ .choice = .{ .runtime = "dim", .model = "gemini-4-neon" }, .label = "Gemini 4 Neon" };
    try t.expect(!agy_row.sameDeployment(dim_row));

    // 3. Third-party custom providers share across non-AGY agents.
    const custom_codex = Row{ .choice = .{ .runtime = "codex", .model = "or/gpt-5.4", .provider = "or" }, .resolved = "gpt-5.4", .label = "GPT-5.4" };
    const custom_claude = Row{ .choice = .{ .runtime = "claude", .model = "or/gpt-5.4", .provider = "or" }, .resolved = "gpt-5.4", .label = "GPT-5.4" };
    try t.expect(custom_codex.sameDeployment(custom_claude));

    // 4. Default agents for any custom provider API are all 5 non-AGY agents.
    const agents = b.p.providerAgents(.{ .id = "p", .api = "anthropic-messages" });
    try t.expectEqual(@as(usize, 5), agents.len);
    for (agents) |a| try t.expect(!b.same(a, "agy"));
}

test "displayName resolves raw OpenCode 2 model IDs into clean titles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try std.testing.expectEqualStrings("Big Pickle", try displayName(ar, "opencode/big-pickle", "opencode/big-pickle"));
    try std.testing.expectEqualStrings("DeepSeek V4.1 Flash Free", try displayName(ar, "opencode/deepseek-v4.1-flash-free", "opencode/deepseek-v4.1-flash-free"));
    try std.testing.expectEqualStrings("Nemotron 3.5 Super VL Free", try displayName(ar, "opencode/nemotron-3.5-super-vl-free", "opencode/nemotron-3.5-super-vl-free"));
    try std.testing.expectEqualStrings("DeepSeek V4.1 Flash 1214 Free", try displayName(ar, "DeepSeek V4.1 Flash 1214 Free", "opencode/deepseek-v4.1-flash-free"));
}

test "OpenCode Go merges into OpenCode when installed, keeps 5-agent sharing, and isolates free models" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "oc-merge-test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 600, 400, true);
    defer tester.deinit();

    const settings_json =
        \\{"settings":{"model_providers":[{"id":"opencode-go","name":"OpenCode Go","api":"multi","base_url":"https://opencode.ai/inference/go","enabled":true,"agents":["codex","claude","pi","dim","opencode"],"models":[{"id":"qwen4-max","name":"Qwen4 Max","enabled":true},{"id":"subq-savant-1.4-free","name":"SubQ Savant 1.4 Free","enabled":true}]}]}}
    ;
    store.settings = try std.json.parseFromSlice(b.p.SettingsState, a, settings_json, .{ .ignore_unknown_fields = true });

    const oc_models = [_]b.p.ModelInfo{
        .{ .id = "opencode/big-pickle", .name = "Big Pickle" },
        .{ .id = "opencode/subq-savant-1.4-free", .name = "SubQ Savant 1.4 Free" },
    };
    const installed_rts = [_]b.p.RuntimeInfo{
        .{ .ID = "opencode", .Name = "OpenCode", .Available = true, .Account = .{ .logged_in = false }, .Models = &oc_models },
    };
    work.runtimes = &installed_rts;

    var frame = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    const empty_sel = b.Model{ .runtime = "", .model = "" };
    const cat = try Catalog.init(&frame, empty_sel, true);

    // Merged into ONE built-in OpenCode group (no separate opencode-go group).
    try t.expectEqual(@as(usize, 1), cat.groups.items.len);
    const g = cat.groups.items[0];
    try t.expect(!g.custom);
    try t.expectEqualStrings("opencode", g.provider_id);

    // 2 built-in free models (opencode only) + 2 OpenCode Go models * 5 agents = 12 rows.
    try t.expectEqual(@as(usize, 12), g.rows.items.len);

    // Free models stay strictly on opencode (provider == "") and NEVER share with other agents or opencode-go.
    const free_subq = g.rows.items[1];
    try t.expectEqualStrings("opencode", free_subq.choice.runtime);
    try t.expectEqualStrings("", free_subq.choice.provider);
    try t.expectEqualStrings("opencode/subq-savant-1.4-free", free_subq.choice.model);
    var free_matches: usize = 0;
    for (g.rows.items) |cand| {
        if (free_subq.sameDeployment(cand)) free_matches += 1;
    }
    try t.expectEqual(@as(usize, 1), free_matches);

    // OpenCode Go models keep provider == "opencode-go", default to opencode first, and share across all 5 non-AGY agents.
    const go_qwen = g.rows.items[2];
    try t.expectEqualStrings("opencode", go_qwen.choice.runtime);
    try t.expectEqualStrings("opencode-go", go_qwen.choice.provider);
    try t.expectEqualStrings("opencode-go/qwen4-max", go_qwen.choice.model);
    var go_matches: usize = 0;
    for (g.rows.items) |cand| {
        if (go_qwen.sameDeployment(cand)) {
            try t.expect(!b.same(cand.choice.runtime, "agy"));
            go_matches += 1;
        }
    }
    try t.expectEqual(@as(usize, 5), go_matches);

    // Even with identical display/model tail ("subq-savant-1.4-free"), opencode-go NEVER collides with opencode built-in free.
    const go_subq = g.rows.items[7];
    try t.expectEqualStrings("opencode-go", go_subq.choice.provider);
    try t.expect(!go_subq.sameDeployment(free_subq));
    try t.expect(!free_subq.sameDeployment(go_subq));

    // When OpenCode is NOT installed, OpenCode Go remains its own standalone custom group.
    const missing_rts = [_]b.p.RuntimeInfo{
        .{ .ID = "opencode", .Name = "OpenCode", .Available = false, .Account = .{ .logged_in = false } },
    };
    work.runtimes = &missing_rts;
    const cat2 = try Catalog.init(&frame, empty_sel, true);
    var found_go_custom = false;
    for (cat2.groups.items) |grp| {
        if (grp.custom and b.same(grp.provider_id, "opencode-go")) {
            found_go_custom = true;
            try t.expectEqualStrings("OpenCode Go", grp.name);
            try t.expectEqual(@as(usize, 10), grp.rows.items.len);
        }
    }
    try t.expect(found_go_custom);
}
