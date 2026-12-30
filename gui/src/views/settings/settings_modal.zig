const std = @import("std");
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
    .{ "Find computers on your LAN or Tailscale network, manage access or set up Relay.", "在局域网或 Tailscale 中发现机器、管理会话权限，或配置中继访问。" },
    .{ "Choose a terminal host and default shell, and customize the built-in terminal.", "选择 CLI 使用的终端程序和默认 Shell，调整内置终端的外观。" },
    .{ "Connect custom or preset model providers, inspect capabilities in cards, and route to agents by protocol.", "接入任意自定义或预设模型供应商，以卡片直观查看模型能力，并按协议动态分配执行 Agent。" },
    .{ "Restore projects to the sidebar or browse archived sessions by project.", "恢复已归档项目，或按项目查看和恢复会话。" },
    .{ "Run agents, CLI tabs and DAG nodes inside an OS-level sandbox. The project stays writable; the rest of your home is hidden.", "让 Agent、CLI 标签页与 DAG 节点运行在系统级沙箱中：项目保持可写，主目录其余内容被隐藏。" },
    .{ "Version, updates, and runtime environment.", "查看应用版本、更新与运行环境。" },
};
pub fn tabId(tab: m.SettingsTab) u64 {
    return w.childId(m.id("settings.tab"), @backingInt(tab));
}

pub const settingsScrimColor = ui.glass.modalScrim;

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
    if (c.wallpaper_visible) ui.wallpaper.adaptInk(&c.palette);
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
        s.clearProviderConfirmDelete();
        s.fingerprint_open = false;
        try frame.emit(.close_settings);
    }
    const shutdown_r = layout.centered(viewport, @min(420, viewport.w - 24), 162);
    _ = try w.glassModal(c, viewport, shutdown_r, .{
        .id = m.id("shutdown.confirmation"),
        .open = &s.confirm_shutdown,
        .radius = 14,
        .dialog_material = true,
        .content = shutdownDialog,
    });
    const restart_r = layout.centered(viewport, @min(440, viewport.w - 24), 184);
    _ = try w.glassModal(c, viewport, restart_r, .{
        .id = m.id("restart.confirmation"),
        .open = &s.confirm_restart,
        .radius = 14,
        .dialog_material = true,
        .content = restartDialog,
    });
    var project_remove_open = s.project_confirm_delete != null;
    const project_r = layout.centered(viewport, @min(420, viewport.w - 24), 166);
    const project_res = try w.glassModal(c, viewport, project_r, .{
        .id = m.id("project.remove.confirmation"),
        .open = &project_remove_open,
        .radius = 14,
        .dialog_material = true,
        .content = projectRemoveDialog,
    });
    if (project_res.dismissed or !project_remove_open) s.project_confirm_delete = null;

    var provider_delete_open = s.providerConfirmDeleteId().len > 0;
    const provider_r = layout.centered(viewport, @min(420, viewport.w - 24), 170);
    const provider_res = try w.glassModal(c, viewport, provider_r, .{
        .id = m.id("provider.delete.confirmation"),
        .open = &provider_delete_open,
        .radius = 14,
        .dialog_material = true,
        .content = providerDeleteDialog,
    });
    if (provider_res.dismissed or !provider_delete_open) s.clearProviderConfirmDelete();
    try m.fingerprint_modal.paintModal(c, viewport, s);
    return frame.actions.items;
}
fn paintConfirmHeader(c: *w.UiContext, inner: w.Rect, icon: w.IconId, badge_col: w.Color, title: m.Str) !void {
    const badge = rect(inner.x, inner.y, 28, 28);
    try c.border(badge, 8, ui.theme.withAlpha(badge_col, if (c.palette.dark) 0.18 else 0.12), ui.theme.withAlpha(badge_col, 0.32), 1 / c.scale);
    try c.icon(icon, layout.centered(badge, 15, 15), badge_col);
    try c.labelWeight(rect(badge.right() + 10, inner.y, @max(0, inner.right() - badge.right() - 10), 28), title, 15, w.numericWeight(640), c.palette.text, false);
}
fn paintWrappedConfirmText(c: *w.UiContext, box: w.Rect, text: m.Str, px: f32, weight: w.FontWeight, ink: w.Color, tnum: bool) !void {
    if (text.len == 0 or box.isEmpty()) return;
    var lines_ref = try c.text.layoutLinesReadOnly(c.temp(), text, .{ .px = px * c.scale, .weight = weight, .tnum = tnum }, @max(1, box.w * c.scale), .word, false);
    defer lines_ref.deinit();
    var lines = lines_ref.get().*;
    const line_h = px * 1.45;
    lines.line_height = line_h * c.scale;
    const content_h = layout.num(lines.metrics.line_count) * line_h;
    const top_y = box.y + @max(@as(f32, 0), (box.h - content_h) * 0.5);
    try c.scene.pushClip(c.pixels(box), 0);
    defer c.scene.popClip() catch unreachable;
    try lines.emitGlyphs(c.scene, box.x * c.scale, top_y * c.scale, ink);
}
fn shutdownDialog(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const inner = r.inset(.all(20));
    try paintConfirmHeader(c, inner, .power, c.palette.danger, s.local("Stop daemon & quit?", "停止后端服务并退出？"));
    try paintWrappedConfirmText(c, rect(inner.x, inner.y + 38, inner.w, 36), s.local("Active runs and terminals will close.", "正在运行的任务与终端将关闭。"), 12.5, .regular, c.palette.text_muted, false);
    const actions = rect(inner.x, inner.bottom() - w.ControlMetrics.regular, inner.w, w.ControlMetrics.regular);
    if (try layout.glassButton(c, m.id("shutdown.cancel"), layout.column(actions, 0, 2, 8), s.tr(.cancel), null, true)) {
        s.confirm_shutdown = false;
        c.requestFrame();
    }
    if (try layout.dangerGlassButton(c, m.id("shutdown.confirm"), layout.column(actions, 1, 2, 8), s.local("Stop daemon & quit", "停止服务并退出"), .power, true)) {
        s.confirm_shutdown = false;
        try f.emit(.shutdown_daemon_and_quit);
    }
}
fn restartDialog(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const d = s.data.daemon orelse m.protocol.ConnectInfo{};
    const active_runs = @max(@as(i64, @intCast(s.data.snapshot_active_runs)), d.ActiveRuns) +| @max(0, d.ActiveDAGRuns);
    const active_terms = @max(0, d.ActiveTerminals);
    const active_jobs = @max(0, s.data.active_jobs);
    const busy = active_runs > 0 or active_terms > 0 or active_jobs > 0;
    const inner = r.inset(.all(20));
    const tone_col = if (busy) c.palette.warning else c.palette.accent;
    try paintConfirmHeader(c, inner, .refresh_cw, tone_col, s.local("Restart backend daemon?", "确认重启后端服务？"));
    if (busy) {
        const warn_r = rect(inner.x, inner.y + 40, inner.w, 42);
        try c.border(warn_r, 8, c.palette.warning_surface, ui.theme.withAlpha(c.palette.warning, 0.34), 1 / c.scale);
        const msg = try f.fmt("{s} ({s}: {d}, {s}: {d}, {s}: {d})", .{
            s.local("Restarting interrupts active work.", "重启会中断运行中的任务和终端。"),
            s.local("Runs", "任务"),
            active_runs,
            s.local("Terminals", "终端"),
            active_terms,
            s.local("Jobs", "作业"),
            active_jobs,
        });
        try paintWrappedConfirmText(c, warn_r.inset(.symmetric(12, 4)), msg, 12, .medium, c.palette.warning, true);
    } else {
        try paintWrappedConfirmText(c, rect(inner.x, inner.y + 40, inner.w, 42), s.local("The background daemon will restart briefly to apply runtime updates.", "后台服务将短暂重启以应用运行时更新。"), 12.5, .regular, c.palette.text_muted, false);
    }
    const actions = rect(inner.x, inner.bottom() - w.ControlMetrics.regular, inner.w, w.ControlMetrics.regular);
    if (try layout.glassButton(c, m.id("restart.cancel"), layout.column(actions, 0, 2, 8), s.tr(.cancel), null, true)) {
        s.confirm_restart = false;
        c.requestFrame();
    }
    const confirmed = if (busy)
        try layout.dangerGlassButton(c, m.id("restart.confirm"), layout.column(actions, 1, 2, 8), s.tr(.restart_now), .refresh, true)
    else
        try layout.accentButton(c, m.id("restart.confirm"), layout.column(actions, 1, 2, 8), s.tr(.restart_now), .refresh, true);
    if (confirmed) {
        s.confirm_restart = false;
        try f.emit(.restart_backend_daemon);
    }
}
fn projectRemoveDialog(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const key = s.project_confirm_delete orelse return;
    const proj = for (s.data.projects) |pr| {
        if (m.keyed(m.id("project"), pr.ID) == key) break pr;
    } else {
        s.project_confirm_delete = null;
        return;
    };
    const inner = r.inset(.all(20));
    try paintConfirmHeader(c, inner, .trash, c.palette.danger, s.local("Remove this project?", "确认移除此项目？"));
    const body_txt = try f.fmt("{s} · {s}", .{
        m.fallback(proj.Name, proj.Path),
        s.local("Local files will be kept.", "本地文件会保留。"),
    });
    try paintWrappedConfirmText(c, rect(inner.x, inner.y + 38, inner.w, 38), body_txt, 12.5, .regular, c.palette.text_muted, false);
    const actions = rect(inner.x, inner.bottom() - w.ControlMetrics.regular, inner.w, w.ControlMetrics.regular);
    if (try layout.glassButton(c, m.id("project.remove.cancel"), layout.column(actions, 0, 2, 8), s.tr(.cancel), null, true)) {
        s.project_confirm_delete = null;
        c.requestFrame();
    }
    if (try layout.dangerGlassButton(c, m.id("project.remove.confirm"), layout.column(actions, 1, 2, 8), s.local("Confirm removal", "确认移除"), .trash, true)) {
        s.project_confirm_delete = null;
        try f.emit(.{ .project_remove = proj.ID });
    }
}
fn providerDeleteDialog(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const pid = s.providerConfirmDeleteId();
    if (pid.len == 0) return;
    const pname = m.fallback(s.providerConfirmDeleteName(), pid);
    const inner = r.inset(.all(20));
    try paintConfirmHeader(c, inner, .trash, c.palette.danger, s.local("Delete this provider?", "确认删除此供应商？"));
    const body_txt = try f.fmt("{s} · {s}", .{
        pname,
        s.local("Saved credentials and custom models will be removed.", "保存的凭据与自定义模型配置将被移除。"),
    });
    try paintWrappedConfirmText(c, rect(inner.x, inner.y + 38, inner.w, 42), body_txt, 12.5, .regular, c.palette.text_muted, false);
    const actions = rect(inner.x, inner.bottom() - w.ControlMetrics.regular, inner.w, w.ControlMetrics.regular);
    if (try layout.glassButton(c, m.id("provider.delete.cancel"), layout.column(actions, 0, 2, 8), s.tr(.cancel), null, true)) {
        s.clearProviderConfirmDelete();
        c.requestFrame();
    }
    if (try layout.dangerGlassButton(c, m.id("provider.delete.confirm"), layout.column(actions, 1, 2, 8), s.local("Delete provider", "确认删除"), .trash, true)) {
        const id_copy = try c.temp().dupe(u8, pid);
        s.clearProviderConfirmDelete();
        try f.emit(.{ .provider_delete = id_copy });
    }
}

fn body(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    // Scope a page change to the sheet body. Other overlays and subsequent
    // interactions (including disclosures on the new page) keep their motion.
    const instant = c.instant_transition;
    defer c.instant_transition = instant;
    if (s.painted_tab != s.tab) c.instant_transition = true;
    const compact = c.viewport.w < 840;
    const inner = r.inset(.all(1 / c.scale));
    try c.scene.pushClip(c.pixels(inner), (sheet_radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;
    const rail_w = std.math.clamp(r.w * 0.18, 212, 256);
    const header = rect(r.x, r.y, if (compact) r.w else rail_w, if (compact) 44 else 50);
    const panel = ui.glass.overlayPalette(c.palette);
    const tint = ui.theme.withAlpha(railBase(panel), ui.theme.glassTint(if (panel.dark) 0.46 else 0.48, panel.glass_level));
    try c.box(if (compact) r.inset(.{ .bottom = r.h - 78 }) else rect(r.x, r.y, rail_w, r.h), 0, tint);
    const brand = rect(header.x + 14, header.y + (header.h - 15) / 2, 30, 15);
    try c.kephalMark(brand);
    try c.labelWeight(header.inset(.{ .left = 52, .right = if (compact) 48 else 8 }), s.tr(.settings), 14.5, w.numericWeight(650), c.palette.text, false);
    if (compact) {
        // Resolve the selection before painting page-specific header actions.
        try compactTabs(f, rect(r.x, header.bottom(), r.w, 34));
        try closeButton(f, header);
        if (s.tab == .agents) {
            const rescan_lbl = s.local("Refresh status", "刷新状态");
            const rescan_w = try layout.buttonWidth(c, rescan_lbl, .refresh);
            if (try layout.glassButtonState(c, m.id("runtime.refresh"), rect(header.right() - 48 - rescan_w, header.y + 8, rescan_w, 28), rescan_lbl, .refresh, s.data.connected, s.runtime_refresh_ticket != null)) try f.emit(.refresh_runtimes);
        }
        try c.divider(rect(r.x, header.bottom() - 1, r.w, 1));
        try c.divider(rect(r.x, header.bottom() + 33, r.w, 1));
        try settingsContent(f, r.inset(.{ .top = 78 }));
    } else {
        try navRail(f, rect(r.x, header.bottom(), rail_w, r.h - header.h), false);
        try c.divider(rect(r.x + rail_w - 1, r.y, 1, r.h));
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
    f.c.instant_transition = true;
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
    s.clearProviderConfirmDelete();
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
    const pill_h = @min(28, r.h - 4);
    const pill_y = r.y + (r.h - pill_h) / 2;
    const tab_count = std.enums.values(m.SettingsTab).len;
    var tab_tiles: [tab_count]w.Rect = undefined;
    var tab_ids: [tab_count]u64 = undefined;
    var tab_hits: [tab_count]w.Interaction = @splat(.{});
    var tab_list: [tab_count]m.SettingsTab = undefined;
    var ti: usize = 0;
    var active_ti: usize = 0;
    for (groups) |group| for (group.tabs) |tab| {
        const raw = tiles[@backingInt(tab)];
        tab_tiles[ti] = rect(r.x + raw.x - offset - 6, pill_y, raw.w + 12, pill_h);
        tab_ids[ti] = tabId(tab);
        tab_list[ti] = tab;
        if (tab == s.tab) active_ti = ti;
        ti += 1;
    };
    const first_hit = c.layer.regions.items.len;
    const choice = try ui.liquid.choose(c, m.id("settings.compact.strip"), tab_tiles[0..ti], active_ti, .{
        .bar = true,
        .snap_on_change = true,
        .ids = tab_ids[0..ti],
        .hits = tab_hits[0..ti],
    });
    if (choice.activated and choice.changed) try selectTab(f, tab_list[choice.index]);
    var lens = choice.lens;
    lens.track_bounds = null;
    // A keyboard jump or click on a clipped tab can move the strip. Publish
    // the final label, selection and hit rectangles in the same frame.
    const strip = try c.memory(key);
    if (!strip.flag or strip.index != @backingInt(s.tab)) {
        strip.flag = true;
        strip.index = @backingInt(s.tab);
        const active = tiles[strip.index];
        const visible = std.math.clamp(strip.scroll_x, active.right() + 14 - r.w, active.x - 14);
        strip.scroll_x = std.math.clamp(visible, 0, max_offset);
        if (c.smooth_scrolls.getPtr(key)) |scroll| scroll.reset(strip.scroll_x);
        const dx = offset - @round(strip.scroll_x * c.scale) / c.scale;
        lens.bounds.x += dx;
        for (tab_tiles[0..ti], c.layer.regions.items[first_hit..]) |*tile, *region| {
            tile.x += dx;
            region.hit.rect = tile.*;
        }
    }
    try lens.paintRest(c, lens.bounds, pill_h / 2, 1);
    const hov_bg = c.palette.surface_hover;
    for (tab_list[0..ti], tab_tiles[0..ti], tab_hits[0..ti], 0..) |tab, tile, hit, i| {
        if (tile.intersect(r).isEmpty()) continue;
        const sel = i == choice.index;
        if (!sel and hit.hovered and c.pressed == null) try c.box(tile, pill_h / 2, hov_bg);
        if (hit.focused and c.focus_visible) try c.border(tile, pill_h / 2, @splat(0), c.palette.focus, 1 / c.scale);
        try c.labelWeight(tile, tab.label(s.language()), 12.5, if (sel) .semibold else .medium, if (sel or hit.hovered) c.palette.text else c.palette.text_muted, true);
    }
    try lens.paintTravelOverlay(c, lens.bounds, pill_h / 2, 1);
}

const RailMeta = struct { text: m.Str = "", tone: enum { subtle, accent, online, warning } = .subtle };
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
            if (d.tailnet.sync_error.len > 0 and d.tailnet.peer_id.len > 0)
                break :blk .{ .text = f.s.local("Offline", "离线"), .tone = .warning };
            for (d.tailnet.status.networks) |network| {
                if (m.equal(network.state, "online")) break :blk .{ .text = f.s.local("Online", "在线"), .tone = .online };
            }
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
        const tab_count = @typeInfo(m.SettingsTab).@"enum".field_names.len;
        const RailRow = struct { r: w.Rect, tab: m.SettingsTab, input: w.Interaction };
        var rows: [tab_count]RailRow = undefined;
        var count: usize = 0;
        var all_rects: [tab_count]?w.Rect = @splat(null);
        var scrub_items: [tab_count]ui.liquid.ScrubItem = undefined;
        var scrub_count: usize = 0;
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
                const tab_idx: usize = @backingInt(tab);
                all_rects[tab_idx] = row;
                scrub_items[scrub_count] = .{
                    .id = tabId(tab),
                    .key = tab_idx,
                    .index = tab_idx,
                    .doc_y = row.y - nav.start,
                    .h = row.h,
                };
                scrub_count += 1;
                if (row.intersect(nav.view).isEmpty()) continue;
                const input = try c.control(tabId(tab), row, true);
                rows[count] = .{ .r = row, .tab = tab, .input = input };
                count += 1;
            }
        }
        const nav_scroll_y = nav.view.y - nav.start;
        const nav_max_scroll = @max(@as(f32, 0), (nav.y - nav.start) - nav.view.h);
        const rail_scrub = try ui.liquid.scrubList(c, m.id("settings.rail.scrub"), scrub_items[0..scrub_count], .{
            .viewport = nav.view,
            .scroll_y = nav_scroll_y,
            .max_scroll = nav_max_scroll,
            .active_index = @backingInt(s.tab),
            .snap_on_release = true,
            .pad_x = 40,
            .pad_y = 40,
        });
        if (rail_scrub.auto_scroll_dy != 0) {
            s.rail_scroll.offset = std.math.clamp(s.rail_scroll.offset + rail_scrub.auto_scroll_dy, 0, nav_max_scroll);
        }
        if (rail_scrub.commit_index) |ci| {
            if (ci < tab_count) {
                const target_tab: m.SettingsTab = @fromBackingInt(@intCast(ci));
                try selectTab(f, target_tab);
            }
        } else if (!rail_scrub.consumed_click) {
            for (rows[0..count]) |entry| {
                if (entry.input.clicked) try selectTab(f, entry.tab);
            }
        }
        var pill_bounds: ?w.Rect = null;
        var pill_lens_start: ?usize = null;
        const rail_has_bud = rail_scrub.bud_amount > 0.01 and rail_scrub.bud_index != null and !rail_scrub.dragging;
        if (rail_scrub.dragging) {
            const drag_key: u64 = rail_scrub.preview_index orelse @backingInt(s.tab);
            const rel_r = rect(0, rail_scrub.drag_doc_y.?, nav.body.w, @max(10, rail_scrub.drag_h));
            var pill_r_motion = try ui.liquid.travel(c, m.id("settings.rail.pill"), drag_key, rel_r, .{
                .horizontal = false,
                .squeeze = 0.05,
                .held = true,
                .dragging = true,
                .list_pill = true,
            });
            pill_r_motion.rest_alpha = rail_scrub.rest_alpha;
            var pill_r = pill_r_motion.bounds;
            pill_r.x += nav.body.x;
            pill_r.y += nav.start;
            pill_bounds = pill_r;
            if (!pill_r.intersect(nav.view).isEmpty()) {
                try pill_r_motion.paint(c, pill_r, 8, 1);
                pill_lens_start = c.scene.items.items.len;
            }
        } else if (all_rects[@backingInt(s.tab)]) |active_row| {
            const rel_r = rect(active_row.x - nav.body.x, active_row.y - nav.start, active_row.w, active_row.h);
            var pill_r_motion = try ui.liquid.travel(c, m.id("settings.rail.pill"), @backingInt(s.tab), rel_r, .{
                .horizontal = false,
                .squeeze = 0.05,
                .keyboard = c.focus_visible,
                .held = rail_scrub.held,
                .dragging = false,
                .list_pill = true,
            });
            pill_r_motion.rest_alpha = rail_scrub.rest_alpha;
            if (rail_has_bud) {
                pill_r_motion.bud_bounds = rect(nav.body.x, nav.start + rail_scrub.bud_doc_y, nav.body.w, rail_scrub.bud_h);
                pill_r_motion.bud_amount = rail_scrub.bud_amount;
            }
            var pill_r = pill_r_motion.bounds;
            pill_r.x += nav.body.x;
            pill_r.y += nav.start;
            pill_bounds = pill_r;
            if (!pill_r.intersect(nav.view).isEmpty() or rail_has_bud) {
                try pill_r_motion.paint(c, pill_r, 8, 1);
                pill_lens_start = c.scene.items.items.len;
            }
        }
        // A press in the content pane ends any remaining rail hover fade.
        const instant = c.instant_transition;
        defer c.instant_transition = instant;
        if (c.pressed != null and !r.contains(c.pointer)) c.instant_transition = true;
        for (rows[0..count]) |entry| {
            const row = entry.r;
            const active = s.tab == entry.tab;
            const pal = &c.palette;
            const cov: f32 = if (pill_bounds) |pb| blk: {
                const ov = pb.intersect(row);
                break :blk if (row.h > 0) std.math.clamp(ov.h / row.h, 0, 1) else 0;
            } else if (active) @as(f32, 1) else 0;
            const ht = try c.tweenInteractive(w.childId(tabId(entry.tab), 777), if (!active and !rail_scrub.active() and (entry.input.hovered or entry.input.pressed)) 1.0 else 0.0, 0.12, .disclosureOpen);
            const hover_a = ht * (1 - cov);
            if (!active and hover_a > 0.005) {
                try layout.hoverGlassAlpha(c, row, 8, if (entry.input.pressed) @min(1.0, hover_a * 1.18) else hover_a);
            }
            try c.focusRing(entry.input.focused, row, 8);
            const icon = if (icons_only) layout.centered(row, 15, 15) else rect(row.x + 10, row.y + (row.h - 15) / 2, 15, 15);
            const icon_ink = ui.theme.mix(ui.theme.mix(pal.icon_muted, pal.text, ht * 0.45), pal.accent, cov);
            try c.icon(entry.tab.icon(), icon, icon_ink);
            if (!icons_only) {
                const meta = try railMeta(f, entry.tab);
                var right: f32 = 10;
                if (meta.text.len > 0) {
                    const measured = try c.text.measure(meta.text, .{ .px = 11 * c.scale, .mono = true, .weight = .medium, .tnum = true }, 0);
                    const bw = @min(row.w * 0.34, @max(18, 6 + measured.width / c.scale));
                    const badge = rect(row.right() - 8 - bw, row.y + 8, bw, 18);
                    const badge_ink = if (meta.tone == .warning) pal.warning else if (active or meta.tone == .accent) pal.accent else if (meta.tone == .online) pal.success else pal.text_subtle;
                    try c.labelStyled(badge, meta.text, .{ .px = 11, .mono = true, .weight = .medium, .tnum = true, .color = badge_ink, .align_x = .right });
                    right += bw + 6;
                }
                const label_ink = ui.theme.mix(pal.text_muted, pal.text, @max(cov, ht * 0.65));
                try c.labelWeight(row.inset(.{ .left = 34, .right = right }), entry.tab.label(s.language()), 13, .medium, label_ink, false);
            }
        }
        if (pill_lens_start) |ls| _ = c.refraction.markInk(c.scene, ls);
        if (!found) try nav.note(s.local("No matching tabs", "无匹配设置页"));
        try nav.finish();
    }
    if (!compact) try railFooter(f, rect(r.x, viewport.bottom(), r.w, 44));
}

fn railFooter(f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    try c.divider(rect(r.x, r.y, r.w, 1));
    const back_lbl = f.s.local("Back", "返回");
    const back_m = try c.text.measure(back_lbl, .{ .px = 12.5 * c.scale, .weight = .medium }, 0);
    const back_w = @min(@max(56, r.w - 58), @ceil(back_m.width / c.scale) + 14.5 + 5.5 + 20);
    const back = rect(r.x + 10, r.y + 8, back_w, 28);
    if ((try layout.shellActionButton(c, m.id("settings.back"), back, back_lbl, .arrow_left, null, 12.5, 14.5)).clicked) f.s.open = false;
    const mode = rect(r.right() - 38, back.y, 28, 28);
    const mode_hit = try layout.shellActionButton(c, m.id("settings.toggleAppearance"), mode, "", .contrast, null, 12.5, 15);
    if (mode_hit.clicked) {
        const pref: @import("app").prefs.AppearanceMode = if (c.palette.dark) .light else .dark;
        f.s.prefs.Appearance = @tagName(pref);
        try f.emit(.{ .set_appearance = pref });
    }
    if (mode_hit.hovered and c.pressed == null) {
        const age = c.now - c.hover_since;
        const tip = if (c.palette.dark) f.s.local("Switch to light mode", "切换到浅色模式") else f.s.local("Switch to dark mode", "切换到深色模式");
        if (age >= 0.45) try w.tooltip(c, mode, tip) else c.scheduleWake(0.45 - age);
    }
}

fn breadcrumb(f: *m.Frame, strip: w.Rect) !void {
    const c = f.c;
    const trail = strip.inset(.{ .left = 26, .right = 48 });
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
    const button = rect(strip.right() - 12 - 28, strip.y + (strip.h - 28) / 2, 28, 28);
    const hit = try layout.shellActionButton(c, m.id("settings.close"), button, "", null, .x, 11, 14.5);
    if (hit.clicked) f.s.open = false;
    if (hit.hovered and c.pressed == null) {
        const age = c.now - c.hover_since;
        if (age >= 0.45) try w.tooltip(c, button, f.s.local("Close (Esc)", "关闭 (Esc)")) else c.scheduleWake(0.45 - age);
    }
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

// Buttons that replace their own header or form must resolve against the
// last presented hit tree before the new page measures its scroll position.
fn navigateSubpage(f: *m.Frame) !bool {
    const s = f.s;
    if (s.tab != .cli_terminal and s.tab != .model_providers) return false;
    if (s.tab == .model_providers and try m.model_studio.finishSavedProvider(f)) return true;
    if (!f.c.layer.interactive or s.painted_tab != s.tab) return false;
    for (f.c.events.items) |ev| {
        const target = ev.target orelse continue;
        switch (ev.input) {
            .up => if (!ev.clicked) continue,
            .key => |k| if (k.code != .enter and k.code != .space) continue,
            else => continue,
        }
        if (s.tab == .cli_terminal and target == m.id("cli.appearance")) {
            s.terminal_appearance_open = !s.terminal_appearance_open;
            s.menu = null;
            return true;
        }
        if (s.tab == .model_providers and try m.model_studio.navigate(f, target)) return true;
    }
    return false;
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
    const page_key = w.childId(m.id("settings.page"), index);
    if (try navigateSubpage(f) or (s.painted_tab != null and s.painted_tab != s.tab)) {
        c.instant_transition = true;
        s.pages[index].offset = 0;
        if (c.smooth_scrolls.getPtr(page_key)) |scroll| scroll.reset(0);
    }
    s.painted_tab = s.tab;
    if (s.tab == .projects) projects.syncSelection(f);
    var pane = try layout.Pane.begin(f, view, width, page_key, &s.pages[index]);
    defer pane.restore();
    // Leave room for a pressed header button to stretch inside the clip.
    pane.y += 12;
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
    else if (s.tab == .model_providers)
        (if (s.new_provider != null)
            try layout.buttonWidth(c, s.local("Close", "关闭"), .x)
        else
            (try layout.buttonWidth(c, s.local("Add provider", "添加供应商"), .plus)) +
                w.ControlMetrics.glass_gap +
                (try layout.buttonWidth(c, s.local("Refresh models", "刷新模型"), .refresh)))
    else if (s.tab == .cli_terminal) 260 else 0;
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
        const actions = rect(title.right() - tool_w, title.y, tool_w, w.ControlMetrics.compact);
        if (!actions.intersect(view).isEmpty()) {
            if (header_button) |btn| {
                var loading = s.tab == .agents and s.runtime_refresh_ticket != null;
                const relay_snapshot = if (s.data.relay) |relay| @intFromPtr(relay.status.ptr) else 0;
                if (s.tab == .relay) {
                    if (!s.data.connected or s.relay_refresh_snapshot != relay_snapshot) s.relay_refresh_deadline = 0;
                    loading = s.data.relay_loading or s.data.tailnet.loading or c.now < s.relay_refresh_deadline;
                } else if (s.tab == .usage) {
                    loading = s.data.quotas_loading;
                }
                if (try layout.glassButtonState(c, btn.key, actions, btn.label, btn.icon, true, loading)) {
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
                    const col_r = rect(actions.x, actions.y, collapse_w, actions.h);
                    if (try layout.glassButton(c, m.id("archived.collapse_all"), col_r, collapse_lbl, null, true)) {
                        s.archived_expanded.clearRetainingCapacity();
                        c.requestFrame();
                    }
                }
                const pill = rect(actions.right() - pill_w, actions.y, pill_w, actions.h);
                try c.border(pill, w.ControlMetrics.radius(pill.h), layout.glassTint(c.palette, 0.42, 0.34), layout.rim(c.palette), 1 / c.scale);
                try c.labelWeight(pill.inset(.symmetric(10, 0)), label, 11.5, .medium, c.palette.text_muted, true);
            } else switch (s.tab) {
                .projects => {
                    if (try layout.accentButton(c, m.id("projects.add.top"), actions, s.local("Add project", "添加项目"), .plus, true)) try s.showProjectPicker();
                },
                .cli_terminal => try advanced.terminalActions(f, actions),
                .model_providers => {
                    if (s.new_provider != null) {
                        _ = try layout.settingsGlassButton(c, m.id("provider.wizard.close"), actions, s.local("Close", "关闭"), .x, true);
                    } else {
                        const add_lbl = s.local("Add provider", "添加供应商");
                        const ref_lbl = s.local("Refresh models", "刷新模型");
                        const add_w = try layout.buttonWidth(c, add_lbl, .plus);
                        const ref_w = try layout.buttonWidth(c, ref_lbl, .refresh);
                        const add_r = rect(actions.right() - add_w, actions.y, add_w, 28);
                        const ref_r = rect(add_r.x - ref_w - 8, actions.y, ref_w, 28);
                        const syncing = if (m.model_studio.selectedProvider(&s.data, s.provider)) |cfg| s.data.providerSync(cfg.id).busy() else false;
                        if (ref_r.x >= actions.x and try layout.glassButtonState(c, m.id("provider.header.refresh"), ref_r, ref_lbl, .refresh, true, syncing)) {
                            try f.emit(.refresh_models);
                        }
                        _ = try layout.accentButton(c, m.id("provider.header.add"), add_r, add_lbl, .plus, true);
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
    try pane.finish();
}
pub fn matches(text: m.Str, query: m.Str) bool {
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(text[i..][0..query.len], query)) return true;
    return false;
}

test "refresh status stays inside the clip on reverse navigation and an upward pull" {
    const t = std.testing;
    const Tester = ui.tester.Tester;
    const Fixture = struct {
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const state: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try paintSettingsModal(c, view, state);
        }

        fn button(tester: *Tester) !w.Rect {
            for (tester.ctx.layout.regions.items) |region| {
                if (region.id == m.id("runtime.refresh")) return region.rect;
            }
            return error.MissingRefreshButton;
        }

        fn expectVisible(tester: *Tester, r: w.Rect) !void {
            // The hit rectangle stays still. Check the transformed face against
            // its actual paint clip during an upward pull.
            const scene = tester.ctx.scene;
            const q = tester.ctx.pixels(r);
            for (scene.items.items) |item| {
                if (!std.meta.eql(q, item.i.rect)) continue;
                const ty = item.i.transform1;
                try t.expect(q[1] * ty[1] + ty[2] >= scene.clips.items[item.clip].rect[1]);
                return;
            }
            return error.MissingRefreshFace;
        }
    };
    for ([_]u32{ 1180, 740 }) |width| {
        const tester = try Tester.init(t.allocator, width, 820, false);
        defer tester.deinit();
        var state = m.SettingsState.init(t.allocator);
        defer state.deinit();
        state.data.connected = true;
        state.show(.about);
        tester.setView(Fixture.draw, &state);
        try tester.frame();
        state.show(.agents);
        try tester.advance(1);
        const r = try Fixture.button(tester);
        try Fixture.expectVisible(tester, r);
        try tester.advance(200);

        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        try tester.mouseDown(x, y);
        try tester.advance(16);
        try tester.moveMouse(x, 0);
        for (0..16) |_| {
            try tester.advance(16);
            try Fixture.expectVisible(tester, r);
        }
        try t.expectEqual(r, try Fixture.button(tester));
        try t.expectEqual(m.id("runtime.refresh"), tester.hitIdAt(x, y).?);
    }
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

test "restart confirmation opens as a glass modal over settings and Escape closes only the dialog" {
    const t = std.testing;
    const Host = struct {
        state: m.SettingsState,
        restarted: usize = 0,
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const acts = try paintSettingsModal(c, view, &self.state);
            for (acts) |act| if (act == .restart_backend_daemon) {
                self.restarted += 1;
            };
        }
        fn region(c: *w.UiContext, target: u64) ?w.Rect {
            for (c.layout.regions.items) |reg| {
                if (reg.id == target) return reg.rect;
            }
            return null;
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 820, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var host = Host{ .state = m.SettingsState.init(t.allocator) };
    defer host.state.deinit();
    host.state.data.connected = true;
    host.state.data.snapshot_active_runs = 1;
    host.state.show(.data_storage);
    tester.setView(Host.draw, &host);
    try tester.frame();

    // Open restart confirmation modal directly and verify modal trap + Escape only closes dialog.
    host.state.confirm_restart = true;
    try tester.frame();
    try t.expect(Host.region(tester.ctx, m.id("restart.confirmation")) != null);
    try t.expect(Host.region(tester.ctx, m.id("restart.confirm")) != null);
    try tester.keyDown(.escape, .{});
    try tester.frame();
    try t.expect(!host.state.confirm_restart);
    try t.expect(host.state.open);

    // Reopen and confirm -> emits `.restart_backend_daemon` and closes dialog.
    host.state.confirm_restart = true;
    try tester.frame();
    const confirm_r = Host.region(tester.ctx, m.id("restart.confirm")) orelse return error.MissingRestartConfirm;
    try tester.click(confirm_r.x + confirm_r.w / 2, confirm_r.y + confirm_r.h / 2);
    try tester.frame();
    try t.expectEqual(@as(usize, 1), host.restarted);
    try t.expect(!host.state.confirm_restart);
}

test "settings clicks land the selection, header and content together in both layouts" {
    const t = std.testing;
    const Host = struct {
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const state: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try paintSettingsModal(c, view, state);
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |item| {
                if (item.id == key) return item.rect.intersect(item.clip);
            }
            return null;
        }
    };
    for ([_]u32{ 740, 1280 }) |width| {
        const tester = try ui.tester.Tester.init(t.allocator, width, 840, false);
        defer tester.deinit();
        const c = tester.ctx;
        var state = m.SettingsState.init(t.allocator);
        defer state.deinit();
        state.data.connected = true;
        state.show(.appearance);
        tester.setView(Host.draw, &state);
        try tester.frame();
        for ([_]m.SettingsTab{ .agents, .projects, .agents }, 0..) |tab, i| {
            const tile = Host.region(c, tabId(tab)) orelse return error.MissingTab;
            const x = tile.x + tile.w / 2;
            const y = tile.y + tile.h / 2;
            try tester.mouseDown(x, y);
            if (i == 0) {
                try tester.advance(16);
                try tester.advance(140);
                try tester.advance(32);
                try t.expectEqual(m.SettingsTab.appearance, state.tab);
            }
            try tester.mouseUp(x, y);
            try tester.advance(8);
            try t.expectEqual(tab, state.tab);
            try t.expectEqual(tab == .agents, Host.region(c, m.id("runtime.refresh")) != null);
            try t.expect(Host.region(c, w.childId(m.id("settings.page"), @backingInt(tab))) != null);
            try t.expectEqual(0, c.animationRate());
            try t.expect(!c.instant_transition);
        }
        if (width < 840) {
            try tester.keyDown(.end, .{});
            try tester.advance(8);
            try t.expectEqual(m.SettingsTab.about, state.tab);
            const last = Host.region(c, tabId(.about)) orelse return error.MissingTab;
            try t.expect(!last.isEmpty());
            try t.expectEqual(tabId(.about), tester.hitIdAt(last.x + last.w / 2, last.y + last.h / 2).?);
            try t.expectEqual(0, c.animationRate());
            try tester.advance(16);
            try t.expectEqual(last, Host.region(c, tabId(.about)).?);
        }
    }
}

test "settings navigation snaps after idle and does not disable subsequent disclosures" {
    const t = std.testing;
    const Host = struct {
        state: m.SettingsState,
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try paintSettingsModal(c, view, &self.state);
        }
        fn region(c: *w.UiContext, target: u64) ?w.Rect {
            for (c.layout.regions.items) |reg| {
                if (reg.id == target) return reg.rect.intersect(reg.clip);
            }
            return null;
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 1280, 820, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = false;
    var host = Host{ .state = m.SettingsState.init(t.allocator) };
    defer host.state.deinit();
    host.state.open = true;
    host.state.tab = .about;
    tester.setView(Host.draw, &host);

    // Warm up and settle completely to 0 FPS.
    try tester.frame();
    for (0..40) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // Direct navigation also covers shortcuts and links into Settings.
    host.state.pages[@backingInt(m.SettingsTab.automation)].offset = 80;
    host.state.show(.automation);
    try tester.advance(5000);
    try t.expectEqual(0, host.state.pages[@backingInt(m.SettingsTab.automation)].offset);
    try t.expect(!tester.ctx.instant_transition);
    try t.expectEqual(0, tester.ctx.animationRate());
    try t.expect(!ui.liquid.inFlight(tester.ctx, m.id("settings.rail.pill")));

    // Toggle Automation "Technical details" disclosure after another long idle gap.
    const det_r = Host.region(tester.ctx, m.id("cua.details.toggle")) orelse return error.MissingDetailsToggle;
    try tester.click(det_r.x + 24, det_r.y + det_r.h / 2);
    try tester.advance(5000);
    try t.expect(host.state.cua_details_open);
    const disc_tw = tester.ctx.state.getPtr(m.id("cua.details.disclosure")).?.tween.?;
    try t.expect(disc_tw.active and disc_tw.value < 0.60);

    for (0..30) |_| try tester.advance(16);
    try t.expect(!tester.ctx.state.getPtr(m.id("cua.details.disclosure")).?.tween.?.active);
    try t.expectApproxEqAbs(@as(f64, 1.0), tester.ctx.state.getPtr(m.id("cua.details.disclosure")).?.tween.?.value, 0.001);
}

test "settings shell chrome buttons stay transparent at rest and close button is icon-only without Esc label" {
    const t = std.testing;
    const Host = struct {
        state: m.SettingsState,
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try paintSettingsModal(c, view, &self.state);
        }
        fn region(c: *w.UiContext, target: u64) ?w.Rect {
            for (c.layout.regions.items) |reg| {
                if (reg.id == target) return reg.rect;
            }
            return null;
        }
        fn hasLiquidButtonIn(c: *w.UiContext, r: w.Rect) bool {
            const q = c.pixels(r);
            for (c.scene.items.items) |it| {
                if (it.i.params[0] != 7) continue;
                const b = it.i.rect;
                if (b[0] < q[0] + q[2] and b[0] + b[2] > q[0] and b[1] < q[1] + q[3] and b[1] + b[3] > q[1]) return true;
            }
            return false;
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 1280, 820, false);
    defer tester.deinit();
    var host = Host{ .state = m.SettingsState.init(t.allocator) };
    defer host.state.deinit();
    host.state.open = true;
    tester.setView(Host.draw, &host);
    try tester.frame();
    for (0..25) |_| try tester.advance(16);

    const close_r = Host.region(tester.ctx, m.id("settings.close")) orelse return error.MissingClose;
    const back_r = Host.region(tester.ctx, m.id("settings.back")) orelse return error.MissingBack;
    const mode_r = Host.region(tester.ctx, m.id("settings.toggleAppearance")) orelse return error.MissingMode;

    // Close button is a square 28x28 icon-only chrome control (no "Esc" label).
    try t.expectApproxEqAbs(@as(f32, 28), close_r.w, 0.01);
    try t.expectApproxEqAbs(@as(f32, 28), close_r.h, 0.01);

    // At rest, none of the quiet shell chrome buttons emit a visible glass button box.
    try t.expect(!Host.hasLiquidButtonIn(tester.ctx, close_r));
    try t.expect(!Host.hasLiquidButtonIn(tester.ctx, back_r));
    try t.expect(!Host.hasLiquidButtonIn(tester.ctx, mode_r));

    // Hovering reveals the frosted Liquid Glass surface cleanly.
    try tester.moveMouse(close_r.x + close_r.w / 2, close_r.y + close_r.h / 2);
    try tester.advance(64);
    try t.expect(Host.hasLiquidButtonIn(tester.ctx, close_r));
    try t.expect(!Host.hasLiquidButtonIn(tester.ctx, back_r));
}

test "settings left rail supports vertical press-and-drag Liquid Glass lens scrubbing" {
    const t = std.testing;
    const Host = struct {
        state: m.SettingsState,
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try paintSettingsModal(c, view, &self.state);
        }
        fn region(c: *w.UiContext, target: u64) ?w.Rect {
            for (c.layout.regions.items) |reg| {
                if (reg.id == target) return reg.rect;
            }
            return null;
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 1280, 820, false);
    defer tester.deinit();
    var host = Host{ .state = m.SettingsState.init(t.allocator) };
    defer host.state.deinit();
    host.state.open = true;
    host.state.tab = .appearance;
    tester.setView(Host.draw, &host);
    try tester.frame();
    for (0..40) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    const app_r = Host.region(tester.ctx, tabId(.appearance)) orelse return error.MissingAppearance;
    const ag_r = Host.region(tester.ctx, tabId(.agents)) orelse return error.MissingAgents;

    // Press active Appearance tab and drag down to Agents -> previews without switching mid-drag.
    try tester.mouseDown(app_r.x + app_r.w / 2, app_r.y + app_r.h / 2);
    try tester.advance(16);
    try tester.moveMouse(ag_r.x + ag_r.w / 2, ag_r.y + ag_r.h / 2);
    try tester.advance(32);
    try t.expectEqual(m.SettingsTab.appearance, host.state.tab);

    // Releasing commits once and puts the selection at rest immediately.
    try tester.mouseUp(ag_r.x + ag_r.w / 2, ag_r.y + ag_r.h / 2);
    try tester.advance(16);
    try t.expectEqual(m.SettingsTab.agents, host.state.tab);
    try t.expect(!ui.liquid.inFlight(tester.ctx, m.id("settings.rail.pill")));
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
}

test "agenticFS switch is global, clickable with no project and absent for a legacy daemon" {
    const t = std.testing;
    const Host = struct {
        state: m.SettingsState,
        clicks: usize = 0,
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            for (try paintSettingsModal(c, view, &self.state)) |action| switch (action) {
                .set_agenticfs => |change| {
                    const previous = self.state.data.agenticfs.?;
                    try t.expectEqual(previous.revision, change.revision);
                    try t.expect(previous.enabled != change.enabled);
                    self.clicks += 1;
                    self.state.data.agenticfs = .{ .enabled = change.enabled, .revision = previous.revision + 1 };
                },
                .project_update => return error.UnexpectedProjectMutation,
                else => {},
            };
        }
        fn region(c: *w.UiContext) ?w.Rect {
            for (c.layout.regions.items) |reg| if (reg.id == m.id("storage.agenticfs")) return reg.rect;
            return null;
        }
    };
    for ([_][2]u32{ .{ 740, 560 }, .{ 1180, 820 } }) |size| {
        const tester = try ui.tester.Tester.init(t.allocator, size[0], size[1], false);
        defer tester.deinit();
        tester.ctx.scheduler.reduce_motion = true;
        var host = Host{ .state = m.SettingsState.init(t.allocator) };
        defer host.state.deinit();
        host.state.data.connected = true;
        host.state.show(.data_storage);
        tester.setView(Host.draw, &host);
        try tester.frame();
        try t.expect(Host.region(tester.ctx) == null);
        host.state.data.agenticfs = .{};
        try t.expect(host.state.data.agenticfs.?.enabled);
        for ([_]bool{ false, true }) |enabled| {
            try tester.frame();
            const r = Host.region(tester.ctx) orelse return error.MissingAgenticFSSwitch;
            try t.expect(r.x >= 0 and r.y >= 0 and r.right() <= @as(f32, @floatFromInt(size[0])) and r.bottom() <= @as(f32, @floatFromInt(size[1])));
            try tester.click(r.x + r.w / 2, r.y + r.h / 2);
            try tester.frame();
            try t.expectEqual(enabled, host.state.data.agenticfs.?.enabled);
        }
        try t.expectEqual(2, host.clicks);
    }
}
