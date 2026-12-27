//! A project snapshot contains one checkout per session. Present each isolated
//! directory once, without touching the filesystem on the render thread.
const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const rect = w.rect;
const Project = m.protocol.Project;
const Thread = m.protocol.Thread;
const page_size = 4;

pub fn isRepository(pr: Project) bool {
    return pr.GitRoot.len != 0 or pr.Branch.len != 0 or pr.BaseCommit.len != 0;
}

fn pathKey(a: std.mem.Allocator, path: m.Str) !m.Str {
    if (path.len == 0) return "";
    const windows = @import("builtin").os.tag == .windows;
    const trimmed = std.mem.trimEnd(u8, path, if (windows) "/\\" else "/");
    if (trimmed.len == 0) return "/";
    if (!windows) return trimmed;
    const key = try std.ascii.allocLowerString(a, trimmed);
    std.mem.replaceScalar(u8, key, '\\', '/');
    return key;
}

fn worktrees(a: std.mem.Allocator, project: Project, threads: []const Thread) ![]const *const Thread {
    const checkout = try pathKey(a, project.Path);
    const root = try pathKey(a, project.GitRoot);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var result: std.ArrayList(*const Thread) = .empty;
    for (threads) |*th| {
        if (th.Archived or th.Worktree.len == 0 or !m.equal(th.ProjectID, project.ID)) continue;
        if (m.equal(th.Worktree, project.Path) or m.equal(th.Worktree, project.GitRoot)) continue;
        const path = try pathKey(a, th.Worktree);
        if (m.equal(path, checkout) or m.equal(path, root)) continue;
        if (!(try seen.getOrPut(a, path)).found_existing) try result.append(a, th);
    }
    return result.items;
}

fn heading(c: *w.UiContext, r: w.Rect, icon: w.IconId, text: m.Str) !w.Rect {
    try c.icon(icon, rect(r.x, r.y + 2, 13, 13), c.palette.icon_muted);
    try c.labelWeight(rect(r.x + 18, r.y, r.w - 18, 17), text, 11.5, .medium, c.palette.text_subtle, false);
    return rect(r.x, r.y + 21, r.w, 20);
}

/// Preserve the directory name in narrow panes. Copy/open always use the full path.
pub fn pathLabel(f: *m.Frame, r: w.Rect, path: m.Str) !w.Rect {
    const c = f.c;
    var visible = path;
    var width = (try c.text.measure(path, .{ .px = 12 * c.scale }, 0)).width / c.scale;
    if (width > r.w) {
        const folder = std.fs.path.basename(path);
        if (folder.len != 0 and folder.len < path.len) {
            visible = try f.fmt("…{c}{s}", .{ std.fs.path.sep, folder });
            width = (try c.text.measure(visible, .{ .px = 12 * c.scale }, 0)).width / c.scale;
        }
    }
    try c.label(r, visible, 12, c.palette.text_muted, false);
    return rect(r.x, r.y, @min(@ceil(width), r.w), r.h);
}

fn gitRef(f: *m.Frame, key: u64, r: w.Rect, ref: m.Str, branch: bool) !void {
    const c = f.c;
    const hit = if (ref.len > 0) try l.shellButton(c, key, rect(r.x - 4, r.y - 2, r.w + 8, r.h + 4)) else w.Interaction{};
    const display = if (branch) ref else ref[0..@min(ref.len, 10)];
    try c.labelStyled(r, m.fallback(display, "—"), .{ .px = if (branch) 13 else 12.5, .mono = true, .weight = if (branch) .semibold else .regular, .tnum = true });
    if (hit.hovered) {
        const age = c.now - c.hover_since;
        if (age >= 0.5) try w.tooltip(c, r, try f.fmt("{s}  ·  {s}", .{ ref, f.s.local("Click to copy", "点击复制") })) else c.scheduleWake(0.5 - age);
    }
    if (hit.clicked) try l.copyText(f, ref);
}

fn pathRow(p: *l.Pane, key: u64, title: m.Str, path: m.Str) !void {
    const f = p.f;
    const c = f.c;
    const row = p.spacedRow(42, 0);
    if (row.intersect(p.view).isEmpty()) return;
    try c.box(rect(row.x, row.y, row.w, 1 / c.scale), 0, c.palette.border_subtle);
    const title_w = @min(row.w * 0.37, 292);
    try c.labelWeight(rect(row.x, row.y, title_w, row.h), title, 12.5, .medium, c.palette.text, false);
    const path_r = row.inset(.{ .left = title_w + 12, .right = 40 });
    _ = try pathLabel(f, path_r, path);
    if ((try w.iconButton(c, key, rect(row.right() - 30, row.y + 6, 30, 30), .copy, .{ .tooltip = f.s.local("Copy path", "复制路径") })).clicked) try l.copyText(f, path);
}

pub fn paint(p: *l.Pane, pr: Project) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const items = try worktrees(c.temp(), pr, s.data.threads);
    const key = m.keyed(m.id("project.worktrees"), pr.ID);
    const pages = (items.len + page_size - 1) / page_size;
    const state = try c.memory(key);
    if (pages == 0) state.flag = false;
    state.index = @min(state.index, pages -| 1);
    const expanded = state.flag;
    const page = state.index;
    try p.cardDivider();
    const summary = p.spacedRow(72, 0);
    if (!summary.intersect(p.view).isEmpty()) {
        // Keep a long branch from crowding out the other three values.
        const gap: f32 = if (summary.w < 600) 16 else 32;
        const col = (summary.w - 3 * gap) / 4;
        var cells: [4]w.Rect = undefined;
        for (&cells, 0..) |*cell, i| {
            cell.* = rect(summary.x + l.num(i) * (col + gap), summary.y + 15, col, 42);
            if (i != 0) try c.box(rect(cell.x - gap / 2, cell.y + 3, 1 / c.scale, 36), 0, pal.border_subtle);
        }
        const branch = try heading(c, cells[0], .git_branch, s.local("Git branch", "Git 分支"));
        try gitRef(f, w.childId(key, 5), branch, pr.Branch, true);
        const commit = try heading(c, cells[1], .git_commit, s.local("Base commit", "基准提交"));
        try gitRef(f, w.childId(key, 6), commit, pr.BaseCommit, false);
        const status = try heading(c, cells[2], .activity, s.local("Working tree", "工作区状态"));
        try c.box(rect(status.x, status.y + 7, 6, 6), 3, if (pr.HasChanges) pal.warning else pal.success);
        try c.labelWeight(status.inset(.{ .left = 12 }), if (pr.HasChanges) s.local("Modified", "有未提交更改") else s.local("Clean", "无更改"), 12.5, .medium, pal.text, false);
        const trees = cells[3];
        if (pages != 0) {
            const hit = try l.shellButton(c, key, rect(trees.x - 6, trees.y - 6, trees.w + 12, trees.h + 12));
            if (hit.clicked) {
                const next = try c.memory(key);
                next.flag = !expanded;
                next.index = 0;
                c.requestFrame();
            }
            const progress = try c.tweenInteractive(w.childId(key, 1), if (expanded) 1 else 0, if (expanded) 0.22 else 0.16, if (expanded) .disclosureOpen else .softEase);
            try l.rotatedIcon(c, .chevron_down, rect(trees.right() - 14, trees.y + 14, 14, 14), pal.accent, progress * std.math.pi);
        }
        const count = try heading(c, trees.inset(.{ .right = if (pages != 0) 16 else 0 }), .folder_tree, s.local("Worktrees", "独立工作树"));
        try c.labelStyled(count, try f.fmt("{d}", .{items.len}), .{ .px = 13, .weight = .semibold, .tnum = true, .color = if (pages > 0) pal.accent else pal.text_muted });
    }
    if (pr.GitRoot.len > 0 and !m.equal(try pathKey(c.temp(), pr.GitRoot), try pathKey(c.temp(), pr.Path))) {
        try pathRow(p, w.childId(key, 2), s.local("Git root", "Git 根目录"), pr.GitRoot);
    }
    if (try l.Disclosure.begin(p, w.childId(key, 7), expanded)) |disc| {
        const start = page * page_size;
        for (items[start..@min(start + page_size, items.len)]) |th| {
            try pathRow(p, m.keyed(key, th.Worktree), m.fallback(th.Branch, m.fallback(th.Title, std.fs.path.basename(th.Worktree))), th.Worktree);
        }
        if (pages > 1) {
            const r = p.spacedRow(40, 0);
            if (!r.intersect(p.view).isEmpty()) {
                try c.box(rect(r.x, r.y, r.w, 1 / c.scale), 0, pal.border_subtle);
                const prev = try w.iconButton(c, w.childId(key, 3), rect(r.right() - 116, r.y + 6, 28, 28), .chevron_left, .{ .disabled = page == 0, .tooltip = s.local("Previous", "上一页") });
                const next = try w.iconButton(c, w.childId(key, 4), rect(r.right() - 28, r.y + 6, 28, 28), .chevron_right, .{ .disabled = page + 1 == pages, .tooltip = s.local("Next", "下一页") });
                try l.numericLabel(c, rect(r.right() - 88, r.y, 60, 40), try f.fmt("{d} / {d}", .{ page + 1, pages }), 11.5, pal.text_muted);
                if (prev.clicked or next.clicked) {
                    (try c.memory(key)).index = if (prev.clicked) page -| 1 else page + 1;
                    c.requestFrame();
                }
            }
        }
        try disc.finish();
    }
}

test "only distinct active worktrees outside the local checkout are listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pr: Project = .{ .ID = "a", .Path = "/src/repo/pkg", .GitRoot = "/src/repo/" };
    const threads = [_]Thread{
        .{ .ProjectID = "a", .Worktree = "/src/repo", .Branch = "main" },
        .{ .ProjectID = "a", .Worktree = "/src/repo/pkg/", .Branch = "main" },
        .{ .ProjectID = "a", .Worktree = "/src/repo/pkg", .Branch = "main" },
        .{ .ProjectID = "a", .Worktree = "/a", .Archived = true },
        .{ .ProjectID = "b", .Worktree = "/b" },
        .{ .ProjectID = "a", .Worktree = "/c", .Branch = "topic" },
        .{ .ProjectID = "a", .Worktree = "/c/", .Branch = "topic" },
        .{ .ProjectID = "a", .Worktree = "/d", .Branch = "topic" },
    };
    const rows = try worktrees(arena.allocator(), pr, &threads);
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqualStrings("/c", rows[0].Worktree);
    try std.testing.expectEqualStrings("/d", rows[1].Worktree);
}
