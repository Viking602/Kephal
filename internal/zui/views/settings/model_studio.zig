const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const matches = @import("settings_modal.zig").matches;
const pcol = m.protocol;
const rect = w.rect;
const id = m.id;

pub fn providerId(provider: m.Str, builtin: bool) u64 {
    return m.keyed(if (builtin) id("catalog.runtime") else id("catalog.provider"), provider);
}
pub fn modelId(provider: u64, model: m.Str) u64 {
    return m.keyed(w.childId(provider, 0), model);
}

/// The credential's bytes never enter the glyph atlas, text layout or clipboard copy path.
fn password(f: *m.Frame, key: u64, r: w.Rect, initial: m.Str) !m.Str {
    const c = f.c;
    const e = try f.s.editor(key, initial, false);
    try c.region(key, r, true, .text);
    for (c.events.items) |event| if (event.target == key) switch (event.input) {
        .down => e.moveDocEnd(false),
        .text => |bytes| try e.insertText(bytes),
        .commit => |bytes| try e.imeCommit(bytes),
        .key => |k| switch (k.code) {
            .a => if (k.mods.ctrl) {
                e.selectAll();
            },
            .v => if (k.mods.ctrl) {
                const paste = if (c.clipboard) |cb| try cb.read(cb.context, c.a) else if (c.window) |window| try window.clipboardRead(c.a) else null;
                if (paste) |text| {
                    defer c.a.free(text);
                    try e.paste(text);
                }
            },
            .left => e.moveLeft(k.mods.shift),
            .right => e.moveRight(k.mods.shift),
            .home => e.moveDocStart(k.mods.shift),
            .end => e.moveDocEnd(k.mods.shift),
            .backspace => try e.backspace(),
            .delete => try e.deleteForward(),
            else => {},
        },
        else => {},
    };
    const focused = c.layout.focused == key;
    try c.border(r, 8, c.palette.surface, if (focused) c.palette.focus else c.palette.border, 1);
    const inner = r.inset(.symmetric(10, 6));
    if (e.text().len == 0) {
        try c.label(inner, f.s.local("Enter API key", "输入 API 密钥"), 13, c.palette.text_subtle, false);
    }
    const count = std.unicode.utf8CountCodepoints(e.text()) catch e.text().len;
    const capacity: usize = @intFromFloat(@max(0, (inner.w - 2) / 9));
    const before = std.unicode.utf8CountCodepoints(e.text()[0..e.caret]) catch e.caret;
    const first = if (focused) before -| capacity else 0;
    for (0..@min(count -| first, capacity)) |i| {
        const x = inner.x + l.num(i) * 9;
        try c.box(rect(x, inner.y + inner.h / 2 - 2, 4, 4), 2, c.palette.text);
    }
    if (focused) try c.box(rect(inner.x + l.num(before - first) * 9, inner.y, 1, inner.h), 0, c.palette.accent);
    return e.text();
}

const Provider = struct {
    key: u64,
    config: pcol.ProviderConfig,
    builtin: bool = false,
    creating: bool = false,
    runtime: ?pcol.RuntimeInfo = null,
};

fn railItem(p: *l.Pane, prov: Provider, current: u64) !bool {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const r = p.row(50);
    if (r.intersect(p.view).isEmpty()) return false;
    const active = prov.key == current;
    const input = try c.control(prov.key, r, true);
    if (active) try ui.glass.paintLiquidActivePill(c, r, 9, 1) else if (input.hovered) try l.hoverGlass(c, r, 9);
    if (input.focused and c.focus_visible) try c.border(r, 9, @splat(0), c.palette.focus, 1 / c.scale);
    const rt = prov.runtime orelse pcol.RuntimeInfo{};
    const runtime_models = rt.Models orelse &.{};
    const custom_models = prov.config.models orelse &.{};
    const count = if (prov.builtin) runtime_models.len else custom_models.len;
    try c.agentTile(prov.config.id, rect(r.x + 7, r.y + 3, 22, 22), active);
    try c.labelWeight(rect(r.x + 33, r.y + 3, r.w - 40, 22), m.fallback(prov.config.name, prov.config.id), 13, .semibold, c.palette.text, false);
    try c.label(rect(r.x + 10, r.y + 26, r.w - 78, 18), try f.fmt("{d} {s}", .{ count, s.local(if (count == 1) "model" else "models", "个模型") }), 12, c.palette.text_muted, false);
    const installed = if (prov.builtin) rt.Available else prov.config.enabled;
    const status = if (!prov.builtin) (if (installed) s.local("Enabled", "已启用") else s.local("Disabled", "已停用")) else if (prov.runtime == null) s.local("Unprobed", "未检测") else if (installed) s.local("Installed", "已安装") else s.local("Missing", "未安装");
    try w.badge(c, rect(r.right() - 74, r.y + 25, 66, 19), status, if (installed) .success else .neutral);
    if (input.clicked) {
        s.provider = prov.key;
        s.model_scroll = .{};
        s.capability_filter = 0;
        s.provider_config_open = true;
        s.new_provider = null;
        s.menu = null;
        c.requestFrame();
    }
    return input.clicked;
}

fn custom(cfg: pcol.ProviderConfig) Provider {
    return .{ .key = providerId(cfg.id, false), .config = cfg };
}

fn addProvider(f: *m.Frame, area: w.Rect) !void {
    const s = f.s;
    const saved = s.data.settings.model_providers orelse &.{};
    if (try l.settingsGlassButton(f.c, id("provider.add"), area, s.local("Add custom provider", "添加自定义供应商"), .plus, true)) {
        while (true) {
            const n = s.next_provider_number;
            s.next_provider_number += 1;
            const candidate = try f.fmt("custom-{d}", .{n});
            for (saved) |cfg| {
                if (m.equal(cfg.id, candidate)) break;
            } else {
                s.new_provider = n;
                s.provider = providerId(candidate, false);
                s.menu = null;
                s.provider_config_open = true;
                s.model_scroll = .{};
                break;
            }
        }
        f.c.requestFrame();
    }
}

fn rail(p: *l.Pane, query: m.Str) !Provider {
    const f = p.f;
    const s = f.s;
    const saved = s.data.settings.model_providers orelse &.{};
    var current = s.provider orelse providerId("codex", true);
    if (s.new_provider == null) {
        const builtin = for (g.runtime_ids) |rid| {
            if (providerId(rid, true) == current) break true;
        } else false;
        const exists = for (saved) |cfg| {
            if (providerId(cfg.id, false) == current) break true;
        } else false;
        if (!builtin and !exists) {
            current = providerId("codex", true);
            s.provider = current;
        }
    }
    var selected: Provider = undefined;
    try p.heading(s.local("Built-in agents", "内置智能体"), null);
    for (g.runtime_ids, g.runtime_names, 0..) |rid, label, i| {
        const prov = Provider{ .key = providerId(rid, true), .config = .{ .id = rid, .name = label }, .builtin = true, .runtime = g.runtime(&s.data, rid) };
        if ((matches(prov.config.name, query) or matches(prov.config.id, query)) and try railItem(p, prov, current)) current = prov.key;
        if (i == 0 or prov.key == current) selected = prov;
    }
    try p.heading(s.local("Custom providers", "自定义供应商"), null);
    for (saved) |cfg| {
        const prov = custom(cfg);
        if ((matches(cfg.name, query) or matches(cfg.id, query)) and try railItem(p, prov, current)) current = prov.key;
        if (current == prov.key) {
            selected = prov;
            s.new_provider = null;
        }
    }
    if (s.new_provider) |n| {
        var draft = custom(.{ .id = try f.fmt("custom-{d}", .{n}), .api = "openai-responses", .enabled = true });
        draft.creating = true;
        return draft;
    }
    return selected;
}

fn editor(p: *l.Pane, prov: Provider) !pcol.ProviderConfig {
    const f = p.f;
    const s = f.s;
    var cfg = prov.config;
    const key = prov.key;
    try p.section(if (prov.creating) s.local("New custom provider", "添加自定义供应商") else m.fallback(cfg.name, cfg.id));
    cfg.name = (try p.edit(w.childId(key, 6), s.local("Name", "名称"), cfg.name, s.local("Provider name", "供应商名称"))).text();
    const protocols = [_]m.Str{ "openai-responses", "openai-completions", "anthropic-messages", cfg.api };
    const protocol_count: usize = if (cfg.api.len > 0 and l.selected(&protocols, cfg.api) == 3) 4 else 3;
    const choices = protocols[0..protocol_count];
    const protocol = try s.editor(w.childId(key, 7), m.fallback(cfg.api, protocols[0]), false);
    if (try p.menu(w.childId(key, 7), s.local("Protocol", "协议"), choices, l.selected(choices, protocol.text()))) |i| try protocol.setText(choices[i]);
    cfg.api = protocol.text();
    cfg.base_url = (try p.edit(w.childId(key, 1), s.tr(.base_url), cfg.base_url, "https://…")).text();
    cfg.api_key = try password(f, w.childId(key, 2), try p.field(s.tr(.api_key)), cfg.api_key);
    const count: usize = if (prov.creating) 1 else 2;
    const actions = [_]m.SettingsAction{ .{ .provider_save = cfg }, .{ .provider_delete = cfg.id } };
    const labels = [_]m.Str{ s.tr(.save), s.tr(.delete) };
    var row = p.row(30);
    for (0..count) |i| {
        if (try l.settingsGlassButton(f.c, w.childId(key, if (i == 0) 5 else 8), row, labels[i], null, true)) try f.emit(actions[i]);
        row = row.inset(.{ .right = 8 + try l.buttonWidth(f.c, labels[i], null) });
    }
    return cfg;
}

pub const effortLabel = @import("thinking_level.zig").label;

fn context(f: *m.Frame, tokens: i64) !m.Str {
    if (tokens <= 0) return "";
    if (@rem(tokens, 1_000_000) == 0) return f.fmt("{d}M", .{@divTrunc(tokens, 1_000_000)});
    if (tokens >= 1_000_000) return f.fmt("{d:.1}M", .{@as(f64, @floatFromInt(tokens)) / 1_000_000});
    if (tokens >= 1000) return f.fmt("{d}K", .{@divTrunc(tokens, 1000)});
    return f.fmt("{d}", .{tokens});
}

const Model = struct {
    key: m.Str,
    name: m.Str,
    efforts: []const m.Str,
    effort: m.Str = "",
    tokens: i64,
    default: bool = false,
    reasoning: bool,
    vision: bool,
    tools: bool,
    agents: []const m.Str = &.{},
};

fn fromRuntime(model: pcol.ModelInfo) Model {
    const ctx = model.context_window orelse pcol.ContextWindowInfo{};
    return .{ .key = model.id, .name = model.name, .efforts = model.efforts orelse &.{}, .effort = model.default_effort, .tokens = if (ctx.default > 0) ctx.default else ctx.max, .reasoning = model.reasoning orelse ((if (model.efforts) |list| list.len > 0 else false)), .vision = model.input_images orelse false, .tools = model.tool_calling orelse false, .default = model.is_default };
}

fn fromProvider(model: pcol.CustomModelEntry) Model {
    return .{ .key = model.id, .name = model.name, .efforts = model.efforts orelse &.{}, .tokens = model.context_window, .reasoning = model.reasoning or (if (model.efforts) |list| list.len > 0 else false), .vision = model.input_images, .tools = model.tool_calling orelse false, .agents = model.agents orelse &.{} };
}

fn routedModel(data: *m.SettingsData, provider: m.Str, model: m.Str, runtime: m.Str) ?m.Str {
    const rt = g.runtime(data, runtime) orelse return null;
    for (rt.Models orelse &.{}) |entry| {
        if (m.equal(entry.custom_provider_id, provider) and (m.equal(entry.resolved_id, model) or m.equal(entry.id, model))) return entry.id;
    }
    return null;
}

fn hasAgent(agents: []const m.Str, rid: m.Str) bool {
    for (agents) |raw| if (m.equal(pcol.canonicalRuntimeId(raw), rid)) return true;
    return false;
}

// Before the first probe arrives, the three configurable wire protocols have
// known daemon routes. Prefer the reported routes as soon as they're available.
fn protocolRuntimes(api: m.Str) []const m.Str {
    if (m.equal(api, "openai-responses") or m.equal(api, "openai-completions")) return &.{ "codex", "dim", "pi" };
    if (m.equal(api, "anthropic-messages")) return &.{ "claude", "dim", "pi" };
    if (m.equal(api, "google-generative-ai") or m.equal(api, "google")) return &.{ "dim", "pi" };
    return &.{};
}

fn runtimePicker(p: *l.Pane, prov: Provider) !m.Str {
    const s = p.f.s;
    var ids: [5]m.Str = undefined;
    var labels: [5]m.Str = undefined;
    var n: usize = 0;
    for (g.runtime_ids, g.runtime_names) |rid, label| {
        const advertised = if (g.runtime(&s.data, rid)) |rt| for (rt.Models orelse &.{}) |entry| {
            if (m.equal(entry.custom_provider_id, prov.config.id)) break true;
        } else false else false;
        const assigned = for (prov.config.models orelse &.{}) |model| {
            if (hasAgent(model.agents orelse &.{}, rid)) break true;
        } else false;
        if (!advertised and !assigned and !hasAgent(prov.config.agents orelse &.{}, rid)) continue;
        ids[n] = rid;
        labels[n] = label;
        n += 1;
    }
    if (n == 0) {
        const compatible = protocolRuntimes(prov.config.api);
        for (g.runtime_ids, g.runtime_names) |rid, label| {
            if (!hasAgent(compatible, rid)) continue;
            ids[n] = rid;
            labels[n] = label;
            n += 1;
        }
        if (n == 0) return "";
    }
    const target = try s.editor(w.childId(prov.key, 11), ids[l.selected(ids[0..n], s.prefs.LastRuntime)], false);
    var index = l.selected(ids[0..n], target.text());
    const field = try p.field(s.local("Runtime", "智能体运行时"));
    if (try l.choiceWithIcons(p.f, w.childId(prov.key, 11), field, labels[0..n], index, .{ .runtimes = ids[0..n] })) |i| {
        index = i;
        try target.setText(ids[i]);
    }
    return ids[index];
}

fn configuredProvider(data: *const m.SettingsData, key: m.Str) bool {
    for (data.settings.model_providers orelse &.{}) |provider|
        if (std.ascii.eqlIgnoreCase(provider.id, key)) return true;
    return false;
}

fn saveDefault(f: *m.Frame, pick: m.ModelChoice) !void {
    // Legacy custom catalogs may share a built-in ID. The general desktop
    // selection action resolves custom aliases first, so address this runtime directly.
    if (configuredProvider(&f.s.data, pick.provider))
        return f.emit(.{ .runtime_set_default = .{ .runtime = pick.provider, .model = pick.model, .effort = pick.effort } });
    return f.emit(.{ .select_model_default = pick });
}

fn catalog(p: *l.Pane, prov: Provider, fill_height: bool) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    try p.section(s.local("Model Studio", "模型工作室"));
    const target = if (prov.builtin) prov.config.id else try runtimePicker(p, prov);
    const query = try s.editor(id("model.search"), "", false);
    _ = try w.textInput(c, id("model.search"), p.row(32), query, .{ .placeholder = s.tr(.search_models) });
    const filters = [_]m.Str{ s.local("All", "全部"), s.local("Reasoning", "推理"), s.local("Vision", "视觉"), s.local("Tools", "工具"), s.local("Long context", "长上下文") };
    var filter_row = p.row(28);
    var fx = filter_row.x;
    for (filters, 0..) |label, i| {
        const width = @min(filter_row.w, try l.buttonWidth(c, label, null));
        if (fx > filter_row.x and fx + width > filter_row.right()) {
            filter_row = p.row(28);
            fx = filter_row.x;
        }
        const chip = rect(fx, filter_row.y, width, 26);
        fx += width + 4;
        if (chip.intersect(p.view).isEmpty()) continue;
        const input = try c.control(w.childId(id("models.capability"), i), chip, true);
        if (input.clicked) {
            s.capability_filter = i;
            c.requestFrame();
        }
        if (s.capability_filter == i) try ui.glass.paintLiquidActivePill(c, chip, 13, 1) else try l.choiceSurface(c, chip, input, false);
        try c.labelWeight(chip, label, 11.5, .medium, c.palette.text, true);
    }
    const runtimes = if (prov.runtime) |rt| rt.Models orelse &.{} else &.{};
    const models = prov.config.models orelse &.{};
    const count = if (prov.builtin) runtimes.len else models.len;
    const cfg = if (s.data.settings.runtimes) |map| map.map.get(target) orelse pcol.RuntimeConfig{} else pcol.RuntimeConfig{};
    const chosen = s.data.selected_model;
    const legacy_custom = configuredProvider(&s.data, chosen.provider);
    const last_runtime = if (legacy_custom) s.prefs.LastRuntime else m.fallback(chosen.provider, s.prefs.LastRuntime);
    const same_runtime = target.len > 0 and m.equal(pcol.canonicalRuntimeId(last_runtime), target);
    const prefer_last = same_runtime and chosen.model.len > 0 and (!configuredProvider(&s.data, target) or cfg.model.len == 0);
    var seen: usize = 0;
    for (0..count) |i| {
        const model = if (prov.builtin) fromRuntime(runtimes[i]) else fromProvider(models[i]);
        if (!matches(model.name, query.text()) and !matches(model.key, query.text())) continue;
        const include = switch (s.capability_filter) {
            1 => model.reasoning,
            2 => model.vision,
            3 => model.tools,
            4 => model.tokens >= 128_000,
            else => true,
        };
        if (!include) continue;
        const tile = p.row(44);
        seen += 1;
        const mid = modelId(prov.key, model.key);
        const qualified = if (prov.builtin) model.key else routedModel(&s.data, prov.config.id, model.key, target) orelse try f.fmt("{s}/{s}", .{ prov.config.id, model.key });
        const available = target.len > 0 and (model.agents.len == 0 or hasAgent(model.agents, target));
        const legacy_match = !prov.builtin and m.equal(chosen.provider, prov.config.id) and m.equal(chosen.model, model.key);
        const selected = if (prefer_last) m.equal(chosen.model, qualified) or legacy_match else if (cfg.model.len > 0) m.equal(cfg.model, qualified) else model.default;
        const saved_effort = if (selected) (if (prefer_last) chosen.effort else cfg.effort) else "";
        const efforts = model.efforts;
        const preferred = m.fallback(saved_effort, model.effort);
        const use_default = selected and (prefer_last or cfg.model.len > 0) and saved_effort.len == 0;
        const effort = if (!use_default and efforts.len > 0) efforts[l.selected(efforts, preferred)] else "";
        var pick = m.ModelChoice{ .provider = target, .model = qualified, .effort = effort };
        if (selected and available and efforts.len > 0) {
            const track = m.keyed(m.keyed(id("catalog.effort"), target), qualified);
            if (try @import("thinking_level.zig").control(p, track, efforts, effort)) |value|
                try saveDefault(f, .{ .provider = target, .model = qualified, .effort = value });
        }
        if (tile.intersect(p.view).isEmpty()) continue;
        var fav = false;
        for (s.data.favorites) |v| {
            if ((m.equal(v.provider, target) and m.equal(v.model, qualified)) or (m.equal(v.provider, prov.config.id) and m.equal(v.model, model.key))) {
                fav = true;
                break;
            }
        }
        const result = try w.modelRow(c, mid, tile, .{
            .title = m.fallback(model.name, model.key),
            .brand_slug = @import("rich").ai_logo.catalogModelBrandSlug(m.fallback(target, prov.config.id), qualified, model.name),
            .context_badge = try context(f, model.tokens),
            .effort = if (efforts.len == 0) "" else effortLabel(s, effort),
            .effort_runtime = if (target.len > 0) target else null,
            .selected = selected,
            .favorited = fav,
        });
        if (result.clicked and available) try saveDefault(f, pick);
        if (result.star_clicked) try f.emit(.{ .toggle_favorite_model = if (available) pick else .{ .provider = prov.config.id, .model = model.key } });
        const menu_key = w.childId(mid, 2);
        if (result.effort_clicked and available and efforts.len > 0) s.menu = menu_key;
        if (s.menu == menu_key) {
            const labels = try c.temp().alloc(m.Str, efforts.len);
            for (efforts, labels) |value, *label| label.* = effortLabel(s, value);
            var open = true;
            const res = try w.contextMenu(c, menu_key, result.effort_rect, labels, l.selected(efforts, effort), &open);
            if (!open) s.menu = null;
            if (res.changed) {
                pick.effort = efforts[res.index];
                try saveDefault(f, pick);
            }
        }
    }
    if (seen == 0) try p.note(s.tr(.no_models)) else if (target.len == 0) try p.note(s.local("No runtime advertises these models yet.", "尚无运行时提供这些模型。"));
    if (fill_height) p.y = @max(p.y, p.start + p.view.h - 54);
    const footer = p.spacedRow(26, 0);
    try w.divider(c, rect(footer.x, footer.y, footer.w, 1 / c.scale), false);
    const count_label = if (seen == count) try f.fmt("{d} {s}", .{ count, s.local(if (count == 1) "model" else "models", "个模型") }) else try f.fmt("{d} / {d} {s}", .{ seen, count, s.local("models", "个模型") });
    try c.labelStyled(footer, count_label, .{ .px = 11, .color = c.palette.text_muted, .align_x = .right });
}

fn stage(p: *l.Pane, prov: Provider, fill_height: bool) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    try p.beginSection();
    const head = p.row(34);
    try c.agentTile(prov.config.id, rect(head.x, head.y + 2, 30, 30), true);
    const rt = prov.runtime orelse pcol.RuntimeInfo{};
    const active = if (prov.builtin) rt.Available else prov.config.enabled;
    const status = if (prov.builtin) (if (active) s.local("Installed", "已安装") else s.local("Missing", "未安装")) else if (active) s.local("Enabled", "已启用") else s.local("Disabled", "已停用");
    try w.badge(c, rect(head.right() - 76, head.y + 7, 76, 20), status, if (active) .success else .neutral);
    try c.labelWeight(head.inset(.{ .left = 39, .right = 84 }), m.fallback(prov.config.name, prov.config.id), 16, .semibold, c.palette.text, false);
    const labels = [_]m.Str{ s.tr(.test_connection), s.tr(.fetch_models), s.local("Configure", "配置") };
    var areas: [3]w.Rect = undefined;
    var row = p.row(28);
    var x = row.x;
    for (labels, &areas) |label, *area| {
        const width = @min(row.w, try l.buttonWidth(c, label, null));
        if (x > row.x and x + width > row.right()) {
            row = p.row(28);
            x = row.x;
        }
        area.* = rect(x, row.y, width, 28);
        x += width + 6;
    }
    if (try l.settingsGlassButton(c, w.childId(prov.key, 12), areas[2], labels[2], null, !prov.creating)) {
        if (prov.builtin) {
            s.runtime_index = l.selected(&g.runtime_ids, prov.config.id);
            s.show(.agents);
            try f.emit(.{ .select_tab = .agents });
        } else {
            s.provider_config_open = !s.provider_config_open;
            c.requestFrame();
        }
    }
    const test_clicked = try l.settingsGlassButton(c, w.childId(prov.key, 3), areas[0], labels[0], null, true);
    const fetch_clicked = try l.settingsGlassButton(c, w.childId(prov.key, 4), areas[1], labels[1], null, true);
    if (s.data.provider_status.len > 0 and !prov.builtin) try p.note(s.data.provider_status);
    var cfg = prov.config;
    if (!prov.builtin and (s.provider_config_open or prov.creating)) cfg = try editor(p, prov);
    if (test_clicked) try f.emit(if (prov.builtin) .refresh_runtimes else .{ .provider_test_connection = cfg });
    if (fetch_clicked) try f.emit(if (prov.builtin) .refresh_runtimes else .{ .provider_fetch_models = cfg });
    if (!prov.creating) try catalog(p, prov, fill_height);
    try p.endSection();
}

pub fn paint(p: *l.Pane) !void {
    const f = p.f;
    const s = f.s;
    const wide = p.body.w >= 620;
    const old_provider = s.provider;
    const height = if (wide) @max(80, p.view.bottom() - (p.y + p.scroll.offset) - 16) else 212;
    const left = rect(p.body.x, p.y, if (wide) 236 else p.body.w, height);
    try l.glassCard(f.c, left);
    const rail_inner = left.inset(.all(8));
    const query = try s.editor(id("provider.search"), "", false);
    _ = try w.textInput(f.c, id("provider.search"), rect(rail_inner.x, rail_inner.y, rail_inner.w, 30), query, .{ .placeholder = s.local("Search providers", "搜索供应商") });
    try addProvider(f, rect(rail_inner.x, rail_inner.bottom() - 30, rail_inner.w, 30));
    const prov = blk: {
        const list = rail_inner.inset(.{ .top = 38, .bottom = 38 });
        var scroll = try l.Pane.begin(f, list, list.w, id("provider.list"), &s.provider_scroll);
        defer scroll.restore();
        const selected = try rail(&scroll, query.text());
        try scroll.finish();
        break :blk selected;
    };
    if (wide) {
        const right = rect(left.right() + 12, left.y, p.body.right() - left.right() - 12, height);
        const inner = right.inset(.all(8));
        var body = try l.Pane.begin(f, inner, inner.w, id("model.stage"), &s.model_scroll);
        defer body.restore();
        try stage(&body, prov, true);
        try body.finish();
        p.y = right.bottom();
    } else {
        p.y = left.bottom() + 12;
        if (old_provider != s.provider) {
            p.scroll.offset = p.y - p.start;
            f.c.requestFrame();
        }
        try stage(p, prov, false);
    }
}
