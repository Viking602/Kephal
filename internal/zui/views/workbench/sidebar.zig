const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const Editor = b.core.editor_core.EditorCore;
const Row = union(enum) { project: usize, thread: usize, archives };
const Index = std.AutoHashMapUnmanaged(u64, usize);
pub const State = struct {
    mode: enum { expanded, rail, hidden } = .expanded,
    width: f32 = 264,
    expand_in_compact: bool = false,
    archived: bool = false,
    search_open: bool = false,
    focus_search: bool = false,
    presets_open: bool = false,
    search: Editor,
    rename: Editor,
    list: b.core.virtual_list.VirtualList,
    rows: std.ArrayList(Row) = .empty,
    projects: Index = .empty,
    threads: Index = .empty,
    runs: Index = .empty,
    collapsed: std.AutoHashMapUnmanaged(u64, void) = .empty,
    seen: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    revision: ?u64 = null,
    filter_hash: ?u64 = null,
    menu: bool = false,
    renaming: bool = false,
    target: u64 = 0,
    anchor: b.R = .{},
    pub fn showSearch(s: *State) void {
        s.mode = .expanded;
        s.search_open = true;
        s.focus_search = true;
    }
    pub fn init(a: std.mem.Allocator) !State {
        var search = try Editor.init(a, .{ .multiline = false });
        errdefer search.deinit();
        var list = b.core.virtual_list.VirtualList.init(a);
        list.setEstimatedHeight(38);
        return .{ .search = search, .rename = try Editor.init(a, .{ .multiline = false }), .list = list };
    }
    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.search.deinit();
        s.rename.deinit();
        s.list.deinit();
        inline for (.{ "rows", "projects", "threads", "runs", "seen", "collapsed" }) |name| @field(s, name).deinit(a);
    }
};
fn hash(key: []const u8) u64 {
    return b.keyId(b.id("sidebar.row"), key);
}
pub fn prepare(f: *b.Frame) !void {
    const s = &f.s.side;
    const a = f.s.allocator;
    const projects = f.snap.Projects orelse &.{};
    const threads = f.snap.Threads orelse &.{};
    if (s.revision != f.store.dirty_sidebar) {
        s.projects.clearRetainingCapacity();
        s.threads.clearRetainingCapacity();
        s.runs.clearRetainingCapacity();
        for (projects, 0..) |p, i| try s.projects.put(a, hash(p.ID), i);
        for (threads, 0..) |t, i| {
            const key = hash(t.ID);
            try s.threads.put(a, key, i);
            const seen = try s.seen.getOrPut(a, key);
            if (!seen.found_existing) seen.value_ptr.* = hash(t.LastActiveAt);
        }
        for (f.store.active_runs, 0..) |run, i| try s.runs.put(a, hash(run.ThreadID), i);
        s.revision = f.store.dirty_sidebar;
        s.filter_hash = null;
    }
    if (s.threads.get(hash(f.store.active_thread))) |i| {
        f.thread = threads[i];
        if (s.seen.getPtr(hash(f.thread.ID))) |seen| seen.* = hash(f.thread.LastActiveAt);
    }
    if (s.projects.get(hash(b.fallback(f.store.active_project, f.thread.ProjectID)))) |i| f.project = projects[i];
    if (s.runs.get(hash(f.store.active_thread))) |i| f.run = f.store.active_runs[i];
}
fn rebuild(f: *b.Frame) !void {
    const s = &f.s.side;
    const query = s.search.text();
    const stamp = b.keyId(@intFromBool(s.archived), query);
    if (s.filter_hash == stamp) return;
    const a = f.c.temp();
    s.rows.clearRetainingCapacity();
    const projects = f.snap.Projects orelse &.{};
    const threads = f.snap.Threads orelse &.{};
    const groups = try a.alloc(std.ArrayList(usize), projects.len + 1);
    @memset(groups, .empty);
    var archived: std.ArrayList(usize) = .empty;
    for (threads, 0..) |t, i| {
        const pi = s.projects.get(hash(t.ProjectID)) orelse projects.len;
        if (pi < projects.len and projects[pi].Archived and !t.Archived) continue;
        if (!b.contains(t.Title, query) and !(pi < projects.len and b.contains(projects[pi].Name, query))) continue;
        if (t.Archived) try archived.append(a, i) else try groups[pi].append(a, i);
    }
    for ([_]bool{ true, false }) |pinned| for (projects, 0..) |p, i| {
        if (p.Pinned != pinned or (groups[i].items.len == 0 and (p.Archived or !b.contains(p.Name, query)))) continue;
        try s.rows.append(f.s.allocator, .{ .project = i });
        if (s.collapsed.contains(hash(p.ID))) continue;
        for (groups[i].items) |ti| try s.rows.append(f.s.allocator, .{ .thread = ti });
    };
    for (groups[projects.len].items) |ti| try s.rows.append(f.s.allocator, .{ .thread = ti });
    if (archived.items.len != 0) {
        try s.rows.append(f.s.allocator, .archives);
        if (s.archived) for (archived.items) |ti| try s.rows.append(f.s.allocator, .{ .thread = ti });
    }
    s.filter_hash = stamp;
}
fn row(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    const rail = r.w < 60;
    const tile = r.inset(.symmetric(if (rail) 1 else 6, 2));
    switch (s.rows.items[index]) {
        .archives => {
            const v = try c.control(b.id("side.archives"), tile, true);
            if (v.clicked) {
                s.archived = !s.archived;
                c.requestFrame();
            }
            if (v.hovered or v.focused) try c.box(tile, 8.5, c.palette.sidebar_row_hover);
            try c.icon(if (s.archived) .chevron_down else .chevron_right, rect(tile.x + 6, tile.y + 10, 14, 14), c.palette.icon_muted);
            if (!rail) try c.label(rect(tile.x + 26, tile.y, tile.w - 32, tile.h), f.s.tr("Archived threads", "已归档会话"), 13, c.palette.text_muted, false);
        },
        .project => |i| {
            const project = f.snap.Projects.?[i];
            const project_key = hash(project.ID);
            const key = b.keyId(b.id("side.project"), project.ID);
            const v = try c.control(key, tile, true);
            if (v.clicked) {
                if (!s.collapsed.remove(project_key)) try s.collapsed.put(f.s.allocator, project_key, {});
                s.filter_hash = null;
                c.requestFrame();
            }
            const hover = tile.contains(c.pointer) and c.layout.focus_trap == null;
            if (hover) try c.box(tile, 8, c.palette.sidebar_row_hover);
            const folded = s.collapsed.contains(project_key);
            if (rail) {
                try c.icon(if (folded) .folder else .folder_open, tile.inset(.all(7)), c.palette.icon_muted);
                return;
            }
            try c.icon(if (folded) .chevron_right else .chevron_down, rect(tile.x + 3, tile.y + 10, 14, 14), c.palette.icon_muted);
            const mark = rect(tile.x + 21, tile.y + 9, 16, 16);
            if (project.Icon != null and project.Icon.?.text.len > 0) try c.label(mark, project.Icon.?.text, 14, c.palette.accent, true) else try c.icon(.folder_git, mark, c.palette.icon_muted);
            const name = b.fallback(project.Name, project.Path);
            const label = rect(tile.x + 43, tile.y, @max(0, tile.w - 83), tile.h);
            try c.labelWeight(label, name, 13, .semibold, c.palette.text, false);
            if (project.HasChanges) {
                const x = label.x + @min(label.w, try b.textWidth(c, name, 13, .semibold)) + 5;
                try c.box(rect(x, tile.y + 15, 4, 4), 2, c.palette.wait_accent);
            }
            const add_key = w.childId(key, 1);
            const add = rect(tile.right() - 28, tile.y + 4, 26, 26);
            const plus = try c.control(add_key, add, true);
            if (hover or plus.focused) {
                if (plus.hovered or plus.focused) try c.box(add, 7, c.palette.surface_raised);
                try c.icon(.plus, add.inset(.all(6)), c.palette.accent);
            } else if (project.Pinned) try c.icon(.pin, add.inset(.all(7)), c.palette.text_subtle);
            if (plus.clicked) try f.emit(.{ .new_thread = project.ID });
        },
        .thread => |i| {
            const t = f.snap.Threads.?[i];
            const runtime = @import("model_catalog.zig").canonical(t.Runtime);
            const key = hash(t.ID);
            const v = try c.control(key, tile, true);
            if (v.clicked) try f.emit(.{ .select_thread = .{ .project = t.ProjectID, .thread = t.ID } });
            if (c.contextClick(key)) |pt| {
                s.target = key;
                s.anchor = rect(pt.x, pt.y, 1, 1);
                s.menu = true;
            }
            const selected = b.same(t.ID, f.store.active_thread);
            if (selected) try b.ui.glass.paintLiquidActivePill(c, tile, 8.5, 1) else if (v.hovered) try c.box(tile, 8.5, c.palette.sidebar_row_hover);
            if (rail) {
                const mark = rect(tile.x + 6, tile.y + 5, 24, 24);
                if (s.runs.contains(key)) try b.thinking_orb.paint(f, mark, runtime, true) else if (runtime.len > 0) try c.agentTile(runtime, mark, false) else try c.icon(.message_square, mark.inset(.all(3)), c.palette.icon_muted);
                return;
            }
            const mark = rect(tile.x + 17, tile.y + 9, 16, 16);
            if (runtime.len > 0) try c.runtimeBrand(runtime, mark, null) else try c.icon(.message_square, mark, c.palette.icon_muted);
            try c.labelWeight(rect(tile.x + 41, tile.y, tile.w - 72, tile.h), b.fallback(t.Title, f.s.tr("New thread", "新会话")), 14, if (selected) .semibold else .regular, c.palette.text, false);
            const tag = rect(tile.right() - 26, tile.y + 9, 16, 16);
            if (s.runs.contains(key)) try b.live_shimmer.paintPulseDot(f, tag.x + 8, tag.y + 8, 3.5, c.palette.run_accent, true) else if (s.seen.get(key) != hash(t.LastActiveAt))
                try c.box(tag.inset(.all(4)), 4, c.palette.accent)
            else
                try c.icon(.check, tag.inset(.all(2)), c.palette.text_subtle);
        },
    }
}
fn renameContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    const edit = try w.textInput(c, b.id("rename.input"), rect(r.x + 8, r.y + 8, r.w - 16, 32), &s.rename, .{});
    const ok = (try w.button(c, b.id("rename.save"), rect(r.right() - 98, r.y + 47, 90, 30), .{ .label = f.s.tr("Rename", "重命名"), .variant = .primary })).clicked;
    if (edit.submitted or ok) {
        const title = std.mem.trim(u8, s.rename.text(), " \t\r\n");
        if (title.len == 0) return;
        const i = s.threads.get(s.target) orelse return;
        try f.emit(.{ .rename_thread = .{ .ThreadID = f.snap.Threads.?[i].ID, .Title = try c.temp().dupe(u8, title) } });
        s.renaming = false;
    }
}
fn flatRow(f: *b.Frame, id: u64, r: b.R, icon: w.IconId, label: []const u8, active: bool, reserve: f32) !bool {
    const c = f.c;
    const v = try c.control(id, r, true);
    if (active or v.hovered or v.focused) try c.box(r, 8.5, if (active) c.palette.sidebar_row_selected else c.palette.sidebar_row_hover);
    const compact = r.w < 90;
    const ix = if (label.len == 0) r.x + (r.w - 15.5) / 2 else r.x + (if (compact) @as(f32, 4) else 10);
    const text_x = ix + (if (compact) @as(f32, 21) else 25.5);
    try c.icon(icon, rect(ix, r.y + (r.h - 15.5) / 2, 15.5, 15.5), if (active) c.palette.accent else c.palette.icon_muted);
    if (label.len != 0) try c.labelWeight(rect(text_x, r.y, @max(0, r.right() - text_x - 2 - reserve), r.h), label, 13.5, .medium, c.palette.text, false);
    return v.clicked;
}

fn modeNav(f: *b.Frame, area: b.R, y: f32) !f32 {
    const c = f.c;
    for ([_]b.StudioMode{ .board, .dag }, 0..) |mode, i| {
        const active = f.s.mode == mode;
        const label = if (i == 0) f.s.tr("Task Board", "任务看板") else f.s.tr("DAG Studio", "DAG 编排");
        const r = rect(area.x + 10, y + b.num(i) * 36, area.w - 20, 34);
        const count = if (i == 0) f.s.board_count else f.s.dag_count;
        const badge = if (active and count > 0) try std.fmt.allocPrint(c.temp(), "{d}", .{count}) else "";
        const bw = if (badge.len > 0) 12 + try b.textWidth(c, badge, 11, .medium) else 0;
        if (try flatRow(f, if (i == 0) b.id("side.board") else b.id("side.dag"), r, if (i == 0) .layers else .git_fork, label, active, bw))
            try f.emit(.{ .switch_studio_mode = if (active) .chat else mode });
        if (badge.len > 0) {
            const pill = rect(r.right() - bw - 6, r.y + 8, bw, 18);
            try c.box(pill, 9, c.palette.accent_surface);
            try c.labelWeight(pill, badge, 11, .medium, c.palette.text_muted, true);
        }
    }
    try c.box(rect(area.x + 10, y + 78, area.w - 20, 1), 0, c.palette.sidebar_border);
    return y + 84;
}

fn threadList(f: *b.Frame, r: b.R) !void {
    if (f.s.cli_mode) {
        if (r.isEmpty()) return;
        if (f.s.cli_tabs.len == 0) {
            if (r.w >= 60) try f.c.label(rect(r.x + 12, r.y, r.w - 24, 32), f.s.tr("No running terminals", "暂无运行中的终端"), 12, f.c.palette.text_subtle, false);
        } else try w.virtualListView(f.c, b.id("cli.tabs"), r, &f.s.cli_tab_list, f.s.cli_tabs.len, b.cli_stage.tabRow);
        return;
    }
    try rebuild(f);
    if (!r.isEmpty()) try w.virtualListView(f.c, b.id("side.list"), r, &f.s.side.list, f.s.side.rows.items.len, row);
}

fn themeButton(f: *b.Frame, slot: b.R) !void {
    const c = f.c;
    const key = w.childId(b.id("side.utility"), 3);
    if ((try w.iconButton(c, key, slot, if (c.palette.dark) .sun else .moon, .{ .tooltip = f.s.tr("Change theme", "切换主题") })).clicked)
        try f.emit(.{ .toggle_theme_dark = .{ .x = slot.x + slot.w / 2, .y = slot.y + slot.h / 2 } });
    if (c.contextClick(key) != null) f.s.side.presets_open = true;
    const preset = try w.contextMenu(c, b.id("presets"), slot, &.{ "FireFly", "Nebula Glass", "Graphite" }, @backingInt(c.palette.preset), &f.s.side.presets_open);
    if (preset.changed) try f.emit(.{ .switch_theme_preset = @fromBackingInt(@intCast(preset.index)) });
}

fn paintRail(f: *b.Frame, area: b.R) !void {
    const c = f.c;
    const s = f.s;
    const top = area.y + 7;
    try c.border(rect(area.x + 6, top, 36, 226), 10, c.palette.sidebar_control, c.palette.border_subtle, 1);
    const icons = [_]w.IconId{ .plus, .message_square, .layers, .terminal, .git_fork, .folder, .sparkles };
    const keys = [_]u64{ b.id("new.thread"), b.id("sidebar.toggle"), b.id("side.board"), b.id("rail.cli"), b.id("side.dag"), w.childId(b.id("side.utility"), 1), w.childId(b.id("side.utility"), 2) };
    const tips = [_][]const u8{ if (s.cli_mode) s.tr("New terminal", "新建终端") else s.tr("New thread", "新建会话"), s.tr("Show sidebar", "展开侧栏"), s.tr("Task Board", "任务看板"), "CLI", s.tr("DAG Studio", "DAG 编排"), s.tr("Workspace", "工作区"), s.tr("Model Studio", "模型工作室") };
    for (icons, keys, tips, 0..) |icon, key, tip, i| {
        const y = top + 4 + 31 * b.num(i) + (if (i > 0) @as(f32, 3) else 0);
        const slot = rect(area.x + 10, y, 28, 28);
        const active = switch (i) {
            1 => s.mode == .chat and !s.cli_mode,
            2 => s.mode == .board,
            3 => s.mode == .chat and s.cli_mode,
            4 => s.mode == .dag,
            5 => s.workspace_open,
            else => false,
        };
        if (i == 0) try c.border(slot, 8, c.palette.surface_raised, c.palette.border_subtle, 1);
        if ((try w.iconButton(c, key, slot, icon, .{ .tooltip = tip, .active = active })).clicked) switch (i) {
            0 => if (s.cli_mode) try b.cli_stage.newSession(f) else try f.emit(.{ .new_thread = f.store.active_project }),
            1 => {
                s.side.mode = .expanded;
                s.side.expand_in_compact = true;
                c.requestFrame();
            },
            2 => try f.emit(.{ .switch_studio_mode = if (active) .chat else .board }),
            3 => try f.emit(.{ .set_cli_mode = !active }),
            4 => try f.emit(.{ .switch_studio_mode = if (active) .chat else .dag }),
            5 => try f.emit(.toggle_workspace_pane),
            else => try f.emit(.{ .switch_studio_mode = .models }),
        };
    }
    const foot = area.bottom() - 104;
    try c.box(rect(area.x + 11, top + 232, 26, 1), 0, c.palette.sidebar_border);
    try threadList(f, rect(area.x + 3, top + 238, 42, @max(0, foot - top - 242)));
    try c.box(rect(area.x + 11, foot, 26, 1), 0, c.palette.sidebar_border);
    try c.border(rect(area.x + 6, foot + 5, 36, 94), 10, c.palette.sidebar_control, c.palette.border_subtle, 1);
    if ((try w.iconButton(c, w.childId(b.id("side.utility"), 0), rect(area.x + 10, foot + 8, 28, 28), .search, .{ .tooltip = s.tr("Command palette", "命令面板") })).clicked) try f.emit(.open_command_palette);
    try themeButton(f, rect(area.x + 10, foot + 39, 28, 28));
    if ((try w.iconButton(c, b.id("side.settings"), rect(area.x + 10, foot + 70, 28, 28), .settings, .{ .tooltip = s.tr("Settings", "设置") })).clicked) try f.emit(.open_settings);
}

pub fn paint(f: *b.Frame, r: b.R) !f32 {
    const s = &f.s.side;
    const c = f.c;
    if (c.layout.focus_trap == null) for (c.events.items) |e| {
        if (e.input != .key) continue;
        if (f.s.cli_mode and e.input.key.mods.ctrl and @backingInt(e.input.key.code) == 'N') {
            try b.cli_stage.newSession(f);
        } else if (!f.s.cli_mode and e.input.key.mods.ctrl and @backingInt(e.input.key.code) == 'F') {
            s.showSearch();
        } else if (e.target == b.id("side.search") and e.input.key.code == .escape) {
            try s.search.setText("");
            s.search_open = false;
        }
    };
    if (s.focus_search and c.layout.focus_trap == null) {
        s.focus_search = false;
        c.layout.focused = b.id("side.search");
        s.search.selectAll();
    }
    var dragging = false;
    const grip = b.id("side.resize");
    for (c.events.items) |e| if (e.target == grip and e.input == .move and e.dragging) {
        dragging = true;
        s.width = std.math.clamp(e.input.move.x - r.x, 216, 380);
    };
    const compact = r.w < 590 or (f.s.workspace_open and !f.s.workspace_bottom and r.w - s.width < 490);
    if (!compact) s.expand_in_compact = false;
    const rail = s.mode == .rail or (compact and !s.expand_in_compact and !s.search_open and s.search.text().len == 0);
    const target: f32 = if (s.mode == .hidden) 0 else if (rail) 48 else @min(@max(216, s.width), @max(216, r.w - 220));
    const width_id = b.id("sidebar.width");
    if (dragging or c.pressed == grip) (try c.memory(width_id)).spring = .init(target);
    const width = @max(0, try c.spring(width_id, target));
    if (width < 1) return 0;
    const area = rect(r.x, r.y, width, r.h);
    try b.ui.glass.paintIslandGlass(c, area, 14, .sidebar);
    if (!rail and s.mode != .hidden) try c.region(grip, rect(area.right(), r.y, 10, r.h), false, .resize_horizontal);
    const clip = c.layer.clip;
    c.layer.clip = clip.intersect(area);
    defer c.layer.clip = clip;
    try c.scene.pushClip(c.pixels(area.inset(.all(1))), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;
    if (width < 150 or rail) try paintRail(f, area) else try paintShelf(f, area);
    if (s.threads.get(s.target)) |i| {
        const t = f.snap.Threads.?[i];
        const choice = try w.contextMenu(c, b.id("thread.menu"), s.anchor, &.{ f.s.tr("Rename", "重命名"), f.s.tr("Archive", "归档"), f.s.tr("Delete", "删除") }, std.math.maxInt(usize), &s.menu);
        if (choice.changed) switch (choice.index) {
            0 => {
                try s.rename.setText(t.Title);
                s.rename.selectAll();
                s.renaming = true;
            },
            1 => try f.emit(.{ .archive_thread = .{ .ThreadID = t.ID } }),
            else => try f.emit(.{ .delete_thread = .{ .ThreadID = t.ID } }),
        };
        _ = try w.popover(c, b.id("rename.pop"), s.anchor, .{ .w = 260, .h = 84 }, &s.renaming, renameContent);
    } else {
        s.menu = false;
        s.renaming = false;
    }
    return width;
}

fn paintShelf(f: *b.Frame, area: b.R) !void {
    const c = f.c;
    const s = &f.s.side;
    const width = area.w;
    var y = area.y + 10;
    const toggle = rect(area.right() - 42, y + 1, 32, 32);
    if ((try w.iconButton(c, b.id("sidebar.toggle"), toggle, .panel_left, .{ .tooltip = f.s.tr("Toggle sidebar", "切换侧栏") })).clicked) {
        s.mode = .rail;
        c.requestFrame();
    }
    const new = rect(area.x + 10, y, width - 56, 34);
    if (try flatRow(f, b.id("new.thread"), new, if (f.s.cli_mode) .plus else .square_pen, if (f.s.cli_mode) f.s.tr("New terminal", "新建终端") else f.s.tr("New thread", "新建会话"), false, 43)) {
        if (f.s.cli_mode) try b.cli_stage.newSession(f) else try f.emit(.{ .new_thread = f.store.active_project });
    }
    try c.labelStyled(rect(new.right() - 53, new.y, 46, 34), "Ctrl+N", .{ .px = 11, .mono = true, .align_x = .right, .color = c.palette.text_subtle });
    y += 36;
    if (!f.s.cli_mode and (s.search_open or s.search.text().len != 0)) {
        const field = rect(area.x + 10, y, width - 20, 32);
        try c.border(field, 9, c.palette.surface, c.palette.border_subtle, 1);
        try c.icon(.search, rect(field.x + 9, y + 8, 15, 15), c.palette.icon_muted);
        _ = try w.textInput(c, b.id("side.search"), rect(field.x + 26, y, field.w - 58, 32), &s.search, .{ .borderless = true, .placeholder = f.s.tr("Search threads", "搜索会话") });
        if ((try w.iconButton(c, b.id("side.search.clear"), rect(field.right() - 28, y + 3, 26, 26), .x, .{})).clicked) {
            try s.search.setText("");
            s.search_open = false;
            c.requestFrame();
        }
        y += 36;
    }
    y = try modeNav(f, area, y);
    if (f.s.cli_mode) {
        try c.labelWeight(rect(area.x + 15, y, area.w - 30, 26), f.s.tr("Terminals", "终端会话"), 12, .semibold, c.palette.text_muted, false);
        y += 26;
    }
    const dock_y = area.bottom() - 44;
    try threadList(f, rect(area.x + 3, y, width - 6, @max(0, dock_y - y)));
    try c.box(rect(area.x + 8, dock_y, width - 16, 1), 0, c.palette.sidebar_border);
    const settings = rect(area.x + 8, dock_y + 6, width - 144, 32);
    if (try flatRow(f, b.id("side.settings"), settings, .settings, f.s.tr("Settings", "设置"), false, 0)) try f.emit(.open_settings);
    const icons = [_]w.IconId{ .search, .folder, .sparkles };
    const tips = [_][]const u8{ f.s.tr("Command palette", "命令面板"), f.s.tr("Workspace", "工作区"), f.s.tr("Model Studio", "模型工作室") };
    for (icons, 0..) |icon, i| {
        const slot = rect(area.right() - 134 + 32 * b.num(i), dock_y + 7, 30, 30);
        const id = w.childId(b.id("side.utility"), i);
        const v = try w.iconButton(c, id, slot, icon, .{ .active = i == 1 and f.s.workspace_open, .tooltip = tips[i] });
        if (v.clicked) switch (i) {
            0 => try f.emit(.open_command_palette),
            1 => try f.emit(.toggle_workspace_pane),
            else => try f.emit(.{ .switch_studio_mode = .models }),
        };
    }
    try themeButton(f, rect(area.right() - 38, dock_y + 7, 30, 30));
}
