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
    if (s.picker_dir_cache_len == trimmed.len and std.mem.eql(u8, s.picker_dir_cache_path[0..s.picker_dir_cache_len], trimmed)) return;
    for (s.picker_dir_entries.items) |item| s.allocator.free(item);
    s.picker_dir_entries.clearRetainingCapacity();

    s.picker_dir_cache_len = 0;
    if (trimmed.len == 0 or trimmed.len > s.picker_dir_cache_path.len) return;
    @memcpy(s.picker_dir_cache_path[0..trimmed.len], trimmed);
    s.picker_dir_cache_len = trimmed.len;
    const io = std.Io.Threaded.global_single_threaded.io();
    if (!std.fs.path.isAbsolute(trimmed)) return;
    var dir = std.Io.Dir.openDirAbsolute(io, trimmed, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        const copy = s.allocator.dupe(u8, entry.name) catch break;
        s.picker_dir_entries.append(s.allocator, copy) catch {
            s.allocator.free(copy);
            break;
        };
    }
    std.mem.sort([]u8, s.picker_dir_entries.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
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
    if (!state.open and c.state.get(w.childId(m.id(if (kind == .palette) "palette.modal" else "picker.modal"), std.math.maxInt(usize) - 2)) == null) return &.{};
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
    const top: f32 = if (kind == .palette) 110 else 84;
    const width = @min(@max(0, view.w - 40), if (kind == .palette) @as(f32, 600) else 560);
    const q = try s.editor(m.id(if (kind == .picker) "picker.search" else "palette.search"), "", false);
    var content_height: f32 = 0;
    if (kind == .palette) {
        var rows: std.ArrayList(Entry) = .empty;
        try commands(&f, &rows, std.mem.trim(u8, q.text(), " \t"));
        const target = 78 + @min(360, @max(54, resultHeight(rows.items)));
        content_height = try c.tween(m.id("palette.height"), target, 0.18, .easeOutCubic);
    } else content_height = switch (s.picker_tab) {
        0 => 94 + 36 + 54 * l.num(@max(1, (try sources(&f, q.text())).len)),
        1 => 52 + 80 + @min(286, @max(68, l.num(s.picker_dir_entries.items.len) * 34)) + 52,
        else => 286,
    };
    const height = @min(content_height, @max(0, view.h - top - 16));
    const r = rect(view.x + (view.w - width) / 2, view.y + top, width, height);
    const result = try w.glassModal(c, view, r, .{
        .id = m.id(if (kind == .palette) "palette.modal" else "picker.modal"),
        .open = &state.open,
        .radius = if (kind == .palette) 16 else 14,
        .scrim_color = dialogScrimColor(c.palette),
        .motion = .dialog,
        .dialog_material = true,
        .shadow_y = if (kind == .palette) 30 else 16,
        .shadow_blur = if (kind == .palette) 80 else 40,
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
    const inp_r = rect(inner.x, top + 24, @max(80, inner.w - up_w - browse_w - 12), 32);
    const inp = try w.textInput(c, path_key, inp_r, path_ed, .{ .placeholder = "/path/to/project", .font = .{ .px = 12.5, .mono = true } });
    if (try l.glassButton(c, m.id("picker.import.up"), rect(inp_r.right() + 6, top + 24, up_w, 32), "..", .arrow_up, true)) {
        if (std.fs.path.dirname(path_ed.text())) |parent_dir| {
            // setText replaces its backing buffer, so own the substring first.
            try path_ed.setText(try c.temp().dupe(u8, parent_dir));
        }
        s.picker_dir_scroll.offset = 0;
        c.requestFrame();
    }
    if (try l.glassButton(c, m.id("picker.import.browse"), rect(inner.right() - browse_w, top + 24, browse_w, 32), s.local("Browse…", "浏览…"), .folder_open, true)) {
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
    {
        var pane = try l.Pane.begin(f, list_in, list_in.w, m.id("picker.dir.list"), &s.picker_dir_scroll);
        defer pane.restore();
        if (s.picker_dir_entries.items.len == 0) {
            try pane.note(s.local("No subdirectories found (or enter a full path above).", "未发现子目录（或请在上方输入完整路径）。"));
        }
        const first_y = pane.y;
        const entries = s.picker_dir_entries.items;
        const first = @min(entries.len, @as(usize, @intFromFloat(@max(0, @floor((pane.view.y - first_y) / 34)))));
        const last = @min(entries.len, first + @as(usize, @intFromFloat(@ceil(pane.view.h / 34))) + 1);
        pane.y += l.num(first) * 34;
        for (entries[first..last], first..) |name, i| {
            const rr = pane.spacedRow(34, 0);
            if (rr.intersect(pane.view).isEmpty()) continue;
            const act = try c.control(w.childId(m.id("picker.dir.row"), i), rr, true);
            if (act.hovered) try c.box(rr, 6, c.palette.surface_hover);
            try c.icon(.folder, rect(rr.x + 8, rr.y + 7, 15, 15), c.palette.accent);
            try c.label(rect(rr.x + 30, rr.y, rr.w - 38, 30), name, 13, c.palette.text, false);
            if (act.clicked) {
                const next_path = try std.fs.path.join(c.temp(), &.{ cur_path, name });
                try path_ed.setText(next_path);
                s.picker_dir_scroll.offset = 0;
                c.requestFrame();
            }
        }
        if (entries.len > 0) pane.y = first_y + l.num(entries.len) * 34;
        try pane.finish();
    }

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
    const name_in = try w.textInput(c, name_key, rect(inner.x, top + 24, inner.w, 32), name_ed, .{ .placeholder = "my-new-project" });

    try c.labelWeight(rect(inner.x, top + 70, inner.w, 20), s.local("Parent directory", "父级目录"), 12.5, .semibold, c.palette.text_muted, false);
    const browse_w: f32 = 104;
    const par_in = try w.textInput(c, parent_key, rect(inner.x, top + 94, @max(80, inner.w - browse_w - 8), 32), parent_ed, .{ .placeholder = "/Users/you/Projects", .font = .{ .px = 12.5, .mono = true } });
    if (try l.glassButton(c, m.id("picker.create.browse"), rect(inner.right() - browse_w, top + 94, browse_w, 32), s.local("Browse…", "选择目录…"), .folder_open, true)) {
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
    const github = s.picker_tab == 4;
    const url_key = if (github) m.id("picker.github.repo") else m.id("picker.clone.url");
    const dir_key = m.id("picker.clone.dir");
    const default_parent = if (s.data.projects.len > 0) (std.fs.path.dirname(s.data.projects[0].Path) orelse "") else "";
    const url_ed = try s.editor(url_key, "", false);
    const dir_ed = try s.editor(dir_key, default_parent, false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = url_key;

    try c.labelWeight(rect(inner.x, top, inner.w, 20), if (github) s.local("GitHub repository", "GitHub 仓库") else s.local("Git repository URL", "Git 仓库地址"), 12.5, .semibold, c.palette.text_muted, false);
    const url_in = try w.textInput(c, url_key, rect(inner.x, top + 24, inner.w, 32), url_ed, .{ .placeholder = if (github) "owner/repository" else "https://github.com/org/repo.git", .font = .{ .px = 12.5, .mono = true } });

    try c.labelWeight(rect(inner.x, top + 70, inner.w, 20), s.local("Destination directory (optional)", "目标目录（留空则弹出目录选择器）"), 12.5, .semibold, c.palette.text_muted, false);
    const dir_in = try w.textInput(c, dir_key, rect(inner.x, top + 94, inner.w, 32), dir_ed, .{ .placeholder = "/Users/you/Projects", .font = .{ .px = 12.5, .mono = true } });

    try c.label(rect(inner.x, top + 144, inner.w, 20), s.local("Supports HTTPS and SSH Git URLs.", "支持 HTTPS 与 SSH 协议的 Git 仓库地址。"), 12, c.palette.text_muted, false);

    const raw = std.mem.trim(u8, url_ed.text(), " \t");
    const url_trim = if (github and raw.len > 0 and std.mem.indexOf(u8, raw, ":") == null) try f.fmt("https://github.com/{s}.git", .{raw}) else raw;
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

fn groupName(s: *m.SettingsState, e: Entry) m.Str {
    return switch (e.action.palette_execute) {
        .command => s.local("Commands", "命令"),
        .thread => s.tr(.sessions),
        .tab => s.tr(.settings),
        .theme => s.tr(.theme),
    };
}
fn resultHeight(entries: []const Entry) f32 {
    var height: f32 = 0;
    for (entries, 0..) |entry, i| {
        if (i == 0 or std.meta.activeTag(entry.action.palette_execute) != std.meta.activeTag(entries[i - 1].action.palette_execute)) height += 23;
        height += 34;
    }
    return height;
}

const Source = struct { page: u8, title: m.Str, detail: m.Str, icon: w.IconId };
fn sources(f: *m.Frame, q: m.Str) ![]const Source {
    const s = f.s;
    var list: std.ArrayList(Source) = .empty;
    const all = [_]Source{
        .{ .page = 1, .title = s.local("Local folder", "本地文件夹"), .detail = s.local("Open an existing folder as a project", "选择已有文件夹作为项目"), .icon = .folder_open },
        .{ .page = 2, .title = s.local("Create project", "新建项目"), .detail = s.local("Create a new project folder", "创建新的项目文件夹"), .icon = .folder_plus },
        .{ .page = 3, .title = s.local("Clone Git URL", "克隆 Git 仓库"), .detail = s.local("Clone a repository from its Git URL", "通过 Git URL 克隆仓库"), .icon = .git_branch },
        .{ .page = 4, .title = "GitHub", .detail = s.local("Open a GitHub repository", "打开 GitHub 仓库"), .icon = .git_branch },
    };
    for (all) |src| if (score(src.title, q) != null or score(src.detail, q) != null) try list.append(f.c.temp(), src);
    return list.items;
}

fn body(comptime kind: Kind, f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const picker = kind == .picker;
    const state = if (picker) &s.picker else &s.palette;
    const search_id = m.id(if (picker) "picker.search" else "palette.search");
    const header = rect(r.x, r.y, r.w, if (picker) 52 else 48);
    const footer = rect(r.x, r.bottom() - (if (picker) @as(f32, 42) else 30), r.w, if (picker) 42 else 30);
    const area = rect(r.x + 10, header.bottom(), r.w - 20, footer.y - header.bottom());
    const inner = rect(area.x, area.y, area.w, footer.bottom() - area.y - 6);
    try c.box(rect(r.x, header.bottom() - 1, r.w, 1), 0, c.palette.border_subtle);
    try c.box(rect(r.x, footer.y, r.w, 1), 0, c.palette.border_subtle);
    const kbd = rect(header.right() - 46, header.y + (header.h - 22) / 2, 32, 22);
    try w.keycap(c, kbd, "Esc");
    if ((try c.control(w.childId(search_id, 1), kbd, true)).clicked) {
        state.open = false;
        return;
    }
    if (picker and s.picker_focus_page != s.picker_tab) {
        s.picker_focus_page = s.picker_tab;
        c.layer.initial_focus = switch (s.picker_tab) {
            1 => m.id("picker.import.path"),
            2 => m.id("picker.create.name"),
            3 => m.id("picker.clone.url"),
            4 => m.id("picker.github.repo"),
            else => search_id,
        };
    }
    if (picker and s.picker_tab != 0) {
        const back = rect(header.x + 12, header.y + 12, 28, 28);
        if ((try c.control(m.id("picker.back"), back, true)).clicked) {
            s.picker_tab = 0;
            c.requestFrame();
            return;
        }
        try c.icon(.arrow_left, l.centered(back, 15, 15), c.palette.text);
        const names = [_]m.Str{ "", s.local("Local folder", "本地文件夹"), s.local("Create project", "新建项目"), s.local("Clone Git URL", "克隆 Git 仓库"), "GitHub" };
        try c.labelWeight(header.inset(.{ .left = 46, .right = 62 }), names[@min(4, s.picker_tab)], 14, .semibold, c.palette.text, false);
        const slide = try l.PageSlide.begin(c, m.id("picker.slide"), s.picker_tab, 16, 0.22);
        defer slide.finish(c);
        switch (s.picker_tab) {
            1 => try pickerImportTab(f, inner, area.y + 8),
            2 => try pickerCreateTab(f, inner, area.y + 8),
            else => try pickerCloneTab(f, inner, area.y + 8),
        }
        return;
    }
    try c.icon(.search, rect(header.x + 14, header.y + (header.h - 15) / 2, 15, 15), c.palette.icon_muted);
    const query = try s.editor(search_id, "", false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = search_id;
    const input = try w.textInput(c, search_id, header.inset(.{ .left = 31, .right = 52 }), query, .{ .placeholder = if (picker) s.local("Find a project source…", "搜索项目来源…") else s.local("Jump to session or run a command…", "跳转会话或执行命令…"), .borderless = true, .font = .{ .px = 14 } });
    if (input.changed) {
        c.requestFrame();
        state.selected = 0;
        state.first = 0;
        s.palette_scroll.offset = 0;
    }
    const trimmed = std.mem.trim(u8, query.text(), " \t");
    var rows: std.ArrayList(Entry) = .empty;
    const items = if (picker) try sources(f, trimmed) else &.{};
    if (!picker) try commands(f, &rows, trimmed);
    const count = if (picker) items.len else rows.items.len;
    state.selected = @min(state.selected, count -| 1);
    var execute = false;
    var keyboard = false;
    for (c.events.items) |e| {
        if (c.layer.trap != c.layout.focus_trap or e.input != .key or count == 0) continue;
        switch (e.input.key.code) {
            .up, .down => {
                state.selected = if (e.input.key.code == .up) (state.selected + count - 1) % count else (state.selected + 1) % count;
                keyboard = true;
            },
            .enter => if (e.target == search_id) {
                execute = true;
            },
            else => {},
        }
    }
    try c.labelWeight(footer.inset(.symmetric(14, 0)), s.local("↑ ↓  Navigate      Enter  Select      Esc  Close", "↑ ↓  导航      Enter  选择      Esc  关闭"), 11, .medium, c.palette.text_subtle, false);
    if (count == 0) {
        try c.label(area, s.local("No matches", "没有匹配结果"), 13, c.palette.text_muted, true);
        if (picker) return;
    }
    if (picker) {
        const slide = try l.PageSlide.begin(c, m.id("picker.slide"), 0, 16, 0.22);
        defer slide.finish(c);
        try c.labelWeight(rect(area.x + 8, area.y, area.w - 16, 30), s.local("Sources", "来源"), 12, .medium, c.palette.text_subtle, false);
        const src_first = c.scene.items.items.len;
        var src_hl_rel: ?w.Rect = null;
        for (items, 0..) |item, i| {
            const row = rect(area.x, area.y + 30 + l.num(i) * 54, area.w, 52);
            const hit = try c.control(w.childId(m.id("picker.tabs"), item.page), row, true);
            if (hit.hovered or (src_hl_rel == null and i == state.selected)) {
                src_hl_rel = rect(0, 30 + l.num(i) * 54, area.w, 52);
            }
            const tile = rect(row.x + 8, row.y + 11, 30, 30);
            try c.box(tile, 8, c.palette.accent_surface);
            if (item.page == 4) try c.brandSlug("github", l.centered(tile, 15, 15), c.palette.text) else try c.icon(item.icon, l.centered(tile, 15, 15), c.palette.accent);
            try c.labelWeight(rect(tile.right() + 10, row.y + 5, row.w - 80, 20), item.title, 13.5, .semibold, c.palette.text, false);
            try c.label(rect(tile.right() + 10, row.y + 26, row.w - 80, 18), item.detail, 12, c.palette.text_muted, false);
            try c.icon(.chevron_right, rect(row.right() - 24, row.y + 20, 12, 12), c.palette.icon_muted);
            if (hit.clicked or (execute and i == state.selected)) {
                s.picker_tab = item.page;
                state.selected = 0;
                c.requestFrame();
                break;
            }
        }
        const src_hl = try c.slidingHighlight(m.id("picker.sources.hl"), src_hl_rel, keyboard or c.focus_visible);
        if (src_hl.alpha > 0.01 and !src_hl.r.isEmpty()) {
            const before_hl = c.scene.items.items.len;
            const hl_r = rect(area.x + src_hl.r.x, area.y + src_hl.r.y, src_hl.r.w, src_hl.r.h);
            try c.box(hl_r, 8, ui.theme.withAlpha(c.palette.surface_hover, c.palette.surface_hover[3] * src_hl.alpha));
            const slice = c.scene.items.items[src_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_hl - src_first);
        }
        return;
    }
    if (keyboard) {
        const bottom = resultHeight(rows.items[0 .. state.selected + 1]);
        s.palette_scroll.offset = @max(0, @min(bottom - 34, @max(s.palette_scroll.offset, bottom - area.h)));
    }
    var pane = try l.Pane.begin(f, area, area.w, m.id("palette.results"), &s.palette_scroll);
    defer pane.restore();
    const filter = m.id(trimmed);
    const changed = s.palette_filter != 0 and s.palette_filter != filter;
    s.palette_filter = filter;
    if (changed) {
        s.palette_filtered_at = c.now;
        s.palette_exit_count = 0;
        for (s.palette_rows[0..s.palette_row_count]) |old| {
            for (rows.items) |entry| {
                if (entry.key == old.key) break;
            } else {
                s.palette_exits[s.palette_exit_count] = old;
                s.palette_exit_count += 1;
            }
        }
    }
    const age = c.now - s.palette_filtered_at;
    if (s.palette_exit_count > 0 and age < 0.065 and !c.paused() and !c.instant_transition) {
        var all: std.ArrayList(Entry) = .empty;
        try commands(f, &all, "");
        for (s.palette_exits[0..s.palette_exit_count]) |old| {
            for (all.items) |entry| if (entry.key == old.key) {
                const r0 = rect(pane.body.x, area.y + old.y, pane.body.w, 34);
                const first = c.scene.items.items.len;
                const clips = c.scene.clips.items.len;
                try commandRow(c, entry, r0, false);
                c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, @floatCast(1 - age / 0.065));
                break;
            };
        }
        c.animate();
    } else s.palette_exit_count = 0;
    const previous = s.palette_rows;
    const prior_count = s.palette_row_count;
    s.palette_row_count = 0;
    const rows_first = c.scene.items.items.len;
    var pal_hl_rel: ?w.Rect = null;
    var pal_hl_hovered = false;
    for (rows.items, 0..) |item, i| {
        if (i == 0 or std.meta.activeTag(item.action.palette_execute) != std.meta.activeTag(rows.items[i - 1].action.palette_execute)) {
            const group = pane.spacedRow(23, 0);
            if (!group.intersect(area).isEmpty()) try c.labelWeight(group.inset(.symmetric(8, 0)), groupName(s, item), 10.5, w.numericWeight(650), c.palette.text_subtle, false);
        }
        var row = pane.spacedRow(34, 0);
        if (row.intersect(area).isEmpty()) continue;
        const mem = try c.memory(w.childId(item.key, m.id("palette.row.motion")));
        if (changed) {
            const prior = for (previous[0..prior_count]) |old| {
                if (old.key == item.key) break area.y + old.y - row.y;
            } else @as(f32, 6);
            mem.tween = .init(prior, 0, 0.18, .easeOutCubic);
        }
        if (mem.tween) |*tw| {
            if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(c.dt)) c.animate();
            row.y += @floatCast(tw.value);
        }
        if (s.palette_row_count < s.palette_rows.len) {
            s.palette_rows[s.palette_row_count] = .{ .key = item.key, .y = row.y - area.y };
            s.palette_row_count += 1;
        }
        const hit = try c.control(item.key, row, true);
        if (hit.hovered) {
            pal_hl_rel = rect(row.x - area.x, row.y - area.y, row.w, row.h);
            pal_hl_hovered = true;
        } else if (!pal_hl_hovered and state.selected == i) {
            pal_hl_rel = rect(row.x - area.x, row.y - area.y, row.w, row.h);
        }
        try commandRow(c, item, row, false);
        if (hit.clicked) {
            state.selected = i;
            execute = true;
        }
    }
    const pal_hl = try c.slidingHighlight(m.id("palette.rows.hl"), pal_hl_rel, keyboard or c.focus_visible);
    if (pal_hl.alpha > 0.01 and !pal_hl.r.isEmpty()) {
        const before_hl = c.scene.items.items.len;
        const hl_r = rect(area.x + pal_hl.r.x, area.y + pal_hl.r.y, pal_hl.r.w, pal_hl.r.h);
        try c.box(hl_r, 8, ui.theme.withAlpha(c.palette.accent_surface, c.palette.accent_surface[3] * pal_hl.alpha));
        const slice = c.scene.items.items[rows_first..];
        std.mem.rotate(@TypeOf(slice[0]), slice, before_hl - rows_first);
    }
    try pane.finish();
    if (execute) {
        try f.emit(rows.items[state.selected].action);
        state.open = false;
    }
}

fn commandRow(c: *w.UiContext, item: Entry, row: w.Rect, active: bool) !void {
    if (active) try c.box(row, 8, c.palette.accent_surface);
    try c.icon(item.icon, rect(row.x + 8, row.y + 9.5, 15, 15), c.palette.icon_muted);
    try c.labelWeight(row.inset(.{ .left = 32, .right = row.w * 0.25 }), item.label, 13, w.numericWeight(540), c.palette.text, false);
    try c.labelStyled(row.inset(.{ .left = row.w * 0.75, .right = 8 }), item.detail, .{ .px = 11, .align_x = .right, .color = c.palette.text_muted });
}
