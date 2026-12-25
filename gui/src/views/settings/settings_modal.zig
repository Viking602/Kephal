const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const layout = @import("controls.zig");
const general = @import("tabs_general.zig");
const advanced = @import("tabs_advanced.zig");
const projects = @import("sandbox_projects.zig");
const rect = w.rect;

const NavGroup = struct { en: m.Str, zh: m.Str, tabs: []const m.SettingsTab };
const groups = [_]NavGroup{
    .{ .en = "App", .zh = "应用", .tabs = &.{ .appearance, .projects, .archived, .shortcuts } },
    .{ .en = "Agents", .zh = "Agent", .tabs = &.{ .agents, .model_providers, .cli_terminal, .sandbox, .extensions, .automation, .relay, .usage, .data_storage, .about } },
};
const filter_id = m.id("settings.search");
const filter_toggle_id = m.id("settings.search.toggle");
const sheet_radius = 14;
const subtitles = [14][2]m.Str{
    .{ "Customize visual theme presets, light or dark mode, fonts, language, and default workspace behavior.", "自定义主题预设、浅色/深色外观、字体排版、界面语言与默认工作区行为。" },
    .{ "Manage local Agent CLI installations, default permissions, models, thinking levels, and runtime flags.", "管理本机 Agent CLI 安装状态、默认权限、默认模型、思考等级与运行参数。" },
    .{ "Keyboard shortcuts for navigation and conversations.", "查看导航、对话与工作区的键盘快捷键。" },
    .{ "Inspect local storage and manage the backend daemon.", "查看本地数据占用并管理后端服务。" },
    .{ "View local session counts, turns, token usage, and project activity overview.", "查看本机上的会话数量、执行回合、Token 用量与项目活跃度概览。" },
    .{ "New sessions use project settings first, then your global defaults.", "新会话优先使用项目设置，未设置的选项沿用全局默认值。" },
    .{ "Manage cross-agent skills, MCP servers, plugins, and lifecycle hooks with clean startup isolation.", "统一管理各 Agent 的技能、MCP、插件与生命周期钩子，并以纯净启动隔离运行。" },
    .{ "Let connected agents inspect and interact with desktop apps safely.", "让智能体在安全护栏下查看并操作桌面应用。" },
    .{ "Zero-account end-to-end encrypted relay for mobile and peer PC access.", "零账号端到端加密中继，支持手机与远程电脑安全访问本机 Kephal。" },
    .{ "Choose a terminal host and default shell, and customize the built-in terminal.", "选择 CLI 使用的终端程序和默认 Shell，调整内置终端的外观。" },
    .{ "Connect custom or preset model providers, inspect capabilities in cards, and route to agents by protocol.", "接入任意自定义或预设模型供应商，以卡片直观查看模型能力，并按协议动态分配执行 Agent。" },
    .{ "Restore projects to the sidebar or browse archived sessions by project.", "恢复已归档项目，或按项目查看和恢复会话。" },
    .{ "Run agents, CLI tabs and DAG nodes inside an OS-level sandbox. The project stays writable; the rest of your home is hidden.", "让 Agent、CLI 标签页与 DAG 节点运行在系统级沙箱中：项目保持可写，主目录其余内容被隐藏。" },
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

pub fn settingsScrimColor(pal: ui.theme.Palette) w.Color {
    const level = std.math.clamp(pal.glass_level, 0, 1);
    if (level <= 0.005) {
        return if (pal.dark) ui.theme.rgba(6, 4, 18, 0.62) else ui.theme.rgba(28, 24, 56, 0.28);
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

pub fn sheetRect(viewport: w.Rect, bar: ui.platform.TitlebarInsets) w.Rect {
    const narrow = viewport.w < 840;
    const side = if (narrow) 10 else std.math.clamp(viewport.w * 0.038, 24, 56);
    const top = @max(bar.top + 10, if (narrow) 14 else std.math.clamp(viewport.h * 0.036, 28, 44));
    const bottom = if (narrow) 14 else std.math.clamp(viewport.h * 0.032, 20, 40);
    const width = @max(viewport.w - 2 * side, if (narrow) @as(f32, 320) else 720);
    // Native buttons are composited above the sheet. On short windows let the
    // settings page scroll instead of centering a minimum height over the buttons.
    const available = viewport.h - top - bottom;
    const height = if (bar.top > 0) @max(0, available) else @max(available, if (narrow) @as(f32, 420) else 500);
    const y = if (bar.top > 0) top else top + (available - height) / 2;
    return rect(viewport.x + (viewport.w - width) / 2, viewport.y + y, width, height);
}

test "settings sheet clears native traffic lights on both sides of the compact breakpoint" {
    const bar = ui.platform.TitlebarInsets{ .left = 78, .top = 50, .native_window_controls = true };
    for ([_]w.Rect{ rect(0, 0, 740, 560), rect(0, 0, 839, 560), rect(0, 0, 840, 560), rect(0, 0, 1024, 900), rect(3, 7, 1530, 930) }) |view| {
        const sheet = sheetRect(view, bar);
        try std.testing.expectEqual(view.y + 60, sheet.y);
        try std.testing.expect(sheet.h >= 420 and sheet.bottom() <= view.bottom() - 14);
    }
    const compact = rect(0, 0, 740, 560);
    try std.testing.expectEqual(@as(f32, 14), sheetRect(compact, .{ .native_window_controls = true }).y);
    try std.testing.expectEqual(@as(f32, 28), sheetRect(rect(0, 0, 840, 560), .{}).y);
}

pub fn paintSettingsModal(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    const host_colors = c.palette;
    const host_zh = c.is_zh;
    c.palette = s.appearancePalette(host_colors.dark);
    c.is_zh = s.language() != .en;
    defer {
        c.palette = host_colors;
        c.is_zh = host_zh;
    }
    var frame = m.Frame{ .c = c, .s = s };
    const old = c.user_data;
    c.user_data = &frame;
    defer c.user_data = old;
    const bar = if (c.window) |window| window.titlebarInsets() else ui.platform.TitlebarInsets{};
    const r = sheetRect(viewport, bar);
    if (s.open) {
        for (c.events.items) |ev| {
            if (ev.input == .key and ev.input.key.mods.primary()) {
                const code = @backingInt(ev.input.key.code);
                if (code == ',' or code == 0xBC) {
                    s.open = false;
                    c.requestFrame();
                    break;
                }
            }
        }
    }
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
        s.project_scope_open = false;
        s.project_icon_pop_open = false;
        s.project_archive_target = null;
        s.project_exit = null;
        s.confirm_restart = false;
        s.confirm_reset_open = false;
        s.confirm_delete = null;
        s.project_confirm_delete = null;
        try frame.emit(.close_settings);
    }
    const dialog = layout.centered(viewport, @min(400, viewport.w - 24), 144);
    _ = try w.glassModal(c, viewport, dialog, .{ .id = m.id("shutdown.confirmation"), .open = &s.confirm_shutdown, .dialog_material = true, .content = shutdownDialog });
    return frame.actions.items;
}
fn shutdownDialog(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const inner = r.inset(.all(16));
    try c.labelWeight(rect(inner.x, inner.y, inner.w, 24), s.local("Stop daemon & quit?", "停止后端服务并退出？"), 15, .semibold, c.palette.text, false);
    try c.label(rect(inner.x, inner.y + 28, inner.w, 30), s.local("Active runs and terminals will close.", "正在运行的任务与终端将关闭。"), 12, c.palette.text_muted, false);
    const actions = rect(inner.x, inner.bottom() - 28, inner.w, 28);
    if (try layout.glassButton(c, m.id("shutdown.cancel"), layout.column(actions, 0, 2, 8), s.tr(.cancel), null, true)) s.confirm_shutdown = false;
    if (try layout.dangerGlassButton(c, m.id("shutdown.confirm"), layout.column(actions, 1, 2, 8), s.local("Stop daemon & quit", "停止服务并退出"), .power, true)) {
        s.confirm_shutdown = false;
        try f.emit(.shutdown_daemon_and_quit);
    }
}

fn body(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const compact = c.viewport.w < 840;
    const inner = r.inset(.all(1 / c.scale));
    try c.scene.pushClip(c.pixels(inner), (sheet_radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;
    const rail_w = std.math.clamp(r.w * 0.18, 212, 256);
    const header = rect(r.x, r.y, if (compact) r.w else rail_w, if (compact) 44 else 50);
    const tint = ui.theme.withAlpha(railBase(c.palette), ui.theme.glassTint(if (c.palette.dark) 0.46 else 0.48, c.palette.glass_level));
    try c.box(if (compact) r.inset(.{ .bottom = r.h - 78 }) else rect(r.x, r.y, rail_w, r.h), 0, tint);
    const brand = rect(header.x + 14, header.y + (header.h - 15) / 2, 30, 15);
    try c.kephalMark(brand);
    try c.labelWeight(header.inset(.{ .left = 52, .right = if (compact) 82 else 8 }), s.tr(.settings), 14.5, w.numericWeight(650), c.palette.text, false);
    if (compact) {
        try closeButton(f, header);
        if (s.tab == .agents) {
            const rescan_lbl = s.local("Refresh status", "刷新状态");
            const rescan_w = try layout.buttonWidth(c, rescan_lbl, .refresh);
            if (try layout.glassButton(c, m.id("runtime.refresh"), rect(header.right() - 74 - rescan_w, header.y + 8, rescan_w, 28), rescan_lbl, .refresh, s.data.connected)) try f.emit(.refresh_runtimes);
        }
        try c.box(rect(r.x, header.bottom() - 1, r.w, 1), 0, c.palette.border_subtle);
        try compactTabs(f, rect(r.x, header.bottom(), r.w, 34));
        try c.box(rect(r.x, header.bottom() + 33, r.w, 1), 0, c.palette.border_subtle);
        try settingsContent(f, r.inset(.{ .top = 78 }));
    } else {
        try navRail(f, rect(r.x, header.bottom(), rail_w, r.h - header.h), false);
        try c.box(rect(r.x + rail_w - 1, r.y, 1, r.h), 0, c.palette.sidebar_border);
        const content = r.inset(.{ .left = rail_w });
        const strip = rect(content.x, content.y, content.w, 40);
        try breadcrumb(f, strip);
        try closeButton(f, strip);
        try settingsContent(f, content.inset(.{ .top = 40 }));
    }
}

fn selectTab(f: *m.Frame, tab: m.SettingsTab) !void {
    const s = f.s;
    if (s.tab == tab) return;
    s.tab = tab;
    s.pages[@backingInt(tab)].offset = 0;
    s.menu = null;
    s.font_picker_open = null;
    s.project_scope_open = false;
    s.project_icon_pop_open = false;
    s.project_archive_target = null;
    s.project_exit = null;
    s.confirm_restart = false;
    s.confirm_shutdown = false;
    s.confirm_reset_open = false;
    s.confirm_delete = null;
    s.project_confirm_delete = null;
    try f.emit(.{ .select_tab = tab });
}

fn compactTabs(f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const key = m.id("settings.compact.tabs");
    const state = try c.memory(key);
    var tiles: [14]w.Rect = undefined;
    var x: f32 = 14;
    for (groups) |group| for (group.tabs) |tab| {
        const size = try c.text.measure(tab.label(s.language()), .{ .px = 12.5 * c.scale, .weight = .medium }, 0);
        const tile = rect(x, r.y, @ceil(size.width / c.scale), r.h);
        tiles[@backingInt(tab)] = tile;
        x = tile.right() + 14;
    };
    const max_offset = @max(0, x - r.w);
    const active = tiles[@backingInt(s.tab)];
    if (!state.flag or state.index != @backingInt(s.tab)) {
        state.scroll_x = std.math.clamp(state.scroll_x, active.right() + 14 - r.w, active.x - 14);
        state.scroll_x = std.math.clamp(state.scroll_x, 0, max_offset);
        state.flag = true;
        state.index = @backingInt(s.tab);
    }
    const sres = try c.smoothScroll(key, &state.scroll_x, max_offset, .{ .hit_rect = r });
    const offset = sres.snapped;
    const clip = c.layer.clip;
    const wheel = c.layer.wheel;
    c.layer.clip = clip.intersect(r);
    c.layer.wheel = key;
    defer {
        c.layer.clip = clip;
        c.layer.wheel = wheel;
    }
    try c.scene.pushClip(c.pixels(r), 0);
    defer c.scene.popClip() catch unreachable;
    try c.region(key, r, false, .default);
    const selected = tiles[@backingInt(s.tab)];
    const target = rect(selected.x - 6, 0, selected.w + 12, @min(28, r.h - 4));
    const lens = try c.liquidPill(m.id("settings.compact.lens"), @backingInt(s.tab), target, true, 0.10, c.focus_visible);
    var pill = lens.bounds;
    pill.x += r.x - offset;
    pill.y += r.y + (r.h - pill.h) / 2;
    try lens.paint(c, pill, pill.h / 2, 1);
    for (groups) |group| for (group.tabs) |tab| {
        var tile = tiles[@backingInt(tab)];
        tile.x += r.x - offset;
        if (tile.intersect(r).isEmpty()) continue;
        const hit = try c.control(tabId(tab), tile.outset(.symmetric(5, 0)), true);
        if (hit.clicked) try selectTab(f, tab);
        if (hit.focused and c.focus_visible) try c.border(tile.outset(.symmetric(5, 0)), 12, @splat(0), c.palette.focus, 1 / c.scale);
        try c.labelWeight(tile, tab.label(s.language()), 12.5, .medium, if (tab == s.tab) c.palette.text else c.palette.text_muted, true);
    };
}

const RailMeta = struct { text: m.Str = "", tone: enum { subtle, accent, online } = .subtle };
fn railMeta(f: *m.Frame, tab: m.SettingsTab) !RailMeta {
    const d = &f.s.data;
    return switch (tab) {
        .agents => blk: {
            var updates: usize = 0;
            for (d.runtimes) |rt| {
                if (rt.Available and rt.UpdateAvailable and rt.LatestVersion.len > 0) updates += 1;
            }
            if (updates > 0) {
                break :blk .{
                    .text = try f.fmt("{d} {s}", .{ updates, f.s.local(if (updates == 1) "update" else "updates", "可更新") }),
                    .tone = .accent,
                };
            }
            break :blk .{};
        },
        .archived => blk: {
            var count: usize = 0;
            for (d.threads) |thread| count += @intFromBool(thread.Archived);
            for (d.projects) |pr| count += @intFromBool(pr.Archived);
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
        .sandbox => blk: {
            const b = d.settings.sandbox.backend;
            if (b.len == 0 or m.equal(b, "none")) break :blk .{};
            const lbl: m.Str = if (m.equal(b, "bwrap"))
                "Bubblewrap"
            else if (m.equal(b, "firejail"))
                "Firejail"
            else if (m.equal(b, "systemd-run"))
                "systemd-run"
            else if (m.equal(b, "nsjail"))
                "nsjail"
            else if (m.equal(b, "landlock"))
                "Landlock"
            else if (m.equal(b, "podman"))
                "Podman"
            else if (m.equal(b, "docker"))
                "Docker"
            else if (m.equal(b, "sandbox-exec") or m.equal(b, "seatbelt"))
                "Seatbelt"
            else
                b;
            break :blk .{ .text = lbl };
        },
        .relay => blk: {
            const r = d.relay orelse break :blk .{};
            if (std.ascii.eqlIgnoreCase(r.status, "online") or std.ascii.eqlIgnoreCase(r.status, "connected") or r.connected_count > 0)
                break :blk .{ .text = f.s.local("Online", "在线"), .tone = .online };
            break :blk .{};
        },
        else => .{},
    };
}
fn navRail(f: *m.Frame, r: w.Rect, compact: bool) !void {
    const c = f.c;
    const s = f.s;
    const icons_only = compact;
    var viewport = r;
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
            for (group.tabs) |tab| {
                if (first) {
                    if (found) nav.y += if (icons_only) @as(f32, 6) else 12;
                    if (!icons_only) {
                        const heading = nav.spacedRow(16, 5).inset(.symmetric(10, 0));
                        try c.labelWeight(heading, s.local(group.en, group.zh), 11, .medium, c.palette.text_subtle, false);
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
                    try selectTab(f, tab);
                }
            }
        }
        if (all_rects[@backingInt(s.tab)]) |active_row| {
            const rel_r = rect(active_row.x - nav.body.x, active_row.y - nav.start, active_row.w, active_row.h);
            const pill_r_motion = try c.liquidPill(m.id("settings.rail.pill"), @backingInt(s.tab), rel_r, false, 0.05, c.focus_visible);
            var pill_r = pill_r_motion.bounds;
            pill_r.x += nav.body.x;
            pill_r.y += nav.start;
            if (!pill_r.intersect(nav.view).isEmpty()) {
                try pill_r_motion.paint(c, pill_r, 8, 1);
            }
        }
        for (rows[0..count]) |entry| {
            const row = entry.r;
            const active = s.tab == entry.tab;
            const pal = &c.palette;
            const ht = try c.tween(w.childId(tabId(entry.tab), 777), if (!active and entry.input.hovered) 1.0 else 0.0, 0.15, .softEase);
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
                    const badge_ink = if (active or meta.tone == .accent) pal.accent else if (meta.tone == .online) pal.success else pal.text_subtle;
                    try c.labelStyled(badge, meta.text, .{ .px = 11, .mono = true, .weight = .medium, .color = badge_ink, .align_x = .right });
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
    try c.labelWeight(root, label, 12, w.numericWeight(520), c.palette.text_subtle, false);
    const chevron = rect(root.right() + 6, strip.y + (strip.h - 11.5) / 2, 11.5, 11.5);
    try c.icon(.chevron_right, chevron, ui.theme.withAlpha(c.palette.text_subtle, 0.7));
    const x = chevron.right() + 6;
    try c.labelWeight(rect(x, trail.y, trail.right() - x, trail.h), f.s.tab.label(f.s.language()), 12, w.numericWeight(580), c.palette.text_muted, false);
}

fn closeButton(f: *m.Frame, strip: w.Rect) !void {
    const c = f.c;
    const label = if (@import("builtin").os.tag == .macos) "⎋" else "Esc";
    const size = try c.text.measure(label, .{ .px = 11 * c.scale }, 0);
    const width = 16 + 5 + 14 + @ceil(size.width / c.scale);
    const button = rect(strip.right() - 12 - width, strip.y + (strip.h - 28) / 2, width, 28);
    if ((try layout.shellButton(c, m.id("settings.close"), button)).clicked) f.s.open = false;
    try c.labelStyled(rect(button.x + 8, button.y, width - 35, button.h), label, .{ .px = 11, .color = c.palette.text_subtle, .align_x = .center });
    try c.icon(.x, rect(button.right() - 22, button.y + 7, 14, 14), c.palette.text_muted);
}

pub fn columnWidth(tab: m.SettingsTab, pane_w: f32) f32 {
    const pad = std.math.clamp(pane_w * 0.032, 24, 44);
    const limit: f32 = switch (tab) {
        .usage => 1280,
        .agents, .extensions => 1080,
        .model_providers => 1060,
        else => 980,
    };
    return std.math.clamp(pane_w - 2 * pad, 0, limit);
}

fn archivedSummary(f: *m.Frame) !?m.Str {
    var archived: usize = 0;
    var repos: usize = 0;
    for (f.s.data.threads) |thread| archived += @intFromBool(thread.Archived);
    for (f.s.data.projects) |pr| repos += @intFromBool(pr.Archived);
    if (archived + repos == 0) return null;
    if (f.s.language() == .en) return try f.fmt("{d} project{s} · {d} session{s}", .{ repos, if (repos == 1) @as(m.Str, "") else "s", archived, if (archived == 1) @as(m.Str, "") else "s" });
    return try f.fmt("{d} 个项目 · {d} 个会话", .{ repos, archived });
}

fn settingsContent(f: *m.Frame, bounds: w.Rect) !void {
    const s = f.s;
    const c = f.c;
    // Keep scrolling cards inside the sheet's opaque clip. Allow one physical
    // pixel for the sheet inset, two for AA, and one for scissor rounding.
    // Otherwise even a thin moving sheen can require a full-card mask.
    const view = bounds.inset(.{ .bottom = 4 / c.scale });
    const compact = c.viewport.w < 840;
    const width = if (compact) @max(0, view.w - 32) else columnWidth(s.tab, view.w);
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
        s.pages[index].offset = 0;
        const prev_order = reveal_mem.index;
        reveal_mem.index = cur_order;
        if (rm or c.instant_transition) {
            reveal_mem.scalar = 0;
            reveal_mem.tween = core.motion.Tween.init(1, 1, 0, .easeOutCubic);
        } else {
            reveal_mem.scalar = if (cur_order < prev_order) -1 else 1;
            reveal_mem.tween = core.motion.Tween.init(0, 1, 0.18, .softEase);
        }
    }
    const reveal_tw = &reveal_mem.tween.?;
    if (rm or c.instant_transition) reveal_tw.snap() else if (!c.paused() and reveal_tw.step(c.dt)) c.animate();
    const reveal_p: f32 = @floatCast(reveal_tw.value);
    const reveal_dir = reveal_mem.scalar;

    if (s.tab == .projects) projects.syncSelection(f);
    var pane = try layout.Pane.begin(f, view, width, w.childId(m.id("settings.page"), index), &s.pages[index]);
    defer pane.restore();
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    pane.y += 2;
    const header_button: ?struct { key: u64, label: m.Str, icon: w.IconId = .refresh, action: m.SettingsAction } = switch (s.tab) {
        .agents => if (compact) null else .{ .key = m.id("runtime.refresh"), .label = s.local("Refresh status", "刷新状态"), .action = .refresh_runtimes },
        .extensions => .{ .key = m.id("extensions.header.refresh"), .label = s.local("Refresh", "刷新"), .action = .extension_reload },
        .sandbox => .{ .key = m.id("sandbox.refresh"), .label = s.local("Rescan", "重新检测"), .action = .{ .select_tab = .sandbox } },
        .relay => .{ .key = m.id("relay.refresh"), .label = s.local("Refresh", "刷新"), .action = .relay_refresh },
        .usage => .{ .key = m.id("usage.refresh"), .label = if (s.data.quotas_loading) s.local("Refreshing…", "查询中…") else s.local("Refresh quota", "刷新配额"), .action = .refresh_usage },
        .automation => .{ .key = m.id("cua.refresh"), .label = s.local("Refresh", "刷新"), .action = .computer_refresh },
        .about => .{ .key = m.id("about.releases"), .label = "GitHub Releases", .icon = .external_link, .action = .open_releases },
        else => null,
    };
    const summary = if (s.tab == .archived) try archivedSummary(f) else null;
    const collapse_lbl = s.local("Collapse all", "全部收起");
    const has_expanded_archived = s.tab == .archived and s.archived_expanded.count() > 0;
    const collapse_w: f32 = if (has_expanded_archived) try layout.buttonWidth(c, collapse_lbl, null) else 0;
    const desired_tool_w: f32 = if (header_button) |btn|
        try layout.buttonWidth(c, btn.label, btn.icon)
    else if (summary) |label|
        @ceil((try c.text.measure(label, .{ .px = 11.5 * c.scale, .weight = .medium }, 0)).width / c.scale) + 20 + (if (collapse_w > 0) collapse_w + 8 else 0)
    else if (s.tab == .projects and s.selected_project != null)
        try layout.buttonWidth(c, s.local("Add project", "添加项目"), .plus)
    else if (s.tab == .cli_terminal or s.tab == .model_providers) 248 else 0;
    const tool_w = @min(desired_tool_w, pane.body.w * 0.56);
    const text_width = pane.body.w - (if (tool_w > 0) tool_w + 16 else 0);
    const title = pane.spacedRow(25, if (s.tab == .about) @as(f32, 0) else 5);
    try c.labelWeight(rect(title.x, title.y, text_width, title.h), s.tab.label(s.language()), 20, w.numericWeight(650), c.palette.text, false);
    if (s.tab != .about) {
        const sub = subtitles[index];
        var lines_ref = try c.text.layoutLinesReadOnly(c.temp(), s.local(sub[0], sub[1]), .{ .px = 12.5 * c.scale }, @max(1, text_width * c.scale), .word, false);
        defer lines_ref.deinit();
        var lines = lines_ref.get().*;
        lines.line_height = 12.5 * 1.5 * c.scale;
        try lines.emitGlyphs(c.scene, pane.body.x * c.scale, pane.y * c.scale, c.palette.text_muted);
        pane.y += layout.num(lines.metrics.line_count) * 12.5 * 1.5;
    }
    if (tool_w > 0) {
        const actions = rect(title.right() - tool_w, title.y, tool_w, 29);
        if (!actions.intersect(view).isEmpty()) {
            if (header_button) |btn| {
                var loading = false;
                const relay_snapshot = if (s.data.relay) |relay| @intFromPtr(relay.status.ptr) else 0;
                if (s.tab == .relay) {
                    if (!s.data.connected or s.relay_refresh_snapshot != relay_snapshot) s.relay_refresh_deadline = 0;
                    loading = s.data.relay_loading or c.now < s.relay_refresh_deadline;
                } else if (s.tab == .usage) {
                    loading = s.data.quotas_loading;
                }
                if (try layout.glassButtonState(c, btn.key, rect(actions.x, actions.y, actions.w, 28), btn.label, btn.icon, true, loading)) {
                    if (s.tab == .relay and s.data.connected) {
                        s.relay_refresh_snapshot = relay_snapshot;
                        // A failed or cancelled RPC may leave the previous snapshot installed.
                        s.relay_refresh_deadline = c.now + 45;
                    }
                    try f.emit(btn.action);
                }
            } else if (summary) |label| {
                const pill_w = @max(40, actions.w - (if (collapse_w > 0) collapse_w + 8 else 0));
                if (collapse_w > 0) {
                    const col_r = rect(actions.x, actions.y, collapse_w, 28);
                    if (try layout.glassButton(c, m.id("archived.collapse_all"), col_r, collapse_lbl, null, true)) {
                        s.archived_expanded.clearRetainingCapacity();
                        c.requestFrame();
                    }
                }
                const pill = rect(actions.right() - pill_w, actions.y, pill_w, 28);
                try c.border(pill, 8, layout.glassTint(c.palette, 0.42, 0.34), c.palette.border_subtle, 1 / c.scale);
                try c.labelWeight(pill, label, 11.5, .medium, c.palette.text_muted, true);
            } else switch (s.tab) {
                .projects => {
                    if (try layout.accentButton(c, m.id("projects.add.top"), actions, s.local("Add project", "添加项目"), .plus, true)) try s.showProjectPicker();
                },
                .cli_terminal => try advanced.terminalActions(f, actions),
                .model_providers => {
                    const hdr_tr = try layout.ViewTransition.begin(c, m.id("provider.header.actions.transition"), @intFromBool(s.new_provider != null), actions, 10, 0.22, 0.18);
                    defer hdr_tr.finish(c);
                    if (s.new_provider != null) {
                        if (try layout.settingsGlassButton(c, m.id("provider.wizard.close"), actions, s.local("Close", "关闭"), .x, true)) {
                            s.new_provider = null;
                            s.provider = null;
                            s.provider_config_open = false;
                            s.pages[@backingInt(m.SettingsTab.model_providers)].offset = 0;
                            c.requestFrame();
                        }
                    } else {
                        const add_lbl = s.local("Add provider", "添加供应商");
                        const ref_lbl = s.local("Refresh models", "刷新模型");
                        const add_w = try layout.buttonWidth(c, add_lbl, .plus);
                        const ref_w = try layout.buttonWidth(c, ref_lbl, .refresh);
                        const add_r = rect(actions.right() - add_w, actions.y, add_w, 28);
                        const ref_r = rect(add_r.x - ref_w - 8, actions.y, ref_w, 28);
                        if (ref_r.x >= actions.x and try layout.glassButton(c, m.id("provider.header.refresh"), ref_r, ref_lbl, .refresh, true)) {
                            try f.emit(.refresh_models);
                        }
                        if (try layout.accentButton(c, m.id("provider.header.add"), add_r, add_lbl, .plus, true)) {
                            try advanced.startNewProvider(f);
                        }
                    }
                },
                else => unreachable,
            }
        }
    }
    pane.y += if (s.tab == .model_providers and s.new_provider != null) @as(f32, 22) else 16;
    switch (s.tab) {
        .appearance, .agents, .shortcuts, .data_storage, .usage, .about => try general.paint(&pane),
        else => try advanced.paint(&pane),
    }
    try pane.endSection();
    if (s.tab != .model_providers or s.new_provider != null or pane.body.w < 620) pane.y += if (s.tab == .model_providers and s.new_provider != null) @as(f32, 28) else 16;
    if (reveal_p < 0.999) {
        // Pure-translation directional glide + fade preserves batched TextSurfaceCache runs
        // (sx=1, sy=1 avoids splitting every Settings glyph into individual CALayers).
        const dy = if (reveal_dir == 0) @as(f32, 0) else (1 - reveal_p) * 10 * reveal_dir * c.scale;
        const op = if (reveal_dir == 0) reveal_p else 0.65 + 0.35 * reveal_p;
        c.scene.applyPoseAndOpacity(first_item, first_clip, if (compact) dy else 0, if (compact) 0 else dy, 1, 1, 0, 0, op);
    }
    try pane.finish();
}
pub fn matches(text: m.Str, query: m.Str) bool {
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(text[i..][0..query.len], query)) return true;
    return false;
}

test "scrolling appearance cards clear the sheet edge without large raster masks" {
    const t = std.testing;
    const Fixture = struct {
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const state: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try paintSettingsModal(c, view, state);
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 1920, 1200, true);
    defer tester.deinit();
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    tester.scale = 2;
    tester.setView(Fixture.draw, &state);
    try tester.frame();
    for ([_]f32{ 160, 275, 540, 460, -650 }) |dy| {
        const prev = state.pages[0].offset;
        try tester.trackpad(600, 308, dy);
        try tester.advance(16);
        try t.expect(state.pages[0].offset != prev);
        for (tester.ctx.scene.clips.items) |clip| {
            if (clip.mask != 0) try t.expect(clip.bounds.pixels() < 128 * 1024);
        }
    }
}
