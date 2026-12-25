//! Standard Model Picker for Settings (Agents default model, Title generator, Project defaults).
//! Mirrors `workbench/model_picker.zig` + `workbench/model_catalog.zig` 1:1:
//! - Left provider/runtime icon rail with sliding liquid active pill + quick "Add provider" jump
//! - Top search bar with instant filtering and custom model ID fallback row
//! - Virtualized `w.modelRow` list with brand logos, resolved display names, group headers/counts,
//!   sliding glass hover highlight, favorite stars, and keyboard navigation (Up/Down/Enter/Tab/Esc)
//! - Full provider sharing policy: Codex OAuth sharing, OpenCode Go merge into OpenCode when
//!   installed (while keeping OpenCode Go shareable to other non-AGY agents and OpenCode free
//!   models isolated), enabled third-party custom providers, and strict AGY isolation.
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const rich = @import("rich");
const m = @import("mod.zig");
const l = @import("controls.zig");
const thinking = @import("thinking_level.zig");
const w = ui.widgets;
const Rect = w.Rect;
const rect = w.rect;
const Str = m.Str;
const policy = @import("app").model_policy;

pub const runtime_order = policy.runtime_order;
pub const codex_oauth_shared_agents = policy.codex_oauth_shared_agents;
pub const custom_provider_agents = m.protocol.custom_provider_agents;

pub const PickerState = struct {
    active_key: u64 = 0,
    filter: u64 = m.id("settings.rail.all"),
    rail: core.virtual_list.VirtualList,
    list: core.virtual_list.VirtualList,
    reveal_selected: bool = false,
    focused_index: ?usize = null,
    hovered_row_key: ?u64 = null,

    pub fn init(a: std.mem.Allocator) PickerState {
        var rail = core.virtual_list.VirtualList.init(a);
        rail.setEstimatedHeight(36);
        var list = core.virtual_list.VirtualList.init(a);
        list.setEstimatedHeight(40);
        return .{ .rail = rail, .list = list };
    }

    pub fn deinit(self: *PickerState) void {
        self.rail.deinit();
        self.list.deinit();
    }

    pub fn resetForOpen(self: *PickerState, key: u64) void {
        self.active_key = key;
        self.filter = m.id("settings.rail.all");
        self.rail.scrollTo(0);
        self.list.scrollTo(0);
        self.reveal_selected = true;
        self.focused_index = null;
        self.hovered_row_key = null;
    }
};

pub const Options = struct {
    /// Direct API consumers can only select references from their own snapshot.
    direct_models: ?[]const m.protocol.BotModel = null,
    /// When set, constrains selectable models to those runnable by this canonical runtime
    /// (its native models + eligible shared Codex OAuth + eligible custom providers).
    scoped_runtime: ?Str = null,
    /// When true (with `scoped_runtime`), prepends a selectable "CLI default" row (`model = ""`).
    allow_cli_default: bool = false,
    /// When true, renders the effort capsule slider at the bottom of the popover.
    allow_effort: bool = false,
    /// Placeholder / empty display caption when no model is chosen.
    empty_label: Str = "",
    /// Show the `+` button in the left rail to jump straight to Model Providers settings.
    show_add_provider: bool = true,
};

pub const ResolvedModelMeta = struct {
    display_name: Str = "",
    provider_id: Str = "",
    brand_slug: Str = "",
    efforts: []const Str = &.{},
    default_effort: Str = "",
    service_tiers: []const m.protocol.ServiceTierOption = &.{},
    orchestrator: ?m.protocol.OrchestratorRoleOptions = null,
    default_model_name: Str = "",
};

pub const Row = struct {
    runtime: Str,
    source: Str = "",
    unavailable: bool = false,
    provider: Str = "",
    model: Str,
    resolved: Str = "",
    label: Str,
    subtitle_hint: Str = "",
    aliases: []const Str = &.{},
    levels: []const Str = &.{},
    default_effort: Str = "",
    service_tiers: []const m.protocol.ServiceTierOption = &.{},
    orchestrator: ?m.protocol.OrchestratorRoleOptions = null,
    is_cli_default: bool = false,
    codex_oauth: bool = false,

    pub fn brandSlug(self: Row) Str {
        const prov = m.fallback(self.provider, self.runtime);
        return rich.ai_logo.catalogModelBrandSlug(prov, m.fallback(self.resolved, self.model), self.label);
    }

    pub fn matches(self: Row, selected: m.ModelChoice, scoped_runtime: ?Str) bool {
        if (self.source.len != 0) return self.choice().directRef().eql(selected.directRef());
        if (self.is_cli_default) return selected.model.len == 0;
        if (selected.model.len == 0) return false;
        if (scoped_runtime == null and selected.provider.len > 0 and !m.equal(self.runtime, selected.provider) and !m.equal(self.provider, selected.provider)) {
            return false;
        }
        if (m.equal(self.model, selected.model)) return true;
        if (self.resolved.len > 0 and m.equal(self.resolved, selected.model)) {
            if (self.provider.len == 0) return true;
            if (m.equal(self.provider, selected.provider)) return true;
        }
        for (self.aliases) |alias| {
            if (alias.len > 0 and m.equal(alias, selected.model)) return true;
        }
        return false;
    }

    fn choice(self: Row) m.ModelChoice {
        return .{ .source = self.source, .provider = m.fallback(self.runtime, self.provider), .model = self.model };
    }

    pub fn rowKey(self: Row) u64 {
        var h = std.hash.Wyhash.init(0x5345544d4f44454c);
        h.update(if (self.is_cli_default) "__cli_default__" else m.fallback(self.source, self.runtime));
        h.update("\x00");
        h.update(self.provider);
        h.update("\x00");
        h.update(self.model);
        return h.final();
    }
};

pub const Group = struct {
    key: u64,
    name: Str,
    provider_id: Str,
    custom: bool,
    rows: std.ArrayList(Row) = .empty,
};

pub const Catalog = struct {
    groups: std.ArrayList(*Group) = .empty,
    a: std.mem.Allocator,

    pub fn groupKey(id: Str, custom: bool) u64 {
        return m.keyed(if (custom) m.id("settings.rail.provider") else m.id("settings.rail.runtime"), id);
    }

    fn ensureGroup(self: *Catalog, id: Str, custom: bool, name: Str) !*Group {
        const key = groupKey(id, custom);
        for (self.groups.items) |g| if (g.key == key) return g;
        const g = try self.a.create(Group);
        errdefer self.a.destroy(g);
        g.* = .{ .key = key, .name = name, .provider_id = id, .custom = custom };
        try self.groups.append(self.a, g);
        return g;
    }

    pub fn find(self: Catalog, selected: m.ModelChoice, scoped_runtime: ?Str) ?Row {
        for (self.groups.items) |g| for (g.rows.items) |row| {
            if (row.matches(selected, scoped_runtime)) return row;
        };
        return null;
    }
};

const runtimeID = policy.runtimeID;

pub fn runtimeName(id: Str) Str {
    for ([_][2]Str{
        .{ "codex", "Codex" },
        .{ "agy", "AGY" },
        .{ "claude", "Claude Code" },
        .{ "dim", "DimAgent" },
        .{ "pi", "Pi" },
        .{ "opencode", "OpenCode" },
    }) |pair| {
        if (m.equal(id, pair[0])) return pair[1];
    }
    return id;
}

const isOpenCodeGoId = policy.isOpenCodeGoId;

const isOpenCodeGoProvider = policy.isOpenCodeGoProvider;

fn isOpenCodeGoProviderId(s: *const m.SettingsState, provider_id: Str) bool {
    return policy.isOpenCodeGoProviderId(s.data.settings.model_providers orelse &.{}, provider_id);
}

const opencodeInstalled = policy.opencodeInstalled;

fn providerDisplayName(s: *const m.SettingsState, provider_id: Str) Str {
    for (s.data.settings.model_providers orelse &.{}) |p| {
        if (m.equal(p.id, provider_id)) return m.fallback(p.name, p.id);
    }
    if (isOpenCodeGoId(provider_id)) return "OpenCode Go";
    return provider_id;
}

const providerAgents = m.protocol.providerAgents;

const providerAllowsRuntime = policy.providerAllowsRuntime;

const modelAllowsRuntime = policy.modelAllowsRuntime;

const officialAccount = policy.officialAccount;

fn accounts(s: *const m.SettingsState) policy.Accounts {
    return .{ .runtimes = s.data.runtimes, .providers = s.data.settings.model_providers orelse &.{}, .oauth = s.data.provider_oauth };
}

fn currentChoiceExpired(s: *const m.SettingsState, rt_id: Str, model_id: Str) bool {
    const state = accounts(s);
    const parts = splitQualified(model_id);
    if (parts.prefix.len > 0 and !m.equal(parts.prefix, "openai-codex") and !m.equal(parts.prefix, rt_id) and state.providerExpired(parts.prefix)) return true;
    return state.runtimeExpired(rt_id, model_id);
}

const isSharedCodexTarget = policy.isSharedCodexTarget;

const dedupeKey = policy.dedupeKey;

fn defaultCrossRuntimeForProvider(s: *const m.SettingsState, p: m.protocol.ProviderConfig, model: m.protocol.CustomModelEntry, preferred: Str, oc_installed: bool) ?Str {
    const agents = providerAgents(p);
    if (preferred.len > 0 and !m.equal(preferred, "agy")) {
        for (agents) |ag| {
            const rt = m.protocol.canonicalRuntimeId(ag);
            if (m.equal(rt, preferred) and modelAllowsRuntime(model, rt)) return rt;
        }
    }
    if (oc_installed and isOpenCodeGoProvider(p)) {
        for (agents) |ag| {
            const rt = m.protocol.canonicalRuntimeId(ag);
            if (m.equal(rt, "opencode") and modelAllowsRuntime(model, rt)) return rt;
        }
    }
    for (s.data.runtimes) |rt_info| {
        if (!rt_info.Available) continue;
        const rid = runtimeID(rt_info);
        if (rid.len == 0 or m.equal(rid, "agy")) continue;
        for (agents) |ag| {
            if (m.equal(m.protocol.canonicalRuntimeId(ag), rid) and modelAllowsRuntime(model, rid)) return rid;
        }
    }
    for (agents) |ag| {
        const rt = m.protocol.canonicalRuntimeId(ag);
        if (rt.len > 0 and !m.equal(rt, "agy") and modelAllowsRuntime(model, rt)) return rt;
    }
    return null;
}

fn splitQualified(model_id: Str) struct { prefix: Str, rest: Str } {
    if (std.mem.indexOfScalar(u8, model_id, '/')) |slash| {
        if (slash > 0 and slash + 1 < model_id.len) {
            return .{ .prefix = model_id[0..slash], .rest = model_id[slash + 1 ..] };
        }
    }
    return .{ .prefix = "", .rest = model_id };
}

const findRuntime = policy.findRuntime;

/// Builds the full standard Model Picker catalog for Settings.
/// - When `opts.scoped_runtime` is set (Agents -> Default model): shows that agent's native
///   models (plus CLI default if enabled), eligible Codex OAuth shared models, and eligible
///   enabled custom providers (including OpenCode Go OAuth).
/// - When `opts.scoped_runtime` is null (Title generator / Project defaults): shows all connected
///   runtimes & enabled custom providers following the exact workbench catalog rules.
pub fn buildCatalog(s: *const m.SettingsState, a: std.mem.Allocator, opts: Options, current: m.ModelChoice) !Catalog {
    var cat = Catalog{ .a = a };
    if (opts.direct_models) |models| {
        for (models) |model| {
            const ref = model.ref;
            const oauth = m.equal(ref.source, "codex_oauth");
            const group = try cat.ensureGroup(if (oauth) "codex" else ref.provider_id, !oauth, m.fallback(model.provider_name, ref.provider_id));
            try group.rows.append(a, .{
                .runtime = "",
                .source = ref.source,
                .provider = ref.provider_id,
                .model = ref.model_id,
                .label = m.fallback(model.label, ref.model_id),
                .unavailable = model.unavailable.len != 0,
            });
        }
        return cat;
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const oc_installed = opencodeInstalled(s.data.runtimes);

    if (opts.scoped_runtime) |raw_rt| {
        const rt_id = m.protocol.canonicalRuntimeId(raw_rt);
        const own_group = try cat.ensureGroup(rt_id, false, runtimeName(rt_id));
        const rt_opt = findRuntime(s.data.runtimes, rt_id);

        // 1. Optional CLI default row at the top of the runtime's own group.
        if (opts.allow_cli_default) {
            var default_model_name: Str = "";
            if (rt_opt) |rt| {
                const models = rt.Models orelse &.{};
                var def_m: ?m.protocol.ModelInfo = null;
                for (models) |mi| {
                    if (!accounts(s).usable(rt, mi)) continue;
                    if (mi.is_default and mi.custom_provider_id.len == 0) {
                        def_m = mi;
                        break;
                    }
                    if (def_m == null and mi.custom_provider_id.len == 0) def_m = mi;
                }
                if (def_m) |dm| {
                    default_model_name = try m.model_name.resolveDisplayName(a, dm.name, dm.id);
                }
            }
            try own_group.rows.append(a, .{
                .runtime = rt_id,
                .model = "",
                .label = s.local("CLI default", "CLI 默认模型"),
                .subtitle_hint = default_model_name,
                .is_cli_default = true,
            });
        }

        // 2. Native models (and any daemon-discovered custom models) belonging to this runtime.
        if (rt_opt) |rt| {
            for (rt.Models orelse &.{}) |mi| {
                if (mi.id.len == 0) continue;
                const custom = mi.custom_provider_id;
                if (custom.len > 0 and m.equal(rt_id, "agy")) continue;
                if (!accounts(s).usable(rt, mi)) continue;
                const g = if (custom.len == 0)
                    own_group
                else if (oc_installed and m.equal(rt_id, "opencode") and isOpenCodeGoProviderId(s, custom))
                    own_group
                else
                    try cat.ensureGroup(custom, true, providerDisplayName(s, custom));
                const dkey = try dedupeKey(a, custom, mi.id);
                if ((try seen.getOrPut(a, dkey)).found_existing) continue;
                const resolved = if (mi.resolved_id.len > 0) mi.resolved_id else splitQualified(mi.id).rest;
                const resolved_dkey = try dedupeKey(a, custom, resolved);
                _ = try seen.getOrPut(a, resolved_dkey);
                try g.rows.append(a, .{
                    .runtime = rt_id,
                    .provider = custom,
                    .model = mi.id,
                    .resolved = resolved,
                    .label = try m.model_name.resolveDisplayName(a, mi.name, mi.id),
                    .aliases = mi.aliases orelse &.{},
                    .levels = mi.efforts orelse &.{},
                    .default_effort = mi.default_effort,
                    .service_tiers = mi.service_tiers orelse &.{},
                    .orchestrator = mi.orchestrator,
                    .codex_oauth = m.equal(rt_id, "codex") and custom.len == 0,
                });
            }
        }

        // 3. Codex OAuth sharing (dim / pi / opencode only).
        if (isSharedCodexTarget(rt_id)) {
            if (findRuntime(s.data.runtimes, "codex")) |codex_rt| {
                const codex_ready = codex_rt.Available and (codex_rt.Account == null or officialAccount("codex", codex_rt.Account.?));
                if (codex_ready) {
                    var codex_group: ?*Group = null;
                    for (codex_rt.Models orelse &.{}) |mi| {
                        if (mi.id.len == 0 or mi.custom_provider_id.len > 0) continue;
                        const qualified = try std.fmt.allocPrint(a, "openai-codex/{s}", .{mi.id});
                        const dkey = try dedupeKey(a, "", qualified);
                        if ((try seen.getOrPut(a, dkey)).found_existing) continue;
                        const g = codex_group orelse blk: {
                            const grp = try cat.ensureGroup("codex", false, runtimeName("codex"));
                            codex_group = grp;
                            break :blk grp;
                        };
                        try g.rows.append(a, .{
                            .runtime = rt_id,
                            .provider = "",
                            .model = qualified,
                            .resolved = mi.id,
                            .label = try m.model_name.resolveDisplayName(a, mi.name, mi.id),
                            .aliases = mi.aliases orelse &.{},
                            .levels = try mi.sharedCodexEfforts(a),
                            .default_effort = if (m.equal(mi.default_effort, "persistent")) "" else mi.default_effort,
                            .service_tiers = mi.service_tiers orelse &.{},
                            .codex_oauth = true,
                        });
                    }
                }
            }
        }

        // 4. Enabled custom providers (including OpenCode Go OAuth) eligible for this runtime.
        if (!m.equal(rt_id, "agy")) {
            for (s.data.settings.model_providers orelse &.{}) |p| {
                if (!p.enabled or !providerAllowsRuntime(p, rt_id)) continue;
                if (m.protocol.providerOAuthExpired(p, s.data.provider_oauth)) continue;
                const merge_into_opencode = oc_installed and m.equal(rt_id, "opencode") and isOpenCodeGoProvider(p);
                var grp_opt: ?*Group = null;
                for (p.models orelse &.{}) |cm| {
                    if (!cm.enabled or cm.is_group or cm.id.len == 0) continue;
                    if (!modelAllowsRuntime(cm, rt_id)) continue;
                    const qualified = try std.fmt.allocPrint(a, "{s}/{s}", .{ p.id, cm.id });
                    const q_key = try dedupeKey(a, p.id, qualified);
                    const b_key = try dedupeKey(a, p.id, cm.id);
                    if (seen.contains(q_key) or seen.contains(b_key)) continue;
                    try seen.put(a, q_key, {});
                    try seen.put(a, b_key, {});
                    const g = grp_opt orelse blk: {
                        const grp = if (merge_into_opencode)
                            own_group
                        else
                            try cat.ensureGroup(p.id, true, m.fallback(p.name, p.id));
                        grp_opt = grp;
                        break :blk grp;
                    };
                    try g.rows.append(a, .{
                        .runtime = rt_id,
                        .provider = p.id,
                        .model = qualified,
                        .resolved = cm.id,
                        .label = try m.model_name.resolveDisplayName(a, cm.name, cm.id),
                        .levels = cm.efforts orelse &.{},
                        .service_tiers = cm.service_tiers orelse &.{},
                    });
                }
            }
        }

        // 5. Preserve currently configured model if not present in discovered groups, with clean display name,
        //    unless its account/OAuth session is expired.
        if (current.model.len > 0 and cat.find(current, rt_id) == null and !currentChoiceExpired(s, rt_id, current.model)) {
            const parts = splitQualified(current.model);
            const is_codex_shared = m.equal(parts.prefix, "openai-codex");
            const is_custom = parts.prefix.len > 0 and !is_codex_shared and !m.equal(parts.prefix, rt_id);
            const g = if (is_codex_shared)
                try cat.ensureGroup("codex", false, runtimeName("codex"))
            else if (is_custom and oc_installed and m.equal(rt_id, "opencode") and isOpenCodeGoProviderId(s, parts.prefix))
                own_group
            else if (is_custom)
                try cat.ensureGroup(parts.prefix, true, providerDisplayName(s, parts.prefix))
            else
                own_group;
            try g.rows.append(a, .{
                .runtime = rt_id,
                .provider = if (is_custom) parts.prefix else "",
                .model = current.model,
                .resolved = parts.rest,
                .label = try m.model_name.resolveDisplayName(a, "", current.model),
                .codex_oauth = is_codex_shared,
            });
        }
        return cat;
    }

    // ── Cross-runtime mode (Title generator, Project default model) ──────────
    for (runtime_order) |rt_id| {
        const rt = findRuntime(s.data.runtimes, rt_id) orelse continue;
        const is_opencode = m.equal(rt_id, "opencode");
        const is_codex = m.equal(rt_id, "codex");
        if (is_opencode and !rt.Available) continue;
        if (!is_opencode and rt.Account != null and (!rt.Available or !officialAccount(rt_id, rt.Account.?))) continue;
        for (rt.Models orelse &.{}) |mi| {
            if (mi.id.len == 0) continue;
            const custom = mi.custom_provider_id;
            if (custom.len > 0 and m.equal(rt_id, "agy")) continue;
            if (!accounts(s).usable(rt, mi)) continue;
            const g = if (custom.len == 0)
                try cat.ensureGroup(rt_id, false, runtimeName(rt_id))
            else if (oc_installed and isOpenCodeGoProviderId(s, custom))
                try cat.ensureGroup("opencode", false, runtimeName("opencode"))
            else
                try cat.ensureGroup(custom, true, providerDisplayName(s, custom));
            const dkey = try dedupeKey(a, if (custom.len > 0) custom else rt_id, mi.id);
            if ((try seen.getOrPut(a, dkey)).found_existing) continue;
            const resolved = if (mi.resolved_id.len > 0) mi.resolved_id else splitQualified(mi.id).rest;
            try g.rows.append(a, .{
                .runtime = rt_id,
                .provider = custom,
                .model = mi.id,
                .resolved = resolved,
                .label = try m.model_name.resolveDisplayName(a, mi.name, mi.id),
                .aliases = mi.aliases orelse &.{},
                .levels = mi.efforts orelse &.{},
                .default_effort = mi.default_effort,
                .service_tiers = mi.service_tiers orelse &.{},
                .orchestrator = mi.orchestrator,
                .codex_oauth = is_codex and custom.len == 0,
            });
        }
    }

    for (s.data.settings.model_providers orelse &.{}) |p| {
        if (!p.enabled) continue;
        if (m.protocol.providerOAuthExpired(p, s.data.provider_oauth)) continue;
        const merge_into_opencode = oc_installed and isOpenCodeGoProvider(p);
        var grp_opt: ?*Group = null;
        for (p.models orelse &.{}) |cm| {
            if (!cm.enabled or cm.is_group or cm.id.len == 0) continue;
            const qualified = try std.fmt.allocPrint(a, "{s}/{s}", .{ p.id, cm.id });
            const q_key = try dedupeKey(a, p.id, qualified);
            const b_key = try dedupeKey(a, p.id, cm.id);
            if (seen.contains(q_key) or seen.contains(b_key)) continue;
            try seen.put(a, q_key, {});
            try seen.put(a, b_key, {});
            const target_rt = defaultCrossRuntimeForProvider(s, p, cm, current.provider, oc_installed) orelse continue;
            const g = grp_opt orelse blk: {
                const grp = if (merge_into_opencode)
                    try cat.ensureGroup("opencode", false, runtimeName("opencode"))
                else
                    try cat.ensureGroup(p.id, true, m.fallback(p.name, p.id));
                grp_opt = grp;
                break :blk grp;
            };
            try g.rows.append(a, .{
                .runtime = target_rt,
                .provider = p.id,
                .model = qualified,
                .resolved = cm.id,
                .label = try m.model_name.resolveDisplayName(a, cm.name, cm.id),
                .levels = cm.efforts orelse &.{},
                .service_tiers = cm.service_tiers orelse &.{},
            });
        }
    }

    if (current.model.len > 0 and cat.find(current, null) == null) {
        const parts = splitQualified(current.model);
        const rt_id = m.fallback(m.protocol.canonicalRuntimeId(current.provider), "codex");
        const is_custom = parts.prefix.len > 0 and !m.equal(parts.prefix, rt_id) and !m.equal(parts.prefix, "openai-codex");
        const g = if (is_custom and oc_installed and isOpenCodeGoProviderId(s, parts.prefix))
            try cat.ensureGroup("opencode", false, runtimeName("opencode"))
        else if (is_custom)
            try cat.ensureGroup(parts.prefix, true, providerDisplayName(s, parts.prefix))
        else
            try cat.ensureGroup(rt_id, false, runtimeName(rt_id));
        try g.rows.append(a, .{
            .runtime = rt_id,
            .provider = if (is_custom) parts.prefix else "",
            .model = current.model,
            .resolved = parts.rest,
            .label = try m.model_name.resolveDisplayName(a, "", current.model),
        });
    }
    return cat;
}

/// Resolves display name, brand slug, efforts, service tiers, and orchestrator metadata for a
/// runtime's configured model across native models, shared Codex OAuth, and custom providers.
pub fn resolveRuntimeModelMeta(s: *const m.SettingsState, a: std.mem.Allocator, runtime: Str, model_id: Str) !ResolvedModelMeta {
    const rt_id = m.protocol.canonicalRuntimeId(runtime);
    var out = ResolvedModelMeta{};
    const rt_opt = findRuntime(s.data.runtimes, rt_id);
    var def_model: ?m.protocol.ModelInfo = null;
    if (rt_opt) |rt| {
        const models = rt.Models orelse &.{};
        if (models.len > 0) def_model = models[0];
        for (models) |mi| {
            if (mi.is_default and mi.custom_provider_id.len == 0) {
                def_model = mi;
                break;
            }
        }
        if (def_model) |dm| {
            out.default_model_name = try m.model_name.resolveDisplayName(a, dm.name, dm.id);
        }
        if (model_id.len == 0) {
            if (def_model) |dm| {
                out.display_name = out.default_model_name;
                out.efforts = dm.efforts orelse &.{};
                out.default_effort = dm.default_effort;
                out.service_tiers = dm.service_tiers orelse &.{};
                out.orchestrator = dm.orchestrator;
            }
            out.brand_slug = rich.ai_logo.aiBrandSlug(rt_id);
            return out;
        }
        for (models) |mi| {
            if (m.equal(mi.id, model_id) or (mi.resolved_id.len > 0 and m.equal(mi.resolved_id, model_id))) {
                const disp = try m.model_name.resolveDisplayName(a, mi.name, mi.id);
                const prov = m.fallback(mi.custom_provider_id, rt_id);
                return .{
                    .display_name = disp,
                    .provider_id = mi.custom_provider_id,
                    .brand_slug = rich.ai_logo.catalogModelBrandSlug(prov, m.fallback(mi.resolved_id, mi.id), disp),
                    .efforts = mi.efforts orelse &.{},
                    .default_effort = mi.default_effort,
                    .service_tiers = mi.service_tiers orelse &.{},
                    .orchestrator = mi.orchestrator,
                    .default_model_name = out.default_model_name,
                };
            }
        }
    }
    if (model_id.len == 0) {
        out.brand_slug = rich.ai_logo.aiBrandSlug(rt_id);
        return out;
    }

    // Check shared Codex OAuth models (`openai-codex/<id>`).
    const parts = splitQualified(model_id);
    if (m.equal(parts.prefix, "openai-codex")) {
        if (findRuntime(s.data.runtimes, "codex")) |codex_rt| {
            for (codex_rt.Models orelse &.{}) |mi| {
                if (mi.custom_provider_id.len == 0 and m.equal(mi.id, parts.rest)) {
                    const disp = try m.model_name.resolveDisplayName(a, mi.name, mi.id);
                    return .{
                        .display_name = disp,
                        .provider_id = "codex",
                        .brand_slug = rich.ai_logo.catalogModelBrandSlug("codex", mi.id, disp),
                        .efforts = try mi.sharedCodexEfforts(a),
                        .default_effort = if (m.equal(mi.default_effort, "persistent")) "" else mi.default_effort,
                        .service_tiers = mi.service_tiers orelse &.{},
                        .default_model_name = out.default_model_name,
                    };
                }
            }
        }
    }

    // Check enabled custom providers (including OpenCode Go).
    if (!m.equal(rt_id, "agy")) {
        for (s.data.settings.model_providers orelse &.{}) |p| {
            if (!p.enabled) continue;
            for (p.models orelse &.{}) |cm| {
                if (!cm.enabled or cm.is_group or cm.id.len == 0) continue;
                const match_q = parts.prefix.len > 0 and m.equal(p.id, parts.prefix) and m.equal(cm.id, parts.rest);
                const match_bare = parts.prefix.len == 0 and m.equal(cm.id, model_id);
                if (match_q or match_bare) {
                    const disp = try m.model_name.resolveDisplayName(a, cm.name, cm.id);
                    return .{
                        .display_name = disp,
                        .provider_id = p.id,
                        .brand_slug = rich.ai_logo.catalogModelBrandSlug(p.id, cm.id, disp),
                        .efforts = cm.efforts orelse &.{},
                        .service_tiers = cm.service_tiers orelse &.{},
                        .default_model_name = out.default_model_name,
                    };
                }
            }
        }
    }

    // Fallback: parse raw model ID into human-readable name & brand slug.
    const disp = try m.model_name.resolveDisplayName(a, "", model_id);
    const prov = if (parts.prefix.len > 0) parts.prefix else rt_id;
    out.display_name = disp;
    out.provider_id = if (parts.prefix.len > 0 and !m.equal(parts.prefix, rt_id)) parts.prefix else "";
    out.brand_slug = rich.ai_logo.catalogModelBrandSlug(prov, parts.rest, disp);
    return out;
}

// ── Popover rendering (exact standard Model Picker chrome) ───────────────────

const Item = union(enum) {
    header: struct { group: *const Group, count: usize },
    model: struct { row: Row, group_name: Str = "", show_provider: bool = false },
    custom: struct { runtime: Str, model: Str },
};

const MenuCtx = struct {
    frame: *m.Frame,
    key: u64,
    opts: Options,
    selected: m.ModelChoice,
    catalog: Catalog,
    items: []const Item = &.{},
    result: ?m.ModelChoice = null,
    open: bool = true,
};

fn groupBadge(c: *w.UiContext, group: *const Group, mark: Rect, selected: bool) !void {
    if (!group.custom) return c.agentTile(group.provider_id, mark, selected);
    const pal = &c.palette;
    try c.border(mark, 7, if (selected) pal.accent_surface else pal.surface, if (selected) ui.theme.withAlpha(pal.accent, 0.30) else pal.border, 1);
    try c.runtimeBrand(group.provider_id, mark.inset(.all(mark.w * 0.22)), null);
}

fn textWidth(c: *w.UiContext, text: Str, px: f32, weight: ui.text.FontWeight) !f32 {
    var line = try c.text.layoutLines(c.temp(), text, .{ .px = px * c.scale, .weight = weight }, 0, .none, true);
    defer line.deinit();
    return line.metrics.width / c.scale;
}

fn containsFold(haystack: Str, needle: Str) bool {
    if (needle.len == 0) return true;
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn isFavorited(s: *const m.SettingsState, row: Row) bool {
    if (row.is_cli_default) return false;
    if (row.source.len != 0) {
        for (s.prefs.FavoriteBotModels orelse &.{}) |fav| if (fav.eql(row.choice().directRef())) return true;
        return false;
    }
    for (s.data.favorites) |fav| {
        const match_model = m.equal(fav.model, row.model) or (row.resolved.len > 0 and m.equal(fav.model, row.resolved));
        const match_prov = (row.provider.len > 0 and m.equal(fav.provider, row.provider)) or m.equal(fav.provider, row.runtime) or fav.provider.len == 0;
        if (match_model and match_prov) return true;
    }
    return false;
}

fn rowSubtitle(f: *m.Frame, row: Row, group_name: Str, show_provider: bool) !Str {
    if (row.is_cli_default) return row.subtitle_hint;
    if (row.orchestrator != null) {
        const tag = f.s.local("Planner · Executor", "规划 · 执行");
        if (show_provider and group_name.len > 0) return std.fmt.allocPrint(f.c.temp(), "{s} · {s}", .{ group_name, tag });
        return tag;
    }
    if (show_provider and group_name.len > 0) return group_name;
    return "";
}

fn railFilterButton(ctx: *MenuCtx, key: u64, r: Rect, icon: ?w.IconId, label: Str, group: ?*const Group) !void {
    const c = ctx.frame.c;
    const ps = &ctx.frame.s.model_picker;
    const v = try c.control(key, r, true);
    if (v.clicked) {
        ps.filter = key;
        ps.focused_index = null;
        ps.list.scrollTo(0);
        c.requestFrame();
    }
    const sel = ps.filter == key;
    const ht = try c.tween(w.childId(key, 777), if (!sel and v.hovered) 1.0 else 0.0, 0.14, .softEase);
    if (!sel and ht > 0.005) {
        const pal = c.palette;
        const hfill = if (pal.dark) ui.theme.rgba(255, 255, 255, 0.07 * ht) else ui.theme.withAlpha(ui.theme.mix(pal.surface_raised, pal.surface_hover, 0.30), 0.85 * ht);
        try c.border(r, 8, hfill, ui.theme.withAlpha(pal.border_subtle, ht), 1);
    }
    if (v.focused and c.focus_visible) try c.border(r, 8, @splat(0), c.palette.focus, 1);
    const side: f32 = if (group != null) 19 else if (icon == .star_filled) 14 else 11;
    const mark = rect(r.x + (r.w - side) / 2, r.y + (r.h - side) / 2, side, side);
    if (group) |g| {
        try groupBadge(c, g, mark, sel);
    } else if (icon) |glyph| {
        const active_ink = if (glyph == .star_filled) c.palette.warning else c.palette.accent;
        try c.icon(glyph, mark, if (sel) active_ink else c.palette.icon_muted);
    } else {
        const ink = if (sel) c.palette.accent else c.palette.icon_muted;
        for (0..4) |i| try c.box(rect(mark.x + 6.5 * @as(f32, @floatFromInt(i % 2)), mark.y + 6.5 * @as(f32, @floatFromInt(i / 2)), 4.5, 4.5), 1.2, ink);
    }
    if (v.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.45) try w.tooltip(c, r, label) else c.scheduleWake(0.45 - elapsed);
    }
}

fn paintRailGroup(c: *w.UiContext, index: usize, r: Rect) !void {
    const ctx: *MenuCtx = @ptrCast(@alignCast(c.user_data.?));
    const g = ctx.catalog.groups.items[index];
    try railFilterButton(ctx, g.key, rect(r.x + 5, r.y + 2, 32, 32), null, g.name, g);
}

fn paintRail(ctx: *MenuCtx, r: Rect) !void {
    const c = ctx.frame.c;
    const s = ctx.frame.s;
    const ps = &s.model_picker;
    try c.box(rect(r.x + 1, r.y + 1, @max(0, r.w - 2), @max(0, r.h - 2)), 12, ui.theme.withAlpha(c.palette.surface, if (c.palette.dark) 0.28 else 0.50));
    try c.box(rect(r.right() - 1, r.y + 1, 1, @max(0, r.h - 2)), 0, c.palette.border_subtle);

    const labels = [_]Str{ s.local("All models", "全部模型"), s.local("Favorites", "收藏") };
    const keys = [_]u64{ m.id("settings.rail.all"), m.id("settings.rail.favorites") };
    const icons = [_]?w.IconId{ null, .star_filled };
    const step: f32 = 36;
    const btn_h: f32 = 32;
    const footer_h: f32 = if (ctx.opts.show_add_provider) 38 else 6;
    const footer_y = r.bottom() - footer_h;
    const rail_first = c.scene.items.items.len;

    var static_rects: [2]Rect = undefined;
    for (labels, keys, icons, 0..) |lbl, key, ic, i| {
        static_rects[i] = rect(r.x + 5, r.y + 6 + step * @as(f32, @floatFromInt(i)), 32, btn_h);
        try railFilterButton(ctx, key, static_rects[i], ic, lbl, null);
    }
    const line = static_rects[1].bottom() + 4;
    if (ctx.catalog.groups.items.len > 0) {
        try c.box(rect(r.x + 10, line, 22, 1), 0, c.palette.border_subtle);
    }
    const list_r = rect(r.x, line + 4, r.w - 1, @max(0, footer_y - (line + 4)));
    try w.virtualListView(c, w.childId(ctx.key, m.id("rail.list")), list_r, &ps.rail, ctx.catalog.groups.items.len, paintRailGroup);

    // Sliding liquid active pill behind the active rail tile.
    var active_rel: ?Rect = null;
    for (keys, static_rects) |key, sr| {
        if (ps.filter == key) {
            active_rel = rect(sr.x - r.x, sr.y - r.y, sr.w, sr.h);
            break;
        }
    }
    if (active_rel == null) {
        for (ctx.catalog.groups.items, 0..) |g, idx| {
            if (g.key == ps.filter) {
                const row_y: f32 = (list_r.y - r.y) + @as(f32, @floatCast(ps.rail.rowOffset(idx) - ps.rail.scroll_y)) + 2;
                active_rel = rect(5, row_y, 32, 32);
                break;
            }
        }
    }
    if (active_rel) |rel| {
        const pill_motion = try c.liquidPill(w.childId(ctx.key, m.id("rail.pill")), ps.filter, rel, false, 0.08, c.focus_visible);
        var pill = pill_motion.bounds;
        pill.x += r.x;
        pill.y += r.y;
        const pill_clip = rect(r.x, r.y + 2, @max(0, r.w - 1), @max(0, footer_y - (r.y + 2)));
        if (!pill.intersect(pill_clip).isEmpty()) {
            const before_pill = c.scene.items.items.len;
            try c.scene.pushClip(c.pixels(pill_clip), 0);
            defer c.scene.popClip() catch unreachable;
            try pill_motion.paint(c, pill, 8, 1);
            const slice = c.scene.items.items[rail_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - rail_first);
        }
    }

    if (ctx.opts.show_add_provider) {
        const add = rect(r.x + 7, footer_y + 5, 28, 28);
        try c.box(rect(r.x + 1, footer_y, @max(0, r.w - 2), 1), 0, c.palette.border_subtle);
        const dash_ink = if (c.palette.dark) ui.theme.rgba(255, 255, 255, 0.22) else ui.theme.rgba(34, 26, 82, 0.22);
        for (0..4) |i| {
            const offset = 5 + 5 * @as(f32, @floatFromInt(i));
            for ([_]f32{ add.y, add.bottom() - 1 }) |y| try c.box(rect(add.x + offset, y, 3, 1), 0.5, dash_ink);
            for ([_]f32{ add.x, add.right() - 1 }) |x| try c.box(rect(x, add.y + offset, 1, 3), 0.5, dash_ink);
        }
        if ((try w.iconButton(c, w.childId(ctx.key, m.id("rail.add")), add, .plus, .{
            .tooltip = s.local("Add provider", "添加供应商"),
            .icon_size = 13,
            .icon_color = c.palette.accent,
        })).clicked) {
            ctx.open = false;
            try ctx.frame.emit(.{ .select_tab = .model_providers });
        }
    }
}

fn paintSearchField(c: *w.UiContext, id: u64, r: Rect, ed: *m.Editor, placeholder: Str) !w.EditorResult {
    const pal = c.palette;
    const focused = c.layout.focused == id;
    const hovered = c.hovered == id or r.contains(c.pointer);
    const has_text = ed.text().len > 0;
    const clear_id = w.childId(id, 99);
    const reveal = w.searchClearReveal(c, clear_id, has_text);
    const drop_d = @min(r.h, 30);
    const pull = (drop_d + 6) * reveal;
    const pill_r = rect(r.x, r.y, @max(56, r.w - pull), r.h);
    try ui.glass.paintSearchPill(c, pill_r, hovered, focused);
    try c.icon(.search, rect(pill_r.x + 11, pill_r.y + (pill_r.h - 13) / 2, 13, 13), if (focused) pal.accent else pal.icon_muted);
    const res = try w.textInput(c, id, rect(pill_r.x + 28, pill_r.y, @max(20, pill_r.w - 36), pill_r.h), ed, .{
        .borderless = true,
        .placeholder = placeholder,
        .font = .{ .px = 12.5 },
    });
    const clear_slot = rect(r.right() - drop_d, r.y + (r.h - drop_d) * 0.5, drop_d, drop_d);
    if (try w.searchClearAt(c, clear_id, pill_r.right(), clear_slot, has_text, null, true)) {
        try ed.setText("");
        _ = c.layout.setFocus(id);
        c.requestFrame();
        var next = res;
        next.changed = true;
        next.focused = true;
        return next;
    }
    return res;
}

fn paintListHoverBg(c: *w.UiContext, area: Rect) !void {
    const ctx: *MenuCtx = @ptrCast(@alignCast(c.user_data.?));
    const ps = &ctx.frame.s.model_picker;
    const items = ctx.items;
    var hover_target: ?Rect = null;
    const right_inset: f32 = 8;
    if (area.h > 0 and items.len > 0) {
        const win = ps.list.visibleRange(area.h, 0);
        const scroll_y = ps.list.scroll_y;
        const body_hit = rect(area.x, area.y, @max(0, area.w - right_inset), area.h);
        const pointer_in_body = body_hit.contains(c.pointer) and c.pressed == null;
        var content_y = win.first_y;
        for (win.first..win.last) |i| {
            const hh = ps.list.rowHeight(i);
            if (items[i] == .model) {
                const row = items[i].model.row;
                const rk = w.childId(ctx.key, row.rowKey());
                const row_top: f32 = area.y + @as(f32, @floatCast(content_y - scroll_y));
                const row_bot: f32 = row_top + @as(f32, @floatCast(hh));
                const pointer_hit = pointer_in_body and c.pointer.y >= row_top and c.pointer.y < row_bot;
                const control_hit = c.hovered == rk or c.hovered == w.childId(rk, 0);
                if (pointer_hit or (!pointer_in_body and control_hit)) {
                    ps.hovered_row_key = rk;
                    if (!row.matches(ctx.selected, ctx.opts.scoped_runtime)) {
                        hover_target = rect(0, @floatCast(content_y), @max(0, area.w - right_inset), @max(0, @as(f32, @floatCast(hh)) - 2));
                    }
                    break;
                }
            }
            content_y += hh;
        }
        if (hover_target == null) if (ps.focused_index) |fi| if (fi < items.len and items[fi] != .header) {
            const fy = ps.list.rowOffset(fi);
            const fh = ps.list.rowHeight(fi);
            hover_target = rect(0, @floatCast(fy), @max(0, area.w - right_inset), @max(0, @as(f32, @floatCast(fh)) - 2));
            if (items[fi] == .model) ps.hovered_row_key = w.childId(ctx.key, items[fi].model.row.rowKey());
        };
    }
    const hl = try c.slidingHighlight(w.childId(ctx.key, m.id("list.hl")), hover_target, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty() and area.h > 0) {
        const hl_r = rect(area.x + hl.r.x, area.y + hl.r.y - @as(f32, @floatCast(ps.list.scroll_y)), hl.r.w, hl.r.h);
        if (!hl_r.intersect(area).isEmpty()) {
            try ui.glass.paintGlassRowHighlight(c, hl_r, 8, 0, hl.alpha);
        }
    }
}

fn selectRow(ctx: *MenuCtx, row: Row) void {
    const active = row.matches(ctx.selected, ctx.opts.scoped_runtime);
    ctx.result = row.choice();
    ctx.result.?.effort = if (active) ctx.selected.effort else row.default_effort;
    ctx.open = false;
    ctx.frame.c.requestFrame();
}

fn paintItem(c: *w.UiContext, index: usize, r: Rect) !void {
    const ctx: *MenuCtx = @ptrCast(@alignCast(c.user_data.?));
    const f = ctx.frame;
    const s = f.s;
    const ps = &s.model_picker;
    const row_r = r.inset(.{ .right = 8 });
    switch (ctx.items[index]) {
        .header => |hdr| {
            const top: f32 = if (index == 0) 3 else 8;
            const mark = rect(row_r.x + 6, row_r.y + top, 15, 15);
            try groupBadge(c, hdr.group, mark, false);
            const count = try std.fmt.allocPrint(c.temp(), "· {d}", .{hdr.count});
            var digits = try c.text.layoutLines(c.temp(), count, .{ .px = 11 * c.scale, .tnum = true }, 0, .none, false);
            defer digits.deinit();
            const name_x = mark.right() + 6;
            const name_w = @min(try textWidth(c, hdr.group.name, 12, .medium), @max(0, row_r.right() - name_x - 12 - digits.metrics.width / c.scale));
            try c.labelWeight(rect(name_x, mark.y, name_w, 15), hdr.group.name, 12, .medium, c.palette.text_muted, false);
            try digits.emitGlyphs(c.scene, (name_x + name_w + 6) * c.scale, (mark.y + 7.5) * c.scale - digits.line_height / 2, c.palette.text_subtle);
        },
        .custom => |cm| {
            const row = row_r.inset(.symmetric(2, 4));
            const hit = try c.control(w.childId(ctx.key, m.id("custom")), row, true);
            try c.border(row, 8, ui.theme.withAlpha(c.palette.primary_fill, if (hit.hovered) 0.20 else 0.12), ui.theme.withAlpha(c.palette.accent, 0.32), 1);
            try c.icon(.plus, rect(row.x + 9, row.y + (row.h - 13) / 2, 13, 13), c.palette.accent);
            const label = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ s.local("Use custom model", "使用自定义模型"), cm.model });
            try c.labelWeight(rect(row.x + 28, row.y, @max(0, row.w - 37), row.h), label, 12, w.numericWeight(560), c.palette.accent, false);
            if (hit.clicked) {
                ctx.result = .{ .provider = cm.runtime, .model = cm.model, .effort = "" };
                ctx.open = false;
                c.requestFrame();
            }
        },
        .model => |item| {
            const row = item.row;
            const rk = w.childId(ctx.key, row.rowKey());
            const sel = row.matches(ctx.selected, ctx.opts.scoped_runtime);
            const subtitle = try rowSubtitle(f, row, item.group_name, item.show_provider);
            const painted = try w.modelRow(c, rk, row_r.inset(.{ .bottom = 2 }), .{
                .title = row.label,
                .subtitle = subtitle,
                .brand_slug = row.brandSlug(),
                .effort = if (row.unavailable) s.local("Unavailable", "不可用") else "",
                .effort_runtime = if (ctx.opts.scoped_runtime == null and row.runtime.len > 0) row.runtime else null,
                .selected = sel,
                .favorited = isFavorited(s, row),
                .external_hover_bg = true,
                .force_hovered = ps.hovered_row_key == rk,
            });
            if (painted.clicked) {
                selectRow(ctx, row);
            }
            if (painted.star_clicked and !row.is_cli_default) {
                try f.emit(.{ .toggle_favorite_model = .{
                    .source = row.source,
                    .provider = m.fallback(row.provider, row.runtime),
                    .model = row.model,
                } });
            }
        },
    }
}

fn paintContent(ctx: *MenuCtx, r: Rect) !void {
    const f = ctx.frame;
    const c = f.c;
    const s = f.s;
    const ps = &s.model_picker;
    const old_ud = c.user_data;
    c.user_data = ctx;
    defer c.user_data = old_ud;
    const show_rail = ctx.catalog.groups.items.len >= 2 or ctx.opts.scoped_runtime == null;
    if (show_rail) try paintRail(ctx, rect(r.x, r.y, 42, r.h));

    const filter = if (show_rail) ps.filter else m.id("settings.rail.all");
    const right_x = if (show_rail) r.x + 42 else r.x + 1;
    const right_w = @max(0, r.right() - right_x - 1);

    const search_id = w.childId(ctx.key, m.id("model.search"));
    const ed = try s.editor(search_id, "", false);
    const input = try paintSearchField(c, search_id, rect(right_x + 9, r.y + 6, @max(0, right_w - 18), 30), ed, s.local("Search model or provider", "搜索模型或供应商"));
    if (input.changed) {
        ps.list.scrollTo(0);
        ps.focused_index = null;
    }
    try c.box(rect(right_x, r.y + 42, right_w, 1), 0, c.palette.border_subtle);

    const query = std.mem.trim(u8, ed.text(), " \t\n\r");
    var items: std.ArrayList(Item) = .empty;
    var exact = false;
    var custom_runtime = m.fallback(ctx.opts.scoped_runtime orelse "", m.fallback(ctx.selected.provider, "codex"));
    const show_provider = query.len > 0 or filter == m.id("settings.rail.favorites");

    for (ctx.catalog.groups.items) |g| {
        const fav_only = query.len == 0 and filter == m.id("settings.rail.favorites");
        if (query.len == 0 and !fav_only and filter != m.id("settings.rail.all") and filter != g.key) continue;
        if (filter == g.key and !g.custom and ctx.opts.scoped_runtime == null) custom_runtime = g.provider_id;
        const header_idx = items.items.len;
        try items.append(c.temp(), .{ .header = .{ .group = g, .count = 0 } });
        const by_provider = containsFold(g.name, query);
        for (g.rows.items) |row| {
            if (fav_only and !isFavorited(s, row)) continue;
            const row_prov_name = if (row.source.len == 0 and row.provider.len > 0) providerDisplayName(s, row.provider) else g.name;
            var matches_id = query.len > 0 and (std.ascii.eqlIgnoreCase(row.model, query) or (row.resolved.len > 0 and std.ascii.eqlIgnoreCase(row.resolved, query)));
            var matches_text = by_provider or containsFold(row.label, query) or containsFold(row.subtitle_hint, query) or containsFold(row.model, query) or containsFold(row.resolved, query) or containsFold(row.runtime, query) or containsFold(row.provider, query) or containsFold(row_prov_name, query);
            for (row.aliases) |alias| {
                matches_id = matches_id or (query.len > 0 and std.ascii.eqlIgnoreCase(alias, query));
                matches_text = matches_text or containsFold(alias, query);
            }
            if (!matches_text) continue;
            exact = exact or matches_id;
            try items.append(c.temp(), .{ .model = .{
                .row = row,
                .group_name = row_prov_name,
                .show_provider = show_provider or (row.source.len == 0 and !g.custom and row.provider.len > 0),
            } });
        }
        const count = items.items.len - header_idx - 1;
        if (count == 0 and (fav_only or !by_provider)) {
            _ = items.pop();
        } else {
            items.items[header_idx].header.count = count;
        }
    }

    if (ctx.opts.direct_models == null and query.len > 0 and !exact) {
        try items.append(c.temp(), .{ .custom = .{
            .runtime = try c.temp().dupe(u8, custom_runtime),
            .model = try c.temp().dupe(u8, query),
        } });
    }

    ctx.items = items.items;
    defer ctx.items = &.{};

    if (ps.focused_index) |fi| {
        if (fi >= items.items.len or items.items[fi] == .header) ps.focused_index = null;
    }

    // Effort capsule slider at the bottom (only when allow_effort == true, e.g. Project Defaults).
    var levels: []const Str = &.{};
    if (ctx.opts.allow_effort) {
        if (ctx.catalog.find(ctx.selected, ctx.opts.scoped_runtime)) |matched| {
            levels = matched.levels;
        }
    }
    const has_effort = ctx.opts.allow_effort and levels.len > 0;
    const mode_h = ui.effort_slider.modeHeight(levels);
    const footer_h: f32 = if (has_effort) 58 + mode_h else 6;
    const area = rect(right_x + 6, r.y + 46, @max(0, right_w - 8), @max(0, r.h - 46 - footer_h));

    try ps.list.setItemCount(items.items.len);
    for (items.items, 0..) |item, i| {
        const h: f64 = switch (item) {
            .header => if (i == 0) 21 else 26,
            .model => |mi| if ((try rowSubtitle(f, mi.row, mi.group_name, mi.show_provider)).len > 0) 48 else 40,
            .custom => 42,
        };
        ps.list.updateItemHeight(i, h);
    }
    ps.list.setViewportHeight(area.h);

    // Keyboard navigation: Up/Down across selectable rows, Enter to confirm, Tab across rail filters.
    for (c.events.items) |ev| {
        if (ev.input != .key or ed.ime_range != null or c.layout.focus_trap != c.layer.trap) continue;
        const k = ev.input.key;
        if (k.code == .down or k.code == .up) {
            if (items.items.len > 0) {
                const step_dir: isize = if (k.code == .down) 1 else -1;
                var idx: isize = if (ps.focused_index) |fi| @intCast(fi) else if (step_dir > 0) -1 else @intCast(items.items.len);
                var tries: usize = 0;
                while (tries < items.items.len) : (tries += 1) {
                    idx = @mod(idx + step_dir, @as(isize, @intCast(items.items.len)));
                    const ui_idx: usize = @intCast(idx);
                    if (items.items[ui_idx] != .header) {
                        ps.focused_index = ui_idx;
                        const row_top = ps.list.rowOffset(ui_idx);
                        const row_bot = ps.list.rowOffset(ui_idx + 1);
                        if (row_top < ps.list.scroll_y) ps.list.scrollTo(row_top) else if (row_bot > ps.list.scroll_y + area.h) ps.list.scrollTo(row_bot - area.h);
                        c.requestFrame();
                        break;
                    }
                }
            }
        } else if (k.code == .enter) {
            const target_idx: ?usize = ps.focused_index orelse blk: {
                for (items.items, 0..) |it, i| if (it != .header) break :blk i;
                break :blk null;
            };
            if (target_idx) |ti| {
                switch (items.items[ti]) {
                    .model => |mi| selectRow(ctx, mi.row),
                    .custom => |cm| {
                        ctx.result = .{ .provider = cm.runtime, .model = cm.model, .effort = "" };
                        ctx.open = false;
                        c.requestFrame();
                    },
                    .header => {},
                }
            }
        } else if (k.code == .tab and show_rail) {
            const groups = ctx.catalog.groups.items;
            const total_filters = 2 + groups.len;
            var cur_fi: usize = 0;
            if (ps.filter == m.id("settings.rail.favorites")) {
                cur_fi = 1;
            } else {
                for (groups, 0..) |g, gi| if (g.key == ps.filter) {
                    cur_fi = 2 + gi;
                    break;
                };
            }
            const next_fi = if (k.mods.shift) (cur_fi + total_filters - 1) % total_filters else (cur_fi + 1) % total_filters;
            ps.filter = if (next_fi == 0) m.id("settings.rail.all") else if (next_fi == 1) m.id("settings.rail.favorites") else groups[next_fi - 2].key;
            ps.focused_index = null;
            ps.list.scrollTo(0);
            c.requestFrame();
        }
    }

    if (ps.reveal_selected) {
        ps.reveal_selected = false;
        for (items.items, 0..) |item, i| {
            if (item != .model or !item.model.row.matches(ctx.selected, ctx.opts.scoped_runtime)) continue;
            const bottom = ps.list.rowOffset(i + 1);
            if (bottom > area.h) ps.list.scrollTo(ps.list.rowOffset(i -| 1));
            break;
        }
    }

    ps.hovered_row_key = null;

    {
        try c.scene.pushClip(c.pixels(area), 0);
        defer c.scene.popClip() catch unreachable;
        try w.virtualListViewWithBg(c, w.childId(ctx.key, m.id("model.list")), area, &ps.list, items.items.len, paintListHoverBg, paintItem);
        if (items.items.len == 0) {
            try c.label(area, s.local("No matching models", "没有匹配的模型"), 13, c.palette.text_muted, true);
        }
    }

    if (has_effort) {
        try c.box(rect(right_x, area.bottom() + 2, right_w, 1), 0, c.palette.border_subtle);
        const eff_r = rect(right_x + 8, area.bottom() + 6, @max(0, right_w - 16), 48 + mode_h);
        const labels = try c.temp().alloc(Str, levels.len);
        for (levels, labels) |level, *name| name.* = thinking.label(s, level);
        const eff_res = try ui.effort_slider.flowCapsuleSlider(c, w.childId(ctx.key, m.id("model.effort")), eff_r, .{
            .levels = levels,
            .labels = labels,
            .mode_label = s.local("Persistent mode", "持续模式"),
            .current_index = l.selected(levels, ctx.selected.effort),
            .runtime = ctx.selected.provider,
            .compact = true,
        });
        if (eff_res.changed) {
            ctx.result = ctx.selected;
            ctx.result.?.effort = levels[eff_res.index];
        }
    }
}

fn popupBody(c: *w.UiContext, r: Rect) !void {
    const ctx: *MenuCtx = @ptrCast(@alignCast(c.user_data.?));
    if (c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = w.childId(ctx.key, m.id("model.search"));
    try paintContent(ctx, r);
}

pub const Mark = union(enum) { icon: w.IconId, brand: Str, runtime: Str };

/// Shared by settings and compact dialog fields.
pub fn trigger(c: *w.UiContext, key: u64, anchor: Rect, caption: Str, mark: Mark, open: bool) !bool {
    const hit = try c.control(key, anchor, true);
    const press = try w.ButtonPress.begin(c, key, hit);
    defer press.apply(c, anchor);
    press.trackPointer(c, anchor);
    const pal = c.palette;
    const active = try c.tweenInteractive(w.childId(key, 779), if (open) 1 else 0, 0.18, .softEase);
    try ui.glass.paintSelectPill(
        c,
        anchor,
        hit.hovered,
        open,
        hit.focused,
        false,
        press.lean(c, anchor),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );

    const pad_l = @min(@as(f32, 14), @max(10, anchor.h * 0.40));
    const pad_r = @min(@as(f32, 13), @max(10, anchor.h * 0.38));
    const icon_r = rect(anchor.x + pad_l, anchor.y + (anchor.h - 15) / 2, 15, 15);
    switch (mark) {
        .brand => |slug| try c.brandSlug(slug, icon_r, null),
        .runtime => |runtime| try c.runtimeBrand(runtime, icon_r, null),
        .icon => |icon| try c.icon(icon, icon_r, pal.icon_muted),
    }
    try c.labelStyled(anchor.inset(.{ .left = pad_l + 21, .right = pad_r + 18 }), caption, .{
        .px = 12.5,
        .weight = w.numericWeight(520),
        .color = pal.text,
        .ellipsis = true,
    });
    const chev_ink = ui.theme.withAlpha(pal.text, 0.56);
    try l.rotatedIcon(c, .chevron_down, rect(anchor.right() - pad_r - 12, anchor.y + (anchor.h - 12) / 2, 12, 12), chev_ink, active * std.math.pi);
    for (c.events.items) |event| {
        if (event.target == key and event.input == .key and event.input.key.code == .down) return !open;
    }
    return hit.clicked;
}

pub fn paint(p: *l.Pane, key: u64, anchor: Rect, value: m.ModelChoice, opts: Options) !?m.ModelChoice {
    if (anchor.intersect(p.view).isEmpty()) return null;
    return field(p.f, key, anchor, value, opts);
}

pub fn field(f: *m.Frame, key: u64, anchor: Rect, value: m.ModelChoice, opts: Options) !?m.ModelChoice {
    const c = f.c;
    const s = f.s;
    var display: Str = opts.empty_label;
    var brand_slug: Str = "";
    if (opts.direct_models) |models| {
        if (value.model.len > 0) display = value.model;
        for (models) |model| {
            if (!model.ref.eql(value.directRef())) continue;
            display = m.fallback(model.label, model.ref.model_id);
            brand_slug = rich.ai_logo.catalogModelBrandSlug(model.ref.provider_id, model.ref.model_id, display);
            break;
        }
    } else if (opts.scoped_runtime) |rt_id| {
        const meta = try resolveRuntimeModelMeta(s, c.temp(), rt_id, value.model);
        if (value.model.len == 0) {
            display = if (meta.default_model_name.len > 0)
                try f.fmt("{s} ({s})", .{ s.local("CLI default", "CLI 默认模型"), meta.default_model_name })
            else
                s.local("CLI default", "CLI 默认模型");
        } else {
            display = meta.display_name;
            brand_slug = meta.brand_slug;
        }
    } else if (value.model.len > 0) {
        const rt_id = m.fallback(m.protocol.canonicalRuntimeId(value.provider), "codex");
        const meta = try resolveRuntimeModelMeta(s, c.temp(), rt_id, value.model);
        display = meta.display_name;
        brand_slug = meta.brand_slug;
    }
    const caption = if (opts.allow_effort and value.effort.len > 0)
        try f.fmt("{s} · {s}", .{ display, thinking.label(s, value.effort) })
    else
        display;
    const runtime = opts.scoped_runtime orelse value.provider;
    const mark: Mark = if (brand_slug.len > 0) .{ .brand = brand_slug } else if (opts.direct_models == null and runtime.len > 0) .{ .runtime = runtime } else .{ .icon = .sparkles };
    const popup_id = w.childId(key, m.id("model.picker"));
    if (try trigger(c, key, anchor, caption, mark, s.menu == key)) {
        if (s.menu == key) {
            s.menu = null;
        } else {
            s.menu = key;
            s.model_picker.resetForOpen(key);
            try (try s.editor(w.childId(key, m.id("model.search")), "", false)).setText("");
        }
        c.requestFrame();
    }

    if (s.menu != key and !w.popoverMounted(c, popup_id)) return null;
    if (s.menu != key and s.model_picker.active_key != key) return null;
    const catalog = try buildCatalog(s, c.temp(), opts, value);
    const show_rail = catalog.groups.items.len >= 2 or opts.scoped_runtime == null;
    if (show_rail and s.model_picker.filter != m.id("settings.rail.all") and s.model_picker.filter != m.id("settings.rail.favorites")) {
        for (catalog.groups.items) |g| {
            if (g.key == s.model_picker.filter) break;
        } else s.model_picker.filter = m.id("settings.rail.all");
    }
    var ctx = MenuCtx{
        .frame = f,
        .key = key,
        .opts = opts,
        .selected = value,
        .catalog = catalog,
        .open = s.menu == key,
    };
    const old = c.user_data;
    c.user_data = &ctx;
    defer c.user_data = old;
    const room = @max(anchor.y - c.viewport.y, c.viewport.bottom() - anchor.bottom()) - 14;
    const height: f32 = if (opts.allow_effort) 410 else 360;
    _ = try w.popover(c, popup_id, anchor, .{
        .w = if (show_rail) @as(f32, 364) else 320,
        .h = @min(height, @max(if (opts.allow_effort) @as(f32, 238) else 180, room)),
        .align_end = true,
        .manual_navigation = true,
    }, &ctx.open, popupBody);
    if (!ctx.open and s.menu == key) s.menu = null;
    return ctx.result;
}

test "Bot choices and favorites preserve the source even with identical provider and model IDs" {
    const t = std.testing;
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const models = [_]m.protocol.BotModel{
        .{ .ref = .{ .provider_id = "openai-codex", .model_id = "same" } },
        .{ .ref = .{ .source = "codex_oauth", .provider_id = "openai-codex", .model_id = "same" } },
    };
    s.prefs.FavoriteBotModels = &.{models[1].ref};
    const catalog = try buildCatalog(&s, arena.allocator(), .{ .direct_models = &models }, .{ .provider = "", .model = "" });
    try t.expectEqual(2, catalog.groups.items.len);
    const api = catalog.groups.items[0].rows.items[0];
    const oauth = catalog.groups.items[1].rows.items[0];
    try t.expect(api.rowKey() != oauth.rowKey());
    try t.expect(!isFavorited(&s, api) and isFavorited(&s, oauth));
    try t.expect(!api.matches(oauth.choice(), null) and oauth.matches(oauth.choice(), null));
    try t.expect(oauth.choice().directRef().eql(models[1].ref));
}

test "settings standard model picker follows Codex OAuth sharing, OpenCode Go merge, free-model isolation, and AGY isolation" {
    const t = std.testing;
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();

    const codex_models = [_]m.protocol.ModelInfo{
        .{ .id = "gpt-6.3-astra", .name = "GPT-6.3-Astra", .is_default = true, .efforts = &.{ "low", "medium", "high", "persistent" } },
    };
    const oc_free_models = [_]m.protocol.ModelInfo{
        .{ .id = "opencode/big-pickle", .name = "" },
    };
    const agy_models = [_]m.protocol.ModelInfo{
        .{ .id = "gemini-4-neon", .name = "Gemini 4 Neon", .is_default = true },
    };
    const go_models = [_]m.protocol.CustomModelEntry{
        .{ .id = "deepseek-v4.1-flash", .name = "", .enabled = true, .efforts = &.{ "low", "high" } },
    };
    const providers = [_]m.protocol.ProviderConfig{
        .{ .id = "opencode-go", .name = "OpenCode Go", .base_url = "https://opencode.ai/zen/go/v1", .enabled = true, .models = &go_models },
    };
    const runtimes = [_]m.protocol.RuntimeInfo{
        .{ .ID = "codex", .Name = "Codex", .Available = true, .Account = .{ .logged_in = true, .auth_method = "chatgpt" }, .Models = &codex_models },
        .{ .ID = "opencode", .Name = "OpenCode", .Available = true, .Models = &oc_free_models },
        .{ .ID = "agy", .Name = "AGY", .Available = true, .Account = .{ .logged_in = true, .auth_method = "google" }, .Models = &agy_models },
    };
    s.data.runtimes = &runtimes;
    s.data.settings.model_providers = &providers;

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Codex default model picker: includes CLI default + Codex native + OpenCode Go OAuth (resolved display name!), NEVER OpenCode free models.
    const codex_cat = try buildCatalog(&s, a, .{ .scoped_runtime = "codex", .allow_cli_default = true }, .{
        .provider = "codex",
        .model = "opencode-go/deepseek-v4.1-flash",
    });
    try t.expectEqual(@as(usize, 2), codex_cat.groups.items.len);
    try t.expectEqualStrings("codex", codex_cat.groups.items[0].provider_id);
    try t.expect(codex_cat.groups.items[0].rows.items[0].is_cli_default);
    try t.expectEqualStrings("GPT-6.3-Astra", codex_cat.groups.items[0].rows.items[0].subtitle_hint);
    try t.expectEqualStrings("opencode-go", codex_cat.groups.items[1].provider_id);
    try t.expectEqualStrings("DeepSeek V4.1 Flash", codex_cat.groups.items[1].rows.items[0].label);
    try t.expectEqualStrings("opencode-go/deepseek-v4.1-flash", codex_cat.groups.items[1].rows.items[0].model);
    for (codex_cat.groups.items) |g| for (g.rows.items) |row| {
        try t.expect(!std.mem.eql(u8, row.model, "opencode/big-pickle"));
    };

    // Active metadata resolution finds OpenCode Go model efforts & clean display name for Codex.
    const meta = try resolveRuntimeModelMeta(&s, a, "codex", "opencode-go/deepseek-v4.1-flash");
    try t.expectEqualStrings("DeepSeek V4.1 Flash", meta.display_name);
    try t.expectEqual(@as(usize, 2), meta.efforts.len);

    // 2. OpenCode default model picker: merges OpenCode Go into OpenCode + includes free models + shared Codex OAuth!
    const oc_cat = try buildCatalog(&s, a, .{ .scoped_runtime = "opencode", .allow_cli_default = true }, .{ .provider = "opencode", .model = "" });
    try t.expectEqual(@as(usize, 2), oc_cat.groups.items.len);
    try t.expectEqualStrings("opencode", oc_cat.groups.items[0].provider_id);
    // CLI default + Big Pickle (free) + DeepSeek V4.1 Flash (OpenCode Go merged)
    try t.expectEqual(@as(usize, 3), oc_cat.groups.items[0].rows.items.len);
    try t.expectEqualStrings("Big Pickle", oc_cat.groups.items[0].rows.items[1].label);
    try t.expectEqualStrings("DeepSeek V4.1 Flash", oc_cat.groups.items[0].rows.items[2].label);
    // Shared Codex OAuth group
    try t.expectEqualStrings("codex", oc_cat.groups.items[1].provider_id);
    try t.expectEqualStrings("openai-codex/gpt-6.3-astra", oc_cat.groups.items[1].rows.items[0].model);
    try t.expectEqual(@as(usize, 3), oc_cat.groups.items[1].rows.items[0].levels.len);
    const native = try resolveRuntimeModelMeta(&s, a, "codex", "gpt-6.3-astra");
    try t.expectEqualStrings("persistent", native.efforts[3]);
    const shared = try resolveRuntimeModelMeta(&s, a, "opencode", "openai-codex/gpt-6.3-astra");
    try t.expectEqual(@as(usize, 3), shared.efforts.len);

    // 3. AGY default model picker: strictly isolated (no custom providers, no OpenCode Go, no Codex OAuth).
    const agy_cat = try buildCatalog(&s, a, .{ .scoped_runtime = "agy", .allow_cli_default = true }, .{ .provider = "agy", .model = "" });
    try t.expectEqual(@as(usize, 1), agy_cat.groups.items.len);
    try t.expectEqualStrings("agy", agy_cat.groups.items[0].provider_id);
}

test "settings standard model picker interactive popover searches, switches provider rail, and selects model" {
    const t = std.testing;
    const Harness = struct {
        s: *m.SettingsState,
        picked: ?m.ModelChoice = null,
        selected: m.ModelChoice = .{ .provider = "codex", .model = "opencode-go/deepseek-v4.1-flash" },
        fn draw(c: *w.UiContext, area: Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var f = m.Frame{ .c = c, .s = self.s };
            var p = try l.Pane.begin(&f, area, area.w, m.id("test.pane"), &self.s.pages[1]);
            defer p.restore();
            const anchor = rect(area.x + 260, area.y + 40, 260, 30);
            if (try paint(&p, m.id("runtime.model.codex"), anchor, self.selected, .{
                .scoped_runtime = "codex",
                .allow_cli_default = true,
            })) |choice| {
                self.picked = choice;
                self.selected = choice;
            }
            try p.finish();
        }
        fn region(tester: *ui.tester.Tester, id: u64) !Rect {
            for (tester.ctx.layout.hitRegions()) |hit| {
                if (hit.id == id) return hit.rect.intersect(hit.clip);
            }
            return error.MissingRegion;
        }
    };

    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();
    const codex_models = [_]m.protocol.ModelInfo{
        .{ .id = "gpt-6.3-astra", .name = "GPT-6.3-Astra", .is_default = true },
    };
    const go_models = [_]m.protocol.CustomModelEntry{
        .{ .id = "deepseek-v4.1-flash", .name = "", .enabled = true },
    };
    const providers = [_]m.protocol.ProviderConfig{
        .{ .id = "opencode-go", .name = "OpenCode Go", .base_url = "https://opencode.ai/zen/go/v1", .enabled = true, .models = &go_models },
    };
    const runtimes = [_]m.protocol.RuntimeInfo{
        .{ .ID = "codex", .Name = "Codex", .Available = true, .Account = .{ .logged_in = true, .auth_method = "chatgpt" }, .Models = &codex_models },
    };
    s.data.runtimes = &runtimes;
    s.data.settings.model_providers = &providers;

    const tester = try ui.tester.Tester.init(t.allocator, 900, 620, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;

    var h = Harness{ .s = &s };
    tester.setView(Harness.draw, &h);
    try tester.frame();

    // Click trigger -> opens standard model picker with rail + search bar.
    const key = m.id("runtime.model.codex");
    const trig = try Harness.region(tester, key);
    try tester.click(trig.x + trig.w / 2, trig.y + trig.h / 2);
    try tester.frame();
    try t.expectEqual(@as(?u64, key), s.menu);
    _ = try Harness.region(tester, w.childId(key, m.id("model.search")));
    _ = try Harness.region(tester, m.id("settings.rail.all"));

    // Click the CLI default row -> selects model = "" and closes popover.
    const cli_row = Row{ .runtime = "codex", .model = "", .label = "CLI default", .is_cli_default = true };
    const cli_r = try Harness.region(tester, w.childId(key, cli_row.rowKey()));
    try tester.click(cli_r.x + cli_r.w / 2, cli_r.y + cli_r.h / 2);
    try tester.frame();
    try t.expect(h.picked != null);
    try t.expectEqualStrings("", h.picked.?.model);
    try t.expectEqual(@as(?u64, null), s.menu);
}

test "settings model picker hides models from expired accounts and expired OAuth providers in both scoped and cross-runtime modes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();

    const codex_models = [_]m.protocol.ModelInfo{.{ .id = "gpt-5.4", .name = "GPT-5.4", .is_default = true }};
    const pi_models = [_]m.protocol.ModelInfo{
        .{ .id = "anthropic/claude-opus-4-6", .name = "Claude Opus" },
        .{ .id = "xai/grok-4", .name = "Grok 4" },
    };
    const pi_oauth = [_]m.protocol.OAuthProviderEntry{
        .{ .id = "anthropic", .connected = false, .needs_relogin = true, .auth_type = "needs_auth", .status = "expired" },
        .{ .id = "xai", .connected = true, .auth_type = "oauth", .status = "valid" },
    };
    const go_models = [_]m.protocol.CustomModelEntry{.{ .id = "qwen4-max", .name = "Qwen4 Max", .enabled = true }};
    const providers = [_]m.protocol.ProviderConfig{
        .{ .id = "opencode-go", .name = "OpenCode Go", .auth_mode = "oauth", .base_url = "https://opencode.ai/zen/go/v1", .enabled = true, .models = &go_models },
    };
    const runtimes = [_]m.protocol.RuntimeInfo{
        .{
            .ID = "codex",
            .Name = "Codex",
            .Available = true,
            .Account = .{ .logged_in = false, .needs_relogin = true, .status = "expired", .auth_method = "chatgpt", .email = "expired@codex.test" },
            .Models = &codex_models,
        },
        .{
            .ID = "pi",
            .Name = "Pi",
            .Available = true,
            .Account = .{ .logged_in = true, .status = "valid", .auth_method = "oauth", .oauth_providers = &pi_oauth },
            .Models = &pi_models,
        },
    };
    const oauth_st = [_]m.protocol.ProviderOAuthStatus{
        .{ .provider_id = "opencode-go", .connected = false, .needs_auth = true, .last_error = "expired" },
    };
    s.data.runtimes = &runtimes;
    s.data.settings.model_providers = &providers;
    s.data.provider_oauth = &oauth_st;

    // 1. Scoped Codex picker: only CLI default row remains (no expired gpt-5.4, no expired opencode-go).
    const codex_cat = try buildCatalog(&s, a, .{ .scoped_runtime = "codex", .allow_cli_default = true }, .{ .provider = "codex", .model = "gpt-5.4" });
    try t.expectEqual(@as(usize, 1), codex_cat.groups.items.len);
    try t.expectEqual(@as(usize, 1), codex_cat.groups.items[0].rows.items.len);
    try t.expect(codex_cat.groups.items[0].rows.items[0].is_cli_default);
    try t.expectEqualStrings("", codex_cat.groups.items[0].rows.items[0].subtitle_hint);

    // 2. Scoped Pi picker: hides expired anthropic/*, hides shared expired codex/*, keeps valid xai/grok-4.
    const pi_cat = try buildCatalog(&s, a, .{ .scoped_runtime = "pi", .allow_cli_default = false }, .{ .provider = "pi", .model = "" });
    try t.expect(pi_cat.find(.{ .provider = "pi", .model = "xai/grok-4" }, "pi") != null);
    try t.expect(pi_cat.find(.{ .provider = "pi", .model = "anthropic/claude-opus-4-6" }, "pi") == null);
    try t.expect(pi_cat.find(.{ .provider = "pi", .model = "openai-codex/gpt-5.4" }, "pi") == null);

    // 3. Cross-runtime picker: excludes expired Codex and expired OpenCode Go, keeps valid Pi xai/grok-4.
    const cross_cat = try buildCatalog(&s, a, .{}, .{ .provider = "", .model = "" });
    try t.expect(cross_cat.find(.{ .provider = "codex", .model = "gpt-5.4" }, "") == null);
    try t.expect(cross_cat.find(.{ .provider = "opencode-go", .model = "opencode-go/qwen4-max" }, "") == null);
    try t.expect(cross_cat.find(.{ .provider = "pi", .model = "anthropic/claude-opus-4-6" }, "") == null);
    try t.expect(cross_cat.find(.{ .provider = "pi", .model = "xai/grok-4" }, "") != null);
}

test "cross-runtime picker does not assign a default runtime to a provider without agents" {
    const t = std.testing;
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    const provider: m.protocol.ProviderConfig = .{ .id = "jev", .api = "jev" };
    try t.expect(defaultCrossRuntimeForProvider(&state, provider, .{ .id = "judge" }, "codex", true) == null);
}

test "Catalog.ensureGroup keeps earlier Group pointers stable across ArrayList reallocation" {
    const t = std.testing;
    const a = t.allocator;
    var cat = Catalog{ .a = a };
    defer {
        for (cat.groups.items) |g| {
            g.rows.deinit(a);
            a.destroy(g);
        }
        cat.groups.deinit(a);
    }

    const own_group = try cat.ensureGroup("claude", false, "Claude Code");
    try own_group.rows.append(a, .{
        .runtime = "claude",
        .model = "",
        .label = "CLI default",
        .is_cli_default = true,
    });

    const initial_ptr = cat.groups.items.ptr;
    const provider_ids = [_]Str{
        "p01", "p02", "p03", "p04", "p05", "p06", "p07", "p08",
        "p09", "p10", "p11", "p12", "p13", "p14", "p15", "p16",
        "p17", "p18", "p19", "p20", "p21", "p22", "p23", "p24",
    };
    var reallocated = false;
    for (provider_ids) |pid| {
        const grp = try cat.ensureGroup(pid, true, pid);
        try grp.rows.append(a, .{ .runtime = "claude", .provider = pid, .model = pid, .label = pid });
        if (cat.groups.items.ptr != initial_ptr) reallocated = true;
    }
    try t.expect(reallocated);

    // Continue appending through the previously saved `own_group` pointer after reallocation.
    try own_group.rows.append(a, .{ .runtime = "claude", .model = "claude-sonnet-4-6", .label = "Claude Sonnet 4.6" });
    try own_group.rows.append(a, .{ .runtime = "claude", .model = "claude-opus-4-6", .label = "Claude Opus 4.6" });

    try t.expectEqual(own_group, cat.groups.items[0]);
    try t.expectEqual(@as(usize, 3), cat.groups.items[0].rows.items.len);
    try t.expectEqualStrings("claude-sonnet-4-6", cat.groups.items[0].rows.items[1].model);
    try t.expectEqualStrings("claude-opus-4-6", cat.groups.items[0].rows.items[2].model);
    try t.expect(cat.find(.{ .provider = "claude", .model = "claude-opus-4-6" }, "claude") != null);
}

test "Claude Code scoped model picker survives custom provider growth and interactive model selection" {
    const t = std.testing;
    const Harness = struct {
        s: *m.SettingsState,
        picked: ?m.ModelChoice = null,
        selected: m.ModelChoice = .{ .provider = "claude", .model = "claude-legacy-custom" },
        fn draw(c: *w.UiContext, area: Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var f = m.Frame{ .c = c, .s = self.s };
            var p = try l.Pane.begin(&f, area, area.w, m.id("test.claude.pane"), &self.s.pages[1]);
            defer p.restore();
            const anchor = rect(area.x + 260, area.y + 40, 260, 30);
            if (try paint(&p, m.id("runtime.model.claude"), anchor, self.selected, .{
                .scoped_runtime = "claude",
                .allow_cli_default = true,
            })) |choice| {
                self.picked = choice;
                self.selected = choice;
            }
            try p.finish();
        }
        fn region(tester: *ui.tester.Tester, id: u64) !Rect {
            for (tester.ctx.layout.hitRegions()) |hit| {
                if (hit.id == id) return hit.rect.intersect(hit.clip);
            }
            return error.MissingRegion;
        }
    };

    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();

    // Custom provider models appear BEFORE native Claude models, forcing `cat.groups` to grow
    // before `own_group` is written again in Step 2 and Step 5.
    const claude_models = [_]m.protocol.ModelInfo{
        .{ .id = "p01/m1", .name = "P01 M1", .custom_provider_id = "p01" },
        .{ .id = "p02/m1", .name = "P02 M1", .custom_provider_id = "p02" },
        .{ .id = "p03/m1", .name = "P03 M1", .custom_provider_id = "p03" },
        .{ .id = "p04/m1", .name = "P04 M1", .custom_provider_id = "p04" },
        .{ .id = "p05/m1", .name = "P05 M1", .custom_provider_id = "p05" },
        .{ .id = "p06/m1", .name = "P06 M1", .custom_provider_id = "p06" },
        .{ .id = "p07/m1", .name = "P07 M1", .custom_provider_id = "p07" },
        .{ .id = "p08/m1", .name = "P08 M1", .custom_provider_id = "p08" },
        .{ .id = "p09/m1", .name = "P09 M1", .custom_provider_id = "p09" },
        .{ .id = "claude-sonnet-4-6", .name = "Claude Sonnet 4.6", .is_default = true },
    };
    const extra_model = [_]m.protocol.CustomModelEntry{.{ .id = "ext-1", .name = "Ext 1", .enabled = true }};
    const providers = [_]m.protocol.ProviderConfig{
        .{ .id = "p10", .name = "Provider 10", .enabled = true, .models = &extra_model },
        .{ .id = "p11", .name = "Provider 11", .enabled = true, .models = &extra_model },
        .{ .id = "p12", .name = "Provider 12", .enabled = true, .models = &extra_model },
    };
    const runtimes = [_]m.protocol.RuntimeInfo{
        .{ .ID = "claude", .Name = "Claude Code", .Available = true, .Account = .{ .logged_in = true, .auth_method = "oauth" }, .Models = &claude_models },
    };
    s.data.runtimes = &runtimes;
    s.data.settings.model_providers = &providers;

    // 1. Direct catalog verification: own_group holds CLI default + native model + preserved current model.
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const cat = try buildCatalog(&s, arena.allocator(), .{
        .scoped_runtime = "claude",
        .allow_cli_default = true,
    }, .{ .provider = "claude", .model = "claude-legacy-custom" });
    try t.expectEqual(@as(usize, 13), cat.groups.items.len);
    try t.expectEqualStrings("claude", cat.groups.items[0].provider_id);
    try t.expectEqual(@as(usize, 3), cat.groups.items[0].rows.items.len);
    try t.expect(cat.groups.items[0].rows.items[0].is_cli_default);
    try t.expectEqualStrings("claude-sonnet-4-6", cat.groups.items[0].rows.items[1].model);
    try t.expectEqualStrings("claude-legacy-custom", cat.groups.items[0].rows.items[2].model);

    // 2. Interactive popover open + click native Claude model row without crashing.
    const tester = try ui.tester.Tester.init(t.allocator, 900, 620, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;

    var h = Harness{ .s = &s };
    tester.setView(Harness.draw, &h);
    try tester.frame();

    const key = m.id("runtime.model.claude");
    const trig = try Harness.region(tester, key);
    try tester.click(trig.x + trig.w / 2, trig.y + trig.h / 2);
    try tester.frame();
    try t.expectEqual(@as(?u64, key), s.menu);

    const sonnet_row = Row{ .runtime = "claude", .model = "claude-sonnet-4-6", .label = "Claude Sonnet 4.6" };
    const sonnet_r = try Harness.region(tester, w.childId(key, sonnet_row.rowKey()));
    try tester.click(sonnet_r.x + sonnet_r.w / 2, sonnet_r.y + sonnet_r.h / 2);
    try tester.frame();
    try t.expect(h.picked != null);
    try t.expectEqualStrings("claude-sonnet-4-6", h.picked.?.model);
    try t.expectEqual(@as(?u64, null), s.menu);
}
