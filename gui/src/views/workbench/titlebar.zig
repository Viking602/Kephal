const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const Editor = b.core.editor_core.EditorCore;
pub const height = 40;

pub const State = struct {
    buttons: [32]b.R = undefined,
    count: usize = 0,
    branch_open: bool = false,
    branch_rect: b.R = .{},
    branch_search: Editor,

    pub fn init(a: std.mem.Allocator) !State {
        return .{ .branch_search = try Editor.init(a, .{ .multiline = false }) };
    }
    pub fn deinit(s: *State) void {
        s.branch_search.deinit();
    }
    fn hit(s: *State, r: b.R) b.R {
        if (s.count < s.buttons.len) {
            s.buttons[s.count] = r;
            s.count += 1;
        }
        return r;
    }
};

fn maximized(c: *b.C) bool {
    if (c.window) |window| return window.isMaximized();
    return false;
}

fn topbarSoftPillColors(p: b.ui.theme.Palette) struct { bg: w.Color, hov: w.Color, proj_bd: w.Color } {
    if (p.dark) {
        return .{
            .bg = b.ui.theme.rgba(255, 255, 255, 0.08),
            .hov = b.ui.theme.rgba(255, 255, 255, 0.13),
            .proj_bd = b.ui.theme.rgba(255, 255, 255, 0.16),
        };
    }
    if (p.preset == .graphite) {
        return .{
            .bg = b.ui.theme.rgba(255, 255, 255, 0.36),
            .hov = b.ui.theme.rgba(255, 255, 255, 0.58),
            .proj_bd = b.ui.theme.rgba(255, 255, 255, 0.62),
        };
    }
    return .{
        .bg = b.ui.theme.rgba(255, 255, 255, 0.44),
        .hov = b.ui.theme.rgba(255, 255, 255, 0.68),
        .proj_bd = b.ui.theme.rgba(255, 255, 255, 0.70),
    };
}

fn glassChoiceTrackColors(p: b.ui.theme.Palette) struct { bg: w.Color, rim: w.Color } {
    if (p.glass_level <= 0.005) {
        return .{ .bg = p.surface_pressed, .rim = p.border };
    }
    if (p.dark) {
        return .{
            .bg = b.ui.theme.rgba(255, 255, 255, 0.075),
            .rim = b.ui.theme.rgba(255, 255, 255, 0.12),
        };
    }
    return switch (p.preset) {
        .spring_missive => .{
            .bg = b.ui.theme.rgba(68, 62, 50, 0.085),
            .rim = b.ui.theme.rgba(255, 255, 255, 0.62),
        },
        .nebula => .{
            .bg = b.ui.theme.rgba(48, 36, 108, 0.075),
            .rim = b.ui.theme.rgba(255, 255, 255, 0.62),
        },
        .graphite => .{
            .bg = b.ui.theme.rgba(22, 26, 34, 0.072),
            .rim = b.ui.theme.rgba(255, 255, 255, 0.50),
        },
    };
}

fn monoTextWidth(c: *b.C, label: []const u8, px: f32, weight: w.FontWeight) !f32 {
    var line = try c.text.layoutLines(c.temp(), label, .{ .px = px * c.scale, .weight = weight, .mono = true }, 0, .none, false);
    defer line.deinit();
    return @ceil(line.metrics.width / c.scale);
}

fn paintBrand(c: *b.C, x: f32, bar: b.R) !f32 {
    var line = try c.text.layoutLines(c.temp(), "Kephal", .{ .px = 14 * c.scale, .weight = b.weight(660) }, 0, .none, false);
    defer line.deinit();
    for (line.cells.items, 0..) |*cell, i| cell.x -= 0.2 * c.scale * b.num(i);
    try line.emitGlyphs(c.scene, x * c.scale, (bar.y + bar.h / 2) * c.scale - line.line_height / 2, c.palette.text);
    return line.metrics.width / c.scale - 1;
}

fn projectChip(f: *b.Frame, r: b.R, label: []const u8, named: bool) !bool {
    const c = f.c;
    const soft = topbarSoftPillColors(c.palette);
    const v: w.Interaction = if (named) .{} else try c.control(b.id("project.picker"), f.s.chrome.hit(r), true);
    const fill: w.Color = if (named) @splat(0) else if (v.hovered) soft.hov else soft.bg;
    const bd: w.Color = if (named) soft.proj_bd else if (v.focused and c.focus_visible) c.palette.focus else if (v.hovered) c.palette.border else @splat(0);
    try c.border(r, 13, fill, bd, 1);
    const side: f32 = if (named) 12 else 12.5;
    try c.icon(if (named) .folder else .folder_plus, rect(r.x + 10, r.y + (r.h - side) / 2, side, side), c.palette.text_muted);
    const offset = 10 + side + 5.5;
    try c.labelWeight(rect(r.x + offset, r.y, @max(0, r.w - offset - 10), r.h), label, 12, b.weight(560), c.palette.text, false);
    return v.clicked;
}

fn branchChip(f: *b.Frame, r: b.R, label: []const u8, open: bool) !bool {
    const c = f.c;
    const v = try c.control(b.id("branch.picker"), f.s.chrome.hit(r), true);
    const soft = topbarSoftPillColors(c.palette);
    const highlighted = v.hovered or open;
    const fill = if (highlighted) soft.hov else soft.bg;
    const bd: w.Color = if (v.focused and c.focus_visible)
        c.palette.focus
    else if (highlighted)
        c.palette.border
    else
        .{ 0, 0, 0, 0 };
    try c.border(r, 13, fill, bd, 1);
    try c.icon(.git_branch, rect(r.x + 10, r.y + (r.h - 12) / 2, 12, 12), c.palette.text_muted);
    const trail: f32 = if (r.w >= 54) 22 else 8;
    try c.labelStyled(rect(r.x + 27.5, r.y, @max(0, r.w - 27.5 - trail), r.h), label, .{
        .px = 11.5,
        .weight = .medium,
        .mono = true,
        .color = c.palette.text,
    });
    if (r.w >= 54) try c.icon(.chevron_down, rect(r.right() - 19, r.y + (r.h - 10.5) / 2, 10.5, 10.5), c.palette.icon_muted);
    return v.clicked;
}

fn dockToggleButton(c: *b.C, key: u64, r: b.R, icon: w.IconId, active: bool, tip: []const u8) !w.Interaction {
    const v = try c.control(key, r, true);
    const soft = topbarSoftPillColors(c.palette);
    if (active or v.hovered) try c.box(r, 8, soft.bg);
    if (v.focused and c.focus_visible) try c.border(r, 8, .{ 0, 0, 0, 0 }, c.palette.focus, 1.5);
    const fg = if (active or v.hovered) c.palette.text else c.palette.text_muted;
    try c.icon(icon, rect(r.x + (r.w - 15) / 2, r.y + (r.h - 15) / 2, 15, 15), fg);
    if (v.hovered and !v.focused and tip.len > 0) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, r, tip) else c.scheduleWake(0.5 - elapsed);
    }
    return v;
}

fn badgeToneColor(pal: b.ui.theme.Palette, tone: []const u8) w.Color {
    if (std.ascii.eqlIgnoreCase(tone, "success") or std.ascii.eqlIgnoreCase(tone, "ok")) return pal.ok_text;
    if (std.ascii.eqlIgnoreCase(tone, "warning") or std.ascii.eqlIgnoreCase(tone, "warn")) return pal.wait_accent;
    if (std.ascii.eqlIgnoreCase(tone, "danger") or std.ascii.eqlIgnoreCase(tone, "error")) return pal.fail_accent;
    if (std.ascii.eqlIgnoreCase(tone, "info")) return pal.info;
    if (std.ascii.eqlIgnoreCase(tone, "accent")) return pal.accent;
    return pal.text_muted;
}

fn paintBackendRestartIcon(f: *b.Frame, edge: *f32, min_x: f32, bar_y: f32) !void {
    const daemon = if (f.store.daemon) |d| d.value else b.p.ConnectInfo{};
    if (!(f.store.connected and f.store.outdated_version and b.same(daemon.Backend, "kephal"))) return;
    if (edge.* - 26 - 6 < min_x) return;

    const c = f.c;
    const s = f.s;
    const p = c.palette;
    const idle = daemon.ActiveJobs == 0 and daemon.ActiveRuns == 0 and daemon.ActiveDAGRuns == 0 and f.store.active_runs.len == 0;
    const r = s.chrome.hit(rect(edge.* - 26, bar_y + 7, 26, 26));
    const key = if (idle) b.id("restart") else b.id("restart.busy");
    const v = try c.control(key, r, idle);
    const hovered = v.hovered or c.hovered == key;
    const ink = p.warning;
    const bg = if (idle)
        b.ui.theme.withAlpha(ink, if (hovered) 0.20 else 0.11)
    else
        b.ui.theme.withAlpha(p.surface, if (p.dark) 0.55 else 0.72);
    const rim = if (idle)
        b.ui.theme.withAlpha(ink, if (hovered) 0.48 else 0.30)
    else
        p.border_subtle;
    try c.border(r, 8, bg, rim, 1);
    if (v.focused and c.focus_visible) try c.border(r, 8, .{ 0, 0, 0, 0 }, p.focus, 1.5);
    try c.icon(.refresh_cw, rect(r.x + (r.w - 14) / 2, r.y + (r.h - 14) / 2, 14, 14), if (idle) ink else p.text_muted);

    // Compact amber notification dot at the top-right corner of the icon button.
    const dot_r = rect(r.right() - 6.5, r.y + 3, 5.5, 5.5);
    try c.box(dot_r.inset(.all(-1)), 3.75, if (p.dark) p.panel_opaque else p.surface_raised);
    try c.box(dot_r, 2.75, ink);

    if (hovered and !v.focused) {
        const tip = if (idle)
            s.tr("Newer backend available · Click to restart", "有新版本后端可用 · 点击重启后端")
        else
            s.tr("Newer backend available · Restart after active tasks finish", "有新版本后端可用 · 当前任务结束后可重启");
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.35) try w.tooltip(c, r, tip) else c.scheduleWake(0.35 - elapsed);
    }
    if (v.clicked and idle) try f.emit(.restart_daemon);
    edge.* = r.x - 6;
}

fn paintUpdaterPill(f: *b.Frame, edge: *f32, min_x: f32, bar_y: f32) !void {
    const upd = f.s.update_state orelse return;
    const job = upd.job;
    const downloading = b.same(job.status, "downloading") or b.same(job.status, "verifying") or b.same(job.status, "installing");
    const ready = job.can_restart or b.same(job.status, "ready") or b.same(job.status, "restarting");
    const failed = b.same(job.status, "error") or b.same(job.status, "failed");
    const available = upd.check.update_available;
    if (!downloading and !ready and !failed and !available) return;

    const c = f.c;
    const s = f.s;
    const p = c.palette;
    const pct: u32 = @intFromFloat(std.math.clamp(@round(job.progress * 100.0), 0, 100));
    const label = if (downloading)
        try std.fmt.allocPrint(c.temp(), "{s} {d}%", .{ s.tr("Updating", "更新中"), pct })
    else if (ready)
        s.tr("Update ready", "更新就绪")
    else if (failed)
        s.tr("Update failed", "更新失败")
    else if (upd.check.latest) |rel| blk: {
        const ver = b.fallback(rel.version, rel.tag_name);
        break :blk if (ver.len > 0) try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ s.tr("Update", "更新"), ver }) else s.tr("Update available", "有新版本");
    } else s.tr("Update available", "有新版本");

    const width = @min(156, 30 + try b.textWidth(c, label, 11.5, .semibold));
    if (edge.* - width - 6 < min_x) return;
    const r = s.chrome.hit(rect(edge.* - width, bar_y + 7, width, 26));
    const hit = try c.control(b.id("updater.pill"), r, true);
    const ink = if (ready) p.ok_text else if (failed) p.fail_accent else p.accent;
    const bg = if (hit.hovered) b.ui.theme.withAlpha(ink, 0.22) else b.ui.theme.withAlpha(ink, 0.13);
    try c.border(r, 13, bg, b.ui.theme.withAlpha(ink, 0.36), 1);
    if (downloading and job.progress > 0.01) {
        const fill_w = @max(6, (r.w - 2) * @as(f32, @floatCast(std.math.clamp(job.progress, 0, 1))));
        try c.box(rect(r.x + 1, r.y + 1, fill_w, r.h - 2), 12, b.ui.theme.withAlpha(ink, 0.20));
    }
    const icon: w.IconId = if (ready) .refresh_cw else if (failed) .alert_triangle else .download;
    try c.icon(icon, rect(r.x + 8, r.y + 6.5, 13, 13), ink);
    try c.labelWeight(rect(r.x + 24, r.y, @max(0, r.w - 30), r.h), label, 11.5, .semibold, ink, false);
    if (hit.clicked) try f.emit(.open_updater);
    edge.* = r.x - 6;
}

fn paintPluginBadges(f: *b.Frame, edge: *f32, min_x: f32, bar_y: f32) !void {
    const c = f.c;
    const s = f.s;
    for (s.plugin_badges, 0..) |badge, i| {
        const text = if (badge.label.len > 0 and badge.value.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ badge.label, badge.value })
        else
            b.fallback(badge.label, badge.value);
        if (text.len == 0) continue;
        const width = @min(136, 24 + try b.textWidth(c, text, 11.5, .medium));
        if (edge.* - width - 6 < min_x) break;
        const r = s.chrome.hit(rect(edge.* - width, bar_y + 8, width, 24));
        const key = w.childId(b.id("plugin.badge"), i);
        const clickable = badge.command.len > 0;
        const hit = try c.control(key, r, clickable);
        const ink = badgeToneColor(c.palette, badge.tone);
        try c.border(r, 12, if (hit.hovered and clickable) c.palette.surface_hover else c.palette.surface, if (hit.focused) c.palette.focus else c.palette.border_subtle, 1);
        try c.box(rect(r.x + 8, r.y + 9, 6, 6), 3, ink);
        try c.labelWeight(rect(r.x + 18, r.y, @max(0, r.w - 24), r.h), text, 11.5, .medium, c.palette.text, false);
        if (hit.hovered and badge.tooltip.len > 0) {
            const elapsed = c.now - c.hover_since;
            if (elapsed >= 0.4) try w.tooltip(c, r, badge.tooltip) else c.scheduleWake(0.4 - elapsed);
        }
        if (hit.clicked and clickable) {
            try f.emit(.{ .invoke_plugin_command = .{ .plugin_id = badge.plugin_id, .command = badge.command } });
        }
        edge.* = r.x - 6;
    }
}

fn branchPopoverContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const p = c.palette;
    var y = r.y + 8;

    const search_res = try b.searchField(c, b.id("branch.search"), rect(r.x + 8, y, r.w - 16, 30), &s.chrome.branch_search, s.tr("Filter or create branch…", "搜索或新建分支…"), false);
    y += 36;

    const query = std.mem.trim(u8, s.chrome.branch_search.text(), " \t\r\n");
    const current_branch = b.fallback(f.thread.Branch, f.project.Branch);

    if (s.branches_error.len > 0) {
        const er = rect(r.x + 8, y, r.w - 16, 26);
        try c.box(er, 7, p.danger_surface);
        try c.label(er.inset(.symmetric(8, 0)), s.branches_error, 11.5, p.fail_accent, false);
        y += 30;
    }

    if (s.branches_loading and s.branches.len == 0) {
        try b.live_shimmer.paintSpinningLoader(f, rect(r.x + 14, y + 6, 14, 14), p.accent, s.chrome.branch_open and f.store.connected);
        try c.label(rect(r.x + 34, y, r.w - 44, 26), s.tr("Loading branches…", "正在加载分支…"), 12, p.text_subtle, false);
        return;
    }

    var local_exact = false;
    var local_list: std.ArrayList(usize) = .empty;
    var remote_list: std.ArrayList(usize) = .empty;
    for (s.branches, 0..) |br, idx| {
        if (!br.remote and b.same(br.name, query)) local_exact = true;
        if (query.len > 0 and !b.contains(br.name, query)) continue;
        if (br.remote) try remote_list.append(c.temp(), idx) else try local_list.append(c.temp(), idx);
    }

    const can_create = query.len > 0 and !local_exact and std.mem.indexOfAny(u8, query, " \t\r\n") == null;
    if (search_res.submitted and can_create) {
        s.chrome.branch_open = false;
        try f.emit(.{ .create_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = try c.temp().dupe(u8, query) } });
        return;
    }

    const footer_reserve: f32 = if (can_create) 42 else 8;
    const list_bottom = r.bottom() - footer_reserve;

    for (local_list.items) |bi| {
        if (y + 30 > list_bottom) break;
        const br = s.branches[bi];
        const is_cur = br.current or b.same(br.name, current_branch);
        const other_wt = !br.remote and br.worktree.len > 0 and !is_cur;
        const row_r = rect(r.x + 6, y, r.w - 12, 28);
        const hit = try c.control(w.childId(b.id("branch.opt"), bi), row_r, !other_wt);
        if (is_cur) try c.box(row_r, 7, p.sidebar_row_selected) else if (hit.hovered and !other_wt) try c.box(row_r, 7, p.surface_hover);
        try c.icon(.git_branch, rect(row_r.x + 8, row_r.y + 7, 13, 13), if (is_cur) p.accent else p.icon_muted);
        const tag_w: f32 = if (other_wt) 84 else if (is_cur) 22 else 6;
        try c.labelStyled(rect(row_r.x + 26, row_r.y, @max(0, row_r.w - 28 - tag_w), row_r.h), br.name, .{
            .px = 12,
            .mono = true,
            .weight = if (is_cur) .semibold else .regular,
            .color = if (other_wt) p.text_subtle else p.text,
        });
        if (other_wt) {
            try c.labelStyled(rect(row_r.right() - 82, row_r.y, 76, row_r.h), s.tr("Other worktree", "其他工作树"), .{ .px = 10, .align_x = .right, .color = p.text_subtle });
        } else if (is_cur) {
            try c.icon(.check, rect(row_r.right() - 20, row_r.y + 7, 13, 13), p.accent);
        }
        if (hit.clicked and !other_wt) {
            s.chrome.branch_open = false;
            if (!is_cur) try f.emit(.{ .checkout_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = br.name, .remote = false } });
            c.requestFrame();
            return;
        }
        y += 30;
    }

    if (remote_list.items.len > 0 and y + 48 <= list_bottom) {
        try c.labelWeight(rect(r.x + 12, y + 2, r.w - 24, 18), s.tr("Remote branches", "远程分支"), 10.5, .semibold, p.text_subtle, false);
        y += 20;
        for (remote_list.items) |bi| {
            if (y + 30 > list_bottom) break;
            const br = s.branches[bi];
            const row_r = rect(r.x + 6, y, r.w - 12, 28);
            const hit = try c.control(w.childId(b.id("branch.opt"), bi), row_r, true);
            if (hit.hovered) try c.box(row_r, 7, p.surface_hover);
            try c.icon(.git_branch, rect(row_r.x + 8, row_r.y + 7, 13, 13), p.icon_muted);
            try c.labelStyled(rect(row_r.x + 26, row_r.y, @max(0, row_r.w - 34), row_r.h), br.name, .{ .px = 12, .mono = true, .color = p.text_muted });
            if (hit.clicked) {
                s.chrome.branch_open = false;
                try f.emit(.{ .checkout_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = br.name, .remote = true } });
                c.requestFrame();
                return;
            }
            y += 30;
        }
    }

    if (local_list.items.len == 0 and remote_list.items.len == 0 and !can_create) {
        try c.label(rect(r.x + 12, y + 6, r.w - 24, 24), s.tr("No matching branches", "无匹配分支"), 12, p.text_subtle, true);
    }

    if (can_create) {
        const cr = rect(r.x + 8, r.bottom() - 36, r.w - 16, 28);
        const hit = try c.control(b.id("branch.create"), cr, true);
        try c.border(cr, 8, if (hit.hovered) b.ui.theme.withAlpha(p.accent, 0.20) else p.accent_surface, b.ui.theme.withAlpha(p.accent, 0.35), 1);
        try c.icon(.plus, rect(cr.x + 8, cr.y + 7, 14, 14), p.accent);
        const clbl = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ s.tr("Create & switch", "新建并切换"), query });
        try c.labelWeight(rect(cr.x + 26, cr.y, @max(0, cr.w - 32), cr.h), clbl, 12, .semibold, p.accent, false);
        if (hit.clicked) {
            s.chrome.branch_open = false;
            try f.emit(.{ .create_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = try c.temp().dupe(u8, query) } });
            c.requestFrame();
        }
    }
}

pub fn paintOverlays(f: *b.Frame) !void {
    const s = f.s;
    _ = try w.popover(f.c, b.id("branch.pop"), s.chrome.branch_rect, .{ .w = 286, .h = 310 }, &s.chrome.branch_open, branchPopoverContent);
}

fn workspaceTarget(f: *b.Frame) bool {
    return f.s.mode == .chat and (f.thread.ID.len != 0 or (f.s.cli_mode and f.project.ID.len != 0 and f.project.Path.len != 0));
}

pub fn paint(f: *b.Frame, view: b.R) !f32 {
    const c = f.c;
    const s = f.s;
    const insets = if (c.window) |window| window.titlebarInsets() else b.ui.platform.TitlebarInsets{};
    const insets_h: f32 = if (@hasField(@TypeOf(insets), "height")) insets.height else 0;
    const bar_h: f32 = if (insets.left > 0 and insets_h > 0 and insets_h < height) insets_h else height;
    const side_margin: f32 = if (insets.left > 0 and insets_h > 0 and insets_h < height) 0 else 10;
    const top_margin: f32 = if (insets.left > 0 and insets_h > 0)
        (if (insets_h < height) @as(f32, 0) else @max(2, (insets_h - height) / 2))
    else
        10;
    const bar = rect(view.x + side_margin, view.y + top_margin, @max(0, view.w - 2 * side_margin), bar_h);
    s.chrome.count = 0;
    try b.ui.glass.paintIslandGlass(c, bar, 14, .toolbar);

    var edge = if (!insets.native_window_controls)
        bar.right() - 6
    else if (insets.right > 0)
        @min(bar.right() - 12, view.right() - insets.right - 8)
    else
        bar.right() - 12;

    if (!insets.native_window_controls) {
        const cap_y = bar.y + (bar.h - 28) / 2;
        inline for (.{ .{ "close", .x }, .{ "maximize", .maximize }, .{ "minimize", .minimize } }) |spec| {
            edge -= 32;
            const is_close = comptime b.same(spec[0], "close");
            const icon: w.IconId = if (comptime b.same(spec[0], "maximize")) (if (maximized(c)) .restore else .maximize) else spec[1];
            const tip = switch (icon) {
                .maximize => s.tr("Maximize", "最大化"),
                .restore => s.tr("Restore", "还原"),
                .minimize => s.tr("Minimize", "最小化"),
                else => s.tr("Close", "关闭"),
            };
            const btn_rect = s.chrome.hit(rect(edge, cap_y, 32, 28));
            const v = try c.control(b.id(spec[0]), btn_rect, true);
            if (is_close) {
                const hover_bg = if (v.pressed) b.ui.theme.withAlpha(b.ui.theme.hex(0xC42B1C), 0.84) else if (v.hovered) b.ui.theme.hex(0xC42B1C) else b.ui.theme.Color{ 0, 0, 0, 0 };
                if (hover_bg[3] > 0) try c.box(btn_rect, 8, hover_bg);
                if (v.focused and c.focus_visible) try c.border(btn_rect, 8, hover_bg, c.palette.focus, 1.5);
                const fg = if (v.hovered or v.pressed) b.ui.theme.Color{ 1, 1, 1, 1 } else c.palette.text_muted;
                try c.icon(.x, rect(btn_rect.x + 10, btn_rect.y + 8, 12, 12), fg);
                if (v.hovered and !v.pressed) {
                    const elapsed = c.now - c.hover_since;
                    if (elapsed >= 0.5) try w.tooltip(c, btn_rect, tip) else c.scheduleWake(0.5 - elapsed);
                }
                if (v.clicked) try f.emit(.close);
            } else {
                const hov_bg = if (c.palette.dark) b.ui.theme.rgba(255, 255, 255, 0.11) else b.ui.theme.rgba(20, 24, 34, 0.075);
                const prs_bg = if (c.palette.dark) b.ui.theme.rgba(255, 255, 255, 0.17) else b.ui.theme.rgba(20, 24, 34, 0.13);
                const bg = if (v.pressed) prs_bg else if (v.hovered) hov_bg else b.ui.theme.Color{ 0, 0, 0, 0 };
                if (bg[3] > 0) try c.box(btn_rect, 8, bg);
                if (v.focused and c.focus_visible) try c.border(btn_rect, 8, bg, c.palette.focus, 1.5);
                const fg = if (v.hovered or v.pressed) c.palette.text else c.palette.text_muted;
                try c.icon(icon, rect(btn_rect.x + 10, btn_rect.y + 8, 12, 12), fg);
                if (v.hovered and !v.pressed) {
                    const elapsed = c.now - c.hover_since;
                    if (elapsed >= 0.5) try w.tooltip(c, btn_rect, tip) else c.scheduleWake(0.5 - elapsed);
                }
                if (v.clicked) try f.emit(@unionInit(b.WorkbenchAction, spec[0], {}));
            }
            edge -= 2;
        }
        // Leading 1×14px vertical divider before Windows caption controls
        edge -= 5;
        try c.box(rect(edge, bar.y + (bar.h - 14) / 2, 1, 14), 0, b.ui.theme.withAlpha(c.palette.border_strong, 0.36));
        edge -= 8;
    }

    {
        const slot = rect(edge - 56, bar.y + (bar.h - 28) / 2, 56, 28);
        const show_right = workspaceTarget(f);
        if (f.thread.ID.len != 0 and s.mode == .chat and !s.cli_mode) {
            const drawer_r = s.chrome.hit(rect(if (show_right) slot.x else slot.right() - 26, slot.y + 1, 26, 26));
            if ((try dockToggleButton(c, b.id("drawer.toggle"), drawer_r, .panel_bottom, s.drawer_open, s.tr("Terminal drawer", "终端抽屉"))).clicked) try f.emit(.toggle_drawer);
        }
        if (show_right) {
            const ws_r = s.chrome.hit(rect(slot.right() - 26, slot.y + 1, 26, 26));
            if ((try dockToggleButton(c, b.id("workspace.toggle"), ws_r, .panel_right, s.workspace_open, s.tr("Workspace", "工作区"))).clicked) try f.emit(.toggle_workspace_pane);
        }
        edge = slot.x - 8;
    }

    if (view.w >= 960) {
        s.quota_rect = try b.quota_popover.headerPill(f, edge, bar.y + (bar.h - 28) / 2);
        _ = s.chrome.hit(s.quota_rect);
        edge = s.quota_rect.x - 8;
    } else {
        s.quota_open = false;
    }

    if (bar.w >= 280) {
        const pad_x: f32 = 2.5;
        const gap: f32 = 2.0;
        const seg_h: f32 = 23.0;
        const segment: f32 = if (s.language == .en) 66 else 48;
        const track_w = 2 * segment + 2 * pad_x + gap;
        const track = s.chrome.hit(rect(edge - track_w, bar.y + (bar.h - 28) / 2, track_w, 28));
        edge = track.x - 8;
        const trk = glassChoiceTrackColors(c.palette);
        try c.border(track, 14, trk.bg, trk.rim, 1);

        const tile_y = track.y + (track.h - seg_h) / 2;
        const tiles = [2]b.R{
            rect(track.x + pad_x, tile_y, segment, seg_h),
            rect(track.x + pad_x + segment + gap, tile_y, segment, seg_h),
        };
        const target_tile = tiles[@intFromBool(s.cli_mode)];
        var pill_r = try c.elasticPillFor(b.id("cli.slide"), @intFromBool(s.cli_mode), rect(target_tile.x - track.x, target_tile.y - track.y, target_tile.w, target_tile.h), true, 0.08, c.focus_visible);
        pill_r.x += track.x;
        pill_r.y += track.y;
        const in_base = s.mode == .chat;
        const thumb_alpha = try c.tween(b.id("cli.slide.alpha"), if (in_base) 1.0 else 0.42, 0.16, .softEase);
        if (thumb_alpha > 0.01) {
            try b.ui.glass.paintLiquidActivePill(c, pill_r, pill_r.h * 0.5, thumb_alpha);
        }

        var cli_live = false;
        var cli_ink = c.palette.success;
        for (s.cli_tabs) |tab| if (tab.live and !tab.exited) {
            cli_live = true;
            if (tab.program_status_color) |color| cli_ink = color;
        };
        const dot_p = try c.tween(b.id("cli.live_dot"), if (!s.cli_mode and cli_live) 1.0 else 0.0, 0.20, .softEase);

        const labels = [_][]const u8{ s.tr("Desktop", "桌面"), s.tr("Terminal", "终端") };
        for (labels, tiles, 0..) |label, tile, i| {
            const v = try c.control(w.childId(b.id("cli.switch"), i), tile, true);
            const active = in_base and (s.cli_mode == (i == 1));
            const weight: w.FontWeight = if (active) b.weight(640) else b.weight(520);
            const ink = if (active or v.hovered or v.focused) c.palette.text else c.palette.text_muted;
            if (i == 1 and dot_p > 0.01) {
                const lw = try b.textWidth(c, label, 11.5, weight);
                const dot_sz: f32 = 5.5;
                const dot_gap: f32 = 4.0;
                const lead = (dot_sz + dot_gap) * dot_p;
                const total = @min(tile.w - 4, lead + lw);
                const start_x = tile.x + (tile.w - total) / 2;
                const dot_r = rect(start_x, tile.y + (tile.h - dot_sz) / 2, dot_sz, dot_sz);
                const dot_first = c.scene.items.items.len;
                const dot_clip = c.scene.clips.items.len;
                try c.box(dot_r, dot_sz / 2, cli_ink);
                const sc = 0.6 + 0.4 * dot_p;
                c.scene.applyPoseAndOpacity(dot_first, dot_clip, 0, 0, sc, sc, (dot_r.x + dot_sz / 2) * c.scale, (dot_r.y + dot_sz / 2) * c.scale, dot_p);
                try c.labelWeight(rect(start_x + lead, tile.y, @max(0, tile.right() - (start_x + lead) - 2), tile.h), label, 11.5, weight, ink, false);
            } else {
                try c.labelWeight(tile, label, 11.5, weight, ink, true);
            }
            if (v.clicked) try f.emit(.{ .set_cli_mode = i == 1 });
        }
    }

    var x = if (insets.left > 0) @max(bar.x + 14, view.x + insets.left + 12) else bar.x + 14;
    if (s.side.mode == .hidden and edge - x >= 28) {
        const toggle = s.chrome.hit(rect(x, bar.y + (bar.h - 28) / 2, 28, 28));
        if ((try w.iconButton(c, b.id("sidebar.toggle"), toggle, .panel_left, .{ .tooltip = s.tr("Show sidebar", "展开侧栏") })).clicked) s.side.mode = .expanded;
        x += 34;
    }
    if (edge - x >= 34) try c.kephalMark(rect(x, bar.y + (bar.h - 17) / 2, 34, 17));
    x += 34 + 8;
    if (edge - x >= 50) x += try paintBrand(c, x, bar);
    x += 8;
    const project_name = std.mem.trim(u8, f.project.Name, " \t\r\n");
    const branch_name = std.mem.trim(u8, if (s.mode == .chat) b.fallback(f.thread.Branch, f.project.Branch) else f.project.Branch, " \t\r\n");
    const has_section = project_name.len != 0 or branch_name.len != 0 or s.mode != .chat;
    if (has_section and edge - x >= 62) {
        try c.box(rect(x + 1, bar.y + (bar.h - 13) / 2, 1, 13), 0, b.ui.theme.withAlpha(c.palette.border_strong, 0.42));
        x += 11;
        const named = project_name.len != 0;
        const name = if (named) project_name else s.tr("Open project", "打开项目");
        const label_cap: f32 = if (view.w < 920) 112 else 168;
        const width = @min(edge - x, (if (named) @as(f32, 37.5) else 38) + @min(label_cap, try b.textWidth(c, name, 12, b.weight(560))));
        if (try projectChip(f, rect(x, bar.y + (bar.h - 26) / 2, width, 26), name, named)) try f.emit(.open_project_picker);
        x += width + 8;
        if (branch_name.len > 0 and edge - x >= 58) {
            const shown = branch_name;
            const branch_cap: f32 = if (view.w < 920) 92 else 148;
            const bw = @min(edge - x, 50 + @min(branch_cap, try monoTextWidth(c, shown, 11.5, .medium)));
            const br_rect = rect(x, bar.y + (bar.h - 26) / 2, bw, 26);
            s.chrome.branch_rect = br_rect;
            if (try branchChip(f, br_rect, shown, s.chrome.branch_open)) {
                s.chrome.branch_open = !s.chrome.branch_open;
                if (s.chrome.branch_open) {
                    try s.chrome.branch_search.setText("");
                    try f.emit(.{ .refresh_branches = .{ .thread_id = f.thread.ID, .project_id = f.project.ID } });
                }
                c.requestFrame();
            }
            x += bw + 8;
        } else {
            s.chrome.branch_open = false;
        }
    } else s.chrome.branch_open = false;

    // Render compact outdated-backend icon alert, App Updater pill, and Plugin Badges inside the titlebar.
    try paintBackendRestartIcon(f, &edge, x + 8, bar.y);
    try paintUpdaterPill(f, &edge, x + 8, bar.y);
    if (view.w >= 1060) try paintPluginBadges(f, &edge, x + 8, bar.y);

    return bar.bottom();
}
