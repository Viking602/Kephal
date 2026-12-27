const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const git = @import("project_git.zig");
const matches = @import("settings_modal.zig").matches;
const pcol = m.protocol;
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
const alpha = ui.theme.withAlpha;

pub fn projectButtons(f: *m.Frame, r: w.Rect, group: u64) !void {
    const s = f.s;
    const c = f.c;
    const labels = [_]m.Str{ s.local("Import folder", "导入文件夹"), s.local("Create new", "新建项目"), s.local("Clone repo", "克隆仓库") };
    const icons = [_]w.IconId{ .folder_open, .plus, .git_branch };
    const actions = [_]m.SettingsAction{ .project_import, .project_create, .project_clone };
    var widths: [3]f32 = undefined;
    var total: f32 = 16;
    for (labels, icons, &widths) |label, icon, *width| {
        width.* = try l.buttonWidth(c, label, icon);
        total += width.*;
    }
    var x = r.x;
    for (labels, icons, actions, widths, 0..) |label, icon, action, width, i| {
        const btn = if (total <= r.w)
            rect(x, r.y + (r.h - 28) / 2, width, 28)
        else
            l.column(rect(r.x, r.y + (r.h - 28) / 2, r.w, 28), i, 3, 8);
        x += width + 8;
        const clicked = if (i == 0)
            try l.accentButton(c, w.childId(group, i), btn, label, icon, true)
        else
            try l.glassButton(c, w.childId(group, i), btn, label, icon, true);
        if (clicked) try f.emit(action);
    }
}

const ProjectSwatch = struct { key: m.Str, light_bg: u24, light_fg: u24, dark_bg: u24, dark_fg: u24 };
const project_swatches = [_]ProjectSwatch{
    .{ .key = "rose", .light_bg = 0xF4DDE1, .light_fg = 0x9B354B, .dark_bg = 0x3E2A34, .dark_fg = 0xE2A7B4 },
    .{ .key = "blue", .light_bg = 0xE3EBF9, .light_fg = 0x375D97, .dark_bg = 0x28364C, .dark_fg = 0xA6BCE4 },
    .{ .key = "emerald", .light_bg = 0xDFF0E5, .light_fg = 0x326C4D, .dark_bg = 0x273A32, .dark_fg = 0x98CBAE },
    .{ .key = "violet", .light_bg = 0xEDE6F6, .light_fg = 0x6E4D96, .dark_bg = 0x362D47, .dark_fg = 0xC3B0DF },
    .{ .key = "orange", .light_bg = 0xF6E7DA, .light_fg = 0x984A2D, .dark_bg = 0x3E3028, .dark_fg = 0xE0AD8F },
    .{ .key = "cyan", .light_bg = 0xDFEDF4, .light_fg = 0x35647C, .dark_bg = 0x283A47, .dark_fg = 0x98C8DB },
    .{ .key = "amber", .light_bg = 0xF6EDD0, .light_fg = 0x795417, .dark_bg = 0x3A3325, .dark_fg = 0xDCC486 },
    .{ .key = "teal", .light_bg = 0xDDEFEA, .light_fg = 0x2B685D, .dark_bg = 0x293C3A, .dark_fg = 0x97C9BD },
};

const ProjectSymbol = struct { key: m.Str, icon: w.IconId };
const project_symbols = [_]ProjectSymbol{
    .{ .key = "folder", .icon = .folder },
    .{ .key = "code", .icon = .code },
    .{ .key = "terminal", .icon = .terminal },
    .{ .key = "rocket", .icon = .rocket },
    .{ .key = "globe", .icon = .globe },
    .{ .key = "layers", .icon = .layers },
    .{ .key = "cpu", .icon = .cpu },
    .{ .key = "sparkles", .icon = .sparkles },
    .{ .key = "database", .icon = .database },
    .{ .key = "box", .icon = .box },
    .{ .key = "wrench", .icon = .wrench },
    .{ .key = "flame", .icon = .flame },
};

fn swatchFor(color_key: m.Str, fallback_name: m.Str) ProjectSwatch {
    for (project_swatches) |sw| if (std.ascii.eqlIgnoreCase(sw.key, color_key)) return sw;
    return project_swatches[@intCast(m.id(fallback_name) % project_swatches.len)];
}

fn symbolIcon(name: m.Str) w.IconId {
    for (project_symbols) |sym| if (std.ascii.eqlIgnoreCase(sym.key, name)) return sym.icon;
    return .folder;
}

pub fn paintProjectBadge(c: *w.UiContext, r: w.Rect, project: pcol.Project) !void {
    const ic = project.Icon orelse pcol.ProjectIcon{};
    const sw = swatchFor(ic.color, m.fallback(project.Name, project.Path));
    const bg = ui.theme.hex(if (c.palette.dark) sw.dark_bg else sw.light_bg);
    const fg = ui.theme.hex(if (c.palette.dark) sw.dark_fg else sw.light_fg);
    try c.border(r, r.h * 0.28, bg, alpha(fg, 0.22), 1 / c.scale);
    if (m.equal(ic.kind, "lucide")) {
        try c.icon(symbolIcon(ic.name), l.centered(r, r.w * 0.56, r.h * 0.56), fg);
    } else {
        const src = m.fallback(ic.text, m.fallback(project.Name, "P"));
        const name = std.unicode.Utf8View.init(src) catch return;
        var letters = name.iterator();
        const mono = letters.peek(2);
        try c.labelWeight(r, mono, r.h * 0.44, .bold, fg, true);
    }
}

const ProjectPopCtx = struct {
    frame: *m.Frame,
    project: pcol.Project,
};

fn projectIconPopoverBody(c: *w.UiContext, r: w.Rect) !void {
    const ctx: *ProjectPopCtx = @ptrCast(@alignCast(c.user_data.?));
    const f = ctx.frame;
    const s = f.s;
    const proj = ctx.project;
    const cur = proj.Icon orelse pcol.ProjectIcon{ .kind = "monogram", .name = "folder" };
    const inner = r.inset(.all(12));
    var y = inner.y;

    const kind_idx: usize = if (m.equal(cur.kind, "lucide")) 1 else 0;
    const seg = try w.segmentedControl(c, id("proj.icon.kind"), rect(inner.x, y, inner.w, 28), &.{ s.local("Monogram", "字母徽标"), s.local("Symbol", "图标符号") }, kind_idx);
    if (seg.changed) {
        var next = cur;
        next.kind = if (seg.index == 1) "lucide" else "monogram";
        if (seg.index == 1 and next.name.len == 0) next.name = "folder";
        try f.emit(.{ .project_update = .{ .ProjectID = proj.ID, .Icon = next } });
    }
    y += 36;

    // 8 Color Swatches
    try c.labelWeight(rect(inner.x, y, inner.w, 16), s.local("Color", "颜色"), 11.5, .medium, c.palette.text_subtle, false);
    y += 20;
    const sw_row = rect(inner.x, y, inner.w, 26);
    for (project_swatches, 0..) |sw, i| {
        const cell = l.column(sw_row, i, project_swatches.len, 4);
        const dot = l.centered(cell, 22, 22);
        const sel = std.ascii.eqlIgnoreCase(cur.color, sw.key);
        const act = try c.control(w.childId(id("proj.icon.col"), i), dot, true);
        try c.border(dot, 11, ui.theme.hex(if (c.palette.dark) sw.dark_fg else sw.light_fg), if (sel) c.palette.text else @as(w.Color, @splat(0)), if (sel) 2 else 0);
        if (act.clicked) {
            var next = cur;
            next.color = sw.key;
            if (next.kind.len == 0) next.kind = "monogram";
            try f.emit(.{ .project_update = .{ .ProjectID = proj.ID, .Icon = next } });
        }
    }
    y += 34;

    if (kind_idx == 1) {
        // 12 Symbol Grid (2 rows x 6 cols)
        try c.labelWeight(rect(inner.x, y, inner.w, 16), s.local("Symbol", "符号"), 11.5, .medium, c.palette.text_subtle, false);
        y += 20;
        for (0..2) |row_i| {
            const sym_row = rect(inner.x, y, inner.w, 34);
            for (0..6) |col_i| {
                const idx = row_i * 6 + col_i;
                const sym = project_symbols[idx];
                const cell = l.column(sym_row, col_i, 6, 4);
                const sel = std.ascii.eqlIgnoreCase(m.fallback(cur.name, "folder"), sym.key);
                const act = try c.control(w.childId(id("proj.icon.sym"), idx), cell, true);
                const ht = try c.tweenInteractive(w.childId(id("proj.icon.sym.hv"), idx), if (!sel and act.hovered and c.pressed == null) 1.0 else 0.0, 0.12, .disclosureOpen);
                if (sel) {
                    try ui.glass.paintGlassRowHighlight(c, cell, 8, 1, 1);
                } else {
                    try c.border(cell, 8, ui.glass.glassControlBg(c.palette, false), c.palette.border_subtle, 1 / c.scale);
                    if (ht > 0.005) try l.hoverGlassAlpha(c, cell, 8, ht);
                }
                try c.icon(sym.icon, l.centered(cell, 16, 16), if (sel) c.palette.accent else c.palette.icon_muted);
                if (act.clicked) {
                    var next = cur;
                    next.kind = "lucide";
                    next.name = sym.key;
                    try f.emit(.{ .project_update = .{ .ProjectID = proj.ID, .Icon = next } });
                }
            }
            y += 38;
        }
    } else {
        // Custom Initials input
        try c.labelWeight(rect(inner.x, y, inner.w, 16), s.local("Custom initials", "自定义缩写"), 11.5, .medium, c.palette.text_subtle, false);
        y += 20;
        const txt_key = m.keyed(id("proj.icon.text"), proj.ID);
        const ed = try s.editor(txt_key, cur.text, false);
        const inp = try w.textInput(c, txt_key, rect(inner.x, y, inner.w - 68, 30), ed, .{ .placeholder = "KP", .font = .{ .px = 12.5 } });
        const apply_btn = try l.accentButton(c, id("proj.icon.apply"), rect(inner.right() - 62, y, 62, 30), s.local("Apply", "应用"), null, true);
        if (inp.submitted or apply_btn) {
            var next = cur;
            next.kind = "monogram";
            next.text = std.mem.trim(u8, ed.text(), " \t");
            try f.emit(.{ .project_update = .{ .ProjectID = proj.ID, .Icon = next } });
        }
        y += 38;
    }

    // Reset Icon button
    if (try l.glassButton(c, id("proj.icon.reset"), rect(inner.x, inner.bottom() - 28, inner.w, 28), s.local("Reset to default icon", "恢复默认图标"), .rotate_ccw, proj.Icon != null)) {
        s.project_icon_pop_open = false;
        try f.emit(.{ .project_update = .{ .ProjectID = proj.ID, .ResetIcon = true } });
    }
}

pub fn projectKey(pr: pcol.Project) u64 {
    return m.keyed(id("project"), pr.ID);
}

fn visibleCount(s: *const m.SettingsState) usize {
    var count: usize = 0;
    for (s.data.projects) |pr| count += @intFromBool(!pr.Archived);
    return count;
}

fn selectProject(s: *m.SettingsState, key: ?u64) void {
    s.selected_project = key;
    s.project_archive_target = null;
    s.project_exit = null;
    s.project_scope_open = false;
    s.project_icon_pop_open = false;
    s.project_confirm_delete = null;
    s.project_extensions_open = null;
    s.menu = null;
    s.pages[@backingInt(m.SettingsTab.projects)] = .{};
}

// Resolve a selection before Pane.begin so an archive never applies the old
// scroll offset, popover or remove confirmation to a different project.
pub fn syncSelection(f: *m.Frame) void {
    const s = f.s;
    var first: ?u64 = null;
    var archived: ?u64 = null;
    for (s.data.projects) |pr| {
        const key = projectKey(pr);
        if (pr.Archived) {
            if (s.selected_project == key and s.project_archive_target == key) archived = key;
            continue;
        }
        if (s.selected_project == key) return;
        if (first == null or m.equal(pr.ID, s.data.active_project)) first = key;
    }
    if (s.selected_project == first) return;
    selectProject(s, first);
    // Start only when the daemon has published the archived project. No
    // snapshot strings or delayed RPCs are retained across frames.
    if (archived) |key| {
        if (!f.c.scheduler.reduce_motion and !f.c.instant_transition)
            s.project_exit = .{ .key = key, .frame = f.c.serial, .tween = .init(0, 1, 0.36, .disclosureOpen) };
    }
}

fn projectScopes(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    var inner = r.inset(.all(10));
    var q: m.Str = "";
    if (visibleCount(s) > 3) {
        const key = id("project.scope.query");
        const ed = try s.editor(key, "", false);
        if (c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = key;
        const result = try w.textInput(c, key, rect(inner.x, inner.y, inner.w, 36), ed, .{ .placeholder = s.local("Search projects…", "搜索项目…"), .font = .{ .px = 13 } });
        if (result.changed) s.project_scope_scroll.offset = 0;
        q = std.mem.trim(u8, ed.text(), " \t");
        inner = inner.inset(.{ .top = 42 });
    }
    var list = try Pane.begin(f, inner, inner.w, id("project.scope.list"), &s.project_scope_scroll);
    defer list.restore();
    const rows_first = c.scene.items.items.len;
    var hover_rel: ?w.Rect = null;
    for (s.data.projects) |pr| {
        if (pr.Archived or (!matches(pr.Name, q) and !matches(pr.Path, q))) continue;
        const key = projectKey(pr);
        const row = list.spacedRow(42, 2);
        if (row.intersect(inner).isEmpty()) continue;
        const hit = try c.control(w.childId(key, 10), row, true);
        const sel = s.selected_project == key;
        if (sel) {
            try ui.glass.paintGlassRowHighlight(c, row, 8, 1, 1);
        } else if (hit.hovered or (hit.focused and c.focus_visible)) {
            hover_rel = rect(row.x - inner.x, row.y - inner.y, row.w, row.h);
        }
        try paintProjectBadge(c, rect(row.x + 6, row.y + 9, 24, 24), pr);
        const txt_r = row.inset(.{ .left = 38, .right = if (sel) 26 else 8 });
        try c.labelWeight(rect(txt_r.x, row.y + 4, txt_r.w, 18), m.fallback(pr.Name, pr.Path), 12.5, .medium, c.palette.text, false);
        try c.label(rect(txt_r.x, row.y + 22, txt_r.w, 15), pr.Path, 10.5, c.palette.text_subtle, false);
        if (sel) try c.icon(.check, rect(row.right() - 20, row.y + 14.5, 13, 13), c.palette.accent);
        if (hit.clicked) {
            selectProject(s, key);
            c.requestFrame();
        }
    }
    const hl = try c.slidingHighlight(id("project.scope.hl"), hover_rel, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const before_hl = c.scene.items.items.len;
        const hl_r = rect(inner.x + hl.r.x, inner.y + hl.r.y, hl.r.w, hl.r.h);
        try ui.glass.paintGlassRowHighlight(c, hl_r, 8, 0, hl.alpha);
        const slice = c.scene.items.items[rows_first..];
        std.mem.rotate(@TypeOf(slice[0]), slice, before_hl - rows_first);
    }
    if (list.y == list.start) try c.label(inner, s.local("No matching projects", "没有匹配的项目"), 12, c.palette.text_muted, true);
    try list.finish();
}

fn renameBody(c: *w.UiContext, r: w.Rect) !void {
    const ctx: *ProjectPopCtx = @ptrCast(@alignCast(c.user_data.?));
    const f = ctx.frame;
    const s = f.s;
    const pr = ctx.project;
    const key = projectKey(pr);
    const name_key = w.childId(key, 20);
    const ed = try s.editor(name_key, pr.Name, false);
    const inner = r.inset(.all(14));
    try c.labelWeight(rect(inner.x, inner.y, inner.w, 18), s.local("Project name", "项目名称"), 13, .semibold, c.palette.text, false);
    if (c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = name_key;
    const inp = try w.textInput(c, name_key, rect(inner.x, inner.y + 26, inner.w, 32), ed, .{ .font = .{ .px = 13 } });
    const buttons = rect(inner.x, inner.bottom() - 28, inner.w, 28);
    const folder = std.fs.path.basename(pr.Path);
    if (try l.glassButton(c, w.childId(key, 21), l.column(buttons, 0, 2, 8), s.local("Folder name", "使用目录名"), .rotate_ccw, folder.len != 0))
        try ed.setText(folder);
    const name = std.mem.trim(u8, ed.text(), " \t");
    const save = try l.accentButton(c, w.childId(key, 19), l.column(buttons, 1, 2, 8), s.local("Save", "保存"), null, name.len != 0);
    if ((save or inp.submitted) and name.len != 0) {
        if (!m.equal(pr.Name, name)) try f.emit(.{ .project_update = .{ .ProjectID = pr.ID, .Name = name } });
        s.menu = null;
        c.requestFrame();
    }
}

fn openProjectFolder(c: *w.UiContext, path: m.Str) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
    dir.close(io);
    try ui.platform.openPath(c.temp(), path);
}

fn identity(p: *Pane, r: w.Rect, pr: pcol.Project) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const key = projectKey(pr);
    const badge = rect(r.x, r.y + 2, 48, 48);
    const icon_hit = try c.control(w.childId(key, 22), badge, true);
    try paintProjectBadge(c, badge, pr);
    if (icon_hit.focused and c.focus_visible) try c.border(badge, 13, @splat(0), c.palette.focus, 1.5);
    const dot = rect(badge.right() - 14, badge.bottom() - 14, 19, 19);
    try c.border(dot, 9.5, c.palette.panel_opaque, c.palette.border_subtle, 1 / c.scale);
    try c.icon(.palette, l.centered(dot, 12, 12), if (icon_hit.hovered) c.palette.accent else c.palette.icon_muted);
    if (icon_hit.clicked) {
        s.project_icon_pop_open = !s.project_icon_pop_open;
        c.requestFrame();
    }
    const name = m.fallback(pr.Name, pr.Path);
    const size = try c.text.measure(name, .{ .px = 17 * c.scale, .weight = .semibold }, 0);
    const left = badge.right() + 16;
    const scope = rect(left - 6, r.y - 2, @min(@ceil(size.width / c.scale) + 34, r.right() - left - 26), 29);
    const switcher = try l.shellButton(c, id("project.scope"), scope);
    if (switcher.clicked) {
        s.project_scope_open = !s.project_scope_open;
        s.project_scope_scroll = .{};
        try (try s.editor(id("project.scope.query"), "", false)).setText("");
        c.requestFrame();
    }
    const scope_chev = try c.tweenInteractive(id("project.scope.chev"), if (s.project_scope_open) 1 else 0, if (s.project_scope_open) 0.18 else 0.14, if (s.project_scope_open) .disclosureOpen else .softEase);
    try c.labelWeight(scope.inset(.{ .left = 6, .right = 24 }), name, 17, .semibold, c.palette.text, false);
    try l.rotatedIcon(c, .chevron_down, rect(scope.right() - 19, scope.y + 7.5, 14, 14), c.palette.icon_muted, scope_chev * std.math.pi);
    const edit = rect(scope.right() + 2, scope.y + 1, 26, 26);
    const edit_key = w.childId(key, 18);
    if ((try w.iconButton(c, edit_key, edit, .pencil, .{ .tooltip = s.local("Rename project", "重命名项目") })).clicked) {
        try (try s.editor(w.childId(key, 20), pr.Name, false)).setText(pr.Name);
        s.menu = edit_key;
        c.requestFrame();
    }
    if (pr.Path.len > 0) {
        const path = try git.pathLabel(f, rect(left, r.y + 27, r.right() - left - 60, 24), pr.Path);
        const copy = rect(path.right() + 5, path.y - 1, 26, 26);
        if ((try w.iconButton(c, m.keyed(id("project.checkout.copy"), pr.ID), copy, .copy, .{ .tooltip = s.local("Copy path", "复制路径") })).clicked) try l.copyText(f, pr.Path);
        const open = rect(copy.right() + 1, copy.y, 26, 26);
        if ((try w.iconButton(c, m.keyed(id("project.checkout.open"), pr.ID), open, .folder_open, .{ .tooltip = s.local("Open folder", "打开文件夹"), .disabled = !std.fs.path.isAbsolute(pr.Path) })).clicked) {
            openProjectFolder(c, pr.Path) catch |err| try l.banner(p, @errorName(err), .danger);
        }
    }

    const scope_key = id("project.scope.popover");
    if (s.project_scope_open or w.popoverMounted(c, scope_key)) {
        const n = visibleCount(s);
        const height = 28 + @min(300, l.num(n) * 44) + @as(f32, if (n > 3) 42 else 0);
        _ = try w.popover(c, scope_key, scope, .{ .w = 344, .h = height, .shadow_y = 14, .shadow_blur = 34 }, &s.project_scope_open, projectScopes);
    }
    var ctx = ProjectPopCtx{ .frame = f, .project = pr };
    const old_ud = c.user_data;
    c.user_data = &ctx;
    defer c.user_data = old_ud;
    const icon_pop_id = w.childId(key, 23);
    if (s.project_icon_pop_open or w.popoverMounted(c, icon_pop_id))
        _ = try w.popover(c, icon_pop_id, badge, .{ .w = 284, .h = 266 }, &s.project_icon_pop_open, projectIconPopoverBody);
    const rename_key = w.childId(key, 17);
    var renaming = s.menu == edit_key;
    if (renaming or w.popoverMounted(c, rename_key)) {
        _ = try w.popover(c, rename_key, edit, .{ .w = 316, .h = 126 }, &renaming, renameBody);
        if (!renaming and s.menu == edit_key) s.menu = null;
    }
}

fn projectHeader(p: *Pane, pr: pcol.Project) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const key = projectKey(pr);
    const pin = if (pr.Pinned) s.tr(.unpin) else s.tr(.pin);
    const pin_w = try l.buttonWidth(c, pin, .pin);
    const archive = s.tr(.archive);
    const archive_w = try l.buttonWidth(c, archive, .archive);
    const tools_w = pin_w + archive_w + 46;
    const compact = p.body.w < tools_w + 280;
    p.pad(16);
    const r = p.spacedRow(if (compact) 94 else 52, 16);
    if (!r.intersect(p.view).isEmpty()) {
        try identity(p, rect(r.x, r.y, if (compact) r.w else r.w - tools_w - 16, 52), pr);
        const actions = rect(if (compact) r.x else r.right() - tools_w, r.y + @as(f32, if (compact) 64 else 11), tools_w, 30);
        if (try l.glassButton(c, w.childId(key, 0), rect(actions.x, actions.y, pin_w, 30), pin, .pin, true))
            try f.emit(.{ .project_pin = .{ .id = pr.ID, .enabled = !pr.Pinned } });
        if (try l.glassButton(c, w.childId(key, 1), rect(actions.x + pin_w + 8, actions.y, archive_w, 30), archive, .archive, true)) {
            s.project_confirm_delete = null;
            try f.emit(.{ .project_archive = .{ .id = pr.ID, .enabled = true } });
            s.project_archive_target = key;
        }
        if ((try w.iconButton(c, w.childId(key, 2), rect(actions.right() - 30, actions.y, 30, 30), .trash, .{ .tooltip = s.local("Remove project", "移除项目"), .active = s.project_confirm_delete == key })).clicked) {
            s.project_confirm_delete = key;
            c.requestFrame();
        }
    }
}

fn defaultField(p: *Pane, r: w.Rect, title: m.Str) !w.Rect {
    const c = p.f.c;
    try c.labelWeight(rect(r.x, r.y, r.w, 18), title, 12.5, .medium, c.palette.text, false);
    return rect(r.x, r.y + 26, r.w, 31);
}

fn defaults(p: *Pane, pr: pcol.Project) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const key = projectKey(pr);
    try p.section(s.local("Session defaults", "新会话默认设置"));
    p.pad(16);
    const wide = p.body.w >= 650;
    const row = p.spacedRow(57, 16);
    const pair = if (wide) row.inset(.{ .left = row.w * 0.37 + 16 }) else p.spacedRow(57, 16);
    const model = if (wide) rect(row.x, row.y, pair.x - row.x - 16, row.h) else row;
    const custom = pr.DefaultRuntime.len > 0 or pr.DefaultModel.len > 0 or pr.DefaultEffort.len > 0;
    const area = try defaultField(p, model, s.local("Model & reasoning", "模型与思考等级"));
    if (custom and (try w.iconButton(c, w.childId(key, 26), rect(model.right() - 24, model.y - 3, 24, 24), .rotate_ccw, .{ .tooltip = s.local("Reset model defaults", "重置模型默认设置") })).clicked)
        try f.emit(.{ .project_update = .{ .ProjectID = pr.ID, .ResetModelDefaults = true } });
    if (try l.modelPicker(p, w.childId(key, 24), area, .{ .provider = pr.DefaultRuntime, .model = pr.DefaultModel, .effort = pr.DefaultEffort }, s.local("Global default", "全局默认"), true)) |pick|
        try f.emit(.{ .project_update = .{ .ProjectID = pr.ID, .DefaultRuntime = pick.provider, .DefaultModel = pick.model, .DefaultEffort = pick.effort } });

    const tier = try defaultField(p, l.column(pair, 0, 2, 16), s.tr(.service_tier));
    const tiers = [_]m.Str{ "", "standard", "fast" };
    const labels = [_]m.Str{ s.local("Default", "默认"), s.local("Standard", "标准"), s.local("Fast", "极速") };
    if (try p.segmentAt(w.childId(key, 28), tier, &labels, l.selected(&tiers, pr.DefaultServiceTier))) |i|
        try f.emit(.{ .project_update = .{ .ProjectID = pr.ID, .DefaultServiceTier = tiers[i] } });
    const ws = try defaultField(p, l.column(pair, 1, 2, 16), s.tr(.workspace_mode));
    if (git.isRepository(pr)) {
        const modes = [_]m.Str{ "", "worktree", "local" };
        const names = [_]m.Str{ s.local("Auto", "自动"), s.local("Worktree", "工作树"), s.local("Local", "本地目录") };
        const mode = if (m.equal(pr.WorkspaceMode, "direct")) "local" else pr.WorkspaceMode;
        if (try p.segmentAt(w.childId(key, 29), ws, &names, l.selected(&modes, mode))) |i|
            try f.emit(.{ .project_update = .{ .ProjectID = pr.ID, .WorkspaceMode = modes[i] } });
    } else {
        try c.icon(.folder, rect(ws.x, ws.y + 8, 15, 15), c.palette.icon_muted);
        try c.label(ws.inset(.{ .left = 22 }), s.local("Local folder", "本地目录"), 12.5, c.palette.text_muted, false);
    }
    try @import("extensions_tab.zig").projectOverrides(p, pr);
    try p.endSection();
}

fn details(p: *Pane) !void {
    const c = p.f.c;
    const s = p.f.s;
    for (s.data.projects) |pr| {
        if (pr.Archived or s.selected_project != projectKey(pr)) continue;
        try p.beginSection();
        try projectHeader(p, pr);
        if (git.isRepository(pr)) try git.paint(p, pr);
        try p.endSection();
        try defaults(p, pr);
        return;
    }
    const card = p.row(188);
    try l.glassCard(c, card);
    const tile = rect(card.x + (card.w - 40) / 2, card.y + 28, 40, 40);
    try c.box(tile, 10, c.palette.accent_surface);
    try c.icon(.folder, l.centered(tile, 20, 20), c.palette.accent);
    try c.labelWeight(rect(card.x, tile.bottom() + 10, card.w, 22), s.local("No active projects", "暂无活跃项目"), 14, .semibold, c.palette.text, true);
    if (try l.accentButton(c, id("projects.add"), l.centered(rect(card.x, tile.bottom() + 52, card.w, 32), 136, 30), s.local("Add project", "添加项目"), .plus, true)) try s.showProjectPicker();
}

pub fn paintProjects(p: *Pane) !void {
    const c = p.f.c;
    const s = p.f.s;
    if (s.project_exit) |*exit| {
        if (c.scheduler.reduce_motion or c.instant_transition) exit.tween.snap();
        // The first frame can follow a long idle period or a slow snapshot.
        if (!c.paused() and c.serial != exit.frame) _ = exit.tween.step(c.dt);
        if (exit.tween.active) {
            for (s.data.projects) |pr| {
                if (pr.Archived and projectKey(pr) == exit.key) {
                    if (!c.paused()) c.animate();
                    return archiveTransition(p, pr, @floatCast(exit.tween.value));
                }
            }
        }
        s.project_exit = null;
    }
    try details(p);
}

fn archiveTransition(p: *Pane, pr: pcol.Project, progress: f32) !void {
    const c = p.f.c;
    const s = p.f.s;
    const card = rect(p.body.x, p.y, p.body.w, 84);
    var outgoing = p.*;
    // No hit targets for the departing card, or the incoming archive button
    // while it slides into the same position.
    const num_regions = c.layer.regions.items.len;
    const events = c.events;
    c.events = .empty;
    defer {
        c.events = events;
        c.layer.regions.shrinkRetainingCapacity(num_regions);
    }
    const first = c.scene.items.items.len;
    const clips = c.scene.clips.items.len;
    const show = std.math.clamp((progress - 0.36) / 0.64, 0, 1);
    const remain = 1 - show;
    const in_alpha = std.math.clamp(show * 1.35, 0, 1);
    try details(p);
    c.scene.applyPoseAndOpacity(first, clips, 0, 12 * remain * c.scale, 1, 1, 0, 0, in_alpha);

    const t = @min(1, progress / 0.62);
    if (t >= 1) return;
    const start = c.scene.items.items.len;
    const clip_start = c.scene.clips.items.len;
    try outgoing.beginSection();
    outgoing.pad(card.h);
    try paintProjectBadge(c, rect(card.x + 16, card.y + 18, 48, 48), pr);
    try c.labelWeight(card.inset(.{ .left = 80, .right = 156 }), m.fallback(pr.Name, pr.Path), 17, .semibold, c.palette.text, false);
    const target = rect(card.right() - 132, card.y + 25, 112, 34);
    try c.box(target, 10, c.palette.accent_surface);
    try c.icon(.archive, rect(target.x + 12, target.y + 9 + 2.5 * @sin(t * std.math.pi), 16, 16), c.palette.accent);
    try c.labelWeight(target.inset(.{ .left = 34, .right = 6 }), s.local("Archived", "已归档"), 12.5, .semibold, c.palette.accent, true);
    if (git.isRepository(pr)) try git.paint(&outgoing, pr);
    try outgoing.endSection();
    // Pure translation + crystal fade keeps outgoing card text razor-sharp (no 0.78x text blur).
    const out_alpha = (1 - t) * (1 - t);
    c.scene.applyPoseAndOpacity(start, clip_start, 0, -14 * t * c.scale, 1, 1, 0, 0, out_alpha);
    const form = c.scene.items.items.len;
    const form_clips = c.scene.clips.items.len;
    try defaults(&outgoing, pr);
    c.scene.applyPoseAndOpacity(form, form_clips, 0, -10 * t * c.scale, 1, 1, 0, 0, out_alpha);
}

const Backend = pcol.SandboxBackendOption;

fn backendSelectable(opt: Backend) bool {
    return m.equal(opt.id, "none") or (opt.available and opt.implemented);
}

fn backendCardContent(f: *m.Frame, r: w.Rect, opt: Backend, selected: bool, dimmed: bool, focused: bool) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    defer if (dimmed) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, 0.56);

    if (focused and c.focus_visible) try c.border(r, 12, @splat(0), pal.focus, 1.5);
    const inner = r.inset(.symmetric(13, 11));

    const badge_info: struct { text: m.Str, fg: w.Color, bg: w.Color } = if (m.equal(opt.id, "none"))
        .{ .text = s.local("Default", "默认"), .fg = pal.accent, .bg = pal.accent_surface }
    else if (opt.available and !opt.implemented)
        .{ .text = s.local("Not supported yet", "暂不支持"), .fg = pal.text_muted, .bg = pal.surface }
    else if (!opt.available and opt.path.len > 0)
        .{ .text = s.local("Unavailable", "不可用"), .fg = pal.text_subtle, .bg = pal.surface }
    else if (!opt.available)
        .{ .text = s.local("Not found", "未安装"), .fg = pal.text_subtle, .bg = pal.surface }
    else
        .{ .text = s.local("Detected", "已检测"), .fg = pal.success, .bg = pal.success_surface };

    const measured = try c.text.measure(badge_info.text, .{ .px = 10 * c.scale, .weight = w.numericWeight(580) }, 0);
    const pill_w = @min(inner.w * 0.45, @ceil(measured.width / c.scale) + 14);
    const badge_r = rect(inner.right() - pill_w, inner.y + 0.5, pill_w, 19);
    try c.border(badge_r, badge_r.h / 2, badge_info.bg, alpha(badge_info.fg, 0.28), 1 / c.scale);
    try c.labelWeight(badge_r, badge_info.text, 10, w.numericWeight(580), badge_info.fg, true);

    const icon: w.IconId = if (m.equal(opt.id, "none"))
        .shield_off
    else if (m.equal(opt.kind, "container"))
        .box
    else if (m.equal(opt.kind, "vm"))
        .monitor
    else if (m.equal(opt.kind, "lsm"))
        .lock
    else
        .shield_check;
    const icon_col = if (selected) pal.accent else if (dimmed) pal.text_subtle else pal.icon_muted;
    try c.icon(icon, rect(inner.x, inner.y + 3, 14, 14), icon_col);

    const name = m.fallback(s.local(opt.name, m.fallback(opt.name_zh, opt.name)), opt.id);
    try c.labelWeight(
        rect(inner.x + 21, inner.y, @max(0, inner.w - pill_w - 27), 20),
        name,
        13,
        w.numericWeight(620),
        if (dimmed) pal.text_muted else pal.text,
        false,
    );

    const desc = s.local(opt.desc, m.fallback(opt.desc_zh, opt.desc));
    if (desc.len > 0) {
        var lines = try c.text.layoutLines(c.temp(), desc, .{ .px = 11.5 * c.scale }, @max(1, inner.w * c.scale), .word, false);
        defer lines.deinit();
        lines.line_height = 11.5 * 1.38 * c.scale;
        const body = rect(inner.x, inner.y + 25, inner.w, @min(38, 2 * 11.5 * 1.38 + 2));
        try c.scene.pushClip(c.pixels(body), 0);
        defer c.scene.popClip() catch unreachable;
        try lines.emitGlyphs(c.scene, body.x * c.scale, body.y * c.scale, if (dimmed) pal.text_subtle else pal.text_muted);
    }

    const reason = s.local(opt.reason, m.fallback(opt.reason_zh, opt.reason));
    const path_meta = if (opt.version.len > 0 and opt.path.len > 0)
        try f.fmt("{s}  {s}", .{ opt.version, opt.path })
    else if (opt.version.len > 0)
        opt.version
    else
        opt.path;
    const meta = if (!opt.available and reason.len > 0) reason else path_meta;
    if (meta.len > 0) {
        try c.labelStyled(rect(inner.x, inner.bottom() - 15, inner.w, 15), meta, .{ .px = 10.5, .mono = true, .color = pal.text_subtle });
    }
}

fn segmentedWidth(c: *w.UiContext, labels: []const m.Str) !f32 {
    const gap_total: f32 = if (labels.len > 1) l.num(labels.len - 1) * 2 else 0;
    var total: f32 = 8 + gap_total; // track padding (2.5 * 2) + inter-item gaps + rounding slack
    for (labels) |lbl| {
        const m_sz = try c.text.measure(lbl, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0);
        total += @ceil(m_sz.width / c.scale) + 24;
    }
    return total;
}

fn sandboxTestResultPanel(p: *Pane, res: pcol.SandboxTestResult) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const accent = if (res.ok) pal.success else pal.danger;
    const surface = if (res.ok) pal.success_surface else pal.danger_surface;
    const title = if (res.ok) s.local("Sandbox works", "沙箱测试通过") else s.local("Sandbox test failed", "沙箱测试失败");
    const checks = res.checks orelse &.{};
    const err_txt = std.mem.trim(u8, res.@"error", " \t\r\n");
    const out_txt = if (checks.len == 0) std.mem.trim(u8, res.output, " \t\r\n") else "";

    const inner_w = @max(1, p.body.w - 28);
    var total_h: f32 = 24 + 20; // top/bottom padding + header row
    if (checks.len > 0) total_h += 6 + l.num(checks.len) * 18;
    var err_lines: ?ui.text.Layout = null;
    defer if (err_lines) |*el| el.deinit();
    if (err_txt.len > 0) {
        err_lines = try c.text.layoutLines(c.temp(), err_txt, .{ .px = 12 * c.scale }, inner_w * c.scale, .word, false);
        err_lines.?.line_height = 12 * 1.45 * c.scale;
        total_h += 6 + l.num(err_lines.?.metrics.line_count) * 12 * 1.45;
    }
    var out_lines: ?ui.text.Layout = null;
    defer if (out_lines) |*ol| ol.deinit();
    if (out_txt.len > 0) {
        out_lines = try c.text.layoutLines(c.temp(), out_txt, .{ .px = 11 * c.scale, .mono = true }, inner_w * c.scale, .word, false);
        out_lines.?.line_height = 11 * 1.45 * c.scale;
        total_h += 6 + l.num(out_lines.?.metrics.line_count) * 11 * 1.45;
    }

    const r = p.spacedRow(total_h, 4);
    if (r.intersect(p.view).isEmpty()) return;
    try c.border(r, 10, surface, alpha(accent, 0.32), 1 / c.scale);
    const inner = r.inset(.symmetric(14, 12));
    var y = inner.y;
    const dur_txt = if (res.duration_ms > 0) try f.fmt("{d} ms", .{res.duration_ms}) else "";
    const dur_w: f32 = if (dur_txt.len > 0) @ceil((try c.text.measure(dur_txt, .{ .px = 11 * c.scale, .mono = true }, 0)).width / c.scale) + 6 else 0;
    try c.icon(if (res.ok) .shield_check else .shield_alert, rect(inner.x, y + 2.5, 15, 15), accent);
    try c.labelWeight(rect(inner.x + 23, y, @max(0, inner.w - 23 - dur_w), 20), title, 13, w.numericWeight(620), pal.text, false);
    if (dur_w > 0) try c.labelStyled(rect(inner.right() - dur_w, y, dur_w, 20), dur_txt, .{ .px = 11, .mono = true, .color = pal.text_subtle, .align_x = .right });
    y += 26;
    for (checks) |chk| {
        try c.labelStyled(rect(inner.x, y, inner.w, 18), try f.fmt("• {s}", .{chk}), .{ .px = 11.5, .mono = true, .color = pal.text });
        y += 18;
    }
    if (err_lines) |*el| {
        try el.emitGlyphs(c.scene, inner.x * c.scale, y * c.scale, pal.danger);
        y += l.num(el.metrics.line_count) * 12 * 1.45 + 4;
    }
    if (out_lines) |*ol| {
        try ol.emitGlyphs(c.scene, inner.x * c.scale, y * c.scale, pal.text_muted);
    }
}

fn editBinds(p: *Pane, saved: []const pcol.SandboxBind, changed_out: *bool) ![]const pcol.SandboxBind {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    try p.section(s.local("Extra paths", "额外路径"));
    p.pad(12);
    try l.wrapNote(
        p,
        s.local(
            "Expose more host paths (tool caches, SDKs) read-only or read-write, or hide paths with deny.",
            "以只读或读写方式暴露更多宿主路径（工具缓存、SDK），或用“隐藏”屏蔽路径。",
        ),
        pal.text_muted,
    );

    const initial = try std.json.Stringify.valueAlloc(c.temp(), saved, .{});
    const draft = try s.editor(id("sandbox.binds.draft"), initial, true);
    const parsed = try std.json.parseFromSliceLeaky([]const pcol.SandboxBind, c.temp(), draft.text(), .{ .allocate = .alloc_always });
    var items = try std.ArrayList(pcol.SandboxBind).initCapacity(c.temp(), parsed.len + 1);
    items.appendSliceAssumeCapacity(parsed);
    var remove: ?usize = null;
    var dirty = false;
    const modes = [_]m.Str{ "ro", "rw", "deny" };
    const labels = [_]m.Str{ s.local("Read-only", "只读"), s.local("Read-write", "读写"), s.local("Hidden", "隐藏") };
    const seg_w = @min(p.body.w * 0.45, try segmentedWidth(c, &labels));

    for (items.items, 0..) |*bind, i| {
        const row = p.spacedRow(36, 6);
        if (row.intersect(p.view).isEmpty()) continue;
        try c.border(row, 8, l.glassTint(pal, 0.30, 0.24), pal.border_subtle, 1 / c.scale);
        const key = w.childId(id("sandbox.bind"), i);
        const rm_r = rect(row.right() - 32, row.y + 4, 28, 28);
        const seg_r = rect(rm_r.x - 6 - seg_w, row.y + 2.5, seg_w, 31);
        try c.labelStyled(rect(row.x + 12, row.y, @max(0, seg_r.x - row.x - 18), row.h), bind.path, .{ .px = 11.5, .mono = true });
        if (try p.segmentAt(key, seg_r, &labels, l.selected(&modes, m.fallback(bind.access, "ro")))) |access| {
            bind.access = modes[access];
            dirty = true;
        }
        if ((try w.iconButton(c, w.childId(key, 1), rm_r, .trash, .{ .tooltip = s.local("Remove", "移除") })).clicked) remove = i;
    }
    if (remove) |i| {
        _ = items.orderedRemove(i);
        dirty = true;
    }

    const key = id("sandbox.roots");
    const entry = try s.editor(key, "", false);
    const add_lbl = s.local("Add", "添加");
    const add_w = try l.buttonWidth(c, add_lbl, .plus);
    const stacked = p.body.w < seg_w + add_w + 140;
    const row = p.spacedRow(32, if (stacked) 8 else 12);
    const input_r = if (stacked) row else rect(row.x, row.y, @max(80, row.w - seg_w - add_w - 16), 32);
    const result = try w.textInput(c, key, input_r, entry, .{
        .font = .{ .px = 12, .mono = true },
        .placeholder = s.local("Absolute path or ~/path", "绝对路径或 ~/路径"),
    });
    const ctrl_row = if (stacked) p.spacedRow(32, 12) else row;
    const add_r = rect(ctrl_row.right() - add_w, ctrl_row.y + 2, add_w, 28);
    const acc_r = rect(add_r.x - 8 - seg_w, ctrl_row.y + 0.5, seg_w, 31);
    if (try p.segmentAt(id("sandbox.bind.new.access"), acc_r, &labels, @min(s.sandbox_new_access, modes.len - 1))) |next_acc| {
        s.sandbox_new_access = next_acc;
    }
    const path = std.mem.trim(u8, entry.text(), " \t");
    const add = try l.glassButton(c, id("sandbox.bind.add"), add_r, add_lbl, .plus, path.len > 0);
    if (path.len > 0 and (add or result.submitted)) {
        const chosen_acc = modes[@min(s.sandbox_new_access, modes.len - 1)];
        items.appendAssumeCapacity(.{ .access = chosen_acc, .path = try c.temp().dupe(u8, path) });
        try entry.setText("");
        dirty = true;
    }
    if (dirty) {
        try draft.setText(try std.json.Stringify.valueAlloc(c.temp(), items.items, .{}));
        changed_out.* = true;
    }
    return items.items;
}

pub fn paintSandbox(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    var cfg = s.data.settings.sandbox;
    var should_save = false;
    var should_test = false;

    try p.section(s.local("Isolation backend", "隔离后端"));
    p.pad(14);
    if (s.data.sandbox_backends.len == 0) {
        const status = s.data.sandbox_status;
        const unsupported = matches(status, "unsupported") or matches(status, "method not found") or matches(status, "methodnotfound") or matches(status, "unknown method");
        const label = if (status.len > 0) status else if (!s.data.connected) s.local("Backend disconnected", "后端未连接") else s.local("Loading isolation backends…", "正在加载隔离后端…");
        try l.banner(p, label, if (status.len > 0) .warning else .info);
        const restart_lbl = if (s.data.restarting) s.tr(.restarting) else s.tr(.restart_backend);
        if (unsupported and try l.settingsGlassButtonState(c, id("sandbox.restart"), p.row(28), restart_lbl, .refresh, !s.data.restarting, s.data.restarting)) {
            s.confirm_restart = true;
            c.requestFrame();
        }
        if (unsupported and s.data.restarting) try l.indeterminateBar(c, p.spacedRow(3, 6), c.palette.accent);
        p.pad(6);
        return;
    }
    const options = s.data.sandbox_backends;
    const persisted_backend = m.fallback(cfg.backend, "none");
    if (s.sandbox_mode == id(persisted_backend)) s.sandbox_mode = null;
    if (s.sandbox_network == (cfg.network orelse true)) s.sandbox_network = null;
    if (s.sandbox_ssh_agent == cfg.ssh_agent) s.sandbox_ssh_agent = null;
    if (s.sandbox_gpu == cfg.gpu) s.sandbox_gpu = null;

    cfg.backend = persisted_backend;
    for (options) |opt| if (s.sandbox_mode == id(opt.id)) {
        cfg.backend = opt.id;
        break;
    };

    // Two-pass backend card grid with Liquid Glass traveling refraction lens.
    const cols: usize = if (c.viewport.w < 840) 1 else 2;
    const card_rects = try c.temp().alloc(w.Rect, options.len);
    const card_inputs = try c.temp().alloc(w.Interaction, options.len);
    @memset(card_inputs, .{});
    const en_tiles = try c.temp().alloc(w.Rect, options.len);
    const en_ids = try c.temp().alloc(u64, options.len);
    const en_hits = try c.temp().alloc(w.Interaction, options.len);
    const en_map = try c.temp().alloc(usize, options.len);
    var en_len: usize = 0;
    var active_en: usize = 0;
    var grid_row: w.Rect = undefined;
    for (options, 0..) |opt, i| {
        if (i % cols == 0) grid_row = p.spacedRow(108, 10);
        const r = l.column(grid_row, i % cols, cols, 10);
        card_rects[i] = r;
        const selectable = backendSelectable(opt);
        if (selectable) {
            if (m.equal(opt.id, cfg.backend)) active_en = en_len;
            en_tiles[en_len] = r;
            en_ids[en_len] = m.keyed(id("sandbox.mode"), opt.id);
            en_map[en_len] = i;
            en_len += 1;
        } else if (!r.intersect(p.view).isEmpty()) {
            card_inputs[i] = try c.control(m.keyed(id("sandbox.mode"), opt.id), r, false);
        }
    }

    const choice = try ui.liquid.choose(c, id("sandbox.mode.strip"), en_tiles[0..en_len], active_en, .{
        .bar = true,
        .ids = en_ids[0..en_len],
        .hits = en_hits[0..en_len],
    });
    for (0..en_len) |ei| card_inputs[en_map[ei]] = en_hits[ei];
    if (choice.activated and choice.changed and en_len > 0) {
        const opt = options[en_map[choice.index]];
        s.sandbox_mode = id(opt.id);
        cfg.backend = opt.id;
        should_save = true;
        c.requestFrame();
    }
    const sel_idx: ?usize = if (en_len > 0) en_map[choice.index] else null;
    var lens = choice.lens;
    lens.track_bounds = null;
    const raised = lens.raised(c);
    const rest_k = 1 - raised;
    for (options, card_rects, card_inputs, 0..) |opt, r, input, i| {
        if (r.intersect(p.view).isEmpty()) continue;
        const is_sel = sel_idx == i or (sel_idx == null and m.equal(opt.id, cfg.backend));
        const face = if (en_len > 0) 1 - lens.coverage(r) * rest_k else @as(f32, 1);
        if (face <= 0.005) continue;
        const bg_first = c.scene.items.items.len;
        const bg_clips = c.scene.clips.items.len;
        if (!backendSelectable(opt)) {
            try c.border(r, 12, l.glassTint(pal, 0.34, 0.28), pal.border, 1 / c.scale);
            c.scene.applyPoseAndOpacity(bg_first, bg_clips, 0, 0, 1, 1, 0, 0, 0.56 * face);
        } else {
            const ht = try c.tweenInteractive(w.childId(m.keyed(id("sandbox.mode"), opt.id), 777), if (input.hovered and !is_sel and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
            const bg = ui.theme.mix(l.glassTint(pal, 0.34, 0.28), ui.glass.glassHoverBg(pal), ht);
            const edge = ui.theme.mix(pal.border, ui.glass.glassHoverBorder(pal), ht);
            try c.border(r, 12, bg, edge, 1 / c.scale);
            if (face < 1) c.scene.applyPoseAndOpacity(bg_first, bg_clips, 0, 0, 1, 1, 0, 0, face);
        }
    }

    if (en_len > 0 and rest_k > 0.01 and !lens.bounds.intersect(p.view).isEmpty()) {
        try lens.paintRest(c, lens.bounds, 12, 1);
        try c.border(lens.bounds, 12, ui.theme.withAlpha(pal.accent, (if (pal.dark) @as(f32, 0.10) else 0.06) * rest_k), ui.theme.withAlpha(pal.accent, (if (pal.dark) @as(f32, 0.42) else 0.32) * rest_k), 1 / c.scale);
    }

    for (options, card_rects, card_inputs, 0..) |opt, r, input, i| {
        if (r.intersect(p.view).isEmpty()) continue;
        const is_sel = sel_idx == i or (sel_idx == null and m.equal(opt.id, cfg.backend));
        const dimmed = !backendSelectable(opt) and !is_sel;
        try backendCardContent(f, r, opt, is_sel, dimmed, input.focused);
    }
    if (en_len > 0 and !lens.bounds.intersect(p.view).isEmpty()) {
        try lens.paintTravelOverlay(c, lens.bounds, 12, 1);
    }

    const img_key = id("sandbox.image");
    const is_container = for (options) |opt| {
        if (m.equal(opt.id, cfg.backend) and m.equal(opt.kind, "container")) break true;
    } else m.equal(cfg.backend, "docker") or m.equal(cfg.backend, "podman");
    const image = try s.editor(img_key, cfg.container_image, false);
    if (is_container) {
        p.pad(2);
        const img_r = try p.flatRow(
            s.local("Container image", "容器镜像"),
            s.local("The agent CLI must be runnable inside the image; /nix is mounted read-only when present.", "Agent CLI 必须在镜像内可运行；若存在 /nix 将只读挂载。"),
            @min(300, p.body.w * 0.52),
            30,
            false,
        );
        if (!img_r.intersect(p.view).isEmpty()) {
            const save_lbl = s.local("Save & Apply", "保存并应用");
            const save_w = try l.buttonWidth(c, save_lbl, .check);
            const inp = try w.textInput(c, img_key, rect(img_r.x, img_r.y, @max(80, img_r.w - save_w - 6), 30), image, .{ .placeholder = "docker.io/library/debian:stable-slim", .font = .{ .px = 12, .mono = true } });
            if (inp.submitted or try l.accentButton(c, id("sandbox.image.save"), rect(img_r.right() - save_w, img_r.y + 1, save_w, 28), save_lbl, .check, true)) {
                should_save = true;
            }
        }
    }
    cfg.container_image = std.mem.trim(u8, image.text(), " \t");
    p.pad(4);

    // Section 2: Policy (Network access, Expose SSH agent, GPU passthrough)
    try p.section(s.local("Policy", "策略"));
    const network = s.sandbox_network orelse cfg.network orelse true;
    if (try p.toggleAt(
        id("sandbox.network"),
        try p.flatRow(
            s.local("Network access", "网络访问"),
            s.local(
                "Off isolates the network namespace: agents then cannot reach model APIs, so use it for DAG shell nodes and offline tools.",
                "关闭后隔离网络命名空间：Agent 将无法访问模型 API，适合 DAG Shell 节点与离线工具。",
            ),
            w.ControlMetrics.switch_w,
            24,
            true,
        ),
        network,
    )) |v| {
        s.sandbox_network = v;
        cfg.network = v;
        should_save = true;
        c.requestFrame();
    } else {
        cfg.network = network;
    }

    const ssh_agent = s.sandbox_ssh_agent orelse cfg.ssh_agent;
    if (try p.toggleAt(
        id("sandbox.ssh_agent"),
        try p.flatRow(
            s.local("Expose SSH agent", "暴露 SSH agent"),
            s.local("Bind $SSH_AUTH_SOCK so git over SSH works inside the sandbox.", "挂载 $SSH_AUTH_SOCK，使沙箱内可以通过 SSH 使用 git。"),
            w.ControlMetrics.switch_w,
            24,
            true,
        ),
        ssh_agent,
    )) |v| {
        s.sandbox_ssh_agent = v;
        cfg.ssh_agent = v;
        should_save = true;
        c.requestFrame();
    } else {
        cfg.ssh_agent = ssh_agent;
    }

    const gpu = s.sandbox_gpu orelse cfg.gpu;
    if (try p.toggleAt(
        id("sandbox.gpu"),
        try p.flatRow(
            s.local("GPU passthrough", "GPU 直通"),
            s.local(
                "Pass /dev/dri and NVIDIA devices to every launch (DAG nodes with gpu: true always get them).",
                "为每次启动直通 /dev/dri 与 NVIDIA 设备（gpu: true 的 DAG 节点始终获得）。",
            ),
            w.ControlMetrics.switch_w,
            24,
            false,
        ),
        gpu,
    )) |v| {
        s.sandbox_gpu = v;
        cfg.gpu = v;
        should_save = true;
        c.requestFrame();
    } else {
        cfg.gpu = gpu;
    }

    // Section 3: Extra paths
    cfg.extra_binds = try editBinds(p, cfg.extra_binds orelse &.{}, &should_save);

    // Section 4: Per-project overrides
    try p.section(s.local("Per-project overrides", "按项目覆盖"));
    p.pad(12);
    try l.wrapNote(
        p,
        s.local(
            "A project can use another backend, opt out (None), or mount itself read-only for every agent. DAG node sandbox_cfg still wins for its node.",
            "项目可以使用其他后端、选择不隔离，或对所有 Agent 只读挂载自身。DAG 节点的 sandbox_cfg 对该节点仍然优先。",
        ),
        pal.text_muted,
    );
    const original = cfg.projects orelse pcol.Map(pcol.SandboxProjectOverride){};
    var overrides = pcol.Map(pcol.SandboxProjectOverride){ .map = try original.map.clone(c.temp()) };
    var proj_changed = false;
    var ids: std.ArrayList(m.Str) = .empty;
    var names: std.ArrayList(m.Str) = .empty;
    try ids.appendSlice(c.temp(), &.{ "inherit", "none" });
    try names.appendSlice(c.temp(), &.{ s.local("Inherit", "继承"), s.local("No sandbox", "不隔离") });
    for (options) |opt| if (opt.available and opt.implemented and !m.equal(opt.id, "none")) {
        try ids.append(c.temp(), opt.id);
        try names.append(c.temp(), s.local(opt.name, m.fallback(opt.name_zh, opt.name)));
    };
    const proj_seg_w = @min(p.body.w * 0.42, try segmentedWidth(c, names.items));
    const ro_lbl = s.local("Project read-only", "项目只读");
    const ro_lbl_w = @ceil((try c.text.measure(ro_lbl, .{ .px = 11.5 * c.scale, .weight = .medium }, 0)).width / c.scale) + 6;
    for (original.map.keys(), original.map.values()) |path, setting| {
        const key = m.keyed(id("sandbox.override"), path);
        const sw_w = w.ControlMetrics.switch_w;
        const stacked = p.body.w < proj_seg_w + ro_lbl_w + 272;
        const row = p.spacedRow(if (stacked) 72 else 36, 6);
        if (row.intersect(p.view).isEmpty()) continue;
        try c.border(row, 8, l.glassTint(pal, 0.30, 0.24), pal.border_subtle, 1 / c.scale);
        const y = if (stacked) row.y + 36 else row.y + 2.5;
        const rm_r = rect(row.right() - 32, y + 1.5, 28, 28);
        const ro_r = rect(rm_r.x - sw_w - 10, y + 0.5, sw_w, 30);
        const ro_txt_r = rect(ro_r.x - ro_lbl_w - 8, y + 0.5, ro_lbl_w, 30);
        const seg_r = rect(ro_txt_r.x - 10 - proj_seg_w, y, proj_seg_w, 31);
        const path_w = if (stacked) row.w - 24 else @max(0, seg_r.x - row.x - 18);
        try c.labelStyled(rect(row.x + 12, row.y, path_w, 34), path, .{ .px = 11.5, .mono = true });
        try c.labelStyled(ro_txt_r, ro_lbl, .{ .px = 11.5, .weight = .medium, .align_x = .right, .color = pal.text_muted });
        var updated = setting;
        if (try p.segmentAt(key, seg_r, names.items, l.selected(ids.items, m.fallback(setting.backend, "inherit")))) |idx| updated.backend = ids.items[idx];
        if (try p.toggleAt(w.childId(key, 0), ro_r, setting.project_read)) |v| updated.project_read = v;
        if ((try w.iconButton(c, w.childId(key, 1), rm_r, .trash, .{ .tooltip = s.local("Remove", "移除") })).clicked) {
            _ = overrides.map.swapRemove(path);
            proj_changed = true;
        } else if (!m.equal(updated.backend, setting.backend) or updated.project_read != setting.project_read) {
            try overrides.map.put(c.temp(), path, updated);
            proj_changed = true;
        }
    }
    const entry = try s.editor(id("sandbox.project.path"), "", false);
    const current = for (s.data.projects) |project| {
        if (m.equal(project.ID, s.data.active_project)) break project.Path;
    } else "";
    const offer = current.len > 0 and entry.text().len == 0;
    const add = p.spacedRow(32, 12);
    const add_lbl = s.local("Add", "添加");
    const add_w = try l.buttonWidth(c, add_lbl, .plus);
    const current_w = if (offer) @min(add.w * 0.32, try l.buttonWidth(c, s.local("Current project", "当前项目"), .folder)) else 0;
    const gap_extra: f32 = if (offer) 8 else 0;
    const proj_inp = try w.textInput(
        c,
        id("sandbox.project.path"),
        rect(add.x, add.y, @max(60, add.w - add_w - 8 - current_w - gap_extra), 32),
        entry,
        .{ .placeholder = s.local("Project folder", "项目目录"), .font = .{ .px = 12, .mono = true } },
    );
    if (offer and try l.glassButton(c, id("sandbox.project.current"), rect(add.right() - add_w - 8 - current_w, add.y + 2, current_w, 28), s.local("Current project", "当前项目"), .folder, true)) {
        try entry.setText(current);
    }
    const path = std.mem.trim(u8, entry.text(), " \t");
    const can_add_proj = path.len > 0 and !overrides.map.contains(path);
    const proj_add_btn = try l.glassButton(c, id("sandbox.project.add"), rect(add.right() - add_w, add.y + 2, add_w, 28), add_lbl, .plus, can_add_proj);
    if (can_add_proj and (proj_add_btn or proj_inp.submitted)) {
        try overrides.map.put(c.temp(), try c.temp().dupe(u8, path), .{ .backend = "none" });
        try entry.setText("");
        proj_changed = true;
    }
    if (proj_changed) {
        cfg.projects = overrides;
        should_save = true;
    }

    // Section 5: Effective policy + Reset to None (host) + Test sandbox + Test result panel
    try p.section(s.local("Effective policy", "生效策略"));
    p.pad(14);
    const default_preview = if (m.equal(cfg.backend, "none"))
        "No sandbox: processes run on the host with your full user rights."
    else
        s.local("Policy preview appears after the daemon applies the settings.", "守护进程应用设置后，将在此显示策略预览。");
    const policy = m.fallback(s.data.sandbox_policy_preview, default_preview);
    var prev_lines = try c.text.layoutLines(c.temp(), policy, .{ .px = 11.5 * c.scale, .mono = true }, @max(1, (p.body.w - 24) * c.scale), .word, false);
    defer prev_lines.deinit();
    prev_lines.line_height = 11.5 * 1.5 * c.scale;
    const prev_h = @max(40, l.num(prev_lines.metrics.line_count) * 11.5 * 1.5 + 20);
    const prev_r = p.spacedRow(prev_h, 10);
    if (!prev_r.intersect(p.view).isEmpty()) {
        try c.border(prev_r, 8, l.glassTint(pal, 0.34, 0.28), pal.border_subtle, 1 / c.scale);
        const inner = prev_r.inset(.symmetric(12, 10));
        try c.scene.pushClip(c.pixels(inner), 0);
        try prev_lines.emitGlyphs(c.scene, inner.x * c.scale, inner.y * c.scale, pal.text);
        try c.scene.popClip();
    }

    const act_r = p.spacedRow(28, 12);
    if (!act_r.intersect(p.view).isEmpty()) {
        const reset_lbl = s.local("Reset to None (host)", "恢复为不隔离（宿主机）");
        const test_lbl = s.tr(.sandbox_test);
        const reset_w = @min(act_r.w * 0.56, try l.buttonWidth(c, reset_lbl, .rotate_ccw));
        const test_w = @min(act_r.w - reset_w - 8, try l.buttonWidth(c, test_lbl, .flask_conical));
        if (try l.glassButton(c, w.childId(id("sandbox.actions"), 1), rect(act_r.x, act_r.y, reset_w, 28), reset_lbl, .rotate_ccw, true)) {
            cfg.backend = "none";
            s.sandbox_mode = id("none");
            should_save = true;
            c.requestFrame();
        }
        if (try l.accentButton(c, w.childId(id("sandbox.actions"), 0), rect(act_r.right() - test_w, act_r.y, test_w, 28), test_lbl, .flask_conical, true)) {
            should_test = true;
        }
    }

    if (s.data.sandbox_test_result) |res| {
        try sandboxTestResultPanel(p, res);
        p.pad(6);
    } else if (s.data.sandbox_status.len != 0) {
        const is_err = matches(s.data.sandbox_status, "error") or matches(s.data.sandbox_status, "fail");
        try l.banner(p, s.data.sandbox_status, if (is_err) .danger else .info);
        p.pad(6);
    }

    if (should_test) {
        try f.emit(.{ .sandbox_test = cfg });
    } else if (should_save) {
        try f.emit(.{ .sandbox_save = cfg });
    }
}

const ProjectTest = struct {
    state: *m.SettingsState,
    archive: ?m.Toggle = null,
    updates: usize = 0,

    fn paint(c: *w.UiContext, r: w.Rect) !void {
        const host: *ProjectTest = @ptrCast(@alignCast(c.user_data.?));
        for (try m.paintSettingsModal(c, r, host.state)) |action| switch (action) {
            .project_archive => |toggle| {
                host.archive = toggle;
                host.updates += 1;
            },
            else => {},
        };
    }

    fn region(tester: *ui.tester.Tester, key: u64) ?w.Rect {
        for (tester.ctx.layout.hitRegions()) |hit| {
            if (hit.id == key) return hit.rect.intersect(hit.clip);
        }
        return null;
    }

    fn click(tester: *ui.tester.Tester, key: u64) !void {
        const r = region(tester, key) orelse return error.MissingProjectControl;
        try std.testing.expect(!r.isEmpty());
        try tester.click(r.x + r.w / 2, r.y + r.h / 2);
        try tester.advance(16);
    }
};

test "project picker excludes archived projects and switches only after confirmed archive" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1150, 740, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = false;
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .projects;
    var projects = [_]pcol.Project{
        .{ .ID = "old", .Name = "Old", .Path = "/old", .Archived = true },
        .{ .ID = "one", .Name = "One", .Path = "/one" },
        .{ .ID = "two", .Name = "Two", .Path = "/two", .Branch = "main" },
    };
    state.data.projects = &projects;
    state.data.active_project = "two";
    state.selected_project = projectKey(projects[0]);
    var host = ProjectTest{ .state = &state };
    tester.setView(ProjectTest.paint, &host);
    try tester.frame();
    try t.expect(state.project_exit == null);
    try tester.advance(400);
    const one = projectKey(projects[1]);
    const two = projectKey(projects[2]);
    try t.expectEqual(two, state.selected_project.?);
    try ProjectTest.click(tester, id("project.scope"));
    try tester.advance(240);
    try t.expect(ProjectTest.region(tester, w.childId(projectKey(projects[0]), 10)) == null);
    try ProjectTest.click(tester, w.childId(one, 10));
    try tester.advance(260);
    try t.expectEqual(one, state.selected_project.?);
    const archive = w.childId(one, 1);
    const button = ProjectTest.region(tester, archive).?;
    try ProjectTest.click(tester, archive);
    try t.expect(host.archive.?.enabled and m.equal(host.archive.?.id, "one"));
    try tester.advance(600);
    try t.expect(state.project_exit == null and state.selected_project == one);
    projects[1].Archived = true;
    try tester.advance(750);
    try t.expect(state.project_exit != null and state.selected_project == two);
    try tester.click(button.x + 12, button.y + 12);
    try tester.advance(100);
    try t.expect(state.project_exit.?.tween.active);
    try t.expect(ProjectTest.region(tester, w.childId(two, 1)) == null);
    try tester.advance(350);
    try tester.advance(300);
    try t.expect(state.project_exit == null and ProjectTest.region(tester, w.childId(two, 1)) != null);
    try t.expectEqual(1, host.updates);
    try t.expect(!tester.frameRequested());

    tester.ctx.scheduler.reduce_motion = true;
    try ProjectTest.click(tester, w.childId(two, 1));
    projects[2].Archived = true;
    try tester.advance(16);
    try t.expect(state.selected_project == null and state.project_exit == null);
    try t.expect(ProjectTest.region(tester, id("project.scope")) == null);
    try t.expect(ProjectTest.region(tester, id("projects.add")) != null);
    try ProjectTest.click(tester, @import("settings_modal.zig").tabId(.archived));
    try tester.advance(300);
    try ProjectTest.click(tester, w.childId(m.keyed(id("archived.project"), "one"), 3));
    try t.expect(!host.archive.?.enabled and m.equal(host.archive.?.id, "one"));
    projects[1].Archived = false;
    try ProjectTest.click(tester, @import("settings_modal.zig").tabId(.projects));
    try tester.advance(16);
    try t.expectEqual(one, state.selected_project.?);
}

test "project Git details stay bounded and copy complete values across pages" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 840, 720, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .projects;
    state.prefs.Language = "en";
    const pr = pcol.Project{ .ID = "project", .Name = "A", .Path = "/a", .GitRoot = "/a", .Branch = "feature/long-branch-name", .BaseCommit = "ab1234567890abcdef" };
    state.data.projects = &.{pr};
    var threads: [72]pcol.Thread = undefined;
    var names: [72][48]u8 = undefined;
    for (&threads, &names, 0..) |*th, *name, i| th.* = .{ .ProjectID = pr.ID, .Worktree = try std.fmt.bufPrint(name, "/src/trees/topic-{d}", .{i}), .Branch = "topic" };
    state.data.threads = &threads;
    var host = ProjectTest{ .state = &state };
    tester.setView(ProjectTest.paint, &host);
    try tester.frame();
    try tester.advance(300);
    const section = m.keyed(id("project.worktrees"), pr.ID);
    const first = m.keyed(section, threads[0].Worktree);
    const fifth = m.keyed(section, threads[4].Worktree);
    const scroll = &state.pages[@backingInt(m.SettingsTab.projects)];
    const collapsed = scroll.height;
    try t.expect(ProjectTest.region(tester, first) == null);
    try ProjectTest.click(tester, w.childId(section, 5));
    try t.expectEqualStrings(pr.Branch, tester.clipboard.items);
    try ProjectTest.click(tester, w.childId(section, 6));
    try t.expectEqualStrings(pr.BaseCommit, tester.clipboard.items);
    try ProjectTest.click(tester, section);
    try tester.advance(16);
    try t.expect(scroll.height <= collapsed + 210);
    try t.expect(ProjectTest.region(tester, first) != null and ProjectTest.region(tester, fifth) == null);
    try ProjectTest.click(tester, w.childId(section, 4));
    try tester.advance(16);
    try t.expect(ProjectTest.region(tester, first) == null);
    try ProjectTest.click(tester, fifth);
    try t.expectEqualStrings(threads[4].Worktree, tester.clipboard.items);
    state.data.threads = threads[0..1];
    try tester.advance(16);
    try t.expect(ProjectTest.region(tester, first) != null);
    state.data.threads = &.{};
    try tester.advance(16);
    try t.expectEqual(collapsed, scroll.height);
    try t.expect(ProjectTest.region(tester, section) == null);
}
