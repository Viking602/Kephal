const cli = @import("cli.zig");
pub const terminalActions = cli.actions;
const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const studio = @import("model_studio.zig");
const automation_tab = @import("automation_tab.zig");
const extensions_tab = @import("extensions_tab.zig");
const relay_tab = @import("relay_tab.zig");
const sandbox_projects = @import("sandbox_projects.zig");
pub const providerId = studio.providerId;
pub const modelId = studio.modelId;
pub const projectButtons = sandbox_projects.projectButtons;
const matches = @import("settings_modal.zig").matches;
const Pane = l.Pane;
const id = m.id;

pub fn paint(p: *Pane) !void {
    switch (p.f.s.tab) {
        .projects => try sandbox_projects.paintProjects(p),
        .extensions => try extensions_tab.paint(p),
        .automation => try automation_tab.paint(p),
        .relay => try relay_tab.paint(p),
        .cli_terminal => try cli.paint(p),
        .model_providers => try studio.paint(p),
        .archived => try archived(p),
        .sandbox => try sandbox_projects.paintSandbox(p),
        else => unreachable,
    }
}

const rect = w.rect;
const Thread = m.protocol.Thread;
const ThreadList = std.ArrayList(*const Thread);

fn archived(p: *Pane) !void {
    const c = p.f.c;
    const s = p.f.s;
    const has_project = for (s.data.projects) |pr| {
        if (pr.Archived) break true;
    } else false;
    const has_thread = for (s.data.threads) |thread| {
        if (thread.Archived) break true;
    } else false;
    if (!has_project and !has_thread) {
        const desc = s.local("Projects and sessions you archive will appear here.", "归档的项目和会话会显示在这里。");
        var lines = try c.text.layoutLines(c.temp(), desc, .{ .px = 12.5 * c.scale }, @max(1, p.body.w - 48) * c.scale, .word, false);
        defer lines.deinit();
        const card = p.row(148 + lines.metrics.height / c.scale);
        if (card.intersect(p.view).isEmpty()) return;
        try l.glassCard(c, card);
        const tile = rect(card.x + (card.w - 40) / 2, card.y + 34, 40, 40);
        try c.border(tile, 12, c.palette.accent_surface, ui.theme.withAlpha(c.palette.accent, 0.24), 1 / c.scale);
        try c.icon(.archive, l.centered(tile, 20, 20), c.palette.accent);
        try c.labelWeight(rect(card.x, tile.bottom() + 10, card.w, 20), s.local("Nothing archived yet", "暂无归档"), 14, .semibold, c.palette.text, true);
        try lines.emitGlyphs(c.scene, card.x * c.scale + (card.w * c.scale - lines.metrics.width) / 2, (tile.bottom() + 40) * c.scale, c.palette.text_muted);
        return;
    }

    const search_key = id("archived.search");
    const editor = try s.editor(search_key, "", false);
    const search = p.spacedRow(36, 10);
    if (!search.intersect(p.view).isEmpty()) {
        if (try studio.glassSearchInput(c, search_key, search, editor, s.local("Search archived titles or projects…", "搜索已归档会话标题或项目…"))) s.confirm_delete = null;
    }
    const filter = try @import("core").search.Query.init(c.temp(), editor.text());
    const query = filter.literal;
    const projects = s.data.projects;
    // The final bucket retains sessions from missing or deleted projects.
    const groups = try c.temp().alloc(ThreadList, projects.len + 1);
    @memset(groups, .empty);
    var project_index = std.StringHashMapUnmanaged(usize).empty;
    for (projects, 0..) |project, i| {
        if (project.ID.len > 0) try project_index.put(c.temp(), project.ID, i);
    }
    for (s.data.threads) |*thread| {
        if (!thread.Archived) continue;
        const i = project_index.get(thread.ProjectID) orelse projects.len;
        if (query.len > 0 and !filter.matches(thread.Title) and !matches(thread.ID, query) and !matches(thread.Branch, query)) {
            if (i == projects.len or !(filter.matches(projects[i].Name) or matches(projects[i].Path, query))) continue;
        }
        try groups[i].append(c.temp(), thread);
    }
    var any = false;
    for (groups, 0..) |group, i| {
        // Archiving a project leaves its sessions intact. Keep a restore action
        // available even when there are no independently archived sessions.
        if (group.items.len == 0 and (i == projects.len or !projects[i].Archived or
            !(filter.matches(projects[i].Name) or matches(projects[i].Path, query)))) continue;
        any = true;
        try archiveGroup(p, if (i < projects.len) projects[i] else null, group.items, query.len > 0);
    }
    if (!any) {
        const card = p.row(144);
        if (card.intersect(p.view).isEmpty()) return;
        try l.glassCard(c, card);
        try c.icon(.search, rect(card.x + (card.w - 20) / 2, card.y + 28, 20, 20), c.palette.icon_muted);
        try c.labelWeight(rect(card.x, card.y + 58, card.w, 24), s.local("No matching projects or sessions.", "没有匹配的项目或会话"), 13.5, .semibold, c.palette.text, true);
        const label = s.local("Clear filters", "清除筛选");
        if (try l.glassButton(c, id("archived.clear"), l.centered(rect(card.x, card.y + 90, card.w, 28), try l.buttonWidth(c, label, null), 28), label, null, true)) {
            try editor.setText("");
            c.requestFrame();
        }
    }
}

fn archiveTime(thread: *const Thread) m.Str {
    const ts = if (thread.ArchivedAt.len == 0 or m.equal(thread.ArchivedAt, "0001-01-01T00:00:00Z")) thread.LastActiveAt else thread.ArchivedAt;
    // The store writes UTC RFC3339Nano. Strip Z so optional fractional digits sort chronologically.
    return std.mem.trimEnd(u8, ts, "Z");
}

fn archiveNewestFirst(_: void, a: *const Thread, b: *const Thread) bool {
    const order = std.mem.order(u8, archiveTime(a), archiveTime(b));
    return if (order == .eq) std.mem.order(u8, a.ID, b.ID) == .gt else order == .gt;
}

fn archiveGroup(p: *Pane, project: ?m.protocol.Project, threads: []*const Thread, filtering: bool) !void {
    const c = p.f.c;
    const s = p.f.s;
    const key = if (project) |pr| m.keyed(id("archived.project"), pr.ID) else id("archived.unassigned");
    const can_restore = project != null and project.?.Archived;
    const restore = s.local("Restore project", "恢复项目");
    const restore_w = if (can_restore) try l.buttonWidth(c, restore, .rotate_ccw) else 0;
    const header = rect(p.body.x, p.y, p.body.w, 50);
    const header_hit = header.inset(.{ .right = if (can_restore) restore_w + 20 else 0 });
    var expanded = threads.len > 0 and (filtering or s.archived_expanded.contains(key));
    const input = if (threads.len > 0 and !header.intersect(p.view).isEmpty() and !filtering) try c.control(key, header_hit, true) else w.Interaction{};
    if (input.clicked) {
        expanded = !expanded;
        if (expanded) try s.archived_expanded.put(s.allocator, key, {}) else _ = s.archived_expanded.remove(key);
        s.confirm_delete = null;
        c.requestFrame();
    }
    const page_key = w.childId(key, 1);
    const page_size = 10;
    const expand_t = if (threads.len > 0)
        try c.tweenInteractive(
            w.childId(key, 0xD15C),
            if (expanded) 1 else 0,
            if (expanded) 0.24 else 0.18,
            if (expanded) .disclosureOpen else .softEase,
        )
    else
        @as(f32, 0);
    const show_body = expand_t > 0.002;
    const limit = if (show_body and threads.len > page_size) @max(page_size, (try c.memory(page_key)).index) else page_size;
    const shown = if (show_body) @min(threads.len, limit) else 0;
    const paginated = show_body and threads.len > page_size;
    const body_natural = l.num(shown) * 42 + @as(f32, if (paginated) 40 else 0);
    const body_h = body_natural * expand_t;
    const card = p.spacedRow(header.h + body_h, 10);
    if (card.intersect(p.view).isEmpty()) return;
    try l.glassCard(c, card);
    if (!header.intersect(p.view).isEmpty()) {
        _ = try l.hoverGlassTween(c, w.childId(key, 777), header_hit.inset(.all(1)), 11, input.hovered and c.pressed == null);
        try c.focusRing(input.focused, header_hit, 11);
        if (can_restore and try l.glassButton(c, w.childId(key, 3), rect(header.right() - restore_w - 12, header.y + 11, restore_w, 28), restore, .rotate_ccw, true)) {
            try p.f.emit(.{ .project_archive = .{ .id = project.?.ID, .enabled = false } });
        }
        if (threads.len > 0) try l.rotatedIcon(c, .chevron_right, rect(header.x + 12, header.y + 18, 14, 14), c.palette.icon_muted, expand_t * std.math.pi / 2);
        const badge = rect(header.x + 32, header.y + 12, 26, 26);
        if (project) |pr| try sandbox_projects.paintProjectBadge(c, badge, pr) else try c.icon(.folder, l.centered(badge, 16, 16), c.palette.icon_muted);
        var body = header_hit.inset(.{ .left = 68, .right = 12 });
        if (threads.len > 0) {
            const count = try p.f.fmt("{d} {s}", .{ threads.len, s.local(if (threads.len == 1) "session" else "sessions", "个会话") });
            const cnt_m = try c.text.measure(count, .{ .px = 11 * c.scale, .tnum = true }, 0);
            const width = @ceil(cnt_m.width / c.scale) + 18;
            try w.badge(c, rect(body.right() - width, header.y + 14, width, 22), count, .neutral);
            body.w = @max(0, body.w - width - 10);
        }
        const path = if (project) |pr| pr.Path else "";
        const title = if (project) |pr| m.fallback(pr.Name, s.local("Local folder", "本地文件夹")) else s.local("Other sessions", "其他会话");
        const stack_top = body.y + (body.h - 36) * 0.5;
        try c.labelWeight(if (path.len > 0) rect(body.x, stack_top, body.w, 20) else body, title, 13.5, .semibold, c.palette.text, false);
        if (path.len > 0) try c.label(rect(body.x, stack_top + 20, body.w, 16), path, 11.5, c.palette.text_muted, false);
    }
    if (!show_body) return;
    std.mem.sort(*const Thread, threads, {}, archiveNewestFirst);
    const clip_r = rect(card.x, header.bottom(), card.w, @max(1, body_h));
    const old_clip = c.layer.clip;
    if (expand_t < 0.998) {
        c.layer.clip = old_clip.intersect(clip_r);
        try c.scene.pushClip(c.pixels(clip_r), 0);
    }
    const body_first = c.scene.items.items.len;
    const body_clips = c.scene.clips.items.len;
    for (threads[0..shown], 0..) |thread, i| {
        const row = rect(card.x + 14, header.bottom() + l.num(i) * 42, card.w - 28, 42);
        if (!row.intersect(p.view).isEmpty()) try archiveRow(p.f, row, thread);
    }
    if (paginated) {
        const more = shown < threads.len;
        const label = if (more) try p.f.fmt("{s} ({d})", .{ s.local("View more", "查看更多"), threads.len - shown }) else s.local("Show less", "收起部分会话");
        const foot_r = rect(card.x + 14, header.bottom() + l.num(shown) * 42 + 1, card.w - 28, 36);
        const showing = if (s.language() == .en)
            try p.f.fmt("Showing {d} of {d}", .{ shown, threads.len })
        else
            try p.f.fmt("显示 {d} / {d}", .{ shown, threads.len });
        try c.label(foot_r, showing, 11.5, c.palette.text_subtle, false);
        if (try l.settingsGlassButton(c, w.childId(key, 2), foot_r, label, null, true)) {
            (try c.memory(page_key)).index = if (more) shown + page_size else page_size;
            c.requestFrame();
        }
    }
    if (expand_t < 0.998) {
        const op = std.math.clamp(expand_t * 1.35, 0, 1);
        const dy = -(1 - expand_t) * 6.0 * c.scale;
        c.scene.applyPoseAndOpacity(body_first, body_clips, 0, dy, 1, 1, 0, 0, op);
        c.scene.popClip() catch unreachable;
        c.layer.clip = old_clip;
    }
}

fn formatArchiveTime(f: *m.Frame, raw: m.Str) !m.Str {
    if (raw.len >= 16 and raw[4] == '-' and raw[7] == '-' and (raw[10] == 'T' or raw[10] == ' ')) {
        return f.fmt("{s} {s}", .{ raw[0..10], raw[11..16] });
    }
    return raw;
}

fn archiveRow(f: *m.Frame, row: w.Rect, thread: *const Thread) !void {
    const c = f.c;
    const s = f.s;
    const key = m.keyed(id("archived"), thread.ID);
    const restore = s.local("Unarchive", "取消归档");
    const width_button = try l.buttonWidth(c, restore, .rotate_ccw);
    const restore_r = rect(row.right() - width_button, row.y + 8, width_button, 26);
    try c.divider(rect(row.x, row.y, row.w, 1));
    const brand = rect(row.x + 4, row.y + 13, 16, 16);
    const x = brand.right() + 8;
    const width = @max(0, restore_r.x - 10 - x);
    const timestamp_w: f32 = if (c.viewport.w >= 840) @min(130, width * 0.36) else 0;
    const title = rect(x, row.y, width - timestamp_w, row.h);
    const hit_area = rect(row.x, row.y + 2, @max(0, restore_r.x - 6 - row.x), row.h - 4);
    const row_in = try c.control(w.childId(key, 9), hit_area, true);
    _ = try l.hoverGlassTween(c, w.childId(key, 777), hit_area, 8, row_in.hovered and c.pressed == null);
    if (thread.Runtime.len > 0) try c.runtimeBrand(thread.Runtime, brand, null) else try c.icon(.terminal, brand, c.palette.icon_muted);
    try c.labelWeight(title, m.fallback(thread.Title, thread.ID), 13, .medium, c.palette.text, false);
    if (row_in.clicked) try f.emit(.{ .palette_execute = .{ .thread = thread.ID } });
    if (timestamp_w > 0) try c.labelStyled(rect(title.right(), row.y, timestamp_w, row.h), try formatArchiveTime(f, archiveTime(thread)), .{ .px = 11.5, .mono = true, .align_x = .right, .color = c.palette.text_subtle });
    if (try l.glassButton(c, w.childId(key, 0), restore_r, restore, .rotate_ccw, true)) {
        s.confirm_delete = null;
        try f.emit(.{ .thread_unarchive = thread.ID });
    }
}
