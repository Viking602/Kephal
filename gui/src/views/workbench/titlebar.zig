const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const Editor = b.core.editor_core.EditorCore;
pub const height = 40;

pub const State = struct {
    buttons: [32]b.R = undefined,
    count: usize = 0,
    maximize_rect: ?b.R = null,
    branch_open: bool = false,
    branch_rect: b.R = .{},
    branch_search: Editor,
    branch_scroll: f32 = 0,

    pub fn init(a: std.mem.Allocator) !State {
        return .{ .branch_search = try Editor.init(a, .{ .multiline = false }) };
    }
    pub fn deinit(s: *State) void {
        s.branch_search.deinit();
    }
    pub fn hit(s: *State, r: b.R) b.R {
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

fn monoTextWidth(c: *b.C, label: []const u8, px: f32, weight: w.FontWeight) !f32 {
    if (label.len == 0) return 0;
    const m = try c.text.measure(label, .{ .px = px * c.scale, .weight = weight, .mono = true }, 0);
    return @ceil(m.width / c.scale);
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
    const v: w.Interaction = if (named) .{} else try c.control(b.id("project.picker"), f.s.chrome.hit(r), true);
    const press = try w.ButtonPress.begin(c, b.id("project.picker"), v);
    defer press.apply(c, r);
    if (!named) press.trackPointer(c, r);
    try b.ui.glass.paintSoftCapsule(
        c,
        r,
        !named and v.hovered,
        !named and v.pressed,
        v.focused,
        false,
        false,
        if (named) 0 else press.hover,
        if (named) 0 else press.lean(c, r),
        if (named) 0 else std.math.clamp(press.amount, 0, 1),
        if (named) .{} else press.light,
    );
    const side: f32 = if (named) 12.5 else 13;
    const gap: f32 = 5.5;
    const pad_x: f32 = 10;
    const inner = r.inset(.symmetric(@min(pad_x, r.w * 0.25), 0));
    const avail_w = @max(0, inner.w - side - gap);
    const tw = @min(avail_w, try b.textWidth(c, label, 12, b.weight(560)));
    const content_w = side + gap + tw;
    const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
    const chip_icon: w.IconId = if (!named) .folder_plus else if (f.project.isWorkspace()) .layers else .folder;
    const icon_col = if (named and f.project.isWorkspace()) c.palette.accent else c.palette.text_muted;
    try c.icon(chip_icon, rect(start_x, r.y + (r.h - side) / 2, side, side), icon_col);
    try c.labelWeight(rect(start_x + side + gap, r.y, @min(avail_w, tw + 1), r.h), label, 12, b.weight(560), c.palette.text, false);
    return v.clicked;
}

fn branchChip(f: *b.Frame, r: b.R, label: []const u8, open: bool) !bool {
    const c = f.c;
    const s = f.s;
    const v = try c.control(b.id("branch.picker"), s.chrome.hit(r), true);
    const press = try w.ButtonPress.begin(c, b.id("branch.picker"), v);
    press.trackPointer(c, r);
    try b.ui.glass.paintSoftCapsule(c, r, v.hovered, v.pressed, v.focused, false, open, press.hover, press.lean(c, r), std.math.clamp(press.amount, 0, 1), press.light);
    const pad_x: f32 = 10;
    const inner = r.inset(.symmetric(@min(pad_x, r.w * 0.25), 0));
    const icon_side: f32 = 12;
    const gap_l: f32 = 5.5;
    const show_chev = r.w >= 56;
    const chev_w: f32 = if (show_chev) 10.5 else 0;
    const gap_r: f32 = if (show_chev) 4.5 else 0;
    const avail_w = @max(0, inner.w - icon_side - gap_l - gap_r - chev_w);
    const tw = @min(avail_w, try monoTextWidth(c, label, 11.5, b.weight(560)));
    const content_w = icon_side + gap_l + tw + gap_r + chev_w;
    const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
    const icon_r = rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
    if (s.branches_loading and s.branch_head == null) {
        try b.live_shimmer.paintSpinningLoader(f, icon_r, c.palette.text_muted, f.store.connected);
    } else {
        try c.icon(.git_branch, icon_r, c.palette.text_muted);
    }
    try c.labelStyled(rect(start_x + icon_side + gap_l, r.y, @min(avail_w, tw + 1), r.h), label, .{
        .px = 11.5,
        .weight = b.weight(560),
        .mono = true,
        .color = c.palette.text,
    });
    if (show_chev) {
        try c.icon(.chevron_down, rect(start_x + icon_side + gap_l + tw + gap_r, r.y + (r.h - 10.5) / 2, 10.5, 10.5), b.ui.theme.withAlpha(c.palette.text, 0.56));
    }
    press.apply(c, r);
    if (v.hovered and !open and !v.focused) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.45) try w.tooltip(c, r, s.tr("Switch Git branch", "切换 Git 分支")) else c.scheduleWake(0.45 - elapsed);
    }
    return v.clicked;
}

fn dockToggleButton(c: *b.C, key: u64, r: b.R, icon: w.IconId, active: bool, tip: []const u8) !w.Interaction {
    const v = try c.control(key, r, true);
    const press = try w.ButtonPress.begin(c, key, v);
    press.trackPointer(c, r);
    try b.ui.glass.paintHoverLiquidButton(
        c,
        r,
        w.ControlMetrics.radius(r.h),
        if (active) .accent_subtle else .subtle,
        v.hovered,
        v.pressed,
        v.focused,
        false,
        active,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    const fg = if (active) c.palette.accent else if (v.hovered or v.pressed) c.palette.text else c.palette.text_muted;
    try c.icon(icon, rect(r.x + (r.w - 15) / 2, r.y + (r.h - 15) / 2, 15, 15), fg);
    press.apply(c, r);
    if (v.hovered and !v.focused and tip.len > 0) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, r, tip) else c.scheduleWake(0.5 - elapsed);
    }
    return v;
}

fn paintRotatedIcon(c: *b.C, icon: w.IconId, r: b.R, ink: w.Color, angle: f32) !void {
    const first = c.scene.items.items.len;
    try c.icon(icon, r, ink);
    if (angle == 0 or c.scene.items.items.len == first) return;
    const cx = (r.x + r.w * 0.5) * c.scale;
    const cy = (r.y + r.h * 0.5) * c.scale;
    const cs = @cos(angle);
    const sn = @sin(angle);
    c.scene.transformLast(.{ cs, -sn, cx - cs * cx + sn * cy }, .{ sn, cs, cy - sn * cx - cs * cy });
}

fn paintBackendRestartIcon(f: *b.Frame, edge: *f32, min_x: f32, bar_y: f32) !void {
    const daemon = if (f.store.daemon) |d| d.value else b.p.ConnectInfo{};
    const outdated = f.store.connected and f.store.outdated_version and b.same(daemon.Backend, "kephal");
    const restarting = f.s.restarting;
    if (!outdated and !restarting) return;
    if (edge.* - 28 - 6 < min_x) return;

    const c = f.c;
    const s = f.s;
    const p = c.palette;
    const r = s.chrome.hit(rect(edge.* - 28, bar_y + 6, 28, 28));
    const rad = w.ControlMetrics.radius(r.h);
    if (restarting) {
        const key = b.id("restart.progress");
        const v = try c.control(key, r, false);
        const hovered = v.hovered or c.hovered == key;
        const moving = !c.scheduler.reduce_motion and !c.paused();
        const pulse: f32 = if (moving) @floatCast(0.5 + 0.5 * @sin(c.now * 4.2)) else 0.5;
        const ink = if (outdated) p.warning else p.accent;
        try b.ui.glass.paintLiquidButtonEx(c, r, rad, .subtle, false, false, false, false, 0, 0, 0, .{});
        try c.border(r, rad, b.ui.theme.withAlpha(ink, 0.12 + 0.08 * pulse), b.ui.theme.withAlpha(ink, 0.36 + 0.20 * pulse), 1);
        const angle: f32 = if (moving) @floatCast(@mod(c.now, 0.85) / 0.85 * (2 * std.math.pi)) else 0;
        try paintRotatedIcon(c, .refresh_cw, rect(r.x + (r.w - 14) / 2, r.y + (r.h - 14) / 2, 14, 14), ink, angle);
        if (moving) c.animateAmbient();
        if (hovered and !v.focused) {
            const tip = s.tr("Restarting backend…", "正在重启后端…");
            const elapsed = c.now - c.hover_since;
            if (elapsed >= 0.25) try w.tooltip(c, r, tip) else c.scheduleWake(0.25 - elapsed);
        }
        edge.* = r.x - 6;
        return;
    }

    const idle = daemon.ActiveJobs == 0 and daemon.ActiveRuns == 0 and daemon.ActiveDAGRuns == 0 and f.store.active_runs.len == 0;
    const key = if (idle) b.id("restart") else b.id("restart.busy");
    const v = try c.control(key, r, idle);
    const hovered = v.hovered or c.hovered == key;
    const ink = p.warning;
    {
        const press = try w.ButtonPress.begin(c, key, v);
        defer press.apply(c, r);
        if (idle) press.trackPointer(c, r);
        try b.ui.glass.paintLiquidButtonEx(c, r, rad, .subtle, idle and hovered, idle and v.pressed, v.focused, !idle, press.hover, press.lean(c, r), std.math.clamp(press.amount, 0, 1), press.light);
        if (idle) {
            try c.border(r, rad, b.ui.theme.withAlpha(ink, if (hovered) 0.14 else 0.08), b.ui.theme.withAlpha(ink, if (hovered) 0.44 else 0.28), 1);
        }
        try c.icon(.refresh_cw, rect(r.x + (r.w - 14) / 2, r.y + (r.h - 14) / 2, 14, 14), if (idle) ink else p.text_muted);

        // Compact amber notification dot at the top-right corner of the icon button.
        const dot_r = rect(r.right() - 6.5, r.y + 3, 5.5, 5.5);
        try c.box(dot_r.inset(.all(-1)), 3.75, if (p.dark) p.panel_opaque else p.surface_raised);
        try c.box(dot_r, 2.75, ink);
    }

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
    const ready = job.can_restart or b.same(job.status, "ready_to_restart") or b.same(job.status, "ready") or b.same(job.status, "restarting");
    const downloaded = !ready and b.same(job.status, "downloaded");
    const available = upd.check.update_available;
    if (!downloading and !ready and !downloaded and !available) return;

    const c = f.c;
    const s = f.s;
    const p = c.palette;
    const pct: u32 = @intFromFloat(std.math.clamp(@round(job.progress * 100.0), 0, 100));
    const label = if (downloading)
        try std.fmt.allocPrint(c.temp(), "{s} {d}%", .{ s.tr("Updating", "更新中"), pct })
    else if (ready)
        s.tr("Restart to update", "重启以更新")
    else if (downloaded)
        s.tr("Open installer", "打开安装包")
    else if (upd.check.latest) |rel| blk: {
        const raw_ver = b.fallback(rel.version, rel.tag_name);
        const clean_ver = std.mem.trimStart(u8, raw_ver, "vV");
        break :blk if (clean_ver.len > 0) try std.fmt.allocPrint(c.temp(), "{s} v{s}", .{ s.tr("Update", "更新"), clean_ver }) else s.tr("Update available", "有新版本");
    } else s.tr("Update available", "有新版本");

    const icon_side: f32 = 12.5;
    const gap: f32 = 5.5;
    const pad_x: f32 = 10;
    const label_tw = try b.textWidth(c, label, 11.5, b.weight(600));
    const width = @min(180, @ceil(label_tw) + icon_side + gap + pad_x * 2);
    if (edge.* - width - 6 < min_x) return;
    const r = s.chrome.hit(rect(edge.* - width, bar_y + 6, width, 28));
    const hit = try c.control(b.id("updater.pill"), r, true);
    const press = try w.ButtonPress.begin(c, b.id("updater.pill"), hit);
    defer press.apply(c, r);
    press.trackPointer(c, r);
    const rad = r.h * 0.5;
    const ink = if (ready or downloaded) p.ok_text else p.accent;
    try b.ui.glass.paintLiquidButtonEx(
        c,
        r,
        rad,
        if (ready or downloaded) .subtle else .accent_subtle,
        hit.hovered,
        hit.pressed,
        hit.focused,
        false,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    if (ready or downloaded) {
        try c.border(r, rad, b.ui.theme.withAlpha(ink, if (hit.hovered) 0.14 else 0.08), b.ui.theme.withAlpha(ink, 0.36), 1);
    }
    const inner = r.inset(.symmetric(@min(pad_x, r.w * 0.25), 0));
    const avail_tw = @max(0, inner.w - icon_side - gap);
    const tw = @min(avail_tw, label_tw);
    const content_w = icon_side + gap + tw;
    const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
    const icon: w.IconId = if (ready) .rotate_cw else if (downloaded) .external_link else .arrow_up_circle;
    const spinning_upd = b.same(job.status, "restarting") or (ready and s.restarting);
    const icon_r = rect(start_x, r.y + (r.h - icon_side) / 2, icon_side, icon_side);
    if (spinning_upd) {
        const moving = !c.scheduler.reduce_motion and !c.paused();
        const angle: f32 = if (moving) @floatCast(@mod(c.now, 0.85) / 0.85 * (2 * std.math.pi)) else 0;
        try paintRotatedIcon(c, .rotate_cw, icon_r, ink, angle);
        if (moving) c.animateAmbient();
    } else {
        try c.icon(icon, icon_r, ink);
    }
    try b.composer.drawTnumLabel(c, rect(start_x + icon_side + gap, r.y, @min(avail_tw, tw + 1), r.h), label, 11.5, b.weight(600), false, ink);
    if (hit.hovered and !hit.focused) {
        const tip = if (ready)
            s.tr("Restart Kephal to apply the downloaded update", "重启 Kephal 以应用已下载的更新")
        else if (downloaded)
            s.tr("Open the downloaded Kephal installer", "打开已下载的 Kephal 安装包")
        else
            s.tr("Click to download and install the latest Kephal update", "点击下载并安装最新版本 Kephal");
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.4) try w.tooltip(c, r, tip) else c.scheduleWake(0.4 - elapsed);
    }
    if (hit.clicked) try f.emit(.open_updater);
    edge.* = r.x - 6;
}

fn branchPopoverContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const p = c.palette;
    var y = r.y + 8;

    const head = f.branchHead();

    // Header: "Git branches · N" + Copy + Refresh (matching Go git_branch.go)
    {
        const hdr_r = rect(r.x + 10, y, r.w - 20, 24);
        const hdr_lbl = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ s.tr("Git branches", "Git 分支"), s.branches.len });
        try c.labelWeight(rect(hdr_r.x, hdr_r.y, @max(0, hdr_r.w - 52), hdr_r.h), hdr_lbl, 11.5, b.weight(600), p.text_muted, false);
        const ref_r = rect(hdr_r.right() - 22, hdr_r.y + 1, 22, 22);
        if ((try w.iconButton(c, b.id("branch.refresh"), ref_r, .refresh_cw, .{ .tooltip = s.tr("Refresh branches", "刷新分支"), .icon_size = 12.5 })).clicked) {
            try f.emit(.{ .refresh_branches = .{ .thread_id = f.thread.ID, .project_id = f.project.ID } });
        }
        if (head.name.len > 0) {
            const copy_r = rect(ref_r.x - 24, hdr_r.y + 1, 22, 22);
            if ((try w.iconButton(c, b.id("branch.copy"), copy_r, .copy, .{ .tooltip = s.tr("Copy branch name", "复制分支名"), .icon_size = 12.5 })).clicked) {
                try f.emit(.{ .copy_text = head.name });
            }
        }
        y += 28;
    }

    const search_res = try b.searchField(c, b.id("branch.search"), rect(r.x + 8, y, r.w - 16, 30), &s.chrome.branch_search, s.tr("Filter or create branch…", "搜索或新建分支…"), false);
    if (search_res.changed) s.chrome.branch_scroll = 0;
    y += 36;

    const query = std.mem.trim(u8, s.chrome.branch_search.text(), " \t\r\n");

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

    const can_create = query.len > 0 and query[0] != '-' and !local_exact and std.mem.indexOfAny(u8, query, " \t\r\n") == null;
    if (search_res.submitted) {
        if (local_list.items.len + remote_list.items.len == 1) {
            const only_bi = if (local_list.items.len == 1) local_list.items[0] else remote_list.items[0];
            const br = s.branches[only_bi];
            const is_cur = head.isCurrent(br);
            const other_wt = !br.remote and br.worktree.len > 0 and !is_cur;
            if (!other_wt) {
                s.chrome.branch_open = false;
                if (!is_cur) try f.emit(.{ .checkout_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = br.name, .remote = br.remote } });
                c.requestFrame();
                return;
            }
        }
        if (can_create) {
            s.chrome.branch_open = false;
            try f.emit(.{ .create_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = try c.temp().dupe(u8, query) } });
            return;
        }
    }

    const footer_reserve: f32 = if (can_create) 44 else 8;
    const list_r = rect(r.x, y, r.w, @max(0, r.bottom() - footer_reserve - y));
    const row_step: f32 = 34;
    const total_h: f32 = b.num(local_list.items.len) * row_step +
        (if (remote_list.items.len > 0) @as(f32, 22) + b.num(remote_list.items.len) * row_step else 0);
    const max_scroll = @max(0, total_h - list_r.h);
    const scroll_id = b.id("branch.list.scroll");
    _ = try c.smoothScroll(scroll_id, &s.chrome.branch_scroll, max_scroll, .{ .hit_rect = list_r });

    {
        const prev_clip = c.layer.clip;
        const prev_wheel = c.layer.wheel;
        const clipped = list_r.intersect(prev_clip);
        try c.scene.pushClip(c.pixels(clipped), 0);
        c.layer.clip = clipped;
        c.layer.wheel = scroll_id;
        defer {
            c.layer.clip = prev_clip;
            c.layer.wheel = prev_wheel;
            c.scene.popClip() catch unreachable;
        }

        var cy = list_r.y - s.chrome.branch_scroll;
        for (local_list.items) |bi| {
            const br = s.branches[bi];
            const row_r = rect(r.x + 6, cy, r.w - 12, 32);
            cy += row_step;
            if (row_r.bottom() < list_r.y or row_r.y > list_r.bottom()) continue;
            const is_cur = head.isCurrent(br);
            const other_wt = !br.remote and br.worktree.len > 0 and !is_cur;
            const hit = try c.control(w.childId(b.id("branch.opt"), bi), row_r, !other_wt);
            if (is_cur or (hit.hovered and !other_wt)) {
                try b.ui.glass.paintGlassRowHighlight(c, row_r, 8, if (is_cur) 1 else 0, 1);
            }
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;
            try c.icon(.git_branch, rect(row_r.x + 8, row_r.y + 9.5, 13, 13), if (is_cur) p.accent else p.icon_muted);
            const tag_w: f32 = if (other_wt) 84 else if (is_cur) 22 else 6;
            try c.labelStyled(rect(row_r.x + 26, row_r.y, @max(0, row_r.w - 28 - tag_w), row_r.h), br.name, .{
                .px = 12,
                .mono = true,
                .weight = if (is_cur) b.weight(620) else b.weight(500),
                .color = if (other_wt) p.text_subtle else p.text,
            });
            if (other_wt) {
                try c.labelStyled(rect(row_r.right() - 82, row_r.y, 76, row_r.h), s.tr("Other worktree", "其他工作树"), .{ .px = 10, .align_x = .right, .color = p.text_subtle });
                c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, 0.55);
            } else if (is_cur) {
                try c.icon(.check, rect(row_r.right() - 20, row_r.y + 9.5, 13, 13), p.accent);
            }
            if (hit.clicked and !other_wt) {
                s.chrome.branch_open = false;
                if (!is_cur) try f.emit(.{ .checkout_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = br.name, .remote = false } });
                c.requestFrame();
                return;
            }
        }

        if (remote_list.items.len > 0) {
            if (cy + 20 >= list_r.y and cy <= list_r.bottom()) {
                try c.labelWeight(rect(r.x + 12, cy + 2, r.w - 24, 18), s.tr("Remote branches", "远程分支"), 10.5, .medium, p.text_subtle, false);
            }
            cy += 22;
            for (remote_list.items) |bi| {
                const br = s.branches[bi];
                const row_r = rect(r.x + 6, cy, r.w - 12, 32);
                cy += row_step;
                if (row_r.bottom() < list_r.y or row_r.y > list_r.bottom()) continue;
                const hit = try c.control(w.childId(b.id("branch.opt"), bi), row_r, true);
                if (hit.hovered) try b.ui.glass.paintGlassRowHighlight(c, row_r, 8, 0, 1);
                try c.icon(.git_branch, rect(row_r.x + 8, row_r.y + 9.5, 13, 13), p.icon_muted);
                try c.labelStyled(rect(row_r.x + 26, row_r.y, @max(0, row_r.w - 34), row_r.h), br.name, .{ .px = 12, .mono = true, .color = p.text_muted });
                if (hit.clicked) {
                    s.chrome.branch_open = false;
                    try f.emit(.{ .checkout_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = br.name, .remote = true } });
                    c.requestFrame();
                    return;
                }
            }
        }

        if (local_list.items.len == 0 and remote_list.items.len == 0 and !can_create) {
            try c.label(rect(r.x + 12, list_r.y + 6, r.w - 24, 24), s.tr("No matching branches", "无匹配分支"), 12, p.text_subtle, true);
        }
    }

    if (can_create) {
        const cr = rect(r.x + 8, r.bottom() - 36, r.w - 16, 30);
        const hit = try c.control(b.id("branch.create"), cr, true);
        try c.border(cr, 8, if (hit.hovered) b.ui.theme.withAlpha(p.accent, 0.20) else p.accent_surface, b.ui.theme.withAlpha(p.accent, 0.35), 1);
        try c.icon(.plus, rect(cr.x + 8, cr.y + 8, 14, 14), p.accent);
        const clbl = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ s.tr("Create & switch branch", "新建并切换分支"), query });
        try c.labelWeight(rect(cr.x + 26, cr.y, @max(0, cr.w - 32), cr.h), clbl, 12, .medium, p.accent, false);
        if (hit.clicked) {
            s.chrome.branch_open = false;
            try f.emit(.{ .create_branch = .{ .thread_id = f.thread.ID, .project_id = f.project.ID, .branch = try c.temp().dupe(u8, query) } });
            c.requestFrame();
        }
    }
}

pub fn paintOverlays(f: *b.Frame) !void {
    const s = f.s;
    _ = try w.popover(f.c, b.id("branch.pop"), s.chrome.branch_rect, .{ .w = 304, .h = 330 }, &s.chrome.branch_open, branchPopoverContent);
}

fn workspaceTarget(f: *b.Frame) bool {
    return f.s.mode == .chat;
}

/// Classic two-segment sliding glass pill toggling between Desktop and Terminal (CLI/TUI).
fn paintModeSwitch(f: *b.Frame, edge: *f32, bar: b.R) !void {
    const c = f.c;
    const s = f.s;
    const h = w.ControlMetrics.compact;
    const pad_x = w.ControlMetrics.segmentInset(h);
    const gap = w.ControlMetrics.segment_gap;
    const seg_h = h - 2 * pad_x;
    const segment: f32 = if (s.language == .en) 66 else 48;
    const track_w = 2 * segment + 2 * pad_x + gap;
    const track = s.chrome.hit(rect(edge.* - track_w, bar.y + (bar.h - h) / 2, track_w, h));
    edge.* = track.x - w.ControlMetrics.glass_gap;

    const tile_y = track.y + (track.h - seg_h) / 2;
    const tiles = [2]b.R{
        rect(track.x + pad_x, tile_y, segment, seg_h),
        rect(track.x + pad_x + segment + gap, tile_y, segment, seg_h),
    };
    var hits: [2]w.Interaction = undefined;
    const choice = try w.liquid.choose(c, b.id("cli.switch"), &tiles, @intFromBool(s.surface.usesSessions()), .{ .hits = &hits, .bar = true });
    try choice.paintTrack(c, track, track.h / 2);
    const pill_r = choice.lens.bounds;
    if (choice.activated) try f.emit(.{ .set_surface = if (choice.index == 1) .cli else .desktop });
    const in_base = s.mode == .chat;
    const thumb_alpha = try c.tween(b.id("cli.slide.alpha"), if (in_base) 1.0 else 0.42, 0.16, .softEase);
    if (thumb_alpha > 0.01) {
        try choice.lens.paint(c, pill_r, pill_r.h * 0.5, thumb_alpha);
    }

    var cli_live = false;
    var cli_ink = c.palette.success;
    for (s.cli_tabs) |tab| if (tab.live and !tab.exited) {
        cli_live = true;
        if (tab.program_status_color) |color| cli_ink = color;
    };
    const dot_p = try c.tween(b.id("cli.live_dot"), if (!s.surface.usesSessions() and cli_live) 1.0 else 0.0, 0.20, .softEase);

    const labels = [_][]const u8{ s.tr("Desktop", "桌面"), s.tr("Terminal", "终端") };
    for (labels, tiles, 0..) |label, tile, i| {
        const v = hits[i];
        if (c.focus_visible and v.focused) try c.border(tile, tile.h / 2, @splat(0), c.palette.focus, 1 / c.scale);
        const active = in_base and choice.index == i;
        const weight: w.FontWeight = if (active) b.weight(640) else b.weight(520);
        const ink = if (v.hovered or v.focused) c.palette.text else b.ui.theme.mix(c.palette.text_muted, c.palette.text, choice.lens.coverage(tile) * thumb_alpha);
        const content_mark = c.scene.items.items.len;
        const content_clip = c.scene.clips.items.len;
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
        choice.lens.magnify(c, tile, content_mark, content_clip);
    }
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
    s.chrome.maximize_rect = null;
    try b.ui.glass.paintIslandGlass(c, bar, 14, .toolbar);

    var edge = if (!insets.native_window_controls)
        bar.right() - 6
    else if (insets.right > 0)
        @min(bar.right() - 12, view.right() - insets.right - 8)
    else
        bar.right() - 12;

    if (!insets.native_window_controls) {
        const win_focused = if (c.window) |window| window.focused() else true;
        const idle_fg = if (win_focused) c.palette.text_muted else b.ui.theme.withAlpha(c.palette.text_subtle, 0.72);
        const cap_y = bar.y + (bar.h - 28) / 2;
        inline for (.{ .{ "close", .window_close }, .{ "maximize", .maximize }, .{ "minimize", .minimize } }) |spec| {
            edge -= 32;
            const is_close = comptime b.same(spec[0], "close");
            const is_max = comptime b.same(spec[0], "maximize");
            const icon: w.IconId = if (is_max) (if (maximized(c)) .restore else .maximize) else spec[1];
            const tip = switch (icon) {
                .maximize => s.tr("Maximize", "最大化"),
                .restore => s.tr("Restore", "向下还原"),
                .minimize => s.tr("Minimize", "最小化"),
                else => s.tr("Close", "关闭"),
            };
            const btn_rect = s.chrome.hit(rect(edge, cap_y, 32, 28));
            if (is_max) s.chrome.maximize_rect = btn_rect;
            const v = try c.control(b.id(spec[0]), btn_rect, true);
            {
                const press = try w.ButtonPress.begin(c, b.id(spec[0]), v);
                defer press.apply(c, btn_rect);
                press.trackPointer(c, btn_rect);
                const cap_rad = w.ControlMetrics.rectRadius(btn_rect.h);
                const tone: b.ui.glass.ButtonTone = if (is_close and (v.hovered or v.pressed)) .danger else .subtle;
                try b.ui.glass.paintHoverLiquidButton(
                    c,
                    btn_rect,
                    cap_rad,
                    tone,
                    v.hovered,
                    v.pressed,
                    v.focused,
                    false,
                    false,
                    press.hover,
                    press.lean(c, btn_rect),
                    std.math.clamp(press.amount, 0, 1),
                    press.light,
                );
                const fg = if (is_close and (v.hovered or v.pressed))
                    b.ui.theme.Color{ 1, 1, 1, 1 }
                else if (v.hovered or v.pressed)
                    c.palette.text
                else
                    idle_fg;
                try c.icon(icon, rect(btn_rect.x + (btn_rect.w - 11.5) / 2, btn_rect.y + (btn_rect.h - 11.5) / 2, 11.5, 11.5), fg);
            }
            if (v.hovered and !v.pressed) {
                const elapsed = c.now - c.hover_since;
                if (elapsed >= 0.5) try w.tooltip(c, btn_rect, tip) else c.scheduleWake(0.5 - elapsed);
            }
            if (v.clicked) try f.emit(@unionInit(b.WorkbenchAction, spec[0], {}));
            edge -= 4;
        }
        // Leading 1×14px vertical divider before Windows caption controls
        edge -= 5;
        try c.box(rect(edge, bar.y + (bar.h - 14) / 2, 1, 14), 0, b.ui.theme.withAlpha(c.palette.border_strong, 0.36));
        edge -= 10;
    }

    {
        const slot = rect(edge - 60, bar.y + (bar.h - 28) / 2, 60, 28);
        const show_right = workspaceTarget(f) and s.surface.chrome().workspace_pane;
        if (!s.bot_active and f.thread.ID.len != 0 and s.mode == .chat and s.surface.chrome().drawer) {
            const drawer_r = s.chrome.hit(rect(if (show_right) slot.x else slot.right() - 28, slot.y, 28, 28));
            if ((try dockToggleButton(c, b.id("drawer.toggle"), drawer_r, .panel_bottom, s.drawer_open, s.tr("Toggle Git log (Ctrl+J)", "切换 Git 提交记录 (Ctrl+J)"))).clicked) try f.emit(.toggle_drawer);
        }
        if (show_right) {
            const ws_r = s.chrome.hit(rect(slot.right() - 28, slot.y, 28, 28));
            if ((try dockToggleButton(c, b.id("workspace.toggle"), ws_r, .panel_right, if (s.bot_active) s.bot_details_visible else s.workspace_open, if (s.bot_active) s.tr("Bot details", "Bot 详情") else s.tr("Toggle workspace panel (Ctrl+\\)", "切换工作区 (Ctrl+\\)"))).clicked) try f.emit(.toggle_workspace_pane);
        }
        edge = slot.x - 8;
    }

    if (view.w >= 960 and f.quota_providers.len > 0 and s.surface.chrome().quota_pill) {
        s.quota_rect = try b.quota_popover.headerPill(f, edge, bar.y + (bar.h - 28) / 2);
        if (!s.quota_rect.isEmpty()) {
            _ = s.chrome.hit(s.quota_rect);
            edge = s.quota_rect.x - 8;
        }
    } else {
        s.quota_rect = .{};
        s.quota_open = false;
    }

    if (bar.w >= 280) try paintModeSwitch(f, &edge, bar);

    var x = if (insets.left > 0) @max(bar.x + 14, view.x + insets.left + 12) else bar.x + 14;
    if (b.sidebar.isHidden(s) and edge - x >= 28) {
        const toggle = s.chrome.hit(rect(x, bar.y + (bar.h - 28) / 2, 28, 28));
        if ((try w.iconButton(c, b.id("sidebar.toggle"), toggle, .panel_left, .{ .tooltip = s.tr("Show sidebar", "展开侧栏") })).clicked) b.sidebar.show(s);
        x += 34;
    }
    if (edge - x >= 34) try c.kephalMark(rect(x, bar.y + (bar.h - 17) / 2, 34, 17));
    x += 34 + 8;
    if (edge - x >= 50) x += try paintBrand(c, x, bar);
    x += 8;
    if (s.bot_active) {
        if (s.bots.current()) |item| {
            const scope = for (f.snap.Projects orelse &.{}) |proj| {
                if (b.same(proj.ID, item.project_id)) break proj.Name;
            } else s.tr("All projects", "全部项目");
            if (edge - x > 80) {
                const label = if (item.invalidated) s.tr("Project removed", "项目已移除") else scope;
                const area = rect(x, bar.y + (bar.h - 26) / 2, @min(205, edge - x), 26);
                try b.bot.avatar(f, rect(area.x + 5, area.y + 5, 16, 16), item);
                try c.label(area.inset(.{ .left = 25 }), label, 12, c.palette.text_muted, false);
            }
        }
    }
    const project_name = std.mem.trim(u8, f.project.Name, " \t\r\n");
    const branch_name = f.branchHead().name;
    const checking_branch = s.branches_loading and s.branch_head == null and
        (f.project.GitRoot.len > 0 or f.project.Branch.len > 0 or f.thread.Branch.len > 0);
    const has_section = s.surface.chrome().project_chip and (project_name.len != 0 or branch_name.len != 0 or s.mode != .chat);
    if (!s.bot_active and has_section and edge - x >= 62) {
        try c.box(rect(x + 1, bar.y + (bar.h - 13) / 2, 1, 13), 0, b.ui.theme.withAlpha(c.palette.border_strong, 0.42));
        x += 11;
        const named = project_name.len != 0;
        const name = if (named) project_name else s.tr("Open project", "打开项目");
        const label_cap: f32 = if (view.w < 920) 112 else 168;
        const width = @min(edge - x, (if (named) @as(f32, 38) else 38.5) + @ceil(@min(label_cap, try b.textWidth(c, name, 12, b.weight(560)))));
        if (try projectChip(f, rect(x, bar.y + (bar.h - 28) / 2, width, 28), name, named)) try f.emit(.open_project_picker);
        x += width + 8;
        if (s.surface.chrome().branch_chip and (branch_name.len > 0 or checking_branch) and edge - x >= 58) {
            const shown = if (branch_name.len > 0) branch_name else "…";
            const branch_cap: f32 = if (view.w < 920) 92 else 148;
            const bw = @min(edge - x, 53 + @ceil(@min(branch_cap, try monoTextWidth(c, shown, 11.5, b.weight(560)))));
            const br_rect = rect(x, bar.y + (bar.h - 28) / 2, bw, 28);
            s.chrome.branch_rect = br_rect;
            if (try branchChip(f, br_rect, shown, s.chrome.branch_open) and s.machines.host == null) {
                s.chrome.branch_open = !s.chrome.branch_open;
                if (s.chrome.branch_open) {
                    try s.chrome.branch_search.setText("");
                    if (!s.branches_loading and ((s.branch_head == null and s.branches.len == 0) or s.branches_error.len > 0)) {
                        try f.emit(.{ .refresh_branches = .{ .thread_id = f.thread.ID, .project_id = f.project.ID } });
                    }
                }
                c.requestFrame();
            }
            x += bw + 8;
        } else {
            s.chrome.branch_open = false;
        }
    } else s.chrome.branch_open = false;

    // Render compact Runtime Monitor icon button, outdated-backend alert, App Updater pill, and Plugin Badges inside the titlebar.
    try b.runtime_monitor.headerButton(f, &edge, x + 8, bar.y);
    try paintBackendRestartIcon(f, &edge, x + 8, bar.y);
    try paintUpdaterPill(f, &edge, x + 8, bar.y);

    return bar.bottom();
}
