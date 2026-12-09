const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const layout = @import("controls.zig");
const general = @import("tabs_general.zig");
const advanced = @import("tabs_advanced.zig");
const rect = w.rect;

const NavGroup = struct { en: m.Str, zh: m.Str, tabs: []const m.SettingsTab };
const groups = [_]NavGroup{
    .{ .en = "App", .zh = "应用", .tabs = &.{ .appearance, .projects, .archived, .shortcuts } },
    .{ .en = "Agent", .zh = "Agent", .tabs = &.{ .agents, .model_providers, .cli_terminal, .sandbox, .extensions, .automation, .relay, .usage, .data_storage, .about } },
};
const filter_id = m.id("settings.search");
const filter_toggle_id = m.id("settings.search.toggle");
const sheet_radius = 14;
const subtitles = [14][2]m.Str{
    .{ "Customize visual theme presets, light or dark mode, fonts, language, and default workspace behavior.", "自定义主题预设、浅色/深色外观、字体排版、界面语言与默认工作区行为。" },
    .{ "Manage local Agent CLI installations, default permissions, models, thinking levels, and runtime flags.", "管理本机 Agent CLI 安装状态、默认权限、默认模型、思考等级与运行参数。" },
    .{ "Keyboard shortcuts for navigation and conversations.", "查看导航、对话与工作区的键盘快捷键。" },
    .{ "Inspect local storage and manage the backend daemon.", "查看本地数据占用并管理后端服务。" },
    .{ "Review token usage and provider quotas.", "查看用量统计与各提供方的配额。" },
    .{ "Create, import, and manage local projects.", "创建、导入与管理本地项目。" },
    .{ "Manage MCP servers, skills, plugins, and hooks.", "管理 MCP 服务器、技能、插件与钩子。" },
    .{ "Let agents view and operate desktop apps under safety guardrails.", "让智能体在安全护栏下查看并操作桌面应用。" },
    .{ "Manage your relay connection and paired devices.", "管理中继连接与配对设备。" },
    .{ "Choose a terminal host and default shell, and customize the built-in terminal.", "选择 CLI 使用的终端程序和默认 Shell，调整内置终端的外观。" },
    .{ "Connect custom or preset model providers, inspect capabilities in cards, and route to agents by protocol.", "接入任意自定义或预设模型供应商，以卡片直观查看模型能力，并按协议动态分配执行 Agent。" },
    .{ "Find, restore, or delete archived sessions.", "查找、恢复或删除已归档的会话。" },
    .{ "Configure sandbox isolation, writable directories, and network access.", "设置沙箱后端、可写目录与网络访问权限。" },
    .{ "Version, updates, and runtime environment.", "查看应用版本、更新与运行环境。" },
};
pub fn tabId(tab: m.SettingsTab) u64 {
    return w.childId(m.id("settings.tab"), @backingInt(tab));
}

fn tabNavOrder(tab: m.SettingsTab) usize {
    return switch (tab) {
        .appearance => 0,
        .projects => 1,
        .archived => 2,
        .shortcuts => 3,
        .agents => 4,
        .model_providers => 5,
        .cli_terminal => 6,
        .sandbox => 7,
        .extensions => 8,
        .automation => 9,
        .relay => 10,
        .usage => 11,
        .data_storage => 12,
        .about => 13,
    };
}

fn settingsScrimColor(pal: ui.theme.Palette) w.Color {
    const level = std.math.clamp(pal.glass_level, 0, 1);
    if (level <= 0.005) {
        return if (pal.dark) ui.theme.rgba(0, 0, 0, 0.56) else ui.theme.rgba(0, 0, 0, 0.24);
    }
    var a: f32 = if (pal.dark) 0.30 else 0.055;
    if (level > 0.60) {
        const t = (level - 0.60) / 0.40;
        a *= 1.0 - 0.25 * t;
    }
    return if (pal.dark) ui.theme.rgba(4, 6, 14, a) else ui.theme.rgba(24, 30, 44, a);
}

fn railBase(pal: ui.theme.Palette) w.Color {
    if (pal.sidebar[3] >= 0.78) return pal.sidebar;
    if (pal.dark) return ui.theme.mix(pal.panel_opaque, pal.canvas, 0.45);
    return pal.panel_opaque;
}

pub fn paintSettingsModal(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    const host_colors = c.palette;
    c.palette = s.appearancePalette(host_colors.dark);
    defer c.palette = host_colors;
    var frame = m.Frame{ .c = c, .s = s };
    const old = c.user_data;
    c.user_data = &frame;
    defer c.user_data = old;
    const narrow = viewport.w < 720;
    const side = if (narrow) 10 else std.math.clamp(viewport.w * 0.036, 24, 52);
    const r = viewport.inset(.{
        .left = side,
        .right = side,
        .top = if (narrow) 14 else @max(std.math.clamp(viewport.h * 0.044, 36, 48), 44),
        .bottom = if (narrow) 14 else std.math.clamp(viewport.h * 0.028, 18, 34),
    });
    const result = try w.glassModal(c, viewport, r, .{
        .id = m.id("settings.modal"),
        .open = &s.open,
        .radius = sheet_radius,
        .scrim_color = settingsScrimColor(c.palette),
        .motion = .sheet,
        .content = body,
    });
    if (result.dismissed) {
        s.rail_filter_open = false;
        s.menu = null;
        s.font_picker_open = null;
        s.project_icon_pop_open = false;
        s.confirm_restart = false;
        s.confirm_shutdown = false;
        s.confirm_reset_open = false;
        s.confirm_delete = null;
        s.project_confirm_delete = null;
        try frame.emit(.close_settings);
    }
    return frame.actions.items;
}
fn body(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const compact = r.w < 720;
    const rail_w: f32 = if (compact) 56 else std.math.clamp(r.w * 0.18, 212, 256);
    const rail = rect(r.x, r.y, rail_w, r.h);
    const content = r.inset(.{ .left = rail_w });
    const header = rect(r.x, r.y, rail.w, 50);
    const inner = r.inset(.all(1 / c.scale));
    try c.scene.pushClip(c.pixels(inner), (sheet_radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;

    const tint = ui.theme.withAlpha(railBase(c.palette), ui.theme.glassTint(if (c.palette.dark) 0.46 else 0.48, c.palette.glass_level));
    try c.box(rail, 0, tint);
    const toggle = rect(header.right() - (if (compact) @as(f32, 30) else 38), header.y + 11, 28, 28);
    const brand_w: f32 = if (compact) 20 else 32;
    const brand = rect(header.x + (if (compact) @as(f32, 4) else 16), header.y + (header.h - brand_w / 2) / 2, brand_w, brand_w / 2);
    try c.kephalMark(brand);
    if (!compact) try c.labelWeight(rect(brand.right() + 8, header.y, toggle.x - brand.right() - 10, header.h), s.tr(.settings), 14.5, .semibold, c.palette.text, false);
    try filterToggle(f, toggle);

    const full_nav = compact and s.rail_filter_open;
    if (full_nav) {
        try c.box(content, 0, tint);
        try c.labelWeight(rect(content.x + 8, header.y, content.w - 78, header.h), s.tr(.settings), 14.5, .semibold, c.palette.text, false);
        try closeButton(f, rect(r.x, r.y, r.w, header.h));
    } else {
        try c.box(rect(rail.right() - 1 / c.scale, rail.y, 1 / c.scale, rail.h), 0, c.palette.sidebar_border);
    }
    const nav_area = rect(r.x, header.bottom(), if (full_nav) r.w else rail.w, r.h - header.h);
    try navRail(f, nav_area, compact);
    if (full_nav) return;

    const strip = rect(content.x, content.y, content.w, 40);
    try breadcrumb(f, strip);
    try closeButton(f, strip);
    try settingsContent(f, content.inset(.{ .top = strip.h }));
}

fn textTarget(c: *w.UiContext, target: ?u64) bool {
    for (c.layout.regions.items) |region| if (region.id == target) return region.cursor == .text;
    return false;
}

// A native frame can contain both the opening gesture and the first query
// characters, all routed against the previous frame's focus.
fn filterActivation(c: *w.UiContext, toggle_clicked: bool) bool {
    if (c.layer.trap == null or c.layout.focus_trap != c.layer.trap) return false;
    for (c.events.items, 0..) |event, i| {
        const clicked = toggle_clicked and event.target == filter_toggle_id and event.input == .up and event.clicked;
        const slash = event.input == .text and m.equal(event.input.text, "/") and !textTarget(c, event.target);
        if (!clicked and !slash) continue;
        for (c.events.items[i + 1 ..]) |*next| {
            if (next.target != event.target) break;
            switch (next.input) {
                .text, .commit, .preedit => next.target = filter_id,
                .key => |k| if (k.code == .tab) break,
                .down, .blur => break,
                else => {},
            }
        }
        return true;
    }
    return toggle_clicked;
}

fn filterToggle(f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const toggle = try layout.shellButton(c, filter_toggle_id, r);
    if (toggle.clicked and s.rail_filter_open) {
        s.rail_filter_open = false;
        s.rail_scroll.offset = 0;
    } else if (!s.picker.open and !s.palette.open and filterActivation(c, toggle.clicked)) {
        if (!s.rail_filter_open) {
            try (try s.editor(filter_id, "", false)).setText("");
            s.rail_scroll.offset = 0;
        }
        s.rail_filter_open = true;
        c.layer.initial_focus = filter_id;
    }
    const revealed = s.rail_filter_open or toggle.hovered or toggle.pressed or (toggle.focused and c.focus_visible);
    const fade = try c.tweenFade(w.childId(filter_toggle_id, 778), if (revealed) 1.0 else 0.35, 0.15, .softEase);
    const ink = ui.theme.withAlpha(c.palette.icon_muted, c.palette.icon_muted[3] * fade);
    try c.icon(if (s.rail_filter_open) .x else .search, layout.centered(r, 14, 14), ink);
}

const RailMeta = struct { text: m.Str = "", tone: enum { subtle, accent, online } = .subtle };
fn railMeta(f: *m.Frame, tab: m.SettingsTab) !RailMeta {
    const d = &f.s.data;
    return switch (tab) {
        .archived => blk: {
            var count: usize = 0;
            for (d.threads) |thread| count += @intFromBool(thread.Archived);
            break :blk if (count > 0) .{ .text = try f.fmt("{d}", .{count}) } else .{};
        },
        .model_providers => blk: {
            const count = if (d.settings.model_providers) |items| items.len else 0;
            break :blk if (count > 0) .{ .text = try f.fmt("{d}", .{count}) } else .{};
        },
        .automation => blk: {
            if (d.computer) |comp| {
                if (comp.update.update_available and comp.update.latest_version.len > 0)
                    break :blk .{ .text = try f.fmt("v{s}", .{std.mem.trimStart(u8, comp.update.latest_version, "vV")}), .tone = .accent };
                if (comp.status.version.len > 0)
                    break :blk .{ .text = try f.fmt("v{s}", .{std.mem.trimStart(u8, comp.status.version, "vV")}) };
                if (comp.config.enabled) break :blk .{ .text = f.s.local("ON", "已开启"), .tone = .accent };
            }
            break :blk if (d.rules.len > 0) .{ .text = try f.fmt("{d}", .{d.rules.len}) } else .{};
        },
        .about => blk: {
            if (d.updater) |u| if (u.check.update_available) {
                if (u.check.latest) |rel| if (rel.version.len > 0)
                    break :blk .{ .text = try f.fmt("v{s}", .{std.mem.trimStart(u8, rel.version, "vV")}), .tone = .accent };
                break :blk .{ .text = f.s.local("New", "有更新"), .tone = .accent };
            };
            break :blk .{};
        },
        .relay => blk: {
            const r = d.relay orelse break :blk .{};
            if (m.equal(r.status, "online") or m.equal(r.status, "connected") or r.connected_count > 0)
                break :blk .{ .text = f.s.local("Online", "在线"), .tone = .online };
            break :blk .{};
        },
        else => .{},
    };
}
fn navRail(f: *m.Frame, r: w.Rect, compact: bool) !void {
    const c = f.c;
    const s = f.s;
    const icons_only = compact and !s.rail_filter_open;
    var viewport = r;
    var query: m.Str = "";
    if (s.rail_filter_open) {
        const field = rect(r.x + 10, r.y + 2, r.w - 20, 30);
        const editor = try s.editor(filter_id, "", false);
        const input = try w.textInput(c, filter_id, field, editor, .{ .placeholder = s.local("Filter settings…", "筛选设置…"), .font = .{ .px = 13 } });
        if (input.changed) s.rail_scroll.offset = 0;
        query = std.mem.trim(u8, editor.text(), " \t");
        viewport = viewport.inset(.{ .top = 38 });
    }
    if (!compact) viewport = viewport.inset(.{ .bottom = 44 });
    {
        var nav = try layout.Pane.begin(f, viewport, r.w - 20, m.id("settings.rail"), &s.rail_scroll);
        defer nav.restore();
        nav.y += 4;
        const RailRow = struct { r: w.Rect, tab: m.SettingsTab, input: w.Interaction };
        var rows: [@typeInfo(m.SettingsTab).@"enum".field_names.len]RailRow = undefined;
        var count: usize = 0;
        var all_rects: [@typeInfo(m.SettingsTab).@"enum".field_names.len]?w.Rect = @splat(null);
        var found = false;
        for (groups) |group| {
            var first = true;
            const category_matches = matches(s.local(group.en, group.zh), query);
            for (group.tabs) |tab| {
                if (!category_matches and !matches(tab.label(s.language()), query) and !matches(tab.label(.en), query) and !matches(@tagName(tab), query)) continue;
                if (first) {
                    if (found) nav.y += if (icons_only) @as(f32, 6) else 12;
                    if (!icons_only) {
                        const heading = nav.spacedRow(16, 5).inset(.symmetric(10, 0));
                        try c.labelWeight(heading, s.local(group.en, group.zh), 11, .semibold, c.palette.text_subtle, false);
                    }
                    found = true;
                    first = false;
                }
                const row = nav.spacedRow(34, 2);
                all_rects[@backingInt(tab)] = row;
                if (row.intersect(nav.view).isEmpty()) continue;
                const input = try c.control(tabId(tab), row, true);
                rows[count] = .{ .r = row, .tab = tab, .input = input };
                count += 1;
                if (input.clicked) {
                    if (s.tab != tab) {
                        s.tab = tab;
                        s.menu = null;
                        s.font_picker_open = null;
                        s.project_icon_pop_open = false;
                        s.confirm_restart = false;
                        s.confirm_shutdown = false;
                        s.confirm_reset_open = false;
                        s.confirm_delete = null;
                        s.project_confirm_delete = null;
                        try f.emit(.{ .select_tab = tab });
                    }
                    if (compact and s.rail_filter_open) {
                        s.rail_filter_open = false;
                        s.rail_scroll.offset = 0;
                        c.requestFrame();
                    }
                }
            }
        }
        if (all_rects[@backingInt(s.tab)]) |active_row| {
            const rel_r = rect(active_row.x - nav.body.x, active_row.y - nav.start, active_row.w, active_row.h);
            var pill_r = try c.elasticPill(m.id("settings.rail.pill"), rel_r, false, 0.05, c.focus_visible);
            pill_r.x += nav.body.x;
            pill_r.y += nav.start;
            if (!pill_r.intersect(nav.view).isEmpty()) {
                try ui.glass.paintLiquidActivePill(c, pill_r, 8, 1);
            }
        }
        for (rows[0..count]) |entry| {
            const row = entry.r;
            const active = s.tab == entry.tab;
            const pal = &c.palette;
            const ht = try c.tweenFade(w.childId(tabId(entry.tab), 777), if (!active and entry.input.hovered) 1.0 else 0.0, 0.15, .softEase);
            if (!active and ht > 0.005) try layout.hoverGlassAlpha(c, row, 8, ht);
            if (entry.input.focused and c.focus_visible) try c.border(row, 8, @splat(0), pal.focus, 1 / c.scale);
            const icon = if (icons_only) layout.centered(row, 15, 15) else rect(row.x + 10, row.y + (row.h - 15) / 2, 15, 15);
            try c.icon(entry.tab.icon(), icon, if (active) pal.accent else pal.icon_muted);
            if (!icons_only) {
                const meta = try railMeta(f, entry.tab);
                var right: f32 = 10;
                if (meta.text.len > 0) {
                    const measured = try c.text.measure(meta.text, .{ .px = 11 * c.scale, .mono = true, .weight = .medium, .tnum = true }, 0);
                    const bw = @min(row.w * 0.34, @max(18, 6 + measured.width / c.scale));
                    const badge = rect(row.right() - 8 - bw, row.y + 8, bw, 18);
                    const ink = switch (meta.tone) {
                        .online => pal.success,
                        .accent => pal.accent,
                        .subtle => if (active) pal.accent else pal.text_subtle,
                    };
                    try c.labelStyled(badge, meta.text, .{ .px = 11, .mono = true, .weight = if (meta.tone != .subtle) .semibold else .medium, .color = ink, .align_x = .right });
                    right += bw + 6;
                }
                try c.labelWeight(row.inset(.{ .left = 34, .right = right }), entry.tab.label(s.language()), 13, .medium, if (active) pal.text else pal.text_muted, false);
            }
        }
        if (!found) try nav.note(s.local("No matching tabs", "无匹配设置页"));
        try nav.finish();
    }
    if (!compact) try railFooter(f, rect(r.x, viewport.bottom(), r.w, 44));
}

fn railFooter(f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    try c.box(rect(r.x, r.y, r.w, 1 / c.scale), 0, c.palette.border_subtle);
    const back = rect(r.x + 10, r.y + 8, 68, 28);
    if ((try layout.shellButton(c, m.id("settings.back"), back)).clicked) f.s.open = false;
    try c.icon(.arrow_left, rect(back.x + 6, back.y + 6.5, 15, 15), c.palette.icon_muted);
    try c.labelWeight(back.inset(.{ .left = 27 }), f.s.local("Back", "返回"), 13, .medium, c.palette.text_muted, false);
    const mode = rect(r.right() - 38, back.y, 28, 28);
    if ((try layout.shellButton(c, m.id("settings.toggleAppearance"), mode)).clicked) {
        const pref: @import("app").prefs.AppearanceMode = if (c.palette.dark) .light else .dark;
        f.s.prefs.Appearance = @tagName(pref);
        try f.emit(.{ .set_appearance = pref });
    }
    try c.icon(.contrast, layout.centered(mode, 15, 15), c.palette.icon_muted);
}

fn breadcrumb(f: *m.Frame, strip: w.Rect) !void {
    const c = f.c;
    const trail = strip.inset(.{ .left = 26, .right = 74 });
    const label = f.s.tr(.settings);
    const measured = try c.text.measure(label, .{ .px = 12 * c.scale, .weight = .medium }, 0);
    const root = rect(trail.x, trail.y, @min(trail.w, @ceil(measured.width / c.scale)), trail.h);
    try c.labelWeight(root, label, 12, .medium, c.palette.text_subtle, false);
    const chevron = rect(root.right() + 6, strip.y + (strip.h - 11.5) / 2, 11.5, 11.5);
    try c.icon(.chevron_right, chevron, ui.theme.withAlpha(c.palette.text_subtle, 0.7));
    const x = chevron.right() + 6;
    try c.labelWeight(rect(x, trail.y, trail.right() - x, trail.h), f.s.tab.label(f.s.language()), 12, .medium, c.palette.text_muted, false);
}

fn closeButton(f: *m.Frame, strip: w.Rect) !void {
    const c = f.c;
    const button = rect(strip.right() - 66, strip.y + (strip.h - 28) / 2, 54, 28);
    if ((try layout.shellButton(c, m.id("settings.close"), button)).clicked) f.s.open = false;
    try c.labelStyled(rect(button.x + 8, button.y, 22, button.h), "Esc", .{ .px = 11, .color = c.palette.text_subtle, .align_x = .center });
    try c.icon(.x, rect(button.right() - 22, button.y + 7, 14, 14), c.palette.text_muted);
}

pub fn columnWidth(tab: m.SettingsTab, pane_w: f32) f32 {
    const pad = std.math.clamp(pane_w * 0.032, 24, 44);
    const limit: f32 = switch (tab) {
        .usage => 980,
        .model_providers => 960,
        else => 760,
    };
    return std.math.clamp(pane_w - 2 * pad, 0, limit);
}

fn settingsContent(f: *m.Frame, view: w.Rect) !void {
    const s = f.s;
    const c = f.c;
    const width = columnWidth(s.tab, view.w);
    const index = @backingInt(s.tab);
    const reveal_mem = try c.memory(m.id("settings.page.reveal"));
    const cur_order = tabNavOrder(s.tab);
    const rm = c.scheduler.reduce_motion;
    if (!reveal_mem.flag) {
        reveal_mem.flag = true;
        reveal_mem.index = cur_order;
        reveal_mem.scalar = 0;
        reveal_mem.tween = core.motion.Tween.init(1, 1, 0, .easeOutCubic);
    } else if (reveal_mem.index != cur_order) {
        const prev_order = reveal_mem.index;
        reveal_mem.index = cur_order;
        if (c.instant_transition) {
            reveal_mem.scalar = 0;
            reveal_mem.tween = core.motion.Tween.init(1, 1, 0, .easeOutCubic);
        } else if (rm) {
            reveal_mem.scalar = 0;
            reveal_mem.tween = core.motion.Tween.init(0, 1, 0.15, .easeOut);
        } else {
            reveal_mem.scalar = if (cur_order < prev_order) -1 else 1;
            reveal_mem.tween = core.motion.Tween.init(0, 1, 0.22, .easeOutCubic);
        }
    }
    const reveal_tw = &reveal_mem.tween.?;
    if (c.instant_transition) {
        reveal_tw.snap();
    } else {
        _ = reveal_tw.step(c.dt);
    }
    if (reveal_tw.active) c.animate();
    const reveal_p: f32 = @floatCast(reveal_tw.value);
    const reveal_dir: f32 = if (rm) 0 else reveal_mem.scalar;

    var pane = try layout.Pane.begin(f, view, width, w.childId(m.id("settings.page"), index), &s.pages[index]);
    defer pane.restore();
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    pane.y += 6;
    const tools = s.tab == .cli_terminal or s.tab == .agents or s.tab == .usage or s.tab == .about or s.tab == .automation or s.tab == .model_providers;
    const inline_tools = tools and pane.body.w >= 620;
    const tool_w: f32 = if (s.tab == .cli_terminal or s.tab == .model_providers) 248 else 148;
    const text_width = pane.body.w - (if (inline_tools) tool_w else 0);
    const title = pane.spacedRow(30, 4);
    try c.labelWeight(rect(title.x, title.y, text_width, title.h), s.tab.label(s.language()), 20, .bold, c.palette.text, false);
    const sub = subtitles[index];
    var lines = try c.text.layoutLines(c.temp(), s.local(sub[0], sub[1]), .{ .px = 12.5 * c.scale }, @max(1, text_width * c.scale), .word, false);
    defer lines.deinit();
    try lines.emitGlyphs(c.scene, pane.body.x * c.scale, pane.y * c.scale, c.palette.text_muted);
    pane.y += lines.metrics.height / c.scale;
    if (tools) {
        const actions = if (inline_tools)
            rect(title.right() - tool_w, pane.y - 28, tool_w, 29)
        else blk: {
            pane.y += 8;
            const row = pane.spacedRow(29, 0);
            break :blk rect(row.right() - @min(row.w, tool_w), row.y, @min(row.w, tool_w), row.h);
        };
        if (!actions.intersect(view).isEmpty()) switch (s.tab) {
            .cli_terminal => try advanced.terminalActions(f, actions),
            .agents => if (try layout.settingsGlassButton(c, m.id("runtime.refresh"), actions, s.local("Rescan", "重新检测"), .refresh, true)) try f.emit(.refresh_runtimes),
            .usage => if (try layout.settingsGlassButton(c, m.id("usage.refresh"), actions, s.local("Refresh quota", "刷新配额"), .refresh, true)) try f.emit(.refresh_usage),
            .about => if (try layout.settingsGlassButton(c, m.id("about.releases"), actions, "GitHub Releases", .external_link, true)) try f.emit(.open_releases),
            .automation => if (try layout.settingsGlassButton(c, m.id("cua.refresh"), actions, s.local("Refresh", "刷新"), .refresh, true)) try f.emit(.computer_refresh),
            .model_providers => {
                const add_lbl = s.local("Add provider", "添加供应商");
                const ref_lbl = s.local("Refresh models", "刷新模型");
                const add_w = try layout.buttonWidth(c, add_lbl, .plus);
                const ref_w = try layout.buttonWidth(c, ref_lbl, .refresh);
                const add_r = rect(actions.right() - add_w, actions.y, add_w, 28);
                const ref_r = rect(add_r.x - ref_w - 8, actions.y, ref_w, 28);
                if (ref_r.x >= actions.x and try layout.glassButton(c, m.id("provider.header.refresh"), ref_r, ref_lbl, .refresh, true)) {
                    try f.emit(.refresh_runtimes);
                }
                if (try layout.accentButton(c, m.id("provider.header.add"), add_r, add_lbl, .plus, true)) {
                    const saved = s.data.settings.model_providers orelse &.{};
                    while (true) {
                        const n = s.next_provider_number;
                        s.next_provider_number += 1;
                        const cand = try f.fmt("custom-{d}", .{n});
                        for (saved) |cfg| {
                            if (m.equal(cfg.id, cand)) break;
                        } else {
                            s.new_provider = n;
                            s.provider = m.keyed(m.id("catalog.provider"), cand);
                            s.provider_config_open = true;
                            s.provider_wizard_step = 0;
                            s.model_scroll = .{};
                            break;
                        }
                    }
                    c.requestFrame();
                }
            },
            else => unreachable,
        };
    }
    pane.y += 16;
    switch (s.tab) {
        .appearance, .agents, .shortcuts, .data_storage, .usage, .about => try general.paint(&pane),
        else => try advanced.paint(&pane),
    }
    try pane.endSection();
    if (s.tab != .model_providers or pane.body.w < 620) pane.y += 16;
    if (reveal_p < 0.999) {
        const dy = if (rm or reveal_dir == 0) @as(f32, 0) else (1 - reveal_p) * 14 * reveal_dir * c.scale;
        const op = if (rm or reveal_dir == 0) reveal_p else 0.2 + 0.8 * reveal_p;
        c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, op);
    }
    try pane.finish();
}
pub fn matches(text: m.Str, query: m.Str) bool {
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(text[i..][0..query.len], query)) return true;
    return false;
}
