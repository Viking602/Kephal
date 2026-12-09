const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const general = @import("tabs_general.zig");
const advanced = @import("tabs_advanced.zig");
const rect = w.rect;
const Kind = enum { palette, picker };
const Entry = struct {
    key: u64,
    label: m.Str,
    detail: m.Str,
    icon: w.IconId,
    action: m.SettingsAction,
    score: usize,
    order: usize,
};
const builtins = [_]m.Command{
    .{ .id = "new_session", .label = "New session", .zh = "新建会话", .shortcut = "Ctrl+N" },
    .{ .id = "open_project", .label = "Open project", .zh = "打开项目" },
    .{ .id = "toggle_sidebar", .label = "Toggle sidebar", .zh = "切换侧边栏", .shortcut = "Ctrl+B" },
    .{ .id = "open_settings", .label = "Settings", .zh = "设置", .shortcut = "Ctrl+," },
};
fn fold(cp: u21) u21 {
    return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
}
/// Match whole codepoints. Prefer word starts, contiguous runs and earlier hits.
fn score(text: m.Str, query: m.Str) ?usize {
    if (query.len == 0) return 0;
    const hay = std.unicode.Utf8View.init(text) catch return null;
    const needle = std.unicode.Utf8View.init(query) catch return null;
    var src = hay.iterator();
    var pat = needle.iterator();
    var wanted = pat.nextCodepoint() orelse return 0;
    var cost: usize = 0;
    var gap: usize = 0;
    var boundary = true;
    while (src.nextCodepoint()) |cp| {
        if (fold(cp) == fold(wanted)) {
            cost += gap + @as(usize, if (gap > 0 and !boundary) 12 else 0);
            gap = 0;
            wanted = pat.nextCodepoint() orelse return cost;
        } else gap += 1;
        boundary = cp == ' ' or cp == '/' or cp == '_' or cp == '-';
    }
    return null;
}
fn append(f: *m.Frame, rows: *std.ArrayList(Entry), key: u64, label: m.Str, aliases: m.Str, detail: m.Str, icon: w.IconId, query: m.Str, action: m.SettingsAction) !void {
    const rank = score(label, query) orelse if (score(aliases, query)) |v| v + 32 else return;
    try rows.append(f.c.temp(), .{ .key = key, .label = label, .detail = detail, .icon = icon, .action = action, .score = rank, .order = rows.items.len });
}
fn before(_: void, a: Entry, b: Entry) bool {
    return if (a.score == b.score) a.order < b.order else a.score < b.score;
}
fn commands(f: *m.Frame, rows: *std.ArrayList(Entry), query: m.Str) !void {
    const s = f.s;
    for ([_][]const m.Command{ &builtins, s.data.commands }, 0..) |list, which| for (list) |cmd| {
        if (which == 0) {
            var replaced = false;
            for (s.data.commands) |custom| if (m.equal(custom.id, cmd.id)) {
                replaced = true;
                break;
            };
            if (replaced) continue;
        }
        try append(f, rows, m.keyed(m.id("command"), cmd.id), s.local(cmd.label, m.fallback(cmd.zh, cmd.label)), cmd.label, m.fallback(cmd.shortcut, s.local("Command", "命令")), .command, query, .{ .palette_execute = .{ .command = cmd.id } });
    };
    for (s.data.threads) |thread| {
        if (thread.Archived) continue;
        try append(f, rows, m.keyed(m.id("thread"), thread.ID), m.fallback(thread.Title, thread.ID), thread.ID, s.tr(.sessions), .message_square, query, .{ .palette_execute = .{ .thread = thread.ID } });
    }
    for (0..@typeInfo(m.SettingsTab).@"enum".field_names.len) |i| {
        const tab: m.SettingsTab = @fromBackingInt(@intCast(i));
        try append(f, rows, w.childId(m.id("command.tab"), i), tab.label(s.language()), try f.fmt("{s} {s}", .{ tab.label(.en), @tagName(tab) }), s.tr(.settings), tab.icon(), query, .{ .palette_execute = .{ .tab = tab } });
    }
    for (general.presets, 0..) |theme, i| try append(f, rows, w.childId(m.id("command.theme"), i), theme.label(), general.theme_names[i], s.tr(.theme), .palette, query, .{ .palette_execute = .{ .theme = theme } });
    if (query.len != 0) std.mem.sort(Entry, rows.items, {}, before);
}
fn projects(f: *m.Frame, rows: *std.ArrayList(Entry), query: m.Str) !void {
    const s = f.s;
    for ([_]bool{ true, false }) |pinned| for (s.data.projects) |project| {
        if (project.Archived or project.Pinned != pinned) continue;
        const group = if (pinned) s.local("Pinned", "已置顶") else s.local("Recent", "最近");
        try append(f, rows, m.keyed(m.id("picker.project"), project.ID), m.fallback(project.Name, project.Path), project.Path, try f.fmt("{s}   ·   {s}", .{ group, project.Path }), if (pinned) .pin else .folder, query, .{ .pick_project = project.ID });
    };
}

fn scanDirectoryCache(s: *m.SettingsState, dir_path: m.Str) void {
    const trimmed = std.mem.trim(u8, dir_path, " \t");
    if (trimmed.len == 0 or trimmed.len > s.picker_dir_cache_path.len) return;
    if (s.picker_dir_cache_len == trimmed.len and std.mem.eql(u8, s.picker_dir_cache_path[0..s.picker_dir_cache_len], trimmed)) return;
    @memcpy(s.picker_dir_cache_path[0..trimmed.len], trimmed);
    s.picker_dir_cache_len = trimmed.len;
    for (s.picker_dir_entries.items) |item| s.allocator.free(item);
    s.picker_dir_entries.clearRetainingCapacity();

    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.openDirAbsolute(io, trimmed, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        if (s.picker_dir_entries.items.len >= 48) break;
        const copy = s.allocator.dupe(u8, entry.name) catch break;
        s.picker_dir_entries.append(s.allocator, copy) catch {
            s.allocator.free(copy);
            break;
        };
    }
}

pub fn paintCommandPalette(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    // Call each frame, including while closed, to route the global shortcut.
    for (c.events.items) |e| if (e.input == .key and e.input.key.mods.ctrl and @backingInt(e.input.key.code) == 'K' and !s.picker.open and !s.palette.open) {
        try s.showPalette();
        break;
    };
    return paint(.palette, c, viewport, s);
}
pub fn paintProjectPicker(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    return paint(.picker, c, viewport, s);
}
fn dialogScrimColor(pal: ui.theme.Palette) w.Color {
    const level = std.math.clamp(pal.glass_level, 0, 1);
    var a: f32 = if (pal.dark) 0.62 else 0.28;
    if (level > 0.60) {
        const t = (level - 0.60) / 0.40;
        a *= 1.0 - 0.25 * t;
    }
    return if (pal.dark) ui.theme.rgba(6, 4, 18, a) else ui.theme.rgba(28, 24, 56, a);
}
fn paint(comptime kind: Kind, c: *w.UiContext, view: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    const state = if (kind == .palette) &s.palette else &s.picker;
    // A palette opened from Settings belongs to its focus scope, even when the
    // caller paints the three entry points consecutively at the workbench root.
    const parent = c.layer;
    const scene = c.scene;
    const colors = c.palette;
    defer {
        c.layer = parent;
        c.scene = scene;
        c.palette = colors;
    }
    if (s.open and parent == c.root) {
        const settings_trap = w.childId(m.id("settings.modal"), std.math.maxInt(usize) - 1);
        for (parent.children.items) |layer| if (layer.trap == settings_trap) {
            c.layer = layer;
            c.scene = &layer.scene;
            c.palette = s.appearancePalette(colors.dark);
            break;
        };
    }
    var f = m.Frame{ .s = s, .c = c };
    const old = c.user_data;
    c.user_data = &f;
    defer c.user_data = old;
    const size = view.inset(.all(12));
    var r = l.centered(view, @min(size.w, 660), @min(size.h, if (kind == .picker) 540 else 492));
    if (kind == .palette) r.y = view.y + @max(8, (view.h - r.h) * 0.32);
    const result = try w.glassModal(c, view, r, .{
        .id = m.id(if (kind == .palette) "palette.modal" else "picker.modal"),
        .open = &state.open,
        .radius = if (kind == .palette) 16 else 14,
        .scrim_color = dialogScrimColor(c.palette),
        .motion = .dialog,
        .content = if (kind == .palette) paletteBody else pickerBody,
    });
    if (result.dismissed and f.actions.items.len == 0) try f.emit(if (kind == .palette) .close_palette else .close_project_picker);
    return f.actions.items;
}
fn paletteBody(c: *w.UiContext, r: w.Rect) anyerror!void {
    try body(.palette, m.Frame.get(c), r);
}
fn pickerBody(c: *w.UiContext, r: w.Rect) anyerror!void {
    try body(.picker, m.Frame.get(c), r);
}

fn pickerImportTab(f: *m.Frame, inner: w.Rect, top: f32) !void {
    const c = f.c;
    const s = f.s;
    const path_key = m.id("picker.import.path");
    const default_dir = if (s.data.projects.len > 0) (std.fs.path.dirname(s.data.projects[0].Path) orelse "/") else "/";
    const path_ed = try s.editor(path_key, default_dir, false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = path_key;

    try c.labelWeight(rect(inner.x, top, inner.w, 20), s.local("Local folder path", "本地目录路径"), 12.5, .semibold, c.palette.text_muted, false);
    const up_w: f32 = 44;
    const browse_w: f32 = 96;
    const inp_r = rect(inner.x, top + 24, @max(80, inner.w - up_w - browse_w - 12), 34);
    const inp = try w.textInput(c, path_key, inp_r, path_ed, .{ .placeholder = "/path/to/project", .font = .{ .px = 12.5, .mono = true } });
    if (try l.glassButton(c, m.id("picker.import.up"), rect(inp_r.right() + 6, top + 27, up_w, 28), "..", .arrow_up, true)) {
        const cur = std.mem.trim(u8, path_ed.text(), " \t/");
        if (std.fs.path.dirname(path_ed.text())) |parent_dir| {
            try path_ed.setText(parent_dir);
        } else if (cur.len > 0) {
            try path_ed.setText("/");
        }
        s.picker_dir_scroll.offset = 0;
        c.requestFrame();
    }
    if (try l.glassButton(c, m.id("picker.import.browse"), rect(inner.right() - browse_w, top + 27, browse_w, 28), s.local("Browse…", "浏览…"), .folder_open, true)) {
        try f.emit(.project_import);
        s.picker.open = false;
        return;
    }

    // Live directory browser list
    const cur_path = std.mem.trim(u8, path_ed.text(), " \t");
    scanDirectoryCache(s, cur_path);
    const list_r = rect(inner.x, top + 66, inner.w, @max(60, inner.bottom() - (top + 66) - 44));
    try c.border(list_r, 10, c.palette.surface, c.palette.border_subtle, 1 / c.scale);
    const list_in = list_r.inset(.all(6));
    var pane = try l.Pane.begin(f, list_in, list_in.w, m.id("picker.dir.list"), &s.picker_dir_scroll);
    defer pane.restore();
    if (s.picker_dir_entries.items.len == 0) {
        try pane.note(s.local("No subdirectories found (or enter a full path above).", "未发现子目录（或请在上方输入完整路径）。"));
    }
    for (s.picker_dir_entries.items, 0..) |name, i| {
        const rr = pane.spacedRow(30, 2);
        if (rr.intersect(pane.view).isEmpty()) continue;
        const act = try c.control(w.childId(m.id("picker.dir.row"), i), rr, true);
        if (act.hovered) try c.box(rr, 6, c.palette.surface_hover);
        try c.icon(.folder, rect(rr.x + 8, rr.y + 7, 15, 15), c.palette.accent);
        try c.label(rect(rr.x + 30, rr.y, rr.w - 38, 30), name, 13, c.palette.text, false);
        if (act.clicked) {
            const sep = if (cur_path.len > 0 and cur_path[cur_path.len - 1] == '/') "" else "/";
            const next_path = try f.fmt("{s}{s}{s}", .{ cur_path, sep, name });
            try path_ed.setText(next_path);
            s.picker_dir_scroll.offset = 0;
            c.requestFrame();
        }
    }
    try pane.finish();

    const submit = try w.button(c, m.id("picker.import.submit"), rect(inner.x, inner.bottom() - 34, inner.w, 34), .{
        .label = s.local("Import folder", "导入此文件夹"),
        .leading = .folder_open,
        .variant = .primary,
        .disabled = cur_path.len == 0,
    });
    if ((submit.clicked or inp.submitted) and cur_path.len > 0) {
        try f.emit(.{ .project_import_path = .{ .path = cur_path } });
        s.picker.open = false;
    }
}

fn pickerCreateTab(f: *m.Frame, inner: w.Rect, top: f32) !void {
    const c = f.c;
    const s = f.s;
    const name_key = m.id("picker.create.name");
    const parent_key = m.id("picker.create.parent");
    const default_parent = if (s.data.projects.len > 0) (std.fs.path.dirname(s.data.projects[0].Path) orelse ".") else ".";
    const name_ed = try s.editor(name_key, "", false);
    const parent_ed = try s.editor(parent_key, default_parent, false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = name_key;

    try c.labelWeight(rect(inner.x, top, inner.w, 20), s.local("Project name", "项目名称"), 12.5, .semibold, c.palette.text_muted, false);
    const name_in = try w.textInput(c, name_key, rect(inner.x, top + 24, inner.w, 36), name_ed, .{ .placeholder = "my-new-project" });

    try c.labelWeight(rect(inner.x, top + 72, inner.w, 20), s.local("Parent directory", "父级目录"), 12.5, .semibold, c.palette.text_muted, false);
    const browse_w: f32 = 104;
    const par_in = try w.textInput(c, parent_key, rect(inner.x, top + 96, @max(80, inner.w - browse_w - 8), 36), parent_ed, .{ .placeholder = "/Users/you/Projects", .font = .{ .px = 12.5, .mono = true } });
    if (try l.glassButton(c, m.id("picker.create.browse"), rect(inner.right() - browse_w, top + 100, browse_w, 28), s.local("Browse…", "选择目录…"), .folder_open, true)) {
        try f.emit(.project_create);
        s.picker.open = false;
        return;
    }

    const name_trim = std.mem.trim(u8, name_ed.text(), " \t");
    const parent_trim = std.mem.trim(u8, parent_ed.text(), " \t");
    if (name_trim.len > 0) {
        const preview_path = try f.fmt("{s}/{s}", .{ m.fallback(parent_trim, "."), name_trim });
        try c.labelStyled(rect(inner.x, top + 144, inner.w, 22), preview_path, .{ .px = 12, .mono = true, .color = c.palette.text_muted });
    }

    const submit = try w.button(c, m.id("picker.create.submit"), rect(inner.x, inner.bottom() - 34, inner.w, 34), .{
        .label = s.local("Create project", "创建新项目"),
        .leading = .folder_plus,
        .variant = .primary,
        .disabled = name_trim.len == 0,
    });
    if ((submit.clicked or name_in.submitted or par_in.submitted) and name_trim.len > 0) {
        try f.emit(.{ .project_create_named = .{ .parent_dir = m.fallback(parent_trim, "."), .name = name_trim } });
        s.picker.open = false;
    }
}

fn pickerCloneTab(f: *m.Frame, inner: w.Rect, top: f32) !void {
    const c = f.c;
    const s = f.s;
    const url_key = m.id("picker.clone.url");
    const dir_key = m.id("picker.clone.dir");
    const default_parent = if (s.data.projects.len > 0) (std.fs.path.dirname(s.data.projects[0].Path) orelse "") else "";
    const url_ed = try s.editor(url_key, "", false);
    const dir_ed = try s.editor(dir_key, default_parent, false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = url_key;

    try c.labelWeight(rect(inner.x, top, inner.w, 20), s.local("Git repository URL", "Git 仓库地址"), 12.5, .semibold, c.palette.text_muted, false);
    const url_in = try w.textInput(c, url_key, rect(inner.x, top + 24, inner.w, 36), url_ed, .{ .placeholder = "https://github.com/org/repo.git", .font = .{ .px = 12.5, .mono = true } });

    try c.labelWeight(rect(inner.x, top + 72, inner.w, 20), s.local("Destination directory (optional)", "目标目录（留空则弹出目录选择器）"), 12.5, .semibold, c.palette.text_muted, false);
    const dir_in = try w.textInput(c, dir_key, rect(inner.x, top + 96, inner.w, 36), dir_ed, .{ .placeholder = "/Users/you/Projects", .font = .{ .px = 12.5, .mono = true } });

    try c.label(rect(inner.x, top + 144, inner.w, 20), s.local("Supports HTTPS and SSH Git URLs.", "支持 HTTPS 与 SSH 协议的 Git 仓库地址。"), 12, c.palette.text_muted, false);

    const url_trim = std.mem.trim(u8, url_ed.text(), " \t");
    const dir_trim = std.mem.trim(u8, dir_ed.text(), " \t");
    const submit = try w.button(c, m.id("picker.clone.submit"), rect(inner.x, inner.bottom() - 34, inner.w, 34), .{
        .label = s.local("Clone repository", "克隆仓库"),
        .leading = .git_branch,
        .variant = .primary,
        .disabled = url_trim.len == 0,
    });
    if ((submit.clicked or url_in.submitted or dir_in.submitted) and url_trim.len > 0) {
        // Also mirror into clone.url so legacy .project_clone consumers stay synchronized
        try (try s.editor(m.id("clone.url"), "", false)).setText(url_trim);
        try f.emit(.{ .project_clone_repo = .{ .url = url_trim, .parent_dir = dir_trim } });
        s.picker.open = false;
    }
}

fn body(comptime kind: Kind, f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const picker = kind == .picker;
    const state = if (picker) &s.picker else &s.palette;
    const search_id = m.id(if (picker) "picker.search" else "palette.search");
    const inner = r.inset(.all(16));
    try c.label(rect(inner.x, inner.y, inner.w - 54, 30), if (picker) s.local("Open project", "打开项目") else s.local("Command palette", "命令面板"), 20, c.palette.text, false);
    if ((try w.button(c, w.childId(search_id, 1), rect(inner.right() - 49, inner.y, 49, 28), .{ .variant = .ghost, .label = "Esc" })).clicked) {
        state.open = false;
        return;
    }

    var content_top = inner.y + 40;
    if (picker) {
        const tabs = [_]m.Str{
            s.local("Recent", "最近项目"),
            s.local("Import folder", "导入目录"),
            s.local("Create new", "新建项目"),
            s.local("Clone repo", "克隆仓库"),
        };
        const pick_tab = try w.segmentedControl(c, m.id("picker.tabs"), rect(inner.x, content_top, inner.w, 32), &tabs, s.picker_tab);
        if (pick_tab.changed) {
            s.picker_tab = @intCast(pick_tab.index);
            c.requestFrame();
        }
        content_top += 40;
        switch (s.picker_tab) {
            1 => return pickerImportTab(f, inner, content_top),
            2 => return pickerCreateTab(f, inner, content_top),
            3 => return pickerCloneTab(f, inner, content_top),
            else => {},
        }
    }

    const query = try s.editor(search_id, "", false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = search_id;
    const input = try w.textInput(c, search_id, rect(inner.x, content_top, inner.w, 38), query, .{ .placeholder = if (picker) s.local("Search projects or paths…", "搜索项目或路径…") else s.local("Search commands, sessions, settings, themes…", "搜索命令、会话、设置、主题…") });
    if (input.changed) {
        state.first = 0;
        state.selected = 0;
    }
    var rows: std.ArrayList(Entry) = .empty;
    const trimmed = std.mem.trim(u8, query.text(), " \t");
    if (picker) try projects(f, &rows, trimmed) else try commands(f, &rows, trimmed);
    const top = content_top + 48;
    const footer: f32 = if (picker) 84 else 0;
    const area = rect(inner.x, top, inner.w, @max(0, inner.bottom() - footer - top));
    const visible = @min(rows.items.len, @as(usize, @intFromFloat(@max(0, @floor(area.h / 42)))));
    state.selected = @min(state.selected, rows.items.len -| 1);
    state.first = @min(state.first, rows.items.len - visible);
    var execute = false;
    for (c.events.items) |e| {
        if (c.layer.trap == null or c.layer.trap != c.layout.focus_trap or visible == 0) continue;
        if (e.input == .scroll and area.contains(e.input.scroll.at)) {
            const delta: usize = @intFromFloat(@max(1, @round(@abs(e.input.scroll.dy) / 42)));
            state.first = if (e.input.scroll.dy < 0) state.first -| delta else @min(rows.items.len - visible, state.first +| delta);
            state.selected = std.math.clamp(state.selected, state.first, state.first + visible - 1);
        }
        if (e.input != .key) continue;
        switch (e.input.key.code) {
            .up, .down => {
                state.selected = if (e.input.key.code == .up) (state.selected + rows.items.len - 1) % rows.items.len else (state.selected + 1) % rows.items.len;
                state.first = std.math.clamp(state.first, state.selected -| (visible - 1), state.selected);
                _ = c.layout.setFocus(search_id);
            },
            .enter => if (e.target == search_id) {
                execute = true;
            },
            else => {},
        }
    }
    if (rows.items.len == 0) try c.label(area, s.local("No matches", "没有匹配结果"), 14, c.palette.text_muted, true);
    for (rows.items[state.first..][0..visible], 0..) |item, i| {
        const row = rect(area.x, top + l.num(i) * 42, area.w, 40);
        const v = try c.control(item.key, row, true);
        const active = state.first + i == state.selected;
        try c.border(row, 8, if (active) c.palette.accent_surface else if (v.hovered) c.palette.surface_hover else @splat(0), if (v.focused) c.palette.focus else @splat(0), 1);
        try c.icon(item.icon, rect(row.x + 10, row.y + 10, 18, 18), if (active) c.palette.accent else c.palette.icon_muted);
        const detail_w = @min(row.w * 0.45, if (picker) @as(f32, 280) else 130);
        try c.label(rect(row.x + 38, row.y, row.w - detail_w - 48, row.h), item.label, 14, c.palette.text, false);
        try c.label(rect(row.right() - detail_w, row.y, detail_w - 6, row.h), item.detail, 12, c.palette.text_muted, false);
        if (v.clicked) {
            state.selected = state.first + i;
            execute = true;
        }
    }
    if (picker) {
        const open = try w.button(c, m.id("picker.open"), rect(inner.x, inner.bottom() - 78, inner.w, 32), .{ .label = s.local("Open", "打开"), .leading = .folder_open, .disabled = rows.items.len == 0 });
        execute = execute or open.clicked;
        try advanced.projectButtons(f, rect(inner.x, inner.bottom() - 36, inner.w, 36), m.id("picker.actions"));
        if (f.actions.items.len != 0) {
            state.open = false;
            return;
        }
    }
    if (execute and rows.items.len > 0) {
        try f.emit(rows.items[state.selected].action);
        state.open = false;
    }
}
