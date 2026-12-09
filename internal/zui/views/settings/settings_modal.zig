const std = @import("std");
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
    .{ .en = "Agents", .zh = "智能体", .tabs = &.{ .agents, .model_providers, .cli_terminal, .sandbox, .extensions, .automation, .relay, .usage, .data_storage, .about } },
};
const filter_id = m.id("settings.search");
const filter_toggle_id = m.id("settings.search.toggle");
const sheet_radius = 20;
const subtitles = [14][2]m.Str{
    .{ "Choose your theme, wallpaper, and fonts.", "设置主题、壁纸与字体，调整界面的显示效果。" },
    .{ "Manage runtime installations, accounts, and defaults.", "管理智能体运行时、登录账户与默认模型。" },
    .{ "Keyboard shortcuts for navigation and conversations.", "查看导航、对话与工作区的键盘快捷键。" },
    .{ "Inspect local storage and manage the backend daemon.", "查看本地数据占用并管理后端服务。" },
    .{ "Review token usage and provider quotas.", "查看用量统计与各提供方的配额。" },
    .{ "Create, import, and manage local projects.", "创建、导入与管理本地项目。" },
    .{ "Manage MCP servers, skills, plugins, and hooks.", "管理 MCP 服务器、技能、插件与钩子。" },
    .{ "Review scheduled rules and choose which ones run.", "查看计划规则并设置启用状态。" },
    .{ "Manage your relay connection and paired devices.", "管理中继连接与配对设备。" },
    .{ "Choose a terminal host and default shell, and customize the built-in terminal.", "选择 CLI 使用的终端程序和默认 Shell，调整内置终端的外观。" },
    .{ "Connect providers and choose models and reasoning effort.", "连接模型供应商，选择模型与推理强度。" },
    .{ "Find, restore, or delete archived sessions.", "查找、恢复或删除已归档的会话。" },
    .{ "Configure sandbox isolation, writable directories, and network access.", "设置沙箱后端、可写目录与网络访问权限。" },
    .{ "Version, updates, and runtime environment.", "查看应用版本、更新与运行环境。" },
};
pub fn tabId(tab: m.SettingsTab) u64 {
    return w.childId(m.id("settings.tab"), @backingInt(tab));
}

pub fn paintSettingsModal(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    if (!s.open) return &.{};
    const host_colors = c.palette;
    c.palette = s.appearancePalette(host_colors.dark);
    defer c.palette = host_colors;
    var frame = m.Frame{ .c = c, .s = s };
    const old = c.user_data;
    c.user_data = &frame;
    defer c.user_data = old;
    const narrow = viewport.w < 720;
    const side = if (narrow) 10 else std.math.clamp(viewport.w * 0.038, 24, 56);
    const r = viewport.inset(.{
        .left = side,
        .right = side,
        .top = if (narrow) 14 else std.math.clamp(viewport.h * 0.036, 28, 44),
        .bottom = if (narrow) 14 else std.math.clamp(viewport.h * 0.032, 20, 40),
    });
    const result = try w.glassModal(c, viewport, r, .{ .id = m.id("settings.modal"), .open = &s.open, .radius = sheet_radius, .content = body });
    if (result.dismissed) {
        s.rail_filter_open = false;
        s.menu = null;
        s.confirm_restart = false;
        s.confirm_delete = null;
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
    const header = rect(r.x, r.y, rail.w, 48);
    const inner = r.inset(.all(1 / c.scale));
    try c.scene.pushClip(c.pixels(inner), (sheet_radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;

    const tint = ui.theme.withAlpha(c.palette.sidebar, if (c.palette.dark) 0.46 else 0.48);
    try c.box(rail, 0, tint);
    const toggle = rect(header.right() - (if (compact) @as(f32, 30) else 40), header.y + 10, 28, 28);
    const brand_w: f32 = if (compact) 20 else 28;
    const brand = rect(header.x + (if (compact) @as(f32, 4) else 16), header.y + (header.h - brand_w / 2) / 2, brand_w, brand_w / 2);
    try c.kephalMark(brand);
    if (!compact) try c.labelWeight(rect(brand.right() + 8, header.y, toggle.x - brand.right() - 12, header.h), s.tr(.settings), 15, .semibold, c.palette.text, false);
    try filterToggle(f, toggle);

    const full_nav = compact and s.rail_filter_open;
    if (full_nav) {
        try c.box(content, 0, tint);
        try c.labelWeight(rect(content.x + 8, header.y, content.w - 78, header.h), s.tr(.settings), 15, .semibold, c.palette.text, false);
        try closeButton(f, rect(r.x, r.y, r.w, header.h));
        if (!s.open) return;
    } else {
        try c.box(rect(rail.right() - 1 / c.scale, rail.y, 1 / c.scale, rail.h), 0, c.palette.sidebar_border);
    }
    const nav_area = rect(r.x, header.bottom(), if (full_nav) r.w else rail.w, r.h - header.h);
    try navRail(f, nav_area, compact);
    if (full_nav or !s.open) return;

    const strip = rect(content.x, content.y, content.w, 40);
    try breadcrumb(f, strip);
    try closeButton(f, strip);
    if (s.open) try settingsContent(f, content.inset(.{ .top = strip.h }));
}

fn textTarget(c: *w.UiContext, target: ?u64) bool {
    for (c.layout.regions.items) |region| if (region.id == target) return region.cursor == .text;
    return false;
}

// A native frame can contain both the opening gesture and the first query
// characters, all routed against the previous frame's focus.
fn filterActivation(c: *w.UiContext, toggle_clicked: bool) bool {
    if (c.layout.focus_trap != c.layer.trap) return false;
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
    try c.icon(if (s.rail_filter_open) .x else .search, layout.centered(r, 15, 15), c.palette.icon_muted);
}

fn railMeta(f: *m.Frame, tab: m.SettingsTab) !m.Str {
    const d = &f.s.data;
    return switch (tab) {
        .archived => blk: {
            var count: usize = 0;
            for (d.threads) |thread| count += @intFromBool(thread.Archived);
            break :blk try f.fmt("{d}", .{count});
        },
        .model_providers => try f.fmt("{d}", .{if (d.settings.model_providers) |items| items.len else 0}),
        .automation => try f.fmt("{d}", .{d.rules.len}),
        .sandbox => m.fallback(d.settings.sandbox.backend, f.s.local("Auto", "自动")),
        .relay => if (d.relay) |r| r.status else "",
        else => "",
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
                if (row.intersect(nav.view).isEmpty()) continue;
                const input = try c.control(tabId(tab), row, true);
                rows[count] = .{ .r = row, .tab = tab, .input = input };
                count += 1;
                if (input.clicked) {
                    if (s.tab != tab) {
                        s.tab = tab;
                        s.menu = null;
                        s.confirm_restart = false;
                        s.confirm_delete = null;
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
        for (rows[0..count]) |entry| {
            const row = entry.r;
            const active = s.tab == entry.tab;
            const pal = &c.palette;
            if (active) {
                try ui.glass.paintLiquidActivePill(c, row, 8.5, 1);
            } else if (entry.input.hovered) try layout.hoverGlass(c, row, 8.5);
            if (entry.input.focused and c.focus_visible) try c.border(row, 8.5, @splat(0), pal.focus, 1 / c.scale);
            const icon = if (icons_only) layout.centered(row, 16, 16) else rect(row.x + 10, row.y + 9, 16, 16);
            try c.icon(entry.tab.icon(), icon, if (active) pal.accent else pal.icon_muted);
            if (!icons_only) {
                const meta = try railMeta(f, entry.tab);
                var right: f32 = 10;
                if (meta.len > 0) {
                    const measured = try c.text.measure(meta, .{ .px = 10.5 * c.scale, .weight = .semibold, .tnum = true }, 0);
                    const bw = @min(row.w * 0.3, @max(19, 10 + measured.width / c.scale));
                    const badge = rect(row.right() - 8 - bw, row.y + 8, bw, 18);
                    try c.box(badge, 9, ui.theme.withAlpha(pal.text_subtle, 0.09));
                    try layout.numericLabel(c, badge, meta, 10.5, pal.text_muted);
                    right += bw + 4;
                }
                try c.labelWeight(row.inset(.{ .left = 35, .right = right }), entry.tab.label(s.language()), 13.5, .medium, if (active) pal.text else pal.text_muted, false);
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
    try c.labelStyled(rect(button.x + 8, button.y, 19, button.h), "esc", .{ .px = 10.5, .mono = true, .color = c.palette.text_subtle, .align_x = .center });
    try c.icon(.x, rect(button.right() - 22, button.y + 7, 14, 14), c.palette.text_muted);
}

pub fn columnWidth(tab: m.SettingsTab, pane_w: f32) f32 {
    const pad = std.math.clamp(pane_w * 0.032, 24, 44);
    const limit: f32 = switch (tab) {
        .usage => 1160,
        .agents, .extensions => 1040,
        .model_providers => 980,
        .appearance => 940,
        else => 900,
    };
    return std.math.clamp(pane_w - 2 * pad, 0, limit);
}

fn settingsContent(f: *m.Frame, view: w.Rect) !void {
    const s = f.s;
    const width = columnWidth(s.tab, view.w);
    const index = @backingInt(s.tab);
    var pane = try layout.Pane.begin(f, view, width, w.childId(m.id("settings.page"), index), &s.pages[index]);
    defer pane.restore();
    pane.y += 2;
    const tools = s.tab == .cli_terminal or s.tab == .agents or s.tab == .usage or s.tab == .about;
    const inline_tools = tools and pane.body.w >= 660;
    const text_width = pane.body.w - (if (inline_tools) @as(f32, if (s.tab == .cli_terminal) 256 else 160) else 0);
    const title = pane.spacedRow(32, 3);
    try f.c.labelWeight(rect(title.x, title.y, text_width, title.h), s.tab.label(s.language()), 22, .bold, f.c.palette.text, false);
    const sub = subtitles[index];
    const c = f.c;
    var lines = try c.text.layoutLines(c.temp(), s.local(sub[0], sub[1]), .{ .px = 13 * c.scale }, @max(1, text_width * c.scale), .word, false);
    defer lines.deinit();
    try lines.emitGlyphs(c.scene, pane.body.x * c.scale, pane.y * c.scale, c.palette.text_muted);
    pane.y += lines.metrics.height / c.scale;
    if (tools) {
        const actions = if (inline_tools)
            rect(title.right() - 240, pane.y - 29, 240, 29)
        else blk: {
            pane.y += 8;
            const row = pane.spacedRow(29, 0);
            break :blk rect(row.right() - @min(row.w, 240), row.y, @min(row.w, 240), row.h);
        };
        if (!actions.intersect(view).isEmpty()) switch (s.tab) {
            .cli_terminal => try advanced.terminalActions(f, actions),
            .agents => if (try layout.settingsGlassButton(c, m.id("runtime.refresh"), actions, s.local("Refresh status", "刷新状态"), .refresh, true)) try f.emit(.refresh_runtimes),
            .usage => if (try layout.settingsGlassButton(c, m.id("usage.refresh"), actions, s.local("Refresh quota", "刷新配额"), .refresh, true)) try f.emit(.refresh_usage),
            .about => if (try layout.settingsGlassButton(c, m.id("about.releases"), actions, "GitHub Releases", .external_link, true)) try f.emit(.open_releases),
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
    try pane.finish();
}
pub fn matches(text: m.Str, query: m.Str) bool {
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(text[i..][0..query.len], query)) return true;
    return false;
}
