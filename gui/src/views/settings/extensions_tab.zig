const std = @import("std");
const Query = @import("core").search.Query;
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const Kind = m.HostImportKind;
const kinds = [_]Kind{ .skill, .mcp, .plugin, .hook };
const agents = [_]struct { rid: m.Str, label: m.Str }{
    .{ .rid = "codex", .label = "Codex" },
    .{ .rid = "claude", .label = "Claude" },
    .{ .rid = "agy", .label = "AGY" },
    .{ .rid = "pi", .label = "Pi" },
    .{ .rid = "dim", .label = "Dim" },
    .{ .rid = "opencode", .label = "OpenCode" },
};
const pcol = m.protocol;
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;

fn compatTone(rep: pcol.PiCompatReport) w.Tone {
    if (rep.hard_blocked or std.ascii.eqlIgnoreCase(rep.level, "blocked")) return .danger;
    if (std.ascii.eqlIgnoreCase(rep.level, "partial") or std.ascii.eqlIgnoreCase(rep.level, "warn")) return .warning;
    if (std.ascii.eqlIgnoreCase(rep.level, "compatible") or std.ascii.eqlIgnoreCase(rep.level, "ok")) return .success;
    return .neutral;
}

fn compatPanel(p: *Pane, target: m.Str, rep: pcol.PiCompatReport) !void {
    const f = p.f;
    const s = f.s;
    const issues = rep.issues orelse &.{};
    const summary = m.fallback(s.local(rep.summary, m.fallback(rep.summary_zh, rep.summary)), rep.level);
    const header = try f.fmt("{s}: {s} ({d} {s})", .{
        m.fallback(target, "Pi Package"),
        m.fallback(summary, s.local("Checked", "已检测")),
        issues.len,
        s.local("issues", "项提示"),
    });
    try l.banner(p, header, compatTone(rep));
    for (issues[0..@min(issues.len, 6)]) |iss| {
        const title = s.local(iss.title, m.fallback(iss.title_zh, iss.title));
        const detail = s.local(iss.detail, m.fallback(iss.detail_zh, iss.detail));
        try l.wrapNote(p, try f.fmt("[{s}] {s}: {s}", .{ m.fallback(iss.severity, "info"), title, detail }), if (m.equal(iss.severity, "error")) f.c.palette.danger else f.c.palette.text_muted);
    }
}

fn itemType(comptime kind: Kind) type {
    return switch (kind) {
        .skill => pcol.SkillItem,
        .mcp => pcol.MCPItem,
        .plugin => pcol.PluginItem,
        .hook => pcol.HookItem,
    };
}

fn entries(comptime kind: Kind, data: *const pcol.ExtensionsState) []const itemType(kind) {
    return switch (kind) {
        .skill => data.skills,
        .mcp => data.mcps,
        .plugin => data.plugins,
        .hook => data.hooks,
    } orelse &.{};
}

fn hostEntries(comptime kind: Kind, data: *const pcol.ExtensionsState) @TypeOf(@field(data, "host_" ++ @tagName(kind) ++ "s").?) {
    return @field(data, "host_" ++ @tagName(kind) ++ "s") orelse &.{};
}

const Item = struct {
    key: m.Str,
    config_id: m.Str,
    name: m.Str,
    desc: m.Str,
    origin: m.Str,
    enabled: bool,
    read_only: bool,
    runtimes: ?[]const m.Str,
    hook_event: ?m.Str,

    fn shared(item: Item) bool {
        return m.equal(item.origin, "shared") or m.equal(item.origin, "shared-agents") or std.mem.startsWith(u8, item.origin, "project-");
    }

    fn builtin(item: Item) bool {
        return m.equal(item.origin, "builtin") or m.equal(item.origin, "system");
    }

    fn eligible(item: Item, rid: m.Str) bool {
        const event = item.hook_event orelse return true;
        for ([_]m.Str{ "host-", "project-" }) |prefix| {
            if (std.mem.startsWith(u8, item.origin, prefix) and !m.equal(item.origin, "project-agents") and
                !m.equal(pcol.canonicalRuntimeId(item.origin[prefix.len..]), rid)) return false;
        }
        if (m.equal(event, "PreCompact") or m.equal(event, "PostCompact") or m.equal(event, "SessionEnd"))
            return m.equal(rid, "claude") or m.equal(rid, "codex") or m.equal(rid, "pi");
        if (m.equal(event, "PermissionRequest")) return m.equal(rid, "claude") or m.equal(rid, "codex") or m.equal(rid, "dim");
        for ([_]m.Str{ "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop" }) |supported| {
            if (m.equal(event, supported)) return true;
        }
        return false;
    }

    fn selected(item: Item, rid: m.Str) bool {
        if (!item.eligible(rid)) return false;
        const mask = item.runtimes orelse return true;
        if (mask.len == 0) return true;
        for (mask) |raw| if (m.equal(pcol.canonicalRuntimeId(raw), rid)) return true;
        return false;
    }

    fn matchesLens(item: Item, lens: usize) bool {
        return lens == 0 or (item.enabled and item.selected(agents[lens - 1].rid));
    }
};

fn itemInfo(comptime kind: Kind, raw: itemType(kind)) Item {
    const cfg = if (kind == .hook or kind == .mcp) raw.config else raw;
    const config_id = if (kind == .skill and std.mem.startsWith(u8, raw.key, "managed:"))
        raw.key["managed:".len..]
    else if (kind == .skill) raw.key else m.fallback(cfg.id, raw.key);
    const detail = switch (kind) {
        .skill => cfg.path,
        .plugin => cfg.source,
        .mcp => m.fallback(cfg.url, cfg.command),
        .hook => cfg.command,
    };
    return .{
        .key = raw.key,
        .config_id = config_id,
        .name = m.fallback(cfg.name, config_id),
        .desc = m.fallback(cfg.description, detail),
        .origin = cfg.origin,
        .read_only = if (kind == .plugin) false else raw.read_only,
        .enabled = cfg.enabled,
        .runtimes = cfg.runtimes,
        .hook_event = if (kind == .hook) cfg.event else null,
    };
}

fn hostOrigin(origin: m.Str) m.Str {
    return if (std.mem.startsWith(u8, origin, "host-")) origin["host-".len..] else origin;
}

fn matchesHost(origin: m.Str, lens: usize) bool {
    return lens == 0 or m.equal(pcol.canonicalRuntimeId(hostOrigin(origin)), agents[lens - 1].rid);
}

const Counts = struct {
    tabs: [5]usize = @splat(0),
    enabled: [agents.len][4]i64 = @splat(@splat(0)),

    fn collect(data: *const pcol.ExtensionsState, lens: usize) Counts {
        var result = Counts{};
        inline for (kinds, 0..) |kind, k| {
            for (entries(kind, data)) |raw| {
                const item = itemInfo(kind, raw);
                if (item.matchesLens(lens)) result.tabs[k] += 1;
                if (item.enabled) for (agents, 0..) |agent, i| {
                    if (item.selected(agent.rid)) result.enabled[i][k] += 1;
                };
            }
            for (hostEntries(kind, data)) |cand| {
                const cfg = if (kind == .hook or kind == .mcp) cand.config else cand;
                if (matchesHost(cfg.origin, lens)) result.tabs[4] += 1;
            }
        }
        // Prefer the daemon's effective totals when it supplies a runtime summary.
        if (data.summaries) |summaries| for (agents, 0..) |agent, i| {
            if (summaries.map.get(agent.rid)) |sum| result.enabled[i] = .{ sum.enabled_skill_count, sum.enabled_mcp_count, sum.enabled_plugin_count, sum.enabled_hook_count };
        };
        return result;
    }
};

const Change = union(enum) { enabled: bool, runtimes: []const m.Str };

fn saveItem(p: *Pane, comptime kind: Kind, item: Item, change: Change) !void {
    var next = p.f.s.data.extensions.settings;
    const a = p.f.c.temp();
    const managed_field = switch (kind) {
        .skill => "managed_skills",
        .mcp => "mcp_servers",
        .plugin => "managed_plugins",
        .hook => "hooks",
    };
    if (!item.shared()) {
        const list = @field(next, managed_field) orelse &.{};
        for (list, 0..) |cfg, i| {
            if (!std.ascii.eqlIgnoreCase(cfg.id, item.config_id)) continue;
            const copy = try a.dupe(@TypeOf(cfg), list);
            switch (change) {
                .enabled => |on| copy[i].enabled = on,
                .runtimes => |mask| copy[i].runtimes = mask,
            }
            @field(next, managed_field) = copy;
            return p.f.emit(.{ .extensions_save_settings = next });
        }
    }

    const field = "shared_" ++ @tagName(kind) ++ "_overrides";
    var overrides = pcol.Map(pcol.ExtensionOverride){};
    if (@field(next, field)) |existing| overrides.map = try existing.map.clone(a);
    var ov = overrides.map.get(item.key) orelse pcol.ExtensionOverride{};
    switch (change) {
        .enabled => |on| ov.disabled = !on,
        .runtimes => |mask| ov.runtimes = mask,
    }
    if (ov.disabled or (ov.runtimes != null and ov.runtimes.?.len > 0)) {
        try overrides.map.put(a, item.key, ov);
    } else _ = overrides.map.swapRemove(item.key);
    @field(next, field) = overrides;
    try p.f.emit(.{ .extensions_save_settings = next });
}

fn parseEnvLines(c: *w.UiContext, raw: m.Str) !?pcol.Map(m.Str) {
    var map = pcol.Map(m.Str){};
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
            const k = std.mem.trim(u8, trimmed[0..eq], " \t");
            const v = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
            if (k.len > 0) try map.map.put(c.temp(), k, v);
        }
    }
    return if (map.map.count() > 0) map else null;
}

fn parseArgsTokens(c: *w.UiContext, raw: m.Str) ![]const m.Str {
    var out: std.ArrayList(m.Str) = .empty;
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |tok| try out.append(c.temp(), tok);
    return out.items;
}

fn rightAccentButton(c: *w.UiContext, key: u64, area: w.Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    const bw = @min(area.w, try l.buttonWidth(c, label, icon));
    return l.accentButton(c, key, rect(area.right() - bw, area.y + (area.h - 28) / 2, bw, 28), label, icon, enabled);
}

fn widthOf(c: *w.UiContext, text: m.Str, px: f32) !f32 {
    const size = try c.text.measure(text, .{ .px = px * c.scale, .weight = .medium }, 0);
    return @ceil(size.width / c.scale);
}

fn widthOfWeight(c: *w.UiContext, text: m.Str, px: f32, weight: w.FontWeight) !f32 {
    const size = try c.text.measure(text, .{ .px = px * c.scale, .weight = weight }, 0);
    return @ceil(size.width / c.scale);
}

fn widthOfNumeric(c: *w.UiContext, text: m.Str, px: f32) !f32 {
    const size = try c.text.measure(text, .{ .px = px * c.scale, .weight = .semibold, .tnum = true }, 0);
    return @ceil(size.width / c.scale);
}

// Keep each control intact when the settings pane becomes narrow.
const PillRow = struct {
    p: *Pane,
    row: w.Rect,
    x: f32,

    fn begin(p: *Pane, height: f32) PillRow {
        const row = p.spacedRow(height, 0);
        return .{ .p = p, .row = row, .x = row.x };
    }

    fn take(flow: *PillRow, width: f32) w.Rect {
        if (flow.x > flow.row.x and flow.x + width > flow.row.right()) {
            flow.p.y += 6;
            flow.row = flow.p.spacedRow(flow.row.h, 0);
            flow.x = flow.row.x;
        }
        const r = rect(flow.x, flow.row.y, @min(flow.row.w, width), flow.row.h);
        flow.x = r.right() + 6;
        return r;
    }
};

fn pillSurfaceRadius(c: *w.UiContext, key: u64, r: w.Rect, radius: f32, hit: w.Interaction, active: bool) !void {
    const ht = try c.tweenInteractive(w.childId(key, 777), if (!active and hit.hovered and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
    try ui.glass.paintLiquidButtonEx(c, r, radius, if (active) .accent_subtle else .subtle, hit.hovered, hit.pressed, hit.focused, false, ht, 0, 0, .{});
}

fn greenToggle(p: *Pane, key: u64, r: w.Rect, on: bool) !?bool {
    const c = p.f.c;
    const fill = c.palette.accent_fill;
    defer c.palette.accent_fill = fill;
    c.palette.accent_fill = c.palette.success;
    return p.toggleAt(key, r, on);
}

fn policyRow(p: *Pane, comptime field: []const u8, title: m.Str, subtitle: m.Str) !void {
    const c = p.f.c;
    const tw = @max(1, p.body.w - (w.ControlMetrics.switch_w + 18));
    var ref = try c.text.layoutLinesReadOnly(c.temp(), subtitle, .{ .px = 12 * c.scale }, tw * c.scale, .word, false);
    defer ref.deinit();
    var lines = ref.get().*;
    lines.line_height = 12 * 1.45 * c.scale;
    const sub_h = l.num(lines.metrics.line_count) * 12 * 1.45;
    const r = p.spacedRow(13 + 19 + 3 + sub_h + 13, 0);
    if (r.intersect(p.view).isEmpty()) return;
    try c.labelWeight(rect(r.x, r.y + 13, tw, 19), title, 13.5, w.numericWeight(580), c.palette.text, false);
    try lines.emitGlyphs(c.scene, r.x * c.scale, (r.y + 35) * c.scale, c.palette.text_muted);
    var next = p.f.s.data.extensions.settings;
    if (try greenToggle(p, id("ext." ++ field), r, @field(next, field) orelse true)) |on| {
        @field(next, field) = on;
        p.f.s.data.extensions.settings = next;
        try p.f.emit(.{ .extensions_save_settings = next });
    }
}

fn divider(p: *Pane) !void {
    if (p.group != null) {
        try p.cardDivider();
    } else {
        const line = p.spacedRow(1 / p.f.c.scale, 0);
        if (!line.intersect(p.view).isEmpty()) try w.divider(p.f.c, line, false);
    }
}

fn cleanStartupCard(p: *Pane, counts: Counts) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    try p.beginSection();
    try policyRow(p, "clean_startup", s.local("Clean startup isolation", "纯净启动隔离"), s.local(
        "On startup, only built-in agent capabilities, enabled shared-directory items, and managed extensions load; private CLI directories stay isolated until imported.",
        "启动时仅加载各 Agent 内置系统能力、共享目录启用项与独立托管扩展；各 CLI 私有目录保持隔离，按需导入后才会加载。",
    ));
    try divider(p);
    p.y += 10;
    var flow = PillRow.begin(p, 28);
    var lens_sel = s.ext_agent_filter;
    const LensItem = struct { key: u64, rid: ?m.Str, label: m.Str, count: ?i64, r: w.Rect, visible: bool };
    var items: [1 + agents.len]LensItem = undefined;
    var lens_tiles: [1 + agents.len]w.Rect = undefined;
    var lens_ids: [1 + agents.len]u64 = undefined;
    var lens_hits: [1 + agents.len]w.Interaction = @splat(.{});
    {
        const lbl = s.local("All agents", "全部 Agent");
        const lw = try widthOfWeight(c, lbl, 12, w.numericWeight(540));
        const r = flow.take(20 + 12.5 + 5 + lw);
        items[0] = .{ .key = id("ext.lens.all"), .rid = null, .label = lbl, .count = null, .r = r, .visible = !r.intersect(p.view).isEmpty() };
        lens_tiles[0] = r;
        lens_ids[0] = id("ext.lens.all");
    }
    for (agents, counts.enabled, 1..) |agent, totals, i| {
        const total = totals[0] + totals[1] + totals[2] + totals[3];
        const lw = try widthOfWeight(c, agent.label, 12, w.numericWeight(540));
        const digits = try f.fmt("{d}", .{total});
        const nw = 5 + try widthOfNumeric(c, digits, 11);
        const r = flow.take(18 + 14 + 5 + lw + nw);
        const key = m.keyed(id("ext.lens"), agent.rid);
        items[i] = .{ .key = key, .rid = agent.rid, .label = agent.label, .count = total, .r = r, .visible = !r.intersect(p.view).isEmpty() };
        lens_tiles[i] = r;
        lens_ids[i] = key;
    }
    const prev_idx = @min(lens_sel, agents.len);
    const choice = try ui.liquid.choose(c, id("ext.lens.strip"), &lens_tiles, prev_idx, .{
        .bar = true,
        .ids = &lens_ids,
        .hits = &lens_hits,
    });
    if (choice.activated) {
        if (choice.changed) {
            lens_sel = choice.index;
        } else if (prev_idx > 0 and lens_hits[prev_idx].clicked) {
            lens_sel = 0;
        }
    }
    const active_idx = if (choice.activated) @min(lens_sel, agents.len) else choice.index;
    const chip_rad: f32 = 14;
    var glass_lens = choice.lens;
    glass_lens.track_bounds = null;
    const raised = glass_lens.raised(c);
    const rest_k = 1 - raised;
    for (items, lens_hits) |it, hit| {
        if (!it.visible) continue;
        const face = 1 - glass_lens.coverage(it.r) * rest_k;
        if (face <= 0.005) continue;
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        try pillSurfaceRadius(c, it.key, it.r, chip_rad, if (c.pressed == null) hit else .{}, false);
        if (face < 1) c.scene.applyPoseAndOpacity(first, clip, 0, 0, 1, 1, 0, 0, face);
    }
    if (rest_k > 0.01 and !glass_lens.bounds.intersect(p.view).isEmpty()) {
        try glass_lens.paintRest(c, glass_lens.bounds, chip_rad, 1);
    }
    for (items, lens_hits, 0..) |it, hit, i| {
        if (!it.visible) continue;
        const active = i == active_idx;
        if (hit.focused and c.focus_visible) try ui.glass.buttonFocus(c, it.r, chip_rad);
        const ink = if (active or hit.hovered) ui.glass.buttonInk(c.palette, .glass, false) else if (it.rid == null) c.palette.text_muted else c.palette.text;
        const weight = if (active) w.numericWeight(600) else w.numericWeight(540);
        const lw = try widthOfWeight(c, it.label, 12, weight);
        if (it.rid) |runtime| {
            const icon = rect(it.r.x + 9, it.r.y + (it.r.h - 14) / 2, 14, 14);
            try c.runtimeBrand(runtime, icon, null);
            try c.labelWeight(rect(icon.right() + 5, it.r.y, lw, it.r.h), it.label, 12, weight, ink, false);
            if (it.count) |n| {
                const digits = try f.fmt("{d}", .{n});
                const dw = try widthOfNumeric(c, digits, 11);
                try l.numericLabel(c, rect(it.r.right() - dw - 9, it.r.y, dw, it.r.h), digits, 11, if (active) ink else c.palette.text_muted);
            }
        } else {
            const icon = rect(it.r.x + 10, it.r.y + (it.r.h - 12.5) / 2, 12.5, 12.5);
            try c.icon(.globe, icon, ink);
            try c.labelWeight(rect(icon.right() + 5, it.r.y, lw, it.r.h), it.label, 12, weight, ink, false);
        }
    }
    if (!glass_lens.bounds.intersect(p.view).isEmpty()) {
        try glass_lens.paintTravelOverlay(c, glass_lens.bounds, chip_rad, 1);
    }
    var lens = lens_sel;
    if (lens > 0) {
        p.y += 8;
        const agent = agents[lens - 1];
        const n = counts.enabled[lens - 1];
        const heading = try f.fmt("{s}{s}{s}", .{ s.local("Active for ", "对 "), agent.label, s.local("", " 生效") });
        const heading_w = try widthOf(c, heading, 11.5);
        const summary = try f.fmt("· {d} {s} · {d} MCP · {d} {s} · {d} {s}", .{
            n[0],
            s.local("skills", "技能"),
            n[1],
            n[2],
            s.local("plugins", "插件"),
            n[3],
            s.local("hooks", "钩子"),
        });
        const reset = s.local("Show all agents", "显示全部 Agent");
        const bw = 16 + try widthOf(c, reset, 11);
        const summary_w = try widthOf(c, summary, 11.5);
        const stacked = p.body.w < bw + 52 + heading_w + summary_w;
        const wrap_counts = p.body.w < 44 + heading_w + summary_w;
        const r = p.spacedRow(if (wrap_counts) 74 else if (stacked) 55 else 32, 0);
        if (!r.intersect(p.view).isEmpty()) {
            try c.border(r, 8, ui.theme.withAlpha(c.palette.accent_surface, 0.55), ui.theme.withAlpha(c.palette.accent, 0.24), 1 / c.scale);
            try c.runtimeBrand(agent.rid, rect(r.x + 10, r.y + 9, 14, 14), null);
            try c.labelWeight(rect(r.x + 30, r.y, heading_w, 32), heading, 11.5, .medium, c.palette.accent, false);
            const nums_x = if (wrap_counts) r.x + 10 else r.x + 36 + heading_w;
            const nums_y = if (wrap_counts) r.y + 27 else r.y + 4;
            try l.numericLabel(c, rect(nums_x, nums_y, @min(summary_w, r.right() - nums_x - 8), 24), summary, 11.5, c.palette.text_muted);
            const reset_rect = rect(r.right() - bw - 6, r.bottom() - 27, bw, 22);
            if ((try l.shellButton(c, id("ext.lens.clear"), reset_rect)).clicked) lens = 0;
            try c.labelWeight(reset_rect, reset, 11, .medium, ui.glass.buttonInk(c.palette, .subtle, false), true);
        }
    }
    if (lens != s.ext_agent_filter) {
        s.ext_agent_filter = lens;
        s.ext_scope_menu = null;
        c.requestFrame();
    }
    p.y += 12;
    try p.endSection();
}

const Tool = struct { key: m.Str, en: m.Str, zh: m.Str, icon: w.IconId };
const actions = [_][]const Tool{
    &.{.{ .key = "ext.skill.create.toggle", .en = "New skill", .zh = "新建技能", .icon = .plus }},
    &.{
        .{ .key = "ext.mcp.add", .en = "Add MCP server", .zh = "添加 MCP 服务器", .icon = .plus },
    },
    &.{
        .{ .key = "ext.market.toggle", .en = "Pi Market", .zh = "Pi 插件市场", .icon = .sparkles },
        .{ .key = "ext.plugin.import", .en = "Import plugin", .zh = "导入插件", .icon = .download },
    },
    &.{.{ .key = "ext.hook.add", .en = "Add hook", .zh = "添加钩子", .icon = .plus }},
    &.{},
};

fn toolbarAction(f: *m.Frame, i: usize) !void {
    const s = f.s;
    switch (s.extension_tab) {
        0 => s.ext_create_skill_open = !s.ext_create_skill_open,
        1 => {
            s.ext_mcp_form_open = !s.ext_mcp_form_open;
            s.ext_mcp_transport = 0;
            s.ext_mcp_edit_key = null;
            s.ext_mcp_import_open = false;
        },
        2 => switch (i) {
            0 => {
                s.ext_market_open = !s.ext_market_open;
                if (s.ext_market_open and s.data.market.len == 0)
                    try f.emit(.{ .extension_search_market = (try s.editor(id("market.query"), "", false)).text() });
            },
            else => try f.emit(.extension_import_local_plugin),
        },
        3 => {
            s.ext_hook_form_open = !s.ext_hook_form_open;
            s.ext_hook_edit_key = null;
            s.ext_hook_event = 0;
        },
        else => {},
    }
    f.c.requestFrame();
}

fn tabBar(p: *Pane, counts: [5]usize) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    var labels: [5]m.Str = undefined;
    for ([_]m.Str{ s.local("Skills", "技能"), "MCP", s.local("Plugins", "插件"), s.local("Hooks", "钩子"), s.local("Host import", "本机导入") }, counts, &labels) |name, n, *label| {
        label.* = try f.fmt("{s} ({d})", .{ name, n });
    }
    const row = p.row(32);
    const tabs_w = try w.segmentedWidth(c, &labels, row.h);
    const seg = rect(row.x, row.y, @min(row.w, tabs_w), row.h);
    if (try p.pageTabs(id("ext.tabs"), seg, &labels, s.extension_tab)) |i| {
        s.extension_tab = i;
        s.ext_scope_menu = null;
        if (i == 4 and counts[4] == 0) try f.emit(.extension_reload);
        c.requestFrame();
    }
    const tools = actions[s.extension_tab];
    var widths: [3]f32 = undefined;
    var total: f32 = 0;
    for (tools, 0..) |tool, i| {
        widths[i] = @min(row.w, try l.buttonWidth(c, s.local(tool.en, tool.zh), tool.icon));
        total += widths[i] + (if (i == 0) @as(f32, 0) else 6);
    }
    var start: usize = 0;
    while (start < tools.len) {
        var end = start + 1;
        var line_w = widths[start];
        while (end < tools.len and line_w + widths[end] + 6 <= row.w) : (end += 1) line_w += 6 + widths[end];
        const band = if (total + seg.w + 8 <= row.w) row else p.row(28);
        var x = band.right() - line_w;
        for (tools[start..end], start..) |tool, i| {
            if (try l.glassButton(c, id(tool.key), rect(x, band.y + (band.h - 28) / 2, widths[i], 28), s.local(tool.en, tool.zh), tool.icon, true))
                try toolbarAction(f, i);
            x += widths[i] + 6;
        }
        start = end;
    }
    p.y += 2;
}

fn searchFilters(p: *Pane, comptime kind: Kind) !m.Str {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const key = id("ext." ++ @tagName(kind) ++ ".search");
    const ed = try s.editor(key, "", false);
    const labels = [_]m.Str{ s.local("All", "全部"), s.local("Enabled", "已启用"), s.local("Shared folder", "共享目录"), s.local("Managed", "独立托管") };
    const row = p.row(32);
    const filters_w = try w.segmentedWidth(c, &labels, row.h);
    const stacked = row.w < filters_w + 10 + 150;
    const search = rect(row.x, row.y, if (stacked) row.w else row.w - filters_w - 10, 32);
    if (!search.intersect(p.view).isEmpty()) {
        const focused = c.layout.focused == key;
        const rad = w.ControlMetrics.radius(search.h);
        try c.border(search, rad, l.glassTint(c.palette, 0.56, 0.40), if (focused) c.palette.focus else c.palette.border_subtle, if (focused) ui.theme.focusRingWidth() else 1 / c.scale);
        try c.icon(.search, rect(search.x + 11, search.y + 9, 14, 14), c.palette.icon_muted);
        const placeholder = switch (kind) {
            .skill => s.local("Search skills…", "搜索技能..."),
            .mcp => s.local("Search MCP…", "搜索 MCP..."),
            .plugin => s.local("Search plugins…", "搜索插件..."),
            .hook => s.local("Search hooks…", "搜索钩子..."),
        };
        _ = try w.textInput(c, key, search.inset(.{ .left = 23, .right = if (ed.text().len > 0) 30 else 5 }), ed, .{ .font = .{ .px = 12.5 }, .borderless = true, .placeholder = placeholder });
        if (ed.text().len > 0 and (try w.iconButton(c, w.childId(key, 0), rect(search.right() - 26, search.y + 6, 20, 20), .x, .{ .tooltip = s.local("Clear search", "清除搜索") })).clicked) {
            try ed.setText("");
            _ = c.layout.setFocus(key);
            c.requestFrame();
        }
    }
    const band = if (stacked) p.row(32) else row;
    const r = rect(band.right() - @min(filters_w, band.w), band.y, @min(filters_w, band.w), 32);
    if (try p.segmentAt(id("ext.origin"), r, &labels, s.ext_origin_filter)) |next| {
        s.ext_origin_filter = next;
        s.ext_scope_menu = null;
        c.requestFrame();
    }
    p.y += 4;
    return std.mem.trim(u8, ed.text(), " \t\r\n");
}

fn formField(p: *Pane, label: m.Str) !w.Rect {
    const r = p.row(32);
    const title_width = @min(180, r.w * 0.38);
    try p.f.c.label(rect(r.x, r.y, title_width - 6, r.h), label, 12.5, p.f.c.palette.text_muted, false);
    return r.inset(.{ .left = title_width });
}

fn formEdit(p: *Pane, key: u64, label: m.Str, initial: m.Str, placeholder: m.Str) !*m.Editor {
    const ed = try p.f.s.editor(key, initial, false);
    const r = try formField(p, label);
    if (!r.intersect(p.view).isEmpty()) _ = try w.textInput(p.f.c, key, r, ed, .{ .font = .{ .px = 12.5 }, .placeholder = placeholder });
    return ed;
}

fn createSkill(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    if (s.ext_create_skill_open) {
        try p.section(s.local("New skill", "新建技能"));
        p.pad(12);
        const name_ed = try formEdit(p, id("ext.skill.name"), s.local("Skill name", "技能名称"), "", "code-review");
        const desc_ed = try formEdit(p, id("ext.skill.desc"), s.local("Description", "描述"), "", s.local("When and how to use this skill", "描述适用场景与用法"));
        const body_ed = try s.editor(id("ext.skill.body"), "", true);
        _ = try w.textArea(c, id("ext.skill.body"), p.row(84), body_ed, .{ .font = .{ .px = 12.5 }, .placeholder = "# Skill instructions (SKILL.md)…" });
        const sr = p.actionRow(28);
        const trimmed = std.mem.trim(u8, name_ed.text(), " \t");
        if (!sr.intersect(p.view).isEmpty() and try rightAccentButton(c, id("ext.skill.create.save"), sr, s.local("Create skill", "创建技能"), .save, trimmed.len > 0)) {
            s.ext_create_skill_open = false;
            try f.emit(.{ .extension_create_skill = .{
                .name = trimmed,
                .description = std.mem.trim(u8, desc_ed.text(), " \t"),
                .content = body_ed.text(),
            } });
        }
        try p.endSection();
    }
}

fn editSource(p: *Pane, comptime kind: Kind, key: ?u64) ?itemType(kind) {
    const target = key orelse return null;
    for (entries(kind, &p.f.s.data.extensions)) |raw| {
        if (m.keyed(id(@tagName(kind) ++ ".item"), raw.key) == target) return raw;
    }
    return null;
}

fn mcpForm(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    if (!s.ext_mcp_form_open) return;
    if (try l.settingsGlassButton(c, id("ext.mcp.import.toggle"), p.row(28), s.local("Import JSON", "导入 JSON"), .upload, true)) s.ext_mcp_import_open = !s.ext_mcp_import_open;
    if (s.ext_mcp_import_open) {
        try p.section(s.local("Import JSON", "导入 JSON"));
        p.pad(12);
        const json_ed = try s.editor(id("ext.mcp.json"), "", true);
        _ = try w.textArea(c, id("ext.mcp.json"), p.row(84), json_ed, .{ .font = .{ .px = 12.5 }, .placeholder = "{\"mcpServers\": { ... }}" });
        const ir = p.actionRow(28);
        const trimmed = std.mem.trim(u8, json_ed.text(), " \t\r\n");
        if (!ir.intersect(p.view).isEmpty() and try rightAccentButton(c, id("ext.mcp.import.run"), ir, s.local("Import MCP JSON", "导入 MCP JSON"), .upload, trimmed.len > 0)) {
            const dup = try c.temp().dupe(u8, trimmed);
            try json_ed.setText("");
            s.ext_mcp_import_open = false;
            try f.emit(.{ .extension_import_mcp_json = dup });
        }
        try p.endSection();
    }
    const current = editSource(p, .mcp, s.ext_mcp_edit_key);
    if (s.ext_mcp_edit_key != null and current == null) return;
    var cfg = if (current) |item| item.config else pcol.MCPServerConfig{ .enabled = true };
    try p.section(if (current == null) s.local("Add MCP server", "添加 MCP 服务器") else s.local("Edit MCP server", "编辑 MCP 服务器"));
    const base = s.ext_mcp_edit_key orelse id("ext.mcp.new");
    const transports = [_]m.Str{ "stdio", "http" };
    const tr_r = try p.flatRow(s.local("Transport", "传输方式"), "", @min(p.body.w, 180), 31, true);
    if (try p.segmentAt(id("ext.mcp.transport"), tr_r, &transports, s.ext_mcp_transport)) |ti| s.ext_mcp_transport = ti;
    p.pad(10);
    const name = try formEdit(p, w.childId(base, 10), s.local("Server name / ID", "服务器名称 / ID"), m.fallback(cfg.name, cfg.id), "filesystem");
    cfg.transport = transports[s.ext_mcp_transport];
    if (s.ext_mcp_transport == 0) {
        cfg.command = (try formEdit(p, w.childId(base, 11), s.local("Command", "命令"), cfg.command, "npx")).text();
        const args = try std.mem.join(c.temp(), " ", cfg.args orelse &.{});
        const args_ed = try formEdit(p, w.childId(base, 12), s.local("Arguments", "参数"), args, "-y @modelcontextprotocol/server-filesystem .");
        if (!m.equal(args, args_ed.text())) cfg.args = try parseArgsTokens(c, args_ed.text());
        cfg.url = "";
    } else {
        cfg.url = (try formEdit(p, w.childId(base, 13), s.local("Endpoint URL", "服务端 URL"), cfg.url, "http://127.0.0.1:8080/mcp")).text();
        cfg.bearer_token_env = (try formEdit(p, w.childId(base, 15), s.local("Bearer token env var", "Bearer 令牌环境变量"), cfg.bearer_token_env, "TOKEN_ENV")).text();
        var header_lines: std.ArrayList(m.Str) = .empty;
        if (cfg.headers) |map| {
            var it = map.map.iterator();
            while (it.next()) |entry| try header_lines.append(c.temp(), try f.fmt("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }));
        }
        const initial = try std.mem.join(c.temp(), "\n", header_lines.items);
        try p.note(s.local("HTTP Headers", "HTTP 请求头"));
        const he = try s.editor(w.childId(base, 16), initial, true);
        _ = try w.textArea(c, w.childId(base, 16), p.row(68), he, .{ .placeholder = "Header=Value", .font = .{ .px = 12, .mono = true } });
        if (!m.equal(he.text(), initial)) cfg.headers = try parseEnvLines(c, he.text());
        cfg.command = "";
        cfg.args = null;
    }
    var lines: std.ArrayList(m.Str) = .empty;
    if (cfg.env) |env| {
        var it = env.map.iterator();
        while (it.next()) |entry| try lines.append(c.temp(), try f.fmt("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }));
    }
    const env_text = try std.mem.join(c.temp(), "\n", lines.items);
    const env_ed = try s.editor(w.childId(base, 14), env_text, true);
    _ = try w.textArea(c, w.childId(base, 14), p.row(56), env_ed, .{ .font = .{ .px = 12 }, .placeholder = "KEY=VALUE" });
    cfg.name = std.mem.trim(u8, name.text(), " \t");
    if (cfg.id.len == 0) cfg.id = cfg.name;
    if (try rightAccentButton(c, id("ext.mcp.save"), p.actionRow(28), s.local("Save MCP server", "保存 MCP 服务器"), .save, cfg.name.len > 0)) {
        if (!m.equal(env_text, env_ed.text())) cfg.env = try parseEnvLines(c, env_ed.text());
        try f.emit(.{ .extension_save_mcp = cfg });
        s.ext_mcp_form_open = false;
    }
    try p.endSection();
}

const hook_events = [_]m.Str{ "PreToolUse", "PostToolUse", "Stop", "Notification", "SessionStart", "UserPromptSubmit", "PreCompact", "PostCompact", "PermissionRequest", "SessionEnd" };

fn eventIndex(event: m.Str) usize {
    for (hook_events, 0..) |known, i| if (m.equal(known, event)) return i;
    return hook_events.len;
}

fn hookForm(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    if (!s.ext_hook_form_open) return;
    const current = editSource(p, .hook, s.ext_hook_edit_key);
    if (s.ext_hook_edit_key != null and current == null) return;
    var cfg = if (current) |item| item.config else pcol.HookConfig{ .enabled = true, .timeout_sec = 30 };
    try p.section(if (current == null) s.local("Add hook", "添加钩子") else s.local("Edit hook", "编辑钩子"));
    p.pad(12);
    const base = s.ext_hook_edit_key orelse id("ext.hook.new");
    const events: []const m.Str = if (cfg.event.len > 0 and eventIndex(cfg.event) == hook_events.len)
        try std.mem.concat(f.c.temp(), m.Str, &.{ &hook_events, &.{cfg.event} })
    else
        &hook_events;
    s.ext_hook_event = @min(s.ext_hook_event, events.len - 1);
    if (try l.choice(f, id("ext.hook.event"), try formField(p, s.local("Event", "触发事件")), events, s.ext_hook_event)) |ei| s.ext_hook_event = ei;
    cfg.event = events[s.ext_hook_event];
    const name = try formEdit(p, w.childId(base, 10), s.local("Hook name", "名称"), cfg.name, "lint-check");
    cfg.matcher = (try formEdit(p, w.childId(base, 11), s.local("Matcher", "匹配器"), cfg.matcher, "Bash|Write")).text();
    cfg.command = std.mem.trim(u8, (try formEdit(p, w.childId(base, 12), s.local("Command", "命令"), cfg.command, "npm run lint")).text(), " \t");
    const timeout = try formEdit(p, w.childId(base, 13), s.local("Timeout (sec)", "超时（秒）"), try f.fmt("{d}", .{cfg.timeout_sec}), "30");
    if (try rightAccentButton(f.c, id("ext.hook.save"), p.actionRow(28), s.local("Save hook", "保存钩子"), .save, cfg.command.len > 0)) {
        cfg.name = m.fallback(std.mem.trim(u8, name.text(), " \t"), cfg.event);
        if (cfg.id.len == 0) cfg.id = cfg.name;
        cfg.timeout_sec = std.fmt.parseInt(i64, std.mem.trim(u8, timeout.text(), " \t"), 10) catch cfg.timeout_sec;
        try f.emit(.{ .extension_save_hook = cfg });
        s.ext_hook_form_open = false;
    }
    try p.endSection();
}

pub fn marketSection(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    try p.section(s.local("Pi Market", "Pi 插件市场"));
    const query = try s.editor(id("market.query"), "", false);
    const sort_labels = [_]m.Str{ s.local("Popular", "热门"), s.local("Updated", "最新"), s.local("Relevance", "相关") };
    const search_label = s.local("Search", "搜索");
    const search_w = try l.buttonWidth(c, search_label, .search);
    const sort_w: f32 = 100;
    const stack = p.body.w - search_w - sort_w - 16 < 220;
    const first = p.spacedRow(30, 6);
    const input = if (stack) first else first.inset(.{ .right = search_w + sort_w + 16 });
    const result = try w.textInput(c, id("market.query"), input, query, .{ .font = .{ .px = 12.5 }, .placeholder = s.local("Search Pi plugins…", "搜索 Pi 插件…") });
    const bar = if (stack) p.row(30) else rect(input.right() + 8, first.y, search_w + sort_w + 8, 30);
    const search_clicked = try l.glassButtonState(c, id("market.search"), rect(bar.x, bar.y, search_w, 30), search_label, .search, !s.data.market_loading, s.data.market_loading);
    if ((result.submitted or search_clicked) and !s.data.market_loading) try f.emit(.{ .extension_search_market = query.text() });
    if (try l.choice(f, id("market.sort"), rect(bar.x + search_w + 8, bar.y, sort_w, 30), &sort_labels, s.market_sort)) |sort| s.market_sort = sort;
    const spec = std.mem.trim(u8, query.text(), " \t");
    if (spec.len > 0) {
        var package_actions = PillRow.begin(p, 28);
        const check = s.local("Check compatibility", "检测兼容性");
        const install = s.local("Install package", "安装扩展包");
        if (try l.glassButton(c, id("market.compat"), package_actions.take(try l.buttonWidth(c, check, .shield_check)), check, .shield_check, true)) try f.emit(.{ .extension_pi_check_compat = spec });
        if (try l.accentButton(c, id("market.install"), package_actions.take(try l.buttonWidth(c, install, .download)), install, .download, true)) try f.emit(.{ .extension_pi_install = spec });
        p.y += 6;
    }
    const categories = [_]m.Str{ s.local("All", "全部"), s.local("Tools & Search", "工具与检索"), s.local("Skills & Guides", "技能与规范"), s.local("Workflow & Agents", "工作流与安全"), s.local("UI & Themes", "界面与主题") };
    const category_keys = [_]m.Str{ "all", "tools", "skills", "workflow", "ui" };
    var flow = PillRow.begin(p, 26);
    var cat_tiles: [categories.len]w.Rect = undefined;
    var cat_ids: [categories.len]u64 = undefined;
    var cat_hits: [categories.len]w.Interaction = @splat(.{});
    for (categories, 0..) |cat, idx| {
        cat_tiles[idx] = flow.take(20 + try widthOf(c, cat, 11.5));
        cat_ids[idx] = w.childId(id("market.category"), idx);
    }
    const cat_choice = try ui.liquid.choose(c, id("market.category.strip"), &cat_tiles, @min(s.market_category, categories.len - 1), .{
        .bar = true,
        .ids = &cat_ids,
        .hits = &cat_hits,
    });
    if (!s.data.market_loading and cat_choice.activated and cat_choice.changed) {
        s.market_category = cat_choice.index;
        c.requestFrame();
    }
    const cat_sel = if (s.data.market_loading) @min(s.market_category, categories.len - 1) else cat_choice.index;
    const cat_rad: f32 = 13;
    var cat_lens = cat_choice.lens;
    cat_lens.track_bounds = null;
    const cat_raised = cat_lens.raised(c);
    const cat_rest_k = 1 - cat_raised;
    for (cat_tiles, cat_ids, cat_hits) |chip, cid, hit| {
        if (chip.intersect(p.view).isEmpty()) continue;
        const face = 1 - cat_lens.coverage(chip) * cat_rest_k;
        if (face <= 0.005) continue;
        const surf_first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        try pillSurfaceRadius(c, cid, chip, cat_rad, if (c.pressed == null) hit else .{}, false);
        if (face < 1) c.scene.applyPoseAndOpacity(surf_first, clip, 0, 0, 1, 1, 0, 0, face);
    }
    if (cat_rest_k > 0.01 and !cat_lens.bounds.intersect(p.view).isEmpty()) {
        try cat_lens.paintRest(c, cat_lens.bounds, cat_rad, 1);
        try c.border(cat_lens.bounds, cat_rad, @splat(0), ui.theme.withAlpha(c.palette.border_strong, (if (c.palette.dark) @as(f32, 0.65) else 0.55) * cat_rest_k), 1 / c.scale);
    }
    for (categories, cat_tiles, cat_hits, 0..) |cat, chip, hit, idx| {
        if (chip.intersect(p.view).isEmpty()) continue;
        const active = cat_sel == idx;
        if (hit.focused and c.focus_visible) try c.border(chip, cat_rad, @splat(0), c.palette.focus, 1 / c.scale);
        try c.labelWeight(chip, cat, 11.5, if (active) w.numericWeight(600) else w.numericWeight(520), if (active or hit.hovered) c.palette.text else c.palette.text_muted, true);
    }
    if (!cat_lens.bounds.intersect(p.view).isEmpty()) {
        try cat_lens.paintTravelOverlay(c, cat_lens.bounds, cat_rad, 1);
    }
    const label = s.local("Compatible only", "仅看兼容");
    const sw_pad = w.ControlMetrics.switch_w + 8;
    const filter = flow.take(sw_pad + try widthOf(c, label, 11.5));
    try c.label(filter.inset(.{ .right = sw_pad }), label, 11.5, c.palette.text_muted, false);
    if (try p.toggleAt(id("market.compat.only"), filter, s.market_compatible)) |next| s.market_compatible = next;
    p.y += 6;
    if (s.data.pi_compat) |rep| try compatPanel(p, s.data.pi_compat_target, rep);
    if (s.data.market_error.len > 0) try l.banner(p, s.data.market_error, .danger);
    var results: std.ArrayList(m.MarketItem) = .empty;
    for (s.data.market) |item| {
        if (s.market_category != 0 and s.market_category < category_keys.len and !m.equal(item.category, category_keys[s.market_category])) continue;
        if (s.market_compatible and item.compat != null and std.ascii.eqlIgnoreCase(item.compat.?.level, "incompatible")) continue;
        try results.append(c.temp(), item);
    }
    if (s.market_sort < 2) std.mem.sort(m.MarketItem, results.items, s.market_sort, struct {
        fn less(sort: usize, a: m.MarketItem, b: m.MarketItem) bool {
            return if (sort == 0) a.monthly_downloads > b.monthly_downloads else std.mem.order(u8, a.updated_at, b.updated_at) == .gt;
        }
    }.less);
    if (results.items.len == 0 and s.data.market_error.len == 0) try emptyRow(p, if (s.data.market_loading) s.local("Loading packages…", "正在加载插件…") else s.local("No matching packages", "没有匹配的包"));
    const compat_short = s.local("Compat", "兼容性");
    const compat_sw = try l.buttonWidth(c, compat_short, .shield_check);
    for (results.items, 0..) |item, i| {
        const pkg = m.fallback(item.source, item.name);
        const mk = w.childId(id("market.item"), i);
        const title = try f.fmt("{s}{s}", .{ item.name, if (item.version.len > 0) try f.fmt(" v{s}", .{item.version}) else "" });
        const update = item.update_available or (item.installed and item.installed_version.len > 0 and item.version.len > 0 and !m.equal(item.version, item.installed_version));
        const act_lbl = if (update) s.local("Update", "更新") else if (item.installed) s.local("Installed", "已安装") else s.local("Install", "安装");
        const act_icon: ?w.IconId = if (item.installed and !update) .check else .download;
        const act_w = try l.buttonWidth(c, act_lbl, act_icon);
        const row = try p.flatRow(title, item.description, compat_sw + 8 + act_w, 28, i + 1 < results.items.len);
        if (!row.intersect(p.view).isEmpty()) {
            if (try l.glassButton(c, w.childId(mk, 0), rect(row.x, row.y, compat_sw, 28), compat_short, .shield_check, true))
                try f.emit(.{ .extension_pi_check_compat = pkg });
            const act_r = rect(row.x + compat_sw + 8, row.y, act_w, 28);
            const actionable = !item.installed or update;
            const clicked = if (actionable)
                try l.accentButton(c, w.childId(mk, 1), act_r, act_lbl, act_icon, true)
            else
                try l.glassButton(c, w.childId(mk, 1), act_r, act_lbl, act_icon, false);
            if (clicked) {
                try f.emit(if (update) .{ .extension_pi_update = pkg } else .{ .extension_pi_install = pkg });
            }
        }
        if (item.compat) |rep| try compatPanel(p, item.name, rep);
    }
    try p.endSection();
}

const Badge = struct { label: m.Str, tone: w.Tone };

fn originBadge(s: *m.SettingsState, item: Item) Badge {
    if (std.mem.startsWith(u8, item.origin, "project-")) return .{ .label = s.local("Project shared", "项目共享"), .tone = .warning };
    if (item.shared()) return .{ .label = s.local("Shared", "共享"), .tone = .success };
    if (item.builtin() or item.read_only) return .{ .label = s.local("Built-in", "内置"), .tone = .neutral };
    return .{ .label = s.local("Managed", "托管"), .tone = .accent };
}

fn paintOriginBadge(c: *w.UiContext, r: w.Rect, badge: Badge) !void {
    const pal = c.palette;
    const bg = switch (badge.tone) {
        .success => pal.success_surface,
        .warning => pal.warning_surface,
        .accent => pal.accent_surface,
        .danger => pal.danger_surface,
        .info => pal.info_surface,
        else => l.glassTint(pal, 0.50, 0.38),
    };
    const fg = switch (badge.tone) {
        .success => pal.success,
        .warning => pal.warning,
        .accent => pal.accent,
        .danger => pal.danger,
        .info => pal.info,
        .run => pal.run_accent,
        .neutral => pal.text_muted,
    };
    try c.border(r, r.h / 2, bg, ui.theme.withAlpha(fg, 0.22), 1 / c.scale);
    try c.labelWeight(r, badge.label, 10.5, w.numericWeight(560), fg, true);
}

// Two lines at most. A row's height only depends on whether its description
// fits on one line. Keep that width across resizes, and wrap only visible rows.
// Store byte offsets, never slices into a replaceable daemon snapshot.
pub const DescriptionPreview = struct {
    signature: u64 = 0,
    single_width: f32 = -1,
    wrap_width: f32 = 0,
    first_end: usize = 0,
    second_start: usize = 0,
    second_end: usize = 0,
    more: bool = false,

    const px = 11.5;
    const line_h = px * 1.4;

    fn lineCount(self: *DescriptionPreview, c: *w.UiContext, desc: m.Str, width: f32) !usize {
        if (desc.len == 0) return 0;
        const fonts: u32 = @bitCast(c.text.fontKeys());
        const signature = m.keyed((@as(u64, fonts) << 32) | @as(u32, @bitCast(c.scale)), desc);
        if (self.single_width < 0 or self.signature != signature) {
            const metrics = try c.text.measure(desc, .{ .px = px * c.scale }, 0);
            self.* = .{ .signature = signature, .single_width = if (metrics.line_count == 1) metrics.width else std.math.inf(f32) };
        }
        return if (self.single_width <= width * c.scale) 1 else 2;
    }

    fn draw(self: *DescriptionPreview, c: *w.UiContext, r: w.Rect, desc: m.Str, count: usize) !void {
        if (count == 0) return;
        const ink = c.palette.text_muted;
        if (count == 1) return c.label(r, desc, px, ink, false);
        const width = r.w * c.scale;
        if (self.wrap_width != width) {
            var ref = try c.text.layoutLinesReadOnly(c.temp(), desc, .{ .px = px * c.scale }, width, .word, false);
            defer ref.deinit();
            const lines = ref.get().lines.items;
            if (lines.len < 2) return c.label(r, desc, px, ink, false);
            self.first_end = lines[0].to;
            self.second_start = lines[1].from;
            self.second_end = lines[1].to;
            self.more = lines.len > 2;
            self.wrap_width = width;
        }
        try c.label(r, desc[0..self.first_end], px, ink, false);
        const second = desc[self.second_start..self.second_end];
        // Leave fitting the final grapheme and ellipsis to the text engine.
        const tail = if (self.more) try std.fmt.allocPrint(c.temp(), "{s}…", .{std.mem.trimEnd(u8, second, " \r\n\t,.;:")}) else second;
        try c.label(rect(r.x, r.bottom(), r.w, r.h), tail, px, ink, false);
    }
};

fn previewRows(s: *m.SettingsState, count: usize) ![]DescriptionPreview {
    const list = &s.ext_previews[s.extension_tab];
    const previous = list.items.len;
    try list.resize(s.allocator, count);
    if (count > previous) @memset(list.items[previous..], .{});
    return list.items;
}

fn itemRow(p: *Pane, preview: *DescriptionPreview, name: m.Str, desc: m.Str, badge: Badge, active: bool, controls_w: f32) !w.Rect {
    const c = p.f.c;
    const stacked = controls_w + 130 > p.body.w;
    const tw = @max(1, if (stacked) p.body.w else p.body.w - controls_w - 14);
    const line_h: f32 = DescriptionPreview.line_h;
    const line_count = try preview.lineCount(c, desc, tw);
    const th = 19 + (if (line_count == 0) @as(f32, 0) else 3 + l.num(line_count) * line_h);
    const content_h = if (stacked) th + 6 + 26 else @max(th, 26);
    const pad_y: f32 = 11;
    const row = p.spacedRow(content_h + 2 * pad_y, 0);
    if (!row.intersect(p.view).isEmpty()) {
        const y = row.y + pad_y + (if (stacked) 0 else (content_h - th) / 2);
        const bw = @min(tw * 0.48, 13 + try widthOfWeight(c, badge.label, 10.5, w.numericWeight(560)));
        const nw = @max(0, @min(tw - bw - 7, try widthOfWeight(c, name, 13, w.numericWeight(580))));
        try c.labelWeight(rect(row.x, y, nw, 19), name, 13, w.numericWeight(580), if (active) c.palette.text else c.palette.text_muted, false);
        try paintOriginBadge(c, rect(row.x + nw + 7, y + 0.5, bw, 18), badge);
        try preview.draw(c, rect(row.x, y + 22, tw, line_h), desc, line_count);
    }
    const cw = @min(p.body.w, controls_w);
    return rect(row.right() - cw, row.y + pad_y + (if (stacked) th + 6 else (content_h - 26) / 2), cw, 26);
}

const Scope = struct {
    label: m.Str,
    all: bool,
    count: usize,

    fn describe(f: *m.Frame, item: Item) !Scope {
        var names: [agents.len]m.Str = undefined;
        var count: usize = 0;
        for (agents) |agent| {
            if (!item.selected(agent.rid)) continue;
            names[count] = agent.label;
            count += 1;
        }
        const all = count == agents.len;
        const label = if (all)
            f.s.local("All agents", "全部 Agent")
        else if (count == 0)
            f.s.local("No agents", "无适用 Agent")
        else if (count == 1)
            try f.fmt("{s}{s}", .{ f.s.local("Only ", "仅 "), names[0] })
        else if (count == 2)
            try std.mem.join(f.c.temp(), " · ", names[0..2])
        else
            try f.fmt("{d}/{d} {s}", .{ count, agents.len, f.s.local("agents", "Agent") });
        return .{ .label = label, .all = all, .count = count };
    }
};

fn ScopePanel(comptime kind: Kind) type {
    return struct {
        pane: *Pane,
        key: u64,
        item: Item,
        count: usize,
        open: *bool,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const p = self.pane;
            const s = p.f.s;
            const item = self.item;
            var inner = r.inset(.all(10));
            try c.labelWeight(rect(inner.x + 6, inner.y, inner.w - 12, 18), s.local("Agent scope", "适用 Agent"), 11, w.numericWeight(580), c.palette.text_subtle, false);
            inner = inner.inset(.{ .top = 22 });
            var query: Query = .{};
            if (agents.len > 6) {
                const search = w.childId(self.key, id("scope.search"));
                const ed = try s.editor(search, "", false);
                _ = try w.textInput(c, search, rect(inner.x, inner.y, inner.w, 28), ed, .{ .placeholder = s.local("Search agents…", "搜索 Agent…") });
                query = try Query.init(c.temp(), ed.text());
                inner = inner.inset(.{ .top = 32 });
            }
            const all = rect(inner.x, inner.y, inner.w, 30);
            const all_id = w.childId(self.key, id("scope.all"));
            const target = try c.control(all_id, all, true);
            _ = try l.hoverGlassTween(c, w.childId(all_id, 777), all, 7, target.hovered and c.pressed == null);
            try c.icon(.globe, l.centered(rect(all.x, all.y, 28, 30), 13, 13), c.palette.icon_muted);
            try c.labelWeight(all.inset(.{ .left = 30 }), s.local("Apply to all agents", "应用到所有 Agent"), 12.5, w.numericWeight(540), c.palette.text, false);
            if (target.clicked) {
                try saveItem(p, kind, item, .{ .runtimes = &.{} });
                s.ext_scope_menu = null;
                self.open.* = false;
                c.requestFrame();
            }
            var y = all.bottom() + 5;
            try c.divider(rect(inner.x, y - 3, inner.w, 1));
            for (agents) |agent| {
                if (!query.matches(agent.label)) continue;
                const on = item.selected(agent.rid);
                const eligible = item.eligible(agent.rid);
                const tile = rect(inner.x, y, inner.w, 28);
                y += 30;
                const hit = try c.control(m.keyed(self.key, agent.rid), tile, eligible and !(on and self.count == 1));
                try ui.liquid.latch(c, m.keyed(self.key, agent.rid), tile, 7, on, hit);
                try c.runtimeBrand(agent.rid, rect(tile.x + 7, tile.y + 7, 14, 14), c.palette.text_muted);
                try c.label(tile.inset(.{ .left = 30, .right = 28 }), agent.label, 12.5, if (eligible) c.palette.text else c.palette.text_subtle, false);
                if (on) try c.icon(.check, rect(tile.right() - 22, tile.y + 7, 14, 14), c.palette.accent);
                if (hit.clicked) {
                    var next: std.ArrayList(m.Str) = .empty;
                    var possible: usize = 0;
                    for (agents) |other| {
                        if (!item.eligible(other.rid)) continue;
                        possible += 1;
                        if (item.selected(other.rid) != m.equal(agent.rid, other.rid)) try next.append(c.temp(), other.rid);
                    }
                    try saveItem(p, kind, item, .{ .runtimes = if (next.items.len == possible) &.{} else next.items });
                    c.requestFrame();
                }
            }
        }
    };
}

fn actionIcon(c: *w.UiContext, key: u64, row: *w.Rect, icon: w.IconId, label: m.Str) !bool {
    const r = rect(row.x, row.y, 26, 26);
    row.x += 30;
    const ink = if (c.hovered == key or c.pressed == key) c.palette.text else c.palette.icon_muted;
    return (try w.iconButton(c, key, r, icon, .{ .tooltip = label, .icon_size = 14, .icon_color = ink })).clicked;
}

fn itemControls(p: *Pane, comptime kind: Kind, raw: itemType(kind), item: Item, preview: *DescriptionPreview) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const key = m.keyed(id(@tagName(kind) ++ ".item"), raw.key);
    const scope = if (item.enabled) try Scope.describe(f, item) else Scope{ .label = "", .all = false, .count = 0 };
    const managed = !item.read_only and !item.builtin() and !item.shared();
    const icon_count: usize = switch (kind) {
        .skill => 1 + @as(usize, @intFromBool(managed)),
        .plugin => 1 + @as(usize, @intFromBool(managed)),
        .mcp, .hook => if (managed) 3 else 1,
    };
    const fixed_w = 6 + 30 * l.num(icon_count) + w.ControlMetrics.switch_w;
    const show_scope = item.enabled;
    const scope_w: f32 = if (show_scope) @min(@max(0, p.body.w - fixed_w), 22 + 12 + (if (scope.all) @as(f32, 16) else 0) + try widthOfWeight(c, scope.label, 11.5, w.numericWeight(520))) else 0;
    const name = if (kind == .plugin and raw.version.len > 0) try f.fmt("{s} v{s}", .{ item.name, raw.version }) else item.name;
    var row = try itemRow(p, preview, name, item.desc, originBadge(s, item), item.enabled, fixed_w + scope_w);
    if (!row.intersect(p.view).isEmpty()) {
        if (show_scope) {
            const trigger = rect(row.x, row.y, scope_w, 26);
            const scope_id = w.childId(key, 8);
            const hit = try c.control(scope_id, trigger, true);
            if (hit.clicked) {
                s.ext_scope_menu = if (s.ext_scope_menu == key) null else key;
                c.requestFrame();
            }
            const scope_open = s.ext_scope_menu == key;
            const scope_highlighted = scope_open or !scope.all;
            try pillSurfaceRadius(c, scope_id, trigger, trigger.h / 2, hit, scope_highlighted);
            const scope_ink = ui.glass.buttonInk(c.palette, .subtle, false);
            if (scope.all) try c.icon(.globe, rect(trigger.x + 8.5, trigger.y + 7, 12, 12), scope_ink);
            try c.labelWeight(trigger.inset(.{ .left = if (scope.all) 25.5 else 8.5, .right = 19 }), scope.label, 11.5, w.numericWeight(520), scope_ink, false);
            const chev_rot = try c.tweenInteractive(w.childId(key, 9), if (scope_open) 1.0 else 0.0, if (scope_open) 0.18 else 0.14, if (scope_open) .disclosureOpen else .softEase);
            try l.rotatedIcon(c, .chevron_down, rect(trigger.right() - 16, trigger.y + 8, 10, 10), scope_ink, chev_rot * std.math.pi);
            const menu_id = w.childId(key, id("scope.panel"));
            var open = s.ext_scope_menu == key;
            if (open or w.popoverMounted(c, menu_id)) {
                var ctx = ScopePanel(kind){ .pane = p, .key = key, .item = item, .count = scope.count, .open = &open };
                const previous = c.user_data;
                c.user_data = &ctx;
                defer c.user_data = previous;
                _ = try w.popover(c, menu_id, trigger, .{ .w = 264, .h = 77 + l.num(agents.len) * 30 + @as(f32, if (agents.len > 6) 32 else 0), .radius = 14, .shadow_y = 14, .shadow_blur = 34, .align_end = true }, &open, ScopePanel(kind).paint);
                if (!open and s.ext_scope_menu == key) s.ext_scope_menu = null;
            }
            row.x += scope_w + 6;
        } else {
            row.x += 6;
        }
        switch (kind) {
            .skill => {
                if (try actionIcon(c, w.childId(key, 1), &row, .file_text, s.local("Inspect SKILL.md", "查看 SKILL.md"))) {
                    s.ext_edit_skill_key = if (s.ext_edit_skill_key == key) null else key;
                    if (s.ext_edit_skill_key != null) try f.emit(.{ .extension_read_skill = item.key });
                    c.requestFrame();
                }
            },
            .mcp => {
                if (try actionIcon(c, m.keyed(id("mcp.probe"), item.key), &row, .activity, s.local("Probe", "检测"))) try f.emit(.{ .extension_probe = item.key });
                if (managed and try actionIcon(c, w.childId(key, 1), &row, .pencil, s.local("Edit MCP server", "编辑 MCP 服务器"))) {
                    s.ext_mcp_form_open = true;
                    s.ext_mcp_import_open = false;
                    s.ext_mcp_edit_key = key;
                    s.ext_mcp_transport = if (m.equal(raw.config.transport, "http") or m.equal(raw.config.transport, "sse")) 1 else 0;
                    c.requestFrame();
                }
            },
            .plugin => {
                if (try actionIcon(c, w.childId(key, 1), &row, .refresh, s.local("Reload", "重载"))) try f.emit(.{ .extension_plugin_reload = item.config_id });
            },
            .hook => {
                if (try actionIcon(c, m.keyed(id("hook.test"), item.key), &row, .play, s.local("Test hook", "测试钩子"))) try f.emit(.{ .extension_test_hook = item.key });
                if (managed and try actionIcon(c, w.childId(key, 1), &row, .pencil, s.local("Edit hook", "编辑钩子"))) {
                    s.ext_hook_form_open = true;
                    s.ext_hook_edit_key = key;
                    s.ext_hook_event = eventIndex(raw.config.event);
                    c.requestFrame();
                }
            },
        }
        if (managed and try actionIcon(c, w.childId(key, if (kind == .plugin) 3 else 2), &row, .trash, s.local("Delete", "删除"))) {
            try f.emit(switch (kind) {
                .skill => .{ .extension_delete_skill = item.key },
                .mcp => .{ .extension_delete_mcp = item.config_id },
                .plugin => .{ .extension_delete_plugin = item.config_id },
                .hook => .{ .extension_delete_hook = item.config_id },
            });
        }
        if (try greenToggle(p, w.childId(key, 0), rect(row.x, row.y, w.ControlMetrics.switch_w, row.h), item.enabled)) |on|
            try saveItem(p, kind, item, .{ .enabled = on });
    }
    switch (kind) {
        .skill => {},
        .mcp => if (m.equal(s.data.mcp_probe_key, item.key)) try l.banner(p, s.data.mcp_probe_status, if (s.data.mcp_probe_ok orelse true) .success else .danger),
        .plugin => {
            if (raw.pi_compat) |report| try compatPanel(p, item.config_id, report);
        },
        .hook => if (m.equal(s.data.hook_test_key, item.key)) try l.banner(p, s.data.hook_test_status, if (s.data.hook_test_ok orelse true) .success else .danger),
    }
}

fn overrideCount(ov: pcol.ProjectExtensionOverride) usize {
    var count: usize = 0;
    inline for (.{ "skills", "mcps", "plugins", "hooks" }) |field| if (@field(ov, field)) |items| {
        count += items.map.count();
    };
    return count;
}
pub fn projectOverrides(p: *Pane, project: pcol.Project) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    if (project.Path.len == 0) return;
    const path = if (@import("builtin").os.tag == .windows and std.fs.path.isAbsoluteWindows(project.Path)) blk: {
        const clean = try std.fs.path.resolveWindows(c.temp(), &.{project.Path});
        if (clean.len > 1 and clean[1] == ':') clean[0] = std.ascii.toUpper(clean[0]);
        break :blk clean;
    } else project.Path;
    const key = m.keyed(id("project.extensions"), project.ID);
    var config = s.data.extensions.settings;
    const original = config.project_overrides orelse pcol.Map(pcol.ProjectExtensionOverride){};
    var ov = original.map.get(path) orelse pcol.ProjectExtensionOverride{};
    const count = overrideCount(ov);
    const expanded = s.project_extensions_open == key;
    try p.cardDivider();
    const rst_lbl = s.local("Reset overrides", "重置覆盖");
    const cfg_lbl = if (expanded) s.local("Hide", "收起") else s.local("Configure", "配置");
    const rst_w: f32 = if (count > 0) try l.buttonWidth(c, rst_lbl, .rotate_ccw) else 0;
    const cfg_w: f32 = try l.buttonWidth(c, cfg_lbl, .sliders_horizontal);
    const total_w: f32 = if (count > 0) rst_w + 8 + cfg_w else cfg_w;
    const summary = if (count == 0) s.local("Skills, MCP, plugins and hooks follow global settings.", "技能、MCP、插件和钩子沿用全局设置。") else try f.fmt("{d} {s}", .{ count, s.local("project-specific overrides", "项使用项目设置") });
    const row = try p.flatRow(s.local("Project extensions", "项目扩展"), summary, @min(p.body.w, total_w), 28, expanded);
    var changed = false;
    if (!row.intersect(p.view).isEmpty()) {
        const cw = @min(row.w, cfg_w);
        if (count > 0) {
            const rw = @min(@max(0, row.w - cw - 8), rst_w);
            if (rw >= 40 and try l.glassButton(c, w.childId(key, 0), rect(row.right() - cw - 8 - rw, row.y, rw, 28), rst_lbl, .rotate_ccw, true)) {
                ov = .{};
                changed = true;
            }
        }
        if (try l.glassButton(c, w.childId(key, 1), rect(row.right() - cw, row.y, cw, 28), cfg_lbl, .sliders_horizontal, true)) {
            s.project_extensions_open = if (expanded) null else key;
            if (!expanded) try f.emit(.extension_reload);
            c.requestFrame();
        }
    }
    if (expanded) {
        const names = [_]m.Str{ s.local("Skills", "技能"), "MCP", s.local("Plugins", "插件"), s.local("Hooks", "钩子") };
        if (try p.pageTabs(w.childId(key, 2), p.row(31), &names, s.project_extension_tab)) |i| s.project_extension_tab = i;
        inline for (kinds, .{ "skills", "mcps", "plugins", "hooks" }, 0..) |kind, field, i| if (i == s.project_extension_tab) {
            const source = entries(kind, &s.data.extensions);
            if (source.len == 0) try p.note(s.local("No items in this category yet.", "此分类暂无条目。"));
            var map = @field(ov, field) orelse pcol.Map(bool){};
            for (source) |raw| {
                const item = itemInfo(kind, raw);
                const mode: usize = if (map.map.get(item.key)) |enabled| if (enabled) 1 else 2 else 0;
                const r = try p.flatRow(item.name, item.origin, @min(208, p.body.w), 28, true);
                if (try p.segmentAt(m.keyed(w.childId(key, 10 + i), item.key), r, &.{ s.local("Inherit", "继承"), s.local("Enable", "启用"), s.local("Disable", "禁用") }, mode)) |next| {
                    map.map = try map.map.clone(c.temp());
                    if (next == 0) {
                        _ = map.map.swapRemove(item.key);
                    } else try map.map.put(c.temp(), item.key, next == 1);
                    @field(ov, field) = if (map.map.count() > 0) map else null;
                    changed = true;
                }
            }
        };
    }
    if (changed) {
        var next = pcol.Map(pcol.ProjectExtensionOverride){ .map = try original.map.clone(c.temp()) };
        if (overrideCount(ov) == 0) {
            _ = next.map.swapRemove(path);
        } else try next.map.put(c.temp(), path, ov);
        config.project_overrides = next;
        try f.emit(.{ .project_extensions_save = .{
            .project_id = project.ID,
            .overrides = next.map.get(path),
            .legacy = config,
        } });
    }
}
fn listTitle(s: *m.SettingsState, kind: Kind) m.Str {
    return switch (kind) {
        .skill => s.local("Skill list", "技能列表"),
        .mcp => s.local("MCP list", "MCP 列表"),
        .plugin => s.local("Plugin list", "插件列表"),
        .hook => s.local("Hook list", "钩子列表"),
    };
}

fn library(p: *Pane, comptime kind: Kind) !void {
    const f = p.f;
    const s = f.s;
    switch (kind) {
        .skill => {
            try createSkill(p);
            if (s.ext_edit_skill_key) |key| for (entries(.skill, &s.data.extensions)) |raw| {
                const item = itemInfo(.skill, raw);
                if (m.keyed(id("skill.item"), raw.key) != key) continue;
                const c = f.c;
                const ready = m.equal(s.data.skill_editor_key, item.key);
                const writable = !raw.read_only and !item.builtin();
                try p.section(item.name);
                try p.note(raw.path);
                const ed = try s.editor(w.childId(key, 3), if (ready) s.data.skill_editor_content else "", true);
                _ = try w.textArea(c, w.childId(key, 3), p.row(130), ed, .{ .placeholder = "SKILL.md…", .font = .{ .px = 12.5, .mono = true }, .read_only = !ready or !writable });
                const row = p.row(28);
                if (try l.glassButton(c, w.childId(key, 5), rect(row.x, row.y, 76, 28), s.local("Close", "关闭"), .x, true)) s.ext_edit_skill_key = null;
                if (writable and try rightAccentButton(c, w.childId(key, 4), row, s.local("Save skill", "保存技能"), .save, ready)) {
                    try f.emit(.{ .extension_save_skill = .{ .key = item.key, .name = item.name, .description = item.desc, .content = ed.text() } });
                    s.ext_edit_skill_key = null;
                }
                try p.endSection();
                break;
            };
        },
        .mcp => try mcpForm(p),
        .plugin => {
            if (s.ext_market_open) try marketSection(p);
        },
        .hook => {
            try hookForm(p);
            if (s.data.extensions.summaries) |summaries| {
                for (agents, 0..) |agent, i| {
                    if (s.ext_agent_filter != 0 and s.ext_agent_filter != i + 1) continue;
                    const summary = summaries.map.get(agent.rid) orelse continue;
                    if (summary.isolated_sources) |paths| if (paths.len > 0) {
                        try p.section(try f.fmt("{s} · {s}", .{ agent.label, s.local("Hook sources", "钩子来源") }));
                        for (paths) |path| try p.note(path);
                        try p.endSection();
                    };
                    if (summary.active_hooks) |hooks| if (hooks.len > 0) {
                        try p.section(try f.fmt("{s} · {s}", .{ agent.label, s.local("Active hooks", "活动钩子") }));
                        for (hooks) |hook| {
                            const target = try p.flatRow(m.fallback(hook.name, hook.key), m.fallback(hook.source_path, hook.source), @min(158, p.body.w / 2), 22, true);
                            try f.c.labelStyled(target, hook.event, .{ .px = 11.5, .mono = true, .align_x = .right, .color = f.c.palette.text_subtle });
                        }
                        try p.endSection();
                    };
                }
            }
        },
    }
    const query = try Query.init(f.c.temp(), try searchFilters(p, kind));
    var filtered: std.ArrayList(usize) = .empty;
    const items = entries(kind, &s.data.extensions);
    for (items, 0..) |raw, i| {
        const item = itemInfo(kind, raw);
        if (!item.matchesLens(s.ext_agent_filter)) continue;
        switch (s.ext_origin_filter) {
            1 => if (!item.enabled) continue,
            2 => if (!item.shared()) continue,
            3 => if (item.shared() or item.read_only or item.builtin()) continue,
            else => {},
        }
        if (!query.matches(item.name) and !query.matches(item.desc) and
            !query.matchesLiteral(item.key) and !query.matchesLiteral(item.hook_event orelse "")) continue;
        try filtered.append(f.c.temp(), i);
    }
    try p.section(try f.fmt("{s} ({d})", .{ listTitle(s, kind), filtered.items.len }));
    const previews = try previewRows(s, items.len);
    for (filtered.items, 0..) |idx, i| {
        if (i > 0) try divider(p);
        const raw = items[idx];
        try itemControls(p, kind, raw, itemInfo(kind, raw), &previews[idx]);
    }
    if (filtered.items.len == 0) try emptyRow(p, s.local("No matching items", "没有匹配的条目"));
    try p.endSection();
}

fn emptyRow(p: *Pane, label: m.Str) !void {
    const r = p.spacedRow(42, 0);
    try p.f.c.label(r, label, 12.5, p.f.c.palette.text_subtle, true);
}

fn hostImport(p: *Pane, total: usize) !void {
    const f = p.f;
    const s = f.s;
    try p.beginSection();
    try policyRow(p, "host_live", s.local("Follow host config live", "宿主机实时同步"), s.local(
        "Load host CLI hooks, MCP servers and enabled Claude plugins at launch. Import a copy to manage it independently.",
        "启动时同步加载宿主机 CLI 的钩子、MCP 服务器和已启用的 Claude 插件。也可导入副本进行独立管理。",
    ));
    try p.endSection();
    const input = p.row(32);
    const host_search_key = id("host.search");
    const filter = try s.editor(host_search_key, "", false);
    if (!input.intersect(p.view).isEmpty()) {
        const focused = f.c.layout.focused == host_search_key;
        const rad = w.ControlMetrics.radius(input.h);
        try f.c.border(input, rad, l.glassTint(f.c.palette, 0.52, 0.40), if (focused) f.c.palette.focus else f.c.palette.border_subtle, if (focused) ui.theme.focusRingWidth() else 1 / f.c.scale);
        try f.c.icon(.search, rect(input.x + 11, input.y + 9, 14, 14), f.c.palette.icon_muted);
        _ = try w.textInput(f.c, host_search_key, input.inset(.{ .left = 23, .right = if (filter.text().len > 0) 30 else 5 }), filter, .{ .placeholder = s.local("Search host extensions…", "搜索本机扩展…"), .font = .{ .px = 12.5 }, .borderless = true });
        if (filter.text().len > 0 and (try w.iconButton(f.c, w.childId(host_search_key, 0), rect(input.right() - 26, input.y + 6, 20, 20), .x, .{ .tooltip = s.local("Clear search", "清除搜索") })).clicked) {
            try filter.setText("");
            _ = f.c.layout.setFocus(host_search_key);
            f.c.requestFrame();
        }
    }
    const q = try Query.init(f.c.temp(), filter.text());
    if (total == 0) {
        try p.beginSection();
        try emptyRow(p, s.local("No host candidates found", "未找到可导入的本机扩展"));
        try p.endSection();
        return;
    }
    var capacity: usize = 0;
    inline for (kinds) |kind| capacity += hostEntries(kind, &s.data.extensions).len;
    var remaining = try previewRows(s, capacity);
    const add_label = s.local("Import", "导入");
    const done_label = s.local("Imported", "已导入");
    const add_w = try l.buttonWidth(f.c, add_label, .download);
    const done_w = try l.buttonWidth(f.c, done_label, .check);
    const filtering = s.ext_agent_filter != 0 or q.literal.len != 0;
    var filtered: std.ArrayList(usize) = .empty;
    inline for (kinds) |kind| {
        const candidates = hostEntries(kind, &s.data.extensions);
        const previews = remaining[0..candidates.len];
        remaining = remaining[candidates.len..];
        filtered.clearRetainingCapacity();
        if (filtering) {
            for (candidates, 0..) |cand, i| {
                const cfg = if (kind == .mcp or kind == .hook) cand.config else cand;
                if (matchesHost(cfg.origin, s.ext_agent_filter) and q.matches(m.fallback(cfg.name, cand.key))) try filtered.append(f.c.temp(), i);
            }
        }
        const count = if (filtering) filtered.items.len else candidates.len;
        if (count != 0) {
            const title = switch (kind) {
                .skill => s.local("Host CLI skills", "本机 CLI 技能"),
                .mcp => s.local("Host MCP servers", "本机 MCP 服务器"),
                .plugin => s.local("Host plugins", "本机插件"),
                .hook => s.local("Host hooks", "本机钩子"),
            };
            try p.section(try f.fmt("{s} ({d})", .{ title, count }));
            for (0..count) |shown| {
                const i = if (filtering) filtered.items[shown] else shown;
                const cand = candidates[i];
                const cfg = if (kind == .mcp or kind == .hook) cand.config else cand;
                if (shown > 0) try divider(p);
                const fallback = switch (kind) {
                    .skill, .plugin => cfg.path,
                    .mcp => m.fallback(cfg.url, cfg.command),
                    .hook => cfg.command,
                };
                const label = if (cand.imported) done_label else add_label;
                const icon: w.IconId = if (cand.imported) .check else .download;
                const row = try itemRow(p, &previews[i], m.fallback(cfg.name, cand.key), m.fallback(cfg.description, fallback), .{ .label = m.fallback(hostOrigin(cfg.origin), s.local("Host", "本机")), .tone = .neutral }, true, if (cand.imported) done_w else add_w);
                if (row.intersect(p.view).isEmpty()) continue;
                if (try l.glassButton(f.c, w.childId(id("host." ++ @tagName(kind)), i), row, label, icon, !cand.imported)) {
                    // MCP and hook imports are config copies. Their host-import
                    // intent refreshes discovery after the managed config is saved.
                    if (kind == .mcp or kind == .hook) {
                        var copy = cfg;
                        copy.enabled = true;
                        try f.emit(if (kind == .mcp) .{ .extension_save_mcp = copy } else .{ .extension_save_hook = copy });
                    }
                    try f.emit(.{ .extension_import_host = .{ .kind = kind, .key = cand.key } });
                }
            }
            try p.endSection();
        }
    }
}

pub fn paint(p: *Pane) !void {
    const s = p.f.s;
    const data = &s.data.extensions;
    if (s.extension_tab >= actions.len) s.extension_tab = 0;
    if (s.ext_agent_filter > agents.len) s.ext_agent_filter = 0;
    const lens = s.ext_agent_filter;
    var counts = Counts.collect(data, lens);
    try cleanStartupCard(p, counts);
    if (s.ext_agent_filter != lens) counts = Counts.collect(data, s.ext_agent_filter);
    try tabBar(p, counts.tabs);
    switch (s.extension_tab) {
        0 => try library(p, .skill),
        1 => try library(p, .mcp),
        2 => try library(p, .plugin),
        3 => try library(p, .hook),
        else => try hostImport(p, counts.tabs[4]),
    }
}

test "extension previews wrap only visible descriptions and follow refresh, resize and scrolling" {
    const t = std.testing;
    const Fixture = struct {
        state: m.SettingsState,
        scroll: m.Scroll = .{},

        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = m.Frame{ .s = &self.state, .c = c };
            var pane = try Pane.begin(&frame, view, view.w, id("ext.preview.test"), &self.scroll);
            defer pane.restore();
            try paint(&pane);
            try pane.finish();
        }

        fn button(a: *ui.tester.Tester, index: usize) ?w.Rect {
            for (a.ctx.layout.regions.items) |region| {
                if (region.id == w.childId(id("host.skill"), index)) return region.rect.intersect(region.clip);
            }
            return null;
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 940, 760, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var view = Fixture{ .state = m.SettingsState.init(t.allocator) };
    defer view.state.deinit();
    const part = "An extension with a long description. 包含中英文和表情符号 🌍 ";
    const long = part ++ part ++ part ++ part ++ part ++ part ++ part;
    var host: [380]pcol.HostSkillCandidate = @splat(.{ .key = "demo", .origin = "host-codex", .description = long });
    view.state.data.extensions.host_skills = &host;
    view.state.extension_tab = 4;
    tester.setView(Fixture.draw, &view);
    try tester.frame();
    const previews = view.state.ext_previews[4].items;
    const last = host.len - 1;
    const width = previews[0].wrap_width;
    try t.expect(width > 0 and previews[0].more);
    try t.expectEqual(0, previews[last].wrap_width);
    try t.expect(Fixture.button(tester, last) == null);
    const first = Fixture.button(tester, 0) orelse return error.MissingFirstImport;
    const full_height = view.scroll.height;
    const layouts = tester.ctx.text.layout_hits + tester.ctx.text.layout_misses;
    try tester.trackpad(first.x + 4, first.y + 4, 180);
    try tester.advance(16);
    try t.expect(view.scroll.offset > 0);
    try t.expectApproxEqAbs(full_height, view.scroll.height, 0.1);
    try t.expect(tester.ctx.text.layout_hits + tester.ctx.text.layout_misses - layouts < 40);
    try tester.trackpad(400, 500, full_height);
    try tester.advance(16);
    const end = Fixture.button(tester, last) orelse return error.MissingLastImport;
    try t.expectEqual(w.childId(id("host.skill"), last), tester.hitIdAt(end.x + 4, end.y + 4).?);
    try t.expect(previews[last].wrap_width == width);
    tester.width = 740;
    try tester.advance(16);
    try t.expect(previews[last].wrap_width < width);
    const resized_height = view.scroll.height;
    host[last].description = "New short description";
    try tester.advance(16);
    try t.expectEqual(0, previews[last].wrap_width);
    try t.expectApproxEqAbs(@as(f32, DescriptionPreview.line_h), resized_height - view.scroll.height, 0.1);
    try tester.advance(16);
    try t.expect(Fixture.button(tester, last) != null);
}

test "extension lens, item scope, search and host import use the visible tab" {
    const t = std.testing;
    const Tester = ui.tester.Tester;
    const View = struct {
        state: m.SettingsState,
        scroll: m.Scroll = .{},
        last: ?m.SettingsAction = null,

        fn draw(c: *w.UiContext, r: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = m.Frame{ .s = &self.state, .c = c };
            var p = try Pane.begin(&frame, r, r.w, id("extensions.test"), &self.scroll);
            defer p.restore();
            try paint(&p);
            try p.finish();
            self.last = frame.actions.getLastOrNull();
        }

        fn bounds(a: *Tester, key: u64) ?w.Rect {
            for (a.ctx.layout.regions.items) |region| {
                if (region.id == key) return region.rect.intersect(region.clip);
            }
            return null;
        }

        fn click(a: *Tester, key: u64) !void {
            const r = bounds(a, key) orelse return error.ControlNotVisible;
            const x = r.x + r.w / 2;
            const y = r.y + r.h / 2;
            try t.expectEqual(key, a.hitIdAt(x, y));
            try a.click(x, y);
            try a.advance(16);
        }
    };
    const a = try Tester.init(t.allocator, 940, 760, false);
    defer a.deinit();
    var view = View{ .state = m.SettingsState.init(t.allocator) };
    defer view.state.deinit();
    view.state.data.extensions = .{
        .settings = .{ .managed_skills = &.{.{ .id = "review", .enabled = true }} },
        .skills = &.{
            .{ .key = "managed:review", .name = "Review", .origin = "kephal", .enabled = true },
            .{ .key = "shared:deploy", .name = "Deploy", .origin = "shared-agents" },
        },
        .mcps = &.{.{ .key = "managed-mcp:docs", .config = .{ .id = "docs", .name = "Documentation", .command = "docs", .args = &.{"two words"}, .cwd = "/project" } }},
        .hooks = &.{.{ .key = "managed-hook:format", .config = .{ .id = "format", .name = "Formatter", .event = "PostToolUse", .command = "fmt", .timeout_sec = 17 } }},
        .host_skills = &.{.{ .key = "host-notes", .origin = "host-claude" }},
    };
    a.setView(View.draw, &view);
    try a.frame();
    const skill = m.keyed(id("skill.item"), "managed:review");
    const shared = m.keyed(id("skill.item"), "shared:deploy");
    const host = w.childId(id("host.skill"), 0);
    try t.expect(View.bounds(a, host) == null);
    // Shared skills hide destructive delete while managed skills expose it.
    try t.expect(View.bounds(a, w.childId(skill, 2)) != null);
    try t.expect(View.bounds(a, w.childId(shared, 2)) == null);
    // Origin filter matches the sub-tab segmented control height.
    try t.expectEqual(View.bounds(a, w.childId(id("ext.tabs"), 0)).?.h, View.bounds(a, w.childId(id("ext.origin"), 0)).?.h);
    try View.click(a, m.keyed(id("ext.lens"), "codex"));
    try t.expectEqual([5]usize{ 1, 0, 0, 0, 0 }, Counts.collect(&view.state.data.extensions, view.state.ext_agent_filter).tabs);
    try t.expect(View.bounds(a, w.childId(shared, 8)) == null);
    try View.click(a, w.childId(skill, 8));
    try View.click(a, m.keyed(skill, "pi"));
    const changed = view.last.?.extensions_save_settings.managed_skills.?[0];
    try t.expectEqualStrings("review", changed.id);
    try t.expectEqual(agents.len - 1, changed.runtimes.?.len);
    try t.expectEqualStrings("opencode", changed.runtimes.?[agents.len - 2]);
    for (changed.runtimes.?) |rid| try t.expect(!m.equal(rid, "pi"));
    // Multi-select scope popover stays open on toggle; Escape closes it cleanly.
    try t.expect(view.state.ext_scope_menu != null);
    try a.keyDown(.escape, .{});
    try a.frame();
    try View.click(a, id("ext.lens.clear"));
    try View.click(a, w.childId(id("ext.origin"), 2));
    try t.expect(View.bounds(a, w.childId(skill, 8)) == null);
    try View.click(a, w.childId(shared, 0));
    try t.expect(view.last.? == .extensions_save_settings);
    try View.click(a, id("ext.skill.search"));
    try a.textInput("missing");
    try a.advance(16);
    try t.expect(View.bounds(a, w.childId(shared, 0)) == null);
    try View.click(a, w.childId(id("ext.skill.search"), 0));
    try t.expect(View.bounds(a, w.childId(shared, 0)) != null);
    try View.click(a, w.childId(id("ext.origin"), 0));
    try View.click(a, w.childId(id("ext.tabs"), 1));
    try View.click(a, w.childId(m.keyed(id("mcp.item"), "managed-mcp:docs"), 1));
    try a.advance(16);
    try View.click(a, id("ext.mcp.save"));
    const server = view.last.?.extension_save_mcp;
    try t.expectEqualStrings("docs", server.id);
    try t.expectEqualStrings("two words", server.args.?[0]);
    try t.expectEqualStrings("/project", server.cwd);
    try t.expect(!server.enabled);
    try View.click(a, w.childId(id("ext.tabs"), 2));
    try View.click(a, id("ext.market.toggle"));
    try t.expect(view.state.ext_market_open);
    try View.click(a, w.childId(id("ext.tabs"), 3));
    try View.click(a, w.childId(m.keyed(id("hook.item"), "managed-hook:format"), 1));
    try a.advance(16);
    try View.click(a, id("ext.hook.save"));
    const hook = view.last.?.extension_save_hook;
    try t.expectEqualStrings("format", hook.id);
    try t.expectEqualStrings("PostToolUse", hook.event);
    try t.expectEqual(@as(i64, 17), hook.timeout_sec);
    try View.click(a, w.childId(id("ext.tabs"), 4));
    try t.expect(View.bounds(a, id("ext.host_live")) != null);
    try View.click(a, host);
    try t.expectEqualStrings("host-notes", view.last.?.extension_import_host.key);
}
